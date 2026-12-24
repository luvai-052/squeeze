import Foundation

struct OptError: LocalizedError {
    let msg: String
    init(_ m: String) { msg = m }
    var errorDescription: String? { msg }
}

/// Thrown when optimisation produced nothing smaller – the original is left untouched.
struct Unchanged: Error {}

/// External command-line encoders. All optional: Squeeze falls back to macOS
/// frameworks (ImageIO / PDFKit / AVFoundation) when a tool is missing.
enum Tools {
    private static let searchPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/opt/local/bin"]
    private(set) static var paths: [String: String] = [:]
    static let known = ["pngquant", "jpegoptim", "gifsicle", "ffmpeg", "gs", "cwebp"]

    static func refresh() {
        var found: [String: String] = [:]
        for name in known {
            for dir in searchPaths {
                let p = "\(dir)/\(name)"
                if FileManager.default.isExecutableFile(atPath: p) { found[name] = p; break }
            }
        }
        paths = found
    }

    static var pngquant: String? { paths["pngquant"] }
    static var jpegoptim: String? { paths["jpegoptim"] }
    static var gifsicle: String? { paths["gifsicle"] }
    static var ffmpeg: String? { paths["ffmpeg"] }
    static var gs: String? { paths["gs"] }
    static var cwebp: String? { paths["cwebp"] }

    struct Result { let status: Int32; let stderr: String }

    /// Runs a tool and blocks the calling (background) thread until it exits.
    /// In low-impact mode, jobs from watched folders wrap the tool in `taskpolicy -b`, which gives it
    /// Darwin background priority: efficiency cores only on Apple Silicon,
    /// throttled disk I/O, and it yields to anything you are actively doing.
    /// `progress` turns a line of the tool's stdout into a 0…1 fraction for the running job.
    @discardableResult
    static func run(_ exe: String, _ args: [String], timeout: TimeInterval = 3 * 3600,
                    progress: ((Substring) -> Double?)? = nil, stdin: Data? = nil, keep: Int = 400) throws -> Result {
        try JobProgress.check()
        let fm = FileManager.default
        let p = Process()
        if Prefs.lowImpact, JobProgress.current?.background == true, fm.isExecutableFile(atPath: "/usr/sbin/taskpolicy") {
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/taskpolicy")
            p.arguments = ["-b", exe] + args
        } else {
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
        }
        let errURL = fm.temporaryDirectory.appendingPathComponent("squeeze-\(UUID().uuidString).log")
        fm.createFile(atPath: errURL.path, contents: nil)
        defer { try? fm.removeItem(at: errURL) }
        let errHandle = try FileHandle(forWritingTo: errURL)
        p.standardError = errHandle
        let input = stdin.map { _ in Pipe() }
        p.standardInput = input ?? FileHandle.nullDevice
        var pipe: Pipe?
        if let progress, let reporter = JobProgress.current {
            // The tool writes a few short lines a second; we read them as they arrive
            let pp = Pipe(); pipe = pp
            var pending = Data()
            pp.fileHandleForReading.readabilityHandler = { h in
                let chunk = h.availableData
                guard !chunk.isEmpty else { return }
                pending.append(chunk)
                guard let nl = pending.lastIndex(of: 10) else { return }
                let text = String(decoding: pending[..<nl], as: UTF8.self)
                pending.removeSubrange(...nl)
                var latest: Double?
                for line in text.split(separator: "\n") { if let f = progress(line) { latest = f } }
                if let latest { reporter.report(latest) }
            }
            p.standardOutput = pp
        } else {
            p.standardOutput = FileHandle.nullDevice
        }
        defer { pipe?.fileHandleForReading.readabilityHandler = nil }

        let sem = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in sem.signal() }
        try p.run()
        if let input, let stdin {
            // small (an argument file), so it fits the pipe buffer without blocking
            try? input.fileHandleForWriting.write(contentsOf: stdin)
            try? input.fileHandleForWriting.close()
        }
        let job = JobProgress.current
        if let job, !job.attach(p) { p.terminate() }
        defer { job?.detach() }
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            try? errHandle.close()
            throw OptError("\((exe as NSString).lastPathComponent) timed out")
        }
        try? errHandle.close()
        if job?.isCancelled == true { throw Cancelled() }
        let err = (try? String(contentsOf: errURL, encoding: .utf8)) ?? ""
        return Result(status: p.terminationStatus, stderr: String(err.trimmingCharacters(in: .whitespacesAndNewlines).suffix(keep)))
    }

    static var brewCommand: String {
        let missing = [("pngquant", "pngquant"), ("jpegoptim", "jpegoptim"), ("gifsicle", "gifsicle"),
                       ("gs", "ghostscript"), ("ffmpeg", "ffmpeg"), ("cwebp", "webp")]
            .filter { paths[$0.0] == nil }.map { $0.1 }
        return missing.isEmpty ? "" : "brew install " + missing.joined(separator: " ")
    }
}

/// Extended attribute marking a file as already optimised, so watchers never loop on it.
enum Marker {
    static let name = "local.squeeze.optimised"
    static func isSet(_ url: URL) -> Bool { getxattr(url.path, name, nil, 0, 0, 0) >= 0 }
    static func set(_ url: URL) { _ = "1".withCString { setxattr(url.path, name, $0, 1, 0, 0) } }
}

func fileSize(_ url: URL) -> Int64 {
    ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
}

import Foundation

/// Live progress for the job running on the current thread. Encoders report through
/// `Tools.run(progress:)`; updates are throttled to at most two a second and only when
/// the fraction moved by 1% or more, so a progress bar costs next to nothing.
final class JobProgress {
    private static let key = "squeeze.jobProgress"
    private let send: (Double) -> Void
    private let lock = NSLock()
    private var last = -1.0
    private var lastTime = Date.distantPast

    private init(_ send: @escaping (Double) -> Void) { self.send = send }

    static var current: JobProgress? { Thread.current.threadDictionary[key] as? JobProgress }

    static func run<T>(_ send: @escaping (Double) -> Void, _ body: () throws -> T) rethrows -> T {
        Thread.current.threadDictionary[key] = JobProgress(send)
        defer { Thread.current.threadDictionary[key] = nil }
        return try body()
    }

    func report(_ raw: Double) {
        let f = min(1, max(0, raw))
        lock.lock()
        let now = Date()
        let due = f - last >= 0.01 && now.timeIntervalSince(lastTime) >= 0.5
        if due { last = f; lastTime = now }
        lock.unlock()
        if due { send(f) }
    }
}

enum ProgressParse {
    /// ffmpeg `-progress pipe:1` → `out_time_us=12345678`
    static func ffmpeg(total seconds: Double) -> ((Substring) -> Double?)? {
        guard seconds > 0 else { return nil }
        return { line in
            guard line.hasPrefix("out_time_us="), let us = Double(line.dropFirst(12)) else { return nil }
            return us / 1_000_000 / seconds
        }
    }

    /// Ghostscript prints "Processing pages 1 through N." then "Page K" as each page is done.
    static func ghostscript() -> (Substring) -> Double? {
        var total = 0.0
        let lock = NSLock()
        return { line in
            lock.lock(); defer { lock.unlock() }
            if line.hasPrefix("Processing pages"), let n = line.split(separator: " ").last.flatMap({ Double($0.trimmingCharacters(in: .punctuationCharacters)) }) {
                total = n; return 0
            }
            if line.hasPrefix("Page "), total > 0, let k = Double(line.dropFirst(5)) { return (k - 1) / total }
            return nil
        }
    }
}

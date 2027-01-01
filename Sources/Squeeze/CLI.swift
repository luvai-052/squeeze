import AVFoundation
import AppKit

enum CLI {
    static let commands: Set<String> = ["optimise", "optimize", "unlock", "pdf", "video", "help", "--help", "-h"]

    static let usage = """
    Squeeze – optimise images, videos, audio and PDFs

    USAGE
      squeeze optimise <files or folders…> [options]
      squeeze unlock <file.pdf…>    save a copy of each PDF without its password,
                                    next to it as name-unlocked.pdf. Asks for the
                                    password without showing it; when piped, reads
                                    one password per line from stdin.
      squeeze pdf combine <PDFs and images…> -o out.pdf
      squeeze pdf split <file.pdf> [--every N | --pages "1-3, 4-6"]
      squeeze pdf pages <file.pdf> "1-3, 7" -o out.pdf    keep only these pages
      squeeze pdf jpg <file.pdf>    save every page as a picture (or: pdf png)
                                    Split files and pictures go next to the PDF. An
                                    existing out.pdf is never replaced.
      squeeze video trim <video> [--from 0:05] [--to 1:20] [--exact] [-o out.mp4]
      squeeze video join <videos…> -o out.mp4 [--exact]
                                    Quick and lossless when the frames can be copied,
                                    which may start a clip a moment early. --exact
                                    cuts on the spot by re-encoding.

    OPTIONS
      -a, --aggressive        stronger lossy compression
      -d, --downscale F       scale to factor F (0.1–0.99), e.g. 0.5
      -c, --convert EXT       jpg | png | heic | avif | webp | gif | tiff (images)
                              mp4 | mov | gif (videos)
          --crop SPEC         aspect "16:9" or exact size "1200x675"
          --remove-audio      drop audio track (videos)
          --extract-audio     save the sound of a video next to it as .m4a, copied
                              without loss when possible; add --mp3 for an MP3
          --remove-bg         cut the subject out into a new transparent PNG (images)
          --speed X           speed up video, e.g. 2
          --fps N             cap frame rate (videos)
      -t, --target SIZE       fit under a size, e.g. 10MB (Discord), 25MB (email), 500KB
          --copy              copy the (last) result to the clipboard
          --no-backup         don't keep a backup of the original

    Files are optimised in place; conversions are written next to the original.
    Audio is only re-encoded when it's worth it; WAV, AIFF and FLAC become M4A.
    Folders are processed recursively (files Squeeze already optimised are skipped).
    """

    static func main(_ args: [String]) -> Int32 {
        if args.first?.lowercased() == "unlock" { return unlock(Array(args.dropFirst())) }
        if args.first?.lowercased() == "pdf" { return pdf(Array(args.dropFirst())) }
        if args.first?.lowercased() == "video" { return video(Array(args.dropFirst())) }
        guard let cmd = args.first?.lowercased(), cmd.hasPrefix("optim") else { print(usage); return 0 }
        var o = Options()
        var files: [String] = []
        var copy = false
        var backup = Prefs.backups
        var i = 1
        func next() -> String? { i += 1; return i < args.count ? args[i] : nil }
        while i < args.count {
            let a = args[i]
            switch a {
            case "-a", "--aggressive": o.aggressive = true
            case "-d", "--downscale":
                guard let d = next().flatMap(Double.init), d > 0, d < 1 else { fputs("invalid --downscale (try 0.5)\n", stderr); return 2 }
                o.downscale = d
            case "-c", "--convert":
                guard let c = next(), (Options.imageTargets + Options.videoTargets).contains(normExt(c)) else {
                    fputs("invalid --convert (see squeeze --help)\n", stderr); return 2
                }
                o.convert = c
            case "--crop":
                guard let c = next().flatMap(CropSpec.parse) else { fputs("invalid --crop\n", stderr); return 2 }
                o.crop = c
            case "--remove-audio": o.removeAudio = true
            case "--extract-audio": if o.extractAudio == nil { o.extractAudio = "m4a" }
            case "--mp3": o.extractAudio = "mp3"
            case "--remove-bg": o.removeBackground = true
            case "--speed":
                guard let s = next().flatMap(Double.init), Options.speeds.contains(s) else { fputs("invalid --speed (0.1 to 100)\n", stderr); return 2 }
                o.speed = s
            case "--fps":
                guard let f = next().flatMap(Int.init), f > 0 else { fputs("invalid --fps (try 30)\n", stderr); return 2 }
                o.maxFPS = f
            case "-t", "--target":
                guard let t = next().flatMap(TargetPreset.parse) else { fputs("invalid --target (try 10MB)\n", stderr); return 2 }
                o.targetBytes = t
            case "--copy": copy = true
            case "--no-backup": backup = false
            case "-h", "--help": print(usage); return 0
            default:
                if a.hasPrefix("-") { fputs("unknown option \(a)\n", stderr); return 2 }
                files.append(a)
            }
            i += 1
        }
        guard !files.isEmpty else { print(usage); return 2 }

        Tools.refresh()
        var failures = 0
        var last: URL?
        var urls: [URL] = []
        for f in files {
            let url = URL(fileURLWithPath: (f as NSString).expandingTildeInPath).standardizedFileURL
            if url.isDirectoryOnDisk { urls += Batches.collect([url], for: o) }
            else if MediaKind.of(url) != nil { urls.append(url) }
            else { print("skip  \(f): unsupported type") }
        }
        if urls.isEmpty && o.extractAudio != nil { print("No videos found."); return 0 }
        if urls.isEmpty { print("Nothing new to optimise (files Squeeze already optimised are skipped)."); return 0 }
        var saved: Int64 = 0
        for url in urls {
            // Someone is waiting at the terminal: full speed, like files dropped on the app
            var it: Item!
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                it = Engine.shared.runSync(url, options: o, makeBackup: backup)
                done.signal()
            }
            done.wait()
            switch it.status {
            case .done where it.options.extractAudio != nil:
                print("done  \(it.output.path) (\(formatBytes(it.newSize)))")
                last = it.output
            case .done:
                let pct = Int((it.savedFraction * 100).rounded())
                print("done  \(it.output.path): \(formatBytes(it.oldSize)) → \(formatBytes(it.newSize)) (\(pct >= 0 ? "−" : "+")\(abs(pct))%)")
                saved += it.oldSize - it.newSize
                last = it.output
            case .unchanged:
                print("same  \(url.path): already optimal (\(formatBytes(it.oldSize)))")
                last = url
            case .failed(let m):
                print("fail  \(url.path): \(m)")
                failures += 1
            default: break
            }
        }
        if urls.count > 1 && o.extractAudio == nil { print("\n\(urls.count) files, saved \(formatBytes(max(0, saved)))") }
        if copy, let last { Clipboard.write(last) }
        return failures == 0 ? 0 : 1
    }

    /// Everything stays on this Mac. The password is read without echo (or from a pipe),
    /// never from the command line, so it isn't kept in shell history or the process list.
    static func unlock(_ files: [String]) -> Int32 {
        guard !files.isEmpty, !files.contains(where: { $0.hasPrefix("-") }) else { print(usage); return 2 }
        Tools.refresh()
        let tty = isatty(0) != 0
        var failures = 0
        for f in files {
            let url = URL(fileURLWithPath: (f as NSString).expandingTildeInPath).standardizedFileURL
            switch PDFUnlocker.protection(of: url) {
            case nil: print("fail  \(f): can't read this PDF"); failures += 1; continue
            case .some(.none): print("same  \(f): has no password"); continue
            default: break
            }
            let password: String?
            if tty { password = getpass("Password for \(url.lastPathComponent): ").map { String(cString: $0) } }
            else { password = readLine(strippingNewline: true) }
            guard let password else { print("fail  \(f): no password given"); failures += 1; continue }
            var it: Item!
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                var o = Options(); o.removePassword = true
                it = Engine.shared.runSync(url, options: o, makeBackup: false, password: password)
                done.signal()
            }
            done.wait()
            switch it.status {
            case .done: print("done  \(it.output.path)")
            case .failed(let m): print("fail  \(f): \(m)"); failures += 1
            default: print("fail  \(f)"); failures += 1
            }
        }
        return failures == 0 ? 0 : 1
    }

    static func pdf(_ args: [String]) -> Int32 {
        func bad(_ m: String) -> Int32 { fputs(m + "\n", stderr); return 2 }
        func file(_ s: String) -> URL { URL(fileURLWithPath: (s as NSString).expandingTildeInPath).standardizedFileURL }
        guard let cmd = args.first else { print(usage); return 2 }
        var rest: [String] = [], out: String?, every: Int?, pages: String?
        var i = 1
        while i < args.count {
            let a = args[i]
            if ["-o", "--every", "--pages"].contains(a) {
                i += 1
                guard i < args.count else { return bad("\(a) needs a value") }
                switch a {
                case "-o": out = args[i]
                case "--pages": pages = args[i]
                default:
                    guard let n = Int(args[i]), n > 0 else { return bad("invalid --every (try 2)") }
                    every = n
                }
            } else if a.hasPrefix("-") { return bad("unknown option \(a)") } else { rest.append(a) }
            i += 1
        }
        Tools.refresh()
        do {
            func open(_ s: String) throws -> PageSource {
                do { return try PageSource(file(s)) }
                catch is PageSource.Locked { throw OptError("\(s) has a password. Run “squeeze unlock” on it first") }
            }
            func target() -> URL? { out.map { Engine.unique(file($0.lowercased().hasSuffix(".pdf") ? $0 : $0 + ".pdf")) } }
            switch cmd {
            case "combine":
                guard !rest.isEmpty, let dest = target() else { return bad("usage: squeeze pdf combine <files…> -o out.pdf") }
                try PDFTools.save(rest.flatMap { try open($0).pages }, to: dest)
                print("done  \(dest.path)")
            case "pages":
                guard rest.count == 2, let dest = target() else { return bad("usage: squeeze pdf pages <file.pdf> \"1-3, 7\" -o out.pdf") }
                let all = try open(rest[0]).pages
                guard let g = PDFTools.ranges(rest[1], count: all.count) else { return bad("invalid pages: this PDF has \(all.count)") }
                var seen: Set<Int> = []
                try PDFTools.save(g.joined().filter { seen.insert($0).inserted }.map { all[$0] }, to: dest)
                print("done  \(dest.path)")
            case "split":
                guard rest.count == 1, every == nil || pages == nil else { return bad("usage: squeeze pdf split <file.pdf> [--every N | --pages \"1-3, 4-6\"]") }
                let src = try open(rest[0]), all = src.pages
                let groups: [[Int]]
                if let pages {
                    guard let g = PDFTools.ranges(pages, count: all.count) else { return bad("invalid --pages: this PDF has \(all.count)") }
                    groups = g
                } else { groups = PDFTools.chunks(every ?? 1, count: all.count) }
                guard all.count > 1 else { throw OptError("only one page, nothing to split") }
                let work = try PDFTools.workFolder()
                defer { try? FileManager.default.removeItem(at: work) }
                try PDFTools.split(all, groups, name: src.name, into: work)
                print("done  \(try PDFTools.deliver(work, name: src.name + " split", beside: src.url).path) (\(groups.count) files)")
            case "jpg", "jpeg", "png":
                guard !rest.isEmpty else { return bad("usage: squeeze pdf \(cmd) <file.pdf…>") }
                for f in rest {
                    guard MediaKind.of(file(f)) == .pdf else { throw OptError("\(f) isn't a PDF") }
                    let (dest, n) = try PDFTools.convert(file(f), to: normExt(cmd))
                    print("done  \(dest.path) (\(n == 1 ? "1 picture" : "\(n) pictures"))")
                }
            default: return bad("unknown command “pdf \(cmd)” (see squeeze --help)")
            }
            return 0
        } catch { print("fail  \(error.localizedDescription)"); return 1 }
    }

    static func video(_ args: [String]) -> Int32 {
        func bad(_ m: String) -> Int32 { fputs(m + "\n", stderr); return 2 }
        func file(_ s: String) -> URL { URL(fileURLWithPath: (s as NSString).expandingTildeInPath).standardizedFileURL }
        guard let cmd = args.first else { print(usage); return 2 }
        var files: [String] = [], out: String?, from: Double?, to: Double?, exact = false
        var i = 1
        while i < args.count {
            let a = args[i]
            if ["-o", "--from", "--to"].contains(a) {
                i += 1
                guard i < args.count else { return bad("\(a) needs a value") }
                if a == "-o" { out = args[i] } else {
                    guard let t = VideoTools.seconds(args[i]) else { return bad("invalid \(a) (try 1:20)") }
                    if a == "--from" { from = t } else { to = t }
                }
            } else if a == "--exact" { exact = true
            } else if a.hasPrefix("-") { return bad("unknown option \(a)") } else { files.append(a) }
            i += 1
        }
        Tools.refresh()
        do {
            var clips: [Clip], name: String
            switch cmd {
            case "trim":
                guard files.count == 1, from != nil || to != nil else { return bad("usage: squeeze video trim <video> [--from 0:05] [--to 1:20] [--exact] [-o out.mp4]") }
                var c = Clip(try VideoSource(file(files[0])))
                let begin = c.start, whole = c.length
                if let from { c.start = begin + CMTime(seconds: from, preferredTimescale: 60_000) }
                if let to, to < whole { c.end = begin + CMTime(seconds: to, preferredTimescale: 60_000) }
                guard c.length >= VideoTools.shortest else { return bad("nothing left to keep: this video is \(VideoTools.clock(whole)) long") }
                clips = [c]; name = c.source.name + " trimmed"
            case "join":
                guard files.count > 1, out != nil else { return bad("usage: squeeze video join <videos…> -o out.mp4 [--exact]") }
                clips = try files.map { Clip(try VideoSource(file($0))) }; name = "Joined"
            default: return bad("unknown command “video \(cmd)” (see squeeze --help)")
            }
            let plan = VideoTools.plan(clips, exact: exact)
            let wanted = out.map(file) ?? file(files[0]).deletingLastPathComponent().appendingPathComponent(name)
            let base = ["mp4", "mov"].contains(wanted.pathExtension.lowercased()) ? wanted.deletingPathExtension() : wanted
            let dest = Engine.unique(base.deletingLastPathComponent().appendingPathComponent(base.lastPathComponent + "." + plan.ext))
            try VideoTools.save(plan, to: dest)
            print("done  \(dest.path) (\(plan.copies ? "copied without loss" : "re-encoded"))")
            if let e = plan.early.max(), e > 0.05 { print("      starts up to \(String(format: "%.1f", e)) s early; add --exact to cut on the spot") }
            return 0
        } catch { print("fail  \(error.localizedDescription)"); return 1 }
    }
}

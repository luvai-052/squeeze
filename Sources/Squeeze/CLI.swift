import AppKit

enum CLI {
    static let commands: Set<String> = ["optimise", "optimize", "unlock", "help", "--help", "-h"]

    static let usage = """
    Squeeze – optimise images, videos, audio and PDFs

    USAGE
      squeeze optimise <files or folders…> [options]
      squeeze unlock <file.pdf…>    save a copy of each PDF without its password,
                                    next to it as name-unlocked.pdf. Asks for the
                                    password without showing it; when piped, reads
                                    one password per line from stdin.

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
}

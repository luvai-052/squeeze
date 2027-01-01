import AppKit
import os

let log = Logger(subsystem: "local.squeeze", category: "engine")

enum MediaKind: String {
    case image, video, pdf, audio

    static func of(_ url: URL) -> MediaKind? {
        switch url.pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "jpe", "gif", "heic", "heif", "avif", "webp", "tif", "tiff", "bmp": return .image
        case "mov", "mp4", "m4v", "mkv", "webm", "avi": return .video
        case "pdf": return .pdf
        case "mp3", "m4a", "aac", "wav", "aif", "aiff", "aifc", "caf", "flac": return .audio
        default: return nil
        }
    }
}

/// Crop either to an aspect ratio (exact == false) or to an exact pixel size.
struct CropSpec: Hashable {
    var w: Double
    var h: Double
    var exact: Bool

    var label: String {
        exact ? "\(Int(w))×\(Int(h))" : "\(Self.num(w)):\(Self.num(h))"
    }
    private static func num(_ d: Double) -> String { d == d.rounded() ? String(Int(d)) : String(d) }

    /// "16:9" → aspect ratio, "1200x675" → exact size
    static func parse(_ s: String) -> CropSpec? {
        let lower = s.lowercased()
        for (sep, exact) in [(":", false), ("x", true), ("×", true)] {
            let parts = lower.split(separator: Character(sep))
            // bounded: "inf" and "1e30" parse as numbers but crash when turned into pixels
            let ok = exact ? 1.0...100_000 : 0.001...100_000
            if parts.count == 2, let a = Double(parts[0]), let b = Double(parts[1]), ok.contains(a), ok.contains(b) {
                return CropSpec(w: a, h: b, exact: exact)
            }
        }
        return nil
    }

    static let presets: [CropSpec] = [
        .init(w: 1, h: 1, exact: false), .init(w: 4, h: 3, exact: false), .init(w: 3, h: 2, exact: false),
        .init(w: 16, h: 9, exact: false), .init(w: 9, h: 16, exact: false), .init(w: 21, h: 9, exact: false),
        .init(w: 1080, h: 1080, exact: true), .init(w: 1200, h: 675, exact: true),
        .init(w: 1280, h: 720, exact: true), .init(w: 1920, h: 1080, exact: true),
    ]
}

struct Options: Hashable {
    var aggressive = false
    var downscale: Double? = nil   // 0 < f < 1, relative to the original
    var convert: String? = nil     // target extension
    var crop: CropSpec? = nil
    var removeAudio = false
    var speed: Double? = nil
    var maxFPS: Int? = nil
    /// Fit the result under this many bytes (share presets: Discord, WhatsApp, email…)
    var targetBytes: Int64? = nil
    /// Internal knobs used by size targeting and rules
    var quality: Double? = nil        // overrides the JPEG/HEIC/AVIF quality
    var videoBitrateK: Int? = nil     // constant-bitrate video instead of constant quality
    var maxHeight: Int? = nil         // cap video height (keeps aspect)
    var pdfDPI: Int? = nil            // overrides the PDF image resolution
    var audioBitrateK: Int? = nil     // fixed audio bitrate (size targets); skips the "worth it" checks
    var skipOptimise = false          // rules that only rename / move
    /// Cut the subject out (images): saved as a new transparent file next to the original
    var removeBackground = false
    /// Save a copy of a PDF without its password (PDFUnlocker). The password itself never
    /// goes in here: Engine holds it for the one job.
    var removePassword = false
    /// Save the sound of a video as its own file: "m4a" or "mp3"
    var extractAudio: String? = nil

    /// Save the pages of a PDF as separate files: "jpg", "png" or "split" (one PDF per page)
    var pages: String? = nil

    /// The result is a new file beside the original, which is never touched
    var keepsOriginal: Bool { removeBackground || removePassword || extractAudio != nil || pages != nil }
    /// The only kind of file this can be done to (folders skip everything else)
    var onlyKind: MediaKind? { extractAudio != nil ? .video : pages != nil ? .pdf : nil }

    /// A transform is kept even when the file gets bigger (the user asked for it).
    var isTransform: Bool {
        downscale != nil || convert != nil || crop != nil || removeAudio || speed != nil || maxFPS != nil || keepsOriginal
    }

    static let imageTargets = ["jpg", "png", "heic", "avif", "gif", "webp", "tiff"]
    static let videoTargets = ["mp4", "mov", "gif"]
    static let audioTargets = ["m4a", "mp3"]
    static let speeds = 0.1...100.0

    func sanitised(for kind: MediaKind, ext: String) -> Options {
        var o = self
        if let e = o.extractAudio {
            // Only the sound is wanted. Other kinds of file keep the option, so the job says
            // it can't be done instead of quietly compressing them.
            o = Options()
            o.extractAudio = Self.audioTargets.contains(e.lowercased()) ? e.lowercased() : "m4a"
            return o
        }
        if let p = o.pages { o = Options(); o.pages = p; return o }
        if let c = o.convert {
            let n = normExt(c)
            switch kind {
            case .image: o.convert = Self.imageTargets.contains(n) && n != normExt(ext) ? n : nil
            case .video: o.convert = Self.videoTargets.contains(n) ? n : nil
            case .pdf, .audio: o.convert = nil
            }
        }
        if kind != .video { o.removeAudio = false; o.speed = nil; o.maxFPS = nil }
        if kind != .image { o.removeBackground = false }
        if kind != .pdf { o.removePassword = false }
        if o.removePassword {
            // only the password goes: nothing else is changed in the same pass
            o = Options(); o.removePassword = true
        }
        if o.removeBackground {
            // a cutout needs transparency: PNG (works everywhere) unless another
            // transparent format was picked explicitly
            let png: String? = normExt(ext) == "png" ? nil : "png"
            if let c = o.convert {
                if !BackgroundRemover.alphaFormats.contains(c) || (c == "webp" && Tools.cwebp == nil) { o.convert = png }
            } else { o.convert = png }
        }
        if kind == .pdf || kind == .audio { o.downscale = nil }
        if kind == .audio { o.crop = nil }
        if let d = o.downscale, !(d > 0 && d < 1) { o.downscale = nil }
        if let s = o.speed, !Self.speeds.contains(s) { o.speed = nil }
        if let f = o.maxFPS, f < 1 { o.maxFPS = nil }
        return o
    }
}

func normExt(_ e: String) -> String {
    switch e.lowercased() {
    case "jpeg", "jpe": return "jpg"
    case "tif": return "tiff"
    case "heif": return "heic"
    default: return e.lowercased()
    }
}

enum Source { case clipboard, clipboardFile, watcher, manual }

/// What happens to a file after it's been optimised (rules and the screenshot workflow).
struct PostActions: Hashable {
    var renameTemplate: String? = nil
    var moveTo: String? = nil
    var monthlyFolders = false
    var copyToClipboard = false
    var trashAfterCopy = false
    /// Automatic conversions replace the file: the original goes to the Trash (and Backups)
    var trashOriginalAfterConvert = false
    var app: String? = nil
    var date = Date()
}

enum Status: Equatable {
    case working, done, unchanged, restored, cancelled
    case failed(String)
}

struct Item: Identifiable {
    let id: UUID
    var original: URL
    var output: URL
    var kind: MediaKind
    var oldSize: Int64 = 0
    var newSize: Int64 = 0
    var backup: URL?
    var source: Source
    var options: Options
    var status: Status = .working
    /// nil while waiting in the queue; set when the job actually starts
    var started: Date? = nil
    /// 0…1 when the encoder reports it (videos, PDFs); nil = unknown
    var progress: Double? = nil
    var progressAt: Date? = nil
    var post: PostActions? = nil
    var batch: UUID? = nil
    /// How many files the pages of a PDF became (`output` is their folder if more than one)
    var pieces: Int? = nil
    /// What this file has already added to the "space saved" total, so running it again
    /// doesn't count it twice; nil = not counted
    var counted: Int64? = nil
    /// The clipboard's change count when a clipboard job started
    var clipboardCount: Int? = nil

    var savedFraction: Double { oldSize > 0 ? 1 - Double(newSize) / Double(oldSize) : 0 }
    /// "−42%", or "+12%" when a conversion made the file bigger
    var changeText: String {
        let pct = Int((savedFraction * 100).rounded())
        return (pct >= 0 ? "−" : "+") + "\(abs(pct))%"
    }
}

final class Engine {
    static let shared = Engine()

    /// Images are quick; videos/PDFs are heavy and get their own serial queue so a long
    /// video never blocks a screenshot, and two heavy jobs never run at once.
    private let imageQueue = OperationQueue()
    private let heavyQueue = OperationQueue()

    let supportDir: URL
    let tmpRoot: URL
    let backupRoot: URL
    let clipboardDir: URL

    /// main-thread only
    private(set) var items: [UUID: Item] = [:]
    private var order: [UUID] = []
    /// Finished jobs, oldest first. Only these are ever forgotten: a queued or running job must
    /// stay known, or it can't be stopped, show progress or block a second job on its file.
    private var finished: [UUID] = []
    var onUpdate: ((Item) -> Void)?
    /// Queued and running jobs, so they can be cancelled. Touched from worker threads.
    private var jobs: [UUID: JobProgress] = [:]
    private let jobsLock = NSLock()
    /// Passwords for queued "remove password" jobs, taken (and dropped) when the job runs.
    private var passwords: [UUID: String] = [:]

    private init() {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Squeeze")
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Squeeze")
        supportDir = support
        backupRoot = support.appendingPathComponent("Backups")
        tmpRoot = caches.appendingPathComponent("tmp")
        clipboardDir = caches.appendingPathComponent("Clipboard")
        for d in [backupRoot, tmpRoot, clipboardDir] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        imageQueue.name = "squeeze.images"
        heavyQueue.name = "squeeze.heavy"
        heavyQueue.maxConcurrentOperationCount = 1
        applyPrefs()
    }

    func applyPrefs() {
        let qos: QualityOfService = Prefs.lowImpact ? .background : .utility
        imageQueue.qualityOfService = qos
        heavyQueue.qualityOfService = qos
        imageQueue.maxConcurrentOperationCount = Prefs.imageConcurrency
    }

    var recent: [Item] { order.compactMap { items[$0] } }

    /// True while a job is queued or running on this path (as its original or its output).
    /// AirDrop and some downloaders rewrite a file just after it lands; that second event
    /// must not start a second job on the same file.
    func isActive(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        return items.values.contains { $0.status == .working &&
            ($0.original.standardizedFileURL.path == path || $0.output.standardizedFileURL.path == path) }
    }
    var isBusy: Bool { items.values.contains { $0.status == .working } }

    // MARK: - Public API (main thread)

    /// `urgent`: found automatically but awaited right away (screenshots), so it skips low-impact mode.
    @discardableResult
    func optimise(_ url: URL, options: Options = Options(), source: Source,
                  post: PostActions? = nil, batch: UUID? = nil, urgent: Bool = false) -> UUID? {
        // A symlink is optimised where it points: its own size is not the file's, and
        // replacing it would turn the link into a copy.
        let url = url.resolvingSymlinksInPath()
        guard let kind = MediaKind.of(url) else { return nil }
        var item = Item(id: UUID(), original: url, output: url, kind: kind, source: source,
                        options: options.sanitised(for: kind, ext: url.pathExtension))
        item.post = post
        item.batch = batch
        if source == .clipboard { item.clipboardCount = NSPasteboard.general.changeCount }
        item.oldSize = fileSize(url)
        submit(item, input: url, previousOutput: nil, background: source == .watcher && !urgent)
        return item.id
    }

    /// Saves a copy of a PDF without its password, next to the original.
    @discardableResult
    func removePassword(_ url: URL, password: String) -> UUID? {
        let url = url.resolvingSymlinksInPath()
        guard MediaKind.of(url) == .pdf else { return nil }
        var o = Options(); o.removePassword = true
        var item = Item(id: UUID(), original: url, output: url, kind: .pdf, source: .manual, options: o)
        item.oldSize = fileSize(url)
        jobsLock.lock(); passwords[item.id] = password; jobsLock.unlock()
        submit(item, input: url, previousOutput: nil, background: false)
        return item.id
    }

    /// Saves the sound of a finished card's video as a separate job with its own card, so the
    /// video and its card stay as they are.
    func extractAudio(from id: UUID, as format: String) {
        guard let video = items[id], video.kind == .video, video.status != .working else { return }
        var o = Options(); o.extractAudio = format
        var item = Item(id: UUID(), original: video.output, output: video.output, kind: .video, source: .manual,
                        options: o.sanitised(for: .video, ext: video.output.pathExtension))
        // The untouched backup has the best sound, and the only sound if this video was muted.
        // A changed speed is only in the result, though.
        let backup = video.backup.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        let input = video.options.speed == nil ? backup ?? video.output : video.output
        item.oldSize = fileSize(input)
        submit(item, input: input, previousOutput: nil, background: false)
    }

    /// Saves the pages of a PDF as separate files, as a job with its own card.
    func savePages(_ url: URL, as what: String) {
        var o = Options(); o.pages = what
        optimise(url, options: o, source: .manual)
    }

    private func takePassword(_ id: UUID) -> String? {
        jobsLock.lock(); defer { jobsLock.unlock() }
        return passwords.removeValue(forKey: id)
    }

    /// Re-run with different options, always starting from the original bytes (backup).
    func reprocess(_ id: UUID, options: Options) {
        guard var item = items[id], item.options.pages == nil else { return }
        var options = options
        if item.options.removePassword || item.options.extractAudio != nil {
            // the new copy is now the file being worked on; the one it came from is never touched
            guard item.status == .done else { return }
            item.original = item.output
            options.removePassword = false
            options.extractAudio = nil
        }
        let input = item.backup.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? item.output
        item.options = options.sanitised(for: item.kind, ext: item.original.pathExtension)
        item.status = .working
        item.started = nil
        item.progress = nil
        item.progressAt = nil
        if item.source == .clipboard { item.clipboardCount = NSPasteboard.general.changeCount }
        submit(item, input: input, previousOutput: item.output, background: false)
    }

    /// Stops a queued or running job. The file stays exactly as it was before the job:
    /// the original on a first run, the previous result when re-running.
    func cancel(_ id: UUID) {
        jobsLock.lock(); let job = jobs[id]; jobsLock.unlock()
        guard let job, var it = items[id], it.status == .working else { return }
        job.cancel()
        it.status = .cancelled
        it.newSize = it.oldSize
        publish(it)   // the card updates at once; the worker confirms when the encoder has stopped
    }

    /// Stops whatever a cancelled batch is running right now (queued ones are skipped anyway).
    func cancelRunning(batch: UUID) {
        for it in items.values where it.batch == batch && it.status == .working && it.started != nil { cancel(it.id) }
    }

    func restore(_ id: UUID) {
        guard var it = items[id], let backup = it.backup, FileManager.default.fileExists(atPath: backup.path) else { return }
        do {
            if it.output != it.original { try? FileManager.default.removeItem(at: it.output) }
            try Engine.place(copyOf: backup, at: it.original)
            Marker.set(it.original)
            it.output = it.original
            it.newSize = it.oldSize
            it.status = .restored
            if let c = it.counted { Prefs.addSaved(-c, files: -1); it.counted = nil }
        } catch {
            it.status = .failed("Restore failed: \(error.localizedDescription)")
        }
        publish(it)
    }

    // MARK: - Sync API (CLI)

    func runSync(_ url: URL, options: Options, makeBackup: Bool, password: String? = nil) -> Item {
        let url = url.resolvingSymlinksInPath()
        let kind = MediaKind.of(url) ?? .image
        var it = Item(id: UUID(), original: url, output: url, kind: kind, source: .manual,
                      options: options.sanitised(for: kind, ext: url.pathExtension))
        if let password { jobsLock.lock(); passwords[it.id] = password; jobsLock.unlock() }
        execute(&it, input: url, previousOutput: nil, makeBackup: makeBackup)
        _ = takePassword(it.id)
        return it
    }

    // MARK: - Internals

    private func publish(_ it: Item) {
        if items[it.id] == nil {
            order.insert(it.id, at: 0)
        }
        items[it.id] = it
        finished.removeAll { $0 == it.id }
        if it.status != .working {
            finished.append(it.id)
            if finished.count > 40 {
                let old = finished.removeFirst()
                items[old] = nil
                order.removeAll { $0 == old }
            }
        }
        onUpdate?(it)
    }

    /// `background`: picked up automatically, so low-impact mode may slow it down. Jobs the
    /// user started (drops, menus, card actions, bulk folders) run at full speed.
    private func submit(_ item: Item, input: URL, previousOutput: URL?, background: Bool) {
        publish(item)
        let q = item.kind == .image ? imageQueue : heavyQueue
        let id = item.id
        let job = JobProgress { f in DispatchQueue.main.async { self.live(id) { $0.progress = f; $0.progressAt = Date() } } }
        job.background = background
        jobsLock.lock(); jobs[id] = job; jobsLock.unlock()
        let op = BlockOperation { [self] in
            // a password is dropped however the job ends (done, failed, cancelled while queued)
            defer { jobsLock.lock(); if jobs[id] === job { jobs[id] = nil }; passwords[id] = nil; jobsLock.unlock() }
            // cancelled while waiting: its card already says so
            if job.isCancelled { return }
            var it = item
            if let b = it.batch, Batches.shared.isCancelled(b) {
                it.status = .unchanged
                it.newSize = it.oldSize
            } else {
                DispatchQueue.main.async { self.live(id) { $0.started = Date() } }
                JobProgress.run(job) {
                    self.execute(&it, input: input, previousOutput: previousOutput, makeBackup: Prefs.backups)
                }
                if previousOutput == nil { self.applyPost(&it) }
            }
            DispatchQueue.main.async { self.publish(it) }
        }
        if !background { op.qualityOfService = .userInitiated }
        q.addOperation(op)
    }

    /// Progress/start updates for a job that's still running (ignored once it has finished).
    private func live(_ id: UUID, _ change: (inout Item) -> Void) {
        guard var cur = items[id], cur.status == .working else { return }
        change(&cur)
        items[id] = cur
        onUpdate?(cur)
    }

    private func execute(_ it: inout Item, input: URL, previousOutput: URL?, makeBackup: Bool) {
        do {
            try process(&it, input: input, previousOutput: previousOutput, makeBackup: makeBackup)
        } catch is Cancelled {
            it.status = .cancelled
            it.newSize = it.oldSize
            // a backup made for this run is no longer needed: nothing was replaced
            if previousOutput == nil, let b = it.backup { try? FileManager.default.removeItem(at: b); it.backup = nil }
        } catch is Unchanged {
            it.status = .unchanged
            if it.newSize == 0 { it.newSize = it.oldSize }
            // the file was never replaced, so this run's backup would only take up space
            if previousOutput == nil, let b = it.backup { try? FileManager.default.removeItem(at: b); it.backup = nil }
        } catch {
            let path = it.original.path, msg = error.localizedDescription
            log.error("\(path, privacy: .public): \(msg, privacy: .public)")
            it.status = .failed(msg)
            // a failed first run replaced nothing either
            if previousOutput == nil, let b = it.backup, FileManager.default.fileExists(atPath: path) {
                try? FileManager.default.removeItem(at: b); it.backup = nil
            }
        }
    }

    private func process(_ it: inout Item, input: URL, previousOutput: URL?, makeBackup: Bool) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: input.path) else { throw OptError("File not found") }
        let inSize = fileSize(input)
        it.oldSize = inSize
        // "Optimise: No" still does the conversion, resize or size limit the rule asks for
        if it.options.skipOptimise && !it.options.isTransform && it.options.targetBytes == nil { throw Unchanged() }
        // A watcher job queued before an earlier job on the same file finished would
        // otherwise squeeze Squeeze's own output a second time.
        if it.source == .watcher, previousOutput == nil, Marker.isSet(input) { throw Unchanged() }
        if let what = it.options.pages {
            guard it.kind == .pdf else { throw OptError("Only works on PDFs") }
            (it.output, it.pieces) = try PDFTools.convert(input, to: what)
            let made = it.output.isDirectoryOnDisk ? try fm.contentsOfDirectory(at: it.output, includingPropertiesForKeys: nil) : [it.output]
            it.newSize = made.reduce(0) { $0 + fileSize($1) }
            it.status = .done
            return
        }
        // WhatsApp and voice recorders save audio as .mp4/.m4v with no picture in it:
        // those go through the audio path, keeping their extension.
        var kind = it.kind
        let extracting = it.options.extractAudio
        if extracting != nil {
            guard kind == .video else { throw OptError("Only videos have audio to extract") }
        } else if kind == .video {
            let vi = VideoOptimiser.info(input)
            if !vi.hasVideo {
                guard vi.hasAudio else { throw OptError("No video or audio found") }
                guard !it.options.isTransform else { throw OptError("Audio only · no video to change") }
                guard ["mp4", "m4v", "mov"].contains(normExt(input.pathExtension)) else { throw Unchanged() }
                kind = .audio
            }
        }
        // the original isn't replaced when unlocking or extracting, so it needs no backup
        if it.backup == nil && makeBackup && !it.options.removePassword && extracting == nil { it.backup = try? backup(input) }

        let work = tmpRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        var produced: URL
        let target = it.options.targetBytes
        if it.options.removePassword {
            guard let pw = takePassword(it.id) else { throw OptError("Password needed") }
            produced = try PDFUnlocker.run(input, password: pw, work)
        } else if let format = extracting {
            produced = try AudioOptimiser.extract(input, format, work)
        } else if let t = target, kind != .image, inSize > t {
            // Videos and PDFs aim straight at a computed bitrate / resolution –
            // a normal pass first would waste a full (slow) encode
            produced = try SizeTarget.fit(kind, input, it.options, work, t)
        } else {
            switch kind {
            case .image: produced = try ImageOptimiser.run(input, it.options, work)
            case .video: produced = try VideoOptimiser.run(input, it.options, work)
            case .pdf: produced = try PDFOptimiser.run(input, it.options, work)
            case .audio: produced = try AudioOptimiser.run(input, it.options, work)
            }
            if let t = target, fileSize(produced) > t {
                produced = try SizeTarget.fit(kind, input, it.options, work, t)
            }
        }
        // last point a cancel can take effect: after this the result replaces the file
        try JobProgress.check()
        let newSize = fileSize(produced)
        guard newSize > 0 else { throw OptError("Encoder produced an empty file") }
        if !it.options.isTransform && newSize >= inSize - inSize / 100 {
            // < 1% gain isn't worth a generation of lossy re-encoding
            if let prev = previousOutput, prev != it.original, fm.fileExists(atPath: prev.path) {
                // reprocess of a converted item that didn't help: go back to the original
                try? fm.removeItem(at: prev)
                if let b = it.backup { try Engine.place(copyOf: b, at: it.original) }
                it.output = it.original
            }
            throw Unchanged()
        }

        // Where does the result go?
        let sameExt = normExt(produced.pathExtension) == normExt(it.original.pathExtension)
        var dest: URL
        if let prev = previousOutput, prev != it.original, normExt(prev.pathExtension) == normExt(produced.pathExtension) {
            dest = prev   // re-running a converted / renamed / moved result: replace it where it is
        } else if it.options.keepsOriginal {
            // never replace the original: the cutout / unlocked copy / sound is a new file beside it
            let name = it.original.deletingPathExtension().lastPathComponent
                + (it.options.removePassword ? "-unlocked" : it.options.removeBackground ? "-no-bg" : "")
            dest = Engine.unique(it.original.deletingLastPathComponent().appendingPathComponent(name)
                .appendingPathExtension(produced.pathExtension))
        } else if sameExt {
            dest = it.original
        } else {
            dest = Engine.unique(it.original.deletingPathExtension().appendingPathExtension(produced.pathExtension))
        }
        // a previous conversion (e.g. .heic → .jpg) that is being replaced by a different one
        if let prev = previousOutput, prev != it.original, prev != dest { try? fm.removeItem(at: prev) }

        let attrs = try? fm.attributesOfItem(atPath: (fm.fileExists(atPath: it.original.path) ? it.original : input).path)
        // Always keep the original's permissions, and set them before the result is moved
        // into place: a private (owner-only) file must never become readable by others,
        // not even for a moment.
        if let perms = attrs?[.posixPermissions] {
            try? fm.setAttributes([.posixPermissions: perms], ofItemAtPath: produced.path)
        }
        try Engine.place(moving: produced, at: dest)
        if Prefs.keepDates, let a = attrs {
            var keep: [FileAttributeKey: Any] = [:]
            keep[.creationDate] = a[.creationDate]
            keep[.modificationDate] = a[.modificationDate]
            try? fm.setAttributes(keep, ofItemAtPath: dest.path)
        }
        Marker.set(dest)
        // WAV/AIFF/FLAC → .m4a is a replacement, not a copy: keeping both would cost space,
        // not save it. The original goes to the Trash (and Backups); Restore brings it back.
        if it.kind == .audio, previousOutput == nil || previousOutput == it.original, dest != it.original, fm.fileExists(atPath: it.original.path) {
            try? fm.trashItem(at: it.original, resultingItemURL: nil)
        }
        it.output = dest
        it.newSize = fileSize(dest)
        it.status = .done
        if extracting != nil { it.kind = .audio }   // what its card is about from here on
        if !it.options.keepsOriginal {
            let saved = max(0, it.oldSize - it.newSize)
            if saved > 0 || it.counted != nil {
                Prefs.addSaved(saved - (it.counted ?? 0), files: it.counted == nil ? 1 : 0)
                it.counted = saved
            }
        }
    }

    /// Rename / move / file into monthly folders after the job (rules + screenshots).
    /// Runs even when the file was already optimal, so filing rules always apply.
    private func applyPost(_ it: inout Item) {
        guard let p = it.post else { return }
        switch it.status { case .done, .unchanged: break; default: return }
        let fm = FileManager.default
        if p.trashOriginalAfterConvert, it.status == .done, it.output != it.original, fm.fileExists(atPath: it.original.path) {
            try? fm.trashItem(at: it.original, resultingItemURL: nil)
        }
        let src = it.output
        guard fm.fileExists(atPath: src.path) else { return }
        var dir = src.deletingLastPathComponent()
        if let m = p.moveTo, !m.isEmpty {
            dir = URL(fileURLWithPath: (m as NSString).expandingTildeInPath, isDirectory: true)
        }
        if p.monthlyFolders {
            let df = DateFormatter(); df.dateFormat = "yyyy-MM"
            dir = dir.appendingPathComponent(df.string(from: p.date), isDirectory: true)
        }
        var name = src.deletingPathExtension().lastPathComponent
        if let t = p.renameTemplate, !t.isEmpty {
            name = Template.render(t, original: it.original, app: p.app, date: p.date, kind: it.kind)
        }
        let dest = dir.appendingPathComponent(name).appendingPathExtension(src.pathExtension)
        guard dest.standardizedFileURL != src.standardizedFileURL else { return }
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let final = Engine.unique(dest)
            try fm.moveItem(at: src, to: final)
            Marker.set(final)   // never re-process it, even if it lands in a watched folder
            it.output = final
        } catch {
            let msg = error.localizedDescription
            log.error("post-actions failed: \(msg, privacy: .public)")
        }
    }

    /// Atomic replace: move into a hidden sibling first (handles cross-volume), then rename(2).
    static func place(moving src: URL, at dest: URL) throws {
        let fm = FileManager.default
        let staging = dest.deletingLastPathComponent().appendingPathComponent(".squeeze-\(UUID().uuidString).\(dest.pathExtension)")
        try fm.moveItem(at: src, to: staging)
        if rename(staging.path, dest.path) != 0 {
            let msg = String(cString: strerror(errno))
            try? fm.removeItem(at: staging)
            throw OptError("Couldn't write \(dest.lastPathComponent): \(msg)")
        }
    }

    static func place(copyOf src: URL, at dest: URL) throws {
        let tmp = dest.deletingLastPathComponent().appendingPathComponent(".squeeze-\(UUID().uuidString).\(dest.pathExtension)")
        try FileManager.default.copyItem(at: src, to: tmp)
        if rename(tmp.path, dest.path) != 0 {
            try? FileManager.default.removeItem(at: tmp)
            throw OptError(String(cString: strerror(errno)))
        }
    }

    static func unique(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension().lastPathComponent
        let dir = url.deletingLastPathComponent()
        for i in 2...999 {
            let c = dir.appendingPathComponent("\(base) \(i)").appendingPathExtension(url.pathExtension)
            if !fm.fileExists(atPath: c.path) { return c }
        }
        return dir.appendingPathComponent("\(base) \(UUID().uuidString.prefix(6))").appendingPathExtension(url.pathExtension)
    }

    /// Backups are APFS clones (copyItem uses clonefile), so they're instant and take no
    /// extra disk space until the original is overwritten.
    private func backup(_ url: URL) throws -> URL {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let dir = backupRoot.appendingPathComponent(df.string(from: Date()))
        if !FileManager.default.fileExists(atPath: dir.path) {
            // First backup of a new day: also drop expired ones, since the app can run for
            // weeks without a relaunch. No timer needed.
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            DispatchQueue.global(qos: .background).async { self.pruneBackups() }
        }
        let dest = dir.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(url.lastPathComponent)")
        try FileManager.default.copyItem(at: url, to: dest)
        return dest
    }

    private let launched = Date()

    /// Removes old backups, clipboard temp files and leftovers. Run once at launch.
    func cleanup() {
        pruneBackups()
        let fm = FileManager.default
        // Leftovers from earlier runs only: jobs started since launch are still using theirs
        for d in (try? fm.contentsOfDirectory(at: tmpRoot, includingPropertiesForKeys: [.creationDateKey])) ?? [] {
            let made = (try? d.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if made < launched { try? fm.removeItem(at: d) }
        }
    }

    private func pruneBackups() {
        let fm = FileManager.default
        let keepDays = Prefs.backupDays
        let cutoff = Date().addingTimeInterval(-Double(max(1, keepDays)) * 86400)
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        for dir in (try? fm.contentsOfDirectory(at: backupRoot, includingPropertiesForKeys: nil)) ?? [] {
            if let d = df.date(from: dir.lastPathComponent), d < cutoff { try? fm.removeItem(at: dir) }
        }
        let dayAgo = Date().addingTimeInterval(-86400)
        for f in (try? fm.contentsOfDirectory(at: clipboardDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if m < dayAgo { try? fm.removeItem(at: f) }
        }
    }

    var backupsSize: Int64 {
        let e = FileManager.default.enumerator(at: backupRoot, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
        var total: Int64 = 0
        while let u = e?.nextObject() as? URL {
            total += Int64((try? u.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}

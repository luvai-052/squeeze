import Foundation
import os

let log = Logger(subsystem: "local.squeeze", category: "engine")

enum MediaKind: String {
    case image, video, pdf

    static func of(_ url: URL) -> MediaKind? {
        switch url.pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "jpe", "gif", "heic", "heif", "avif", "webp", "tif", "tiff", "bmp": return .image
        case "mov", "mp4", "m4v", "mkv", "webm", "avi": return .video
        case "pdf": return .pdf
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
            if parts.count == 2, let a = Double(parts[0]), let b = Double(parts[1]), a > 0, b > 0 {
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

    /// A transform is kept even when the file gets bigger (the user asked for it).
    var isTransform: Bool {
        downscale != nil || convert != nil || crop != nil || removeAudio || speed != nil || maxFPS != nil
    }

    static let imageTargets = ["jpg", "png", "heic", "avif", "gif", "webp", "tiff"]
    static let videoTargets = ["mp4", "mov", "gif"]

    func sanitised(for kind: MediaKind, ext: String) -> Options {
        var o = self
        if let c = o.convert {
            let n = normExt(c)
            switch kind {
            case .image: o.convert = Self.imageTargets.contains(n) && n != normExt(ext) ? n : nil
            case .video: o.convert = Self.videoTargets.contains(n) ? n : nil
            case .pdf: o.convert = nil
            }
        }
        if kind != .video { o.removeAudio = false; o.speed = nil; o.maxFPS = nil }
        if kind == .pdf { o.downscale = nil }
        if let d = o.downscale, !(d > 0 && d < 1) { o.downscale = nil }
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

enum Status: Equatable {
    case working, done, unchanged, restored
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

    var savedFraction: Double { oldSize > 0 ? 1 - Double(newSize) / Double(oldSize) : 0 }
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
    var onUpdate: ((Item) -> Void)?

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
    var isBusy: Bool { imageQueue.operationCount + heavyQueue.operationCount > 0 }

    // MARK: - Public API (main thread)

    @discardableResult
    func optimise(_ url: URL, options: Options = Options(), source: Source) -> UUID? {
        guard let kind = MediaKind.of(url) else { return nil }
        let item = Item(id: UUID(), original: url, output: url, kind: kind, source: source,
                        options: options.sanitised(for: kind, ext: url.pathExtension))
        submit(item, input: url, previousOutput: nil)
        return item.id
    }

    /// Re-run with different options, always starting from the original bytes (backup).
    func reprocess(_ id: UUID, options: Options) {
        guard var item = items[id] else { return }
        let input = item.backup.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? item.output
        item.options = options.sanitised(for: item.kind, ext: item.original.pathExtension)
        item.status = .working
        submit(item, input: input, previousOutput: item.output)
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
        } catch {
            it.status = .failed("Restore failed: \(error.localizedDescription)")
        }
        publish(it)
    }

    // MARK: - Sync API (CLI)

    func runSync(_ url: URL, options: Options, makeBackup: Bool) -> Item {
        let kind = MediaKind.of(url) ?? .image
        var it = Item(id: UUID(), original: url, output: url, kind: kind, source: .manual,
                      options: options.sanitised(for: kind, ext: url.pathExtension))
        execute(&it, input: url, previousOutput: nil, makeBackup: makeBackup)
        return it
    }

    // MARK: - Internals

    private func publish(_ it: Item) {
        if items[it.id] == nil {
            order.insert(it.id, at: 0)
            if order.count > 40 { items[order.removeLast()] = nil }
        }
        items[it.id] = it
        onUpdate?(it)
    }

    private func submit(_ item: Item, input: URL, previousOutput: URL?) {
        publish(item)
        let q = item.kind == .image ? imageQueue : heavyQueue
        q.addOperation { [self] in
            var it = item
            self.execute(&it, input: input, previousOutput: previousOutput, makeBackup: Prefs.backups)
            DispatchQueue.main.async { self.publish(it) }
        }
    }

    private func execute(_ it: inout Item, input: URL, previousOutput: URL?, makeBackup: Bool) {
        do {
            try process(&it, input: input, previousOutput: previousOutput, makeBackup: makeBackup)
        } catch is Unchanged {
            it.status = .unchanged
            if it.newSize == 0 { it.newSize = it.oldSize }
        } catch {
            let path = it.original.path, msg = error.localizedDescription
            log.error("\(path, privacy: .public): \(msg, privacy: .public)")
            it.status = .failed(error.localizedDescription)
        }
    }

    private func process(_ it: inout Item, input: URL, previousOutput: URL?, makeBackup: Bool) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: input.path) else { throw OptError("File not found") }
        let inSize = fileSize(input)
        it.oldSize = inSize
        if it.backup == nil && makeBackup { it.backup = try? backup(input) }

        let work = tmpRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        let produced: URL
        switch it.kind {
        case .image: produced = try ImageOptimiser.run(input, it.options, work)
        case .video: produced = try VideoOptimiser.run(input, it.options, work)
        case .pdf: produced = try PDFOptimiser.run(input, it.options, work)
        }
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
        if sameExt {
            dest = it.original
        } else if let prev = previousOutput, prev != it.original, normExt(prev.pathExtension) == normExt(produced.pathExtension) {
            dest = prev
        } else {
            dest = Engine.unique(it.original.deletingPathExtension().appendingPathExtension(produced.pathExtension))
        }
        // a previous conversion (e.g. .heic → .jpg) that is being replaced by a different one
        if let prev = previousOutput, prev != it.original, prev != dest { try? fm.removeItem(at: prev) }

        let attrs = try? fm.attributesOfItem(atPath: (fm.fileExists(atPath: it.original.path) ? it.original : input).path)
        try Engine.place(moving: produced, at: dest)
        if Prefs.keepDates, let a = attrs {
            var keep: [FileAttributeKey: Any] = [:]
            keep[.creationDate] = a[.creationDate]
            keep[.modificationDate] = a[.modificationDate]
            keep[.posixPermissions] = a[.posixPermissions]
            try? fm.setAttributes(keep, ofItemAtPath: dest.path)
        }
        Marker.set(dest)
        it.output = dest
        it.newSize = fileSize(dest)
        it.status = .done
        Prefs.addSaved(it.oldSize - it.newSize)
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
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(url.lastPathComponent)")
        try FileManager.default.copyItem(at: url, to: dest)
        return dest
    }

    /// Removes old backups, clipboard temp files and leftovers. Run once at launch.
    func cleanup() {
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
        for d in (try? fm.contentsOfDirectory(at: tmpRoot, includingPropertiesForKeys: nil)) ?? [] { try? fm.removeItem(at: d) }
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

import AppKit
import ImageIO
import SwiftUI

// MARK: - Share-size presets

struct TargetPreset: Hashable, Identifiable {
    let title: String
    let symbol: String
    let mb: Double
    var id: String { title }
    var bytes: Int64 { Int64(mb * 1_000_000) }
    var label: String { "\(title) · \(mb.formatted()) MB" }

    static var all: [TargetPreset] {
        [
            .init(title: "Discord", symbol: "bubble.left.and.bubble.right.fill", mb: 10),
            .init(title: "WhatsApp", symbol: "message.fill", mb: 16),
            .init(title: "Email", symbol: "envelope.fill", mb: 25),
            .init(title: "Custom", symbol: "slider.horizontal.3", mb: max(0.1, Prefs.d.double(forKey: K.customTargetMB))),
        ]
    }

    /// "10MB", "10 mb", "500KB", "2.5" (MB) → bytes
    static func parse(_ s: String) -> Int64? {
        let t = s.lowercased().replacingOccurrences(of: " ", with: "")
        let mult: Double
        var num = t
        if t.hasSuffix("kb") { mult = 1_000; num.removeLast(2) }
        else if t.hasSuffix("gb") { mult = 1_000_000_000; num.removeLast(2) }
        else if t.hasSuffix("mb") { mult = 1_000_000; num.removeLast(2) }
        else if t.hasSuffix("m") { mult = 1_000_000; num.removeLast() }
        else { mult = 1_000_000 }
        guard let v = Double(num), v * mult >= 1, v * mult < 1e15 else { return nil }   // also rejects inf / nan
        return Int64(v * mult)
    }
}

// MARK: - Size targeting

/// Gets a file under a byte budget in as few encodes as possible: each attempt is aimed
/// using the size of the previous one rather than stepping blindly through settings.
enum SizeTarget {
    static func fit(_ kind: MediaKind, _ input: URL, _ o: Options, _ work: URL, _ target: Int64) throws -> URL {
        switch kind {
        case .image: return try image(input, o, work, target)
        case .video: return try video(input, o, work, target)
        case .pdf: return try pdf(input, o, work, target)
        case .audio: return try audio(input, o, work, target)
        }
    }

    /// Audio size is just bitrate × duration: one encode, aimed with a little headroom.
    static func audio(_ input: URL, _ o: Options, _ work: URL, _ target: Int64) throws -> URL {
        let d = AudioOptimiser.info(input).duration
        guard d > 0 else { throw OptError("Can't read audio length") }
        var opts = o
        opts.targetBytes = nil
        var kbps = Double(target) * 8 * 0.94 / d / 1000
        var out: URL!
        // tags, cover art and container overhead come on top: re-aim if it landed over
        for _ in 0..<3 {
            opts.audioBitrateK = max(24, Int(kbps))
            out = try AudioOptimiser.run(input, opts, work)
            let size = fileSize(out)
            if size <= target || opts.audioBitrateK == 24 { break }
            kbps *= Double(target) / Double(size) * 0.97
        }
        guard fileSize(out) <= target else { throw OptError("Too long to fit in \(formatBytes(target))") }
        return out
    }

    static func image(_ input: URL, _ o: Options, _ work: URL, _ target: Int64) throws -> URL {
        guard let src = CGImageSourceCreateWithURL(input as CFURL, nil),
              let first = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { throw OptError("Can't read image") }
        let animated = CGImageSourceGetCount(src) > 1
        var opts = o
        opts.targetBytes = nil
        let ext = normExt(o.convert ?? input.pathExtension)
        // Lossless formats barely shrink without losing pixels – photos become JPEG,
        // images with transparency stay PNG and are scaled instead.
        if !animated && ["png", "tiff", "bmp"].contains(ext) && !ImageOptimiser.hasAlpha(first) { opts.convert = "jpg" }
        if ["jpg", "heic", "avif", "webp"].contains(normExt(opts.convert ?? ext)) { opts.quality = 0.72 }
        if animated { opts.aggressive = true }

        var scale = o.downscale ?? 1
        var last: Int64 = 0
        for attempt in 0..<7 {
            if attempt > 0 {
                // file size scales roughly with pixel count → scale the sides by √ratio
                let r = Double(target) / Double(max(1, last))
                scale *= max(0.25, min(0.92, r.squareRoot() * 0.95))
            }
            opts.downscale = scale < 0.999 ? scale : nil
            let dir = work.appendingPathComponent("fit\(attempt)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let out = try ImageOptimiser.run(input, opts, dir)
            last = fileSize(out)
            if last <= target { return out }
        }
        throw OptError("Couldn't get it under \(formatBytes(target))")
    }

    static func video(_ input: URL, _ o: Options, _ work: URL, _ target: Int64) throws -> URL {
        let inf = VideoOptimiser.info(input)
        var duration = inf.duration
        if let s = o.speed, s > 0 { duration /= s }
        guard duration > 0.1 else { throw OptError("Can't read the video's length") }
        var opts = o
        opts.targetBytes = nil
        if opts.convert == nil || opts.convert == "mov" { opts.convert = "mp4" }
        let audioK = (o.removeAudio || Prefs.videoRemoveAudio || !inf.hasAudio) ? 0 : 96
        // 8 % headroom for container overhead and encoder overshoot
        var totalK = Double(target) * 8 / duration / 1000 * 0.92

        for attempt in 0..<3 {
            let videoK = Int(totalK) - audioK
            guard videoK >= 120 else {
                throw OptError("Too long to fit in \(formatBytes(target)) – try removing audio or trimming it")
            }
            opts.videoBitrateK = videoK
            // Don't spend a small budget on pixels nobody will see
            opts.maxHeight = videoK >= 5000 ? nil : videoK >= 2500 ? 1080 : videoK >= 1200 ? 720 : videoK >= 600 ? 540 : 360
            let dir = work.appendingPathComponent("fit\(attempt)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let out = try VideoOptimiser.run(input, opts, dir)
            let size = fileSize(out)
            if size <= target { return out }
            totalK *= Double(target) / Double(size) * 0.92
        }
        throw OptError("Couldn't get it under \(formatBytes(target))")
    }

    static func pdf(_ input: URL, _ o: Options, _ work: URL, _ target: Int64) throws -> URL {
        var opts = o
        opts.targetBytes = nil
        // Image bytes scale with dpi², so aim the first pass at √(target / size) of 150 dpi
        let ratio = Double(target) / Double(max(1, fileSize(input)))
        var dpi = Int(max(40, min(150, 150 * ratio.squareRoot() * 0.9)))
        for i in 0..<3 {
            opts.pdfDPI = dpi
            let dir = work.appendingPathComponent("fit\(i)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let out = try PDFOptimiser.run(input, opts, dir)
            let size = fileSize(out)
            if size <= target { return out }
            let next = Int(Double(dpi) * (Double(target) / Double(size)).squareRoot() * 0.9)
            guard next < dpi, next >= 30 else { break }
            dpi = next
        }
        throw OptError("Couldn't get it under \(formatBytes(target)) – the PDF is mostly text or vectors")
    }
}

// MARK: - Rename templates

enum Template {
    static let tokens = ["{name}", "{date}", "{time}", "{app}", "{kind}"]

    static func render(_ t: String, original: URL, app: String?, date: Date, kind: MediaKind) -> String {
        let d = DateFormatter(); d.dateFormat = "yyyy-MM-dd"
        let tm = DateFormatter(); tm.dateFormat = "HH.mm.ss"
        var s = t
        s = s.replacingOccurrences(of: "{name}", with: original.deletingPathExtension().lastPathComponent)
        s = s.replacingOccurrences(of: "{date}", with: d.string(from: date))
        s = s.replacingOccurrences(of: "{time}", with: tm.string(from: date))
        s = s.replacingOccurrences(of: "{kind}", with: kind.rawValue)
        let appName = (app ?? "").trimmingCharacters(in: .whitespaces)
        s = s.replacingOccurrences(of: "{app}", with: appName)
        // tidy separators left dangling by an empty token, and characters Finder can't use
        s = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
        while s.contains("  ") { s = s.replacingOccurrences(of: "  ", with: " ") }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " -–_.·"))
        return s.isEmpty ? original.deletingPathExtension().lastPathComponent : s
    }

    static func preview(_ t: String) -> String {
        render(t, original: URL(fileURLWithPath: "/Screenshot.png"), app: "Safari", date: Date(), kind: .image) + ".png"
    }
}

// MARK: - Screenshots

enum Screenshots {
    /// Where the Screenshot app saves (System → ⌘⇧5 → Options), default Desktop.
    static var folder: String {
        let raw = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location") ?? ""
        let p = (raw as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        if !p.isEmpty, FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue { return p }
        return NSHomeDirectory() + "/Desktop"
    }

    /// The preview in the corner after a capture (on unless turned off in ⌘⇧5 → Options).
    /// While it's showing, macOS hasn't written the file yet.
    static var floatingThumbnail: Bool {
        UserDefaults(suiteName: "com.apple.screencapture")?.object(forKey: "show-thumbnail") as? Bool ?? true
    }

    /// macOS tags its captures with this Spotlight attribute – no guessing from file names.
    static func isScreenshot(_ url: URL) -> Bool {
        let n = getxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, 0)
        if n > 0 { return true }
        let name = url.lastPathComponent
        return MediaKind.of(url) == .image && (name.hasPrefix("Screenshot ") || name.hasPrefix("Screen Shot "))
    }

    static func isRetina(_ url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return false }
        return (p[kCGImagePropertyDPIWidth] as? Double ?? 72) >= 144
    }

    static func plan(for url: URL, app: String?) -> (Options, PostActions?) {
        let d = Prefs.d
        var o = Options()
        if let c = d.string(forKey: K.ssConvert), !c.isEmpty { o.convert = c }
        if d.bool(forKey: K.ssRetina1x) && isRetina(url) { o.downscale = 0.5 }
        var p = PostActions(app: app)
        if d.bool(forKey: K.ssRename) { p.renameTemplate = d.string(forKey: K.ssTemplate) }
        if let m = d.string(forKey: K.ssMoveTo), !m.isEmpty { p.moveTo = m }
        p.monthlyFolders = d.bool(forKey: K.ssMonthly)
        p.copyToClipboard = d.bool(forKey: K.ssCopy)
        p.trashAfterCopy = p.copyToClipboard && d.bool(forKey: K.ssTrashAfterCopy)
        p.trashOriginalAfterConvert = o.convert != nil
        let anything = p.renameTemplate != nil || p.moveTo != nil || p.monthlyFolders || p.copyToClipboard || p.trashOriginalAfterConvert
        return (o, anything ? p : nil)
    }
}

// MARK: - Rules

/// "When a file like this arrives, do that." Checked only when a file event arrives,
/// so rules cost nothing while idle. The first enabled rule that matches wins.
struct Rule: Codable, Identifiable, Hashable {
    var id = UUID()
    var name = "New rule"
    var enabled = true
    // When
    var kind = "any"                 // any | image | video | pdf
    var screenshotsOnly = false
    var folder = ""                  // "" = any watched folder
    var extensions = ""              // "heic, png"
    var minMB: Double = 0
    // Do
    var optimise = true
    var aggressive = false
    var convert = ""                 // "" = keep format
    var downscale: Double = 1        // 1 = keep size
    var targetMB: Double = 0         // 0 = no size target
    var rename = ""                  // template, "" = keep name
    var moveTo = ""
    var monthlyFolders = false
    var copyToClipboard = false

    var mediaKinds: Set<MediaKind> {
        switch kind { case "image": [.image]; case "video": [.video]; case "pdf": [.pdf]; default: [.image, .video, .pdf] }
    }

    func matches(_ url: URL, kind k: MediaKind, folder parent: String, screenshot: Bool) -> Bool {
        guard enabled, mediaKinds.contains(k) else { return false }
        if screenshotsOnly && !screenshot { return false }
        if !folder.isEmpty && FolderWatcher.canonical((folder as NSString).expandingTildeInPath) != parent { return false }
        let exts = extensions.lowercased().split(whereSeparator: { ",; ".contains($0) }).map { normExt(String($0).trimmingCharacters(in: .punctuationCharacters)) }
        if !exts.isEmpty && !exts.contains(normExt(url.pathExtension)) { return false }
        if minMB > 0 && Double(fileSize(url)) < minMB * 1_000_000 { return false }
        return true
    }

    func plan(app: String?) -> (Options, PostActions?) {
        var o = Options()
        o.skipOptimise = !optimise
        o.aggressive = aggressive
        if !convert.isEmpty { o.convert = convert }
        if downscale < 0.999 { o.downscale = downscale }
        if targetMB > 0 { o.targetBytes = Int64(targetMB * 1_000_000) }
        var p = PostActions(app: app)
        if !rename.isEmpty { p.renameTemplate = rename }
        if !moveTo.isEmpty { p.moveTo = moveTo }
        p.monthlyFolders = monthlyFolders
        p.copyToClipboard = copyToClipboard
        p.trashOriginalAfterConvert = o.convert != nil || o.targetBytes != nil
        let anything = p.renameTemplate != nil || p.moveTo != nil || p.monthlyFolders || p.copyToClipboard || p.trashOriginalAfterConvert
        return (o, anything ? p : nil)
    }

    var summary: String {
        var when: [String] = []
        when.append(screenshotsOnly ? "Screenshots" : (kind == "any" ? "Files" : kind == "pdf" ? "PDFs" : kind.capitalized + "s"))
        if !extensions.isEmpty { when.append("(\(extensions))") }
        if minMB > 0 { when.append("over \(minMB.formatted()) MB") }
        when.append(folder.isEmpty ? "in any watched folder" : "in \((folder as NSString).lastPathComponent)")
        var acts: [String] = []
        if !optimise { acts.append("don't optimise") } else if aggressive { acts.append("optimise aggressively") }
        if !convert.isEmpty { acts.append("convert to \(convert.uppercased())") }
        if downscale < 0.999 { acts.append("scale to \(Int(downscale * 100))%") }
        if targetMB > 0 { acts.append("fit under \(targetMB.formatted()) MB") }
        if !rename.isEmpty { acts.append("rename") }
        if !moveTo.isEmpty { acts.append("move to \((moveTo as NSString).lastPathComponent)") }
        if monthlyFolders { acts.append("file by month") }
        if copyToClipboard { acts.append("copy") }
        return when.joined(separator: " ") + " → " + (acts.isEmpty ? "optimise" : acts.joined(separator: ", "))
    }

    static let templates: [(String, Rule)] = [
        ("HEIC photos → JPEG", Rule(name: "HEIC photos to JPEG", kind: "image", extensions: "heic", convert: "jpg")),
        ("Big videos → under 25 MB", Rule(name: "Shrink big videos for sharing", kind: "video", minMB: 25, targetMB: 25)),
        ("File PDFs by month", Rule(name: "File PDFs by month", kind: "pdf", moveTo: "~/Documents/PDFs", monthlyFolders: true)),
        ("Screenshots → JPEG in Pictures", Rule(name: "Screenshots to Pictures", kind: "image", screenshotsOnly: true,
                                                 convert: "jpg", rename: "Screenshot {date} at {time} – {app}",
                                                 moveTo: "~/Pictures/Screenshots")),
    ]
}

final class RulesStore: ObservableObject {
    static let shared = RulesStore()
    @Published var rules: [Rule] = [] { didSet { save() } }
    private var loading = false

    private init() {
        loading = true
        if let data = Prefs.d.data(forKey: K.rules), let r = try? JSONDecoder().decode([Rule].self, from: data) { rules = r }
        loading = false
    }

    private func save() {
        guard !loading, let data = try? JSONEncoder().encode(rules) else { return }
        Prefs.d.set(data, forKey: K.rules)
    }

    func first(matching url: URL, kind: MediaKind, folder: String, screenshot: Bool) -> Rule? {
        rules.first { $0.matches(url, kind: kind, folder: folder, screenshot: screenshot) }
    }

    /// Folders that rules need watched, beyond the ones in Automatic.
    var watchList: [(folder: String, kind: MediaKind)] {
        rules.filter { $0.enabled && !$0.folder.isEmpty }.flatMap { r in
            r.mediaKinds.map { ((r.folder as NSString).expandingTildeInPath, $0) }
        }
    }

    func binding<T>(_ id: UUID, _ kp: WritableKeyPath<Rule, T>, default d: T) -> Binding<T> {
        Binding(get: { self.rules.first { $0.id == id }?[keyPath: kp] ?? d },
                set: { v in if let i = self.rules.firstIndex(where: { $0.id == id }) { self.rules[i][keyPath: kp] = v } })
    }
}

extension URL {
    /// Pasteboard and drag URLs don't always carry a trailing slash, so ask the disk.
    var isDirectoryOnDisk: Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &d) && d.boolValue
            && !NSWorkspace.shared.isFilePackage(atPath: path)
    }
}

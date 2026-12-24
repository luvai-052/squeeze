import Foundation
import IOKit.ps

/// UserDefaults keys. SwiftUI settings views bind to these with @AppStorage.
enum K {
    static let paused = "paused"
    /// Links (squeeze://optimise?path=…) may change files without asking each time
    static let trustLinks = "trustLinks"
    /// Hidden, off by default: squeeze:// links that render panels to a PNG (for testing)
    static let debugHooks = "debugHooks"
    static let pausedUntil = "pausedUntil"
    static let lowImpact = "lowImpact"
    static let pauseOnBattery = "pauseOnBattery"
    static let pauseOnLowPower = "pauseOnLowPower"
    static let imageConcurrency = "imageConcurrency"

    static let clipboardEnabled = "clipboardEnabled"
    static let clipboardFiles = "clipboardFiles"

    static let watchImages = "watchImages"
    static let imageFolders = "imageFolders"
    static let watchVideos = "watchVideos"
    static let videoFolders = "videoFolders"
    static let watchAudio = "watchAudio"
    static let audioFolders = "audioFolders"
    static let maxAudioMB = "maxAudioMB"
    static let audioQuality = "audioQuality"
    static let audioConvertLossless = "audioConvertLossless"
    static let watchPDFs = "watchPDFs"
    static let pdfFolders = "pdfFolders"

    static let maxImageMB = "maxImageMB"
    static let maxVideoMB = "maxVideoMB"
    static let maxPDFMB = "maxPDFMB"

    static let jpegQuality = "jpegQuality"
    static let lossyPNG = "lossyPNG"
    static let stripMetadata = "stripMetadata"
    static let keepDates = "keepDates"

    static let videoCodec = "videoCodec"          // "hevc" | "h264"
    static let videoQuality = "videoQuality"      // VideoToolbox constant quality 1-100
    static let videoRemoveAudio = "videoRemoveAudio"
    static let videoMaxFPS = "videoMaxFPS"        // 0 = no cap

    static let pdfLevel = "pdfLevel"              // ghostscript preset: ebook | printer | screen

    static let showHUD = "showHUD"
    static let hudSeconds = "hudSeconds"
    static let cardDelay = "cardDelay"
    static let autoCopy = "autoCopy"
    static let backups = "backups"
    static let backupDays = "backupDays"
    static let hotkeys = "hotkeys"
    static let dropZone = "dropZone"

    static let rules = "rules"
    static let customTargetMB = "customTargetMB"

    static let ssEnabled = "ssEnabled"
    static let ssRename = "ssRename"
    static let ssTemplate = "ssTemplate"
    static let ssConvert = "ssConvert"            // "" keep | jpg | png | heic
    static let ssRetina1x = "ssRetina1x"
    static let ssCopy = "ssCopy"
    static let ssTrashAfterCopy = "ssTrashAfterCopy"
    static let ssMoveTo = "ssMoveTo"
    static let ssMonthly = "ssMonthly"

    static let savedBytes = "savedBytes"
    static let optimisedCount = "optimisedCount"

    static let autoUpdateCheck = "autoUpdateCheck"
    static let announcedVersion = "announcedVersion"
    static let shareUsage = "shareUsage"
    static let shareAsked = "shareAsked"
    static let usage = "usage"
    static let countedDay = "countedDay"
    static let countedWeek = "countedWeek"
    static let countedMonth = "countedMonth"
}

enum Prefs {
    static let d = UserDefaults.standard

    static func register() {
        let home = NSHomeDirectory()
        d.register(defaults: [
            K.paused: false,
            K.lowImpact: true,
            K.pauseOnBattery: false,
            K.pauseOnLowPower: true,
            K.imageConcurrency: 1,
            K.clipboardEnabled: true,
            K.clipboardFiles: false,
            K.watchImages: true,
            K.imageFolders: "\(home)/Desktop\n\(home)/Downloads",
            K.watchVideos: true,
            K.videoFolders: "\(home)/Desktop",
            K.watchAudio: true,
            K.audioFolders: "\(home)/Desktop\n\(home)/Downloads",
            K.maxAudioMB: 500,
            K.audioQuality: "standard",
            K.audioConvertLossless: true,
            K.watchPDFs: true,
            K.pdfFolders: "\(home)/Downloads",
            K.maxImageMB: 50,
            K.maxVideoMB: 1000,
            K.maxPDFMB: 100,
            K.jpegQuality: 0.80,
            K.lossyPNG: true,
            K.stripMetadata: true,
            K.keepDates: true,
            K.videoCodec: "hevc",
            K.videoQuality: 55,
            K.videoRemoveAudio: false,
            K.videoMaxFPS: 60,
            K.pdfLevel: "ebook",
            K.showHUD: true,
            K.hudSeconds: 6.0,
            K.cardDelay: 1.0,
            K.autoCopy: false,
            K.backups: true,
            K.backupDays: 7,
            K.hotkeys: true,
            K.dropZone: true,
            K.customTargetMB: 5.0,
            K.ssEnabled: true,
            K.ssRename: false,
            K.ssTemplate: "Screenshot {date} at {time} – {app}",
            K.ssConvert: "",
            K.ssRetina1x: false,
            K.ssCopy: false,
            K.ssTrashAfterCopy: false,
            K.ssMoveTo: "",
            K.ssMonthly: false,
            K.savedBytes: 0,
            K.optimisedCount: 0,
            K.autoUpdateCheck: true,
            K.shareUsage: false,
        ])
    }

    static var paused: Bool { get { d.bool(forKey: K.paused) } set { d.set(newValue, forKey: K.paused) } }
    /// When a timed pause ends; nil = paused until resumed by hand (or not paused).
    static var pausedUntil: Date? {
        get { let t = d.double(forKey: K.pausedUntil); return t > 0 ? Date(timeIntervalSince1970: t) : nil }
        set { d.set(newValue?.timeIntervalSince1970 ?? 0, forKey: K.pausedUntil) }
    }

    /// Pause automatic optimisation, for a number of hours or (nil) until resumed.
    static func pause(hours: Double?) {
        pausedUntil = hours.map { Date().addingTimeInterval($0 * 3600) }
        paused = true
    }

    /// "until 18:30", "until tomorrow 09:15", or nil for an open-ended pause
    static var pauseEndText: String? {
        guard paused, let u = pausedUntil else { return nil }
        let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none
        let cal = Calendar.current
        if cal.isDateInToday(u) { return "until \(f.string(from: u))" }
        if cal.isDateInTomorrow(u) { return "until tomorrow \(f.string(from: u))" }
        f.dateStyle = .medium
        return "until \(f.string(from: u))"
    }
    static var lowImpact: Bool { d.bool(forKey: K.lowImpact) }
    static var imageConcurrency: Int { max(1, min(4, d.integer(forKey: K.imageConcurrency))) }
    static var lossyPNG: Bool { d.bool(forKey: K.lossyPNG) }
    static var stripMetadata: Bool { d.bool(forKey: K.stripMetadata) }
    static var keepDates: Bool { d.bool(forKey: K.keepDates) }
    static var jpegQuality: Double { d.double(forKey: K.jpegQuality) }
    static var videoCodec: String { d.string(forKey: K.videoCodec) ?? "hevc" }
    static var videoQuality: Int { d.integer(forKey: K.videoQuality) }
    static var videoRemoveAudio: Bool { d.bool(forKey: K.videoRemoveAudio) }
    static var videoMaxFPS: Int { d.integer(forKey: K.videoMaxFPS) }
    static var pdfLevel: String { d.string(forKey: K.pdfLevel) ?? "ebook" }
    static var audioQuality: String { d.string(forKey: K.audioQuality) ?? "standard" }
    static var audioConvertLossless: Bool { d.bool(forKey: K.audioConvertLossless) }
    static var showHUD: Bool { d.bool(forKey: K.showHUD) }
    static var hudSeconds: Double { max(2, d.double(forKey: K.hudSeconds)) }
    /// How long after a file is saved its card appears (files found automatically only)
    static var cardDelay: Double { min(5, max(0.5, d.double(forKey: K.cardDelay))) }
    static var autoCopy: Bool { d.bool(forKey: K.autoCopy) }
    static var backups: Bool { d.bool(forKey: K.backups) }
    static var backupDays: Int { d.integer(forKey: K.backupDays) }

    static func folders(_ key: String) -> [String] {
        (d.string(forKey: key) ?? "")
            .split(separator: "\n")
            .map { ($0.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath }
            .filter { !$0.isEmpty }
    }

    static func maxBytes(for kind: MediaKind) -> Int64 {
        let mb: Int
        switch kind {
        case .image: mb = d.integer(forKey: K.maxImageMB)
        case .video: mb = d.integer(forKey: K.maxVideoMB)
        case .pdf: mb = d.integer(forKey: K.maxPDFMB)
        case .audio: mb = d.integer(forKey: K.maxAudioMB)
        }
        return Int64(max(1, mb)) * 1_000_000
    }

    private static let savedLock = NSLock()
    /// Called from both job queues at once, hence the lock. Negative when a file is restored.
    static func addSaved(_ bytes: Int64, files: Int) {
        savedLock.lock(); defer { savedLock.unlock() }
        d.set(max(0, d.integer(forKey: K.savedBytes) + Int(bytes)), forKey: K.savedBytes)
        d.set(max(0, d.integer(forKey: K.optimisedCount) + files), forKey: K.optimisedCount)
    }
}

/// Decides whether *automatic* work (folder watching, clipboard) should be skipped
/// right now. Checked only when an event arrives, so it costs nothing while idle.
enum Power {
    static func onBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        else { return false }
        return type == kIOPSBatteryPowerValue
    }

    /// `kind == nil` asks about automatic work in general (e.g. for the menu).
    /// Low Power Mode only defers everything but images; images are cheap.
    static func shouldDeferAutomatic(_ kind: MediaKind? = nil) -> Bool {
        if Prefs.paused { return true }
        let pi = ProcessInfo.processInfo
        if Prefs.d.bool(forKey: K.pauseOnLowPower) && pi.isLowPowerModeEnabled && kind != .image { return true }
        if pi.thermalState == .serious || pi.thermalState == .critical { return true }
        if Prefs.d.bool(forKey: K.pauseOnBattery) && onBattery() { return true }
        return false
    }
}

func formatBytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}

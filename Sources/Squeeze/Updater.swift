import AppKit
import CryptoKit
import SwiftUI

/// Where updates come from. With no public key, all of this is off and nothing is ever sent.
enum UpdateConfig {
    static var server = "https://squeeze-api.luvai.dev"
    /// Ed25519 key that every update must be signed with (`node server/release.mjs public-key`).
    /// The private half is never on the server, so a hacked server can't send out an app.
    static var publicKey = "cvCoPQTQRK8+pF7uGBg8pYySnrHG2SsK5I6eS/hz4uE="
    static var downloads = "https://github.com/luvai-052/squeeze/releases/download/"
    static let releases = URL(string: "https://github.com/luvai-052/squeeze/releases/latest")!
    static var enabled: Bool { !publicKey.isEmpty }
}

struct AppUpdate: Decodable {
    let version: String, minOS: String, url: String, sha256: String, notes: String
    let size: Int
    let arch: [String]
}

/// A small request every few hours: "is there an update?". It carries the app version, macOS version and
/// chip, and whether it's this Mac's first check of the day, week and month. Those yes/no flags are
/// how Macs are counted without giving them an ID. Usage totals go along only if the user agreed.
/// Main thread only, apart from the work inside `install`.
final class Updater {
    static let shared = Updater()
    private(set) var available: AppUpdate?
    private(set) var installing = false
    private var checking = false
    private var scheduler: NSBackgroundActivityScheduler?
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral   // no cookies or cache
        c.timeoutIntervalForRequest = 30
        c.httpAdditionalHeaders = ["User-Agent": "Squeeze"]
        return URLSession(configuration: c)
    }()

    // MARK: Schedule

    /// macOS picks a cheap moment for the check, so there's no timer of our own.
    func start() {
        guard UpdateConfig.enabled else { return }
        let s = NSBackgroundActivityScheduler(identifier: "local.squeeze.update-check")
        s.repeats = true
        s.interval = 4 * 3600
        s.tolerance = 3600
        s.qualityOfService = .background
        s.schedule { done in onMain { Updater.shared.checkQuietly() }; done(.finished) }
        scheduler = s
        // after launch work has settled
        Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { _ in
            Updater.shared.askAboutSharing()
            Updater.shared.checkQuietly()
        }
    }

    private func checkQuietly() {
        guard Prefs.d.bool(forKey: K.autoUpdateCheck) else { return }
        check(manual: false)
    }

    // MARK: Check

    struct Periods: Equatable {
        let day: String, week: String, month: String
        init(_ date: Date) {
            var c = Calendar(identifier: .iso8601)
            c.timeZone = TimeZone(identifier: "UTC")!
            let p = c.dateComponents([.year, .month, .day, .weekOfYear, .yearForWeekOfYear], from: date)
            day = String(format: "%04d-%02d-%02d", p.year!, p.month!, p.day!)
            week = String(format: "%04d-W%02d", p.yearForWeekOfYear!, p.weekOfYear!)
            month = String(format: "%04d-%02d", p.year!, p.month!)
        }
    }

    static var arch: String {
        #if arch(arm64)
        "arm64"
        #else
        "x86_64"
        #endif
    }

    /// `done` gets an error message, or nil if the check worked.
    func check(manual: Bool, done: ((String?) -> Void)? = nil) {
        guard UpdateConfig.enabled, !checking, let url = URL(string: UpdateConfig.server + "/v1/check") else { return }
        checking = true
        let d = Prefs.d, now = Periods(Date())
        let firstToday = d.string(forKey: K.countedDay) != now.day
        // usage goes along once a day
        let share = firstToday && d.bool(forKey: K.shareUsage)
        let sent = share ? Usage.pending : [:]
        var body: [String: Any] = [
            "version": appVersion,
            "os": String(ProcessInfo.processInfo.operatingSystemVersion.majorVersion),
            "arch": Self.arch,
            "new": d.string(forKey: K.countedDay) == nil,
            "day": firstToday,
            "week": d.string(forKey: K.countedWeek) != now.week,
            "month": d.string(forKey: K.countedMonth) != now.month,
        ]
        if share { body["usage"] = sent }
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try? JSONSerialization.data(withJSONObject: body)

        session.dataTask(with: r) { data, response, error in
            onMain {
                self.checking = false
                guard let data, (response as? HTTPURLResponse)?.statusCode == 200 else {
                    done?(error?.localizedDescription ?? "The update server didn't answer properly.")
                    return
                }
                // counted: don't report the same day or the same usage again
                d.set(now.day, forKey: K.countedDay)
                d.set(now.week, forKey: K.countedWeek)
                d.set(now.month, forKey: K.countedMonth)
                Usage.remove(sent)
                self.available = Self.verified(data)
                done?(nil)
                if !manual, let u = self.available, d.string(forKey: K.announcedVersion) != u.version {
                    d.set(u.version, forKey: K.announcedVersion)
                    UpdateCard.show(u)
                }
            }
        }.resume()
    }

    private struct Reply: Decodable {
        struct Signed: Decodable { let payload: String, sig: String }
        let update: Signed?
    }

    /// The offered update, if it's signed with our key, newer than this app and runs on this Mac.
    static func verified(_ data: Data) -> AppUpdate? {
        guard let signed = (try? JSONDecoder().decode(Reply.self, from: data))?.update,
              let keyData = Data(base64Encoded: UpdateConfig.publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let sig = Data(base64Encoded: signed.sig) else { return nil }
        let payload = Data(signed.payload.utf8)
        guard key.isValidSignature(sig, for: payload) else {
            log.error("update ignored: bad signature")
            return nil
        }
        guard let u = try? JSONDecoder().decode(AppUpdate.self, from: payload),
              isNewer(u.version, than: appVersion),
              u.arch.contains(arch), u.url.hasPrefix(UpdateConfig.downloads) else { return nil }
        let v = ProcessInfo.processInfo.operatingSystemVersion
        guard !isNewer(u.minOS, than: "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)") else { return nil }
        return u
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        a.compare(b, options: .numeric) == .orderedDescending
    }

    // MARK: Install

    /// The full window, with what's new. Only opened by the user.
    func offer(_ u: AppUpdate) {
        UpdateCard.hide()
        Prefs.d.set(u.version, forKey: K.announcedVersion)
        let a = NSAlert()
        a.messageText = "Squeeze \(u.version) is available"
        a.informativeText = "You have \(appVersion).\n\n\(u.notes)"
        a.addButton(withTitle: "Update and Relaunch")
        a.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn { installAndRelaunch(u) }
    }

    func installAndRelaunch(_ u: AppUpdate) {
        guard !installing else { return }
        UpdateCard.hide()
        guard !Engine.shared.isBusy else {
            tell("Squeeze is still compressing", "Update once the current files are done.")
            return
        }
        installing = true
        install(u, over: Bundle.main.bundleURL) { error in
            self.installing = false
            if let error {
                log.error("update failed: \(error, privacy: .public)")
                if self.tell("Squeeze couldn't update", error + "\n\nYour current version is unchanged.", "Download by Hand") {
                    NSWorkspace.shared.open(UpdateConfig.releases)
                }
            } else {
                self.relaunchWhenIdle()
            }
        }
    }

    /// Downloads, checks and swaps in the new app. The old one is only replaced by a copy that
    /// has passed every check, and in one step.
    func install(_ u: AppUpdate, over app: URL, done: @escaping (String?) -> Void) {
        guard !app.path.contains("/AppTranslocation/"), FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path) else {
            return done("Move Squeeze to your Applications folder, open it from there and try again.")
        }
        guard let url = URL(string: u.url) else { return done("The download address is wrong.") }
        session.downloadTask(with: url) { file, response, error in
            var failure: String?
            let fm = FileManager.default
            do {
                guard let file, (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw OptError(error?.localizedDescription ?? "The download failed.")
                }
                guard fileSize(file) == Int64(u.size) else { throw OptError("The download is incomplete or has changed.") }
                let digest = SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
                guard digest == u.sha256 else { throw OptError("The download is incomplete or has changed.") }

                // on the app's own disk, so the swap is a rename
                let dir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
                defer { try? fm.removeItem(at: dir) }
                guard try Tools.run("/usr/bin/ditto", ["-x", "-k", file.path, dir.path], timeout: 120).status == 0 else {
                    throw OptError("The download couldn't be unpacked.")
                }
                let new = dir.appendingPathComponent("Squeeze.app")
                guard try Tools.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", new.path], timeout: 60).status == 0 else {
                    throw OptError("The new version is damaged.")
                }
                let info = NSDictionary(contentsOf: new.appendingPathComponent("Contents/Info.plist"))
                guard info?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
                      info?["CFBundleShortVersionString"] as? String == u.version else {
                    throw OptError("The download isn't the version it should be.")
                }
                _ = try fm.replaceItemAt(app, withItemAt: new, options: .usingNewMetadataOnly)
            } catch let e {
                failure = e.localizedDescription
            }
            onMain { done(failure) }
        }.resume()
    }

    /// A file may have arrived during the download: let it finish first.
    private func relaunchWhenIdle() {
        guard !Engine.shared.isBusy else {
            Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { _ in self.relaunchWhenIdle() }
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; open \"$2\"", "sh",
                       "\(ProcessInfo.processInfo.processIdentifier)", Bundle.main.bundleURL.path]
        do { try p.run() } catch { return }   // the new version starts next time Squeeze is opened
        NSApp.terminate(nil)
    }

    // MARK: Asking

    func checkNow() {
        check(manual: true) { error in
            if let error { self.tell("Couldn't check for updates", error) }
            else if let u = self.available { self.offer(u) }
            else { self.tell("Squeeze is up to date", "You have the latest version, \(appVersion).") }
        }
    }

    private func askAboutSharing() {
        guard !Prefs.d.bool(forKey: K.shareAsked) else { return }
        Prefs.d.set(true, forKey: K.shareAsked)
        let a = NSAlert()
        a.messageText = "Help improve Squeeze?"
        a.informativeText = "Squeeze can share anonymous totals once a day, such as “12 images, 3 converted, 40 MB saved”. "
            + "Never your files, their names or anything that identifies you.\n\nYou can change this in Settings → General."
        // no Return key: sharing has to be a deliberate click
        a.addButton(withTitle: "Share Totals").keyEquivalent = ""
        a.addButton(withTitle: "Don't Share")
        NSApp.activate(ignoringOtherApps: true)
        Prefs.d.set(a.runModal() == .alertFirstButtonReturn, forKey: K.shareUsage)
    }

    @discardableResult
    private func tell(_ title: String, _ text: String, _ action: String? = nil) -> Bool {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        if let action { a.addButton(withTitle: action) }
        a.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        return a.runModal() == .alertFirstButtonReturn && action != nil
    }
}

/// Runs on the main run loop, not the main dispatch queue: an alert opened from a dispatch block
/// would hold up that queue, and with it every compression result, until it's answered.
private func onMain(_ work: @escaping () -> Void) {
    RunLoop.main.perform(inModes: [.common], block: work)
    CFRunLoopWakeUp(CFRunLoopGetMain())
}

/// Totals waiting for the next daily check. Kept only while the user shares usage. Main thread only.
enum Usage {
    static var pending: [String: Int] { Prefs.d.dictionary(forKey: K.usage) as? [String: Int] ?? [:] }

    static func record(_ item: Item) {
        guard UpdateConfig.enabled, Prefs.d.bool(forKey: K.shareUsage) else { return }
        var add: [String: Int] = [:]
        switch item.status {
        case .done:
            if item.options.extractAudio == nil { add["files_\(item.kind)"] = 1 }
            if !item.options.keepsOriginal { add["saved_kb"] = max(0, Int((item.oldSize - item.newSize) / 1000)) }
            switch item.source {
            case .watcher: add["from_automatic"] = 1
            case .clipboard, .clipboardFile: add["from_clipboard"] = 1
            case .manual: add["from_manual"] = 1
            }
            let o = item.options
            for (name, used) in [("convert", o.convert != nil), ("crop", o.crop != nil), ("downscale", o.downscale != nil),
                                 ("fit", o.targetBytes != nil), ("remove_bg", o.removeBackground), ("speed", o.speed != nil),
                                 ("mute", o.removeAudio), ("aggressive", o.aggressive),
                                 ("extract_audio", o.extractAudio != nil)] where used {
                add["action_\(name)"] = 1
            }
        case .failed: add["failed_\(item.kind)"] = 1
        default: return
        }
        Prefs.d.set(pending.merging(add, uniquingKeysWith: +), forKey: K.usage)
    }

    /// Takes off what was sent, keeping anything counted while the request was running.
    static func remove(_ sent: [String: Int]) {
        guard !sent.isEmpty else { return }
        Prefs.d.set(pending.merging(sent) { $0 - $1 }.filter { $0.value > 0 }, forKey: K.usage)
    }
}

/// A small card under the menu bar, shown once per new version. It never takes the keyboard, so
/// typing can't press its buttons by accident. Later, the update waits in the menu.
enum UpdateCard {
    private static var panel: FloatingPanel?

    static func show(_ u: AppUpdate) {
        guard let screen = NSScreen.main else { return }
        let size = NSSize(width: 320, height: 104)
        let p = panel ?? FloatingPanel(size: size)
        p.contentView = NSHostingView(rootView: UpdateCardView(version: u.version, whatsNew: { Updater.shared.offer(u) },
                                                               update: { Updater.shared.installAndRelaunch(u) }))
        let vf = screen.visibleFrame
        p.setFrame(NSRect(x: vf.maxX - size.width - 8, y: vf.maxY - size.height - 8, width: size.width, height: size.height), display: true)
        p.orderFrontRegardless()
        panel = p
    }

    static func hide() { panel?.orderOut(nil); panel = nil }
}

struct UpdateCardView: View {
    let version: String
    let whatsNew: () -> Void
    let update: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(brand)
                Text("Squeeze \(version) is available").font(.system(size: 13, weight: .semibold))
            }
            HStack(spacing: Space.s) {
                Button("Update", action: update).buttonStyle(.borderedProminent).tint(brand)
                Button("What's New", action: whatsNew)
                Spacer()
                Button("Later") { UpdateCard.hide() }.buttonStyle(.borderless)
            }
        }
        .padding(Space.l)
        .frame(width: 304)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.08)))
        .padding(Space.s)
    }
}

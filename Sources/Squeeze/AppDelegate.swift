import AppKit
import SwiftUI
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let clipboard = ClipboardWatcher()
    private let folders = FolderWatcher()
    private let drags = DragWatcher()
    private var settingsWindow: NSWindow?
    private var configSignature = ""
    /// One-shot timer that ends a timed pause (nothing runs while there's no timed pause)
    private var resumeTimer: Timer?
    /// "realpath|kind" pairs from Settings → Automatic (rules and screenshots add their own folders)
    private var plainWatch: Set<String> = []
    private var prefsDebounce: DispatchWorkItem?

    func applicationDidFinishLaunching(_ note: Notification) {
        Tools.refresh()
        DispatchQueue.global(qos: .background).async { Engine.shared.cleanup() }

        Engine.shared.onUpdate = { [weak self] item in self?.handleUpdate(item) }
        folders.onFile = { [weak self] url, app in self?.handleArrival(url, app: app) }
        drags.onDragStart = { DropZone.shared.show($0) }
        drags.onDragEnd = { DropZone.shared.hide() }

        // Nothing can be copied or dragged while the display sleeps or the screen is locked,
        // so the clipboard check and drag watcher stop entirely until it wakes.
        let ws = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.clipboard.stop(); self?.drags.stop() }
        }
        for n in [NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.applyConfig(force: true) }
        }

        setupStatusItem()
        setupKeys()
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        Updater.shared.start()
        applyConfig(force: true)
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.prefsDebounce?.cancel()
            let w = DispatchWorkItem { self?.applyConfig(force: false) }
            self?.prefsDebounce = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings(); return false
    }

    /// Size/marker/power checks for automatic (non-user-initiated) work.
    static func autoAllowed(_ url: URL) -> Bool {
        guard let kind = MediaKind.of(url), !Power.shouldDeferAutomatic(kind), !Marker.isSet(url) else { return false }
        return fileSize(url) <= Prefs.maxBytes(for: kind)
    }

    /// A new file landed in a watched folder: rules first, then the screenshot workflow,
    /// then plain optimisation if that folder is watched for this kind of file.
    private func handleArrival(_ url: URL, app: String?) {
        guard let kind = MediaKind.of(url), AppDelegate.autoAllowed(url),
              !Engine.shared.isActive(url) else { return }
        let parent = FolderWatcher.canonical(url.deletingLastPathComponent().path)
        let shot = kind == .image && Screenshots.isScreenshot(url)
        if let rule = RulesStore.shared.first(matching: url, kind: kind, folder: parent, screenshot: shot) {
            let (o, p) = rule.plan(app: app)
            Engine.shared.optimise(url, options: o, source: .watcher, post: p, urgent: shot)
        } else if shot && Prefs.d.bool(forKey: K.ssEnabled) && parent == FolderWatcher.canonical(Screenshots.folder) {
            let (o, p) = Screenshots.plan(for: url, app: app)
            Engine.shared.optimise(url, options: o, source: .watcher, post: p, urgent: true)
        } else if plainWatch.contains("\(parent)|\(kind)") {
            Engine.shared.optimise(url, source: .watcher)
        }
    }

    // MARK: Config

    /// Ends a timed pause that's due, and schedules the end of one that isn't yet. Also runs
    /// on wake, since a timer doesn't count time while the Mac sleeps.
    private func checkPauseTimer() {
        resumeTimer?.invalidate(); resumeTimer = nil
        guard Prefs.paused else {
            if Prefs.pausedUntil != nil { Prefs.pausedUntil = nil }   // resumed by hand
            return
        }
        guard let until = Prefs.pausedUntil else { return }
        if until <= Date() {
            Prefs.pausedUntil = nil
            Prefs.paused = false
            return
        }
        let t = Timer(fire: until, interval: 0, repeats: false) { [weak self] _ in self?.applyConfig(force: true) }
        t.tolerance = 30
        RunLoop.main.add(t, forMode: .common)
        resumeTimer = t
    }

    private func applyConfig(force: Bool) {
        checkPauseTimer()
        let d = Prefs.d
        var watch: [(folder: String, kind: MediaKind)] = []
        if d.bool(forKey: K.watchImages) { watch += Prefs.folders(K.imageFolders).map { ($0, .image) } }
        if d.bool(forKey: K.watchVideos) { watch += Prefs.folders(K.videoFolders).map { ($0, .video) } }
        if d.bool(forKey: K.watchPDFs) { watch += Prefs.folders(K.pdfFolders).map { ($0, .pdf) } }
        if d.bool(forKey: K.watchAudio) { watch += Prefs.folders(K.audioFolders).map { ($0, .audio) } }
        plainWatch = Set(watch.map { "\(FolderWatcher.canonical($0.folder))|\($0.kind)" })
        if d.bool(forKey: K.ssEnabled) { watch.append((Screenshots.folder, .image)) }
        watch += RulesStore.shared.watchList
        let paused = Prefs.paused
        let sig = [watch.map { "\($0.folder)|\($0.kind)" }.joined(separator: ","),
                   "\(paused)", "\(d.bool(forKey: K.clipboardEnabled))", "\(d.bool(forKey: K.hotkeys))",
                   "\(d.bool(forKey: K.dropZone))", "\(Prefs.lowImpact)", "\(Prefs.imageConcurrency)"].joined(separator: "#")
        updateIcon()
        guard force || sig != configSignature else { return }
        configSignature = sig

        Engine.shared.applyPrefs()
        // When paused, watchers are fully stopped – zero wake-ups.
        if paused { folders.stop() } else { folders.start(watch) }
        if !paused && d.bool(forKey: K.clipboardEnabled) { clipboard.start() } else { clipboard.stop() }
        if d.bool(forKey: K.dropZone) { drags.start() } else { drags.stop() }
        if d.bool(forKey: K.hotkeys) {
            HotKeys.register([
                1: { [weak self] in self?.clipboard.optimiseNow(Options()) },
                2: { [weak self] in self?.clipboard.optimiseNow(Options(aggressive: true)) },
                3: { [weak self] in self?.clipboard.optimiseNow(Options(downscale: 0.5)) },
                4: { [weak self] in self?.restoreLast() },
                5: { [weak self] in self?.togglePause() },
            ])
        } else {
            HotKeys.unregisterAll()
        }
    }

    // MARK: Results

    private func handleUpdate(_ item: Item) {
        Batches.shared.update(item)
        Usage.record(item)
        if item.batch == nil { HUD.shared.update(item) }
        updateIcon()
        if let p = item.post, p.copyToClipboard, item.status == .done || item.status == .unchanged {
            var url = item.output
            if p.trashAfterCopy {
                // The file stays pasteable from the Trash; the Desktop stays clean.
                var trashed: NSURL?
                if (try? FileManager.default.trashItem(at: url, resultingItemURL: &trashed)) != nil, let t = trashed as URL? { url = t }
            }
            Clipboard.write(url)
            return
        }
        guard item.status == .done, item.batch == nil else { return }
        // Don't overwrite something the user copied while this was running
        let pb = NSPasteboard.general
        let ours = item.source == .clipboard
            && (pb.changeCount == item.clipboardCount || pb.types?.contains(Clipboard.marker) == true)
        if ours || Prefs.autoCopy { Clipboard.write(item.output) }
    }

    private func restoreLast() {
        if let it = Engine.shared.recent.first(where: { $0.backup != nil && $0.status == .done }) {
            Engine.shared.restore(it.id)
        }
    }

    private func togglePause() {
        if Prefs.paused { Prefs.paused = false } else { Prefs.pause(hours: nil) }
        applyConfig(force: true)
    }

    // MARK: Status item

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()
    }

    /// Never shown (Squeeze has no menu bar of its own), but it's what makes ⌘C, ⌘V, ⌘Z, ⌘A
    /// and ⌘W work in Squeeze's windows, such as pasting a password.
    private func setupKeys() {
        let edit = NSMenu()
        for (title, sel, key) in [("Undo", "undo:", "z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"),
                                  ("Select All", "selectAll:", "a"), ("Close", "performClose:", "w")] {
            edit.addItem(NSMenuItem(title: title, action: Selector((sel)), keyEquivalent: key))
        }
        let main = NSMenu()
        main.addItem(NSMenuItem())   // the app menu's place
        let item = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        item.submenu = edit
        main.addItem(item)
        NSApp.mainMenu = main
    }

    private enum IconState { case idle, busy, paused }
    private var iconState: IconState?
    private lazy var menuBarIcons: [IconState: NSImage] = {
        // The mark ships as 18 pt template PNGs (@1x/@2x/@3x), so macOS tints it for light,
        // dark and tinted menu bars. Busy and paused are drawn on top of it once, here.
        let base = NSImage(named: "MenuBarIcon")
            ?? NSImage(systemSymbolName: "arrow.down.right.and.arrow.up.left.circle", accessibilityDescription: nil)!
        let size = NSSize(width: 18, height: 18)
        func make(_ overlay: ((NSRect) -> Void)?) -> NSImage {
            let img = NSImage(size: size, flipped: false) { r in
                base.draw(in: r)
                overlay?(r)
                return true
            }
            img.isTemplate = true
            img.accessibilityDescription = "Squeeze"
            return img
        }
        // a small badge in the bottom-right corner, cut out of the mark so it reads clearly
        func badge(_ draw: @escaping (NSRect) -> Void) -> (NSRect) -> Void {
            return { r in
                let b = NSRect(x: r.maxX - 6, y: r.minY, width: 6, height: 6)
                NSGraphicsContext.current?.compositingOperation = .clear
                NSBezierPath(ovalIn: b.insetBy(dx: -0.9, dy: -0.9)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                NSColor.black.setFill(); NSColor.black.setStroke()
                draw(b)
            }
        }
        return [
            .idle: make(nil),
            .busy: make(badge { b in NSBezierPath(ovalIn: b.insetBy(dx: 0.5, dy: 0.5)).fill() }),
            .paused: make(badge { b in
                NSBezierPath(rect: NSRect(x: b.minX + 0.8, y: b.minY + 0.5, width: 1.6, height: 5)).fill()
                NSBezierPath(rect: NSRect(x: b.maxX - 2.4, y: b.minY + 0.5, width: 1.6, height: 5)).fill()
            }),
        ]
    }()

    private func updateIcon() {
        let state: IconState = Prefs.paused ? .paused : (Engine.shared.isBusy ? .busy : .idle)
        guard state != iconState, let button = statusItem?.button else { return }
        iconState = state
        button.image = menuBarIcons[state]
        button.appearsDisabled = state == .paused
        button.toolTip = state == .paused ? "Squeeze – paused" : "Squeeze"
    }

    /// Menu is built only when opened – nothing updates in the background.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if Updater.shared.installing {
            let i = NSMenuItem(title: "Updating Squeeze…", action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
            menu.addItem(.separator())
        } else if let u = Updater.shared.available {
            add(menu, "Update to Squeeze \(u.version)…", #selector(menuUpdate))
            menu.addItem(.separator())
        }
        let saved = Int64(Prefs.d.integer(forKey: K.savedBytes))
        let count = Prefs.d.integer(forKey: K.optimisedCount)
        let header = NSMenuItem(title: "Saved \(formatBytes(saved)) across \(count) files", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        if Prefs.paused {
            let info = NSMenuItem(title: "Paused " + (Prefs.pauseEndText ?? "until you resume"), action: nil, keyEquivalent: "")
            info.isEnabled = false
            menu.addItem(info)
            add(menu, "Resume automatic optimisation", #selector(menuTogglePause))
        } else {
            let sub = NSMenu()
            for (title, hours) in [("For 1 hour", 1.0), ("For 8 hours", 8.0), ("For 24 hours", 24.0)] {
                let mi = NSMenuItem(title: title, action: #selector(menuPauseFor(_:)), keyEquivalent: "")
                mi.representedObject = hours
                mi.target = self
                sub.addItem(mi)
            }
            sub.addItem(.separator())
            let open = NSMenuItem(title: "Until I resume", action: #selector(menuTogglePause), keyEquivalent: "")
            open.target = self
            sub.addItem(open)
            let pause = NSMenuItem(title: "Pause automatic optimisation", action: nil, keyEquivalent: "")
            pause.submenu = sub
            menu.addItem(pause)
        }
        if !Prefs.paused && Power.shouldDeferAutomatic() {
            let imagesToo = Power.shouldDeferAutomatic(.image)
            let i = NSMenuItem(title: imagesToo ? "Waiting – battery / thermal limits" : "Low Power Mode – only images are optimised",
                               action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }
        menu.addItem(.separator())
        add(menu, "Optimise clipboard  ⌃⇧C", #selector(menuClipboard))
        add(menu, "Optimise clipboard aggressively  ⌃⇧A", #selector(menuClipboardAggressive))
        add(menu, "Downscale clipboard 50%  ⌃⇧D", #selector(menuClipboardDownscale))
        let fit = NSMenu()
        for t in TargetPreset.all {
            let mi = NSMenuItem(title: t.label, action: #selector(menuFitClipboard(_:)), keyEquivalent: "")
            mi.representedObject = t.bytes
            mi.target = self
            fit.addItem(mi)
        }
        let fitItem = NSMenuItem(title: "Fit clipboard for", action: nil, keyEquivalent: "")
        fitItem.submenu = fit
        menu.addItem(fitItem)
        menu.addItem(.separator())
        add(menu, "Optimise files…", #selector(menuOpenFiles))
        add(menu, "Optimise files aggressively…", #selector(menuOpenFilesAggressive))
        add(menu, "Optimise a whole folder…", #selector(menuOpenFolder))
        add(menu, "Trim or join videos…", #selector(menuVideoTools))
        add(menu, "PDF tools…", #selector(menuPDFTools))
        add(menu, "Remove PDF password…", #selector(menuRemovePassword))
        if let b = Batches.shared.active, !b.isDone {
            let i = NSMenuItem(title: "Bulk: \(b.finished) of \(b.total) done – Stop", action: #selector(menuStopBatch), keyEquivalent: "")
            i.target = self
            menu.addItem(i)
        }

        let recent = Engine.shared.recent.prefix(10)
        if !recent.isEmpty {
            menu.addItem(.separator())
            let sub = NSMenu()
            for it in recent {
                let pct = it.status == .done && !it.options.keepsOriginal ? " (\(it.changeText))" : ""
                let mi = NSMenuItem(title: it.output.lastPathComponent + pct, action: #selector(menuReveal(_:)), keyEquivalent: "")
                mi.representedObject = it.output
                mi.target = self
                sub.addItem(mi)
            }
            let r = NSMenuItem(title: "Recent", action: nil, keyEquivalent: "")
            r.submenu = sub
            menu.addItem(r)
            add(menu, "Restore last original  ⌃⇧R", #selector(menuRestoreLast))
        }
        menu.addItem(.separator())
        add(menu, "About Squeeze", #selector(menuAbout))
        if UpdateConfig.enabled { add(menu, "Check for updates…", #selector(menuCheckUpdates)) }
        add(menu, "More apps at luvai.dev…", #selector(menuMakerSite))
        let s = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        s.target = self
        menu.addItem(s)
        menu.addItem(NSMenuItem(title: "Quit Squeeze", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func add(_ menu: NSMenu, _ title: String, _ sel: Selector) {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.target = self
        menu.addItem(i)
    }

    @objc private func menuUpdate() { if let u = Updater.shared.available { Updater.shared.offer(u) } }
    @objc private func menuCheckUpdates() { Updater.shared.checkNow() }
    @objc private func menuTogglePause() { togglePause() }
    @objc private func menuMakerSite() { NSWorkspace.shared.open(makerURL) }
    @objc private func menuAbout() {
        let credits = NSMutableAttributedString(string: "Built by ", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        credits.append(NSAttributedString(string: "luvai.dev", attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .link: makerURL]))
        credits.append(NSAttributedString(string: " – find more apps there.", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
        let para = NSMutableParagraphStyle(); para.alignment = .center
        credits.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: credits.length))
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }
    @objc private func menuPauseFor(_ sender: NSMenuItem) {
        guard let h = sender.representedObject as? Double else { return }
        Prefs.pause(hours: h)
        applyConfig(force: true)
    }
    @objc private func menuClipboard() { clipboard.optimiseNow(Options()) }
    @objc private func menuClipboardAggressive() { clipboard.optimiseNow(Options(aggressive: true)) }
    @objc private func menuClipboardDownscale() { clipboard.optimiseNow(Options(downscale: 0.5)) }
    @objc private func menuRestoreLast() { restoreLast() }
    @objc private func menuReveal(_ sender: NSMenuItem) {
        if let u = sender.representedObject as? URL { NSWorkspace.shared.activateFileViewerSelecting([u]) }
    }
    @objc private func menuOpenFiles() { pickFiles(Options()) }
    @objc private func menuOpenFilesAggressive() { pickFiles(Options(aggressive: true)) }
    @objc private func menuOpenFolder() { pickFolder(Options()) }
    @objc private func menuVideoTools() { VideoWindow.show() }
    @objc private func menuPDFTools() { PDFWindow.show() }
    @objc private func menuRemovePassword() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.allowedContentTypes = [.pdf]
        p.message = "Choose PDFs to save without their password"
        NSApp.activate()
        guard p.runModal() == .OK else { return }
        PDFUnlocker.prompt(p.urls)
    }
    @objc private func menuStopBatch() { Batches.shared.cancel() }
    @objc private func menuFitClipboard(_ sender: NSMenuItem) {
        guard let b = sender.representedObject as? Int64 else { return }
        var o = Options(); o.targetBytes = b
        clipboard.optimiseNow(o)
    }

    func pickFolder(_ o: Options) {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.allowsMultipleSelection = true
        p.prompt = "Optimise"
        p.message = "Every image, video, audio file and PDF inside (including subfolders) will be optimised in place."
            + (Prefs.backups ? " Originals are backed up." : " Backups are off, so originals can't be restored.")
        NSApp.activate()
        guard p.runModal() == .OK else { return }
        Batches.shared.start(p.urls, options: o)
    }

    /// Few files → result cards; folders or many files → bulk mode with one progress panel.
    static func route(_ urls: [URL], _ o: Options) {
        // needs a password from the user first, and never goes through bulk mode
        if o.removePassword { PDFUnlocker.prompt(urls); return }
        let dirs = urls.filter(\.isDirectoryOnDisk)
        let files = urls.filter { !$0.isDirectoryOnDisk && MediaKind.of($0) != nil }
        if !dirs.isEmpty || files.count > 5 {
            Batches.shared.start(urls, options: o)
        } else {
            files.forEach { Engine.shared.optimise($0, options: o, source: .manual) }
        }
    }

    func optimiseClipboard(_ o: Options) { clipboard.optimiseNow(o) }

    func pickFiles(_ o: Options) {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = true
        p.allowedContentTypes = [.image, .movie, .pdf, .audio, .folder]
        NSApp.activate()
        guard p.runModal() == .OK else { return }
        AppDelegate.route(p.urls, o)
    }

    @objc func openSettings() {
        if settingsWindow == nil {
            let host = NSHostingController(rootView: SettingsView())
            let w = NSWindow(contentViewController: host)
            w.title = "Squeeze"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.toolbar = NSToolbar(identifier: "settings")
            w.toolbarStyle = .unified
            w.isReleasedWhenClosed = false
            w.setContentSize(NSSize(width: 860, height: 640))
            w.minSize = NSSize(width: 780, height: 560)
            w.center()
            settingsWindow = w
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: Open files / URL scheme

    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        if !files.isEmpty { AppDelegate.route(files, Options()) }
        for url in urls where url.scheme == "squeeze" { handleURL(url) }
    }

    /// Asks before a link changes files. "Always allow" is remembered (for Shortcuts).
    private func confirmLink(_ paths: [URL], _ o: Options) -> Bool {
        if Prefs.d.bool(forKey: K.trustLinks) { return true }
        let home = NSHomeDirectory()
        let names = paths.prefix(3).map { $0.path.hasPrefix(home) ? "~" + $0.path.dropFirst(home.count) : $0.path }
        var what: [String] = []
        if o.aggressive { what.append("aggressive") }
        if let d = o.downscale { what.append("downscale to \(Int(d * 100))%") }
        if let c = o.convert { what.append("convert to \(c.uppercased())") }
        if o.crop != nil { what.append("crop") }
        if let e = o.extractAudio { what.append("extract audio as \(e.uppercased())") }
        if o.removeAudio { what.append("remove audio") }
        if o.speed != nil { what.append("change speed") }
        if o.maxFPS != nil { what.append("limit frame rate") }
        if o.targetBytes != nil { what.append("fit under a size") }
        if o.removeBackground { what.append("remove background") }
        let a = NSAlert()
        a.messageText = "A link wants Squeeze to optimise \(paths.count == 1 ? "this item" : "\(paths.count) items")"
        a.informativeText = names.joined(separator: "\n") + (paths.count > 3 ? "\n…" : "")
            + (what.isEmpty ? "" : "\n\n" + what.joined(separator: ", ").capitalizedFirst)
            + "\n\nOnly allow this if you started it, for example from a shortcut."
        a.addButton(withTitle: "Optimise")
        a.addButton(withTitle: "Cancel")
        a.showsSuppressionButton = true
        a.suppressionButton?.title = "Always allow links (for Shortcuts)"
        NSApp.activate()
        let ok = a.runModal() == .alertFirstButtonReturn
        if ok && a.suppressionButton?.state == .on { Prefs.d.set(true, forKey: K.trustLinks) }
        return ok
    }

    /// squeeze://optimise?path=/a.png&path=/b.mov&aggressive=1&downscale=0.5&convert=jpg&crop=16:9&remove-bg=1&extract-audio=m4a
    /// squeeze://clipboard?aggressive=1   squeeze://pause   squeeze://resume
    private func handleURL(_ url: URL) {
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let q = comps?.queryItems ?? []
        func v(_ k: String) -> String? { q.first { $0.name == k }?.value }
        var o = Options()
        o.aggressive = ["1", "true", "yes"].contains(v("aggressive") ?? "")
        o.downscale = v("downscale").flatMap(Double.init).flatMap { $0 > 0 && $0 < 1 ? $0 : nil }
        o.convert = v("convert")
        o.crop = v("crop").flatMap(CropSpec.parse)
        o.removeAudio = ["1", "true", "yes"].contains(v("removeAudio") ?? v("remove-audio") ?? "")
        o.extractAudio = v("extract-audio").map { Options.audioTargets.contains($0.lowercased()) ? $0.lowercased() : "m4a" }
        o.speed = v("speed").flatMap(Double.init)
        o.maxFPS = v("fps").flatMap(Int.init)
        o.targetBytes = v("target").flatMap(TargetPreset.parse)
        o.removeBackground = ["1", "true", "yes"].contains(v("removeBackground") ?? v("remove-bg") ?? "")
        // The render-to-PNG links write wherever they're told, so they only work when
        // turned on by hand (defaults write local.squeeze.app debugHooks -bool true).
        let debug = Prefs.d.bool(forKey: K.debugHooks)
        switch url.host ?? "" {
        case "optimise", "optimize":
            let paths = q.filter { $0.name == "path" }.compactMap(\.value)
                .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            // Any web page or app can open a squeeze:// link, so a link never changes files
            // without the user saying yes (once, or always for Shortcuts).
            if !paths.isEmpty && confirmLink(paths, o) { AppDelegate.route(paths, o) }
        case "clipboard":
            // files copied in Finder are changed in place, so the same question applies
            let files = Clipboard.mediaFiles()
            if files.isEmpty || confirmLink(files, o) { clipboard.optimiseNow(o) }
        case "settings":
            if let p = v("pane").flatMap(Pane.init(rawValue:)) { SettingsModel.shared.pane = p }
            if v("rule") == "first" { SettingsModel.shared.openRule = RulesStore.shared.rules.first?.id }
            openSettings()
            // debug: squeeze://settings?pane=images&snapshot=/tmp/x.png renders the window to a PNG
            if debug, let out = v("snapshot") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    guard let view = self?.settingsWindow?.contentView?.superview ?? self?.settingsWindow?.contentView,
                          let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                }
            }
        case "panels":   // debug: squeeze://panels?out=/dir&path=a&path=b renders the drop zone for those files
            let paths = q.filter { $0.name == "path" }.compactMap(\.value).map { URL(fileURLWithPath: $0) }
            guard debug, let dir = v("out") else { break }
            DropZone.shared.show(paths)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                DropZone.shared.snapshot(to: dir + "/drop.png")
                DropZone.shared.model.page = .more
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    DropZone.shared.snapshot(to: dir + "/drop-more.png"); DropZone.shared.hide()
                    HUD.shared.snapshot(to: dir + "/hud.png")
                }
            }
        case "remove-password":   // squeeze://remove-password?path=/a.pdf asks for its password (never taken from the link)
            let paths = q.filter { $0.name == "path" }.compactMap(\.value)
                .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            DispatchQueue.main.async { PDFUnlocker.prompt(paths) }
        case "pdf", "video":   // squeeze://pdf?path=/a.pdf&path=/b.jpg opens them in the PDF or video window; nothing is changed
            let paths = q.filter { $0.name == "path" }.compactMap(\.value)
                .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            let video = url.host?.lowercased() == "video"
            DispatchQueue.main.async { if video { VideoWindow.show(paths) } else { PDFWindow.show(paths) } }
        case "cancel":   // squeeze://cancel stops every queued and running job, leaving the files as they were
            for it in Engine.shared.recent where it.status == .working { Engine.shared.cancel(it.id) }
        case "remove-bg":   // squeeze://remove-bg cuts out the newest finished image card (same as its menu item)
            if let it = Engine.shared.recent.first(where: { $0.kind == .image && $0.status != .working }) {
                var o = it.options; o.removeBackground = true
                Engine.shared.reprocess(it.id, options: o)
            }
        case "hud":      // debug: squeeze://hud?out=/x.png renders the result cards
            if debug, let out = v("out") { HUD.shared.snapshot(to: out) }
        case "pause":    // squeeze://pause, or squeeze://pause?hours=8
            Prefs.pause(hours: v("hours").flatMap(Double.init).flatMap { $0 > 0 && $0 <= 24 * 366 ? $0 : nil }); applyConfig(force: true)
        case "resume": Prefs.paused = false; applyConfig(force: true)
        default: break
        }
    }

    // MARK: Finder Services (right-click → Services / Quick Actions)

    @objc func optimiseFiles(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        serviceFiles(pboard, Options())
    }

    @objc func optimiseFilesAggressive(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        serviceFiles(pboard, Options(aggressive: true))
    }

    @objc func downscaleFiles(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        serviceFiles(pboard, Options(downscale: 0.5))
    }

    @objc func openInVideoTools(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        DispatchQueue.main.async { VideoWindow.show(urls) }
    }

    @objc func openInPDFTools(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        DispatchQueue.main.async { PDFWindow.show(urls) }
    }

    private func serviceFiles(_ pb: NSPasteboard, _ o: Options) {
        let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        AppDelegate.route(urls, o)
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

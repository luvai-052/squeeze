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
    private var prefsDebounce: DispatchWorkItem?

    func applicationDidFinishLaunching(_ note: Notification) {
        Tools.refresh()
        DispatchQueue.global(qos: .background).async { Engine.shared.cleanup() }

        Engine.shared.onUpdate = { [weak self] item in self?.handleUpdate(item) }
        folders.onFile = { url in
            guard AppDelegate.autoAllowed(url) else { return }
            Engine.shared.optimise(url, source: .watcher)
        }
        drags.onDragStart = { DropZone.shared.show() }
        drags.onDragEnd = { DropZone.shared.hide() }

        setupStatusItem()
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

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

    // MARK: Config

    private func applyConfig(force: Bool) {
        let d = Prefs.d
        var watch: [(folder: String, kind: MediaKind)] = []
        if d.bool(forKey: K.watchImages) { watch += Prefs.folders(K.imageFolders).map { ($0, .image) } }
        if d.bool(forKey: K.watchVideos) { watch += Prefs.folders(K.videoFolders).map { ($0, .video) } }
        if d.bool(forKey: K.watchPDFs) { watch += Prefs.folders(K.pdfFolders).map { ($0, .pdf) } }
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
        HUD.shared.update(item)
        updateIcon()
        guard item.status == .done else { return }
        if item.source == .clipboard || Prefs.autoCopy { Clipboard.write(item.output) }
    }

    private func restoreLast() {
        if let it = Engine.shared.recent.first(where: { $0.backup != nil && $0.status == .done }) {
            Engine.shared.restore(it.id)
        }
    }

    private func togglePause() {
        Prefs.paused.toggle()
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

    private func updateIcon() {
        let name = Prefs.paused ? "pause.circle" : (Engine.shared.isBusy ? "arrow.triangle.2.circlepath.circle" : "arrow.down.right.and.arrow.up.left.circle")
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "Squeeze")
        img?.isTemplate = true
        statusItem?.button?.image = img
    }

    /// Menu is built only when opened – nothing updates in the background.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let saved = Int64(Prefs.d.integer(forKey: K.savedBytes))
        let count = Prefs.d.integer(forKey: K.optimisedCount)
        let header = NSMenuItem(title: "Saved \(formatBytes(saved)) across \(count) files", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        let pause = NSMenuItem(title: Prefs.paused ? "Resume automatic optimisation" : "Pause automatic optimisation",
                               action: #selector(menuTogglePause), keyEquivalent: "")
        menu.addItem(pause)
        if !Prefs.paused && Power.shouldDeferAutomatic() {
            let imagesToo = Power.shouldDeferAutomatic(.image)
            let i = NSMenuItem(title: imagesToo ? "Waiting – battery / thermal limits" : "Low Power Mode – videos & PDFs deferred",
                               action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }
        menu.addItem(.separator())
        add(menu, "Optimise clipboard  ⌃⇧C", #selector(menuClipboard))
        add(menu, "Optimise clipboard aggressively  ⌃⇧A", #selector(menuClipboardAggressive))
        add(menu, "Downscale clipboard 50%  ⌃⇧D", #selector(menuClipboardDownscale))
        add(menu, "Optimise files…", #selector(menuOpenFiles))
        add(menu, "Optimise files aggressively…", #selector(menuOpenFilesAggressive))

        let recent = Engine.shared.recent.prefix(10)
        if !recent.isEmpty {
            menu.addItem(.separator())
            let sub = NSMenu()
            for it in recent {
                let pct = it.status == .done ? " (−\(Int((it.savedFraction * 100).rounded()))%)" : ""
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

    @objc private func menuTogglePause() { togglePause() }
    @objc private func menuClipboard() { clipboard.optimiseNow(Options()) }
    @objc private func menuClipboardAggressive() { clipboard.optimiseNow(Options(aggressive: true)) }
    @objc private func menuClipboardDownscale() { clipboard.optimiseNow(Options(downscale: 0.5)) }
    @objc private func menuRestoreLast() { restoreLast() }
    @objc private func menuReveal(_ sender: NSMenuItem) {
        if let u = sender.representedObject as? URL { NSWorkspace.shared.activateFileViewerSelecting([u]) }
    }
    @objc private func menuOpenFiles() { pickFiles(Options()) }
    @objc private func menuOpenFilesAggressive() { pickFiles(Options(aggressive: true)) }

    func optimiseClipboard(_ o: Options) { clipboard.optimiseNow(o) }

    func pickFiles(_ o: Options) {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = false
        p.allowedContentTypes = [.image, .movie, .pdf]
        NSApp.activate()
        guard p.runModal() == .OK else { return }
        p.urls.forEach { Engine.shared.optimise($0, options: o, source: .manual) }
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
        for url in urls {
            if url.isFileURL {
                Engine.shared.optimise(url, source: .manual)
            } else if url.scheme == "squeeze" {
                handleURL(url)
            }
        }
    }

    /// squeeze://optimise?path=/a.png&path=/b.mov&aggressive=1&downscale=0.5&convert=jpg&crop=16:9
    /// squeeze://clipboard?aggressive=1   squeeze://pause   squeeze://resume
    private func handleURL(_ url: URL) {
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let q = comps?.queryItems ?? []
        func v(_ k: String) -> String? { q.first { $0.name == k }?.value }
        var o = Options()
        o.aggressive = ["1", "true", "yes"].contains(v("aggressive") ?? "")
        o.downscale = v("downscale").flatMap(Double.init)
        o.convert = v("convert")
        o.crop = v("crop").flatMap(CropSpec.parse)
        o.removeAudio = ["1", "true", "yes"].contains(v("removeAudio") ?? v("remove-audio") ?? "")
        o.speed = v("speed").flatMap(Double.init)
        o.maxFPS = v("fps").flatMap(Int.init)
        switch url.host ?? "" {
        case "optimise", "optimize":
            for p in q where p.name == "path" {
                if let path = p.value { Engine.shared.optimise(URL(fileURLWithPath: (path as NSString).expandingTildeInPath), options: o, source: .manual) }
            }
        case "clipboard": clipboard.optimiseNow(o)
        case "settings":
            if let p = v("pane").flatMap(Pane.init(rawValue:)) { SettingsModel.shared.pane = p }
            openSettings()
            // debug: squeeze://settings?pane=images&snapshot=/tmp/x.png renders the window to a PNG
            if let out = v("snapshot") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    guard let view = self?.settingsWindow?.contentView?.superview ?? self?.settingsWindow?.contentView,
                          let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                }
            }
        case "pause": Prefs.paused = true; applyConfig(force: true)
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

    private func serviceFiles(_ pb: NSPasteboard, _ o: Options) {
        let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        for u in urls where MediaKind.of(u) != nil { Engine.shared.optimise(u, options: o, source: .manual) }
    }
}

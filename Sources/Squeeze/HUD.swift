import AppKit
import SwiftUI
import QuickLookThumbnailing
import UniformTypeIdentifiers

final class FloatingPanel: NSPanel {
    init(size: NSSize) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                   backing: .buffered, defer: true)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        becomesKeyOnlyIfNeeded = true
    }
    override var canBecomeKey: Bool { true }
}

// MARK: - Results HUD

/// Floating result cards (bottom-right). No timers run while it's hidden; while visible
/// a single one-shot timer fires at the next card's expiry.
final class HUD: ObservableObject {
    static let shared = HUD()
    static let width: CGFloat = 380
    static let cardHeight: CGFloat = 92

    @Published var items: [Item] = []
    @Published var thumbs: [UUID: NSImage] = [:]
    var hovering = false { didSet { if !hovering { scheduleSweep() } } }

    private lazy var panel: FloatingPanel = {
        let p = FloatingPanel(size: NSSize(width: HUD.width, height: 200))
        p.contentView = NSHostingView(rootView: HUDView().environmentObject(self))
        return p
    }()
    private var expiry: [UUID: Date] = [:]
    private var sweepTimer: Timer?

    func update(_ item: Item) {
        guard Prefs.showHUD else { return }
        let isNew: Bool
        if let i = items.firstIndex(where: { $0.id == item.id }) {
            let outputChanged = items[i].output != item.output || items[i].status != item.status
            items[i] = item
            isNew = false
            if outputChanged && item.status != .working { thumbnail(item) }
        } else {
            // Unchanged results from background watchers aren't worth a card
            if item.source == .watcher && item.status == .unchanged { return }
            items.insert(item, at: 0)
            if items.count > 5 { items.removeLast() }
            isNew = true
            thumbnail(item)
        }
        if case .working = item.status {
            expiry[item.id] = nil
        } else {
            let quick = item.status == .unchanged && item.source != .manual
            expiry[item.id] = Date().addingTimeInterval(quick ? 2.5 : Prefs.hudSeconds)
        }
        if isNew || items.count > 0 { layout() }
        scheduleSweep()
    }

    func dismiss(_ id: UUID) {
        items.removeAll { $0.id == id }
        expiry[id] = nil
        thumbs[id] = nil
        layout()
    }

    func dismissAll() {
        items.removeAll(); expiry.removeAll(); thumbs.removeAll(); layout()
    }

    private func scheduleSweep() {
        sweepTimer?.invalidate()
        guard let next = expiry.values.min() else { return }
        let t = Timer(fire: max(next, Date().addingTimeInterval(0.2)), interval: 0, repeats: false) { [weak self] _ in self?.sweep() }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        sweepTimer = t
    }

    private func sweep() {
        guard !hovering else { return }
        let now = Date()
        let expired = expiry.filter { $0.value <= now }.map(\.key)
        guard !expired.isEmpty else { scheduleSweep(); return }
        for id in expired { expiry[id] = nil; thumbs[id] = nil }
        withAnimation(.easeOut(duration: 0.2)) { items.removeAll { expired.contains($0.id) } }
        layout()
        scheduleSweep()
    }

    private func layout() {
        guard !items.isEmpty, let screen = NSScreen.main else { panel.orderOut(nil); return }
        let h = CGFloat(items.count) * (HUD.cardHeight + 8) + 8
        let vf = screen.visibleFrame
        panel.setFrame(NSRect(x: vf.maxX - HUD.width - 8, y: vf.minY + 8, width: HUD.width, height: min(h, vf.height - 16)), display: true)
        panel.orderFrontRegardless()
    }

    private func thumbnail(_ item: Item) {
        let url = item.output
        let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 64, height: 64), scale: 2, representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
            guard let img = rep?.nsImage else { return }
            DispatchQueue.main.async { [weak self] in
                if self?.items.contains(where: { $0.id == item.id }) == true { self?.thumbs[item.id] = img }
            }
        }
    }
}

struct HUDView: View {
    @EnvironmentObject var hud: HUD
    var body: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            ForEach(hud.items) { item in
                ResultCard(item: item, thumb: hud.thumbs[item.id])
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(8)
        .frame(width: HUD.width)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .onHover { hud.hovering = $0 }
    }
}

struct ResultCard: View {
    let item: Item
    let thumb: NSImage?
    private let hover = State(initialValue: false)

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06))
                if let thumb {
                    Image(nsImage: thumb).resizable().aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                } else {
                    Image(systemName: icon).font(.system(size: 22)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 64, height: 64)
            .onDrag { NSItemProvider(contentsOf: item.output) ?? NSItemProvider() }
            .help("Drag the file anywhere")

            VStack(alignment: .leading, spacing: 5) {
                Text(item.output.lastPathComponent)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle)
                statusLine
                if item.status != .working { ActionBar(item: item) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(height: HUD.cardHeight)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.08)))
        .overlay(alignment: .topTrailing) {
            if hover.wrappedValue {
                Button { HUD.shared.dismiss(item.id) } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 14)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain).padding(6)
            }
        }
        .onHover { hover.wrappedValue = $0 }
    }

    private var icon: String {
        switch item.kind { case .image: "photo"; case .video: "film"; case .pdf: "doc.richtext" }
    }

    @ViewBuilder private var statusLine: some View {
        switch item.status {
        case .working:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Optimising \(formatBytes(item.oldSize))…").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        case .done:
            HStack(spacing: 4) {
                Text(formatBytes(item.oldSize)).foregroundStyle(.secondary)
                Image(systemName: "arrow.right").font(.system(size: 9)).foregroundStyle(.secondary)
                Text(formatBytes(item.newSize)).fontWeight(.semibold)
                if item.newSize < item.oldSize {
                    Text("−\(Int((item.savedFraction * 100).rounded()))%").foregroundStyle(.green).fontWeight(.semibold)
                } else if item.newSize > item.oldSize {
                    Text("+\(Int((-item.savedFraction * 100).rounded()))%").foregroundStyle(.orange)
                }
            }
            .font(.system(size: 11).monospacedDigit())
        case .unchanged:
            Text("Already optimal · \(formatBytes(item.oldSize))").font(.system(size: 11)).foregroundStyle(.secondary)
        case .restored:
            Text("Original restored · \(formatBytes(item.oldSize))").font(.system(size: 11)).foregroundStyle(.secondary)
        case .failed(let msg):
            Text(msg).font(.system(size: 11)).foregroundStyle(.red).lineLimit(2)
        }
    }
}

struct ActionBar: View {
    let item: Item

    var body: some View {
        HStack(spacing: 10) {
            if item.backup != nil && item.status != .restored {
                icon("arrow.uturn.backward", "Restore original") { Engine.shared.restore(item.id) }
            }
            if item.kind != .pdf {
                Menu {
                    ForEach([0.9, 0.75, 0.5, 0.33, 0.25], id: \.self) { f in
                        Button("\(Int(f * 100))%") { redo { $0.downscale = f } }
                    }
                    if item.options.downscale != nil { Divider(); Button("Original size") { redo { $0.downscale = nil } } }
                } label: { Image(systemName: "arrow.down.right.and.arrow.up.left") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Downscale")
            }
            icon(item.options.aggressive ? "bolt.fill" : "bolt", item.options.aggressive ? "Normal optimisation" : "Aggressive optimisation") {
                redo { $0.aggressive.toggle() }
            }
            icon("doc.on.doc", "Copy file") { Clipboard.write(item.output) }
            icon("folder", "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.output]) }
            Menu {
                if item.kind != .pdf {
                    Menu("Convert to") {
                        ForEach(item.kind == .image ? Options.imageTargets : Options.videoTargets, id: \.self) { ext in
                            if ext != "webp" || Tools.cwebp != nil {
                                Button(ext.uppercased()) { redo { $0.convert = ext } }
                                    .disabled(normExt(item.original.pathExtension) == ext && item.kind == .image)
                            }
                        }
                    }
                }
                Menu("Fit under") {
                    ForEach(TargetPreset.all) { t in Button(t.label) { redo { $0.targetBytes = t.bytes } } }
                    if item.options.targetBytes != nil { Divider(); Button("No size limit") { redo { $0.targetBytes = nil } } }
                }
                Menu("Crop to") {
                    ForEach(CropSpec.presets, id: \.self) { c in Button(c.label) { redo { $0.crop = c } } }
                    if item.options.crop != nil { Divider(); Button("No crop") { redo { $0.crop = nil } } }
                }
                if item.kind == .video {
                    Divider()
                    Button(item.options.removeAudio ? "Keep audio" : "Remove audio") { redo { $0.removeAudio.toggle() } }
                    Menu("Speed") {
                        ForEach([1.25, 1.5, 2.0, 3.0, 4.0], id: \.self) { s in Button("\(s.formatted())×") { redo { $0.speed = s } } }
                        if item.options.speed != nil { Button("Normal") { redo { $0.speed = nil } } }
                    }
                    Menu("Limit frame rate") {
                        ForEach([60, 30, 24, 15], id: \.self) { f in Button("\(f) fps") { redo { $0.maxFPS = f } } }
                    }
                }
                Divider()
                Button("Quick Look") { quickLook(item.output) }
                Button("Open") { NSWorkspace.shared.open(item.output) }
                Button("Dismiss") { HUD.shared.dismiss(item.id) }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
    }

    private func redo(_ change: (inout Options) -> Void) {
        var o = item.options
        change(&o)
        Engine.shared.reprocess(item.id, options: o)
    }

    private func icon(_ name: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name) }.buttonStyle(.borderless).help(help)
    }
}

func quickLook(_ url: URL) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/qlmanage")
    p.arguments = ["-p", url.path]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
}

// MARK: - Drop zone

struct DropAction: Identifiable {
    let id = UUID()
    let title: String
    let symbol: String
    let options: Options
}

final class DropZone {
    static let shared = DropZone()
    /// Share-size targets: "make this fit in a Discord / WhatsApp / email message"
    static var targetActions: [DropAction] {
        TargetPreset.all.map { t in
            var o = Options(); o.targetBytes = t.bytes
            return DropAction(title: "\(t.title) \(t.mb.formatted()) MB", symbol: t.symbol, options: o)
        }
    }
    static let actions: [DropAction] = [
        .init(title: "Optimise", symbol: "wand.and.stars", options: Options()),
        .init(title: "Aggressive", symbol: "bolt.fill", options: Options(aggressive: true)),
        .init(title: "Downscale 50%", symbol: "arrow.down.right.and.arrow.up.left", options: Options(downscale: 0.5)),
        .init(title: "Remove audio", symbol: "speaker.slash", options: Options(removeAudio: true)),
        .init(title: "To JPEG", symbol: "photo", options: Options(convert: "jpg")),
        .init(title: "To HEIC", symbol: "photo.stack", options: Options(convert: "heic")),
        .init(title: "To MP4", symbol: "film", options: Options(convert: "mp4")),
        .init(title: "To GIF", symbol: "sparkles.tv", options: Options(convert: "gif")),
    ]

    private lazy var panel: FloatingPanel = {
        let p = FloatingPanel(size: DropZone.size)
        p.level = .popUpMenu
        p.contentView = NSHostingView(rootView: DropZoneView())
        return p
    }()

    static let size = NSSize(width: 372, height: 300)

    func show() {
        guard Prefs.d.bool(forKey: K.dropZone), let screen = NSScreen.main else { return }
        panel.contentView = NSHostingView(rootView: DropZoneView())   // picks up a changed custom size
        let vf = screen.visibleFrame
        let size = DropZone.size
        panel.setFrame(NSRect(x: vf.maxX - size.width - 8, y: vf.minY + 8, width: size.width, height: size.height), display: true)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; panel.animator().alphaValue = 1 }
    }

    func hide() {
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.15; panel.animator().alphaValue = 0 }) { [weak self] in
            self?.panel.orderOut(nil)
        }
    }
}

struct DropZoneView: View {
    let columns = Array(repeating: GridItem(.fixed(82), spacing: 8), count: 4)
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Drop files or folders").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(DropZone.actions) { DropTile(action: $0) }
            }
            Text("Fit under a size").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.top, 4)
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(DropZone.targetActions) { DropTile(action: $0) }
            }
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.primary.opacity(0.1)))
        .padding(4)
    }
}

struct DropTile: View {
    let action: DropAction
    private let targeted = State(initialValue: false)

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: action.symbol).font(.system(size: 18))
            Text(action.title).font(.system(size: 10, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(width: 82, height: 64)
        .background(RoundedRectangle(cornerRadius: 10).fill(targeted.wrappedValue ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(targeted.wrappedValue ? Color.accentColor : .clear, lineWidth: 1.5))
        .onDrop(of: [.fileURL], isTargeted: targeted.projectedValue) { providers in
            // Collect every dropped URL first, so a multi-file drop becomes one batch
            let group = DispatchGroup()
            var urls: [URL] = []
            let lock = NSLock()
            for p in providers {
                group.enter()
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { lock.lock(); urls.append(url); lock.unlock() }
                    group.leave()
                }
            }
            group.notify(queue: .main) { AppDelegate.route(urls, action.options) }
            return true
        }
    }
}

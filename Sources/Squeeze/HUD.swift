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
    static let width: CGFloat = 232
    static let cardHeight: CGFloat = 172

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

    /// Cards for files found automatically, waiting out the "appear after" delay. The job
    /// itself starts at once; only the card waits, and it shows the latest state when it appears.
    private var held: [UUID: Item] = [:]

    /// Cards closed while their job was running: progress updates must not bring them back.
    /// The result still gets a card.
    private var dismissed: Set<UUID> = []

    func update(_ item: Item) {
        guard Prefs.showHUD else { return }
        if item.status != .working { dismissed.remove(item.id) } else if dismissed.contains(item.id) { return }
        if item.source == .watcher, !items.contains(where: { $0.id == item.id }) {
            let first = held[item.id] == nil
            held[item.id] = item
            if first {
                DispatchQueue.main.asyncAfter(deadline: .now() + Prefs.cardDelay) { [weak self] in
                    guard let self, let latest = self.held.removeValue(forKey: item.id) else { return }
                    self.show(latest)
                }
            }
            return
        }
        show(item)
    }

    private func show(_ item: Item) {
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
            if items.count > 3 { let old = items.removeLast(); expiry[old.id] = nil; thumbs[old.id] = nil }
            isNew = true
            thumbnail(item)
        }
        if case .working = item.status {
            expiry[item.id] = nil
        } else {
            let quick = item.status == .unchanged && item.source != .manual
            expiry[item.id] = Date().addingTimeInterval(quick ? 2.5 : item.status == .cancelled ? 4 : Prefs.hudSeconds)
        }
        if isNew { layout() }   // progress updates don't change the panel's size
        scheduleSweep()
    }

    func dismiss(_ id: UUID) {
        held[id] = nil
        if items.contains(where: { $0.id == id && $0.status == .working }) { dismissed.insert(id) }
        items.removeAll { $0.id == id }
        expiry[id] = nil
        thumbs[id] = nil
        layout()
    }

    func snapshot(to out: String) { snapshotPanel(panel, out) }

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
        guard !items.isEmpty, let screen = NSScreen.main else {
            panel.orderOut(nil)
            hovering = false   // a hidden panel never reports the pointer leaving
            return
        }
        let h = CGFloat(items.count) * (HUD.cardHeight + 8) + 8
        let vf = screen.visibleFrame
        panel.setFrame(NSRect(x: vf.maxX - HUD.width - 8, y: vf.minY + 8, width: HUD.width, height: min(h, vf.height - 16)), display: true)
        panel.orderFrontRegardless()
    }

    private func thumbnail(_ item: Item) {
        let url = item.output
        let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 216, height: 96), scale: 2, representationTypes: .thumbnail)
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

    static let pad: CGFloat = 10
    static let thumbHeight: CGFloat = 84

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The image lives in an overlay of a fixed-size box, so a very wide or tall
            // preview can never change the card's layout.
            RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06))
                .frame(width: HUD.width - 16 - ResultCard.pad * 2, height: ResultCard.thumbHeight)
                .overlay {
                    if let thumb {
                        Image(nsImage: thumb).resizable().scaledToFill()
                    } else {
                        Image(systemName: icon).font(.system(size: 24)).foregroundStyle(.secondary)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.06)))
                .overlay(alignment: .topTrailing) { badge.padding(6) }
                .overlay(alignment: .topLeading) {
                    if hover.wrappedValue {
                        Button { HUD.shared.dismiss(item.id) } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 16))
                                .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.55))
                        }
                        .buttonStyle(.plain).padding(6).help("Dismiss")
                    }
                }
                .onDrag { NSItemProvider(contentsOf: item.output) ?? NSItemProvider() }
                .help("Drag the file anywhere")

            VStack(alignment: .leading, spacing: 2) {
                Text(item.output.lastPathComponent)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle)
                statusLine
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)

            Group {
                if item.status == .working {
                    HStack(spacing: 8) {
                        ProgressBar(item: item)
                        Button { Engine.shared.cancel(item.id) } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 15))
                                .symbolRenderingMode(.hierarchical).foregroundStyle(.secondary)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Cancel – keep the original file")
                    }
                } else { ActionBar(item: item) }
            }
            .frame(height: 20)
            .padding(.top, 8)
        }
        .padding(ResultCard.pad)
        .frame(width: HUD.width - 16, height: HUD.cardHeight)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.08)))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .onHover { hover.wrappedValue = $0 }
    }

    /// "42% · about 2 min left", or a plainer line until there's enough to estimate from
    private func workingText(_ now: Date) -> String {
        let size = formatBytes(item.oldSize)
        guard let started = item.started else {
            return "Queued · \(size)"
        }
        guard let p = item.progress, p > 0 else { return item.options.extractAudio != nil ? "Extracting audio…" : item.options.pages != nil ? "Saving pages…" : "Optimising \(size)…" }
        let pct = "\(Int((p * 100).rounded(.down)))%"
        let at = item.progressAt ?? now
        let measured = at.timeIntervalSince(started)
        guard p >= 0.03, measured >= 2 else { return "\(pct) · estimating…" }
        // total time estimated from the rate so far, counted down against the clock
        let left = measured / p - now.timeIntervalSince(started)
        return "\(pct) · " + (left > 3 ? timeLeft(left) : "almost done")
    }

    /// Savings on the preview, so the text below stays one short line
    @ViewBuilder private var badge: some View {
        if item.status == .done && item.options.keepsOriginal {
            // a cutout, unlocked copy or extracted sound is a new file, so a size change against the original means little
            Text(item.options.removePassword ? "Unlocked" : item.options.removeBackground ? "No background" : item.options.pages != nil ? "Pages" : "Audio")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Color.accentColor, in: Capsule())
        } else if item.status == .done && item.newSize != item.oldSize {
            let smaller = item.newSize < item.oldSize
            Text(item.changeText)
                .font(.system(size: 11, weight: .bold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(smaller ? Color.green : Color.orange, in: Capsule())
        }
    }

    private var icon: String {
        switch item.kind { case .image: "photo"; case .video: "film"; case .pdf: "doc.richtext"; case .audio: "waveform" }
    }

    @ViewBuilder private var statusLine: some View {
        switch item.status {
        case .working:
            // Ticks once a second only while a job with an estimate is running, so the
            // countdown keeps moving between the encoder's (sometimes coarse) updates
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text(workingText(ctx.date)).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
            }
        case .done where item.options.extractAudio != nil:
            Text("From the video · \(formatBytes(item.newSize))").font(.system(size: 11)).lineLimit(1).foregroundStyle(.secondary)
        case .done where item.pieces != nil:
            Text("\(item.pieces! == 1 ? "1 file" : "\(item.pieces!) files") · \(formatBytes(item.newSize))").font(.system(size: 11)).lineLimit(1).foregroundStyle(.secondary)
        case .done:
            HStack(spacing: 4) {
                Text(formatBytes(item.oldSize)).foregroundStyle(.secondary)
                Image(systemName: "arrow.right").font(.system(size: 9)).foregroundStyle(.secondary)
                Text(formatBytes(item.newSize)).fontWeight(.semibold)
            }
            .font(.system(size: 11).monospacedDigit())
        case .unchanged:
            Text("Already optimal · \(formatBytes(item.oldSize))").font(.system(size: 11)).lineLimit(1).foregroundStyle(.secondary)
        case .cancelled:
            Text(item.backup == nil ? "Cancelled · original kept" : "Cancelled · previous result kept")
                .font(.system(size: 11)).lineLimit(1).foregroundStyle(.secondary)
        case .restored:
            Text("Original restored · \(formatBytes(item.oldSize))").font(.system(size: 11)).lineLimit(1).foregroundStyle(.secondary)
        case .failed(let msg):
            Text(msg).font(.system(size: 11)).foregroundStyle(.red).lineLimit(1).help(msg)
        }
    }
}

func timeLeft(_ s: Double) -> String {
    switch s {
    case ..<10: return "a few seconds left"
    case ..<60: return "\(Int((s / 5).rounded()) * 5) s left"
    case ..<90: return "about a minute left"
    case ..<3600: return "about \(Int((s / 60).rounded())) min left"
    default: return "about \(String(format: "%.1f", s / 3600)) h left"
    }
}

/// Slim capsule bar. With a real fraction it fills smoothly between the (≤2 per second)
/// updates; without one (images, which take a second or two) a short segment glides
/// along the track. Queued jobs show an empty track.
struct ProgressBar: View {
    let item: Item
    private let phase = State(initialValue: false)

    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                if item.started != nil {
                    if let p = item.progress {
                        Capsule().fill(fill)
                            .frame(width: max(6, w * p))
                            .animation(.linear(duration: 0.6), value: p)
                    } else {
                        Capsule().fill(fill)
                            .frame(width: w * 0.3)
                            .offset(x: phase.wrappedValue ? w * 0.7 : 0)
                            .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: phase.wrappedValue)
                            .onAppear { phase.wrappedValue = true }
                    }
                }
            }
            .frame(height: 5)
            .frame(maxHeight: .infinity)
        }
        .padding(.horizontal, 2)
    }

    private var fill: LinearGradient {
        LinearGradient(colors: [brand.opacity(0.75), brand], startPoint: .leading, endPoint: .trailing)
    }
}

struct ActionBar: View {
    let item: Item

    var body: some View {
        HStack(spacing: 0) {
            if item.backup != nil && item.status != .restored {
                icon("arrow.uturn.backward", "Restore original") { Engine.shared.restore(item.id) }
            }
            if item.kind == .image || item.kind == .video {
                Menu {
                    ForEach([0.9, 0.75, 0.5, 0.33, 0.25], id: \.self) { f in
                        Button("\(Int(f * 100))%") { redo { $0.downscale = f } }
                    }
                    if item.options.downscale != nil { Divider(); Button("Original size") { redo { $0.downscale = nil } } }
                } label: { Image(systemName: "arrow.down.right.and.arrow.up.left") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Downscale").frame(maxWidth: .infinity)
            }
            if item.options.pages == nil { icon(item.options.aggressive ? "bolt.fill" : "bolt", item.options.aggressive ? "Normal optimisation" : "Aggressive optimisation") {
                redo { $0.aggressive.toggle() }
            } }
            icon("doc.on.doc", "Copy file") { Clipboard.write(item.output) }
            icon("folder", "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.output]) }
            Menu {
                if item.kind == .pdf && item.pieces == nil && item.status != .working {
                    Button("Edit pages…") { PDFWindow.show([item.output]) }
                    Button("Sign…") { PDFWindow.show([item.output], sign: true) }
                    Menu("Save pages as") {
                        Button("JPG images") { Engine.shared.savePages(item.output, as: "jpg") }
                        Button("PNG images") { Engine.shared.savePages(item.output, as: "png") }
                        Button("Separate PDFs") { Engine.shared.savePages(item.output, as: "split") }
                    }
                    Divider()
                }
                if item.kind == .pdf && item.options.pages == nil && !item.options.removePassword && item.status != .working {
                    Button("Remove password…") { PDFUnlocker.prompt([item.output]) }
                    Divider()
                }
                if item.kind == .image && !item.options.removeBackground {
                    Button("Remove background") { redo { $0.removeBackground = true } }
                    Divider()
                }
                if item.kind == .image || item.kind == .video {
                    Menu("Convert to") {
                        ForEach(item.kind == .image ? Options.imageTargets : Options.videoTargets, id: \.self) { ext in
                            if ext != "webp" || Tools.cwebp != nil {
                                Button(ext.uppercased()) { redo { $0.convert = ext } }
                                    .disabled(normExt(item.original.pathExtension) == ext && item.kind == .image)
                            }
                        }
                    }
                }
                if item.options.pages == nil { Menu("Fit under") {
                    ForEach(TargetPreset.all) { t in Button(t.label) { redo { $0.targetBytes = t.bytes } } }
                    if item.options.targetBytes != nil { Divider(); Button("No size limit") { redo { $0.targetBytes = nil } } }
                } }
                if item.kind != .audio && item.options.pages == nil {
                    Menu("Crop to") {
                        ForEach(CropSpec.presets, id: \.self) { c in Button(c.label) { redo { $0.crop = c } } }
                        if item.options.crop != nil { Divider(); Button("No crop") { redo { $0.crop = nil } } }
                    }
                }
                if item.kind == .video {
                    Divider()
                    if item.status != .working { Button("Trim…") { VideoWindow.show([item.output]) } }
                    if Tools.ffmpeg != nil {
                        Menu("Extract audio") {
                            Button("M4A (original quality)") { Engine.shared.extractAudio(from: item.id, as: "m4a") }
                            Button("MP3 (plays anywhere)") { Engine.shared.extractAudio(from: item.id, as: "mp3") }
                        }
                    } else {
                        Button("Extract audio") { Engine.shared.extractAudio(from: item.id, as: "m4a") }
                    }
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
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(maxWidth: .infinity)
        }
        .font(.system(size: 13))
        .foregroundStyle(.secondary)
    }

    private func redo(_ change: (inout Options) -> Void) {
        var o = item.options
        change(&o)
        Engine.shared.reprocess(item.id, options: o)
    }

    private func icon(_ name: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name) }.buttonStyle(.borderless).help(help).frame(maxWidth: .infinity)
    }
}

/// Debug only (squeeze://panels): renders a floating panel to a PNG
func snapshotPanel(_ panel: NSPanel, _ out: String) {
    guard let view = panel.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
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
    var id: String { title + (caption ?? "") }
    let title: String
    var caption: String? = nil
    let symbol: String
    var options = Options()
    /// What dropping here does, if it isn't a job with these options
    enum Opens { case pages, sign, clips, sizes }
    var opens: Opens? = nil
}

/// What's being dragged decides which tiles show. The common ones fit a 3×2 square;
/// the rest sit behind "More", which flips open when a file is held over it.
final class DropModel: ObservableObject {
    @Published var primary: [DropAction] = []
    @Published var more: [DropAction] = []
    enum Page { case main, more, sizes }
    @Published var page = Page.main
    @Published var sizes: [DropAction] = []
    @Published var heading = "Drop to optimise"

    func configure(_ urls: [URL]) {
        page = .main
        let kinds = Set(urls.compactMap { MediaKind.of($0) })
        let hasFolder = urls.contains { $0.isDirectoryOnDisk }
        let exts = Set(urls.map { normExt($0.pathExtension) })
        func a(_ t: String, _ sym: String, _ change: (inout Options) -> Void) -> DropAction {
            var o = Options(); change(&o); return DropAction(title: t, symbol: sym, options: o)
        }
        let optimise = a("Optimise", "wand.and.stars") { _ in }
        let aggressive = a("Aggressive", "bolt.fill") { $0.aggressive = true }
        let half = a("Downscale", "arrow.down.right.and.arrow.up.left") { $0.downscale = 0.5 }
        let half2 = DropAction(title: half.title, caption: "50%", symbol: half.symbol, options: half.options)
        sizes = TargetPreset.all.map { t -> DropAction in
            var o = Options(); o.targetBytes = t.bytes
            return DropAction(title: t.title, caption: "\(t.mb.formatted()) MB", symbol: t.symbol, options: o)
        }
        let fit = DropAction(title: "Fit under…", caption: "Pick a size", symbol: "gauge.with.dots.needle.33percent", opens: .sizes)

        let toPDF = DropAction(title: "To PDF", caption: urls.count == 1 ? nil : "One file", symbol: "doc.badge.plus", opens: .pages)

        let count = urls.count
        func noun(_ one: String) -> String { count == 1 ? "1 \(one)" : "\(count) \(one)s" }
        if !hasFolder && kinds == [.image] {
            heading = "Drop \(noun("image"))"
            let toJPEG = a("To JPEG", "photo") { $0.convert = "jpg" }
            let toHEIC = a("To HEIC", "photo.stack") { $0.convert = "heic" }
            let allJPEG = exts.isSubset(of: ["jpg"])
            let cutout = DropAction(title: "Remove BG", caption: "Keeps original", symbol: "person.and.background.dotted",
                                    options: { var o = Options(); o.removeBackground = true; return o }())
            primary = [optimise, aggressive, half2, cutout, toPDF]
            more = (allJPEG ? [toHEIC] : [toJPEG, toHEIC]) + [fit]
        } else if !hasFolder && kinds == [.video] {
            heading = "Drop \(noun("video"))"
            let mute = a("Mute", "speaker.slash.fill") { $0.removeAudio = true }
            let toMP4 = a("To MP4", "film") { $0.convert = "mp4" }
            let toGIF = a("To GIF", "sparkles.tv") { $0.convert = "gif" }
            let sound = DropAction(title: "Extract audio", caption: "Keeps video", symbol: "waveform",
                                   options: { var o = Options(); o.extractAudio = "m4a"; return o }())
            let cut = count == 1 ? DropAction(title: "Trim", caption: "Cut or split", symbol: "timeline.selection", opens: .clips)
                : DropAction(title: "Join", caption: "Into one video", symbol: "film.stack", opens: .clips)
            primary = [optimise, aggressive, cut, half2, sound]
            more = [mute] + (exts.isSubset(of: ["mp4"]) ? [] : [toMP4]) + [toGIF, fit]
        } else if !hasFolder && kinds == [.pdf] {
            heading = "Drop \(noun("PDF"))"
            let unlock = DropAction(title: "Unlock", caption: "Keeps original", symbol: "lock.open",
                                    options: { var o = Options(); o.removePassword = true; return o }())
            let edit = count == 1 ? DropAction(title: "Edit pages", caption: "Sort, rotate", symbol: "square.grid.2x2", opens: .pages)
                : DropAction(title: "Combine", caption: "Into one PDF", symbol: "doc.on.doc", opens: .pages)
            func pages(_ title: String, _ sym: String, _ to: String) -> DropAction {
                DropAction(title: title, caption: "Every page", symbol: sym, options: { var o = Options(); o.pages = to; return o }())
            }
            let toJPG = pages("To JPG", "photo.on.rectangle", "jpg"), split = pages("Split", "scissors", "split")
            if count == 1 {
                primary = [optimise, aggressive, edit, DropAction(title: "Sign", caption: "Keeps original", symbol: "signature", opens: .sign), toJPG]
                more = [split, unlock, fit]
            } else {
                primary = [optimise, aggressive, edit, toJPG, unlock]
                more = [split, fit]
            }
        } else if !hasFolder && kinds == [.audio] {
            heading = count == 1 ? "Drop 1 audio file" : "Drop \(count) audio files"
            primary = [optimise, aggressive, fit]
            more = []
        } else {
            heading = hasFolder ? (count == 1 ? "Drop folder" : "Drop \(count) items") : "Drop \(noun("file"))"
            primary = [optimise, aggressive, half2, fit]
            more = []
            if !hasFolder && kinds == [.pdf, .image] { primary.insert(DropAction(title: "Combine", caption: "Into one PDF", symbol: "doc.on.doc", opens: .pages), at: 2) }
        }
        // Not worth a "More" tile for a single extra action
        if more.count == 1 { primary.append(more.removeFirst()) }
    }
}

final class DropZone {
    static let shared = DropZone()
    let model = DropModel()
    static let size = NSSize(width: 268, height: 194)

    private lazy var panel: FloatingPanel = {
        let p = FloatingPanel(size: DropZone.size)
        p.level = .popUpMenu
        p.contentView = NSHostingView(rootView: DropZoneView(model: model))
        return p
    }()

    func show(_ urls: [URL]) {
        guard Prefs.d.bool(forKey: K.dropZone), let screen = NSScreen.main else { return }
        model.configure(urls)
        let vf = screen.visibleFrame
        let size = DropZone.size
        panel.setFrame(NSRect(x: vf.maxX - size.width - 8, y: vf.minY + 8, width: size.width, height: size.height), display: true)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; panel.animator().alphaValue = 1 }
    }

    func snapshot(to out: String) { snapshotPanel(panel, out) }

    func hide() {
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.15; panel.animator().alphaValue = 0 }) { [weak self] in
            self?.panel.orderOut(nil)
        }
    }
}

struct DropZoneView: View {
    @ObservedObject var model: DropModel
    static let tile = CGSize(width: 76, height: 68)
    let columns = Array(repeating: GridItem(.fixed(DropZoneView.tile.width), spacing: 6), count: 3)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.page == .main ? model.heading : model.page == .more ? "More actions" : "Fit under a size")
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.leading, 2)
            LazyVGrid(columns: columns, spacing: 6) {
                if model.page != .main { FlipTile(title: "Back", symbol: "chevron.left") { model.page = .main } }
                ForEach(model.page == .main ? model.primary : model.page == .more ? model.more : model.sizes) { a in
                    if a.opens == .sizes {
                        FlipTile(title: a.title, caption: a.caption, symbol: a.symbol) { model.page = .sizes }
                    } else { DropTile(action: a) }
                }
                if model.page == .main && !model.more.isEmpty { FlipTile(title: "More", symbol: "ellipsis") { model.page = .more } }
            }
            .animation(.easeOut(duration: 0.15), value: model.page)
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(width: DropZone.size.width - 8, height: DropZone.size.height - 8, alignment: .top)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.primary.opacity(0.1)))
        .padding(4)
    }
}

private struct TileFace: View {
    let title: String
    var caption: String? = nil
    let symbol: String
    let lit: Bool
    var body: some View {
        VStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 17)).frame(height: 22)
            Text(title).font(.system(size: 10.5, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
            // always reserve the caption line so icons line up across a row
            Text(caption ?? " ").font(.system(size: 9.5).monospacedDigit()).foregroundStyle(.secondary)
        }
        .frame(width: DropZoneView.tile.width, height: DropZoneView.tile.height)
        .background(RoundedRectangle(cornerRadius: 10).fill(lit ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(lit ? Color.accentColor : .clear, lineWidth: 1.5))
    }
}

/// "More" / "Back": hold a file over it for a moment and the grid flips (spring-loaded,
/// like Finder folders). Clicking works too when nothing is being dragged.
struct FlipTile: View {
    let title: String
    var caption: String? = nil
    let symbol: String
    let flip: () -> Void
    private let targeted = State(initialValue: false)
    private let pending = State<DispatchWorkItem?>(initialValue: nil)

    var body: some View {
        TileFace(title: title, caption: caption, symbol: symbol, lit: targeted.wrappedValue)
            .contentShape(Rectangle())
            .onTapGesture(perform: flip)
            .onDrop(of: [.fileURL], isTargeted: Binding(get: { targeted.wrappedValue }, set: { on in
                targeted.wrappedValue = on
                pending.wrappedValue?.cancel()
                guard on else { return }
                let w = DispatchWorkItem { flip() }
                pending.wrappedValue = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
            })) { _ in false }
    }
}

struct DropTile: View {
    let action: DropAction
    private let targeted = State(initialValue: false)

    var body: some View {
        TileFace(title: action.title, caption: action.caption, symbol: action.symbol, lit: targeted.wrappedValue)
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
            group.notify(queue: .main) {
                switch action.opens {
                case .pages: PDFWindow.show(urls)
                case .sign: PDFWindow.show(urls, sign: true)
                case .clips: VideoWindow.show(urls)
                default: AppDelegate.route(urls, action.options)
                }
            }
            return true
        }
    }
}

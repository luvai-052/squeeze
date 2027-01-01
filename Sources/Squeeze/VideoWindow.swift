import AVKit
import SwiftUI
import UniformTypeIdentifiers

/// The clips in one video window. Like the PDF window, it's only a plan until it's saved.
final class ClipModel: ObservableObject {
    @Published var clips: [Clip] = [] { didSet { if clips != oldValue { replan() } } }
    @Published var selected: UUID? { didSet { if selected != oldValue { load() } } }
    @Published var exact = false { didSet { replan() } }
    @Published var busy: String?
    @Published private(set) var differ = false
    /// How much earlier the selected clip will start, when the frames are copied
    @Published private(set) var early: [UUID: Double] = [:]
    @Published private(set) var strips: [ObjectIdentifier: [CGImage]] = [:]
    @Published private(set) var playing = false
    @Published private(set) var canUndo = false
    let clock = Clock()
    let player = AVPlayer()
    weak var window: NSWindow?
    private let queue = DispatchQueue(label: "squeeze.video", qos: .userInitiated)
    private var history: [[Clip]] = []
    private var watch: Any?
    private var stops: NSKeyValueObservation?
    private var job: JobProgress?
    private var seeking = false, wanted: CMTime?
    private var planned = 0
    private var unsaved = false { didSet { window?.isDocumentEdited = unsaved } }

    /// Apart from the model, so only the line on the trim bar redraws while playing
    final class Clock: ObservableObject { @Published var time = 0.0 }

    var index: Int? { clips.firstIndex { $0.id == selected } }
    var current: Clip? { index.map { clips[$0] } }
    var total: Double { clips.reduce(0) { $0 + $1.length } }
    var needsSaving: Bool { unsaved && !clips.isEmpty }

    init() {
        watch = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            guard let self else { return }
            if !self.seeking { self.clock.time = t.seconds }
        }
        // playback also stops by itself, at the end of the clip
        stops = player.observe(\.timeControlStatus) { [weak self] p, _ in
            if p.timeControlStatus == .paused { DispatchQueue.main.async { if self?.player.rate == 0 { self?.playing = false } } }
        }
    }

    func close() {
        cancel()
        if let watch { player.removeTimeObserver(watch) }
        watch = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    // MARK: Playing

    private func load() {
        player.pause(); playing = false
        guard let c = current else { player.replaceCurrentItem(with: nil); return }
        if (player.currentItem?.asset as? AVURLAsset) !== c.source.asset { player.replaceCurrentItem(with: AVPlayerItem(asset: c.source.asset)) }
        seek(c.start.seconds)
    }

    func seek(_ s: Double) {
        guard let c = current else { return }
        let t = min(max(s, c.source.range.start.seconds), c.source.range.end.seconds)
        clock.time = t
        wanted = CMTime(seconds: t, preferredTimescale: 60_000)
        next()
    }

    /// One seek at a time: dragging asks for far more than the decoder can show
    private func next() {
        guard !seeking, let t = wanted else { return }
        wanted = nil; seeking = true
        player.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async { self?.seeking = false; self?.next() }
        }
    }

    func togglePlay() {
        guard let c = current else { return }
        if playing { player.pause(); playing = false; return }
        player.currentItem?.forwardPlaybackEndTime = c.end
        let go = { self.player.play(); self.playing = true }
        if clock.time >= c.end.seconds - 0.05 || clock.time < c.start.seconds {
            player.seek(to: c.start, toleranceBefore: .zero, toleranceAfter: .zero) { _ in DispatchQueue.main.async(execute: go) }
        } else { go() }
    }

    // MARK: Editing

    func remember() {
        history.append(clips)
        if history.count > 50 { history.removeFirst() }
        canUndo = true; unsaved = true
    }

    func undo() {
        guard busy == nil, let last = history.popLast() else { return }
        clips = last
        canUndo = !history.isEmpty; unsaved = canUndo
        if index == nil { selected = clips.first?.id }
    }

    /// Moves one end of the selected clip. `remember()` first, once per drag.
    func setStart(_ s: Double) {
        guard let i = index else { return }
        let c = clips[i], t = min(max(s, c.source.range.start.seconds), c.end.seconds - VideoTools.shortest)
        clips[i].start = t <= c.source.range.start.seconds ? c.source.range.start : CMTime(seconds: t, preferredTimescale: 60_000)
        seek(t)
    }

    func setEnd(_ s: Double) {
        guard let i = index else { return }
        let c = clips[i], t = max(min(s, c.source.range.end.seconds), c.start.seconds + VideoTools.shortest)
        clips[i].end = t >= c.source.range.end.seconds ? c.source.range.end : CMTime(seconds: t, preferredTimescale: 60_000)
        seek(t)
    }

    var canSplit: Bool {
        guard let c = current else { return false }
        return clock.time > c.start.seconds + VideoTools.shortest && clock.time < c.end.seconds - VideoTools.shortest
    }

    /// Cuts the clip in two, so a piece in the middle can be deleted
    func split() {
        guard busy == nil, canSplit, let i = index else { NSSound.beep(); return }
        remember()
        let t = CMTime(seconds: clock.time, preferredTimescale: 60_000)
        var second = Clip(clips[i].source)
        second.start = t; second.end = clips[i].end
        var all = clips
        all[i].end = t
        all.insert(second, at: i + 1)
        clips = all
        selected = second.id
    }

    func delete() {
        guard busy == nil, let i = index else { return }
        remember()
        clips.remove(at: i)
        selected = clips.isEmpty ? nil : clips[min(i, clips.count - 1)].id
    }

    func move(_ id: UUID, to target: UUID) {
        guard busy == nil, let a = clips.firstIndex(where: { $0.id == id }), let b = clips.firstIndex(where: { $0.id == target }), a != b else { return }
        clips.move(fromOffsets: [a], toOffset: b > a ? b + 1 : b)
    }

    func nudge(_ by: Int) {
        guard busy == nil, let i = index, clips.indices.contains(i + by) else { return }
        remember()
        clips.swapAt(i, i + by)
    }

    /// Works out how the clips can be saved, off the main thread
    private func replan() {
        planned += 1
        let now = planned, clips = clips, exact = exact
        queue.async { [weak self] in
            guard DispatchQueue.main.sync(execute: { self?.planned == now }) else { return }   // already out of date
            let differ = VideoTools.differ(clips), p = VideoTools.plan(clips, exact: exact)
            DispatchQueue.main.async {
                guard let self, self.planned == now else { return }
                self.differ = differ || (!exact && !p.copies && !clips.isEmpty)
                self.early = Dictionary(uniqueKeysWithValues: zip(clips.map(\.id), p.early))
            }
        }
    }

    // MARK: Adding

    func pick() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.allowedContentTypes = [.movie]
        p.message = "Choose videos to add"
        p.prompt = "Add"
        if p.runModal() == .OK { add(p.urls) }
    }

    func add(_ urls: [URL]) {
        let files = urls.filter { !$0.isDirectoryOnDisk && MediaKind.of($0) == .video }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard busy == nil, !files.isEmpty else { return }
        busy = files.count == 1 ? "Opening \(files[0].lastPathComponent)…" : "Opening \(files.count) videos…"
        let j = JobProgress { _ in }
        job = j
        queue.async {
            let opened = JobProgress.run(j) { files.map { f in Result { try JobProgress.check(); return try VideoSource(f) } } }
            DispatchQueue.main.async {
                self.busy = nil; self.job = nil
                let new = opened.compactMap { try? $0.get() }.map { Clip($0) }
                if !new.isEmpty, self.window?.isVisible == true {
                    let first = self.clips.isEmpty
                    if !first { self.remember() }
                    self.clips += new
                    if first { self.unsaved = new.count > 1 }
                    self.selected = first ? new[0].id : self.selected ?? new[0].id
                    self.window?.title = self.clips.count == 1 ? new[0].source.url.lastPathComponent : "Join videos"
                    for c in new { self.film(c.source) }
                }
                let bad = opened.compactMap { r -> String? in
                    if case .failure(let e) = r, !(e is Cancelled) { return e.localizedDescription }
                    return nil
                }
                if !bad.isEmpty { self.tell("Some videos couldn't be added", bad.joined(separator: "\n")) }
            }
        }
    }

    /// The row of pictures behind the trim bar
    private func film(_ s: VideoSource) {
        let g = AVAssetImageGenerator(asset: s.asset)
        g.appliesPreferredTrackTransform = true
        g.maximumSize = CGSize(width: 160, height: 120)
        g.requestedTimeToleranceBefore = .positiveInfinity
        g.requestedTimeToleranceAfter = .positiveInfinity
        let n = 10, id = ObjectIdentifier(s)
        let step = s.range.duration.seconds / Double(n)
        queue.async { [weak self] in
            let pics = (0..<n).compactMap { i in
                try? g.copyCGImage(at: s.range.start + CMTime(seconds: step * (Double(i) + 0.5), preferredTimescale: 600), actualTime: nil)
            }
            DispatchQueue.main.async { self?.strips[id] = pics }
        }
    }

    // MARK: Saving

    func save() {
        guard busy == nil, let first = clips.first?.source else { return }
        player.pause(); playing = false
        let clips = clips, exact = exact, dir = first.url.deletingLastPathComponent()
        // the kind of file depends on the clips, and is quick to work out
        let plan = queue.sync { VideoTools.plan(clips, exact: exact) }
        let p = NSSavePanel()
        p.allowedContentTypes = [plan.ext == "mov" ? .quickTimeMovie : .mpeg4Movie]
        p.directoryURL = dir
        let several = Set(clips.map { ObjectIdentifier($0.source) }).count > 1
        p.nameFieldStringValue = Engine.unique(dir.appendingPathComponent((several ? "Joined" : first.name + " trimmed") + "." + plan.ext)).lastPathComponent
        guard p.runModal() == .OK, let dest = p.url else { return }
        // the window is still reading it
        if clips.contains(where: { $0.source.url.resolvingSymlinksInPath().path == dest.resolvingSymlinksInPath().path }) {
            return tell("Choose another name", "“\(dest.lastPathComponent)” is one of the videos you're working on. Save under a new name to keep the original.")
        }
        let label = plan.copies ? "Saving…" : "Re-encoding…"
        busy = label
        let j = JobProgress { f in DispatchQueue.main.async { if self.busy != nil, self.busy != "Stopping…" { self.busy = "\(label) \(Int(f * 100))%" } } }
        job = j
        queue.async {
            let r = Result { try JobProgress.run(j) { try VideoTools.save(plan, to: dest) } }
            DispatchQueue.main.async {
                self.busy = nil; self.job = nil
                switch r {
                case .success: self.unsaved = false; NSWorkspace.shared.activateFileViewerSelecting([dest])
                case .failure(is Cancelled): break
                case .failure(let e): self.tell("That didn't work", e.localizedDescription)
                }
            }
        }
    }

    func cancel() { if let job { job.cancel(); busy = "Stopping…" } }

    private func tell(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}

// MARK: - Window

final class VideoWindow: NSObject, NSWindowDelegate {
    private static var open: [VideoWindow] = []
    let model = ClipModel()
    let window: NSWindow

    @discardableResult
    static func show(_ urls: [URL] = []) -> VideoWindow {
        let c = VideoWindow()
        open.append(c)
        NSApp.activate(ignoringOtherApps: true)
        c.window.makeKeyAndOrderFront(nil)
        c.model.add(urls)
        return c
    }

    private override init() {
        window = NSWindow(contentViewController: NSHostingController(rootView: ClipsView(model: model)))
        super.init()
        window.title = "Trim or join videos"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 760, height: 620))
        window.minSize = NSSize(width: 640, height: 500)
        window.center()
        if let last = VideoWindow.open.last { window.setFrameOrigin(NSPoint(x: last.window.frame.minX + 24, y: last.window.frame.minY - 24)) }
        window.delegate = self
        model.window = window
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard model.needsSaving else { return true }
        let a = NSAlert()
        a.messageText = "Close without saving?"
        a.informativeText = "Your cuts will be lost. The original videos stay as they are."
        a.addButton(withTitle: "Keep Editing")
        a.addButton(withTitle: "Close Without Saving")
        return a.runModal() == .alertSecondButtonReturn
    }

    func windowWillClose(_ note: Notification) {
        model.close()
        DispatchQueue.main.async { VideoWindow.open.removeAll { $0 === self } }
    }
}

private struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.player = player
        v.controlsStyle = .none
        v.unregisterDraggedTypes()
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) {}
    static func dismantleNSView(_ v: AVPlayerView, coordinator: ()) { v.player = nil }
}

struct ClipsView: View {
    @ObservedObject var model: ClipModel
    private let dragging = State<UUID?>(initialValue: nil)

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.s) {
                Button { model.pick() } label: { Label("Add videos…", systemImage: "plus") }
                Spacer()
                if model.clips.count > 1 {
                    tool("arrow.left", "Move clip earlier", on: (model.index ?? 0) > 0) { model.nudge(-1) }
                    tool("arrow.right", "Move clip later", on: (model.index ?? 0) < model.clips.count - 1) { model.nudge(1) }
                }
                tool("trash", "Delete clip", key: .delete) { model.delete() }
                tool("arrow.uturn.backward", "Undo", key: "z", with: .command, on: model.canUndo, always: true) { model.undo() }
            }
            .disabled(model.busy != nil)
            .padding(.horizontal, Space.l).padding(.vertical, Space.m)
            Divider()
            ZStack {
                if model.clips.isEmpty { if model.busy == nil { empty } } else { PlayerView(player: model.player) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(model.clips.isEmpty ? Color.clear : .black)
            if let c = model.current {
                VStack(spacing: Space.m) {
                    controls(c)
                    TrimBar(model: model, clock: model.clock, clip: c)
                    if model.clips.count > 1 { shelf }
                }
                .disabled(model.busy != nil)
                .padding(Space.l)
            }
            Divider()
            bar.padding(.horizontal, Space.l).padding(.vertical, Space.m)
        }
        .frame(minWidth: 640, minHeight: 480)
        .contentShape(Rectangle())
        .onDrop(of: [.fileURL], isTargeted: nil) { items in
            let group = DispatchGroup(), lock = NSLock()
            var urls: [URL] = []
            for i in items {
                group.enter()
                _ = i.loadObject(ofClass: URL.self) { u, _ in
                    if let u { lock.lock(); urls.append(u); lock.unlock() }
                    group.leave()
                }
            }
            group.notify(queue: .main) { model.add(urls) }
            return true
        }
    }

    private var empty: some View {
        VStack(spacing: Space.s) {
            Image(systemName: "film.stack").font(.system(size: 34)).foregroundStyle(.secondary)
            Text("Drop videos here").font(.system(size: 15, weight: .semibold))
            Text("Trim one, or put several in order and join them.\nEverything happens on your Mac.")
                .font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }

    private func controls(_ c: Clip) -> some View {
        HStack(spacing: Space.s) {
            Button { model.togglePlay() } label: { Image(systemName: model.playing ? "pause.fill" : "play.fill").frame(width: 18) }
                .keyboardShortcut(.space, modifiers: []).help(model.playing ? "Pause (Space)" : "Play (Space)").accessibilityLabel(model.playing ? "Pause" : "Play")
            TimeLabel(clock: model.clock, from: c.source.range.start.seconds)
            Spacer()
            Button("Start here") { model.remember(); model.setStart(model.clock.time) }.keyboardShortcut("i", modifiers: []).help("Start the clip at this spot (I)")
            Button("End here") { model.remember(); model.setEnd(model.clock.time) }.keyboardShortcut("o", modifiers: []).help("End the clip at this spot (O)")
            Button("Split") { model.split() }.keyboardShortcut("s", modifiers: []).help("Cut the clip in two at this spot (S)")
            Spacer()
            Text("\(VideoTools.clock(c.length)) kept").font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private var shelf: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Space.s) {
                ForEach(Array(model.clips.enumerated()), id: \.element.id) { i, c in
                    ClipTile(clip: c, number: i + 1, picture: picture(c), on: c.id == model.selected)
                        .onTapGesture { model.selected = c.id }
                        .onDrag { dragging.wrappedValue = c.id; model.remember(); return NSItemProvider(object: c.id.uuidString as NSString) }
                        .onDrop(of: [.text], delegate: Reorder(target: c.id, model: model, dragging: dragging.projectedValue))
                }
            }
            .padding(2)
        }
        .frame(height: 82)
    }

    /// The picture nearest to where the clip starts
    private func picture(_ c: Clip) -> CGImage? {
        guard let s = model.strips[ObjectIdentifier(c.source)], !s.isEmpty else { return nil }
        let f = (c.start - c.source.range.start).seconds / c.source.range.duration.seconds
        return s[min(s.count - 1, max(0, Int(f * Double(s.count))))]
    }

    private var bar: some View {
        HStack(spacing: Space.m) {
            if let b = model.busy {
                ProgressView().controlSize(.small)
                Text(b).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("Stop") { model.cancel() }
            } else {
                Text(note).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                if !model.differ {
                    Toggle("Exact cuts", isOn: Binding(get: { model.exact }, set: { model.exact = $0 }))
                        .help("Cuts exactly where you chose by re-encoding, which takes longer. Without it, the video is copied with no quality loss, but a clip may start a moment early.")
                }
                Button("Save Video…") { model.save() }.buttonStyle(.borderedProminent).tint(brand).keyboardShortcut("s")
            }
        }
        .disabled(model.clips.isEmpty && model.busy == nil)
        .frame(height: 30)
    }

    private var note: String {
        guard !model.clips.isEmpty else { return "" }
        let n = model.clips.count == 1 ? VideoTools.clock(model.total) : "\(model.clips.count) clips, \(VideoTools.clock(model.total))"
        if model.differ { return model.clips.count > 1 ? "\(n). These clips differ, so they'll be re-encoded to match the first." : "\(n). Will be re-encoded." }
        if model.exact { return "\(n). Will be re-encoded." }
        if let c = model.current, let e = model.early[c.id], e > 0.05 {
            return "\(n). \(model.clips.count == 1 ? "It" : "This clip") will start \(String(format: "%.1f", e)) s early."
        }
        return n
    }

    private func tool(_ symbol: String, _ help: String, key: KeyEquivalent? = nil, with m: EventModifiers = [], on: Bool = true, always: Bool = false,
                      _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 18) }
            .keyboardShortcut(key.map { KeyboardShortcut($0, modifiers: m) })
            .help(help).accessibilityLabel(help).disabled(!on || (model.clips.isEmpty && !always))
    }
}

private struct Reorder: DropDelegate {
    let target: UUID
    let model: ClipModel
    let dragging: Binding<UUID?>
    func validateDrop(info: DropInfo) -> Bool { dragging.wrappedValue != nil }
    func dropEntered(info: DropInfo) {
        if let id = dragging.wrappedValue { withAnimation(.easeOut(duration: 0.15)) { model.move(id, to: target) } }
    }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool { dragging.wrappedValue = nil; return true }
}

private struct TimeLabel: View {
    @ObservedObject var clock: ClipModel.Clock
    let from: Double
    var body: some View { Text(VideoTools.clock(clock.time - from)).font(.system(size: 12).monospacedDigit()).frame(width: 64, alignment: .leading) }
}

private struct ClipTile: View {
    let clip: Clip
    let number: Int
    let picture: CGImage?
    let on: Bool
    var body: some View {
        VStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 6).fill(.black)
                .overlay { if let picture { Image(decorative: picture, scale: 1).resizable().scaledToFit() } }
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(on ? Color.accentColor : Color.primary.opacity(0.1), lineWidth: on ? 2 : 1))
                .frame(width: 96, height: 54)
            Text("\(number) · \(VideoTools.clock(clip.length))").font(.system(size: 11).monospacedDigit()).foregroundStyle(on ? .primary : .secondary)
        }
        .contentShape(Rectangle())
        .help(clip.source.url.lastPathComponent)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Clip \(number), \(clip.source.name)")
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}

/// The whole video as a strip of pictures, with a handle at each end of the part to keep.
struct TrimBar: View {
    @ObservedObject var model: ClipModel
    @ObservedObject var clock: ClipModel.Clock
    let clip: Clip
    private enum Grab { case start, end, line }
    private let grab = State<Grab?>(initialValue: nil)
    private static let handle: CGFloat = 12, height: CGFloat = 48

    var body: some View {
        GeometryReader { g in
            let w = g.size.width - Self.handle * 2
            let a = x(clip.start.seconds, w), b = x(clip.end.seconds, w)
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(Array((model.strips[ObjectIdentifier(clip.source)] ?? []).enumerated()), id: \.offset) { _, p in
                        Image(decorative: p, scale: 1).resizable().scaledToFill().frame(width: w / 10, height: Self.height).clipped()
                    }
                }
                .frame(width: w, height: Self.height, alignment: .leading).background(Color.primary.opacity(0.08)).offset(x: Self.handle)
                Rectangle().fill(.black.opacity(0.6)).frame(width: max(0, a)).offset(x: Self.handle)
                Rectangle().fill(.black.opacity(0.6)).frame(width: max(0, w - b)).offset(x: Self.handle + b)
                Rectangle().strokeBorder(brand, lineWidth: 3).frame(width: max(0, b - a) + Self.handle * 2 - 8).offset(x: a + 4)
                knob("chevron.compact.left").offset(x: a)
                knob("chevron.compact.right").offset(x: Self.handle + b)
                Rectangle().fill(.white).frame(width: 2, height: Self.height + 8).shadow(color: .black.opacity(0.6), radius: 1)
                    .offset(x: Self.handle + x(clock.time, w) - 1)
            }
            .frame(height: Self.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                if grab.wrappedValue == nil {
                    let p = v.startLocation.x
                    let da = abs(p - (a + Self.handle / 2)), db = abs(p - (Self.handle + b + Self.handle / 2))
                    grab.wrappedValue = min(da, db) > 12 ? .line : da < db ? .start : .end
                    if grab.wrappedValue != .line { model.remember() }
                    if model.playing { model.togglePlay() }
                }
                let t = clip.source.range.start.seconds + Double((v.location.x - Self.handle) / max(1, w)) * clip.source.range.duration.seconds
                switch grab.wrappedValue {
                case .start: model.setStart(t)
                case .end: model.setEnd(t)
                default: model.seek(t)
                }
            }.onEnded { _ in grab.wrappedValue = nil })
        }
        .frame(height: Self.height)
        .accessibilityElement()
        .accessibilityLabel("Trim")
        .accessibilityValue("From \(VideoTools.clock(clip.start.seconds)) to \(VideoTools.clock(clip.end.seconds))")
    }

    private func x(_ s: Double, _ w: CGFloat) -> CGFloat {
        CGFloat(min(1, max(0, (s - clip.source.range.start.seconds) / clip.source.range.duration.seconds))) * w
    }

    private func knob(_ symbol: String) -> some View {
        RoundedRectangle(cornerRadius: 4).fill(brand).frame(width: Self.handle, height: Self.height)
            .overlay(Image(systemName: symbol).font(.system(size: 14, weight: .bold)).foregroundStyle(.white))
    }
}

import AppKit
import SwiftUI

/// Bulk mode: whole folders (or many files) go through the normal job queues – images
/// on the image queue, videos/PDFs one at a time – at full
/// speed, since the user is waiting. Progress is one small panel instead of hundreds of result cards. Nothing here exists while idle.
final class Batch: ObservableObject {
    let id = UUID()
    @Published var title: String
    @Published var total = 0
    @Published var finished = 0
    @Published var improved = 0
    @Published var failed = 0
    @Published var before: Int64 = 0
    @Published var after: Int64 = 0
    @Published var current = ""
    @Published var scanning = true
    @Published var cancelled = false
    var roots: [URL] = []
    /// Set when every file gets something new made from it, and nothing is compressed
    var making: MediaKind?
    var seen: Set<UUID> = []

    init(title: String) { self.title = title }
    var isDone: Bool { cancelled || (!scanning && finished >= total) }
    var saved: Int64 { max(0, before - after) }
}

final class Batches {
    static let shared = Batches()
    private(set) var active: Batch?
    private let lock = NSLock()
    private var cancelledIDs: Set<UUID> = []
    private var hideWork: DispatchWorkItem?

    private lazy var panel: FloatingPanel = {
        let p = FloatingPanel(size: NSSize(width: 360, height: 112))
        return p
    }()

    /// Thread-safe: checked by queued jobs before they start.
    func isCancelled(_ id: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelledIDs.contains(id)
    }

    /// Folders are scanned recursively; plain files are added as they are.
    func start(_ urls: [URL], options: Options = Options()) {
        guard !urls.isEmpty else { return }
        hideWork?.cancel()
        let b: Batch
        if let a = active, !a.isDone {
            b = a   // a second drop while busy joins the running batch
        } else {
            let name = urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items"
            b = Batch(title: name)
            active = b
            show(b)
        }
        b.scanning = true
        b.roots += urls
        b.making = options.onlyKind
        DispatchQueue.global(qos: .utility).async {
            let files = Batches.collect(urls, for: options)
            DispatchQueue.main.async {
                guard !b.cancelled else { return }
                b.total += files.count
                for f in files { Engine.shared.optimise(f, options: options, source: .manual, batch: b.id) }
                b.scanning = false
                if b.isDone { self.finish(b) }
            }
        }
    }

    /// Extracting audio or saving pages only looks at videos or PDFs, including ones Squeeze has already compressed.
    static func collect(_ urls: [URL], for options: Options = Options()) -> [URL] {
        let only = options.onlyKind
        let fm = FileManager.default
        let backups = Engine.shared.backupRoot.path
        var out: [URL] = []
        for u in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if !isDir.boolValue {
                if MediaKind.of(u) != nil { out.append(u) }
                continue
            }
            let e = fm.enumerator(at: u, includingPropertiesForKeys: [.isRegularFileKey],
                                  options: [.skipsHiddenFiles, .skipsPackageDescendants])
            while let f = e?.nextObject() as? URL {
                guard let kind = MediaKind.of(f), !f.path.hasPrefix(backups),
                      only.map { $0 == kind } ?? !Marker.isSet(f) else { continue }
                out.append(f)
            }
        }
        return out.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// Called by the app for every engine update (main thread).
    func update(_ it: Item) {
        guard let b = active, it.batch == b.id else { return }
        if it.status == .working { b.current = it.original.lastPathComponent; return }
        guard !b.seen.contains(it.id) else { return }
        b.seen.insert(it.id)
        b.finished += 1
        switch it.status {
        case .done where it.options.keepsOriginal: b.improved += 1   // a new file: nothing was saved
        case .done: b.improved += 1; b.before += it.oldSize; b.after += it.newSize
        case .failed: b.failed += 1
        default: break
        }
        if b.isDone { finish(b) }
    }

    func cancel() {
        guard let b = active else { return }
        lock.lock(); cancelledIDs.insert(b.id); lock.unlock()
        b.cancelled = true
        Engine.shared.cancelRunning(batch: b.id)
        finish(b)
    }

    func dismiss() {
        hideWork?.cancel()
        panel.orderOut(nil)
        if active?.isDone == true { active = nil }
    }

    private func finish(_ b: Batch) {
        b.current = ""
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.active === b, b.isDone else { return }   // more may have been added
            self.dismiss()
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: w)
    }

    private func show(_ b: Batch) {
        guard let screen = NSScreen.main else { return }
        panel.contentView = NSHostingView(rootView: BatchView(batch: b))
        let vf = screen.visibleFrame
        let size = NSSize(width: 360, height: 112)
        panel.setFrame(NSRect(x: vf.maxX - size.width - 8, y: vf.maxY - size.height - 8, width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
    }
}

struct BatchView: View {
    @ObservedObject var batch: Batch

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.s) {
                Image(systemName: batch.isDone ? (batch.cancelled ? "stop.circle.fill" : "checkmark.circle.fill") : "square.stack.3d.down.right.fill")
                    .foregroundStyle(batch.isDone && !batch.cancelled ? brand : .secondary)
                Text(headline).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: Space.s)
                if batch.isDone {
                    Button("Show") { NSWorkspace.shared.activateFileViewerSelecting(batch.roots) }
                        .controlSize(.small)
                    Button { Batches.shared.dismiss() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).help("Close")
                } else {
                    Button("Stop") { Batches.shared.cancel() }.controlSize(.small)
                }
            }
            if batch.scanning && batch.total == 0 {
                ProgressView().progressViewStyle(.linear)
            } else {
                ProgressView(value: Double(batch.finished), total: Double(max(1, batch.total)))
                    .tint(brand)
            }
            HStack {
                Text(detail).foregroundStyle(.secondary)
                Spacer()
                if batch.saved > 0 {
                    Text("−\(formatBytes(batch.saved))").fontWeight(.semibold).foregroundStyle(brand)
                }
            }
            .font(.system(size: 11).monospacedDigit())
            Text(batch.current.isEmpty ? " " : batch.current)
                .font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
        }
        .padding(Space.m)
        .frame(width: 344)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.08)))
        .padding(Space.s)
    }

    private var headline: String {
        if batch.cancelled { return "Stopped – \(batch.title)" }
        if batch.isDone { return "Done – \(batch.title)" }
        return batch.scanning && batch.total == 0 ? "Scanning \(batch.title)…" : "\(batch.making == .video ? "Extracting audio from" : batch.making == .pdf ? "Saving pages of" : "Optimising") \(batch.title)"
    }

    private var detail: String {
        if batch.isDone {
            var s = "\(batch.improved) of \(batch.total) \(batch.making == nil ? "smaller" : "done")"
            if batch.failed > 0 { s += " · \(batch.failed) failed" }
            return s
        }
        return "\(batch.finished) of \(batch.total)" + (batch.scanning ? "+" : "")
    }
}

import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// The pages in one PDF window. Everything here is a plan until it's saved: the files the
/// pages came from are never changed, unless the user saves over one.
final class PageModel: ObservableObject {
    @Published var pages: [PageRef] = [] { didSet { revision += 1 } }
    @Published var selected: Set<UUID> = []
    @Published var busy: String?
    private(set) var revision = 0
    /// The page being signed, the thing selected on it, and what the next click places
    @Published var signing: UUID?
    @Published var stamp: UUID?
    @Published var armed: Stamp.Kind?
    var shapes: [UUID: PageShape] = [:]
    /// Go straight to signing once the file is open
    var signFirst = false
    private var history: [[PageRef]] = []
    var unsaved = false { didSet { window?.isDocumentEdited = unsaved } }
    weak var window: NSWindow?
    /// Drawing, saving and exporting take turns here, since PDFKit pages aren't safe to share
    let queue = DispatchQueue(label: "squeeze.pdf", qos: .userInitiated)

    var canUndo: Bool { !history.isEmpty }
    /// The selection in page order, or every page when nothing is selected
    var chosen: [PageRef] { selected.isEmpty ? pages : pages.filter { selected.contains($0.id) } }
    var partial: Bool { !selected.isEmpty && selected.count < pages.count }
    var severalFiles: Bool { Set(pages.map { ObjectIdentifier($0.source) }).count > 1 }

    // MARK: Editing

    private func edit(_ change: () -> Void) {
        remember()
        change()
        selected.formIntersection(pages.map(\.id))
    }

    func remember() {
        history.append(pages)
        if history.count > 50 { history.removeFirst() }
        unsaved = true
    }

    func undo() {
        guard busy == nil, let last = history.popLast() else { return }
        pages = last
        selected.formIntersection(pages.map(\.id))
        unsaved = canUndo
        if signing != nil, signingIndex == nil { signing = nil }
    }

    func rotate(_ by: Int) {
        guard busy == nil, !pages.isEmpty else { return }
        let ids = Set(chosen.map(\.id))
        edit { for i in pages.indices where ids.contains(pages[i].id) { pages[i].turn = (pages[i].turn + by + 360) % 360 } }
    }

    func deleteSelected() {
        guard busy == nil, !selected.isEmpty else { return }
        edit { pages.removeAll { selected.contains($0.id) } }
    }

    func move(_ ids: Set<UUID>, to index: Int) {
        guard busy == nil else { return }
        let moving = pages.filter { ids.contains($0.id) }
        let before = pages.prefix(index).filter { !ids.contains($0.id) }.count
        var rest = pages.filter { !ids.contains($0.id) }
        rest.insert(contentsOf: moving, at: before)
        guard rest != pages else { return }
        edit { pages = rest }
    }

    // MARK: Adding

    /// Opening can take a moment (big scans, HEIC photos), so it's done off the main thread.
    func add(_ urls: [URL], at index: Int? = nil) {
        let files = urls.filter { !$0.isDirectoryOnDisk && [.pdf, .image].contains(MediaKind.of($0)) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard busy == nil, !files.isEmpty else { return }
        busy = files.count == 1 ? "Opening \(files[0].lastPathComponent)…" : "Opening \(files.count) files…"
        let first = pages.isEmpty
        queue.async {
            let opened = files.map { url in autoreleasepool { Result { try PageSource(url) } } }
            DispatchQueue.main.async {
                self.busy = nil
                var new: [PageRef] = [], problems: [String] = []
                for (url, r) in zip(files, opened) {
                    switch r {
                    case .success(let s): new += s.pages
                    case .failure(let e as PageSource.Locked):
                        if let pw = PDFUnlocker.ask(url, e.needsOwner ? .permissionsOnly : .openPassword, toEdit: true),
                           let s = try? PageSource(url, password: pw) { new += s.pages }
                    case .failure(let e): problems.append(e.localizedDescription)
                    }
                }
                if !new.isEmpty {
                    let at = min(index ?? self.pages.count, self.pages.count)
                    if first { self.pages = new; self.unsaved = files.count > 1 }   // nothing to undo to
                    else { self.edit { self.pages.insert(contentsOf: new, at: at) } }
                    self.window?.title = self.title
                    if self.signFirst { self.signFirst = false; self.startSigning() }
                }
                if !problems.isEmpty { self.tell("Some files couldn't be added", problems.joined(separator: "\n")) }
            }
        }
    }

    var title: String { pages.isEmpty ? "PDF tools" : severalFiles ? "Combined PDF" : pages[0].source.url.lastPathComponent }

    func pick() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.allowedContentTypes = [.pdf, .image]
        p.message = "Choose PDFs and images to add"
        p.prompt = "Add"
        guard p.runModal() == .OK else { return }
        add(p.urls)
    }

    // MARK: Saving

    private var baseName: String { severalFiles ? "Combined" : pages.first?.source.name ?? "Pages" }
    private var home: URL? { pages.first?.source.url }

    func save(_ refs: [PageRef], protect: Bool = false) {
        guard busy == nil, !refs.isEmpty, let home else { return }
        var password: String?
        if protect {
            guard let pw = askNewPassword() else { return }
            password = pw
        }
        let all = refs.count == pages.count
        let p = NSSavePanel()
        p.allowedContentTypes = [.pdf]
        p.directoryURL = home.deletingLastPathComponent()
        let suffix = protect ? " protected" : refs.contains { !$0.stamps.isEmpty } ? " signed" : all ? (severalFiles ? "" : " edited") : " selected pages"
        p.nameFieldStringValue = Engine.unique(home.deletingLastPathComponent().appendingPathComponent(baseName + suffix + ".pdf")).lastPathComponent
        guard p.runModal() == .OK, let dest = p.url else { return }
        run("Saving…") { try PDFTools.save(refs, to: dest, password: password); return dest } then: {
            if all { self.unsaved = false }
        }
    }

    func images(_ format: String) {
        let refs = chosen, name = baseName
        folderJob("Saving \(format.uppercased())s…", "\(name) \(format.uppercased())") { try PDFTools.images(refs, format, name: name, into: $0) }
    }

    func split(_ groups: [[Int]]) {
        let refs = pages, name = baseName
        folderJob("Splitting…", "\(name) split") { try PDFTools.split(refs, groups, name: name, into: $0) }
    }

    func saveText() {
        guard let home else { return }
        let refs = chosen, name = baseName
        run("Reading the text…") {
            let t = try PDFTools.text(refs)
            let work = try PDFTools.workFolder()
            defer { try? FileManager.default.removeItem(at: work) }
            let f = work.appendingPathComponent("out.txt")
            try t.write(to: f, atomically: true, encoding: .utf8)
            let dest = Engine.unique(home.deletingLastPathComponent().appendingPathComponent(name + ".txt"))
            try PDFTools.finish(f, at: dest, like: home)
            return dest
        }
    }

    func splitEvery() {
        guard let t = ask("Split into files of how many pages?", "For example, 2 turns \(pages.count) pages into \(Int((Double(pages.count) / 2).rounded(.up))) files.",
                          "2", "Split", check: { Int($0.trimmingCharacters(in: .whitespaces)).map { $0 >= 1 && $0 < self.pages.count } ?? false },
                          problem: "Enter a number from 1 to \(pages.count - 1).") else { return }
        split(PDFTools.chunks(Int(t.trimmingCharacters(in: .whitespaces))!, count: pages.count))
    }

    func splitRanges() {
        let n = pages.count
        guard let t = ask("Which pages go in each file?", "Separate files with commas. “1-3, 4-\(n)” makes two files.",
                          "1-\(max(1, n / 2)), \(n / 2 + 1)-\(n)", "Split", check: { PDFTools.ranges($0, count: n) != nil },
                          problem: "Use page numbers from 1 to \(n), such as “1-3, 5”."),
              let g = PDFTools.ranges(t, count: n) else { return }
        split(g)
    }

    private func folderJob(_ label: String, _ name: String, _ make: @escaping (URL) throws -> Void) {
        guard let home else { return }
        run(label) {
            let work = try PDFTools.workFolder()
            defer { try? FileManager.default.removeItem(at: work) }
            let folder = work.appendingPathComponent("out", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try make(folder)
            return try PDFTools.deliver(folder, name: name, beside: home)
        }
    }

    private var job: JobProgress?
    func cancel() { job?.cancel(); busy = "Stopping…" }

    /// Runs off the main thread, then shows the result in Finder.
    private func run(_ label: String, _ work: @escaping () throws -> URL, then: @escaping () -> Void = {}) {
        guard busy == nil else { return }
        busy = label
        let j = JobProgress { f in DispatchQueue.main.async { if self.busy != nil, self.busy != "Stopping…" { self.busy = "\(label) \(Int(f * 100))%" } } }
        job = j
        queue.async {
            let r = Result { try JobProgress.run(j, work) }
            DispatchQueue.main.async {
                self.busy = nil
                self.job = nil
                switch r {
                case .success(let url): then(); NSWorkspace.shared.activateFileViewerSelecting([url])
                case .failure(is Cancelled): break
                case .failure(let e): self.tell("That didn't work", e.localizedDescription)
                }
            }
        }
    }

    // MARK: Questions

    private func tell(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }

    private func ask(_ title: String, _ text: String, _ value: String, _ action: String, check: (String) -> Bool, problem: String) -> String? {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = value
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.accessoryView = field
        a.addButton(withTitle: action)
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        while a.runModal() == .alertFirstButtonReturn {
            if check(field.stringValue) { return field.stringValue }
            a.informativeText = problem
        }
        return nil
    }

    private func askNewPassword() -> String? {
        let one = NSSecureTextField(frame: NSRect(x: 0, y: 32, width: 260, height: 24))
        let two = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        one.placeholderString = "Password"
        two.placeholderString = "Password again"
        one.nextKeyView = two
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 56))
        box.addSubview(one); box.addSubview(two)
        let a = NSAlert()
        a.messageText = "Save a copy that needs a password"
        a.informativeText = "Anyone opening the copy will need this password. Squeeze doesn't keep it, so make sure you can find it again."
        a.accessoryView = box
        a.addButton(withTitle: "Continue")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = one
        while a.runModal() == .alertFirstButtonReturn {
            // the PDF format only reads the first 32 characters of this kind of password
            if one.stringValue.isEmpty { a.informativeText = "Enter a password." }
            else if one.stringValue.utf8.count > 32 { a.informativeText = "Use 32 characters or fewer." }
            else if one.stringValue != two.stringValue { a.informativeText = "The two passwords don't match."; two.stringValue = "" }
            else { return one.stringValue }
        }
        return nil
    }
}

// MARK: - Window

final class PDFWindow: NSObject, NSWindowDelegate {
    private static var open: [PDFWindow] = []
    let model = PageModel()
    let window: NSWindow

    /// Each call gets its own window, so pages of unrelated files never end up mixed.
    @discardableResult
    static func show(_ urls: [URL] = [], sign: Bool = false) -> PDFWindow {
        let c = PDFWindow()
        c.model.signFirst = sign
        open.append(c)
        NSApp.activate(ignoringOtherApps: true)
        c.window.makeKeyAndOrderFront(nil)
        c.model.add(urls)
        return c
    }

    private override init() {
        window = NSWindow(contentViewController: NSHostingController(rootView: PagesView(model: model)))
        super.init()
        window.title = "PDF tools"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 760, height: 580))
        window.minSize = NSSize(width: 620, height: 420)
        window.center()
        if let last = PDFWindow.open.last { window.setFrameOrigin(NSPoint(x: last.window.frame.minX + 24, y: last.window.frame.minY - 24)) }
        window.delegate = self
        model.window = window
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard model.unsaved, !model.pages.isEmpty else { return true }
        let a = NSAlert()
        a.messageText = "Close without saving?"
        a.informativeText = "Your changes to these pages will be lost. The original files stay as they are."
        a.addButton(withTitle: "Keep Editing")
        a.addButton(withTitle: "Close Without Saving")
        return a.runModal() == .alertSecondButtonReturn
    }

    func windowWillClose(_ note: Notification) {
        if model.busy != nil { model.cancel() }
        // gone with its pages and thumbnails: nothing stays in memory once it's closed
        DispatchQueue.main.async { PDFWindow.open.removeAll { $0 === self } }
    }
}

struct PagesView: View {
    @ObservedObject var model: PageModel

    var body: some View {
        // the grid stays underneath, so it keeps its place
        ZStack {
            pages.opacity(model.signing == nil ? 1 : 0).disabled(model.signing != nil)
            if model.signing != nil { SignView(model: model).background(Color(nsColor: .windowBackgroundColor)) }
        }
        .frame(minWidth: 620, minHeight: 400)
    }

    private var pages: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.s) {
                Button { model.pick() } label: { Label("Add files…", systemImage: "plus") }
                Spacer()
                Button { model.startSigning() } label: { Label("Sign", systemImage: "signature") }
                    .help("Add your signature, initials, the date or text").disabled(model.pages.isEmpty)
                tool("rotate.left", "Rotate left") { model.rotate(-90) }
                tool("rotate.right", "Rotate right") { model.rotate(90) }
                tool("trash", "Delete the selected pages") { model.deleteSelected() }.disabled(model.selected.isEmpty)
                tool("arrow.uturn.backward", "Undo") { model.undo() }.disabled(!model.canUndo)
            }
            .disabled(model.busy != nil)
            .padding(.horizontal, Space.l).padding(.vertical, Space.m)
            Divider()
            ZStack {
                PageGrid(model: model)
                if model.pages.isEmpty && model.busy == nil { empty }
            }
            Divider()
            bar.padding(.horizontal, Space.l).padding(.vertical, Space.m)
        }
    }

    private var empty: some View {
        VStack(spacing: Space.s) {
            Image(systemName: "doc.on.doc").font(.system(size: 34)).foregroundStyle(.secondary)
            Text("Drop PDFs and images here").font(.system(size: 15, weight: .semibold))
            Text("Combine, reorder, sign, split or convert them.\nEverything happens on your Mac.")
                .font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .allowsHitTesting(false)
    }

    private var bar: some View {
        HStack(spacing: Space.s) {
            if let b = model.busy {
                ProgressView().controlSize(.small)
                Text(b).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if !b.hasPrefix("Opening") { Button("Stop") { model.cancel() } }
            } else {
                Text(count).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Group {
                    Menu("Split") {
                        Button("Every page into its own file") { model.split(PDFTools.chunks(1, count: model.pages.count)) }
                        Button("Every few pages…") { model.splitEvery() }
                        Button("By page numbers…") { model.splitRanges() }
                    }
                    .disabled(model.pages.count < 2)
                    Menu("Export") {
                        Button("\(what) as JPG") { model.images("jpg") }
                        Button("\(what) as PNG") { model.images("png") }
                        Button("\(what) as text") { model.saveText() }
                        Divider()
                        Button("PDF with a password…") { model.save(model.pages, protect: true) }
                    }
                }
                .fixedSize()
                if model.partial { Button("Save \(model.selected.count) selected…") { model.save(model.chosen) } }
                Button("Save PDF…") { model.save(model.pages) }
                    .buttonStyle(.borderedProminent).tint(brand).keyboardShortcut("s")
            }
        }
        .disabled(model.pages.isEmpty && model.busy == nil)
        .frame(height: 24)
    }

    private var what: String { model.partial ? (model.selected.count == 1 ? "Selected page" : "\(model.selected.count) selected pages") : "All pages" }
    private var count: String {
        guard !model.pages.isEmpty else { return "" }
        let n = model.pages.count == 1 ? "1 page" : "\(model.pages.count) pages"
        return model.selected.isEmpty ? n : "\(n), \(model.selected.count) selected"
    }

    private func tool(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 18) }
            .help(help).accessibilityLabel(help).disabled(model.pages.isEmpty)
    }
}

// MARK: - Page grid

/// AppKit's own grid: it only draws the pages on screen, and brings multi-select, the
/// keyboard and drag to reorder with it.
struct PageGrid: NSViewRepresentable {
    @ObservedObject var model: PageModel

    func makeCoordinator() -> Grid { Grid(model) }

    func makeNSView(context: Context) -> NSScrollView {
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = PageCell.size
        layout.minimumInteritemSpacing = Space.s
        layout.minimumLineSpacing = Space.m
        layout.sectionInset = NSEdgeInsets(top: Space.l, left: Space.l, bottom: Space.l, right: Space.l)
        let v = PageCollection()
        v.model = model
        v.collectionViewLayout = layout
        v.isSelectable = true
        v.allowsMultipleSelection = true
        v.allowsEmptySelection = true
        v.backgroundColors = [.clear]
        v.register(PageCell.self, forItemWithIdentifier: PageCell.id)
        v.registerForDraggedTypes([.fileURL, Grid.type])
        v.setDraggingSourceOperationMask(.move, forLocal: true)
        v.dataSource = context.coordinator
        v.delegate = context.coordinator
        let s = NSScrollView()
        s.documentView = v
        s.hasVerticalScroller = true
        s.drawsBackground = false
        return s
    }

    func updateNSView(_ s: NSScrollView, context: Context) {
        guard let v = s.documentView as? NSCollectionView else { return }
        let g = context.coordinator
        if g.shown != model.revision { g.shown = model.revision; v.reloadData() }
        let want = Set(model.pages.indices.filter { model.selected.contains(model.pages[$0].id) }.map { IndexPath(item: $0, section: 0) })
        if v.selectionIndexPaths != want { v.selectionIndexPaths = want }
    }

    final class Grid: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        static let type = NSPasteboard.PasteboardType("local.squeeze.pages")
        let model: PageModel
        var shown = -1
        private let thumbs = NSCache<NSString, NSImage>()
        private var dragged: Set<UUID> = []

        init(_ m: PageModel) { model = m; thumbs.countLimit = 150 }

        func collectionView(_ v: NSCollectionView, numberOfItemsInSection s: Int) -> Int { model.pages.count }

        func collectionView(_ v: NSCollectionView, itemForRepresentedObjectAt p: IndexPath) -> NSCollectionViewItem {
            let cell = v.makeItem(withIdentifier: PageCell.id, for: p) as! PageCell
            let ref = model.pages[p.item]
            cell.show(ref, number: p.item + 1, file: model.severalFiles ? ref.source.name : nil)
            let key = "\(ref.id)|\(ref.turn)|\(ref.stamps.map { "\($0.id)\($0.center)\($0.size)\($0.text ?? "")" })" as NSString
            if let t = thumbs.object(forKey: key) { cell.picture.image = t; return cell }
            model.queue.async { [weak self, weak cell] in
                // scrolled past while waiting: don't bother
                guard DispatchQueue.main.sync(execute: { cell?.ref == ref }), let page = ref.source.preview.page(at: ref.index) else { return }
                let box = page.bounds(for: .cropBox)
                guard let img = PDFTools.draw(page, ref.turn, scale: 280 / max(1, box.width, box.height), stamps: ref.stamps) else { return }
                let t = NSImage(cgImage: img, size: NSSize(width: img.width / 2, height: img.height / 2))
                DispatchQueue.main.async {
                    self?.thumbs.setObject(t, forKey: key)
                    if let cell, cell.ref == ref { cell.picture.image = t }
                }
            }
            return cell
        }

        private func sync(_ v: NSCollectionView) {
            model.selected = Set(v.selectionIndexPaths.compactMap { $0.item < model.pages.count ? model.pages[$0.item].id : nil })
        }
        func collectionView(_ v: NSCollectionView, didSelectItemsAt p: Set<IndexPath>) { sync(v) }
        func collectionView(_ v: NSCollectionView, didDeselectItemsAt p: Set<IndexPath>) { sync(v) }

        func collectionView(_ v: NSCollectionView, pasteboardWriterForItemAt p: IndexPath) -> NSPasteboardWriting? {
            let i = NSPasteboardItem()
            i.setString(model.pages[p.item].id.uuidString, forType: Grid.type)
            return i
        }

        func collectionView(_ v: NSCollectionView, draggingSession s: NSDraggingSession, willBeginAt pt: NSPoint, forItemsAt p: Set<IndexPath>) {
            dragged = Set(p.map { model.pages[$0.item].id })
        }

        func collectionView(_ v: NSCollectionView, draggingSession s: NSDraggingSession, endedAt pt: NSPoint, dragOperation op: NSDragOperation) { dragged = [] }

        func collectionView(_ v: NSCollectionView, validateDrop info: NSDraggingInfo, proposedIndexPath p: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                            dropOperation op: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
            guard model.busy == nil else { return [] }
            op.pointee = .before
            return info.draggingSource as? NSCollectionView === v ? .move : .copy
        }

        func collectionView(_ v: NSCollectionView, acceptDrop info: NSDraggingInfo, indexPath p: IndexPath, dropOperation op: NSCollectionView.DropOperation) -> Bool {
            if info.draggingSource as? NSCollectionView === v {
                guard !dragged.isEmpty else { return false }
                model.move(dragged, to: p.item)
                return true
            }
            let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            guard !urls.isEmpty else { return false }
            DispatchQueue.main.async { self.model.add(urls, at: p.item) }   // may ask for a password: let the drag end first
            return true
        }
    }
}

final class PageCollection: NSCollectionView {
    weak var model: PageModel?
    override func keyDown(with e: NSEvent) {
        if e.keyCode == 51 || e.keyCode == 117 { model?.deleteSelected() } else { super.keyDown(with: e) }
    }
    @objc func undo(_ sender: Any?) { model?.undo() }
}

final class PageCell: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("page")
    static let size = NSSize(width: 128, height: 176)
    let picture = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let back = NSView()
    var ref: PageRef?

    override func loadView() {
        view = NSView(frame: NSRect(origin: .zero, size: PageCell.size))
        back.frame = NSRect(x: 0, y: 24, width: 128, height: 152)
        back.wantsLayer = true
        back.layer?.cornerRadius = 8
        picture.frame = NSRect(x: 6, y: 30, width: 116, height: 140)
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.wantsLayer = true
        picture.shadow = { let s = NSShadow(); s.shadowColor = .black.withAlphaComponent(0.25); s.shadowBlurRadius = 3; s.shadowOffset = NSSize(width: 0, height: -1); return s }()
        picture.unregisterDraggedTypes()   // or it swallows files dropped on a page
        label.frame = NSRect(x: 0, y: 2, width: 128, height: 18)
        label.alignment = .center
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingMiddle
        for v in [back, picture, label] { view.addSubview(v) }
    }

    func show(_ r: PageRef, number: Int, file: String?) {
        ref = r
        picture.image = nil
        label.stringValue = file.map { "\(number) · \($0)" } ?? "\(number)"
        view.toolTip = "Page \(r.index + 1) of \(r.source.url.lastPathComponent)"
        view.setAccessibilityLabel("Page \(number)")
        paint()
    }

    override var isSelected: Bool { didSet { paint() } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet { paint() } }

    private func paint() {
        let on = isSelected || highlightState == .forSelection
        back.layer?.backgroundColor = on ? NSColor.controlAccentColor.withAlphaComponent(0.28).cgColor : nil
        label.textColor = on ? .labelColor : .secondaryLabelColor
    }
}

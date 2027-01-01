import AppKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// A PDF or image that pages come from. It keeps the file's original bytes, so every save
/// starts from untouched pages and nothing done in the window can change the file.
final class PageSource {
    let url: URL
    private let data: Data
    private let password: String?
    /// For thumbnails only. Saving opens its own copy.
    let preview: PDFDocument

    var name: String { url.deletingPathExtension().lastPathComponent }
    var size: Int { data.count }

    struct Locked: Error { let needsOwner: Bool }

    init(_ url: URL, password: String? = nil) throws {
        self.url = url
        self.password = password
        switch MediaKind.of(url) {
        case .pdf:
            guard let d = try? Data(contentsOf: url, options: .mappedIfSafe) else { throw OptError("Can't open \(url.lastPathComponent)") }
            data = d
        case .image: data = try PDFTools.pdf(fromImage: url)
        default: throw OptError("\(url.lastPathComponent) isn't a PDF or an image")
        }
        guard let doc = PDFDocument(data: data) else { throw OptError("\(url.lastPathComponent) is damaged, or not a PDF") }
        if doc.isEncrypted {
            let wasLocked = doc.isLocked
            guard let password else { throw Locked(needsOwner: !wasLocked) }
            guard doc.unlock(withPassword: password), wasLocked || doc.permissionsStatus == .owner else { throw OptError("Wrong password") }
        }
        guard doc.pageCount > 0 else { throw OptError("\(url.lastPathComponent) has no pages") }
        preview = doc
    }

    func open() throws -> PDFDocument {
        guard let doc = PDFDocument(data: data) else { throw OptError("Can't read \(url.lastPathComponent)") }
        if let password { _ = doc.unlock(withPassword: password) }
        return doc
    }

    var pages: [PageRef] { (0..<preview.pageCount).map { PageRef(source: self, index: $0) } }
}

struct PageRef: Identifiable, Equatable {
    let id = UUID()
    let source: PageSource
    let index: Int
    var turn = 0        // degrees clockwise, on top of the page's own rotation
    var stamps: [Stamp] = []
    static func == (a: PageRef, b: PageRef) -> Bool { a.id == b.id && a.turn == b.turn && a.stamps == b.stamps }
}

/// Combine, split, rotate and convert PDFs, entirely on this Mac.
enum PDFTools {
    static let imageFormats = ["jpg", "png"]
    /// Sharp on screen and good enough to print
    static let exportDPI: CGFloat = 200

    // MARK: Building a PDF

    private static var originals: UInt8 = 0

    /// A new document with just these pages. Links and bookmarks come along when the page
    /// they point to does. Pages left out aren't in the file at all, not merely hidden.
    static func build(_ refs: [PageRef]) throws -> PDFDocument {
        guard !refs.isEmpty else { throw OptError("No pages to save") }
        let out = PDFDocument()
        var docs: [ObjectIdentifier: PDFDocument] = [:]
        var order: [ObjectIdentifier] = []
        struct Key: Hashable { let doc: ObjectIdentifier; let index: Int }
        var placed: [Key: PDFPage] = [:]
        var links: [(PDFAnnotation, Key, CGPoint)] = []
        for r in refs {
            try JobProgress.check()
            let id = ObjectIdentifier(r.source)
            if docs[id] == nil { docs[id] = try r.source.open(); order.append(id) }
            let doc = docs[id]!
            guard let page = doc.page(at: r.index) else { throw OptError("Can't read page \(r.index + 1) of \(r.source.url.lastPathComponent)") }
            for a in page.annotations where a.type == "Link" {
                guard let d = a.destination ?? (a.action as? PDFActionGoTo)?.destination else { continue }   // a web link
                // one that already pointed nowhere would end up pointing at page 1
                links.append((a, Key(doc: id, index: d.page.map { doc.index(for: $0) } ?? -1), d.point))
            }
            placed[Key(doc: id, index: r.index)] = page
        }
        // Before the bookmarks, so they point to the signed page
        for r in refs where !r.stamps.isEmpty {
            try JobProgress.check()
            let key = Key(doc: ObjectIdentifier(r.source), index: r.index)
            placed[key] = try stamped(placed[key]!, r.stamps)
        }
        // Read before the pages move: afterwards a bookmark no longer knows its page number
        let outline = PDFOutline()
        for id in order {
            guard let doc = docs[id], let root = doc.outlineRoot else { continue }
            copyOutline(root, into: outline) { dest in
                guard let p = dest.page, let new = placed[Key(doc: id, index: doc.index(for: p))] else { return nil }
                return PDFDestination(page: new, at: dest.point)
            }
        }
        for r in refs {
            let page = placed[Key(doc: ObjectIdentifier(r.source), index: r.index)]!
            page.rotation = (page.rotation + r.turn) % 360
            out.insert(page, at: out.pageCount)
        }
        for (a, key, point) in links {
            if let target = placed[key] { a.action = PDFActionGoTo(destination: PDFDestination(page: target, at: point)) }
            else { a.page?.removeAnnotation(a) }
        }
        if outline.numberOfChildren > 0 { out.outlineRoot = outline }
        // Form fields and notes still read from the original file while this is written
        objc_setAssociatedObject(out, &originals, Array(docs.values), .OBJC_ASSOCIATION_RETAIN)
        if order.count == 1, let attrs = docs[order[0]]?.documentAttributes, MediaKind.of(refs[0].source.url) == .pdf { out.documentAttributes = attrs }
        return out
    }

    /// The page with the signature drawn into it, rather than laid on top where the next person
    /// could drag it off. Links, form fields and notes stay as they were.
    private static func stamped(_ page: PDFPage, _ stamps: [Stamp]) throws -> PDFPage {
        let data = NSMutableData()
        var box = page.bounds(for: .mediaBox)
        guard let ref = page.pageRef, let consumer = CGDataConsumer(data: data), let c = CGContext(consumer: consumer, mediaBox: &box, nil) else { throw OptError("Couldn't sign the page") }
        c.beginPage(mediaBox: &box)
        c.saveGState()
        c.drawPDFPage(ref)
        c.restoreGState()
        for s in stamps { s.draw(c) }
        c.endPage()
        c.closePDF()
        guard let new = PDFDocument(data: data as Data)?.page(at: 0) else { throw OptError("Couldn't sign the page") }
        new.setBounds(page.bounds(for: .cropBox), for: .cropBox)
        new.rotation = page.rotation
        for a in page.annotations { page.removeAnnotation(a); new.addAnnotation(a) }
        return new
    }

    private static func copyOutline(_ from: PDFOutline, into to: PDFOutline, _ map: (PDFDestination) -> PDFDestination?) {
        for i in 0..<from.numberOfChildren {
            guard let c = from.child(at: i) else { continue }
            let new = PDFOutline()
            new.label = c.label
            new.destination = (c.destination ?? (c.action as? PDFActionGoTo)?.destination).flatMap(map)
            copyOutline(c, into: new, map)
            new.isOpen = c.isOpen
            // a heading whose own page was left out stays only if something under it is still there
            if new.destination != nil || new.numberOfChildren > 0 { to.insertChild(new, at: to.numberOfChildren) }
        }
    }

    /// Writes the pages to `dest`, replacing it in one step if it exists.
    static func save(_ refs: [PageRef], to dest: URL, password: String? = nil) throws {
        let work = try workFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        try finish(write(refs, work.appendingPathComponent("out.pdf"), password: password), at: dest, like: refs[0].source.url)
    }

    /// Packing takes a moment per file, so a long split stops trying once it clearly isn't helping.
    private final class Packing { var misses = 0; var worthTrying: Bool { misses < 3 } }

    private static func write(_ refs: [PageRef], _ out: URL, password: String? = nil, packing: Packing = Packing()) throws -> URL {
        let doc = try build(refs)
        let fields = (0..<doc.pageCount).contains { doc.page(at: $0)?.annotations.contains { $0.type == "Widget" } == true }
        let options: [PDFDocumentWriteOption: Any] = password.map { [.userPasswordOption: $0, .ownerPasswordOption: $0] } ?? [:]
        guard doc.write(to: out, withOptions: options) else { throw OptError("Couldn't write the PDF") }
        // macOS stores some pictures less tightly than the original did. Ghostscript packs them
        // again without changing a pixel. It would flatten form fields, so forms are left alone.
        var used: [ObjectIdentifier: (PageSource, Int)] = [:]
        for r in refs { used[ObjectIdentifier(r.source), default: (r.source, 0)].1 += 1 }
        let expected = used.values.reduce(0.0) { $0 + Double($1.0.size) * Double($1.1) / Double($1.0.preview.pageCount) }
        if password == nil, !fields, packing.worthTrying, Double(fileSize(out)) > expected * 1.15 + 50_000, let gs = Tools.gs {
            let packed = out.deletingLastPathComponent().appendingPathComponent("packed.pdf")
            if (try? Tools.run(gs, PDFUnlocker.losslessArgs + ["-sOutputFile=\(packed.path)", out.path], timeout: 600))?.status == 0,
               fileSize(packed) > 0, fileSize(packed) < fileSize(out),
               CGPDFDocument(packed as CFURL)?.numberOfPages == refs.count {
                packing.misses = Double(fileSize(packed)) < Double(fileSize(out)) * 0.9 ? 0 : packing.misses + 1
                return packed
            }
            packing.misses += 1
            try JobProgress.check()
        }
        return out
    }

    // MARK: Splitting

    /// "1-3, 5, 8-" → [[1,2,3],[5],[8…last]] as zero-based indexes; nil when it makes no sense.
    static func ranges(_ text: String, count: Int) -> [[Int]]? {
        var out: [[Int]] = []
        for part in text.split(separator: ",", omittingEmptySubsequences: true) {
            let p = part.replacingOccurrences(of: "–", with: "-").filter { !$0.isWhitespace }
            if p.isEmpty { continue }
            let ends = p.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            guard ends.count <= 2, let a = ends[0].isEmpty && ends.count == 2 ? 1 : Int(ends[0]) else { return nil }
            let b = ends.count == 1 ? a : ends[1].isEmpty ? count : Int(ends[1]) ?? 0
            guard p != "-", a >= 1, b >= a, b <= count else { return nil }
            out.append(Array(a - 1...b - 1))
        }
        return out.isEmpty ? nil : out
    }

    static func chunks(_ n: Int, count: Int) -> [[Int]] {
        stride(from: 0, to: count, by: max(1, n)).map { Array($0..<min($0 + max(1, n), count)) }
    }

    /// One PDF per group, in `folder`. Named by page: "report 01.pdf", "report 04-06.pdf".
    static func split(_ refs: [PageRef], _ groups: [[Int]], name: String, into folder: URL) throws {
        var taken: Set<String> = []
        let packing = Packing()
        for (i, g) in groups.enumerated() {
            try JobProgress.check()
            try autoreleasepool {
                let base = "\(name) \(pad(g[0] + 1, refs.count))" + (g.count > 1 ? "-\(pad(g.last! + 1, refs.count))" : "")
                var file = base, n = 2
                while !taken.insert(file).inserted { file = "\(base) (\(n))"; n += 1 }   // the same pages asked for twice
                let work = try workFolder()
                defer { try? FileManager.default.removeItem(at: work) }
                let made = try write(g.map { refs[$0] }, work.appendingPathComponent("out.pdf"), packing: packing)
                try FileManager.default.moveItem(at: made, to: folder.appendingPathComponent(file + ".pdf"))
            }
            JobProgress.current?.report(Double(i + 1) / Double(groups.count))
        }
    }

    // MARK: Pages → images

    static func images(_ refs: [PageRef], _ format: String, name: String, into folder: URL, dpi: CGFloat = exportDPI) throws {
        for (i, r) in refs.enumerated() {
            try JobProgress.check()
            try autoreleasepool {
                guard let page = r.source.preview.page(at: r.index) else { throw OptError("Can't read page \(i + 1)") }
                let file = folder.appendingPathComponent(refs.count == 1 ? name : "\(name) \(pad(i + 1, refs.count))").appendingPathExtension(format)
                try render(page, r.turn, r.stamps, format, file, dpi)
            }
            JobProgress.current?.report(Double(i + 1) / Double(refs.count))
        }
    }

    private static func render(_ page: PDFPage, _ turn: Int, _ stamps: [Stamp], _ format: String, _ file: URL, _ dpi: CGFloat) throws {
        // a poster-sized page would need gigabytes at full resolution
        let side = max(page.bounds(for: .cropBox).width, page.bounds(for: .cropBox).height)
        let scale = min(dpi / 72, 10_000 / max(1, side))
        guard let img = draw(page, turn, scale: scale, stamps: stamps) else { throw OptError("Couldn't draw the page") }
        let type = format == "png" ? UTType.png : .jpeg
        guard let d = CGImageDestinationCreateWithURL(file as CFURL, type.identifier as CFString, 1, nil) else { throw OptError("Couldn't write \(file.lastPathComponent)") }
        CGImageDestinationAddImage(d, img, [kCGImageDestinationLossyCompressionQuality: 0.85,
                                            kCGImagePropertyDPIWidth: scale * 72, kCGImagePropertyDPIHeight: scale * 72] as CFDictionary)
        guard CGImageDestinationFinalize(d) else { throw OptError("Couldn't write \(file.lastPathComponent)") }
    }

    /// The page as it looks on screen, on white.
    static func draw(_ page: PDFPage, _ turn: Int, scale: CGFloat, stamps: [Stamp] = []) -> CGImage? {
        let box = page.bounds(for: .cropBox)
        let own = ((page.rotation % 360) + 360) % 360
        let size = own % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
        let full = turn % 180 == 0 ? size : CGSize(width: size.height, height: size.width)
        let w = max(1, Int((full.width * scale).rounded())), h = max(1, Int((full.height * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        c.setFillColor(.white)
        c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        c.interpolationQuality = .high
        c.translateBy(x: CGFloat(w) / 2, y: CGFloat(h) / 2)
        c.rotate(by: -CGFloat(turn) * .pi / 180)
        c.scaleBy(x: scale, y: scale)
        c.translateBy(x: -size.width / 2, y: -size.height / 2)
        c.saveGState()
        page.draw(with: .cropBox, to: c)
        c.restoreGState()
        c.concatenate(PageShape(box, own).shown)
        for s in stamps { s.draw(c) }
        return c.makeImage()
    }

    // MARK: Text

    static func text(_ refs: [PageRef]) throws -> String {
        let t = refs.map { $0.source.preview.page(at: $0.index)?.string ?? "" }.joined(separator: "\n\n")
        guard t.contains(where: { !$0.isWhitespace }) else { throw OptError("No text found. These pages look like a scan.") }
        return t
    }

    // MARK: Images → PDF

    /// One page the shape of the picture. JPEGs go in as they are, so nothing is lost.
    static func pdf(fromImage url: URL) throws -> Data {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0 else { throw OptError("Can't open \(url.lastPathComponent)") }
        let out = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let consumer = CGDataConsumer(data: out), let c = CGContext(consumer: consumer, mediaBox: &box, nil) else { throw OptError("Couldn't make a PDF") }
        let ext = normExt(url.pathExtension)
        var turns: [Int] = []
        // a scanned TIFF holds one picture per page; the frames of a GIF aren't pages
        for i in 0..<(ext == "tiff" ? CGImageSourceGetCount(src) : 1) {
            try autoreleasepool {
                let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]
                let orientation = props?[kCGImagePropertyOrientation] as? Int ?? 1
                var made: CGImage?
                if [2, 4, 5, 7].contains(orientation) {   // mirrored: a page can turn but not flip
                    made = CGImageSourceCreateThumbnailAtIndex(src, i, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                       kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
                    turns.append(0)
                } else {
                    made = CGImageSourceCreateImageAtIndex(src, i, nil)
                    turns.append([3: 180, 6: 90, 8: 270][orientation] ?? 0)
                }
                guard var img = made else { throw OptError("Can't open \(url.lastPathComponent)") }
                if !["jpg", "png", "gif", "tiff", "bmp"].contains(ext), [.none, .noneSkipFirst, .noneSkipLast].contains(img.alphaInfo) {
                    // HEIC, WebP and AVIF photos would be stored uncompressed otherwise
                    let d = NSMutableData()
                    if let k = CGImageDestinationCreateWithData(d, UTType.jpeg.identifier as CFString, 1, nil) {
                        CGImageDestinationAddImage(k, img, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
                        if CGImageDestinationFinalize(k), let p = CGDataProvider(data: d),
                           let j = CGImage(jpegDataProviderSource: p, decode: nil, shouldInterpolate: true, intent: .defaultIntent) { img = j }
                    }
                }
                // as long as an A4 page, never scaled up
                let w = CGFloat(img.width), h = CGFloat(img.height), f = min(1, 842 / max(w, h))
                var page = CGRect(x: 0, y: 0, width: w * f, height: h * f)
                c.beginPage(mediaBox: &page)
                c.draw(img, in: page)
                c.endPage()
            }
        }
        c.closePDF()
        guard turns.contains(where: { $0 != 0 }) else { return out as Data }
        guard let doc = PDFDocument(data: out as Data) else { throw OptError("Couldn't make a PDF") }
        for (i, t) in turns.enumerated() { doc.page(at: i)?.rotation = t }
        guard let turned = doc.dataRepresentation() else { throw OptError("Couldn't make a PDF") }
        return turned
    }

    // MARK: Files

    static func workFolder() throws -> URL {
        let d = Engine.shared.tmpRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Moves a finished file or folder into place. It's as private as the original, and marked
    /// so a watched folder doesn't pick it up and compress it.
    static func finish(_ made: URL, at dest: URL, like original: URL) throws {
        let fm = FileManager.default
        let perms = ((try? fm.attributesOfItem(atPath: original.path))?[.posixPermissions] as? NSNumber)?.intValue
        let folder = made.isDirectoryOnDisk
        for f in folder ? try fm.contentsOfDirectory(at: made, includingPropertiesForKeys: nil) : [made] {
            if let perms { try? fm.setAttributes([.posixPermissions: perms | 0o200], ofItemAtPath: f.path) }
            Marker.set(f)
        }
        if folder, let perms, perms & 0o077 == 0 { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: made.path) }
        try Engine.place(moving: made, at: dest)
    }

    /// "jpg", "png" or "split" for a whole PDF: one file next to it, or a folder when there are
    /// several. Returns where it went and how many files that is.
    static func convert(_ url: URL, to what: String) throws -> (URL, Int) {
        let src: PageSource
        do { src = try PageSource(url) }
        catch is PageSource.Locked { throw OptError("Has a password. Remove it first") }
        let refs = src.pages
        if what == "split", refs.count == 1 { throw OptError("Only one page, nothing to split") }
        let work = try workFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let folder = work.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if what == "split" { try split(refs, chunks(1, count: refs.count), name: src.name, into: folder) }
        else { try images(refs, what, name: src.name, into: folder) }
        try JobProgress.check()
        return (try deliver(folder, name: src.name + (what == "split" ? " pages" : " \(what.uppercased())"), beside: url), refs.count)
    }

    /// Puts a folder of results next to `original`, or just the file when there's only one.
    static func deliver(_ folder: URL, name: String, beside original: URL) throws -> URL {
        let dir = original.deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let dest = files.count == 1 ? Engine.unique(dir.appendingPathComponent(files[0].lastPathComponent))
            : uniqueFolder(dir.appendingPathComponent(name, isDirectory: true))
        try finish(files.count == 1 ? files[0] : folder, at: dest, like: original)
        return dest
    }

    private static func uniqueFolder(_ url: URL) -> URL {
        // not Engine.unique: a dot in the name ("v1.2 pages") isn't an extension here
        var u = url, n = 2
        while FileManager.default.fileExists(atPath: u.path) {
            u = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent) \(n)", isDirectory: true); n += 1
        }
        return u
    }

    private static func pad(_ n: Int, _ count: Int) -> String {
        let s = String(n), w = max(2, String(count).count)
        return String(repeating: "0", count: max(0, w - s.count)) + s
    }
}

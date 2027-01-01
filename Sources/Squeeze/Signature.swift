import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Something placed on a page: a signature, initials, or a line of text such as the date.
struct Stamp: Identifiable, Equatable {
    enum Kind { case ink(CGImage), text(String) }
    let id = UUID()
    var kind: Kind
    var center: CGPoint         // in the PDF page's own space
    var size: CGSize
    /// How far the page was turned when this was placed, so it stays upright for the reader
    var angle: Int

    static func == (a: Stamp, b: Stamp) -> Bool { a.id == b.id && a.center == b.center && a.size == b.size && a.text == b.text }
    var text: String? { if case .text(let t) = kind { return t } else { return nil } }

    static let fontSize: CGFloat = 12
    private static func line(_ t: String, _ size: CGFloat) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: t.isEmpty ? " " : t, attributes: [.font: NSFont(name: "Helvetica", size: size) ?? .systemFont(ofSize: size), .foregroundColor: NSColor.black]))
    }
    static func measure(_ t: String, height: CGFloat) -> CGSize {
        CGSize(width: max(6, CTLineGetTypographicBounds(line(t, height / 1.25), nil, nil, nil)), height: height)
    }

    /// Draws it into a context that uses the page's space.
    func draw(_ c: CGContext) {
        c.saveGState()
        c.translateBy(x: center.x, y: center.y)
        c.rotate(by: CGFloat(angle) * .pi / 180)
        switch kind {
        case .ink(let img):
            c.interpolationQuality = .high
            c.draw(img, in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
        case .text(let t):
            c.textMatrix = .identity
            c.textPosition = CGPoint(x: -size.width / 2, y: -size.height / 2 + size.height * 0.24)
            CTLineDraw(Stamp.line(t, size.height / 1.25), c)
        }
        c.restoreGState()
    }
}

/// How a page's own space maps to what's on screen.
struct PageShape {
    let box: CGRect
    let turn: Int       // the page's own rotation plus the user's, clockwise
    init(_ box: CGRect, _ turn: Int) { self.box = box; self.turn = ((turn % 360) + 360) % 360 }

    var size: CGSize { turn % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width) }

    /// From the page to the screen, with (0, 0) at the bottom left
    var shown: CGAffineTransform {
        switch turn {
        case 90: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: -box.minY, ty: box.maxX)
        case 180: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: box.maxX, ty: box.maxY)
        case 270: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: box.maxY, ty: -box.minX)
        default: CGAffineTransform(translationX: -box.minX, y: -box.minY)
        }
    }
    /// The same with (0, 0) at the top left, as views use
    func view(_ p: CGPoint) -> CGPoint { let q = p.applying(shown); return CGPoint(x: q.x, y: size.height - q.y) }
    func page(_ v: CGPoint) -> CGPoint { CGPoint(x: v.x, y: size.height - v.y).applying(shown.inverted()) }
}

/// The saved signature and initials. They stay in Squeeze's own folder on this Mac, readable
/// only by this user, and are never sent anywhere.
enum SignatureStore {
    enum Slot: String, Identifiable { case signature = "Signature", initials = "Initials"; var id: String { rawValue } }

    private static func file(_ s: Slot) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Squeeze/Signatures/\(s.rawValue).png")
    }

    static func load(_ s: Slot) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(file(s) as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    static func save(_ img: CGImage, _ s: Slot) throws {
        let f = file(s), fm = FileManager.default, data = NSMutableData()
        guard let d = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw OptError("Couldn't save the \(s.rawValue.lowercased())") }
        CGImageDestinationAddImage(d, img, nil)
        guard CGImageDestinationFinalize(d) else { throw OptError("Couldn't save the \(s.rawValue.lowercased())") }
        try fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = f.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
        guard fm.createFile(atPath: tmp.path, contents: data as Data, attributes: [.posixPermissions: 0o600]), rename(tmp.path, f.path) == 0 else {
            try? fm.removeItem(at: tmp)
            throw OptError("Couldn't save the \(s.rawValue.lowercased())")
        }
    }

    static func delete(_ s: Slot) { try? FileManager.default.removeItem(at: file(s)) }
}

// MARK: - Ink

enum Ink {
    enum Colour: String, CaseIterable { case black = "Black", blue = "Blue"
        var rgb: (CGFloat, CGFloat, CGFloat) { self == .black ? (0.06, 0.06, 0.08) : (0.05, 0.16, 0.55) }
        var ns: NSColor { NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1) }
    }
    struct Dot { let p: CGPoint; let w: CGFloat }
    /// Where there's ink, and how much
    struct Mask { let w: Int, h: Int; let a: [UInt8] }

    /// Smooth lines through the points, a little thinner where the hand moved fast
    static func draw(_ strokes: [[Dot]], _ c: CGContext) {
        c.setLineCap(.round); c.setLineJoin(.round)
        for s in strokes {
            guard let first = s.first else { continue }
            if s.count < 3 {
                c.setLineWidth(first.w * (s.count == 1 ? 1.4 : 1)); c.move(to: first.p)
                c.addLine(to: s.count == 1 ? CGPoint(x: first.p.x + 0.01, y: first.p.y) : s[1].p); c.strokePath()
                continue
            }
            var from = first.p
            for i in 1..<s.count {
                let to = i == s.count - 1 ? s[i].p : CGPoint(x: (s[i].p.x + s[i + 1].p.x) / 2, y: (s[i].p.y + s[i + 1].p.y) / 2)
                c.setLineWidth(s[i].w); c.move(to: from); c.addQuadCurve(to: to, control: s[i].p); c.strokePath()
                from = to
            }
        }
    }

    /// The drawing on a clear background, cropped to the ink
    static func image(_ strokes: [[Dot]], _ colour: Colour) -> CGImage? {
        let all = strokes.flatMap { $0 }
        guard !all.isEmpty else { return nil }
        var box = CGRect.null
        for d in all { box = box.union(CGRect(x: d.p.x, y: d.p.y, width: 0, height: 0).insetBy(dx: -d.w, dy: -d.w)) }
        let k: CGFloat = 3
        guard box.width > 4 || box.height > 4, let c = context(Int((box.width * k).rounded(.up)), Int((box.height * k).rounded(.up))) else { return nil }
        c.scaleBy(x: k, y: k)
        c.translateBy(x: -box.minX, y: -box.minY)
        c.setStrokeColor(colour.ns.cgColor)
        draw(strokes, c)
        return c.makeImage()
    }

    private static func context(_ w: Int, _ h: Int) -> CGContext? {
        CGContext(data: nil, width: max(1, w), height: max(1, h), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    /// Finds the pen strokes in a photo of a signature on paper. Each part is compared with the
    /// paper around it, so shadows and uneven light don't count as ink.
    static func mask(photo url: URL) throws -> Mask {
        let opts = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 1600] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts) else { throw OptError("Can't open \(url.lastPathComponent)") }
        let w = img.width, h = img.height
        var px = [UInt8](repeating: 255, count: w * h)
        let drawn = px.withUnsafeMutableBytes { b -> Bool in
            guard let c = CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            c.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))   // over white, so a clear PNG works too
            return true
        }
        guard drawn else { throw OptError("Can't read \(url.lastPathComponent)") }

        // how bright the paper is, block by block
        let n = max(24, max(w, h) / 24), bw = (w + n - 1) / n, bh = (h + n - 1) / n
        var paper = [Float](repeating: 1, count: bw * bh)
        for by in 0..<bh { for bx in 0..<bw {
            var hist = [Int](repeating: 0, count: 256), count = 0
            for y in by * n..<min(h, (by + 1) * n) { for x in bx * n..<min(w, (bx + 1) * n) { hist[Int(px[y * w + x])] += 1; count += 1 } }
            var left = count / 5, v = 255
            while v > 0 { left -= hist[v]; if left < 0 { break }; v -= 1 }
            paper[by * bw + bx] = Float(max(1, v))
        } }
        var ink = [Float](repeating: 0, count: w * h)
        var hist = [Int](repeating: 0, count: 101)
        for y in 0..<h {
            let fy = min(max((Float(y) + 0.5) / Float(n) - 0.5, 0), Float(bh - 1)), y0 = Int(fy), y1 = min(bh - 1, y0 + 1), ty = fy - Float(y0)
            for x in 0..<w {
                let fx = min(max((Float(x) + 0.5) / Float(n) - 0.5, 0), Float(bw - 1)), x0 = Int(fx), x1 = min(bw - 1, x0 + 1), tx = fx - Float(x0)
                let top = paper[y0 * bw + x0] * (1 - tx) + paper[y0 * bw + x1] * tx, low = paper[y1 * bw + x0] * (1 - tx) + paper[y1 * bw + x1] * tx
                let d = max(0, 1 - Float(px[y * w + x]) / (top * (1 - ty) + low * ty))
                ink[y * w + x] = d
                hist[Int(d * 100)] += 1
            }
        }
        // as dark as the darker strokes get: the 200th darkest pixel or so, ignoring specks
        var left = max(40, w * h / 2000), full = 100
        while full > 0 { left -= hist[full]; if left < 0 { break }; full -= 1 }
        guard full >= 22 else { throw OptError("Couldn't find a signature. Use a dark pen on plain white paper, in good light.") }
        let hi = Float(full) / 100 * 0.75, lo = max(0.1, hi * 0.3)
        var a = ink.map { v -> UInt8 in let t = min(1, max(0, (v - lo) / (hi - lo))); return UInt8(t * t * (3 - 2 * t) * 255) }

        // crop to the rows and columns with more than a speck in them
        var rows = [Int](repeating: 0, count: h), cols = [Int](repeating: 0, count: w)
        for y in 0..<h { for x in 0..<w where a[y * w + x] > 100 { rows[y] += 1; cols[x] += 1 } }
        guard let y0 = rows.firstIndex(where: { $0 > 2 }), let y1 = rows.lastIndex(where: { $0 > 2 }),
              let x0 = cols.firstIndex(where: { $0 > 2 }), let x1 = cols.lastIndex(where: { $0 > 2 }), x1 - x0 > 10 else { throw OptError("Couldn't find a signature. Use a dark pen on plain white paper, in good light.") }
        if rows.reduce(0, +) > w * h / 3 { throw OptError("That photo is too dark to pick out a signature. Crop it to the paper and try again.") }
        let l = max(0, x0 - 4), r = min(w - 1, x1 + 4), t = max(0, y0 - 4), b = min(h - 1, y1 + 4)
        a = (t...b).flatMap { y in a[y * w + l...y * w + r] }
        return Mask(w: r - l + 1, h: b - t + 1, a: a)
    }

    static func image(_ m: Mask, _ colour: Colour) -> CGImage? {
        guard let c = context(m.w, m.h), let p = c.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let (r, g, b) = colour.rgb
        for y in 0..<m.h { for x in 0..<m.w {
            let v = CGFloat(m.a[y * m.w + x]), i = y * c.bytesPerRow + x * 4
            p[i] = UInt8(r * v); p[i + 1] = UInt8(g * v); p[i + 2] = UInt8(b * v); p[i + 3] = UInt8(v)
        } }
        return c.makeImage()
    }
}

// MARK: - Making one

final class InkModel: ObservableObject {
    @Published var strokes: [[Ink.Dot]] = []
    @Published var photo: Ink.Mask?
    @Published var colour = Ink.Colour.black
    @Published var finger = false
    var isEmpty: Bool { strokes.isEmpty && photo == nil }
    var image: CGImage? { photo.flatMap { Ink.image($0, colour) } ?? Ink.image(strokes, colour) }

    private var last: (CGPoint, TimeInterval)?
    private var width: CGFloat = 2.6

    func begin(_ p: CGPoint, _ t: TimeInterval) {
        photo = nil
        last = (p, t); width = 2.6
        strokes.append([.init(p: p, w: width)])
    }
    func extend(_ p: CGPoint, _ t: TimeInterval) {
        guard let (q, s) = last, !strokes.isEmpty, hypot(p.x - q.x, p.y - q.y) > 1 else { return }
        let speed = hypot(p.x - q.x, p.y - q.y) / max(0.004, t - s)
        width += (max(1.5, 3.4 - speed / 700) - width) * 0.3
        strokes[strokes.count - 1].append(.init(p: p, w: width))
        last = (p, t)
    }
    func clear() { strokes = []; photo = nil }
}

/// Draw by dragging, or with one finger on the trackpad as if it were the paper.
final class InkPad: NSView {
    let model: InkModel
    private var touch: (any NSObjectProtocol & NSCopying)?
    private var away: NSObjectProtocol?
    private(set) var isFinger = false

    init(_ m: InkModel) {
        model = m
        super.init(frame: .zero)
        allowedTouchTypes = [.indirect]
        setAccessibilityElement(true)
        setAccessibilityLabel("Draw here")
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if isFinger { InkPad.release() }; if let away { NotificationCenter.default.removeObserver(away) } }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private static func release() { CGAssociateMouseAndMouseCursorPosition(1); NSCursor.unhide() }

    /// The pointer is held still and hidden meanwhile. Any key, a click, or leaving the window ends it.
    func setFinger(_ on: Bool) {
        guard on != isFinger else { return }
        isFinger = on
        touch = nil
        if on, let window {
            window.makeFirstResponder(self)
            // over the pad, since touches go to the view under the pointer
            let mid = window.convertPoint(toScreen: convert(CGPoint(x: bounds.midX, y: bounds.midY), to: nil))
            CGWarpMouseCursorPosition(CGPoint(x: mid.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - mid.y))
            CGAssociateMouseAndMouseCursorPosition(0)
            NSCursor.hide()
            away = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in self?.setFinger(false) }
        } else {
            InkPad.release()
            if let away { NotificationCenter.default.removeObserver(away) }
            away = nil
        }
        if model.finger != isFinger { DispatchQueue.main.async { [self] in model.finger = isFinger } }
    }

    override func viewWillMove(toWindow w: NSWindow?) { if w == nil { setFinger(false) }; super.viewWillMove(toWindow: w) }
    override func keyDown(with e: NSEvent) { if isFinger { setFinger(false) } else { super.keyDown(with: e) } }
    override func cancelOperation(_ sender: Any?) { if isFinger { setFinger(false) } else { super.cancelOperation(sender) } }

    override func mouseDown(with e: NSEvent) {
        if isFinger { setFinger(false); return }
        model.begin(convert(e.locationInWindow, from: nil), e.timestamp); needsDisplay = true
    }
    override func mouseDragged(with e: NSEvent) {
        guard !isFinger else { return }
        let p = convert(e.locationInWindow, from: nil)
        model.extend(CGPoint(x: min(max(p.x, 0), bounds.width), y: min(max(p.y, 0), bounds.height)), e.timestamp); needsDisplay = true
    }

    /// The trackpad's shape, as large as fits
    func spot(_ n: NSPoint, _ device: NSSize) -> CGPoint {
        let k = min(bounds.width / max(1, device.width), bounds.height / max(1, device.height))
        let s = CGSize(width: device.width * k, height: device.height * k)
        return CGPoint(x: (bounds.width - s.width) / 2 + n.x * s.width, y: (bounds.height - s.height) / 2 + n.y * s.height)
    }
    override func touchesBegan(with e: NSEvent) {
        guard isFinger, touch == nil, let t = e.touches(matching: .began, in: self).first else { return }
        touch = t.identity
        model.begin(spot(t.normalizedPosition, t.deviceSize), e.timestamp); needsDisplay = true
    }
    override func touchesMoved(with e: NSEvent) {
        guard isFinger, let touch, let t = e.touches(matching: .moved, in: self).first(where: { $0.identity.isEqual(touch) }) else { return }
        model.extend(spot(t.normalizedPosition, t.deviceSize), e.timestamp); needsDisplay = true
    }
    override func touchesEnded(with e: NSEvent) { lift(e) }
    override func touchesCancelled(with e: NSEvent) { lift(e) }
    private func lift(_ e: NSEvent) {
        if let touch, !e.touches(matching: .touching, in: self).contains(where: { $0.identity.isEqual(touch) }) { self.touch = nil }
    }

    override func draw(_ r: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext else { return }
        c.setFillColor(.white); c.fill(bounds)
        c.setFillColor(CGColor(gray: 0.8, alpha: 1)); c.fill(CGRect(x: 24, y: bounds.height * 0.26, width: bounds.width - 48, height: 1))
        if model.photo != nil, let img = model.image {
            let room = bounds.insetBy(dx: 20, dy: 14), k = min(room.width / CGFloat(img.width), room.height / CGFloat(img.height))
            let s = CGSize(width: CGFloat(img.width) * k, height: CGFloat(img.height) * k)
            c.interpolationQuality = .high
            c.draw(img, in: CGRect(x: bounds.midX - s.width / 2, y: bounds.midY - s.height / 2, width: s.width, height: s.height))
        } else {
            c.setStrokeColor(model.colour.ns.cgColor)
            Ink.draw(model.strokes, c)
        }
    }
}

private struct Pad: NSViewRepresentable {
    @ObservedObject var model: InkModel
    func makeNSView(context: Context) -> InkPad { InkPad(model) }
    func updateNSView(_ v: InkPad, context: Context) { v.setFinger(model.finger); v.needsDisplay = true }
    static func dismantleNSView(_ v: InkPad, coordinator: ()) { v.setFinger(false) }
}

struct SignatureMaker: View {
    let slot: SignatureStore.Slot
    let done: (CGImage?) -> Void
    @ObservedObject var model: InkModel
    private let problem = State<String?>(initialValue: nil)

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text(slot == .signature ? "Your signature" : "Your initials").font(.system(size: 15, weight: .semibold))
            Pad(model: model)
                .frame(width: 520, height: 190)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(model.finger ? brand : Color.primary.opacity(0.2), lineWidth: model.finger ? 2 : 1))
            Text(problem.wrappedValue ?? (model.finger ? "Write on the trackpad with one finger. Press any key when you're done."
                : "Drag to draw, use a finger on the trackpad, or take a photo of it on white paper."))
                .font(.system(size: 12)).foregroundStyle(problem.wrappedValue == nil ? Color.secondary : .red).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Space.s) {
                Button("Use trackpad") { problem.wrappedValue = nil; model.finger = true }
                Button("From a photo…") { pick() }
                Picker("Ink", selection: Binding(get: { model.colour }, set: { model.colour = $0 })) {
                    ForEach(Ink.Colour.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().fixedSize().accessibilityLabel("Ink colour")
                Button("Clear") { model.clear() }.disabled(model.isEmpty)
            }
            HStack(spacing: Space.s) {
                Text("Kept only on this Mac.").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { done(nil) }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.defaultAction).disabled(model.isEmpty)
            }
        }
        .disabled(model.finger)
        .padding(Space.l)
        .frame(width: 552)
    }

    private func pick() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.image]
        p.message = "Choose a photo of your \(slot.rawValue.lowercased()) on white paper"
        guard p.runModal() == .OK, let u = p.url else { return }
        do { model.photo = try Ink.mask(photo: u); model.strokes = []; problem.wrappedValue = nil } catch { problem.wrappedValue = error.localizedDescription }
    }

    private func save() {
        guard let img = model.image else { problem.wrappedValue = "Draw a little more first."; return }
        do { try SignatureStore.save(img, slot); done(img) } catch { problem.wrappedValue = error.localizedDescription }
    }
}

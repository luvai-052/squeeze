import AppKit
import PDFKit
import SwiftUI

/// One page of the PDF window, large, for placing a signature, initials, the date or text.
struct SignView: View {
    @ObservedObject var model: PageModel
    private let picture = State<(String, CGImage)?>(initialValue: nil)
    private let making = State<SignatureStore.Slot?>(initialValue: nil)
    private let drag = State<(Stamp, Bool)?>(initialValue: nil)     // as it was when the drag began, and whether it's been remembered
    static let pad: CGFloat = 24

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.s) {
                Button { model.signing = nil } label: { Label("All pages", systemImage: "chevron.left") }.keyboardShortcut(.cancelAction)
                Spacer()
                add("Signature", "signature", .signature)
                add("Initials", "character.cursor.ibeam", .initials)
                arm("Date", "calendar", .text(Date().formatted(date: .long, time: .omitted)))
                arm("Text", "textformat", .text("Text"))
                Spacer()
                Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward").frame(width: 18) }
                    .help("Undo").accessibilityLabel("Undo").keyboardShortcut("z").disabled(!model.canUndo)
            }
            .padding(.horizontal, Space.l).padding(.vertical, Space.m)
            Divider()
            if let ref = model.signingPage, let shape = model.shape(ref) { page(ref, shape) } else { Spacer() }
            Divider()
            bar.padding(.horizontal, Space.l).padding(.vertical, Space.m)
        }
        .disabled(model.busy != nil)
        .sheet(item: making.projectedValue) { slot in
            SignatureMaker(slot: slot, done: { img in
                making.wrappedValue = nil
                if let img { model.armed = .ink(img) }
            }, model: InkModel())
        }
    }

    // MARK: The page

    private func page(_ ref: PageRef, _ shape: PageShape) -> some View {
        GeometryReader { g in
            let w = max(100, g.size.width - Self.pad * 2), k = w / shape.size.width, h = shape.size.height * k
            let key = "\(ref.id)|\(ref.turn)|\(Int(w))"
            ScrollView {
                ZStack(alignment: .topLeading) {
                    Color.white
                    if let p = picture.wrappedValue, p.0.hasPrefix("\(ref.id)|\(ref.turn)|") { Image(decorative: p.1, scale: 1).resizable() }
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture(coordinateSpace: .local) { at in
                            if model.armed != nil { model.place(shape.page(CGPoint(x: at.x / k, y: at.y / k)), ref, shape) } else { model.stamp = nil }
                        }
                        .onHover { $0 && model.armed != nil ? NSCursor.crosshair.set() : NSCursor.arrow.set() }
                    ForEach(ref.stamps) { s in mark(s, ref, shape, k) }
                }
                .frame(width: w, height: h)
                .coordinateSpace(name: "page")
                .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                .padding(Self.pad)
            }
            .task(id: key) {
                // wait for a resize to settle before drawing again
                if picture.wrappedValue?.0.hasPrefix("\(ref.id)|\(ref.turn)|") == true { try? await Task.sleep(for: .milliseconds(200)) }
                if Task.isCancelled { return }
                if let img = await model.render(ref, width: w * 2) { picture.wrappedValue = (key, img) }
            }
        }
    }

    private func mark(_ s: Stamp, _ ref: PageRef, _ shape: PageShape, _ k: CGFloat) -> some View {
        let on = s.id == model.stamp
        let w = s.size.width * k, h = s.size.height * k, at = shape.view(s.center)
        return ZStack {
            StampFace(stamp: s).frame(width: w, height: h)
            if on {
                Rectangle().strokeBorder(Color.accentColor, lineWidth: 1).frame(width: w + 8, height: h + 8)
                Circle().fill(Color.accentColor).overlay(Circle().strokeBorder(.white, lineWidth: 1.5)).frame(width: 12, height: 12)
                    .padding(6).contentShape(Rectangle())
                    .offset(x: w / 2 + 4, y: h / 2 + 4)
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("page")).onChanged { v in
                        let was = begin(s)
                        let c = CGPoint(x: at.x * k, y: at.y * k)
                        let f = hypot(v.location.x - c.x, v.location.y - c.y) / max(1, hypot(v.startLocation.x - c.x, v.startLocation.y - c.y))
                        model.change(s.id) { $0.resize(was.size.height * f) }
                    }.onEnded { _ in drag.wrappedValue = nil })
                    .accessibilityLabel("Resize")
            }
        }
        .frame(width: max(w, 14), height: max(h, 14))
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("page")).onChanged { v in
            let was = begin(s), from = shape.view(was.center)
            let x = min(max(from.x + v.translation.width / k, 0), shape.size.width), y = min(max(from.y + v.translation.height / k, 0), shape.size.height)
            model.change(s.id) { $0.center = shape.page(CGPoint(x: x, y: y)) }
        }.onEnded { _ in drag.wrappedValue = nil })
        .simultaneousGesture(TapGesture().onEnded { model.stamp = s.id })
        .rotationEffect(.degrees(Double(shape.turn - s.angle)))
        .position(x: at.x * k, y: at.y * k)
        .accessibilityLabel(s.text ?? "Signature")
    }

    private func begin(_ s: Stamp) -> Stamp {
        if let d = drag.wrappedValue, d.0.id == s.id { return d.0 }
        drag.wrappedValue = (s, true)
        model.stamp = s.id
        model.remember()
        return s
    }

    // MARK: Buttons

    private func add(_ title: String, _ symbol: String, _ slot: SignatureStore.Slot) -> some View {
        Menu {
            Button(slot == .signature ? "New signature…" : "New initials…") { making.wrappedValue = slot }
            Button("Delete saved \(slot.rawValue.lowercased())") { SignatureStore.delete(slot); model.armed = nil }.disabled(SignatureStore.load(slot) == nil)
        } label: { Label(title, systemImage: symbol) } primaryAction: {
            if let img = SignatureStore.load(slot) { model.armed = .ink(img) } else { making.wrappedValue = slot }
        }
        .fixedSize()
    }

    private func arm(_ title: String, _ symbol: String, _ kind: Stamp.Kind) -> some View {
        Button { model.armed = kind } label: { Label(title, systemImage: symbol) }
    }

    private var bar: some View {
        HStack(spacing: Space.s) {
            if model.pages.count > 1 {
                Button { model.turnPage(-1) } label: { Image(systemName: "chevron.up") }.disabled(model.signingIndex == 0).help("Previous page").accessibilityLabel("Previous page")
                Button { model.turnPage(1) } label: { Image(systemName: "chevron.down") }.disabled(model.signingIndex == model.pages.count - 1).help("Next page").accessibilityLabel("Next page")
            }
            if let b = model.busy {
                ProgressView().controlSize(.small)
                Text(b).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
            } else if model.armed != nil {
                Text("Click where it should go").font(.system(size: 12, weight: .medium)).foregroundStyle(brand)
                Button("Cancel") { model.armed = nil }
            } else if let s = model.currentStamp {
                if let t = s.text {
                    TextField("Text", text: Binding(get: { t }, set: { new in model.change(s.id) { $0.retype(new) } })).frame(width: 170).textFieldStyle(.roundedBorder)
                }
                if model.pages.count > 1 { Button("Put on every page") { model.everyPage() } }
                Button("Remove") { model.removeStamp() }.keyboardShortcut(.delete, modifiers: s.text == nil ? [] : .command)
            } else {
                Text("Page \((model.signingIndex ?? 0) + 1) of \(model.pages.count)").font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Save PDF…") { model.save(model.pages) }.buttonStyle(.borderedProminent).tint(brand).keyboardShortcut("s")
        }
        .frame(height: 24)
    }
}

/// Drawn with the same code that writes it into the PDF, so it looks the same.
private struct StampFace: View {
    let stamp: Stamp
    var body: some View {
        Canvas { c, size in
            c.withCGContext { g in
                var s = stamp
                s.center = .zero; s.angle = 0
                let k = size.width / stamp.size.width
                g.translateBy(x: size.width / 2, y: size.height / 2)
                g.scaleBy(x: k, y: -k)
                s.draw(g)
            }
        }
    }
}

extension Stamp {
    mutating func resize(_ height: CGFloat) {
        let h = min(600, max(6, height))
        size = text.map { Stamp.measure($0, height: h) } ?? CGSize(width: size.width * h / size.height, height: h)
    }
    /// The start of the line stays where it is while typing
    mutating func retype(_ t: String) {
        let new = Stamp.measure(t, height: size.height), d = (new.width - size.width) / 2, a = CGFloat(angle) * .pi / 180
        center = CGPoint(x: center.x + d * cos(a), y: center.y + d * sin(a))
        kind = .text(t); size = new
    }
}

// MARK: - What the window does with them

extension PageModel {
    var signingIndex: Int? { pages.firstIndex { $0.id == signing } }
    var signingPage: PageRef? { signingIndex.map { pages[$0] } }
    var currentStamp: Stamp? { signingPage?.stamps.first { $0.id == stamp } }

    func startSigning() {
        guard busy == nil, let p = chosen.first else { return }
        armed = nil; stamp = nil
        signing = p.id
    }

    func turnPage(_ by: Int) {
        guard let i = signingIndex, pages.indices.contains(i + by) else { return }
        stamp = nil
        signing = pages[i + by].id
    }

    func shape(_ r: PageRef) -> PageShape? {
        if shapes[r.id] == nil {
            shapes[r.id] = queue.sync { r.source.preview.page(at: r.index).map { PageShape($0.bounds(for: .cropBox), $0.rotation) } }
        }
        return shapes[r.id].map { PageShape($0.box, $0.turn + r.turn) }
    }

    /// The page without its stamps, which are shown on top so they can be moved
    func render(_ r: PageRef, width: CGFloat) async -> CGImage? {
        guard let s = shape(r) else { return nil }
        return await withCheckedContinuation { c in
            queue.async {
                let img = r.source.preview.page(at: r.index).flatMap { PDFTools.draw($0, r.turn, scale: min(6, width / s.size.width)) }
                c.resume(returning: img)
            }
        }
    }

    func place(_ p: CGPoint, _ r: PageRef, _ shape: PageShape) {
        guard busy == nil, let kind = armed, let i = pages.firstIndex(where: { $0.id == r.id }) else { return }
        var size: CGSize
        switch kind {
        case .ink(let img):
            let a = CGFloat(img.width) / CGFloat(img.height), h = min(48, 150 / a)
            size = CGSize(width: h * a, height: h)
        case .text(let t): size = Stamp.measure(t, height: Stamp.fontSize * 1.25)
        }
        if size.width > shape.size.width * 0.8 { let f = shape.size.width * 0.8 / size.width; size = CGSize(width: size.width * f, height: size.height * f) }
        let s = Stamp(kind: kind, center: p, size: size, angle: shape.turn)
        remember()
        pages[i].stamps.append(s)
        stamp = s.id
        armed = nil
    }

    func change(_ id: UUID, _ f: (inout Stamp) -> Void) {
        guard busy == nil, let i = signingIndex, let j = pages[i].stamps.firstIndex(where: { $0.id == id }) else { return }
        f(&pages[i].stamps[j])
    }

    func removeStamp() {
        guard busy == nil, let i = signingIndex, let s = stamp else { return }
        remember()
        pages[i].stamps.removeAll { $0.id == s }
        stamp = nil
    }

    /// Copies it to the same place on all the other pages, for initialling a contract
    func everyPage() {
        guard busy == nil, let r = signingPage, let s = currentStamp, let from = shape(r) else { return }
        remember()
        let at = from.view(s.center), u = at.x / from.size.width, v = at.y / from.size.height
        var all = pages
        for i in all.indices where all[i].id != r.id {
            guard let to = shape(all[i]) else { continue }
            all[i].stamps.append(Stamp(kind: s.kind, center: to.page(CGPoint(x: u * to.size.width, y: v * to.size.height)), size: s.size, angle: ((to.turn + s.angle - from.turn) % 360 + 360) % 360))
        }
        pages = all
    }
}

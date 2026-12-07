import SwiftUI

// MARK: - Shared bits

func chooseFolder(prompt: String = "Choose") -> String? {
    let p = NSOpenPanel()
    p.canChooseDirectories = true
    p.canChooseFiles = false
    p.canCreateDirectories = true
    p.prompt = prompt
    NSApp.activate()
    return p.runModal() == .OK ? p.url?.path : nil
}

/// Shows a folder (or a placeholder) with Choose / Clear buttons.
struct FolderRow: View {
    let title: String
    var subtitle: String? = nil
    var symbol: String? = nil
    var color: Color = .blue
    var indent = false
    var placeholder = "Leave where it is"
    @Binding var path: String

    var body: some View {
        Row(title: title, subtitle: path.isEmpty ? (subtitle ?? placeholder) : (path as NSString).abbreviatingWithTildeInPath,
            symbol: symbol, color: color, indent: indent) {
            HStack(spacing: Space.s) {
                if !path.isEmpty {
                    Button { path = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.borderless).help("Clear")
                }
                Button(path.isEmpty ? "Choose…" : "Change…") { if let p = chooseFolder() { path = p } }
            }
        }
    }
}

struct TemplateField: View {
    @Binding var text: String
    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            TextField("Screenshot {date} at {time} – {app}", text: $text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
            HStack(spacing: Space.xs) {
                ForEach(Template.tokens, id: \.self) { t in
                    Button(t) { text += (text.isEmpty || text.hasSuffix(" ") ? "" : " ") + t }
                        .buttonStyle(.borderless).font(.system(size: 11, design: .monospaced))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                }
                Spacer(minLength: Space.s)
                Text(Template.preview(text)).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.leading, Metric.text).padding(.trailing, Metric.pad).padding(.bottom, Space.m)
    }
}

// MARK: - Screenshots

struct ScreenshotsPane: View {
    @AppStorage(K.ssEnabled) var enabled = true
    @AppStorage(K.ssRename) var rename = false
    @AppStorage(K.ssTemplate) var template = "Screenshot {date} at {time} – {app}"
    @AppStorage(K.ssConvert) var convert = ""
    @AppStorage(K.ssRetina1x) var retina1x = false
    @AppStorage(K.ssCopy) var copy = false
    @AppStorage(K.ssTrashAfterCopy) var trash = false
    @AppStorage(K.ssMoveTo) var moveTo = ""
    @AppStorage(K.ssMonthly) var monthly = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Card(footer: "Squeeze recognises screenshots by the tag macOS adds to them, in the folder the Screenshot app saves to. Change that folder in ⌘⇧5 → Options.") {
                SwitchRow(title: "Handle new screenshots",
                          subtitle: "Saved to \((Screenshots.folder as NSString).abbreviatingWithTildeInPath)",
                          symbol: "camera.viewfinder", color: .teal, isOn: $enabled)
                if enabled && Screenshots.floatingThumbnail {
                    RowDivider()
                    Row(title: "Screenshots reach Squeeze about 5 s late",
                        subtitle: "macOS only saves the file once the floating preview slides away. Turn off Show Floating Thumbnail in the Screenshot app's Options.",
                        symbol: "clock.badge.exclamationmark", color: .yellow) {
                        Button("Open Screenshot") {
                            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Screenshot.app"))
                        }
                    }
                }
            }

            Card(title: "Name") {
                SwitchRow(title: "Rename with date and app", subtitle: "“{app}” is the app you were looking at when you took it",
                          symbol: "character.cursor.ibeam", color: .orange, isOn: $rename)
                if rename { TemplateField(text: $template) }
            }
            .disabled(!enabled).opacity(enabled ? 1 : 0.5)

            Card(title: "Format") {
                Row(title: "Save as", subtitle: "PNG is smallest for text and UI; JPEG or HEIC for photos and busy screens",
                    symbol: "photo.fill", color: .orange) {
                    Picker("", selection: $convert) {
                        Text("Keep PNG").tag("")
                        Text("JPEG").tag("jpg")
                        Text("HEIC").tag("heic")
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                RowDivider()
                SwitchRow(title: "Downscale Retina screenshots to 1×",
                          subtitle: "A quarter of the pixels – still sharp in chats and docs, usually 70% smaller",
                          symbol: "arrow.down.right.and.arrow.up.left", color: .purple, isOn: $retina1x)
            }
            .disabled(!enabled).opacity(enabled ? 1 : 0.5)

            Card(title: "Afterwards") {
                SwitchRow(title: "Copy to clipboard", subtitle: "Paste it straight into a chat or document",
                          symbol: "doc.on.clipboard.fill", color: .blue, isOn: $copy)
                if copy {
                    RowDivider()
                    Row(title: "Then move the file to the Trash", subtitle: "For screenshots you only want to paste – the Desktop stays clean",
                        indent: true) {
                        Toggle("", isOn: $trash).toggleStyle(.switch).labelsHidden().controlSize(.small)
                    }
                }
                RowDivider()
                FolderRow(title: "Move into", symbol: "folder.fill", color: .blue, path: $moveTo)
                    .disabled(copy && trash)
                RowDivider()
                Row(title: "Sort into monthly folders", subtitle: "2026-12, 2027-01…", indent: true) {
                    Toggle("", isOn: $monthly).toggleStyle(.switch).labelsHidden().controlSize(.small)
                }
                .disabled(copy && trash)
            }
            .disabled(!enabled).opacity(enabled ? 1 : 0.5)
        }
    }
}

// MARK: - Rules

struct RulesPane: View {
    @ObservedObject var store = RulesStore.shared
    @ObservedObject var model = SettingsModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            HStack(alignment: .firstTextBaseline) {
                Text("Rules run on new files in watched folders. The first rule that matches wins; files no rule matches are simply optimised.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Space.l)
                Menu {
                    Button("Blank rule") { add(Rule()) }
                    Divider()
                    ForEach(Rule.templates, id: \.0) { t in Button(t.0) { var r = t.1; r.id = UUID(); add(r) } }
                } label: { Label("Add rule", systemImage: "plus") }
                    .menuStyle(.borderlessButton).fixedSize()
            }

            if store.rules.isEmpty {
                Card {
                    VStack(spacing: Space.s) {
                        Image(systemName: "arrow.triangle.branch").font(.system(size: 26)).foregroundStyle(.pink)
                        Text("No rules yet").font(.system(size: 13, weight: .semibold))
                        Text("Try “HEIC photos → JPEG” or “Big videos → under 25 MB” from Add rule.")
                            .font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity).padding(Space.xl)
                }
            }

            ForEach(Array(store.rules.enumerated()), id: \.element.id) { i, rule in
                RuleCard(rule: rule, index: i, count: store.rules.count,
                         open: model.openRule == rule.id,
                         toggleOpen: { withAnimation(.easeOut(duration: 0.15)) {
                             model.openRule = model.openRule == rule.id ? nil : rule.id } })
            }
        }
    }

    private func add(_ r: Rule) {
        store.rules.append(r)
        model.openRule = r.id
    }
}

struct RuleCard: View {
    let rule: Rule
    let index: Int
    let count: Int
    let open: Bool
    let toggleOpen: () -> Void
    private var store: RulesStore { RulesStore.shared }

    var body: some View {
        Card {
            HStack(spacing: Space.m) {
                Toggle("", isOn: store.binding(rule.id, \.enabled, default: true))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(rule.name.isEmpty ? "Untitled rule" : rule.name).font(.system(size: 13, weight: .medium))
                    Text(rule.summary).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                }
                .opacity(rule.enabled ? 1 : 0.5)
                Spacer(minLength: Space.m)
                Button(action: toggleOpen) {
                    Image(systemName: "chevron.right").rotationEffect(.degrees(open ? 90 : 0))
                        .frame(width: 20, height: 20).contentShape(Rectangle())
                }
                .buttonStyle(.borderless).help(open ? "Close" : "Edit")
            }
            .padding(.horizontal, Metric.pad).frame(minHeight: 56)
            .contentShape(Rectangle())
            .onTapGesture(perform: toggleOpen)

            if open { editor }
        }
    }

    private func b<T>(_ kp: WritableKeyPath<Rule, T>, _ d: T) -> Binding<T> { store.binding(rule.id, kp, default: d) }

    @ViewBuilder private var editor: some View {
        Divider()
        Row(title: "Name") {
            TextField("Rule name", text: b(\.name, "")).textFieldStyle(.roundedBorder).frame(width: 260)
        }

        section("When a file arrives")
        Row(title: "Type") {
            Picker("", selection: b(\.kind, "any")) {
                Text("Any").tag("any"); Text("Images").tag("image"); Text("Videos").tag("video"); Text("PDFs").tag("pdf")
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        RowDivider(inset: Metric.pad)
        Row(title: "Only screenshots") {
            Toggle("", isOn: b(\.screenshotsOnly, false)).toggleStyle(.switch).labelsHidden().controlSize(.small)
        }
        RowDivider(inset: Metric.pad)
        FolderRow(title: "In folder", placeholder: "Any watched folder (or choose one to watch)", path: b(\.folder, ""))
        RowDivider(inset: Metric.pad)
        Row(title: "Extensions", subtitle: "Optional, e.g. heic, png") {
            TextField("any", text: b(\.extensions, "")).textFieldStyle(.roundedBorder).frame(width: 160)
        }
        RowDivider(inset: Metric.pad)
        Row(title: "Larger than") {
            mbStepper(b(\.minMB, 0), zero: "any size")
        }

        section("Do this")
        Row(title: "Optimise") {
            Picker("", selection: Binding(get: { !rule.optimise ? 0 : rule.aggressive ? 2 : 1 },
                                          set: { v in b(\.optimise, true).wrappedValue = v > 0; b(\.aggressive, false).wrappedValue = v == 2 })) {
                Text("No").tag(0); Text("Normal").tag(1); Text("Aggressive").tag(2)
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        RowDivider(inset: Metric.pad)
        Row(title: "Convert to") {
            Picker("", selection: b(\.convert, "")) {
                Text("Keep format").tag("")
                Divider()
                ForEach(Options.imageTargets + ["mp4", "mov"], id: \.self) { Text($0.uppercased()).tag($0) }
            }.labelsHidden().fixedSize()
        }
        RowDivider(inset: Metric.pad)
        Row(title: "Resize") {
            Picker("", selection: b(\.downscale, 1.0)) {
                Text("Keep").tag(1.0); Text("75%").tag(0.75); Text("50%").tag(0.5); Text("25%").tag(0.25)
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        RowDivider(inset: Metric.pad)
        Row(title: "Fit under", subtitle: "Picks quality, size and bitrate to fit") {
            mbStepper(b(\.targetMB, 0), zero: "no limit")
        }
        RowDivider(inset: Metric.pad)
        Row(title: "Rename", subtitle: rule.rename.isEmpty ? "Keep the name" : nil) {
            Toggle("", isOn: Binding(get: { !rule.rename.isEmpty },
                                     set: { b(\.rename, "").wrappedValue = $0 ? "{name} {date}" : "" }))
                .toggleStyle(.switch).labelsHidden().controlSize(.small)
        }
        if !rule.rename.isEmpty {
            TemplateField(text: b(\.rename, "")).padding(.leading, Metric.pad - Metric.text)
        }
        RowDivider(inset: Metric.pad)
        FolderRow(title: "Move into", path: b(\.moveTo, ""))
        RowDivider(inset: Metric.pad)
        Row(title: "Sort into monthly folders") {
            Toggle("", isOn: b(\.monthlyFolders, false)).toggleStyle(.switch).labelsHidden().controlSize(.small)
        }
        RowDivider(inset: Metric.pad)
        Row(title: "Copy to clipboard") {
            Toggle("", isOn: b(\.copyToClipboard, false)).toggleStyle(.switch).labelsHidden().controlSize(.small)
        }

        Divider()
        HStack(spacing: Space.s) {
            Button { move(-1) } label: { Image(systemName: "arrow.up") }.disabled(index == 0).help("Check this rule earlier")
            Button { move(1) } label: { Image(systemName: "arrow.down") }.disabled(index == count - 1).help("Check this rule later")
            Spacer()
            Button(role: .destructive) { store.rules.removeAll { $0.id == rule.id } } label: { Text("Delete rule") }
        }
        .padding(.horizontal, Metric.pad).padding(.vertical, Space.m)
    }

    private func section(_ t: String) -> some View {
        Text(t).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, Metric.pad).padding(.top, Space.l).padding(.bottom, Space.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func mbStepper(_ v: Binding<Double>, zero: String) -> some View {
        HStack(spacing: Space.s) {
            ValueBadge(text: v.wrappedValue <= 0 ? zero : "\(v.wrappedValue.formatted()) MB")
            Stepper("", value: v, in: 0...5000, step: v.wrappedValue < 10 ? 1 : 5).labelsHidden()
        }
    }

    private func move(_ d: Int) {
        guard let i = store.rules.firstIndex(where: { $0.id == rule.id }) else { return }
        let j = i + d
        guard store.rules.indices.contains(j) else { return }
        store.rules.swapAt(i, j)
    }
}

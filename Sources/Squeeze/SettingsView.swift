import SwiftUI
import ServiceManagement

// Note: built with Command Line Tools only, where SwiftUI's macro plugins (@State,
// @Observable, #Preview) are unavailable – local view state uses State(initialValue:).

let brand = Color(red: 0.10, green: 0.62, blue: 0.49)

/// One spacing scale for the whole window (4-pt base). Tight inside groups, generous between them.
enum Space {
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
}

/// Two alignment lines inside every card: the row edge (`pad`) and the text column (`text`).
enum Metric {
    static let pad: CGFloat = Space.l                  // row inner edge
    static let icon: CGFloat = 28                      // row icon tile
    static let text: CGFloat = pad + icon + Space.m    // 56 – where titles, dividers and nested content start
    static let radius: CGFloat = 12
}

enum Pane: String, CaseIterable, Identifiable {
    case overview, general, automatic, screenshots, rules, images, videos, audio, pdfs, battery, shortcuts, tools
    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: "Overview"
        case .general: "General"
        case .automatic: "Automatic"
        case .screenshots: "Screenshots"
        case .rules: "Rules"
        case .images: "Images"
        case .videos: "Videos"
        case .audio: "Audio"
        case .pdfs: "PDFs"
        case .battery: "Battery & CPU"
        case .shortcuts: "Shortcuts"
        case .tools: "Tools & CLI"
        }
    }

    var subtitle: String {
        switch self {
        case .overview: "What Squeeze has done for you"
        case .general: "Results, drop zone, clipboard and backups"
        case .automatic: "Folders and clipboard watched in the background"
        case .screenshots: "Name, convert, file or copy every new screenshot"
        case .rules: "When a file like this arrives, do that"
        case .images: "Quality and format options for photos and screenshots"
        case .videos: "Hardware-accelerated video encoding"
        case .audio: "Smaller music, voice notes and recordings"
        case .pdfs: "How hard to compress documents"
        case .battery: "Keep your Mac cool and your battery full"
        case .shortcuts: "Global keyboard shortcuts – work in any app"
        case .tools: "Encoders, command line and automation"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "chart.bar.fill"
        case .general: "gearshape.fill"
        case .automatic: "eye.fill"
        case .screenshots: "camera.viewfinder"
        case .rules: "arrow.triangle.branch"
        case .images: "photo.fill"
        case .videos: "film.fill"
        case .audio: "waveform"
        case .pdfs: "doc.richtext.fill"
        case .battery: "battery.75percent"
        case .shortcuts: "command"
        case .tools: "terminal.fill"
        }
    }

    var color: Color {
        switch self {
        case .overview: brand
        case .general: .gray
        case .automatic: .blue
        case .screenshots: .teal
        case .rules: .pink
        case .images: .orange
        case .videos: .purple
        case .audio: .pink
        case .pdfs: .red
        case .battery: .green
        case .shortcuts: .indigo
        case .tools: Color(white: 0.3)
        }
    }
}

final class SettingsModel: ObservableObject {
    static let shared = SettingsModel()
    @Published var pane: Pane? = .overview
    @Published var openRule: UUID? = nil
}

// MARK: - Root

struct SettingsView: View {
    @ObservedObject var model = SettingsModel.shared

    var body: some View {
        NavigationSplitView {
            List(selection: $model.pane) {
                Section {
                    sidebarRow(.overview)
                }
                Section("Settings") {
                    ForEach([Pane.general, .automatic, .screenshots, .rules, .battery, .shortcuts], id: \.self) { sidebarRow($0) }
                }
                Section("Formats") {
                    ForEach([Pane.images, .videos, .audio, .pdfs], id: \.self) { sidebarRow($0) }
                }
                Section {
                    sidebarRow(.tools)
                }
            }
            .listStyle(.sidebar)
            .safeAreaInset(edge: .bottom, spacing: 0) { MakerCredit() }
            .navigationSplitViewColumnWidth(min: 200, ideal: 210, max: 240)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.xxl) {
                    let pane = model.pane ?? .overview
                    PaneHeader(pane: pane)
                    content(pane)
                }
                .padding(.horizontal, Space.xxl)
                .padding(.top, Space.xs)         // the toolbar already reserves the title-bar height
                .padding(.bottom, Space.xxl)
                .frame(maxWidth: 640, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .tint(brand)
        .frame(minWidth: 780, minHeight: 560)
    }

    private func sidebarRow(_ p: Pane) -> some View {
        Label {
            Text(p.title)
        } icon: {
            IconTile(symbol: p.symbol, color: p.color, size: 22)
        }
        .labelStyle(SidebarLabelStyle())
        .tag(p)
    }

    @ViewBuilder private func content(_ p: Pane) -> some View {
        switch p {
        case .overview: OverviewPane()
        case .general: GeneralPane()
        case .automatic: AutomaticPane()
        case .screenshots: ScreenshotsPane()
        case .rules: RulesPane()
        case .images: ImagesPane()
        case .videos: VideosPane()
        case .audio: AudioPane()
        case .pdfs: PDFsPane()
        case .battery: BatteryPane()
        case .shortcuts: ShortcutsPane()
        case .tools: ToolsPane()
        }
    }
}

let makerURL = URL(string: "https://luvai.dev")!
let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""

/// Sidebar footer: a small "luvai.dev" dev tag, who built it, and where to find more apps.
struct MakerCredit: View {
    private let hover = State(initialValue: false)

    var body: some View {
        Link(destination: makerURL) {
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                        .font(.system(size: 9, weight: .bold))
                    Text("luvai.dev").font(.system(size: 11, weight: .semibold, design: .monospaced))
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Color.primary.opacity(0.08), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1)))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Squeeze \(appVersion) · built by luvai.dev").foregroundStyle(.secondary)
                    HStack(spacing: 3) {
                        Text("Find more apps")
                        Image(systemName: "arrow.up.right").font(.system(size: 8, weight: .bold))
                    }
                    .foregroundStyle(hover.wrappedValue ? Color.accentColor : .secondary)
                }
                .font(.system(size: 11))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.m)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover.wrappedValue = $0 }
        .help("Open luvai.dev")
        .overlay(alignment: .top) { Divider().padding(.horizontal, Space.m) }
    }
}

/// The default sidebar label scales the icon with the row's font, which blew the tiles up.
/// This keeps the tile at its own size with an 8-pt gap, like System Settings.
struct SidebarLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: Space.s) {
            configuration.icon
            configuration.title
        }
    }
}

// MARK: - Building blocks

struct IconTile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 22

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(LinearGradient(colors: [color.opacity(0.78), color], startPoint: .top, endPoint: .bottom))
            .frame(width: size, height: size)
            .overlay(
                // Fit every glyph into the same inner box so wide symbols (battery, terminal,
                // photo) don't run to the tile's edges while narrow ones stay legible.
                Image(systemName: symbol)
                    .resizable()
                    .scaledToFit()
                    .fontWeight(.semibold)
                    .foregroundStyle(.white)
                    // Small tiles need a proportionally bigger glyph to stay readable.
                    .frame(width: size * (size <= 24 ? 0.78 : 0.66), height: size * (size <= 24 ? 0.64 : 0.5))
            )
            .shadow(color: color.opacity(0.25), radius: size * 0.08, y: size * 0.04)
    }
}

struct PaneHeader: View {
    let pane: Pane
    var body: some View {
        HStack(spacing: Space.l) {
            IconTile(symbol: pane.symbol, color: pane.color, size: 40)
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(pane.title).font(.system(size: 22, weight: .bold))
                Text(pane.subtitle).font(.system(size: 13)).foregroundStyle(.secondary)
            }
        }
    }
}

/// A titled group. `plain` drops the container for content that brings its own surfaces
/// (option tiles, quick actions) so cards never nest.
struct Card<Content: View>: View {
    var title: String? = nil
    var footer: String? = nil
    var plain = false
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if let title {
                Text(title).font(.system(size: 13, weight: .semibold))
            }
            if plain {
                content
            } else {
                VStack(alignment: .leading, spacing: 0) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: Metric.radius, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: Metric.radius, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.07)))
            }
            if let footer {
                Text(footer).font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, plain ? 0 : Metric.pad)
            }
        }
    }
}

/// Starts at the text column by default, so it lines up with every title above and below it.
struct RowDivider: View {
    var inset: CGFloat = Metric.text
    var body: some View { Divider().padding(.leading, inset) }
}

struct Row<Accessory: View>: View {
    let title: String
    var subtitle: String? = nil
    var symbol: String? = nil
    var color: Color = .gray
    /// Rows without an icon that belong to the row above sit on the text column.
    var indent = false
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(spacing: Space.m) {
            if let symbol {
                IconTile(symbol: symbol, color: color, size: Metric.icon)
            } else if indent {
                Color.clear.frame(width: Metric.icon, height: 1)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                if let subtitle {
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Space.m)
            accessory
        }
        .padding(.horizontal, Metric.pad)
        .padding(.vertical, Space.s)
        .frame(minHeight: 52)
    }
}

struct SwitchRow: View {
    let title: String
    var subtitle: String? = nil
    var symbol: String? = nil
    var color: Color = .gray
    @Binding var isOn: Bool

    var body: some View {
        Row(title: title, subtitle: subtitle, symbol: symbol, color: color) {
            Toggle("", isOn: $isOn).toggleStyle(.switch).labelsHidden().controlSize(.small)
        }
    }
}

struct ValueBadge: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(brand.opacity(0.14)))
            .foregroundStyle(brand)
    }
}

struct OptionCard: View {
    let title: String
    let subtitle: String
    let symbol: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Image(systemName: symbol).font(.system(size: 17, weight: .medium))
                        .foregroundStyle(selected ? brand : .secondary)
                    Spacer()
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? brand : Color.secondary.opacity(0.4))
                }
                .frame(height: 20)
                Text(title).font(.system(size: 13, weight: .semibold)).padding(.top, Space.m)
                Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, Space.xs)
                Spacer(minLength: 0)
            }
            .padding(Metric.pad)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: Metric.radius, style: .continuous)
                .fill(selected ? brand.opacity(0.08) : Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: Metric.radius, style: .continuous)
                .strokeBorder(selected ? brand : Color.primary.opacity(0.07), lineWidth: selected ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: Metric.radius))
        }
        .buttonStyle(.plain)
    }
}

struct Keycap: View {
    let key: String
    var body: some View {
        Text(key)
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .frame(minWidth: 24, minHeight: 24)
            .padding(.horizontal, 3)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(nsColor: .windowBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.15)))
            .shadow(color: .black.opacity(0.08), radius: 0, y: 1)
    }
}

struct CodeBlock: View {
    let text: String
    let copied = State(initialValue: false)

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(text)
                .font(.system(size: 11.5, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copied.wrappedValue = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied.wrappedValue = false }
            } label: {
                Image(systemName: copied.wrappedValue ? "checkmark" : "doc.on.doc")
                    .frame(width: 16)
            }
            .buttonStyle(.borderless)
            .help("Copy")
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.05)))
    }
}

private var squeezeApp: AppDelegate? { NSApp.delegate as? AppDelegate }

// MARK: - Overview

struct OverviewPane: View {
    @AppStorage(K.savedBytes) var saved = 0
    @AppStorage(K.optimisedCount) var count = 0
    @AppStorage(K.paused) var paused = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            HStack(spacing: Space.m) {
                StatTile(symbol: "externaldrive.fill", color: brand, label: "Space saved",
                         value: formatBytes(Int64(saved)), note: "since you installed Squeeze")
                StatTile(symbol: "checkmark.seal.fill", color: .blue, label: "Files optimised",
                         value: count.formatted(), note: count == 0 ? "drop a file to start" : "and counting")
            }

            Card {
                Row(title: paused ? "Automatic optimisation is paused" : "Automatic optimisation is on",
                    subtitle: statusLine,
                    symbol: paused ? "pause.fill" : "bolt.fill",
                    color: paused ? .orange : brand) {
                    Toggle("", isOn: Binding(get: { !paused }, set: { paused = !$0 }))
                        .toggleStyle(.switch).labelsHidden()
                }
            }

            Card(title: "Quick actions", plain: true) {
                HStack(spacing: Space.m) {
                    QuickAction(title: "Optimise files", symbol: "plus.square.on.square") { squeezeApp?.pickFiles(Options()) }
                    QuickAction(title: "Optimise folder", symbol: "folder.badge.gearshape") { squeezeApp?.pickFolder(Options()) }
                    QuickAction(title: "Optimise clipboard", symbol: "doc.on.clipboard") { squeezeApp?.optimiseClipboard(Options()) }
                    QuickAction(title: "Open backups", symbol: "clock.arrow.circlepath") {
                        NSWorkspace.shared.open(Engine.shared.backupRoot)
                    }
                }
            }

            Card(title: "Recent") {
                let recent = Array(Engine.shared.recent.prefix(5))
                if recent.isEmpty {
                    Text("Nothing since Squeeze last started – take a screenshot or drag a file onto the drop zone.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(Metric.pad)
                } else {
                    ForEach(Array(recent.enumerated()), id: \.element.id) { i, it in
                        if i > 0 { RowDivider(inset: Metric.pad) }
                        HStack(spacing: Space.s) {
                            Text(it.output.lastPathComponent).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            if it.status == .done && it.options.keepsOriginal {
                                Text("New file · \(formatBytes(it.newSize))")
                                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                            } else if it.status == .done {
                                Text("\(formatBytes(it.oldSize)) → \(formatBytes(it.newSize))")
                                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                                ValueBadge(text: it.changeText)
                            } else {
                                Text(statusText(it.status)).font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            Button { NSWorkspace.shared.activateFileViewerSelecting([it.output]) } label: {
                                Image(systemName: "magnifyingglass")
                            }.buttonStyle(.borderless)
                        }
                        .padding(.horizontal, Metric.pad).frame(minHeight: 40)
                    }
                }
            }
        }
    }

    private var statusLine: String {
        if paused { return "New files and clipboard images are left alone" + (Prefs.pauseEndText.map { " " + $0 } ?? "") }
        let pi = ProcessInfo.processInfo
        if pi.thermalState == .serious || pi.thermalState == .critical { return "Waiting for your Mac to cool down" }
        if Prefs.d.bool(forKey: K.pauseOnLowPower) && pi.isLowPowerModeEnabled {
            return "Low Power Mode – only images are optimised"
        }
        return "Watching your folders and clipboard"
    }

    private func statusText(_ s: Status) -> String {
        switch s {
        case .working: "Working…"
        case .unchanged: "Already optimal"
        case .restored: "Restored"
        case .cancelled: "Cancelled"
        case .failed: "Failed"
        case .done: ""
        }
    }
}

struct StatTile: View {
    let symbol: String
    let color: Color
    let label: String
    let value: String
    let note: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.s) {
                IconTile(symbol: symbol, color: color, size: 22)
                Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            }
            Text(value).font(.system(size: 30, weight: .bold, design: .rounded).monospacedDigit())
                .lineLimit(1).minimumScaleFactor(0.6)
                .padding(.top, Space.m)
            Text(note).font(.system(size: 11)).foregroundStyle(.secondary)
                .padding(.top, Space.xs)
        }
        .padding(Metric.pad)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Metric.radius, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: Metric.radius, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }
}

struct QuickAction: View {
    let title: String
    let symbol: String
    let action: () -> Void
    let hover = State(initialValue: false)

    var body: some View {
        Button(action: action) {
            VStack(spacing: Space.s) {
                Image(systemName: symbol).font(.system(size: 18, weight: .medium)).foregroundStyle(brand).frame(height: 22)
                Text(title).font(.system(size: 12, weight: .medium)).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 76)
            .background(RoundedRectangle(cornerRadius: Metric.radius, style: .continuous)
                .fill(hover.wrappedValue ? brand.opacity(0.08) : Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: Metric.radius, style: .continuous)
                .strokeBorder(hover.wrappedValue ? brand.opacity(0.5) : Color.primary.opacity(0.07)))
            .contentShape(RoundedRectangle(cornerRadius: Metric.radius))
        }
        .buttonStyle(.plain)
        .onHover { hover.wrappedValue = $0 }
    }
}

// MARK: - General

struct GeneralPane: View {
    static let delayStops: [Double] = [0.5, 1, 2, 3, 4, 5]
    @AppStorage(K.showHUD) var showHUD = true
    @AppStorage(K.hudSeconds) var hudSeconds = 6.0
    @AppStorage(K.cardDelay) var cardDelay = 1.0
    @AppStorage(K.autoCopy) var autoCopy = false
    @AppStorage(K.dropZone) var dropZone = true
    @AppStorage(K.backups) var backups = true
    @AppStorage(K.backupDays) var backupDays = 7
    @AppStorage(K.keepDates) var keepDates = true
    @AppStorage(K.stripMetadata) var strip = true
    @AppStorage(K.customTargetMB) var customMB = 5.0
    @AppStorage(K.autoUpdateCheck) var autoCheck = true
    @AppStorage(K.shareUsage) var shareUsage = false
    let loginItem = State(initialValue: SMAppService.mainApp.status == .enabled)
    let loginError = State<String?>(initialValue: nil)
    let backupSize = State(initialValue: "…")

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Card(footer: loginError.wrappedValue) {
                SwitchRow(title: "Launch at login", subtitle: "Start quietly in the menu bar when you log in",
                          symbol: "power", color: .gray, isOn: Binding(
                    get: { loginItem.wrappedValue },
                    set: { on in
                        loginItem.wrappedValue = on
                        do {
                            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                            loginError.wrappedValue = nil
                        } catch { loginError.wrappedValue = error.localizedDescription }
                    }))
            }

            if UpdateConfig.enabled {
                Card(title: "Updates & privacy",
                     footer: "Checking for updates sends your Squeeze and macOS versions and chip type, so active Macs can be counted without an ID. Your files and their names never leave your Mac.") {
                    SwitchRow(title: "Check for updates automatically", subtitle: "Squeeze asks before it installs anything",
                              symbol: "arrow.down.circle.fill", color: .blue, isOn: $autoCheck)
                    RowDivider()
                    SwitchRow(title: "Share anonymous totals", subtitle: "File types, actions used, failures and space saved, once a day",
                              symbol: "chart.bar.fill", color: brand, isOn: Binding(get: { shareUsage }, set: {
                        shareUsage = $0
                        if !$0 { Prefs.d.removeObject(forKey: K.usage) }
                    }))
                    RowDivider()
                    Row(title: "Version \(appVersion)", indent: true) {
                        Button("Check Now") { Updater.shared.checkNow() }
                    }
                }
            }

            Card(title: "Results") {
                SwitchRow(title: "Show results panel", subtitle: "Floating cards with savings and quick actions",
                          symbol: "rectangle.stack.fill", color: .blue, isOn: $showHUD)
                if showHUD {
                    RowDivider()
                    Row(title: "Hide after", symbol: "timer", color: .teal) {
                        HStack(spacing: 8) {
                            Slider(value: Binding(get: { hudSeconds }, set: { hudSeconds = $0.rounded() }), in: 2...30).frame(width: 150)
                            ValueBadge(text: "\(Int(hudSeconds)) s").frame(width: 50, alignment: .trailing)
                        }
                    }
                    RowDivider()
                    Row(title: "Appear after", subtitle: "For screenshots, downloads and watched folders. Files you drop show at once.",
                        symbol: "hourglass", color: .mint) {
                        HStack(spacing: 8) {
                            Slider(value: Binding(get: { Double(Self.delayStops.firstIndex(of: cardDelay) ?? 1) },
                                                  set: { cardDelay = Self.delayStops[Int($0.rounded())] }),
                                   in: 0...Double(Self.delayStops.count - 1), step: 1).frame(width: 150)
                            ValueBadge(text: cardDelay < 1 ? "0.5 s" : "\(Int(cardDelay)) s").frame(width: 50, alignment: .trailing)
                        }
                    }
                }
                RowDivider()
                SwitchRow(title: "Show drop zone while dragging", subtitle: "Drop files onto actions like Downscale or To JPEG",
                          symbol: "square.and.arrow.down.fill", color: .indigo, isOn: $dropZone)
                RowDivider()
                SwitchRow(title: "Copy optimised files to clipboard", symbol: "doc.on.clipboard.fill", color: .orange, isOn: $autoCopy)
            }

            Card(title: "Share sizes",
                 footer: "Drop a file on a size in the drop zone, or use “Fit under” on a result card. Squeeze picks the quality, resolution and video bitrate that fit.") {
                ForEach(Array(TargetPreset.all.dropLast().enumerated()), id: \.element.id) { i, t in
                    if i > 0 { RowDivider() }
                    Row(title: t.title, symbol: t.symbol, color: .indigo) { ValueBadge(text: "\(t.mb.formatted()) MB") }
                }
                RowDivider()
                Row(title: "Custom", subtitle: "Your own size, also in the drop zone", symbol: "slider.horizontal.3", color: .indigo) {
                    HStack(spacing: Space.s) {
                        ValueBadge(text: "\(customMB.formatted()) MB")
                        Stepper("", value: $customMB, in: 0.5...2000, step: customMB < 5 ? 0.5 : 5).labelsHidden()
                    }
                }
            }

            Card(title: "Files") {
                SwitchRow(title: "Strip metadata", subtitle: "Removes camera details and GPS location",
                          symbol: "location.slash.fill", color: .pink, isOn: $strip)
                RowDivider()
                SwitchRow(title: "Keep original dates", subtitle: "Optimised files keep their creation & modification dates",
                          symbol: "calendar", color: .red, isOn: $keepDates)
            }

            Card(title: "Backups", footer: "Backups are APFS clones – they share disk space with the original until it's replaced.") {
                SwitchRow(title: "Keep originals so they can be restored", symbol: "clock.arrow.circlepath",
                          color: brand, isOn: $backups)
                if backups {
                    RowDivider()
                    Row(title: "Keep for", indent: true) {
                        Picker("", selection: $backupDays) {
                            ForEach([1, 3, 7, 14, 30], id: \.self) { Text("\($0) day\($0 == 1 ? "" : "s")").tag($0) }
                        }
                        .labelsHidden().fixedSize()
                    }
                    RowDivider()
                    Row(title: "Using \(backupSize.wrappedValue) of disk", indent: true) {
                        Button("Show in Finder") { NSWorkspace.shared.open(Engine.shared.backupRoot) }
                    }
                }
            }
        }
        .onAppear {
            DispatchQueue.global(qos: .utility).async {
                let s = formatBytes(Engine.shared.backupsSize)
                DispatchQueue.main.async { backupSize.wrappedValue = s }
            }
        }
    }
}

// MARK: - Automatic

struct AutomaticPane: View {
    @AppStorage(K.clipboardEnabled) var clipboard = true
    @AppStorage(K.clipboardFiles) var clipboardFiles = false
    @AppStorage(K.watchImages) var images = true
    @AppStorage(K.watchVideos) var videos = true
    @AppStorage(K.watchPDFs) var pdfs = true
    @AppStorage(K.watchAudio) var audio = true
    @AppStorage(K.maxAudioMB) var maxAudio = 500
    @AppStorage(K.maxImageMB) var maxImage = 50
    @AppStorage(K.maxVideoMB) var maxVideo = 1000
    @AppStorage(K.maxPDFMB) var maxPDF = 100

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Card(title: "Clipboard") {
                SwitchRow(title: "Optimise copied images", subtitle: "Screenshots and “Copy Image” get smaller before you paste",
                          symbol: "doc.on.clipboard.fill", color: .orange, isOn: $clipboard)
                RowDivider()
                SwitchRow(title: "Also optimise files copied in Finder", subtitle: "Compresses them in place",
                          symbol: "folder.fill", color: .blue, isOn: $clipboardFiles)
            }
            WatchCard(title: "Images", symbol: "photo.fill", color: .orange, enabled: $images,
                      key: K.imageFolders, maxMB: $maxImage, range: 1...2000, step: 10)
            WatchCard(title: "Videos", symbol: "film.fill", color: .purple, enabled: $videos,
                      key: K.videoFolders, maxMB: $maxVideo, range: 10...20000, step: 100)
            WatchCard(title: "Audio", symbol: "waveform", color: .pink, enabled: $audio,
                      key: K.audioFolders, maxMB: $maxAudio, range: 1...5000, step: 10)
            WatchCard(title: "PDFs", symbol: "doc.richtext.fill", color: .red, enabled: $pdfs,
                      key: K.pdfFolders, maxMB: $maxPDF, range: 1...2000, step: 10)
        }
    }
}

struct WatchCard: View {
    let title: String
    let symbol: String
    let color: Color
    @Binding var enabled: Bool
    let key: String
    @Binding var maxMB: Int
    let range: ClosedRange<Int>
    let step: Int
    @AppStorage var raw: String

    init(title: String, symbol: String, color: Color, enabled: Binding<Bool>, key: String,
         maxMB: Binding<Int>, range: ClosedRange<Int>, step: Int) {
        self.title = title; self.symbol = symbol; self.color = color
        _enabled = enabled; self.key = key; _maxMB = maxMB; self.range = range; self.step = step
        _raw = AppStorage(wrappedValue: "", key)
    }

    private var folders: [String] { raw.split(separator: "\n").map(String.init).filter { !$0.isEmpty } }

    var body: some View {
        Card(title: title) {
            SwitchRow(title: "Watch folders for new \(title.lowercased())", symbol: symbol, color: color, isOn: $enabled)
            if enabled {
                // Folders are plain rows on the text column – no boxes inside the card.
                ForEach(folders, id: \.self) { f in
                    RowDivider()
                    HStack(spacing: Space.s) {
                        Image(systemName: "folder.fill").font(.system(size: 13)).foregroundStyle(.blue.opacity(0.85))
                            .frame(width: 18)
                        Text(displayName(f)).font(.system(size: 13))
                        Text((f as NSString).abbreviatingWithTildeInPath).font(.system(size: 11))
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: Space.m)
                        Button { raw = folders.filter { $0 != f }.joined(separator: "\n") } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                        }.buttonStyle(.borderless).help("Stop watching \(displayName(f))")
                    }
                    .padding(.leading, Metric.text).padding(.trailing, Metric.pad)
                    .frame(minHeight: 40)
                }
                RowDivider()
                Button {
                    let p = NSOpenPanel()
                    p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = true
                    p.prompt = "Watch"
                    NSApp.activate()
                    if p.runModal() == .OK {
                        raw = (folders + p.urls.map(\.path).filter { !folders.contains($0) }).joined(separator: "\n")
                    }
                } label: {
                    HStack(spacing: Space.s) {
                        Image(systemName: "plus.circle.fill").font(.system(size: 13)).frame(width: 18)
                        Text("Add folder…").font(.system(size: 13))
                    }
                    .foregroundStyle(brand)
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.leading, Metric.text).padding(.trailing, Metric.pad)
                RowDivider()
                Row(title: "Skip files larger than", indent: true) {
                    HStack(spacing: Space.s) {
                        ValueBadge(text: maxMB >= 1000 ? String(format: "%.1f GB", Double(maxMB) / 1000) : "\(maxMB) MB")
                        Stepper("", value: $maxMB, in: range, step: step).labelsHidden()
                    }
                }
            }
        }
    }

    private func displayName(_ p: String) -> String { (p as NSString).lastPathComponent }
}

// MARK: - Formats

struct ImagesPane: View {
    @AppStorage(K.jpegQuality) var jpegQuality = 0.80
    @AppStorage(K.lossyPNG) var lossyPNG = true

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Card(title: "JPEG", footer: "80 matches what most people can't tell apart from the original. Aggressive mode uses 65.") {
                Row(title: "Quality", symbol: "camera.fill", color: .orange) {
                    ValueBadge(text: "\(Int((jpegQuality * 100).rounded()))")
                }
                Slider(value: Binding(get: { jpegQuality }, set: { jpegQuality = ($0 * 100).rounded() / 100 }), in: 0.5...0.95) {
                    EmptyView()
                } minimumValueLabel: {
                    Text("Smaller").font(.system(size: 11)).foregroundStyle(.secondary)
                } maximumValueLabel: {
                    Text("Sharper").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .padding(.leading, Metric.text).padding(.trailing, Metric.pad)
                .padding(.bottom, Space.l)
            }
            Card(title: "PNG") {
                Row(title: "Compression", subtitle: lossyPNG
                    ? "Reduces the colour palette – usually 50–70% smaller, looks the same"
                    : "Pixel-perfect – smaller savings",
                    symbol: "square.on.square.dashed", color: .orange) {
                    Picker("", selection: $lossyPNG) {
                        Text("Smart").tag(true)
                        Text("Lossless").tag(false)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
            }
        }
    }
}

struct VideosPane: View {
    @AppStorage(K.videoCodec) var codec = "hevc"
    @AppStorage(K.videoQuality) var vq = 55
    @AppStorage(K.videoRemoveAudio) var removeAudio = false
    @AppStorage(K.videoMaxFPS) var maxFPS = 60

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Card(title: "Codec", plain: true) {
                HStack(spacing: Space.m) {
                    OptionCard(title: "HEVC (H.265)", subtitle: "About half the size. Plays on every Apple device.",
                               symbol: "sparkles", selected: codec == "hevc") { codec = "hevc" }
                    OptionCard(title: "H.264", subtitle: "Plays everywhere, including older PCs and web apps.",
                               symbol: "globe", selected: codec == "h264") { codec = "h264" }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            Card(title: "Output", footer: "Encoding runs on the Mac's hardware media engine, so the CPU stays mostly idle.") {
                Row(title: "Quality", symbol: "dial.medium.fill", color: .purple) {
                    HStack(spacing: 8) {
                        Slider(value: Binding(get: { Double(vq) }, set: { vq = Int($0.rounded()) }), in: 25...80)
                            .frame(width: 160)
                        ValueBadge(text: "\(vq)").frame(width: 40, alignment: .trailing)
                    }
                }
                RowDivider()
                Row(title: "Limit frame rate", subtitle: "Screen recordings rarely need more than 30",
                    symbol: "speedometer", color: .pink) {
                    Picker("", selection: $maxFPS) {
                        Text("Off").tag(0); Text("60").tag(60); Text("30").tag(30); Text("24").tag(24)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                RowDivider()
                SwitchRow(title: "Remove audio", symbol: "speaker.slash.fill", color: .gray, isOn: $removeAudio)
            }
        }
    }
}

struct AudioPane: View {
    @AppStorage(K.audioQuality) var quality = "standard"
    @AppStorage(K.audioConvertLossless) var convertLossless = true

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Card(title: "Quality", plain: true) {
                HStack(spacing: Space.m) {
                    OptionCard(title: "Standard", subtitle: "Music 128 kbps, voice 64 kbps. Sounds the same as the original.",
                               symbol: "music.note", selected: quality == "standard") { quality = "standard" }
                    OptionCard(title: "Smaller", subtitle: "Music 96 kbps, voice 48 kbps. Fine for podcasts and voice notes.",
                               symbol: "arrow.down.circle.fill", selected: quality == "small") { quality = "small" }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            Card(title: "Files", footer: "Files that are already lean are left alone: an MP3 or AAC is only re-encoded when its bitrate is well above what it needs, and the result must be at least 15% smaller. Tags and cover art are kept. WAV, AIFF and FLAC convert at a higher rate: 192 kbps, or 128 on Smaller.") {
                SwitchRow(title: "Convert WAV, AIFF and FLAC to M4A",
                          subtitle: "About 7× smaller. The original goes to the Trash and Backups, so Restore brings it back.",
                          symbol: "arrow.triangle.2.circlepath", color: .pink, isOn: $convertLossless)
            }
        }
    }
}

struct PDFsPane: View {
    @AppStorage(K.pdfLevel) var level = "ebook"

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Card(title: "Compression",
                 footer: Tools.gs == nil ? "Install Ghostscript for these levels to apply – see Tools & CLI." : nil,
                 plain: true) {
                HStack(spacing: Space.m) {
                    OptionCard(title: "High quality", subtitle: "300 dpi images. For printing.",
                               symbol: "printer.fill", selected: level == "printer") { level = "printer" }
                    OptionCard(title: "Balanced", subtitle: "150 dpi. Sharp on screen, much smaller.",
                               symbol: "scalemass.fill", selected: level == "ebook") { level = "ebook" }
                    OptionCard(title: "Smallest", subtitle: "72 dpi. Best for email attachments.",
                               symbol: "envelope.fill", selected: level == "screen") { level = "screen" }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Battery

struct BatteryPane: View {
    @AppStorage(K.lowImpact) var lowImpact = true
    @AppStorage(K.pauseOnLowPower) var pauseOnLowPower = true
    @AppStorage(K.pauseOnBattery) var pauseOnBattery = false
    @AppStorage(K.imageConcurrency) var concurrency = 1

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            HStack(spacing: Space.s) {
                StatusChip(symbol: Power.onBattery() ? "battery.75percent" : "powerplug.fill",
                           text: Power.onBattery() ? "On battery" : "Plugged in", color: .green)
                StatusChip(symbol: "leaf.fill",
                           text: ProcessInfo.processInfo.isLowPowerModeEnabled ? "Low Power Mode on" : "Low Power Mode off",
                           color: ProcessInfo.processInfo.isLowPowerModeEnabled ? .yellow : .gray)
                StatusChip(symbol: "thermometer.medium", text: thermal, color: thermal == "Cool" ? .teal : .orange)
            }

            Card(title: "Performance",
                 footer: "Videos, audio and PDFs always run one at a time. Everything pauses if your Mac gets hot.") {
                SwitchRow(title: "Low-impact mode",
                          subtitle: "Files from watched folders run on efficiency cores, so you won't notice them. Files you drop or pick run at full speed.",
                          symbol: "tortoise.fill", color: .green, isOn: $lowImpact)
                RowDivider()
                Row(title: "Parallel image jobs", subtitle: "More finishes batches faster but uses more CPU",
                    symbol: "square.stack.3d.up.fill", color: .blue) {
                    HStack(spacing: 6) {
                        ValueBadge(text: "\(concurrency)")
                        Stepper("", value: $concurrency, in: 1...4).labelsHidden()
                    }
                }
            }

            Card(title: "Power") {
                SwitchRow(title: "Images only in Low Power Mode", subtitle: "Videos, audio and PDFs are left alone. Images are cheap and still run.",
                          symbol: "leaf.fill", color: .yellow, isOn: $pauseOnLowPower)
                RowDivider()
                SwitchRow(title: "Pause everything on battery", symbol: "battery.25percent", color: .red, isOn: $pauseOnBattery)
            }
        }
    }

    private var thermal: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "Cool"
        case .fair: "Warm"
        case .serious: "Hot – paused"
        case .critical: "Very hot – paused"
        @unknown default: "Unknown"
        }
    }
}

struct StatusChip: View {
    let symbol: String
    let text: String
    let color: Color
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(text).font(.system(size: 12, weight: .medium))
        }
        .padding(.horizontal, 11).padding(.vertical, 6)
        .background(Capsule().fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
    }
}

// MARK: - Shortcuts

struct ShortcutsPane: View {
    @AppStorage(K.hotkeys) var hotkeys = true

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Card {
                SwitchRow(title: "Enable global shortcuts", symbol: "command", color: .indigo, isOn: $hotkeys)
            }
            Card(title: "Shortcuts") {
                let list = HotKeys.defs.sorted { $0.key < $1.key }
                ForEach(Array(list.enumerated()), id: \.element.key) { i, item in
                    if i > 0 { RowDivider(inset: Metric.pad) }
                    Row(title: item.value.title) {
                        HStack(spacing: 4) {
                            ForEach(Array(item.value.symbol).map(String.init), id: \.self) { Keycap(key: $0) }
                        }
                    }
                    .opacity(hotkeys ? 1 : 0.45)
                }
            }
        }
    }
}

// MARK: - Tools

struct ToolsPane: View {
    let tick = State(initialValue: 0)

    var cliPath: String { Bundle.main.executablePath ?? "/Applications/Squeeze.app/Contents/MacOS/Squeeze" }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Card(title: "Encoders", footer: "Squeeze works without these, falling back to macOS's built-in encoders.") {
                ForEach(Array(Tools.known.enumerated()), id: \.element) { i, t in
                    if i > 0 { RowDivider() }
                    Row(title: t, subtitle: Tools.paths[t] ?? fallback(t),
                        symbol: Tools.paths[t] != nil ? "checkmark" : "arrow.triangle.branch",
                        color: Tools.paths[t] != nil ? brand : .gray) {
                        Text(Tools.paths[t] != nil ? "Installed" : "Fallback")
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill((Tools.paths[t] != nil ? brand : Color.gray).opacity(0.14)))
                            .foregroundStyle(Tools.paths[t] != nil ? brand : .secondary)
                    }
                }
                .id(tick.wrappedValue)
                if !Tools.brewCommand.isEmpty {
                    RowDivider(inset: Metric.pad)
                    VStack(alignment: .leading, spacing: Space.s) {
                        Text("Install the missing ones with Homebrew:").font(.system(size: 12))
                        CodeBlock(text: Tools.brewCommand)
                    }
                    .padding(Metric.pad)
                }
                RowDivider(inset: Metric.pad)
                HStack {
                    Spacer()
                    Button("Check again") { Tools.refresh(); tick.wrappedValue += 1 }
                }
                .padding(.horizontal, Metric.pad).padding(.vertical, Space.m)
            }

            Card(title: "Command line") {
                VStack(alignment: .leading, spacing: Space.s) {
                    Text("Add a `squeeze` command to your terminal:").font(.system(size: 12))
                    CodeBlock(text: "ln -sf \"\(cliPath)\" /opt/homebrew/bin/squeeze")
                    Text("Then:").font(.system(size: 12))
                    CodeBlock(text: "squeeze optimise photo.jpg --aggressive\nsqueeze optimise clip.mov --convert gif --speed 2\nsqueeze optimise shot.png --downscale 0.5 --copy")
                }
                .padding(Metric.pad)
            }

            Card(title: "Shortcuts app & automation",
                 footer: "In Finder, right-click files → Quick Actions → Optimise with Squeeze.") {
                VStack(alignment: .leading, spacing: Space.s) {
                    Text("Use “Open URL” in Shortcuts:").font(.system(size: 12))
                    CodeBlock(text: "squeeze://optimise?path=/path/to/file&aggressive=1\nsqueeze://clipboard?downscale=0.5\nsqueeze://pause    squeeze://resume")
                }
                .padding(Metric.pad)
            }
        }
    }

    func fallback(_ t: String) -> String {
        switch t {
        case "pngquant": "Using ffmpeg / ImageIO instead"
        case "jpegoptim": "Using ImageIO instead"
        case "gifsicle": Tools.ffmpeg != nil ? "Using ffmpeg instead" : "GIFs are skipped"
        case "gs": "Using macOS PDF compression instead"
        case "ffmpeg": "Using AVFoundation (basic) instead"
        case "cwebp": "WebP output unavailable"
        default: "Not found"
        }
    }
}

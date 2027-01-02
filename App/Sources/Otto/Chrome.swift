import AppKit
import OttoCore
import SwiftUI

/// The window's toolbar. Being the system's own, it brings the large window buttons, a glass capsule
/// per group (macOS 26), its place over the right pane, and full screen that never covers it.
struct Controls: ToolbarContent {
    @Bindable var model: RepoModel
    let newBranch: () -> Void
    let addWorktree: () -> Void
    let fullScreen: Bool
    /// Set while a commit or file fills the window: goes back to the history.
    let back: (() -> Void)?
    /// The repository menu is then here instead of at the top of the sidebar.
    let sidebarHidden: Bool

    var body: some ToolbarContent {
        // The window buttons are hidden in full screen until the pointer finds the top edge.
        if fullScreen { ToolbarItem(placement: .navigation) { ExitFullScreenButton() } }
        if let back {
            ToolbarItem(placement: .navigation) {
                Button("Back to History", systemImage: "chevron.left", action: back)
                    .keyboardShortcut(.cancelAction)
                    .help("Back to the history (Esc)")
            }
        }
        // No padding around a button or menu here: the glass grows with it, the highlight under the pointer
        // doesn't, and a second edge shows.
        if model.repo != nil {
            if sidebarHidden { ToolbarItem(placement: .navigation) { RepoMenu(model: model).compact } }
            if #available(macOS 26, *), sidebarHidden { ToolbarSpacer(.fixed, placement: .navigation) }
            ToolbarItem(placement: .navigation) { BranchMenu(model: model, newBranch: newBranch).equatable() }
        }
        // What is running (fetching, pushing), or what just happened and how to undo it.
        // A new version too, while the sidebar that shows it is hidden.
        if model.busy != nil || model.notice != nil || (sidebarHidden && Updater.shared.offer != nil) {
            ToolbarItem(placement: .principal) { status }
        }
        if #available(macOS 26, *) { ToolbarSpacer(.flexible) } // the rest goes to the right edge
        ToolbarItemGroup(placement: .primaryAction) {
            Button("Fetch", systemImage: "arrow.triangle.2.circlepath") { model.sync("Fetching…", done: "Fetched") { try $0.fetch() } }
                .help("Fetch all remotes (⇧⌘F)")
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(model.repo == nil || model.busy != nil)
            Button("Pull", systemImage: "arrow.down") { model.sync("Pulling…", done: "Pulled") { try $0.pull() } }
                .help("Pull the current branch (⇧⌘L)")
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(model.repo == nil || model.busy != nil)
            Menu {
                Button("Force Push (with lease)…") { model.askToPush(force: true) }
            } label: {
                Label("Push", systemImage: "arrow.up").softMenuIcon()
            } primaryAction: {
                model.askToPush()
            }
            .menuIndicator(.hidden)
            .help("See what will go, then push the current branch (⇧⌘P)")
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(model.repo == nil || model.busy != nil)
        }
        if #available(macOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
        ToolbarItem(placement: .primaryAction) { ReviewMenu(model: model).menuIndicator(.hidden).disabled(model.repo == nil) }
        if #available(macOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
        ToolbarItemGroup(placement: .primaryAction) {
            let (undoing, label) = model.undoable
            Button("Undo", systemImage: "arrow.uturn.backward") { undoing.perform { _ = try $0.undo() } }
                .keyboardShortcut("z", modifiers: [.command, .option])
                .help(label.map { String(localized: "Undo \(CoreMessages.operation($0)) (⌥⌘Z)") } ?? String(localized: "Nothing to undo"))
                .disabled(label == nil)
            Button("Stash", systemImage: "tray.and.arrow.down") { model.stashing = [] }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .help("Set all changes aside for later (⇧⌘S)")
                .disabled(model.rows.isEmpty || model.operation != nil)
            Menu {
                Button("Create Checkpoint") {
                    let label = String(localized: "Checkpoint \(Date().formatted(date: .omitted, time: .shortened))")
                    model.perform { _ = try $0.createCheckpoint(label: label) }
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                CheckpointItems(model: model)
            } label: {
                Label("Checkpoints", systemImage: "camera.metering.center.weighted").softMenuIcon()
            }
            .menuIndicator(.hidden)
            .help("Snapshot the working tree before letting an agent loose (⇧⌘K)")
            .disabled(model.repo == nil)
            WorktreeMenu(model: model, add: addWorktree)
                .menuIndicator(.hidden)
                .disabled(model.repo == nil)
        }
    }

    @ViewBuilder private var status: some View {
        if let busy = model.busy {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(busy).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
        } else if let notice = model.notice {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(verbatim: model.undoLabel == notice ? CoreMessages.operation(notice) : notice).lineLimit(1)
                if model.undoLabel == notice {
                    Text("⌥⌘Z undoes").foregroundStyle(.tertiary)
                }
            }
            .font(.callout)
            .padding(.horizontal, 10)
        } else if sidebarHidden, let release = Updater.shared.offer {
            UpdateMenu(model: model, release: release).compact // below a busy state or a notice
        }
    }
}

/// A new version is out: at the bottom of the sidebar, or in the toolbar while that is hidden.
struct UpdateMenu: View {
    let model: RepoModel
    let release: Release
    @State private var hovering = false

    var body: some View {
        Menu { items } label: {
            title
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .contentShape(Capsule())
                .background(hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { hovering = $0 }
    }

    var compact: some View {
        Menu { items } label: { title }
            .labelStyle(.titleAndIcon) // on the menu: without it the toolbar keeps only the arrow, which looks like Pull
            .menuIndicator(.hidden)
            .font(.callout)
    }

    private var title: some View {
        Label("Otto \(release.tag.trimmingPrefix("v")) is available", systemImage: "arrow.down.circle")
    }

    @ViewBuilder private var items: some View {
        Button("What's New") { NSWorkspace.shared.open(release.url) }
        Button(Updater.shared.homebrew ? String(localized: "Update: Copy “\(Updater.shared.command)”") : String(localized: "Update: Open Download Page")) {
            if Updater.shared.update() { model.announce(String(localized: "Copied \(Updater.shared.command)")) }
        }
        Divider()
        Button("Skip This Version") { Updater.shared.skip() }
    }
}

/// The repository, its branches and tags, and the git profile at the bottom.
struct Sidebar: View {
    @Bindable var model: RepoModel
    let newBranch: (String?) -> Void
    @State private var profile = false
    /// Of all that stands below the list: the profile button, and a new version above it.
    @State private var profileHeight: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            // Above the list, not in it: the list indents its rows differently with and without remotes.
            if model.repo != nil {
                // The history's scope is in the View menu and over the history's graph (ScopeMenu).
                RepoMenu(model: model).padding(.bottom, 6)
                    .padding(8) // in line with the panels beside it
                PlacesButton(model: model).padding(.horizontal, 8).padding(.bottom, 8)
            }
            BranchList(model: model, newBranch: newBranch)
                .mask { fade(above: profileHeight) } // names fade out before they reach what is below
        }
        .onPreferenceChange(ProfileHeight.self) { profileHeight = $0 }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 4) {
                if let release = Updater.shared.offer { UpdateMenu(model: model, release: release) }
                ProfileButton(model: model) { profile = true }
            }
            .padding(8)
            .background(GeometryReader { Color.clear.preference(key: ProfileHeight.self, value: $0.size.height) })
        }
        .sheet(isPresented: $profile) { ProfileSheet(model: model) }
    }

    /// Opaque down to 24 pt above the button, then clear: the list fades instead of running under it.
    private func fade(above height: CGFloat) -> some View {
        GeometryReader { g in
            let total = max(g.size.height, 1)
            let end = max(0, 1 - height / total)
            let start = max(0, end - 24 / total)
            LinearGradient(stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: start),
                .init(color: .clear, location: end),
                .init(color: .clear, location: 1),
            ], startPoint: .top, endPoint: .bottom)
        }
    }

    private struct ProfileHeight: PreferenceKey {
        static let defaultValue: CGFloat = 0
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
    }
}

/// Bottom-left: who commits here. Opens the profile and settings.
struct ProfileButton: View {
    let model: RepoModel
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 9) {
                Avatar(name: model.identity?.name ?? "", size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.identity.map { $0.name.isEmpty ? String(localized: "Set your name") : $0.name } ?? String(localized: "Profile"))
                        .fontWeight(.medium)
                        .lineLimit(1)
                    Text(model.identity?.email ?? String(localized: "Git identity and settings"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Image(systemName: "gearshape").foregroundStyle(.secondary)
            }
            .padding(8)
            .padding(.horizontal, 4)
            .contentShape(Capsule())
            .background(hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Git name and email, remotes and settings")
    }
}

/// Initials on an ink disc.
struct Avatar: View {
    let name: String
    let size: CGFloat

    var body: some View {
        let initials = name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
        Circle()
            .fill(Color.ottoAccent)
            .overlay {
                if initials.isEmpty {
                    Image(systemName: "person.fill").foregroundStyle(Color.ottoOnAccent)
                } else {
                    Text(initials).font(.system(size: size * 0.4, weight: .semibold)).foregroundStyle(Color.ottoOnAccent)
                }
            }
            .frame(width: size, height: size)
    }
}

/// Git identity, remotes and the repository's settings.
struct ProfileSheet: View {
    let model: RepoModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var email = ""
    @State private var local = false
    /// As it was when the sheet opened.
    @State private var saved: Identity?
    @State private var remotes: [RemoteRow] = []
    @State private var urls: [String: String] = [:]
    @State private var newName = ""
    @State private var newURL = ""
    @State private var editor = ""
    @AppStorage(Editor.key) private var appEditor = ""

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Avatar(name: name, size: 44)
                    VStack(alignment: .leading) {
                        Text(name.isEmpty ? String(localized: "No name yet") : name).font(.title3.weight(.semibold))
                        Text(email.isEmpty ? String(localized: "No email yet") : email).foregroundStyle(.secondary)
                    }
                }
                TextField("Name", text: $name, prompt: Text("Ada Lovelace"))
                TextField("Email", text: $email, prompt: Text("ada@example.com"))
                Toggle("Only for this repository", isOn: $local)
                    .onChange(of: local) { _, on in
                        // Off means the shared identity, not this repository's one for everybody.
                        if !on, let saved, saved.local { (name, email) = (saved.sharedName, saved.sharedEmail) }
                    }
            } header: {
                Text("Git identity")
            } footer: {
                Text(local ? "Commits in this repository use this name and email; other repositories keep the global one."
                           : "Commits in every repository use this name and email (global git config).")
                    .foregroundStyle(.secondary)
            }

            Section("Remotes") {
                ForEach(remotes, id: \.name) { r in
                    HStack {
                        Text(r.name).fontWeight(.medium).frame(width: 80, alignment: .leading)
                        TextField("URL", text: Binding(get: { urls[r.name] ?? r.url }, set: { urls[r.name] = $0 }))
                            .labelsHidden()
                            .onSubmit { setRemote(r.name, urls[r.name] ?? r.url) }
                        Button("Remove", systemImage: "minus.circle") {
                            let n = r.name
                            model.perform({ try $0.removeRemote(name: n) }) { reload() }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Remove \(r.name) (⌥⌘Z adds it back)")
                    }
                }
                HStack {
                    TextField("Name", text: $newName, prompt: Text("origin")).labelsHidden().frame(width: 80)
                    TextField("URL", text: $newURL, prompt: Text(verbatim: "https://github.com/you/repo.git")).labelsHidden()
                    Button("Add Remote") {
                        setRemote(newName.trimmingCharacters(in: .whitespaces), newURL.trimmingCharacters(in: .whitespaces))
                        (newName, newURL) = ("", "")
                    }
                    .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty || newURL.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }

            Section("This repository") {
                Toggle("Allow AI", isOn: Binding(get: { model.aiEnabled },
                                                 set: { on in model.perform { try $0.setAiEnabled(enabled: on) } }))
                EditorPicker(title: "Open files in",
                             fallback: appEditor.isEmpty ? String(localized: "App setting (automatic)") : String(localized: "App setting (\(Editor.name(appEditor)))"),
                             app: Binding(get: { editor }, set: { app in
                                 editor = app
                                 model.perform { try $0.setEditor(app: app) }
                             }))
                Button("Edit .ottoignore…") { model.editOttoignore() }
                Toggle("Shrink the history while reading a diff", isOn: Binding(
                    get: { UserDefaults.standard.object(forKey: "autoHistory") as? Bool ?? true },
                    set: { UserDefaults.standard.set($0, forKey: "autoHistory") }))
            }

            Section {
                SettingsLink { Text("App Settings…") }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 600)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    let (n, e, l) = (name, email, local)
                    if saved.map({ ($0.name, $0.email, $0.local) != (n, e, l) }) ?? true {
                        model.perform({ try $0.setIdentity(name: n, email: e, local: l) }) { model.loadIdentity() }
                    }
                    dismiss()
                }
            }
        }
        .onAppear { reload() }
    }

    private func setRemote(_ name: String, _ url: String) {
        model.perform({ try $0.setRemote(name: name, url: url) }) { reload() }
    }

    private func reload() {
        guard let repo = model.repo else { return }
        if saved == nil, let id = try? repo.identity() {
            saved = id
            (name, email, local) = (id.name, id.email, id.local)
        }
        remotes = (try? repo.remotes()) ?? []
        editor = (try? repo.editor()) ?? ""
        urls = [:]
    }
}

/// Otto's mark (the one on the app icon, packaging/icon.swift), in ink: a one-eyed octopus, part agent,
/// diving, its arms trailing from the head as branches leave a commit in the graph.
struct OttoMark: View {
    var body: some View {
        Mark().fill(Color.ottoAccent, style: FillStyle(eoFill: true)) // the eye is open: what is behind shows through
    }

    private struct Mark: Shape {
        /// Drawn upright around the head's centre, then turned and fitted into 24 units.
        func path(in rect: CGRect) -> Path {
            var mark = Path()
            mark.move(to: CGPoint(x: -24, y: 24.5))
            mark.addLine(to: CGPoint(x: -24, y: 0))
            mark.addArc(center: .zero, radius: 24, startAngle: .degrees(180), endAngle: .degrees(360), clockwise: false)
            mark.addLine(to: CGPoint(x: 24, y: 24.5))
            for (i, length) in ([70, 92, 92, 70] as [CGFloat]).enumerated() { // the arms, 12 wide, from the right
                let x = 12 - 12 * CGFloat(i), tip = CGPoint(x: x + 9 - 2 * CGFloat(i), y: length), bend = 24.5 + (length - 24.5) * 0.34
                mark.addQuadCurve(to: tip, control: CGPoint(x: x + 12, y: bend))
                mark.addQuadCurve(to: CGPoint(x: x, y: 24.5), control: CGPoint(x: x, y: bend))
            }
            mark.closeSubpath()
            mark.addEllipse(in: CGRect(x: -8.5, y: -8.5, width: 17, height: 17))
            let s = min(rect.width, rect.height) / 24
            return mark.applying(CGAffineTransform(translationX: rect.midX - 12 * s, y: rect.midY - 12 * s).scaledBy(x: s, y: s)
                .translatedBy(x: 16.65, y: 6.66).scaledBy(x: 0.2176, y: 0.2176).rotated(by: 42 * .pi / 180))
        }
    }
}

/// Sidebar marks drawn like the history graph's nodes, instead of symbols: the checked-out branch
/// is the filled node with a ring, other local branches plain nodes, remote ones hollow, tags diamonds.
struct RefGlyph: View {
    enum Kind { case head, local, remote, tag }
    let kind: Kind

    var body: some View {
        ZStack {
            switch kind {
            case .head:
                Circle().fill(Color.ottoAccent).frame(width: 9, height: 9)
                Circle().strokeBorder(Color.ottoAccent.opacity(0.35), lineWidth: 2).frame(width: 15, height: 15)
            case .local:
                Circle().fill(.secondary).frame(width: 7, height: 7)
            case .remote:
                Circle().strokeBorder(.secondary, lineWidth: 1.5).frame(width: 8, height: 8)
            case .tag:
                RoundedRectangle(cornerRadius: 1.5).fill(.secondary).frame(width: 6.5, height: 6.5).rotationEffect(.degrees(45))
            }
        }
        .frame(width: 16, height: 16)
    }
}

extension View {
    /// For the label of a menu in the toolbar, whose icon is pure white otherwise.
    func softMenuIcon() -> some View { symbolRenderingMode(.palette).foregroundStyle(Color.ottoText) }
}

extension NSColor {
    /// Brand: monochrome, without glare: no large surface is pure white. Ink fills buttons and marks (dark
    /// grey in light mode, a soft grey in dark); text drawn on an ink fill uses the paper colour. Hue is left to
    /// meaning: the diff's green and red, the graph's lanes and the refs on them.
    static let ottoAccent = ink(light: 0.3, dark: 0.74)
    static let ottoOnAccent = ottoPaper
    /// Text: a step softer than the system's label colour.
    static let ottoText = ink(light: 0.2, dark: 0.8)
    /// The history's column titles: their vibrant header lightens this to ottoText in dark mode.
    static let ottoHeader = ink(light: 0.2, dark: 0.68)

    /// Surfaces, far enough apart to read at a glance: the window is nearly black (pale grey in light
    /// mode), panels stand out on it, and the code sits on the darkest (whitest) sheet.
    static let ottoCanvas = surface(light: .init(white: 0.84, alpha: 0.8), dark: .init(white: 0, alpha: 0.84))
    static let ottoPanel = surface(light: .init(white: panelWhite.light, alpha: 0.85), dark: .init(white: panelWhite.dark, alpha: 0.92))
    static let ottoPaper = surface(light: .init(white: 0.965, alpha: 1), dark: .init(white: 0.065, alpha: 1))
    static let panelWhite = (light: 0.94, dark: 0.115)

    /// Fills that carry text. Fixed and deep enough for white (3.5:1 and up) in light and dark mode: the
    /// system's colours are lighter, and lighter still over glass.
    enum Fill {
        static let blue = rgb(0x2F7BF0), orange = rgb(0xD46A0B), pink = rgb(0xD6336C), purple = rgb(0x8B5CF6)
        static let teal = rgb(0x0B8A96), brown = rgb(0x9C6B3A), indigo = rgb(0x5B5FEF)
        static let green = rgb(0x1A8F4C), red = rgb(0xD93A3A), yellow = rgb(0xE0A100)

        private static func rgb(_ v: Int) -> NSColor {
            NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        }
    }

    /// Colour of a graph lane. No red, green or yellow: those mean removed, added and tags.
    static func lane(_ i: UInt32) -> NSColor {
        let hues = [Fill.blue, Fill.orange, Fill.pink, Fill.purple, Fill.teal, Fill.brown, Fill.indigo]
        return hues[Int(i) % hues.count]
    }

    /// A ref's chip: local branches filled in their lane's colour, remote ones tinted with it, tags yellow.
    static func chip(_ kind: RefGlyph.Kind, lane i: UInt32) -> (fill: NSColor, text: NSColor) {
        let fill = switch kind {
        case .head, .local: lane(i)
        case .remote: lane(i).withAlphaComponent(0.28)
        case .tag: Fill.yellow.withAlphaComponent(0.28)
        }
        return (fill, ink(on: fill))
    }

    /// The text colour for a coloured surface, in light and dark mode: white, unless the surface is too
    /// light for it. Use this for text on any fill, never a fixed black or white. A see-through fill is
    /// judged as it looks on a panel.
    static func ink(on fill: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            var light = 0.0
            appearance.performAsCurrentDrawingAppearance {
                guard let c = fill.usingColorSpace(.sRGB) else { return }
                let panel = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? panelWhite.dark : panelWhite.light
                // Relative luminance (WCAG).
                func linear(_ v: CGFloat) -> Double {
                    let v = Double(v * c.alphaComponent) + panel * Double(1 - c.alphaComponent)
                    return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
                }
                light = 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
            }
            return 1.05 / (light + 0.05) >= 3 ? .white : .black // 3:1 is WCAG's floor for bold and large text
        }
    }

    /// The given greys; plain black and white when the user asks for more contrast.
    private static func ink(light: CGFloat, dark: CGFloat) -> NSColor {
        NSColor(name: nil) {
            switch $0.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
            case .darkAqua: .init(white: dark, alpha: 1)
            case .accessibilityHighContrastDarkAqua: .white
            case .accessibilityHighContrastAqua: .black
            default: .init(white: light, alpha: 1)
            }
        }
    }

    private static func surface(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light }
    }
}

extension Color {
    static let ottoAccent = Color(nsColor: .ottoAccent)
    static let ottoOnAccent = Color(nsColor: .ottoOnAccent)
    static let ottoText = Color(nsColor: .ottoText)

    /// See NSColor.ink(on:).
    static func ink(on fill: Color) -> Color { Color(nsColor: .ink(on: NSColor(fill))) }
}

extension View {
    /// For the rows of a list that can be chosen. Around it a stack: the outermost view of a row isn't told
    /// that the row is chosen.
    func readableWhenChosen() -> some View { HStack(spacing: 0) { modifier(ChosenInk()) } }
}

/// Light text on a chosen row, whose fill is dark in light mode too. Lists do this only for text without
/// colours of its own, and the window sets them (see RepoView).
private struct ChosenInk: ViewModifier {
    @Environment(\.backgroundProminence) private var prominence

    func body(content: Content) -> some View {
        let chosen = prominence == .increased
        content
            .foregroundStyle(chosen ? .white : Color.ottoText, Color(nsColor: .secondaryLabelColor), Color(nsColor: .tertiaryLabelColor))
            .tint(chosen ? Color.white : Color.ottoAccent) // the button under the pointer
    }
}

/// Secondary text in such a row. On a chosen one the system replaces `.secondary`, whatever it was set to,
/// with a white too faint for small text.
struct QuietInk: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> AnyShapeStyle {
        environment.backgroundProminence == .increased ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary)
    }
}

/// The one filled button style: ink fill, paper text, in both appearances.
struct OttoProminentStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Filled(configuration: configuration) }

    private struct Filled: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        @Environment(\.controlSize) private var size

        var body: some View {
            let large = size == .large
            configuration.label
                .font(large ? .body.weight(.semibold) : .callout.weight(.medium))
                .foregroundStyle(Color.ottoOnAccent)
                .padding(.horizontal, large ? 14 : 9)
                .padding(.vertical, large ? 7 : 3)
                .background(Color.ottoAccent.opacity(configuration.isPressed ? 0.7 : 1),
                            in: RoundedRectangle(cornerRadius: large ? 9 : 6, style: .continuous))
                .opacity(enabled ? 1 : 0.45)
        }
    }
}

extension ButtonStyle where Self == OttoProminentStyle {
    static var ottoProminent: Self { .init() }
}

/// The way out of full screen, where the window buttons are hidden.
struct ExitFullScreenButton: View {
    var body: some View {
        Button("Exit Full Screen", systemImage: "arrow.down.right.and.arrow.up.left") {
            // Like the menu item: in full screen the toolbar is a window of its own, so "the key
            // window" may not be the one to leave.
            NSApp.sendAction(#selector(NSWindow.toggleFullScreen(_:)), to: nil, from: nil)
        }
        .help("Exit full screen (⌃⌘F)")
    }
}

/// Reports full screen. (The toolbar moves the window; making the whole background do it would
/// turn clicks on table rows into window drags.)
struct WindowState: NSViewRepresentable {
    let model: RepoModel
    @Binding var fullScreen: Bool

    final class Probe: NSView {
        var model: RepoModel?
        var changed: (Bool) -> Void = { _ in }
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            model?.window = window
            guard let window else { return }
            if let model { OpenWindows.models.add(model) }
            changed(window.styleMask.contains(.fullScreen))
            observers = [NSWindow.didEnterFullScreenNotification, NSWindow.willExitFullScreenNotification].map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    self?.changed(name == NSWindow.didEnterFullScreenNotification)
                }
            }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.model = model
        probe.changed = { value in DispatchQueue.main.async { fullScreen = value } }
        return probe
    }

    func updateNSView(_ view: Probe, context: Context) {}
}

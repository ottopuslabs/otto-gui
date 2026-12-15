import AppKit
import GraftCore
import SwiftUI

/// The window's top: a floating glass capsule instead of a toolbar. It grows to show what is
/// running (fetching, pushing) or what just happened, with the way to undo it.
struct Island: View {
    @Bindable var model: RepoModel
    @Binding var sidebar: NavigationSplitViewVisibility
    let newBranch: () -> Void
    let addWorktree: () -> Void
    var fullScreen = false
    @FocusState private var searching: Bool

    var body: some View {
        HStack(spacing: 12) {
            // In full screen the window buttons are hidden until the pointer finds the top edge,
            // so the way out sits where they would be.
            if fullScreen {
                Button("Exit Full Screen", systemImage: "arrow.down.right.and.arrow.up.left") {
                    NSApp.keyWindow?.toggleFullScreen(nil)
                }
                .help("Exit full screen (⌃⌘F)")
            }
            // Where macOS puts it: right after the window buttons.
            Button("Sidebar", systemImage: "sidebar.left") {
                withAnimation(.snappy) { sidebar = sidebar == .detailOnly ? .all : .detailOnly }
            }
            .help("Show or hide the sidebar (⌃⌘S)")
            .keyboardShortcut("s", modifiers: [.command, .control])
            HStack(spacing: 6) {
                GraftMark().frame(width: 18, height: 18)
                Text(model.repo.map { URL(fileURLWithPath: $0.workdir()).lastPathComponent } ?? "Graft")
                    .fontWeight(.semibold)
                    .lineLimit(1)
            }
            BranchMenu(model: model, newBranch: newBranch)
                .menuStyle(.borderlessButton)
                .tint(.primary)
                .fixedSize()
                .disabled(model.repo == nil)
            status
            Spacer(minLength: 12)
            Button("Fetch", systemImage: "arrow.triangle.2.circlepath") { model.sync("Fetching…") { try $0.fetch() } }
                .help("Fetch all remotes (⇧⌘F)")
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(model.repo == nil || model.busy != nil)
            Button("Pull", systemImage: "arrow.down") { model.sync("Pulling…") { try $0.pull() } }
                .help("Pull the current branch (⇧⌘L)")
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(model.repo == nil || model.busy != nil)
            Menu {
                Button("Force Push (with lease)") { model.sync("Pushing…") { try $0.push(force: true) } }
            } label: {
                Label("Push", systemImage: "arrow.up")
            } primaryAction: {
                model.sync("Pushing…") { try $0.push(force: false) }
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Push the current branch (⇧⌘P)")
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(model.repo == nil || model.busy != nil)
            Divider().frame(height: 18)
            Button("Undo", systemImage: "arrow.uturn.backward") { model.perform { _ = try $0.undo() } }
                .keyboardShortcut("z", modifiers: [.command, .option])
                .help(model.undoLabel.map { "Undo \($0) (⌥⌘Z)" } ?? "Nothing to undo")
                .disabled(model.undoLabel == nil)
            Menu("Checkpoints", systemImage: "camera.metering.center.weighted") {
                Button("Create Checkpoint") {
                    let label = "Checkpoint \(Date().formatted(date: .omitted, time: .shortened))"
                    model.perform { _ = try $0.createCheckpoint(label: label) }
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                if !model.checkpoints.isEmpty {
                    Section("Restore working tree to…") {
                        ForEach(model.checkpoints, id: \.id) { cp in
                            Button("\(cp.label), \(Date(timeIntervalSince1970: TimeInterval(cp.time)).formatted(.relative(presentation: .named)))") {
                                model.perform { try $0.restoreCheckpoint(id: cp.id) }
                            }
                        }
                    }
                }
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Snapshot the working tree before letting an agent loose (⇧⌘K)")
            .disabled(model.repo == nil)
            WorktreeMenu(model: model, add: addWorktree)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(model.repo == nil)
            search
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .menuStyle(.borderlessButton)
        .tint(.primary)
        .padding(.horizontal, 14)
        .frame(height: 38)
        .glassPanel(19)
        .animation(.snappy(duration: 0.3), value: model.busy)
        .animation(.snappy(duration: 0.3), value: model.notice)
        .animation(.snappy(duration: 0.2), value: searching)
        .background { Button("") { searching = true }.keyboardShortcut("f").hidden() }
    }

    /// Grows while something runs or just finished; empty otherwise.
    @ViewBuilder private var status: some View {
        if let busy = model.busy {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(busy).foregroundStyle(.secondary)
            }
            .transition(.scale(scale: 0.8).combined(with: .opacity))
        } else if let notice = model.notice {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(notice).lineLimit(1)
                if model.undoLabel == notice {
                    Text("⌥⌘Z undoes").foregroundStyle(.tertiary)
                }
            }
            .font(.callout)
            .transition(.scale(scale: 0.8).combined(with: .opacity))
        }
    }

    private var search: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search", text: $model.query, prompt: Text("Commits, branches, authors"))
                .textFieldStyle(.plain)
                .focused($searching)
                .onSubmit {}
                .onExitCommand { model.query = ""; searching = false }
            if !model.query.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") { model.query = "" }
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .frame(width: searching || !model.query.isEmpty ? 280 : 190, height: 26)
        .background(.quaternary.opacity(0.6), in: Capsule())
        .help("Search by hash, author, message or branch; sha:, author:, msg:, branch: narrow it (⌘F)")
    }
}

/// History scopes, branches and tags, and the git profile at the bottom.
struct Sidebar: View {
    @Bindable var model: RepoModel
    let newBranch: (String?) -> Void
    @State private var profile = false

    var body: some View {
        List(selection: Binding<LogScope?>(get: { model.scope }, set: { if let s = $0 { model.scope = s } })) {
            Section("History") {
                Text("All Branches").tag(LogScope.all)
                Text("Local Branches").tag(LogScope.local)
                Text("Current Branch").tag(LogScope.current)
            }
            if model.repo != nil {
                BranchList(model: model, newBranch: newBranch)
            }
        }
        .listStyle(.sidebar)
        .contentMargins(.top, 6, for: .scrollContent)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ProfileButton(model: model) { profile = true }
                .padding(8)
        }
        .sheet(isPresented: $profile) { ProfileSheet(model: model) }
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
                    Text(model.identity.map { $0.name.isEmpty ? "Set your name" : $0.name } ?? "Profile")
                        .fontWeight(.medium)
                        .lineLimit(1)
                    Text(model.identity?.email ?? "Git identity and settings")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Image(systemName: "gearshape").foregroundStyle(.secondary)
            }
            .padding(8)
            .contentShape(RoundedRectangle(cornerRadius: 10))
            .background(hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 10))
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
            .fill(Color.graftAccent)
            .overlay {
                if initials.isEmpty {
                    Image(systemName: "person.fill").foregroundStyle(Color.graftOnAccent)
                } else {
                    Text(initials).font(.system(size: size * 0.4, weight: .semibold)).foregroundStyle(Color.graftOnAccent)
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
    @State private var remotes: [RemoteRow] = []
    @State private var urls: [String: String] = [:]
    @State private var newName = ""
    @State private var newURL = ""

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Avatar(name: name, size: 44)
                    VStack(alignment: .leading) {
                        Text(name.isEmpty ? "No name yet" : name).font(.title3.weight(.semibold))
                        Text(email.isEmpty ? "No email yet" : email).foregroundStyle(.secondary)
                    }
                }
                TextField("Name", text: $name, prompt: Text("Ada Lovelace"))
                TextField("Email", text: $email, prompt: Text("ada@example.com"))
                Toggle("Only for this repository", isOn: $local)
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
                    TextField("URL", text: $newURL, prompt: Text("https://github.com/you/repo.git")).labelsHidden()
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
                Button("Edit .graftignore…") { model.editGraftignore() }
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
                    model.perform({ try $0.setIdentity(name: n, email: e, local: l) }) { model.loadIdentity() }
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
        if let id = try? repo.identity(), name.isEmpty, email.isEmpty {
            (name, email, local) = (id.name, id.email, id.local)
        }
        remotes = (try? repo.remotes()) ?? []
        urls = [:]
    }
}

/// Graft's mark: a lane joining the trunk at a commit (the mark of the app icon), in ink.
struct GraftMark: View {
    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 24
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * s, y: y * s) }
            let ink = GraphicsContext.Shading.color(.graftAccent)
            let style = StrokeStyle(lineWidth: 2.6 * s, lineCap: .round)
            var trunk = Path()
            trunk.move(to: p(8.5, 3))
            trunk.addLine(to: p(8.5, 21))
            var lane = Path()
            lane.move(to: p(16, 5))
            lane.addCurve(to: p(8.5, 15), control1: p(16, 10.5), control2: p(8.5, 10))
            ctx.stroke(trunk, with: ink, style: style)
            ctx.stroke(lane, with: ink, style: style)
            ctx.fill(Path(ellipseIn: CGRect(origin: p(13.6, 2.6), size: CGSize(width: 4.8 * s, height: 4.8 * s))), with: ink)
            // The merge commit: a ring, hollow so the glass shows through.
            ctx.blendMode = .clear
            ctx.fill(Path(ellipseIn: CGRect(origin: p(5.3, 11.8), size: CGSize(width: 6.4 * s, height: 6.4 * s))), with: ink)
            ctx.blendMode = .normal
            ctx.stroke(Path(ellipseIn: CGRect(origin: p(6.2, 12.7), size: CGSize(width: 4.6 * s, height: 4.6 * s))), with: ink,
                       lineWidth: 1.8 * s)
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
                Circle().fill(Color.graftAccent).frame(width: 9, height: 9)
                Circle().strokeBorder(Color.graftAccent.opacity(0.35), lineWidth: 2).frame(width: 15, height: 15)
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

extension NSColor {
    /// Brand: monochrome. Ink is the text colour (black in light mode, white in dark); text drawn on
    /// an ink fill uses the paper colour. Hue is left to meaning: the diff's green and red, the graph's lanes.
    static let graftAccent = NSColor.labelColor
    static let graftOnAccent = NSColor.textBackgroundColor
}

extension Color {
    static let graftAccent = Color(nsColor: .graftAccent)
    static let graftOnAccent = Color(nsColor: .graftOnAccent)
}

/// The one filled button style: ink fill, paper text, in both appearances.
struct GraftProminentStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Filled(configuration: configuration) }

    private struct Filled: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        @Environment(\.controlSize) private var size

        var body: some View {
            let large = size == .large
            configuration.label
                .font(large ? .body.weight(.semibold) : .callout.weight(.medium))
                .foregroundStyle(Color.graftOnAccent)
                .padding(.horizontal, large ? 14 : 9)
                .padding(.vertical, large ? 7 : 3)
                .background(Color.graftAccent.opacity(configuration.isPressed ? 0.7 : 1),
                            in: RoundedRectangle(cornerRadius: large ? 9 : 6, style: .continuous))
                .opacity(enabled ? 1 : 0.3)
        }
    }
}

extension ButtonStyle where Self == GraftProminentStyle {
    static var graftProminent: Self { .init() }
}

/// Lets the window be dragged by its empty areas (there is no title bar) and reports full screen,
/// where the window buttons disappear and the island can start at the edge.
struct WindowState: NSViewRepresentable {
    @Binding var fullScreen: Bool

    final class Probe: NSView {
        var changed: (Bool) -> Void = { _ in }
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            guard let window else { return }
            window.isMovableByWindowBackground = true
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
        probe.changed = { value in DispatchQueue.main.async { fullScreen = value } }
        return probe
    }

    func updateNSView(_ view: Probe, context: Context) {}
}

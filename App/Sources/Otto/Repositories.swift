import AppKit
import OttoCore
import SwiftUI
import UniformTypeIdentifiers

/// The repositories opened here before, most recent first.
enum Repositories {
    private static let key = "repositories"

    /// Without the ones whose folder is gone (moved, deleted, on an unplugged disk): they come back with it.
    static var known: [String] { stored.filter(exists) }

    private static var stored: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }

    static func remember(_ path: String) {
        UserDefaults.standard.set([path] + stored.filter { $0 != path }, forKey: key)
        UserDefaults.standard.set(path, forKey: "lastRepo")
    }

    /// What a new window shows.
    static var last: String? {
        let last = UserDefaults.standard.string(forKey: "lastRepo")
        return last.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } ?? known.first
    }

    /// The repository a folder without one of its own lies in.
    static func enclosing(_ path: String) -> String? {
        (try? RepoHandle.open(path: path)).map { URL(fileURLWithPath: $0.workdir()).path }
    }

    static func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path + "/.git") }

    static func name(_ path: String) -> String { URL(fileURLWithPath: path).lastPathComponent }
    static func short(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

    /// Repositories in the usual code folders, most recently used first. Only those folders are read:
    /// looking through Documents or Desktop would make macOS ask for permission on first launch.
    static func find() -> [String] {
        let usual: Set = ["dev", "developer", "development", "projects", "code", "src", "repos", "git", "github", "work", "workspace"]
        func folders(in dir: URL) -> [URL] {
            (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles))?
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true } ?? []
        }
        /// A linked worktree has a .git file; only full repositories are offered.
        func used(_ repo: URL) -> Date? {
            var dir: ObjCBool = false
            let git = repo.appending(path: ".git")
            guard FileManager.default.fileExists(atPath: git.path, isDirectory: &dir), dir.boolValue else { return nil }
            return (try? git.appending(path: "index").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        var found: [(path: String, used: Date)] = []
        let home = FileManager.default.homeDirectoryForCurrentUser
        for root in folders(in: home) where usual.contains(root.lastPathComponent.lowercased()) {
            if let date = used(root) { found.append((root.path, date)) }
            for a in folders(in: root) {
                if let date = used(a) { found.append((a.path, date)); continue }
                for b in folders(in: a) { if let date = used(b) { found.append((b.path, date)) } } // dev/company/repo
            }
        }
        return found.sorted { $0.used > $1.used }.map(\.path)
    }
}

/// Names the open repository; switches to another one, or adds one. It heads the sidebar, since
/// everything in the window belongs to it, and moves to the toolbar while the sidebar is hidden.
struct RepoMenu: View {
    let model: RepoModel
    @State private var hovering = false

    var body: some View {
        Menu { items } label: {
            HStack(spacing: 9) {
                RepoIcon(name: Repositories.name(model.path), size: 22)
                Text(Repositories.name(model.path)).fontWeight(.semibold).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.leading, 6)
            .padding(.trailing, 12)
            .frame(height: 34)
            .contentShape(Capsule())
            .background(hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { hovering = $0 }
        .id(model.path) // the list is read when the menu is built
        .help("\(Repositories.short(model.path))\nSwitch repository or add one (⌘O)")
    }

    /// The same menu as a toolbar button, drawn like the branch menu beside it: icon and name.
    /// The toolbar turns a menu into a native item that keeps only a Label's text and plain image:
    /// custom views in the label (an HStack, RepoIcon, frames) are dropped, so the icon goes in as a
    /// rendered image and the name is cut here.
    var compact: some View {
        let name = Repositories.name(model.path)
        return Menu { items } label: {
            Label { Text(name.middleTruncated()) } icon: { Image(nsImage: RepoIcon.image(name: name, size: 18)) }
        }
        .labelStyle(.titleAndIcon) // on the menu: inside its label the toolbar ignores it
        .id(model.path)
        .help("\(Repositories.short(model.path))\nSwitch repository or add one (⌘O)")
    }

    @ViewBuilder private var items: some View {
        ForEach(Repositories.known, id: \.self) { path in
            // A toggle draws the menu's own checkmark; images in menu items are not always shown.
            Toggle(isOn: Binding(get: { path == model.path }, set: { _ in model.open(path) })) {
                Text(Repositories.name(path))
                Text(Repositories.short(path)) // tells apart two with the same name
            }
        }
        Divider()
        Button("+ Add Repository…") { model.picking = true } // as text: macOS hides icons in menus
    }
}

/// A repository's initial on a soft gradient. The colour comes from the name, so a repository keeps it.
struct RepoIcon: View {
    let name: String
    let size: CGFloat

    /// Hues a white letter reads on (no yellow or lime).
    private static let hues = [0.0, 0.05, 0.09, 0.42, 0.49, 0.55, 0.61, 0.69, 0.77, 0.85, 0.93]

    var body: some View {
        // FNV-1a: Swift's own hashes change with every launch.
        let hash = name.lowercased().utf8.reduce(UInt64(0xcbf2_9ce4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        let hue = Self.hues[Int((hash >> 28) % UInt64(Self.hues.count))] // the middle bits spread short names best
        let (top, bottom) = (Color(hue: hue, saturation: 0.45, brightness: 0.78), Color(hue: hue, saturation: 0.62, brightness: 0.5))
        Circle()
            .fill(LinearGradient(colors: [top, bottom],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: size, height: size)
            .overlay {
                Text((name.first { $0.isLetter || $0.isNumber } ?? "•").uppercased())
                    .font(.system(size: size * 0.5, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.ink(on: Color(hue: hue, saturation: 0.55, brightness: 0.64))) // the middle, behind it
            }
            .accessibilityHidden(true) // the name is next to it
    }

    /// As a picture, for the toolbar, which shows only images in a menu's label.
    @MainActor static func image(name: String, size: CGFloat) -> NSImage {
        let renderer = ImageRenderer(content: RepoIcon(name: name, size: size))
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        return renderer.nsImage ?? NSImage()
    }
}

extension String {
    /// Long names cut in the middle, where a toolbar title can't do it itself: both ends tell
    /// branches and repositories apart (feature/…, …-api).
    func middleTruncated(_ limit: Int = 32) -> String {
        guard count > limit else { return self }
        let head = (limit - 1) / 2
        return String(prefix(head)) + "…" + String(suffix(limit - 1 - head))
    }
}

/// Adds a repository: a folder (chosen or dropped), a clone, or one found on this Mac. Fills the
/// window on first launch and is a sheet afterwards.
struct AddRepository: View {
    let model: RepoModel
    let welcome: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var found: [String]?
    @State private var url = ""
    @State private var parent = "" // where clones go; filled in once the usual folders are read
    @State private var cloning = false
    @State private var targeted = false
    @State private var failure: String?
    /// A chosen folder without a repository of its own, waiting for a yes to create one in it.
    @State private var plain: URL?
    /// The repository `plain` lies in, if any: the other thing the user may have meant.
    @State private var outer: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if welcome {
                HStack(spacing: 14) {
                    OttoMark().frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Welcome to Otto").font(.title.weight(.semibold))
                        Text("Add a repository to start.").foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("Add a repository").font(.title2.weight(.semibold))
            }
            folder
            clone
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .lineLimit(5)
            }
            if let found, !found.isEmpty { list(found) }
            if !welcome {
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(24)
        .frame(width: 520)
        .disabled(cloning)
        .task {
            let all = await Task.detached { Repositories.find() }.value
            let known = Set(Repositories.known)
            found = all.filter { !known.contains($0) }
            // Clones go next to the repository used last; ~/Developer is macOS's own name for a code folder.
            if parent.isEmpty {
                parent = (Repositories.last ?? all.first).map { ($0 as NSString).deletingLastPathComponent }
                    ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Developer").path
            }
        }
        .confirmationDialog("“\(plain?.lastPathComponent ?? "")” has no Git repository of its own",
                            isPresented: Binding(get: { plain != nil }, set: { if !$0 { plain = nil } })) {
            if let outer {
                Button("Open “\(Repositories.name(outer))”") { add(URL(fileURLWithPath: outer)) }
            }
            Button("Create Repository in “\(plain?.lastPathComponent ?? "")”") { if let plain { create(in: plain) } }
        } message: {
            Text(outer.map { "It lies in the repository \(Repositories.short($0)). Creating one here leaves your files as they are; they show up as changes to commit." }
                ?? "Creating one here leaves your files as they are; they show up as changes to commit.")
        }
    }

    private var folder: some View {
        Button { if let url = Self.choose(String(localized: "Open")) { add(url) } } label: {
            HStack(spacing: 14) {
                Image(systemName: "folder.badge.plus").font(.system(size: 26, weight: .light))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Choose a Folder…").font(.headline)
                    Text("or drop one here. Without a repository in it, Otto can create one.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            .contentShape(Rectangle())
            .background(Color.primary.opacity(targeted ? 0.14 : 0.05), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.primary.opacity(targeted ? 0.6 : 0.2), style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
        }
        .buttonStyle(.plain)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: \.hasDirectoryPath) else { return false }
            add(url)
            return true
        } isTargeted: { targeted = $0 }
    }

    private var clone: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Clone").font(.headline)
            HStack {
                TextField("Address", text: $url, prompt: Text(verbatim: "https://github.com/you/repo.git"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .onSubmit(startClone)
                if cloning { ProgressView().controlSize(.small) }
                Button(cloning ? "Cloning…" : "Clone", action: startClone)
                    .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty || parent.isEmpty)
            }
            HStack(spacing: 4) {
                Text("into \(Repositories.short(parent))").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Button("Change…") { if let url = Self.choose(String(localized: "Clone Here")) { parent = url.path } }
                    .buttonStyle(.link)
            }
            .font(.callout)
        }
    }

    private func list(_ found: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("On this Mac").font(.headline)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(found, id: \.self) { path in
                        FoundRow(path: path) { add(URL(fileURLWithPath: path)) }
                    }
                }
            }
            .frame(maxHeight: 190)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func add(_ url: URL) {
        failure = nil
        // Opening would quietly show the repository around it, with other folders' changes.
        guard Repositories.exists(url.path) else {
            (outer, plain) = (Repositories.enclosing(url.path), url)
            return
        }
        failure = model.open(url.path)
        if failure == nil { dismiss() }
    }

    private func create(in folder: URL) {
        do {
            try initRepo(path: folder.path)
            add(folder)
        } catch { failure = error.message }
    }

    private func startClone() {
        let (address, into) = (url, parent)
        guard !cloning, !into.isEmpty, !address.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        (cloning, failure) = (true, nil)
        Task.detached {
            let result = Result { try cloneRepo(url: address, parent: into) }
            await MainActor.run {
                cloning = false
                switch result {
                case let .success(path): add(URL(fileURLWithPath: path))
                case let .failure(error): failure = error.message
                }
            }
        }
    }

    private static func choose(_ prompt: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url : nil
    }
}

private struct FoundRow: View {
    let path: String
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack {
                RepoIcon(name: Repositories.name(path), size: 20)
                Text(Repositories.name(path)).fontWeight(.medium)
                Spacer()
                Text(Repositories.short((path as NSString).deletingLastPathComponent)).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
            .background(Color.primary.opacity(hovering ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

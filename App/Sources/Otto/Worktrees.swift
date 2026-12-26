import AppKit
import OttoCore
import SwiftUI

extension WorktreeRow {
    /// Its folder's name.
    var name: String { URL(fileURLWithPath: path).lastPathComponent }

    /// Its folder as people write it: `~` for the home folder.
    var place: String { (path as NSString).abbreviatingWithTildeInPath }

    /// What is checked out in it.
    var checkout: String { branch ?? String(localized: "detached \(String(head.prefix(8)))") }
}

/// A folder with a branch in it: a worktree is a branch with a folder of its own. No system symbol says that,
/// and the system's folder has a line across its front that the branch would run into, so the outline is drawn here.
@MainActor enum WorktreeIcon {
    /// For the toolbar.
    static let regular = draw(height: 16)
    /// For the sidebar.
    static let small = draw(height: 11)

    private static func draw(height: CGFloat) -> NSImage {
        let k = height / 16
        let branch = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: height / 2, weight: .bold)) ?? NSImage()
        let image = NSImage(size: NSSize(width: 18 * k, height: 16 * k), flipped: false) { rect in
            let box = rect.insetBy(dx: 0.75 * k, dy: 1.5 * k), front = box.maxY - 1.5 * k, tab = box.minX + 6 * k, round = 2 * k
            let bottom = NSPoint(x: box.midX, y: box.minY), left = NSPoint(x: box.minX, y: box.minY), right = NSPoint(x: box.maxX, y: box.minY)
            let folder = NSBezierPath()
            folder.move(to: bottom)
            folder.appendArc(from: right, to: NSPoint(x: box.maxX, y: front), radius: round)
            folder.appendArc(from: NSPoint(x: box.maxX, y: front), to: NSPoint(x: tab, y: front), radius: round)
            folder.line(to: NSPoint(x: tab + 1.5 * k, y: front))
            folder.line(to: NSPoint(x: tab, y: box.maxY))
            folder.appendArc(from: NSPoint(x: box.minX, y: box.maxY), to: left, radius: round)
            folder.appendArc(from: left, to: bottom, radius: round)
            folder.close()
            (folder.lineWidth, folder.lineJoinStyle) = (1.25 * k, .round)
            folder.stroke()
            // In the middle of the folder's front, which is below its tab.
            branch.draw(in: NSRect(x: box.midX - branch.size.width / 2, y: (box.minY + front - branch.size.height) / 2,
                                   width: branch.size.width, height: branch.size.height))
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// A branch asked for here that another worktree has checked out. Git has a branch in one place at a time.
struct Elsewhere {
    let branch: BranchRow
    let worktree: WorktreeRow
}

/// The repositories open in windows, to go to one of them instead of opening it twice.
@MainActor enum OpenWindows {
    static let models = NSHashTable<RepoModel>.weakObjects()

    /// Brings the window that shows the folder `path` to the front; false when there is none.
    static func show(_ path: String) -> Bool {
        func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
        let path = real(path)
        guard let window = models.allObjects.first(where: { $0.window != nil && !$0.path.isEmpty && real($0.path) == path })?.window else { return false }
        window.makeKeyAndOrderFront(nil)
        return true
    }
}

extension RepoModel {
    /// The other worktree that has `b` checked out; for a remote branch, the local one of its name.
    func holder(of b: BranchRow) -> WorktreeRow? {
        guard worktrees.count > 1, !b.isHead else { return nil }
        let name = b.remoteName.map { String(b.name.dropFirst($0.count + 1)) } ?? b.name
        return worktrees.first { !$0.isCurrent && $0.branch == name }
    }
}

/// Offers to go to the worktree a branch is checked out in.
struct ElsewhereDialog: ViewModifier {
    let model: RepoModel
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        let branch = model.elsewhere?.worktree.branch ?? ""
        content.alert("\(branch) is checked out in another worktree",
                      isPresented: Binding(get: { model.elsewhere != nil }, set: { if !$0 { model.elsewhere = nil } })) {
            if let (b, w) = model.elsewhere.map({ ($0.branch, $0.worktree) }) {
                if w.prunable {
                    Button("Forget Worktree and Checkout") {
                        model.perform({ try $0.removeWorktree(path: w.path, force: false) }) {
                            model.worktrees.removeAll { $0.path == w.path }
                            model.checkout(b)
                        }
                    }
                } else {
                    Button("Go to Worktree") { if !OpenWindows.show(w.path) { openWindow(value: w.path) } }
                }
                Button("Cancel", role: .cancel) {}
            }
        } message: {
            if let w = model.elsewhere?.worktree {
                if w.prunable {
                    Text("Its folder is gone: \(w.place). The branch and its commits are still here; Otto can forget the worktree and check the branch out in this one.")
                } else {
                    Text("Git has a branch checked out in one place at a time. This one is in “\(w.name)”: \(w.place)")
                }
            }
        }
    }
}

/// What can be done with a worktree, in the toolbar's menu and the sidebar.
private struct WorktreeActions: View {
    let model: RepoModel
    let worktree: WorktreeRow
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Go to Worktree") { if !OpenWindows.show(worktree.path) { openWindow(value: worktree.path) } }
            .disabled(worktree.isCurrent || worktree.prunable)
        Divider()
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: worktree.path)]) }
            .disabled(worktree.prunable)
        Button("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(worktree.path, forType: .string)
        }
        if !worktree.isMain {
            Divider()
            Button("Bring In or Close…") { model.managingWorktrees = [worktree.path] }
        }
        if !worktree.isMain && !worktree.isCurrent {
            Button("Remove") { model.perform { [path = worktree.path] in try $0.removeWorktree(path: path, force: false) } }
        }
    }
}

/// A worktree in the sidebar: its folder and what is checked out there. Click shows its history, double-click goes to its window.
struct WorktreeItem: View {
    let model: RepoModel
    let worktree: WorktreeRow
    let label: String
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack {
            Label {
                Text(label).fontWeight(worktree.isCurrent ? .semibold : .regular).truncationMode(.middle).layoutPriority(1)
            } icon: {
                Image(nsImage: WorktreeIcon.small).foregroundStyle(worktree.isCurrent ? .primary : .secondary).frame(width: 16, height: 16)
            }
            Spacer(minLength: 6)
            Text(worktree.prunable ? String(localized: "folder is gone") : worktree.checkout)
                .font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
        }
        .lineLimit(1)
        .opacity(worktree.prunable ? 0.6 : 1)
        .help(worktree.isCurrent ? String(localized: "\(worktree.path) (this window)") : worktree.path)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            if !worktree.isCurrent, !worktree.prunable, !OpenWindows.show(worktree.path) { openWindow(value: worktree.path) }
        })
        .simultaneousGesture(TapGesture().onEnded {
            if let b = model.branches.first(where: { !$0.remote && $0.name == worktree.branch }) { model.view(ViewedRef(b), tip: b.id) }
            else { model.view(ViewedRef(detached: worktree), tip: worktree.head) }
        })
        // Onto a branch, it stands for what is checked out in it. Without this the list takes the clicks for itself.
        .draggable(worktree.branch ?? worktree.head)
        .contextMenu { WorktreeActions(model: model, worktree: worktree) }
    }
}

/// Toolbar menu with the repository's worktrees: go to one, in its own window (and window tab), add one
/// per agent task, bring in and close finished ones. The sidebar lists them too once there are several.
struct WorktreeMenu: View {
    let model: RepoModel
    let add: () -> Void

    private func title(_ w: WorktreeRow) -> String {
        w.isMain ? String(localized: "\(w.name) — \(w.checkout) (main worktree)") : "\(w.name) — \(w.checkout)"
    }

    var body: some View {
        Menu {
            Section("Worktrees") {
                ForEach(model.worktrees, id: \.path) { w in
                    Menu {
                        WorktreeActions(model: model, worktree: w)
                    } label: {
                        if w.isCurrent { Label(title(w), systemImage: "checkmark") } else { Text(title(w)) }
                    }
                }
            }
            Button("New Worktree…", action: add)
            Button("Manage Worktrees…") { model.managingWorktrees = [] }
        } label: {
            Label { Text("Worktrees") } icon: { Image(nsImage: WorktreeIcon.regular) }.softMenuIcon()
        }
        .help("Worktrees: one checkout per parallel task, e.g. one per agent")
    }
}

/// Branch + location for a new worktree; the location follows the branch name until edited.
struct NewWorktreeSheet: View {
    let model: RepoModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var branch = ""
    @State private var createBranch = true
    @State private var path = ""
    @State private var pathEdited = false
    @State private var openAfter = true

    var body: some View {
        Form {
            TextField("Branch", text: $branch, prompt: Text("agent/fix-login"))
                .onChange(of: branch) { _, name in suggestPath(for: name) }
            Toggle("Create a new branch from HEAD", isOn: $createBranch)
            TextField("Location", text: Binding(get: { path }, set: { path = $0; pathEdited = true }))
                .font(.system(.body, design: .monospaced))
            Toggle("Open in a new window", isOn: $openAfter)
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Create") {
                    let (b, p, create, open) = (branch.trimmingCharacters(in: .whitespaces), path, createBranch, openAfter)
                    model.perform({ try $0.addWorktree(path: p, branch: b, create: create, start: nil) }) {
                        if open { openWindow(value: p) }
                    }
                    dismiss()
                }
                .disabled(branch.trimmingCharacters(in: .whitespaces).isEmpty || path.isEmpty)
            }
        }
    }

    private func suggestPath(for name: String) {
        guard !pathEdited, let repo = model.repo else { return }
        path = name.isEmpty ? "" : ((try? repo.defaultWorktreePath(name: name)) ?? "")
    }
}

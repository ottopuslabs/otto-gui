import AppKit
import OttoCore
import SwiftUI

/// Toolbar menu with the repository's worktrees: open one in its own window (and window tab),
/// add one per agent task, remove finished ones.
/// A toolbar menu rather than a sidebar section: filling an extra sidebar section made SwiftUI's
/// table update itself re-entrantly ("will become an assert" warning from AppKit).
struct WorktreeMenu: View {
    let model: RepoModel
    let add: () -> Void
    @Environment(\.openWindow) private var openWindow

    private func title(_ w: WorktreeRow) -> String {
        let name = URL(fileURLWithPath: w.path).lastPathComponent
        let branch = w.isMain ? String(localized: "main worktree") : (w.branch ?? String(localized: "detached \(String(w.head.prefix(8)))"))
        return "\(name) — \(branch)"
    }

    var body: some View {
        Menu {
            Section("Open in New Window") {
                ForEach(model.worktrees, id: \.path) { w in
                    Button {
                        openWindow(value: w.path)
                    } label: {
                        if w.isCurrent { Label(title(w), systemImage: "checkmark") } else { Text(title(w)) }
                    }
                    .disabled(w.isCurrent || w.prunable)
                }
            }
            Button("New Worktree…", action: add)
            let removable = model.worktrees.filter { !$0.isMain && !$0.isCurrent }
            if !removable.isEmpty {
                Divider()
                Menu("Reveal in Finder") {
                    ForEach(model.worktrees, id: \.path) { w in
                        Button(title(w)) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: w.path)]) }
                    }
                }
                Menu("Remove") {
                    ForEach(removable, id: \.path) { w in
                        Button(title(w)) { model.perform { try $0.removeWorktree(path: w.path, force: false) } }
                    }
                }
                Menu("Force Remove (discards its changes)") {
                    ForEach(removable, id: \.path) { w in
                        Button(title(w)) { model.perform { try $0.removeWorktree(path: w.path, force: true) } }
                    }
                }
            }
        } label: {
            Label("Worktrees", systemImage: "square.stack.3d.up")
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

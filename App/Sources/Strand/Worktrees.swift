import AppKit
import StrandCore
import SwiftUI

/// Sidebar section: the repository's worktrees. Each opens in its own window (and window tab).
struct WorktreeList: View {
    let model: RepoModel
    let add: () -> Void
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Section {
            ForEach(model.worktrees, id: \.path) { w in
                HStack {
                    Label {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(URL(fileURLWithPath: w.path).lastPathComponent)
                            Text(w.branch ?? "detached at \(w.head.prefix(8))").font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: w.isCurrent ? "checkmark.circle.fill" : (w.prunable ? "folder.badge.questionmark" : "folder"))
                    }
                    Spacer()
                    if w.isMain { Text("main").font(.caption).foregroundStyle(.secondary) }
                }
                .help(w.path)
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture(count: 2).onEnded { if !w.isCurrent { openWindow(value: w.path) } })
                .contextMenu {
                    Button("Open in New Window") { openWindow(value: w.path) }.disabled(w.isCurrent || w.prunable)
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: w.path)]) }
                        .disabled(w.prunable)
                    if !w.isMain && !w.isCurrent {
                        Divider()
                        Button("Remove", role: .destructive) { model.perform { try $0.removeWorktree(path: w.path, force: false) } }
                        Button("Force Remove (discards its changes)", role: .destructive) {
                            model.perform { try $0.removeWorktree(path: w.path, force: true) }
                        }
                    }
                }
            }
        } header: {
            HStack {
                Text("Worktrees")
                Spacer()
                Button("New Worktree", systemImage: "plus", action: add)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("New worktree for a parallel task, e.g. one per agent")
            }
        }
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

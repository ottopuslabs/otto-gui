import OttoCore
import SwiftUI

/// The checkpoints in the toolbar's menu. Picking one shows what changed since; restoring is a button there.
struct CheckpointItems: View {
    let model: RepoModel

    var body: some View {
        let own = model.checkpoints.filter { !$0.automatic }
        let automatic = model.checkpoints.filter(\.automatic)
        if !own.isEmpty {
            Section("See what changed since…") { items(own) }
        }
        if !automatic.isEmpty {
            Menu("Automatic") { items(automatic) } // Otto's own, before a discard and the like
        }
    }

    private func items(_ checkpoints: [Checkpoint]) -> some View {
        ForEach(checkpoints, id: \.id) { cp in
            Button("\(cp.label), \(cp.age)") { model.history = .checkpoint(cp.id) }
        }
    }
}

extension Checkpoint {
    /// "25 minutes ago"
    var age: String { Date(timeIntervalSince1970: TimeInterval(time)).formatted(.relative(presentation: .named)) }
}

/// Above the files changed since a checkpoint: how much that is, and the way back to it.
struct CheckpointHeader: View {
    let model: RepoModel
    let checkpoint: Checkpoint
    @State private var restoring = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Since \(checkpoint.label)").font(.headline).textSelection(.enabled)
                Text(checkpoint.age).font(.callout).foregroundStyle(.secondary)
                if let changes = model.comparison { summary(changes) }
            }
            HStack {
                Button("Restore…") { restoring = true }
                    .help("Bring the files back to this checkpoint")
                    .disabled(model.comparison?.files.isEmpty ?? true)
                Button("Done") { model.history = .uncommitted }
                    .help("Back to the uncommitted changes (⌘1)")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .confirmationDialog("Restore the files to \(checkpoint.label)?", isPresented: $restoring) {
            Button("Restore", role: .destructive) { model.perform { [id = checkpoint.id] in try $0.restoreCheckpoint(id: id) } }
        } message: {
            Text("Files git tracks go back to what they were then; new files it doesn't track yet stay. Commits and staged changes are kept. ⌥⌘Z undoes it.")
        }
    }

    @ViewBuilder private func summary(_ changes: CheckpointChanges) -> some View {
        let added = changes.files.reduce(0) { $0 + Int($1.added ?? 0) }
        let removed = changes.files.reduce(0) { $0 + Int($1.removed ?? 0) }
        if !changes.files.isEmpty {
            HStack(spacing: 6) {
                Text("\(changes.files.count) files changed")
                if added > 0 { Text("+\(added)").foregroundStyle(.green) }
                if removed > 0 { Text("−\(removed)").foregroundStyle(.red) }
            }
            .font(.callout.monospacedDigit())
        }
        if changes.commits > 0 {
            Text("Includes \(Int(changes.commits)) commits").font(.callout).foregroundStyle(.secondary)
        }
        if let branch = changes.takenOn {
            Label("Taken on \(branch): the difference between the branches is included", systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

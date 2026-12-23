import OttoCore
import SwiftUI

/// The checkpoints in the toolbar's menu. Picking one shows what changed since; restoring is a button there.
struct CheckpointItems: View {
    let model: RepoModel

    var body: some View {
        let own = model.checkpoints.filter { !$0.automatic }
        let automatic = model.checkpoints.filter(\.automatic)
        if !model.checkpoints.isEmpty { Divider() }
        ForEach(own, id: \.id) { cp in
            // The name has the time already.
            Button("Show Changes Since \(cp.isToday ? cp.label : "\(cp.label), \(cp.moment)")") { model.history = .checkpoint(cp.id) }
        }
        if !automatic.isEmpty {
            Menu("Automatic Checkpoints") { // Otto's own, before a discard and the like
                Section("Show changes since") {
                    ForEach(automatic, id: \.id) { cp in
                        Button("\(cp.label), \(cp.moment)") { model.history = .checkpoint(cp.id) }
                    }
                }
            }
        }
    }
}

extension Checkpoint {
    var date: Date { Date(timeIntervalSince1970: TimeInterval(time)) }
    var isToday: Bool { Calendar.current.isDateInToday(date) }
    /// "19:44" today, else with the day. For menus: they aren't redrawn as time passes, "1 second ago" would stay.
    var moment: String { date.formatted(date: isToday ? .omitted : .abbreviated, time: .shortened) }
}

/// Above the files changed since a checkpoint: how much that is, and the way back to it.
struct CheckpointHeader: View {
    let model: RepoModel
    let checkpoint: Checkpoint
    @State private var restoring = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Changes since \(checkpoint.label)").font(.headline).textSelection(.enabled)
                Text("What you or an agent changed in the files after this checkpoint, committed or not.")
                    .font(.callout).foregroundStyle(.secondary)
                TimelineView(.everyMinute) { _ in
                    Text(checkpoint.date.formatted(.relative(presentation: .named))).font(.callout).foregroundStyle(.secondary)
                }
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

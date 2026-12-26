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
        if !model.checkpoints.isEmpty {
            Divider()
            Button("Manage Checkpoints…") { model.managingCheckpoints = true }
        }
    }
}

/// All checkpoints, to delete some of them.
struct CheckpointsSheet: View {
    let model: RepoModel
    @Environment(\.dismiss) private var dismiss
    @State private var picked: Set<String> = []

    var body: some View {
        let own = model.checkpoints.filter { !$0.automatic }
        let automatic = model.checkpoints.filter(\.automatic)
        let old = model.checkpoints.filter { $0.date < Date().addingTimeInterval(-7 * 24 * 60 * 60) }
        VStack(alignment: .leading, spacing: 12) {
            Text("Checkpoints").font(.headline)
            List(selection: $picked) {
                if !own.isEmpty { Section("Yours") { rows(own) } }
                if !automatic.isEmpty { Section("Taken by Otto") { rows(automatic) } }
            }
            .onDeleteCommand(perform: delete)
            .overlay { if model.checkpoints.isEmpty { Text("No checkpoints").foregroundStyle(.secondary) } }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            Text("Yours stay until you delete them. The ones Otto takes itself are deleted after 30 days. Your files are not affected, and ⌥⌘Z undoes it.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Select Older Than a Week") { picked = Set(old.map(\.id)) }.disabled(old.isEmpty)
                Spacer()
                Button("Delete", role: .destructive, action: delete).disabled(picked.isEmpty)
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 460, height: 420)
    }

    private func rows(_ checkpoints: [Checkpoint]) -> some View {
        ForEach(checkpoints, id: \.id) { cp in
            HStack {
                Text(cp.label).lineLimit(1)
                Spacer()
                Text(cp.moment).foregroundStyle(.secondary).monospacedDigit()
            }
            .readableWhenChosen()
        }
    }

    private func delete() {
        // Not those that went meanwhile.
        let ids = model.checkpoints.map(\.id).filter(picked.contains)
        picked = []
        if !ids.isEmpty { model.perform { try $0.deleteCheckpoints(ids: ids) } }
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
    /// Beside the files, not above them: low, so that all of it scrolls.
    let wide: Bool
    /// The new files as they were when asked: only those the question names are deleted.
    @State private var restoring: [String]?

    var body: some View {
        if wide {
            ScrollViewReader { scroll in
                ScrollView { content }
                    .onChange(of: model.summaries[checkpoint.id]?.result == nil) { _, none in
                        if !none { scroll.scrollTo("summary", anchor: .top) }
                    }
            }
        } else {
            content
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Changes since \(checkpoint.label)").font(.headline).textSelection(.enabled)
                if model.summaries[checkpoint.id]?.result == nil { // the summary needs the room
                    Text("What you or an agent changed in the files after this checkpoint, committed or not.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                TimelineView(.everyMinute) { _ in
                    Text(checkpoint.date.formatted(.relative(presentation: .named))).font(.callout).foregroundStyle(.secondary)
                }
                if let changes = model.comparison { summary(changes) }
            }
            HStack {
                Button("Restore…") { restoring = model.comparison?.untracked ?? [] }
                    .help("Bring the files back to this checkpoint")
                    .disabled(model.comparison?.files.isEmpty ?? true)
                Button("Delete") { model.perform { [id = checkpoint.id] in try $0.deleteCheckpoints(ids: [id]) } }
                    .help("Delete this checkpoint; the files stay as they are (⌥⌘Z undoes it)")
                Button("Done") { model.history = .uncommitted }
                    .help("Back to the uncommitted changes (⌘1)")
            }
            if let session = model.summaries[checkpoint.id] {
                SummaryBox(model: model, checkpoint: checkpoint.id, session: session, scrolls: !wide).id("summary")
            } else {
                Button("Summarize with AI", systemImage: "text.quote") { model.summarize() }
                    .disabled(model.aiBlocker != nil || model.comparison?.files.isEmpty != false)
                    .help(model.aiBlocker ?? String(localized: "Have an agent tell what changed since this checkpoint"))
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .confirmationDialog("Restore the files to \(checkpoint.label)?", isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } }),
                            presenting: restoring) { new in
            if new.isEmpty {
                Button("Restore", role: .destructive) { restore() }
            } else {
                Button("Restore and Keep New Files") { restore() }
                Button("Restore and Delete \(new.count) New Files", role: .destructive) { restore(delete: new) }
            }
        } message: { new in
            if new.isEmpty {
                Text("The files go back to what they were then. Commits and staged changes are kept. ⌥⌘Z undoes it.")
            } else {
                Text("The files go back to what they were then. Commits and staged changes are kept. ⌥⌘Z undoes it.\n\nAdded since, and not in git yet:\n\(names(new))")
            }
        }
    }

    private func restore(delete: [String] = []) {
        model.perform { [id = checkpoint.id] in try $0.restoreCheckpoint(id: id, delete: delete) }
    }

    /// One per line, the first few.
    private func names(_ files: [String]) -> String {
        let shown = files.count > 8 ? 7 : files.count
        let more = files.count > shown ? [String(localized: "and \(files.count - shown) more")] : []
        return (files.prefix(shown) + more).joined(separator: "\n")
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

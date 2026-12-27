import OttoCore
import SwiftUI

/// The commits an agent proposed for the uncommitted changes, as the user leaves them.
struct SplitDraft {
    struct Commit: Identifiable, Equatable {
        let id = UUID()
        var summary = ""
        var details = ""
        /// Ids of its pieces, in the order of the diff.
        var pieces: [UInt32] = []

        var message: String {
            let (s, d) = (summary.trimmingCharacters(in: .whitespacesAndNewlines), details.trimmingCharacters(in: .whitespacesAndNewlines))
            return d.isEmpty ? s : "\(s)\n\n\(d)"
        }
        var isReady: Bool { !pieces.isEmpty && !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    let plan: SplitPlan
    /// Oldest first.
    private(set) var commits: [Commit]

    init(_ plan: SplitPlan) {
        self.plan = plan
        commits = plan.commits.map { c in
            let (summary, details) = splitMessage(c.message)
            return Commit(summary: summary, details: details, pieces: c.pieces)
        }
    }

    /// What stays uncommitted.
    var left: [UInt32] {
        let taken = Set(commits.flatMap(\.pieces))
        return plan.pieces.map(\.id).filter { !taken.contains($0) }
    }
    var isReady: Bool { !commits.isEmpty && commits.allSatisfy(\.isReady) }
    /// The plan to carry out.
    var edited: SplitPlan {
        var plan = plan
        plan.commits = commits.map { SplitCommit(message: $0.message, pieces: $0.pieces) }
        return plan
    }

    func piece(_ id: UInt32) -> SplitPiece? { plan.pieces.first { $0.id == id } }
    func commit(_ id: UUID) -> Commit? { commits.first { $0.id == id } }

    mutating func write(_ id: UUID, summary: String? = nil, details: String? = nil) {
        guard let i = commits.firstIndex(where: { $0.id == id }) else { return }
        if let summary { commits[i].summary = summary }
        if let details { commits[i].details = details }
    }

    /// Puts pieces into a commit, or into none with nil. A commit left without changes stays, with its message.
    mutating func move(_ pieces: Set<UInt32>, to commit: UUID?) {
        for i in commits.indices {
            if commits[i].id == commit {
                commits[i].pieces = pieces.union(commits[i].pieces).sorted()
            } else {
                commits[i].pieces.removeAll(where: pieces.contains)
            }
        }
    }

    /// A new last commit with these pieces.
    mutating func moveToNew(_ pieces: Set<UInt32>) -> UUID {
        let new = Commit()
        commits.append(new)
        move(pieces, to: new.id)
        return new.id
    }

    /// Up (-1) or down (1) in the series.
    mutating func shift(_ id: UUID, by step: Int) {
        guard let i = commits.firstIndex(where: { $0.id == id }), commits.indices.contains(i + step) else { return }
        commits.swapAt(i, i + step)
    }

    /// Its changes go into the commit before it, which keeps its message.
    mutating func mergeUp(_ id: UUID) {
        guard let i = commits.firstIndex(where: { $0.id == id }), i > 0 else { return }
        commits[i - 1].pieces = (commits[i - 1].pieces + commits[i].pieces).sorted()
        commits.remove(at: i)
    }

    /// Its changes stay uncommitted.
    mutating func drop(_ id: UUID) { commits.removeAll { $0.id == id } }
}

/// An agent sorts the uncommitted changes into commits; the user looks through them, changes what they like
/// and confirms. Nothing is staged or committed before that.
struct SplitSheet: View {
    let model: RepoModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft: SplitDraft?
    @State private var problem: String?
    @State private var stop = StopSignal()
    @State private var asking = false
    @State private var committing = false
    @State private var stopping = false
    /// How it ended, when not every commit was made.
    @State private var outcome: (made: Int, of: Int, why: String)?
    @State private var picked: Set<Pick> = []
    @State private var steps = DiffSteps()

    private enum Pick: Hashable { case commit(UUID), piece(UInt32) }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let outcome {
                    ContentUnavailableView {
                        Label("\(outcome.made) of \(outcome.of) commits were made", systemImage: "exclamationmark.triangle")
                    } description: {
                        VStack(spacing: 6) {
                            Text("The other changes are still uncommitted. ⌥⌘Z takes the commits back.")
                            ScrollView { Text(outcome.why).textSelection(.enabled) }.frame(maxHeight: 200)
                        }
                    }
                } else if let draft {
                    HStack(spacing: 0) {
                        list(draft).frame(width: 340)
                        Divider()
                        detail(draft).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .disabled(committing)
                } else if asking {
                    ProgressView("\(model.preferredAgent?.name ?? "AI") is sorting the changes…")
                } else {
                    ContentUnavailableView {
                        Label("The changes were not sorted", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(problem ?? "").textSelection(.enabled)
                    } actions: {
                        Button("Try Again") { ask() }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            if draft != nil, let problem, outcome == nil {
                HStack(alignment: .firstTextBaseline) {
                    ScrollView {
                        Label(problem, systemImage: "exclamationmark.triangle").textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 100)
                    .fixedSize(horizontal: false, vertical: true)
                    if !committing { Button("Sort Again") { ask() }.help("Discards this proposal and asks for a new one") }
                }
                .padding(.horizontal, 20).padding(.top, 12)
            }
            buttons.padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(minWidth: 820, idealWidth: 1000, minHeight: 480, idealHeight: 640)
        .interactiveDismissDisabled(committing || draft != nil)
        .task { if draft == nil, !asking { ask() } }
        .onDisappear { stop.stop() }
    }

    // MARK: The list

    private func list(_ draft: SplitDraft) -> some View {
        List(selection: $picked) {
            ForEach(Array(draft.commits.enumerated()), id: \.element.id) { n, commit in
                Section {
                    header(commit, n + 1).tag(Pick.commit(commit.id)).contextMenu { menu(for: commit, n, of: draft.commits.count) }
                    ForEach(commit.pieces, id: \.self) { row($0, draft) }
                }
            }
            if !draft.left.isEmpty {
                Section("Stay Uncommitted") { ForEach(draft.left, id: \.self) { row($0, draft) } }
            }
            if !draft.plan.withheld.isEmpty {
                Section("Kept from AI, stay uncommitted") {
                    ForEach(draft.plan.withheld, id: \.self) { Text(verbatim: $0).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).selectionDisabled() }
                }
            }
        }
        .scrollContentBackground(.hidden)
    }

    private func header(_ commit: SplitDraft.Commit, _ number: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(number)").foregroundStyle(.secondary).monospacedDigit()
            if commit.summary.isEmpty { Text("No message yet").foregroundStyle(.secondary) } else { Text(verbatim: commit.summary).lineLimit(2) }
            Spacer(minLength: 0)
            if !commit.isReady {
                let why = commit.pieces.isEmpty ? String(localized: "Has no changes: move some here, or remove it") : String(localized: "Needs a message")
                Image(systemName: "exclamationmark.circle").foregroundStyle(.orange).help(why).accessibilityLabel(why)
            }
        }
        .fontWeight(.semibold)
    }

    @ViewBuilder private func row(_ id: UInt32, _ draft: SplitDraft) -> some View {
        if let piece = draft.piece(id) {
            HStack(spacing: 6) {
                FileRow(path: piece.path, oldPath: piece.oldPath, kind: piece.kind, added: piece.added, removed: piece.removed)
                if piece.partial { Text(verbatim: Self.place(piece)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).help("Only this part of the file") }
            }
            .padding(.leading, 14)
            .tag(Pick.piece(id))
            .contextMenu {
                // On a picked row the menu is for the whole selection, else for this row only.
                let all = picked.contains(.piece(id)) ? pickedPieces : [id]
                ForEach(Array(draft.commits.enumerated()), id: \.element.id) { n, commit in
                    Button(commit.summary.isEmpty ? String(localized: "Move to Commit \(n + 1)") : String(localized: "Move to \(n + 1): \(commit.summary)")) { self.draft?.move(all, to: commit.id) }
                        .disabled(all.isSubset(of: commit.pieces))
                }
                Divider()
                Button("Move to a New Commit") {
                    if let new = self.draft?.moveToNew(all) { picked = [.commit(new)] }
                }
                Button("Leave Uncommitted") { self.draft?.move(all, to: nil) }.disabled(all.isSubset(of: draft.left))
            }
        }
    }

    @ViewBuilder private func menu(for commit: SplitDraft.Commit, _ n: Int, of count: Int) -> some View {
        Button("Move Up") { draft?.shift(commit.id, by: -1) }.disabled(n == 0)
        Button("Move Down") { draft?.shift(commit.id, by: 1) }.disabled(n == count - 1)
        Divider()
        Button("Merge into the Commit Before") { draft?.mergeUp(commit.id) }.disabled(n == 0)
        Button(commit.pieces.isEmpty ? "Remove" : "Leave Its Changes Uncommitted") { draft?.drop(commit.id) }
    }

    private var pickedPieces: Set<UInt32> {
        Set(picked.compactMap { if case let .piece(id) = $0 { id } else { nil } })
    }

    /// The lines a part of a file is at, as in the diff's own heading.
    static func place(_ piece: SplitPiece) -> String {
        let lines = piece.diff.hunks.flatMap(\.lines).filter { $0.kind != .context }.compactMap { $0.newLine ?? $0.oldLine }
        guard let first = lines.min(), let last = lines.max() else { return "" }
        return first == last ? ":\(first)" : ":\(first)–\(last)"
    }

    // MARK: What is picked

    @ViewBuilder private func detail(_ draft: SplitDraft) -> some View {
        if picked.count == 1, case let .piece(id)? = picked.first, let piece = draft.piece(id) {
            DiffView(diff: piece.diff, path: piece.path, row: nil, id: "split \(id)", steps: steps, onHunk: { _, _, _ in }, step: { _ = steps.go($0) })
        } else if picked.count == 1, case let .commit(id)? = picked.first, let commit = draft.commit(id) {
            Form {
                TextField("Summary", text: Binding(get: { commit.summary }, set: { self.draft?.write(id, summary: $0) }))
                VStack(alignment: .leading) {
                    Text("Description")
                    TextEditor(text: Binding(get: { commit.details }, set: { self.draft?.write(id, details: $0) }))
                        .font(.body).frame(minHeight: 160).accessibilityLabel("Description")
                }
                Section {
                    HStack {
                        let n = draft.commits.firstIndex { $0.id == id } ?? 0
                        Button("Move Up", systemImage: "arrow.up") { self.draft?.shift(id, by: -1) }.disabled(n == 0).labelStyle(.iconOnly).help("Move Up")
                        Button("Move Down", systemImage: "arrow.down") { self.draft?.shift(id, by: 1) }.disabled(n == draft.commits.count - 1).labelStyle(.iconOnly).help("Move Down")
                        Button("Merge into the Commit Before") { self.draft?.mergeUp(id) }.disabled(n == 0)
                    }
                } footer: {
                    Text("To move a change to another commit, right-click it in the list.").foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .id(id) // another commit's text is another field
        } else {
            ContentUnavailableView("Select a commit or a change", systemImage: "square.stack.3d.up", description: Text("Right-click a change to move it to another commit."))
        }
    }

    // MARK: Buttons and work

    private var buttons: some View {
        HStack {
            if committing {
                ProgressView().controlSize(.small)
                Text(stopping ? "Stopping…" : "Committing…").foregroundStyle(.secondary)
            }
            Spacer()
            if outcome != nil {
                Button("Done") { dismiss() }.buttonStyle(.ottoProminent).keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel") {
                    guard committing else { return dismiss() }
                    stopping = true
                    stop.stop()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(stopping)
                let count = draft?.commits.count ?? 0
                // As wide before the proposal is there: growing then, it would slip under a click meant for Cancel.
                Button { commit() } label: {
                    Text(count == 0 ? String(localized: "Commit") : String(localized: "Make \(count) Commits")).frame(minWidth: 120)
                }
                    .buttonStyle(.ottoProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(draft?.isReady != true || committing)
                    .help("⌘↩")
            }
        }
    }

    private func ask() {
        guard let repo = model.repo else { return }
        if let why = model.aiBlocker { problem = why; return }
        guard let agent = model.preferredAgent else { return }
        let stop = StopSignal()
        (self.stop, asking, draft, problem, picked) = (stop, true, nil, nil, [])
        Task.detached {
            let result = Result { try repo.suggestSplit(agent: agent.ready(), stop: stop) }
            await MainActor.run {
                guard !stop.stopped() else { return }
                asking = false
                switch result {
                case let .success(plan):
                    let new = SplitDraft(plan)
                    draft = new
                    picked = new.commits.first.map { [Pick.commit($0.id)] } ?? []
                case let .failure(e): problem = e.message
                }
            }
        }
    }

    private func commit() {
        guard let repo = model.repo, let draft, draft.isReady, !committing else { return }
        let (stop, plan) = (StopSignal(), draft.edited)
        (self.stop, committing, stopping, problem) = (stop, true, false, nil)
        Task.detached {
            let result = Result { try repo.commitSplit(plan: plan, stop: stop) }
            let label = repo.undoLabel()
            await MainActor.run {
                (committing, stopping) = (false, false)
                switch result {
                case let .success(done):
                    if model.repo === repo { model.wrote(undo: label) }
                    if let why = done.problem {
                        outcome = (Int(done.made), plan.commits.count, Self.text(why))
                    } else {
                        model.announce(label)
                        dismiss()
                    }
                case let .failure(e): problem = e.message
                }
                model.refresh()
            }
        }
    }

    static func text(_ problem: SplitProblem) -> String {
        switch problem {
        case let .refused(msg): msg
        case .hookChanged: String(localized: "A hook of this repository changed the files while the last of them was committed, so the rest no longer fits. Look at what is left and sort it again.")
        case .stopped: String(localized: "You stopped it.")
        }
    }
}

extension RepoModel {
    var canSplit: Bool { repo != nil && !rows.isEmpty && operation == nil && aiBlocker == nil }
}

import OttoCore
import SwiftUI

/// Commits to tidy up, oldest or newest first.
struct TidyRequest: Identifiable {
    let id = UUID()
    let commits: [String]
}

/// An agent's proposal for a run of commits, as the user leaves it.
struct TidyDraft {
    struct Group: Identifiable, Equatable {
        let id = UUID()
        var summary: String
        var details: String
        /// Oldest first.
        var commits: [TidyCommit]

        var message: String {
            let (s, d) = (summary.trimmingCharacters(in: .whitespacesAndNewlines), details.trimmingCharacters(in: .whitespacesAndNewlines))
            return d.isEmpty ? s : "\(s)\n\n\(d)"
        }
        /// Something other than the one commit it was.
        var isChanged: Bool {
            guard commits.count == 1 else { return true }
            let (s, d) = splitMessage(commits[0].message)
            return message != (d.isEmpty ? s : "\(s)\n\n\(d)")
        }
    }

    let plan: TidyPlan
    /// Oldest first, like the plan's.
    private(set) var groups: [Group]

    init(_ plan: TidyPlan) {
        self.plan = plan
        let known = Dictionary(plan.commits.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        groups = plan.groups.map { g in
            let (summary, details) = splitMessage(g.message)
            return Group(summary: summary, details: details, commits: g.commits.compactMap { known[$0] })
        }
    }

    var isReady: Bool { groups.contains(where: \.isChanged) && groups.allSatisfy { !$0.message.isEmpty } }

    /// The plan to carry out. A message nobody touched goes back as it was, to the byte.
    var edited: TidyPlan {
        var plan = plan
        plan.groups = groups.map { TidyGroup(message: $0.isChanged ? $0.message : $0.commits[0].message, commits: $0.commits.map(\.id)) }
        return plan
    }

    /// Commits on a remote that would be replaced: every one from the first change on is written again.
    var rewritesPushed: Bool {
        guard let first = groups.firstIndex(where: \.isChanged) else { return false }
        return groups[first...].flatMap(\.commits).contains(where: \.pushed)
    }

    mutating func write(_ id: UUID, summary: String? = nil, details: String? = nil) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        if let summary { groups[i].summary = summary }
        if let details { groups[i].details = details }
    }

    /// Joins a group with the one before it, which keeps its message.
    mutating func joinUp(_ id: UUID) {
        guard let i = groups.firstIndex(where: { $0.id == id }), i > 0 else { return }
        groups[i - 1].commits += groups[i].commits
        groups.remove(at: i)
    }

    /// Ends a group before this commit. The new one starts with the message of its last commit.
    mutating func split(before commit: String) {
        guard let g = groups.firstIndex(where: { $0.commits.contains { $0.id == commit } }),
              let i = groups[g].commits.firstIndex(where: { $0.id == commit }), i > 0 else { return }
        let rest = Array(groups[g].commits[i...])
        let (summary, details) = splitMessage(rest[rest.count - 1].message)
        groups[g].commits.removeSubrange(i...)
        groups.insert(Group(summary: summary, details: details, commits: rest), at: g + 1)
    }
}

/// Shows what an agent would make of a run of commits: each new commit with the old ones it comes from.
/// Nothing changes before the user confirms.
struct TidySheet: View {
    let model: RepoModel
    let request: TidyRequest
    @Environment(\.dismiss) private var dismiss
    @State private var draft: TidyDraft?
    @State private var problem: String?
    @State private var stop = StopSignal()
    @State private var asking = false
    @State private var working = false
    @State private var mode = TidyMode.join
    /// The commits asked about; without the pushed ones when the user leaves those out.
    @State private var ids: [String] = []
    @State private var confirming = false

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let draft {
                    form(draft).disabled(working)
                } else if asking {
                    ProgressView("\(model.preferredAgent?.name ?? "AI") is reading the commits…")
                } else {
                    ContentUnavailableView {
                        Label("No proposal", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(problem ?? "").textSelection(.enabled)
                    } actions: {
                        Button("Try Again") { ask() }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            if draft != nil, let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .textSelection(.enabled).lineLimit(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.top, 12)
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
                Button("Tidy Up") { if draft?.rewritesPushed == true { confirming = true } else { apply(pushing: false) } }
                    .buttonStyle(.ottoProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(draft?.isReady != true || working)
                    .help("⌘↩")
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(width: 600, height: 620)
        .interactiveDismissDisabled(working || draft != nil)
        .task {
            guard ids.isEmpty else { return }
            ids = request.commits
            ask()
        }
        .onDisappear { stop.stop() }
        .confirmationDialog("Rewrite commits that are already on the remote?", isPresented: $confirming) {
            Button("Tidy Up and Force Push", role: .destructive) { apply(pushing: true) }
            Button("Tidy Up Only", role: .destructive) { apply(pushing: false) }
        } message: {
            if let branch = draft?.plan.sharedBranch {
                Text("\(branch) is a branch people usually share. Whoever has the old commits gets into trouble with their next pull. The force push goes through only if nobody pushed since your last fetch, and ⌥⌘Z can’t undo it.")
            } else {
                Text("Whoever has the old commits gets into trouble with their next pull. The force push goes through only if nobody pushed since your last fetch, and ⌥⌘Z can’t undo it.")
            }
        }
    }

    private func form(_ draft: TidyDraft) -> some View {
        Form {
            Section {
                Picker("Result", selection: Binding(get: { mode }, set: { mode = $0; ask() })) {
                    Text("Join what belongs together").tag(TidyMode.join)
                    Text("Keep all, reword the last one").tag(TidyMode.messageOnly)
                }
                let pushed = draft.plan.commits.filter(\.pushed).count
                if pushed > 0 {
                    LabeledContent {
                        // Two are needed to join any; one message can always be reworded.
                        if draft.plan.commits.count - pushed >= (mode == .join ? 2 : 1) {
                            Button("Leave Them Out") {
                                ids = draft.plan.commits.filter { !$0.pushed }.map(\.id)
                                ask()
                            }
                        }
                    } label: {
                        Label("\(pushed) of these commits are already on the remote", systemImage: "exclamationmark.triangle")
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Your files and uncommitted changes stay as they are. ⌥⌘Z brings the old commits back.")
                    if !draft.plan.withheld.isEmpty {
                        Text("Not shown to the agent: \(draft.plan.withheld.formatted(.list(type: .and)))").lineLimit(3)
                    }
                }
                .foregroundStyle(.secondary)
            }
            // Oldest first, as the work went on.
            ForEach(Array(draft.groups.enumerated()), id: \.element.id) { n, group in
                Section {
                    TextField("Summary", text: Binding(get: { group.summary }, set: { self.draft?.write(group.id, summary: $0) }))
                    TextField("Description", text: Binding(get: { group.details }, set: { self.draft?.write(group.id, details: $0) }), axis: .vertical)
                        .lineLimit(1...8)
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(group.commits.enumerated()), id: \.element.id) { i, commit in row(commit, first: i == 0) }
                    }
                } header: {
                    HStack {
                        Text("Commit \(n + 1)")
                        Spacer()
                        if n > 0 { Button("Join with the One Above") { self.draft?.joinUp(group.id) }.controlSize(.small) }
                    }
                } footer: {
                    if !group.isChanged { Text("Stays as it is").foregroundStyle(.secondary) }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func row(_ commit: TidyCommit, first: Bool) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: String(commit.id.prefix(7))).font(.callout.monospaced()).foregroundStyle(.secondary)
            Text(verbatim: splitMessage(commit.message).0).lineLimit(1).help(commit.message)
            if commit.pushed { Image(systemName: "cloud").foregroundStyle(.secondary).help("Already on the remote").accessibilityLabel("Already on the remote") }
            Spacer(minLength: 4)
            if !first {
                Button("Split Here", systemImage: "scissors") { draft?.split(before: commit.id) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Start a new commit here")
            }
        }
    }

    private func ask() {
        guard let repo = model.repo else { return }
        stop.stop() // an answer still on its way is for another question
        if let why = model.aiBlocker { problem = why; return }
        guard let agent = model.preferredAgent else { return }
        let (stop, ids, mode) = (StopSignal(), ids, mode)
        (self.stop, asking, draft, problem) = (stop, true, nil, nil)
        Task.detached {
            let result = Result { try repo.suggestTidy(ids: ids, mode: mode, agent: agent.ready(), stop: stop) }
            await MainActor.run {
                guard !stop.stopped() else { return }
                asking = false
                switch result {
                case let .success(plan): draft = TidyDraft(plan)
                case let .failure(e): problem = e.message
                }
            }
        }
    }

    private func apply(pushing: Bool) {
        guard let repo = model.repo, let draft, draft.isReady, !working else { return }
        let (plan, pushedToo) = (draft.edited, draft.rewritesPushed)
        (working, problem) = (true, nil)
        Task.detached {
            let result = Result { try repo.applyTidy(plan: plan, pushedToo: pushedToo) }
            let label = repo.undoLabel()
            await MainActor.run {
                working = false
                switch result {
                case .success:
                    if model.repo === repo {
                        model.wrote(undo: label)
                        if pushing { model.sync("Pushing…", done: "Pushed") { try $0.push(force: true) } } else { model.announce(label) }
                    }
                    dismiss()
                case let .failure(e): problem = e.message
                }
                model.refresh()
            }
        }
    }
}

/// Above the history when commits near its top look like one fix in several tries.
struct TidyStrip: View {
    static let height: CGFloat = 30
    let model: RepoModel

    var body: some View {
        if let hint = model.offeredTidy {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(.secondary)
                Text("\(hint.ids.count) commits look like one").lineLimit(1).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Tidy Up…") { model.tidying = TidyRequest(commits: hint.ids) }.fixedSize()
                Button("Dismiss") { model.dismissTidy() }.fixedSize().help("Don't suggest it for these commits again")
            }
            .buttonStyle(.link)
            .font(.callout)
            .padding(.horizontal, 12)
            .frame(height: Self.height)
            Divider()
        }
    }
}

extension RepoModel {
    private static let dismissedKey = "tidyDismissed"

    /// The hint, where it fits: over the checked-out branch's own history, with an agent to ask.
    var offeredTidy: TidyHint? {
        guard results == nil, viewed == nil, operation == nil, aiBlocker == nil else { return nil }
        return tidyHint
    }

    /// Asks before the sheet opens whether there is an agent: a menu item that does nothing says nothing.
    func tidy(_ ids: [String]) {
        if let why = aiBlocker { alert = why } else { tidying = TidyRequest(commits: ids) }
    }

    /// Takes a hint from the core, unless the user didn't want to hear of these commits.
    func offer(_ hint: TidyHint?) {
        let dismissed = UserDefaults.standard.stringArray(forKey: Self.dismissedKey) ?? []
        tidyHint = hint.flatMap { dismissed.contains($0.key) ? nil : $0 }
    }

    func dismissTidy() {
        guard let hint = tidyHint else { return }
        let dismissed = (UserDefaults.standard.stringArray(forKey: Self.dismissedKey) ?? []) + [hint.key]
        UserDefaults.standard.set(Array(dismissed.suffix(200)), forKey: Self.dismissedKey)
        tidyHint = nil
    }
}

import OttoCore
import SwiftUI

/// Where a pull request goes and what is in it. Nothing leaves the Mac before its button is clicked.
struct PullRequestSheet: View {
    let model: RepoModel
    @Environment(\.dismiss) private var dismiss
    @State private var setup: PullRequestSetup?
    /// Why there can be none, instead of the form.
    @State private var blocked: String?
    @State private var problem: String?
    @State private var working = false
    @State private var newBranch = false
    @State private var name = ""
    @State private var base = ""
    @State private var title = ""
    @State private var text = ""
    @State private var picked: Set<String> = []
    /// Kept suggestions, as they were when the sheet opened.
    @State private var kept: [ReviewItem] = []
    @State private var agent = ""
    /// What the sheet was opened for: the window may go elsewhere once the branch changes.
    @State private var source = HistorySelection.uncommitted
    @State private var opened: PullRequest?
    @State private var finished = false

    private var branchName: String { name.trimmingCharacters(in: .whitespaces).isEmpty ? Self.slug(title) : name.trimmingCharacters(in: .whitespaces) }
    /// Pushing to the branch updates the pull request it has.
    private var existing: PullRequest? { newBranch ? nil : setup?.existing }
    private var files: [String] { Set(model.rows.map(\.path)).sorted() }
    private var chosen: [String] { files.filter(picked.contains) }

    var body: some View {
        Group {
            if finished, let opened {
                done(opened)
            } else if let blocked {
                ContentUnavailableView("Can't open a pull request", systemImage: "exclamationmark.triangle", description: Text(blocked))
            } else if let setup {
                form(setup)
            } else {
                ProgressView("Asking GitHub…")
            }
        }
        .frame(width: 540, height: 620)
        .interactiveDismissDisabled(working)
        .toolbar {
            if finished || blocked != nil {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            } else {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(working) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(opened != nil ? "Post Suggestions" : existing != nil ? "Update Pull Request" : "Open Pull Request") { submit() }
                        .disabled(!ready)
                }
            }
        }
        .task { start() }
    }

    private var ready: Bool {
        guard setup != nil, !working else { return false }
        if opened != nil { return true }
        let titled = !title.trimmingCharacters(in: .whitespaces).isEmpty
        return titled && (newBranch ? !branchName.isEmpty : setup?.branch != nil && (existing != nil || setup?.branch != base))
    }

    private func form(_ setup: PullRequestSetup) -> some View {
        Form {
            Section {
                Picker("From", selection: $newBranch) {
                    if let branch = setup.branch { Text("Current branch: \(branch)").tag(false) }
                    Text("New branch").tag(true)
                }
                .pickerStyle(.radioGroup)
                if newBranch { TextField("Branch name", text: $name, prompt: Text(verbatim: Self.slug(title))) }
                if let existing {
                    LabeledContent("Into", value: existing.base)
                } else {
                    Picker("Into", selection: $base) {
                        ForEach(bases(setup), id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                }
            } header: {
                Text(verbatim: setup.repository)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if let existing {
                        Text("Pull request #\(String(existing.number)) is already open for this branch and gets the changes.")
                    } else if newBranch {
                        if case .branch = source {
                            Text("Starts at the last commit of the current branch. You are on the new branch afterwards.")
                        } else {
                            Text("Starts from \(base) on GitHub. You are on the new branch afterwards, with your uncommitted changes.")
                        }
                    } else if setup.branch == base {
                        Text("A pull request needs two branches: choose a new branch, or another one to merge into.")
                    } else {
                        Text("Contains every commit the branch has and \(base) doesn't.")
                    }
                }
                .foregroundStyle(.secondary)
            }
            Section {
                TextField("Title", text: $title)
                if existing == nil {
                    VStack(alignment: .leading) {
                        Text("Description")
                        TextEditor(text: $text).font(.body).frame(minHeight: 90).accessibilityLabel("Description")
                    }
                }
            } footer: {
                if !chosen.isEmpty { Text("The title is also the message of the commit.").foregroundStyle(.secondary) }
            }
            if !files.isEmpty {
                Section {
                    ForEach(files, id: \.self) { file in
                        Toggle(isOn: Binding(get: { picked.contains(file) }, set: { if $0 { picked.insert(file) } else { picked.remove(file) } })) {
                            Text(verbatim: file).lineLimit(1).truncationMode(.middle)
                        }
                        .toggleStyle(.checkbox)
                    }
                } header: {
                    Text("Commit \(chosen.count) Files")
                } footer: {
                    Text("Whole files, as they are now. Files kept from AI start unchecked: they may be private.").foregroundStyle(.secondary)
                }
            }
            Section {
                Text(kept.isEmpty ? String(localized: "No suggestions are posted: you kept none.")
                                  : String(localized: "\(kept.count) kept suggestions are posted as comments."))
            } footer: {
                if !kept.isEmpty {
                    Text("They come from your GitHub account, each headed “Otto Agent”.").foregroundStyle(.secondary)
                }
            }
            if let problem {
                Section { Label(problem, systemImage: "exclamationmark.triangle").textSelection(.enabled) }
            }
            if working { HStack { ProgressView().controlSize(.small); Text("Pushing and opening…") } }
        }
        .formStyle(.grouped)
        .disabled(working)
    }

    private func done(_ pr: PullRequest) -> some View {
        ContentUnavailableView {
            Label("Pull request #\(String(pr.number)) is open", systemImage: "checkmark.circle")
        } description: {
            VStack(spacing: 6) {
                if !kept.isEmpty { Text("\(kept.count) suggestions posted as Otto Agent.") }
                if let problem { Text(problem) }
            }
        } actions: {
            if let url = URL(string: pr.url), url.scheme == "https" {
                Link("View on GitHub", destination: url).buttonStyle(.ottoProminent)
            }
        }
    }

    private func bases(_ setup: PullRequestSetup) -> [String] {
        setup.bases.contains(setup.defaultBase) ? setup.bases : [setup.defaultBase] + setup.bases
    }

    private func start() {
        guard setup == nil, let repo = model.repo else { return }
        source = model.history
        let review = model.reviews[source]
        (kept, agent) = (review?.items.filter { $0.state == .kept } ?? [], review?.agent ?? "")
        switch source {
        case .commit: title = model.commit.map { splitMessage($0.message).0 } ?? ""
        case .uncommitted: (title, text) = model.drafts[model.path] ?? ("", "")
        default: title = model.log.first(where: \.isHead)?.summary ?? ""
        }
        // What is staged was chosen already; else everything. Only for a pull request of these changes.
        let staged = model.rows.filter(\.staged).map(\.path)
        let paths = source != .uncommitted ? [] : staged.isEmpty ? model.rows.map(\.path) : staged
        Task.detached {
            let result = Result { (try repo.pullRequestSetup(), Set(try repo.keptFromAgents(paths: paths))) }
            await MainActor.run {
                switch result {
                case let .success((setup, hidden)):
                    self.setup = setup
                    base = setup.defaultBase
                    newBranch = setup.branch == nil || setup.branch == setup.defaultBase
                    picked = Set(paths).subtracting(hidden)
                    if text.isEmpty { text = setup.template }
                case let .failure(e): blocked = e.message
                }
            }
        }
    }

    private func submit() {
        guard let repo = model.repo, setup != nil else { return }
        (working, problem) = (true, nil)
        var fromBase = true, pick: String?
        if newBranch {
            if case .branch = source { fromBase = false }
            if case let .commit(id) = source { pick = id }
        }
        let draft = PullRequestDraft(place: newBranch ? .newBranch(name: branchName, fromBase: fromBase) : .current,
                                     base: existing?.base ?? base, title: title, body: text, paths: chosen, pick: pick)
        let (already, comments, agent) = (opened, kept.map(\.comment), agent)
        Task.detached {
            let result = Result { try already ?? repo.openPullRequest(draft: draft) }
            let posted = Result { () throws -> UInt32 in
                let pr = try result.get()
                return comments.isEmpty ? 0 : try repo.postReview(pr: pr, comments: comments, agent: agent)
            }
            // After a failure the branch may be another one, and pushed already: ask again how things are.
            let failed = (try? posted.get()) == nil
            let now = failed ? try? repo.pullRequestSetup() : nil
            await MainActor.run {
                working = false
                opened = try? result.get()
                switch posted {
                case let .success(inText):
                    if inText > 0 { problem = String(localized: "\(Int(inText)) of them are in the review's text: their line is not part of the pull request.") }
                    finished = true
                    model.posted(kept.map(\.id), in: source)
                case let .failure(e):
                    problem = opened == nil ? e.message : String(localized: "The pull request is open, but the suggestions were not posted: \(e.message)")
                    if let now {
                        if newBranch, now.branch == branchName { newBranch = false }
                        setup = now
                    }
                }
                model.refresh()
            }
        }
    }

    /// "Fix the login (again)" → "fix-the-login-again".
    static func slug(_ title: String) -> String {
        let latin = title.applyingTransform(StringTransform("Any-Latin; Latin-ASCII"), reverse: false) ?? title
        let words = latin.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        return String(words.joined(separator: "-").prefix(50)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }
}

extension RepoModel {
    func posted(_ ids: [UUID], in history: HistorySelection) {
        for i in reviews[history]?.items.indices ?? 0..<0 where ids.contains(reviews[history]!.items[i].id) { reviews[history]!.items[i].state = .posted }
    }
}

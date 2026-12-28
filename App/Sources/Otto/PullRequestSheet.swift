import AppKit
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
    /// Comments are headed Otto Agent and the commit names it, or nothing says so.
    @AppStorage("signAsOttoAgent") private var signed = true
    /// Opened as a draft.
    @State private var unfinished = false
    @State private var stop = StopSignal()
    @State private var stopping = false
    /// An agent is writing title and description; what they were before it did.
    @State private var writing: StopSignal?
    @State private var replaced: (title: String, text: String)?
    /// The files as they were at the click: committing them takes them off the window's list meanwhile.
    @State private var submitted: [String]?
    @State private var opened: PullRequest?
    /// How it ended, instead of the form.
    @State private var end: End?
    @State private var closing: PullRequest?

    private enum End {
        /// `posted` is nil when the user stopped it before the suggestions.
        case open(PullRequest, posted: Int?)
        case closed(PullRequest)
        case page(branch: String, url: URL?)
        case stopped(remote: String, branch: String, head: String, created: Bool)
        case deleted(remote: String, branch: String)
    }

    private var branchName: String { name.trimmingCharacters(in: .whitespaces).isEmpty ? Self.slug(title) : name.trimmingCharacters(in: .whitespaces) }
    /// Pushing to the branch updates the pull request it has.
    private var existing: PullRequest? { newBranch ? nil : setup?.existing }
    /// The page in the browser has its own button for it, except that GitLab goes by the title.
    private var canBeDraft: Bool { existing == nil && (setup?.ready == true || setup?.forge == .gitLab) }
    private var files: [String] { submitted ?? Set(model.rows.map(\.path)).sorted() }
    private var chosen: [String] { files.filter(picked.contains) }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let end {
                    ended(end)
                } else if let blocked {
                    ContentUnavailableView("Can't open a pull request", systemImage: "exclamationmark.triangle", description: Text(blocked))
                } else if let setup {
                    form(setup)
                } else {
                    ProgressView("Looking at the remote…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            if let problem, end == nil {
                // Here and not in the form, where it could be out of sight.
                ViewThatFits(in: .vertical) {
                    why(problem)
                    ScrollView { why(problem) }
                }
                .frame(maxHeight: 120)
                .fixedSize(horizontal: false, vertical: true)
            }
            buttons.padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(width: 540, height: 600)
        .interactiveDismissDisabled(working)
        .task { start() }
        .onDisappear { writing?.stop() }
        .confirmationDialog("Close pull request #\(String(closing?.number ?? 0))?", isPresented: Binding(get: { closing != nil }, set: { if !$0 { closing = nil } }), presenting: closing) { pr in
            Button("Close Pull Request", role: .destructive) { close(pr, deleting: false) }
            if let setup, pr.branch != setup.defaultBase {
                Button("Close and Delete \(setup.remote)/\(pr.branch)", role: .destructive) { close(pr, deleting: true) }
            }
        } message: { _ in
            Text("It is not merged. It stays on the site as closed, with its comments. Your branch and commits here stay too.")
        }
    }

    private func why(_ problem: String) -> some View {
        Label(problem, systemImage: "exclamationmark.triangle")
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20).padding(.top, 12)
    }

    /// Always in sight, whatever the form above is scrolled to.
    private var buttons: some View {
        HStack {
            if working {
                ProgressView().controlSize(.small)
                Text(stopping ? "Stopping…" : "Working…").foregroundStyle(.secondary)
            }
            Spacer()
            if end != nil || blocked != nil {
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
            } else {
                Button("Cancel") {
                    guard working else { return dismiss() }
                    stopping = true
                    stop.stop()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(stopping)
                .help(working ? "Stop; what isn't pushed yet is undone" : "")
                Button(action) { submit() }
                    .buttonStyle(.ottoProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!ready)
            }
        }
    }

    private var action: LocalizedStringKey {
        if opened != nil { return "Post Suggestions" }
        if setup?.ready == false { return "Push and Open Page" }
        return existing != nil ? "Update Pull Request" : "Open Pull Request"
    }

    private var ready: Bool {
        guard setup != nil, !working, writing == nil else { return false }
        if opened != nil { return true }
        // An open pull request keeps its title: only a commit needs one.
        let titled = !title.trimmingCharacters(in: .whitespaces).isEmpty || (existing != nil && chosen.isEmpty)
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
                        Button("Close Pull Request…") { closing = existing }.controlSize(.small)
                    } else if newBranch {
                        if case .branch = source {
                            Text("Starts at the last commit of the current branch. You are on the new branch afterwards.")
                        } else {
                            Text("Starts from \(setup.remote)/\(base). You are on the new branch afterwards, with your uncommitted changes.")
                        }
                    } else if setup.branch == base {
                        Text("A pull request needs two branches: choose a new branch, or another one to merge into.")
                    } else {
                        Text("Contains every commit the branch has and \(base) doesn't.")
                    }
                }
                .foregroundStyle(.secondary)
            }
            if let hint = hint(setup) {
                Section { Label(hint, systemImage: "safari").fixedSize(horizontal: false, vertical: true) }
            }
            if existing != nil {
                if !chosen.isEmpty {
                    Section { TextField("Commit Message", text: $title) } footer: {
                        Text("The pull request keeps its title and description.").foregroundStyle(.secondary)
                    }
                }
            } else {
                texts
            }
            if canBeDraft {
                Section { Toggle("Open as Draft", isOn: $unfinished) } footer: {
                    Text("Nobody is asked for a review until you mark it as ready on the site.").foregroundStyle(.secondary)
                }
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
                if !kept.isEmpty, !setup.ready {
                    Text("Suggestions can't be posted this way. You can copy them after the push.")
                } else {
                    Text(kept.isEmpty ? String(localized: "No suggestions are posted: you kept none.")
                                      : String(localized: "\(kept.count) kept suggestions are posted as comments."))
                }
                Toggle("Sign as Otto Agent", isOn: $signed)
            } footer: {
                Text(signed ? "Comments come from your account, each headed “Otto Agent”, and the commit names it as co-author."
                            : "Everything is in your name only; nothing mentions Otto.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .disabled(working)
    }

    /// Title and description of a new pull request.
    private var texts: some View {
        Section {
            TextField("Title", text: $title).disabled(writing != nil)
            VStack(alignment: .leading) {
                Text("Description")
                TextEditor(text: $text).font(.body).frame(minHeight: 90).accessibilityLabel("Description").disabled(writing != nil)
            }
            HStack {
                if let writing {
                    ProgressView().controlSize(.small)
                    Text("Writing…").foregroundStyle(.secondary)
                    Button("Stop") { writing.stop(); self.writing = nil }
                } else {
                    Button("Write with AI", systemImage: "sparkles") { write() }
                        .disabled(model.aiBlocker != nil)
                        .help(model.aiBlocker ?? String(localized: "Have an agent write title and description from what goes into the pull request"))
                    if let replaced {
                        Button("Undo") { (title, text, self.replaced) = (replaced.title, replaced.text, nil) }.help("Back to the texts from before")
                    }
                }
            }
            .controlSize(.small)
        } footer: {
            if !chosen.isEmpty { Text("The title is also the message of the commit.").foregroundStyle(.secondary) }
        }
    }

    /// Why the browser is needed, and how to do without it.
    private func hint(_ setup: PullRequestSetup) -> LocalizedStringKey? {
        guard !setup.ready else { return nil }
        return switch setup.forge {
        case .gitHub: "After the push, the page for a new pull request opens in your browser. To have Otto open it and post suggestions, install the GitHub CLI and run `gh auth login`."
        case .gitLab: "After the push, the page for a new pull request opens in your browser. To have Otto open it and post suggestions, install the GitLab CLI and run `glab auth login`."
        case .other: "After the push, the site's page opens in your browser and you open the pull request there."
        }
    }

    private func ended(_ end: End) -> some View {
        ContentUnavailableView {
            switch end {
            case let .open(pr, _): Label("Pull request #\(String(pr.number)) is open", systemImage: "checkmark.circle")
            case let .closed(pr): Label("Pull request #\(String(pr.number)) is closed", systemImage: "xmark.circle")
            case let .page(branch, _): Label("\(branch) is pushed", systemImage: "arrow.up.circle")
            case .stopped: Label("Stopped after the push", systemImage: "stop.circle")
            case let .deleted(remote, branch): Label("\(remote)/\(branch) is deleted", systemImage: "trash")
            }
        } description: {
            VStack(spacing: 6) {
                switch end {
                case .open(_, nil): Text("It was open before Otto could stop. No suggestions were posted, or only some of them.")
                case let .open(_, posted?): if posted > 0 { Text("\(posted) suggestions posted.") }
                case .page(_, .some): Text("Open the pull request on the page in your browser.")
                case .page(_, nil): Text("Open the pull request on the site of your remote.")
                case let .stopped(remote, branch, _, created):
                    if created {
                        Text("\(branch) is on \(remote) already. No pull request was opened. Delete the branch there, or leave it.")
                    } else {
                        Text("Your commits are on \(remote)/\(branch) already. Nothing else was done.")
                    }
                case .closed, .deleted: Text("Your branch and commits here are as they were.")
                }
                if let problem { Text(problem).textSelection(.enabled) }
            }
        } actions: {
            switch end {
            case let .open(pr, _):
                if let url = URL(string: pr.url), url.scheme == "https" {
                    Link("View in Browser", destination: url).buttonStyle(.ottoProminent)
                }
                Button("Show in Otto") {
                    model.discussion = nil
                    model.history = .branch(base: "\(setup?.remote ?? "origin")/\(pr.base)")
                    model.loadDiscussion()
                    dismiss()
                }
                .help("The branch's changes, with the comments under their lines")
                .disabled(working)
                Button("Close Pull Request…") { closing = pr }.disabled(working)
            case let .page(_, url?):
                Link("Open Page Again", destination: url).buttonStyle(.ottoProminent)
                copies
            case .page: copies
            case let .stopped(remote, branch, head, true):
                Button("Delete \(remote)/\(branch)", role: .destructive) { delete(remote, branch, head) }.disabled(working)
            default: EmptyView()
            }
        }
    }

    /// For a page that Otto can't fill in.
    @ViewBuilder private var copies: some View {
        if setup?.forge == .other || !kept.isEmpty {
            Menu("Copy") {
                Button("Title") { copy(title) }
                if !text.isEmpty { Button("Description") { copy(text) } }
                if !kept.isEmpty { Button("Suggestions") { copy(Self.markdown(kept.map(\.comment))) } }
            }
            .fixedSize()
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static func markdown(_ comments: [ReviewComment]) -> String {
        comments.map { c in
            var out = "**`\(c.path)`:\(c.line) \(c.title)**"
            if !c.body.isEmpty { out += "\n\n" + c.body }
            // Indented, so that no fence in the code can end it.
            if let code = c.suggestion { out += "\n\n" + code.split(separator: "\n", omittingEmptySubsequences: false).map { "    " + $0 }.joined(separator: "\n") }
            return out
        }.joined(separator: "\n\n")
    }

    private func close(_ pr: PullRequest, deleting: Bool) {
        guard let repo = model.repo, let remote = setup?.remote else { return }
        (working, problem) = (true, nil)
        Task.detached {
            let closed = Result { try repo.closePullRequest(pr: pr) }
            let deleted = Result { () throws -> Void in
                if deleting, (try? closed.get()) != nil { try repo.deletePushedBranch(remote: remote, branch: pr.branch, head: pr.head) }
            }
            await MainActor.run {
                working = false
                switch closed {
                case .success:
                    end = .closed(pr)
                    model.loadDiscussion()
                    if case let .failure(e) = deleted { problem = e.message }
                case let .failure(e): problem = e.message
                }
                model.refresh()
            }
        }
    }

    private func delete(_ remote: String, _ branch: String, _ head: String) {
        guard let repo = model.repo else { return }
        (working, problem) = (true, nil)
        Task.detached {
            let result = Result { try repo.deletePushedBranch(remote: remote, branch: branch, head: head) }
            await MainActor.run {
                working = false
                switch result {
                case .success: end = .deleted(remote: remote, branch: branch)
                case let .failure(e): problem = e.message
                }
                model.refresh()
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

    private func makeDraft(_ paths: [String]) -> PullRequestDraft {
        var fromBase = true, pick: String?
        if newBranch {
            if case .branch = source { fromBase = false }
            if case let .commit(id) = source { pick = id }
        }
        return PullRequestDraft(place: newBranch ? .newBranch(name: branchName, fromBase: fromBase) : .current,
                                base: existing?.base ?? base, title: title, body: text, paths: paths, pick: pick, signed: signed,
                                unfinished: canBeDraft && unfinished)
    }

    private func write() {
        guard let repo = model.repo, let agent = model.preferredAgent, let remote = setup?.remote else { return }
        let (stop, draft) = (StopSignal(), makeDraft(chosen))
        (writing, problem) = (stop, nil)
        Task.detached {
            let result = Result { try repo.writePullRequest(draft: draft, remote: remote, agent: agent.ready(), stop: stop) }
            await MainActor.run {
                guard !stop.stopped() else { return }
                writing = nil
                switch result {
                case let .success(new):
                    replaced = (title, text)
                    (title, text) = (new.title, new.body)
                case let .failure(e): problem = e.message
                }
            }
        }
    }

    private func submit() {
        guard let repo = model.repo, setup != nil else { return }
        let paths = chosen
        (working, problem, stop, stopping, submitted) = (true, nil, StopSignal(), false, files)
        let draft = makeDraft(paths)
        let (already, comments, agent, signed, stop) = (opened, kept.map(\.comment), agent, signed, stop)
        Task.detached {
            let result: Result<PullRequestOutcome, Error> = Result { try already.map { PullRequestOutcome.open(pullRequest: $0) } ?? repo.openPullRequest(draft: draft, stop: stop) }
            var posted: Result<UInt32, Error> = .success(0)
            if case let .success(.open(pr)) = result, !comments.isEmpty {
                posted = Result { try repo.postReview(pr: pr, comments: comments, agent: agent, asAgent: signed, stop: stop) }
            }
            // After a failure the branch may be another one, and pushed already: ask again how things are.
            var now: PullRequestSetup?
            if case .failure = result { now = try? repo.pullRequestSetup() }
            await MainActor.run { [posted, now] in
                (working, stopping, submitted) = (false, false, nil)
                switch result {
                case let .success(.open(pr)):
                    opened = pr
                    model.loadDiscussion()
                    switch posted {
                    case let .success(inText):
                        if inText > 0 { problem = String(localized: "\(Int(inText)) of them are in the review's text: their line is not part of the pull request.") }
                        end = .open(pr, posted: comments.count)
                        model.posted(kept.map(\.id), in: source)
                    case .failure where stop.stopped(): end = .open(pr, posted: nil)
                    case let .failure(e): problem = String(localized: "The pull request is open, but the suggestions were not posted: \(e.message)")
                    }
                case let .success(.onPage(branch, address)):
                    // The address may be the remote's own words.
                    let url = address.flatMap { URL(string: $0) }.flatMap { ["https", "http"].contains($0.scheme ?? "") ? $0 : nil }
                    end = .page(branch: branch, url: url)
                    if let url { NSWorkspace.shared.open(url) }
                case let .success(.stopped(remote, branch, head, created)):
                    end = .stopped(remote: remote, branch: branch, head: head, created: created)
                case let .failure(e):
                    problem = e.message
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
        // Whole words, unless the first one is too long already.
        var out = String((words.first ?? "").prefix(50))
        for word in words.dropFirst() {
            guard out.count + 1 + word.count <= 50 else { break }
            out += "-" + word
        }
        return out
    }
}

extension RepoModel {
    func posted(_ ids: [UUID], in history: HistorySelection) {
        for i in reviews[history]?.items.indices ?? 0..<0 where ids.contains(reviews[history]!.items[i].id) { reviews[history]!.items[i].state = .posted }
    }
}

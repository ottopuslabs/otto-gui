import OttoCore
import SwiftUI

/// An agent's suggestion on a changed line, and what the user made of it.
struct ReviewItem: Identifiable, Equatable {
    enum State { case open, kept, posted }
    let id = UUID()
    var comment: ReviewComment
    var state = State.open
}

/// One run of an agent over the changes shown.
struct ReviewSession {
    let id = UUID()
    let agent: String
    var running = true
    /// Ends the agent.
    let stop = StopSignal()
    var items: [ReviewItem] = []
    /// Files the agent didn't get, and those it got in part.
    var withheld: [String] = []
    var cut: [String] = []
}

enum SuggestionAction { case keep, edit, dismiss }

/// What a diff shows of a review.
struct Suggestions {
    var items: [ReviewItem] = []
    /// The pull request's threads on the file.
    var threads: [PullRequestThread] = []
    /// The suggestion or thread to go to, by its id.
    var revealed: AnyHashable?
    var act: (ReviewItem, SuggestionAction) -> Void = { _, _ in }
    var reply: (PullRequestThread) -> Void = { _ in }
    /// Resolves threads and knows whose turn it is.
    var model: RepoModel?
    /// Starts a thread on a line; nil where there is no pull request to do that on.
    var comment: ((DiffLine) -> Void)?
}

extension RepoModel {
    /// What a review of the window's content would be of. Stashes and checkpoints have none.
    var reviewTarget: ReviewTarget? {
        switch history {
        case .uncommitted: rows.isEmpty ? nil : .uncommitted
        case let .commit(id): .commit(id: id)
        case let .branch(base): commitFiles.isEmpty ? nil : .branch(base: base)
        case .stash, .checkpoint: nil
        }
    }

    var canReview: Bool { reviewTarget != nil && aiBlocker == nil && reviews[history]?.running != true }

    func suggestions(for path: String) -> [ReviewItem] {
        // Posted ones are among the pull request's threads, once those are read.
        reviews[history]?.items.filter { $0.comment.path == path && ($0.state != .posted || shownDiscussion == nil) } ?? []
    }

    /// Has `agent` (the preferred one if nil) review what the window shows.
    func review(with agent: AgentKind? = nil) {
        guard let repo, let target = reviewTarget, reviews[history]?.running != true else { return }
        if let why = aiBlocker { alert = why; return }
        guard let agent = agent ?? preferredAgent else { return }
        let (shown, before) = (history, reviews[history])
        let session = ReviewSession(agent: agent.name)
        let language = ReviewLanguage.chosen.forAgent
        reviews[shown] = session
        Task.detached {
            let result = Result { try repo.review(target: target, language: language, agent: agent.ready(), stop: session.stop) }
            await MainActor.run {
                // Stopped, or another repository is open.
                guard self.isOpen(repo), self.reviews[shown]?.id == session.id else { return }
                switch result {
                case let .success(review):
                    var done = session
                    done.running = false
                    done.items = review.comments.map { ReviewItem(comment: $0) }
                    (done.withheld, done.cut) = (review.withheld, review.cut)
                    self.reviews[shown] = done
                case let .failure(e):
                    self.reviews[shown] = before
                    self.alert = e.message
                }
            }
        }
    }

    /// Closes the review of what the window shows, and ends the agent if it is still at it.
    func closeReview() {
        reviews.removeValue(forKey: history)?.stop.stop()
    }

    private func change(_ id: UUID, _ edit: (inout ReviewItem) -> Void) {
        guard let i = reviews[history]?.items.firstIndex(where: { $0.id == id }) else { return }
        edit(&reviews[history]!.items[i])
    }

    /// Keeps a suggestion for the pull request, or takes that back.
    func keep(_ id: UUID) { change(id) { $0.state = $0.state == .kept ? .open : .kept } }
    func edit(_ id: UUID, _ comment: ReviewComment) { change(id) { ($0.comment, $0.state) = (comment, .kept) } }
    func dismiss(_ id: UUID) { reviews[history]?.items.removeAll { $0.id == id } }
    func keepAll() {
        for item in reviews[history]?.items ?? [] where item.state == .open { keep(item.id) }
    }

    private var shownPaths: Set<String> { Set(history == .uncommitted ? rows.map(\.path) : commitFiles.map(\.path)) }

    /// Files that lost tests or have one loosened, then those with suggestions by the most serious one, then the rest.
    func inReviewOrder<T>(_ files: [T], path: (T) -> String) -> [T] {
        guard bySeverity, let items = reviews[history]?.items, !items.isEmpty else { return files }
        var ranks: [String: Int] = [:]
        for item in items { ranks[item.comment.path] = min(ranks[item.comment.path] ?? 4, item.comment.rank) }
        for test in history == .uncommitted ? lostTests : commitLostTests { ranks[test.path] = 0 }
        let ranked = files.map { ($0, ranks[path($0)] ?? 4) }
        return (0...4).flatMap { rank in ranked.filter { $0.1 == rank }.map(\.0) }
    }

    var listedCommitFiles: [FileChange] { inReviewOrder(commitFiles, path: \.path) }

    /// Suggestions for files that are no longer among the changes, committed meanwhile for example.
    var strayed: Int { reviews[history]?.items.filter { !shownPaths.contains($0.comment.path) }.count ?? 0 }

    /// Goes to the next (1) or previous (-1) suggestion, in whichever file it is.
    func stepSuggestion(_ direction: Int) {
        // As the files are listed, so that it goes down the list.
        let all = (reviews[history]?.items ?? []).filter { $0.state != .posted || shownDiscussion == nil }
        var seen: Set<String> = []
        let paths = (history == .uncommitted ? listed.map(\.path) : listedCommitFiles.map(\.path)).filter { seen.insert($0).inserted }
        let items = paths.flatMap { path in all.filter { $0.comment.path == path } }
        guard !items.isEmpty else { return }
        let next = items.firstIndex { $0.id == revealed }.map { ($0 + direction + items.count) % items.count } ?? (direction > 0 ? 0 : items.count - 1)
        reading = true
        let path = items[next].comment.path
        if history == .uncommitted {
            if selected?.path != path { selected = listed.first { $0.path == path } }
        } else if commitFile?.path != path {
            commitFile = commitFiles.first { $0.path == path }
        }
        revealed = items[next].id
    }

    /// Shows what the checked-out branch changed since it left the one its pull request goes to, or the default one.
    func showBranchChanges() {
        guard let repo else { return }
        if openPullRequest != nil { return showPullRequest() }
        Task.detached {
            let base = try? repo.defaultBase()
            await MainActor.run {
                guard self.isOpen(repo) else { return }
                if let base { self.history = .branch(base: base) } else { self.alert = String(localized: "There is no other branch to compare this one with.") }
            }
        }
    }
}

/// The toolbar's menu: review what the window shows, or what the branch changed.
struct ReviewMenu: View {
    let model: RepoModel
    @AppStorage(ReviewLanguage.key) private var language = ReviewLanguage.commits

    var body: some View {
        Menu {
            Button(title) { model.review() }
                .disabled(!model.canReview)
            Button("Show Changes on This Branch") { model.showBranchChanges() }
            ReviewLanguagePicker(language: $language)
            Divider()
            Button("Open Pull Request…") { model.openingPullRequest = true }.disabled(model.operation != nil)
        } label: {
            Label("Review with AI", systemImage: "sparkles").softMenuIcon()
        }
        .help(model.aiBlocker ?? String(localized: "Have an agent review these changes (⇧⌘R), or open a pull request"))
    }

    private var title: LocalizedStringKey {
        switch model.history {
        case .commit: "Review This Commit"
        case .branch: "Review Changes on This Branch"
        default: "Review Uncommitted Changes"
        }
    }
}

/// What an agent writes its review in. People on the pull request read it too, so by default as they write commits.
enum ReviewLanguage: String {
    static let key = "reviewLanguage"
    case commits, english, turkish

    static var chosen: Self { UserDefaults.standard.string(forKey: key).flatMap(Self.init) ?? .commits }
    /// nil: the agent goes by the commits.
    var forAgent: String? { switch self { case .commits: nil; case .english: "English"; case .turkish: "Turkish" } }
}

struct ReviewLanguagePicker: View {
    @Binding var language: ReviewLanguage

    var body: some View {
        Picker("Review Language", selection: $language) {
            Text("Same as Commits").tag(ReviewLanguage.commits)
            Text(verbatim: "English").tag(ReviewLanguage.english)
            Text(verbatim: "Türkçe").tag(ReviewLanguage.turkish)
        }
    }
}

/// Above the files the branch changed, or beside them.
struct BranchHeader: View {
    let model: RepoModel
    let base: String
    /// Beside the file list, at its height: the words scroll then, the buttons stay in sight.
    var wide = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if wide {
                ScrollView { words.frame(maxWidth: .infinity, alignment: .topLeading) }.scrollBounceBehavior(.basedOnSize)
            } else {
                words
            }
            HStack {
                Button("Review with AI") { model.review() }
                    .disabled(!model.canReview)
                    .help(model.aiBlocker ?? "")
                Button("Done") { model.history = .uncommitted }.help("Back to the uncommitted changes (⌘1)")
            }
            DiscussionRow(model: model)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Changes on \(model.branch)").font(.headline).textSelection(.enabled)
                    .lineLimit(wide ? 2 : nil).truncationMode(.middle).help(model.branch)
                if !wide { Text("Everything committed since it left the branch below.").font(.callout).foregroundStyle(.secondary) }
            }
            NewerCommitsNote(model: model) // first, or it is out of sight where the words scroll
            Picker("Compared with", selection: Binding(get: { base }, set: { model.history = .branch(base: $0) })) {
                ForEach(names, id: \.self) { Text(verbatim: $0).tag($0) }
            }
            PullRequestInfo(model: model)
        }
    }

    private var names: [String] {
        let all = model.branches.map(\.name).filter { $0 != model.branch }
        return all.contains(base) ? all : [base] + all
    }
}

/// Above the diff while there is a review: how far it is, and what to do with all of it.
struct ReviewBar: View {
    let model: RepoModel
    let review: ReviewSession

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar(short: false)
            bar(short: true)
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .frame(height: 38)
    }

    private func bar(short: Bool) -> some View {
        HStack(spacing: 8) {
            OttoMark().frame(width: 18, height: 18).accessibilityHidden(true)
            if review.running {
                ProgressView()
                Text("\(review.agent) is reviewing…").lineLimit(1)
                Spacer(minLength: 0)
                Button("Stop") { model.closeReview() }.help("Drop this review")
            } else {
                status(short: short)
                Spacer(minLength: 0)
                if !review.items.isEmpty {
                    ControlGroup {
                        Button("Previous Suggestion", systemImage: "chevron.up") { model.stepSuggestion(-1) }.help("Previous suggestion")
                        Button("Next Suggestion", systemImage: "chevron.down") { model.stepSuggestion(1) }.help("Next suggestion")
                    }
                    .labelStyle(.iconOnly).fixedSize()
                    Toggle("Most Serious First", systemImage: "arrow.up.arrow.down", isOn: Bindable(model).bySeverity)
                        .toggleStyle(.button).labelStyle(.iconOnly).help("List the files with the most serious suggestions first")
                    if !short {
                        Button("Keep All") { model.keepAll() }.fixedSize()
                            .disabled(!review.items.contains { $0.state == .open })
                            .help("Keep every suggestion for the pull request")
                        submit.fixedSize()
                    } else {
                        Menu("More", systemImage: "ellipsis") {
                            Button("Keep All") { model.keepAll() }.disabled(!review.items.contains { $0.state == .open })
                            submit
                        }
                        .labelStyle(.iconOnly).menuIndicator(.hidden).fixedSize().help("Keep every suggestion, or post them")
                    }
                }
                Button("Review Again", systemImage: "arrow.clockwise") { model.review() }
                    .labelStyle(.iconOnly).help("Review again; replaces these suggestions")
                    .disabled(!model.canReview)
                Button("Close Review", systemImage: "xmark") { model.closeReview() }
                    .labelStyle(.iconOnly).help("Close the review and drop its suggestions")
            }
        }
    }

    /// Where the kept suggestions go: to the pull request that is open, else to a new one.
    @ViewBuilder private var submit: some View {
        if let pr = model.shownDiscussion?.pullRequest {
            Button("Post Review…") { model.postingReview = pr }
                .help("Post the suggestions you kept to pull request #\(String(pr.number)). Nothing is pushed.")
        } else {
            Button("Open Pull Request…") { model.openingPullRequest = true }.disabled(model.operation != nil)
        }
    }

    @ViewBuilder private func status(short: Bool) -> some View {
        let kept = review.items.filter { $0.state == .kept }.count
        HStack(spacing: 8) {
            if review.items.isEmpty {
                Text("\(review.agent) has no suggestions")
            } else {
                Text("\(review.items.count) suggestions").fontWeight(.medium).fixedSize()
                if kept > 0 { Text("\(kept) kept").foregroundStyle(.secondary) }
            }
            if !review.withheld.isEmpty {
                note("\(review.withheld.count) files not sent", review.withheld.count, "hand.raised", short: short)
                    .help(String(localized: "Kept from AI by .ottoignore or Otto's own list:") + "\n" + review.withheld.joined(separator: "\n"))
            }
            if !review.cut.isEmpty {
                note("\(review.cut.count) files sent in part", review.cut.count, "scissors", short: short)
                    .help(String(localized: "Too large to send whole:") + "\n" + review.cut.joined(separator: "\n"))
            }
            if !short, model.strayed > 0 { Text("\(model.strayed) in files no longer listed").foregroundStyle(.secondary) }
        }
        .font(.callout)
        .lineLimit(1)
    }

    /// Only the number where there is little room; the tooltip has the files.
    private func note(_ text: LocalizedStringKey, _ count: Int, _ image: String, short: Bool) -> some View {
        Label { if short { Text(verbatim: "\(count)") } else { Text(text) } } icon: { Image(systemName: image) }
            .foregroundStyle(.secondary).fixedSize().accessibilityLabel(Text(text))
    }
}

/// A suggestion as it appears under its line.
struct SuggestionCard: View {
    let item: ReviewItem
    /// False when its line isn't in the diff it is shown with.
    let placed: Bool
    let act: (SuggestionAction) -> Void

    var body: some View {
        let c = item.comment
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(c.severity.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.ink(on: Color(nsColor: c.severity.tint)))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color(nsColor: c.severity.tint), in: Capsule())
                if c.loosensTest {
                    Label("Loosened test", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(.orange).fixedSize()
                        .help("This test is still there, but checks less than before")
                }
                Text(verbatim: c.title).fontWeight(.semibold).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            if !placed {
                Text("For line \(Int(c.line)), which is not in this diff").font(.callout).foregroundStyle(.secondary)
            }
            if !c.body.isEmpty {
                Text(verbatim: c.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if let code = c.suggestion {
                Text(verbatim: code)
                    .font(Font(DiffMetrics.textFont))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.green.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityLabel(Text("Suggested code: \(code)"))
            }
            if item.state == .posted {
                Label("Posted", systemImage: "checkmark").font(.callout).foregroundStyle(.secondary)
            } else {
                HStack {
                    if item.state == .kept {
                        Button("Kept", systemImage: "checkmark") { act(.keep) }.buttonStyle(.ottoProminent).help("Don't keep it after all")
                    } else {
                        Button("Keep") { act(.keep) }.help("Post it with the pull request")
                    }
                    Button("Edit…") { act(.edit) }
                    Button("Dismiss") { act(.dismiss) }
                }
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: 760, alignment: .leading)
        .background(Color(nsColor: .ottoPanel), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor)) }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .tint(.ottoAccent)
    }
}

extension ReviewComment {
    /// Loosened tests rank with the lost ones: everything looks green after them.
    var rank: Int { loosensTest ? 0 : severity.rank }
}

extension Severity {
    var name: String {
        switch self {
        case .high: String(localized: "High", comment: "Severity of a suggestion")
        case .medium: String(localized: "Medium", comment: "Severity of a suggestion")
        case .low: String(localized: "Low", comment: "Severity of a suggestion")
        }
    }

    /// 0 is for lost and loosened tests, 4 for nothing to say.
    var rank: Int { switch self { case .high: 1; case .medium: 2; case .low: 3 } }

    var tint: NSColor {
        switch self { case .high: .Fill.red; case .medium: .Fill.orange; case .low: .systemGray }
    }
}

/// Changes a suggestion's words or code. Saving keeps it.
struct SuggestionEditor: View {
    let item: ReviewItem
    let save: (ReviewComment) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var text = ""
    @State private var code = ""

    var body: some View {
        Form {
            TextField("Title", text: $title)
            Section("Explanation") { TextEditor(text: $text).font(.body).frame(minHeight: 80) }
            if item.comment.suggestion != nil {
                Section {
                    TextEditor(text: $code).font(Font(DiffMetrics.textFont)).frame(minHeight: 80)
                } header: {
                    Text("Suggested code")
                } footer: {
                    Text("Leave it empty to post the comment without code.").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    var c = item.comment
                    (c.title, c.body) = (title.trimmingCharacters(in: .whitespacesAndNewlines), text.trimmingCharacters(in: .whitespacesAndNewlines))
                    if code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { (c.suggestion, c.original) = (nil, nil) } else { c.suggestion = code }
                    save(c)
                    dismiss()
                }
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onAppear { (title, text, code) = (item.comment.title, item.comment.body, item.comment.suggestion ?? "") }
    }
}

import AppKit
import OttoCore
import SwiftUI

extension PullRequestThread: Identifiable {}

extension RepoModel {
    /// The pull request's discussion, where its changes are shown.
    var shownDiscussion: Discussion? {
        guard case .branch = history, let discussion, discussion.pullRequest.branch == branch else { return nil }
        return discussion
    }

    /// The checked-out branch's open pull request, whatever the window shows. nil until it was read.
    var openPullRequest: PullRequest? {
        guard let pr = discussion?.pullRequest, pr.branch == branch else { return nil }
        return pr
    }

    /// Commits the branch's remote has and the branch here doesn't, as of the last fetch.
    var newerCommits: Int { branches.first { $0.isHead && !$0.remote }.map { Int($0.behind) } ?? 0 }

    /// Shows what the open pull request changes, compared with the branch it goes to; `comments` opens what was written there too.
    func showPullRequest(comments: Bool = false) {
        guard let repo, let pr = openPullRequest, !fetchingPullRequest else { return }
        fetchingPullRequest = true
        Task.detached {
            let result = Result { try repo.pullRequestBase(pr: pr) }
            await MainActor.run {
                guard self.isOpen(repo) else { return }
                self.fetchingPullRequest = false
                guard self.openPullRequest?.number == pr.number else { return } // another branch meanwhile
                switch result {
                case let .success(base):
                    self.showingPlaces = false
                    self.history = .branch(base: base)
                    if comments { (self.revealedThread, self.showingDiscussion) = (nil, true) }
                    self.refresh() // the fetch may have brought commits
                case let .failure(e): self.alert = e.message
                }
            }
        }
    }

    /// Open threads about a file. Resolved ones are in the window with all of them.
    func threads(for path: String) -> [PullRequestThread] {
        shownDiscussion?.threads.filter { $0.at?.path == path && !$0.resolved } ?? []
    }

    /// Reads what is on the branch's pull request, if it has one.
    func loadDiscussion() {
        guard let repo, !discussing else { return }
        let asked = branch
        if discussion?.pullRequest.branch != asked { discussion = nil }
        (discussing, discussionProblem) = (true, nil)
        Task.detached {
            let result = Result { try repo.discussion() }
            await MainActor.run {
                guard self.isOpen(repo) else { return }
                (self.discussing, self.discussionRead) = (false, .now)
                guard self.branch == asked else { return self.loadDiscussion() }
                switch result {
                case let .success(read): self.discussion = read
                case let .failure(e): self.discussionProblem = e.message
                }
            }
        }
    }

    /// Goes to a thread's line. False when its file is not among the changes shown.
    @discardableResult func reveal(_ thread: PullRequestThread) -> Bool {
        guard let path = thread.at?.path, let file = commitFiles.first(where: { $0.path == path }) else { return false }
        reading = true
        commitFile = file
        revealedThread = thread.id
        return true
    }
}

/// Above the files, while the checked-out branch has an open pull request: what it is, and the way to review it.
struct PullRequestStrip: View {
    let model: RepoModel

    /// Not where its changes are shown already, nor over the history of another branch.
    static func shows(_ model: RepoModel) -> Bool {
        if case .branch = model.history { return false }
        guard model.openPullRequest != nil, model.operation == nil else { return false }
        return model.viewed == nil || model.branches.contains { $0.isHead && ViewedRef($0) == model.viewed }
    }

    var body: some View {
        if Self.shows(model), let pr = model.openPullRequest {
            let count = model.discussion?.threads.reduce(0) { $0 + $1.notes.count } ?? 0
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.pull").foregroundStyle(.secondary).accessibilityHidden(true)
                Text("Pull request #\(String(pr.number))").fontWeight(.medium).fixedSize()
                Text(verbatim: pr.about).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).help(pr.about)
                Spacer(minLength: 8)
                if model.fetchingPullRequest { ProgressView() }
                if count > 0 {
                    Button("\(count) comments") { model.showPullRequest(comments: true) }.fixedSize()
                        .help("Read and answer the comments on pull request #\(String(pr.number))")
                }
                Button("Review Changes") { model.showPullRequest() }.fixedSize()
                    .help("See what this pull request changes, comment on lines, or have an agent review it")
            }
            .disabled(model.fetchingPullRequest)
            .controlSize(.small)
            .font(.callout)
            .padding(.horizontal, 12)
            .frame(height: 36)
            .glassPanel()
            .padding(.bottom, 8)
        }
    }
}

extension PullRequest {
    /// Its title and who opened it, as far as the site told.
    var about: String { [title, author].filter { !$0.isEmpty }.joined(separator: " · ") }
}

/// In the header of the branch's changes: that the pull request has more than is shown.
struct NewerCommitsNote: View {
    let model: RepoModel

    var body: some View {
        if model.shownDiscussion != nil, model.newerCommits > 0 {
            Label("\(model.newerCommits) newer commits are not here yet. Pull to review them too.", systemImage: "arrow.down.circle")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// In the header of the branch's changes: its pull request.
struct PullRequestInfo: View {
    let model: RepoModel

    var body: some View {
        if let pr = model.shownDiscussion?.pullRequest {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Pull request #\(String(pr.number))").fontWeight(.medium).fixedSize()
                    Text(verbatim: pr.author).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).help(pr.author)
                }
                if !pr.title.isEmpty {
                    Text(verbatim: pr.title).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true).textSelection(.enabled).help(pr.title)
                }
            }
            .font(.callout)
        }
    }
}

/// Below it: the way to all that was written there, and to a review.
struct DiscussionRow: View {
    let model: RepoModel

    private enum Room { case full, short, icons }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            actions(.full)
            actions(.short)
            actions(.icons)
        }
        .controlSize(.small)
        .task(id: model.branch) { model.loadDiscussion() }
        // Back from the browser there may be new ones.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if model.discussionRead.map({ Date.now.timeIntervalSince($0) > 60 }) == true { model.loadDiscussion() }
        }
    }

    /// In a narrow column only the number of comments, then the review's button without its words too.
    private func actions(_ room: Room) -> some View {
        HStack(spacing: 6) {
            if let discussion = model.shownDiscussion {
                let count = discussion.threads.reduce(0) { $0 + $1.notes.count }
                Button { (model.revealedThread, model.showingDiscussion) = (nil, true) } label: {
                    Label { if room != .full { Text(verbatim: "\(count)") } else { Text("\(count) comments") } } icon: { Image(systemName: "bubble.left.and.bubble.right") }
                }
                .fixedSize()
                .accessibilityLabel(Text("\(count) comments"))
                .help("Read and answer the comments on pull request #\(String(discussion.pullRequest.number))")
                Group {
                    let post = Button("Post Review…", systemImage: "square.and.pencil") { model.postingReview = discussion.pullRequest }.fixedSize()
                    if room == .icons { post.labelStyle(.iconOnly) } else { post.labelStyle(.titleOnly) }
                }
                .help("Write a message on the pull request and post the suggestions you kept. Nothing is pushed.")
            }
            if model.discussing {
                ProgressView().help("Reading the comments…")
            } else if model.shownDiscussion != nil || model.discussionProblem != nil {
                Button("Read Comments Again", systemImage: "arrow.clockwise") { model.loadDiscussion() }
                    .labelStyle(.iconOnly).help("Read the comments again")
            }
            if let problem = model.discussionProblem {
                Label("Comments not read", systemImage: "exclamationmark.triangle").foregroundStyle(.secondary).help(problem)
            }
        }
    }
}

/// A thread as it appears under its line, and in the window with all of them.
struct ThreadCard: View {
    let thread: PullRequestThread
    /// Under its line, or above everything when its line isn't in the diff.
    let placed: Bool
    /// Under a line, long comments are cut.
    var whole = false
    let reply: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !placed {
                if let line = thread.at?.line {
                    Text("For line \(Int(line)), which is not in this diff").font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("For the whole file").font(.callout).foregroundStyle(.secondary)
                }
            }
            ForEach(Array(thread.notes.enumerated()), id: \.offset) { _, note in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: note.author).fontWeight(.semibold)
                        if let date = note.date {
                            Text(date.formatted(.relative(presentation: .named))).font(.callout).foregroundStyle(.secondary)
                        }
                        switch note.verdict {
                        case .approved: Label("Approved", systemImage: "checkmark.circle").font(.callout).foregroundStyle(.green)
                        case .changesRequested: Label("Changes requested", systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
                        case nil: EmptyView()
                        }
                        Spacer(minLength: 0)
                    }
                    NoteText(text: whole ? note.body : note.short)
                }
            }
            HStack {
                if thread.threaded { Button("Reply…", action: reply) }
                if let url = thread.notes.last.flatMap({ URL(string: $0.url) }), url.scheme == "https" {
                    Link("View in Browser", destination: url)
                }
                if thread.resolved { Label("Resolved", systemImage: "checkmark").foregroundStyle(.secondary) }
            }
            .controlSize(.small).font(.callout)
        }
        .padding(12)
        .frame(maxWidth: 760, alignment: .leading)
        .background(Color(nsColor: .ottoPanel), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor)) }
        .tint(.ottoAccent)
    }
}

extension PullRequestNote {
    var date: Date? {
        let format = ISO8601DateFormatter()
        if let date = format.date(from: time) { return date }
        format.formatOptions.insert(.withFractionalSeconds)
        return format.date(from: time)
    }

    var short: String { body.count > 1500 ? body.prefix(1500) + "…" : body }
}

/// Someone else's Markdown: words and code. Pictures are not loaded, and links open only web pages.
struct NoteText: View {
    let text: String

    struct Part: Equatable {
        var code: Bool
        var text: String
    }

    /// Splits at fences; drops what is hidden on the site.
    static func parts(_ text: String) -> [Part] {
        var out: [Part] = [], lines: [String] = [], code = false
        func end() {
            let joined = lines.joined(separator: "\n")
            let part = code ? joined : joined.trimmingCharacters(in: .whitespacesAndNewlines)
            if !part.isEmpty { out.append(Part(code: code, text: part)) }
            lines = []
        }
        let seen = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "<!--[\\s\\S]*?-->", with: "", options: .regularExpression)
        for line in seen.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { end(); code.toggle() } else { lines.append(line) }
        }
        end()
        return out
    }

    private static func styled(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(Self.parts(text).enumerated()), id: \.offset) { _, part in
                if part.code {
                    Text(verbatim: part.text).font(Font(DiffMetrics.textFont))
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                } else {
                    Text(Self.styled(part.text))
                }
            }
        }
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.openURL, OpenURLAction { ["https", "http"].contains($0.scheme ?? "") ? .systemAction : .discarded })
    }
}

/// Everything written on the pull request, the lines' threads included.
struct DiscussionSheet: View {
    let model: RepoModel
    @Environment(\.dismiss) private var dismiss
    @State private var resolved = false
    @State private var answering: PullRequestThread?
    @State private var commenting = false

    var body: some View {
        VStack(spacing: 0) {
            if let discussion = model.shownDiscussion {
                let hidden = discussion.threads.filter(\.resolved).count
                let shown = discussion.threads.filter { resolved || !$0.resolved }
                HStack {
                    Text("Pull request #\(String(discussion.pullRequest.number))").font(.headline)
                    Spacer()
                    if hidden > 0 { Toggle("Show \(hidden) Resolved", isOn: $resolved).toggleStyle(.checkbox) }
                    if model.discussing {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Read Comments Again", systemImage: "arrow.clockwise") { model.loadDiscussion() }.labelStyle(.iconOnly).help("Read the comments again")
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
                Divider()
                if shown.isEmpty {
                    ContentUnavailableView("No comments", systemImage: "bubble.left.and.bubble.right").frame(maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            if discussion.cut { Text("Only the newest comments are shown. The rest are on the site.").font(.callout).foregroundStyle(.secondary) }
                            ForEach(shown) { thread in
                                VStack(alignment: .leading, spacing: 4) {
                                    if let at = thread.at { place(at, thread) }
                                    ThreadCard(thread: thread, placed: true, whole: true) { answering = thread }
                                }
                            }
                        }
                        .padding(20)
                    }
                }
                Divider()
                HStack {
                    if let problem = model.discussionProblem { Label(problem, systemImage: "exclamationmark.triangle").lineLimit(2).help(problem) }
                    Spacer()
                    Button("Comment…") { commenting = true }
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
                .sheet(item: $answering) { ReplySheet(model: model, pullRequest: discussion.pullRequest, thread: $0) }
                .sheet(isPresented: $commenting) { ReplySheet(model: model, pullRequest: discussion.pullRequest, thread: nil) }
            }
        }
        .frame(width: 680, height: 620)
        // Closed or merged meanwhile, or another branch is checked out.
        .onChange(of: model.shownDiscussion == nil) { _, gone in if gone { dismiss() } }
    }

    @ViewBuilder private func place(_ at: ThreadLine, _ thread: PullRequestThread) -> some View {
        let name = at.path + (at.line.map { ":\($0)" } ?? "")
        if !thread.resolved, model.commitFiles.contains(where: { $0.path == at.path }) {
            Button(name) { if model.reveal(thread) { dismiss() } }.buttonStyle(.link).lineLimit(1).truncationMode(.head).help("Show it in the diff")
        } else {
            Text(verbatim: name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
        }
    }
}

struct NewComment: Identifiable {
    let id = UUID()
    let line: ThreadLine
}

/// Writes an answer, a comment on a line, or one on the pull request itself. The words stay until the site has them.
struct ReplySheet: View {
    let model: RepoModel
    let pullRequest: PullRequest
    let thread: PullRequestThread?
    var line: ThreadLine?
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var sending = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let last = thread?.notes.last {
                Text("Reply to \(last.author)").font(.headline)
                ScrollView { NoteText(text: last.short).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 120)
            } else if let line {
                Text("Comment on \((line.path as NSString).lastPathComponent), line \(Int(line.line ?? 0))").font(.headline).help(line.path)
                Text(verbatim: line.code ?? "").font(Font(DiffMetrics.textFont)).lineLimit(3).truncationMode(.tail)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            } else {
                Text("Comment on pull request #\(String(pullRequest.number))").font(.headline)
            }
            TextEditor(text: $text).font(.body).frame(minHeight: 110).disabled(sending).accessibilityLabel("Comment")
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)) }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").lineLimit(4).textSelection(.enabled) }
            HStack {
                Text("Posted from your account, as you wrote it.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                if sending { ProgressView().controlSize(.small) }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(sending)
                Button("Post") { send() }
                    .buttonStyle(.ottoProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(sending || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .interactiveDismissDisabled(sending)
    }

    private func send() {
        guard let repo = model.repo else { return }
        let base = model.history.id ?? ""
        (sending, problem) = (true, nil)
        let (pr, id, line, body) = (pullRequest, thread.flatMap { $0.threaded ? $0.id : nil }, line, text)
        Task.detached {
            let result = Result { try line.map { try repo.commentOnLine(pr: pr, base: base, at: $0, body: body) } ?? repo.reply(pr: pr, thread: id, body: body) }
            await MainActor.run {
                sending = false
                switch result {
                case .success:
                    model.loadDiscussion()
                    dismiss()
                case let .failure(e): problem = e.message
                }
            }
        }
    }
}

/// Posts a review to a pull request that is already open: a message, and the suggestions the user kept. Nothing is pushed.
struct PostReviewSheet: View {
    let model: RepoModel
    let pullRequest: PullRequest
    @Environment(\.dismiss) private var dismiss
    @AppStorage("signAsOttoAgent") private var signed = true
    @State private var text = ""
    /// Kept suggestions, the agent they are from and what it reviewed, as they were when the sheet opened.
    @State private var kept: [ReviewItem] = []
    @State private var agent = ""
    @State private var source = HistorySelection.uncommitted
    @State private var stop: StopSignal?
    @State private var stopping = false
    @State private var problem: String?
    /// It is posted, but not all of it where it was meant to be.
    @State private var result: String?

    private var empty: Bool { kept.isEmpty && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Review pull request #\(String(pullRequest.number))").font(.headline)
                if !pullRequest.about.isEmpty { Text(verbatim: pullRequest.about).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
            }
            if let result {
                Label(result, systemImage: "checkmark.circle").fixedSize(horizontal: false, vertical: true)
            } else {
                form
            }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").lineLimit(4).textSelection(.enabled) }
            HStack {
                if stop != nil {
                    ProgressView().controlSize(.small)
                    Text(stopping ? "Stopping…" : "Working…").foregroundStyle(.secondary)
                }
                Spacer()
                if result != nil {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") {
                        guard let stop else { return dismiss() }
                        stopping = true
                        stop.stop()
                    }
                    .keyboardShortcut(.cancelAction).disabled(stopping)
                    Button("Post Review") { send() }
                        .buttonStyle(.ottoProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(stop != nil || empty)
                }
            }
        }
        .padding(20)
        .frame(width: 520)
        .interactiveDismissDisabled(stop != nil)
        .onAppear {
            source = model.history
            let review = model.reviews[source]
            (kept, agent) = (review?.items.filter { $0.state == .kept } ?? [], review?.agent ?? "")
        }
    }

    @ViewBuilder private var form: some View {
        Text(kept.isEmpty ? "Message" : "Message (optional)")
        TextEditor(text: $text).font(.body).frame(minHeight: 110).disabled(stop != nil).accessibilityLabel("Message")
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)) }
        Text(kept.isEmpty ? String(localized: "No suggestions are posted: you kept none.")
                          : String(localized: "\(kept.count) kept suggestions are posted as comments."))
        if !kept.isEmpty { Toggle("Sign as Otto Agent", isOn: $signed).disabled(stop != nil) }
        Text(!kept.isEmpty && signed ? "Everything comes from your account; the suggestions are headed “Otto Agent”. Nothing is pushed."
                                     : "Everything comes from your account, in your name only. Nothing is pushed.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func send() {
        guard let repo = model.repo, let base = source.id else { return }
        let stop = StopSignal()
        (self.stop, stopping, problem) = (stop, false, nil)
        let (pr, comments, message, agent, signed) = (pullRequest, kept.map(\.comment), text, agent, signed)
        Task.detached {
            let answer = Result { try repo.reviewPullRequest(pr: pr, base: base, comments: comments, message: message, agent: agent, asAgent: signed, stop: stop) }
            await MainActor.run {
                (self.stop, stopping) = (nil, false)
                switch answer {
                case let .success(inText):
                    model.posted(kept.map(\.id), in: source)
                    model.loadDiscussion()
                    if inText > 0 {
                        result = String(localized: "\(Int(inText)) of them are in the review's text: their line is not part of the pull request.")
                    } else {
                        model.announce(String(localized: "Review posted"))
                        dismiss()
                    }
                case .failure where stop.stopped(): problem = String(localized: "Stopped. Some suggestions may be on the pull request already.")
                case let .failure(e): problem = e.message
                }
            }
        }
    }
}

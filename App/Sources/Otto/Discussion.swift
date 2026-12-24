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

/// In the header above the branch's files: its pull request, and the way to all that was written there.
struct DiscussionRow: View {
    let model: RepoModel

    var body: some View {
        HStack(spacing: 6) {
            if let discussion = model.shownDiscussion {
                let count = discussion.threads.reduce(0) { $0 + $1.notes.count }
                Button { (model.revealedThread, model.showingDiscussion) = (nil, true) } label: {
                    Label("\(count) comments", systemImage: "bubble.left.and.bubble.right")
                }
                .help("Read and answer the comments on pull request #\(String(discussion.pullRequest.number))")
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
        .controlSize(.small)
        .task(id: model.branch) { model.loadDiscussion() }
        // Back from the browser there may be new ones.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if model.discussionRead.map({ Date.now.timeIntervalSince($0) > 60 }) == true { model.loadDiscussion() }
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

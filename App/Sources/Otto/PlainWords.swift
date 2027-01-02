import OttoCore
import SwiftUI

/// A git operation the user describes in their own words: what was typed, the steps an agent makes of it, the
/// history as they will leave it, and how far they got. Nothing runs before the user has seen that and agreed.
@MainActor @Observable
final class PlainWords {
    var text = "" {
        didSet { if text != oldValue { forget() } } // the steps were for other words
    }
    private(set) var plan: GitPlan?
    private(set) var run: GitRun?
    private(set) var problem: String?
    private(set) var asking = false
    private(set) var working = false
    /// The history as the steps leave it, shown in place of the real one.
    private(set) var preview: GitPreview?
    /// The step whose commit message the agent is writing.
    private(set) var writing: Int?
    /// Names of new branches as they are typed, by step, until the plan has them; and why it can't.
    private var names: [Int: String] = [:]
    private(set) var nameProblem: String?
    private(set) var badName: Int?
    /// Grows when ⌘K is pressed again: the keyboard goes back to the words.
    var called = 0
    private var stop = StopSignal()
    private var stopWriting = StopSignal()
    private var update: Task<Void, Never>?

    private var typed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canAsk: Bool { !typed.isEmpty && !asking && !working && plan == nil }
    /// There are steps, none has run, and every new commit has a message.
    var canRun: Bool { plan?.steps.isEmpty == false && plan?.steps.contains(where: \.needsMessage) == false && names.isEmpty && run == nil && !working }

    /// Where step `n` is after the run.
    enum Place { case waiting, done, stopped }
    func place(_ n: Int) -> Place {
        guard let run else { return .waiting }
        return n < Int(run.done) ? .done : n == Int(run.done) ? .stopped : .waiting
    }

    /// Ends the agent. The panel is closing and keeps its looks until it is gone.
    func end() {
        stop.stop()
        stopWriting.stop()
        update?.cancel()
    }

    /// Ends the agent and drops what it said.
    func forget() {
        end()
        (plan, run, problem, asking) = (nil, nil, nil, false)
        (preview, writing, names, nameProblem, badName) = (nil, nil, [:], nil, nil)
    }

    func ask(_ model: RepoModel, with agent: AgentKind? = nil) {
        guard let repo = model.repo, canAsk else { return }
        if agent == nil, let why = model.aiBlocker { problem = why; return }
        guard let agent = agent ?? model.preferredAgent else { return }
        forget()
        let (stop, text) = (StopSignal(), typed)
        (self.stop, asking) = (stop, true)
        let selected: [String] = if case let .commit(id) = model.history { [id] } else { [] }
        ActivityLog.shared.add("plain words: asked")
        Task.detached {
            let result = Result { try repo.planGit(request: text, selected: selected, agent: agent.ready(), stop: stop) }
            await MainActor.run {
                guard !stop.stopped() else { return }
                self.asking = false
                switch result {
                case let .success(plan):
                    ActivityLog.shared.add("plain words: \(plan.steps.count) steps")
                    self.plan = plan
                    self.look(model)
                    self.writeMessages(model, with: agent)
                case let .failure(e):
                    ActivityLog.shared.add("plain words failed: \(e.kind)")
                    self.problem = e.message
                }
            }
        }
    }

    /// The user's message for a commit or stash. Theirs wins over the one being written.
    func write(_ message: String, in step: Int, _ model: RepoModel) {
        guard let action = plan?.steps[step].action, action.message != message else { return }
        if writing == step { stopWriting.stop(); writing = nil }
        plan?.steps[step].action = action.saying(message)
        look(model, after: .milliseconds(200))
    }

    /// Has the agent write the messages nobody gave, from the changes that are committed. Where they are only
    /// known once earlier steps have run, the user writes it.
    private func writeMessages(_ model: RepoModel, with agent: AgentKind) {
        guard let repo = model.repo, let plan, let n = plan.steps.firstIndex(where: { $0.needsMessage && ($0.files > 0 || $0.count > 0) }) else { return }
        let stop = StopSignal()
        (stopWriting, writing) = (stop, n)
        Task.detached {
            let result = Result { try repo.suggestStepMessage(plan: plan, step: UInt32(n), agent: agent.ready(), stop: stop) }
            await MainActor.run {
                guard !stop.stopped(), self.writing == n, let action = self.plan?.steps[n].action else { return }
                self.writing = nil
                switch result {
                case let .success(message):
                    self.plan?.steps[n].action = action.saying(message)
                    self.look(model)
                    self.writeMessages(model, with: agent)
                case let .failure(e): self.problem = e.message
                }
            }
        }
    }

    func name(_ step: Int) -> String { names[step] ?? plan?.steps[step].action.newBranch ?? "" }

    /// Another name for the branch a step makes, once the user stops typing.
    func rename(_ step: Int, to name: String, _ model: RepoModel) {
        guard self.name(step) != name else { return }
        names[step] = name
        look(model, after: .milliseconds(250))
    }

    /// Takes over typed names and works out the history again.
    private func look(_ model: RepoModel, after delay: Duration = .zero) {
        update?.cancel()
        guard let repo = model.repo else { return }
        let scope = model.logScope
        update = Task {
            if delay != .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let plan, run == nil, !working else { return }
            let names = names
            let (named, bad, result) = await Task.detached { () -> (GitPlan, Int?, Result<GitPreview, Error>) in
                var (named, at): (GitPlan, Int?) = (plan, nil)
                let result = Result { () throws -> GitPreview in
                    for (step, name) in names.sorted(by: { $0.key < $1.key }) {
                        at = step
                        named = try repo.renameInGitPlan(plan: named, step: UInt32(step), name: name)
                    }
                    at = nil
                    return try repo.previewGitPlan(plan: named, scope: scope, limit: RepoModel.logPage)
                }
                return (named, at, result)
            }.value
            guard !Task.isCancelled, self.names == names, run == nil, !working else { return }
            guard self.plan == plan else { look(model); return } // a message came in meanwhile
            switch result {
            case let .success(preview):
                (self.plan, self.preview, self.names, nameProblem, badName) = (named, preview, [:], nil, nil)
            case let .failure(e):
                if bad != nil { (nameProblem, badName) = (e.message, bad); return }
                // Only the picture is missing: the steps are still right.
                (self.plan, self.names, nameProblem, badName, preview) = (named, [:], nil, nil, nil)
                ActivityLog.shared.add("plain words: no preview, \(e.kind)")
            }
        }
    }

    /// Runs the steps. `finished` is called when all of them went through; else the steps show where it stopped.
    func start(_ model: RepoModel, finished: @escaping @MainActor () -> Void) {
        guard let repo = model.repo, let plan, canRun else { return }
        update?.cancel()
        (working, problem) = (true, nil)
        Task.detached {
            let result = Result { try repo.runGitPlan(plan: plan) }
            let label = repo.undoLabel()
            await MainActor.run {
                self.working = false
                switch result {
                case let .success(run):
                    ActivityLog.shared.add("plain words: \(run.done) of \(plan.steps.count) steps done" + (run.conflicts ? ", conflicts" : ""))
                    let done = Int(run.done) == plan.steps.count
                    if model.isOpen(repo) {
                        if run.done > 0 || run.conflicts { model.wrote(undo: label) }
                        // A fetch alone leaves nothing to undo, and so no name.
                        if done { model.announce(plan.steps.allSatisfy { $0.action == .fetch } ? String(localized: "Fetched") : label) }
                    }
                    self.run = run
                    self.problem = run.problem?.message
                    if done {
                        // The real history takes the preview's place, without the old one in between:
                        // once the read asked for below is in, as one from between two steps may come before it.
                        let moves = self.preview.map { !$0.coming.isEmpty || !$0.leaving.isEmpty } == true
                        Task {
                            for _ in 0..<30 where moves && model.isOpen(repo) && model.refreshing { try? await Task.sleep(for: .milliseconds(50)) }
                            finished()
                        }
                    } else {
                        self.preview = nil
                    }
                case let .failure(e): self.problem = e.message
                }
                model.refresh()
            }
        }
    }
}

extension GitAction {
    /// The message of the commit or stash it makes, if it makes one.
    var message: String? {
        switch self {
        case let .squash(_, message), let .commit(message, _), let .amend(message, _), let .stash(message): message
        default: nil
        }
    }

    func saying(_ text: String) -> GitAction {
        switch self {
        case let .squash(ids, _): .squash(ids: ids, message: text)
        case let .commit(_, all): .commit(message: text, all: all)
        case let .amend(_, all): .amend(message: text, all: all)
        case .stash: .stash(message: text)
        default: self
        }
    }

    /// The branch it makes, or the new name it gives one.
    var newBranch: String? {
        switch self { case let .createBranch(name, _, _): name; case let .renameBranch(_, name): name; default: nil }
    }

    /// A commit's id is shown short, a name whole.
    static func short(_ target: String) -> String { target.count == 40 && target.allSatisfy(\.isHexDigit) ? String(target.prefix(7)) : target }

    /// What it does, in Otto's words, not the agent's.
    var title: String {
        let short = Self.short
        switch self {
        case let .checkout(branch, _): return String(localized: "Check out \(branch)")
        case let .createBranch(name, nil, checkout):
            return checkout ? String(localized: "Create branch \(name) and check it out") : String(localized: "Create branch \(name)")
        case let .createBranch(name, start?, checkout):
            return checkout ? String(localized: "Create branch \(name) at \(short(start)) and check it out") : String(localized: "Create branch \(name) at \(short(start))")
        case let .renameBranch(name, newName): return String(localized: "Rename branch \(name) to \(newName)")
        case let .deleteBranch(name): return String(localized: "Delete branch \(name) here")
        case let .merge(branch): return String(localized: "Merge \(short(branch)) into the checked-out branch")
        case let .rebase(onto): return String(localized: "Rebase the checked-out branch onto \(short(onto))")
        case let .cherryPick(ids): return String(localized: "Cherry-pick \(ids.count) commits onto the checked-out branch")
        case let .revert(id): return String(localized: "Revert \(short(id)) with a new commit")
        case let .reset(target, _): return String(localized: "Reset the checked-out branch to \(short(target))")
        case let .squash(ids, _): return String(localized: "Join \(ids.count) commits into one")
        case let .commit(_, all): return all ? String(localized: "Commit all changes") : String(localized: "Commit what is staged")
        case let .amend(_, all): return all ? String(localized: "Amend the last commit with all changes") : String(localized: "Amend the last commit with what is staged")
        case .stash: return String(localized: "Stash all changes")
        case let .applyStash(_, pop): return pop ? String(localized: "Bring the changes back and remove the stash") : String(localized: "Bring the changes back and keep the stash")
        case .dropStash: return String(localized: "Delete the stash")
        case .fetch: return String(localized: "Fetch from all remotes")
        case .pull: return String(localized: "Pull into the checked-out branch")
        }
    }

    /// What becomes of changes, where the title doesn't say it.
    var effect: String? {
        guard case let .reset(_, mode) = self else { return nil }
        return switch mode {
        case .soft: String(localized: "The changes of the commits taken off it stay, staged.")
        case .mixed: String(localized: "The changes of the commits taken off it stay, unstaged.")
        case .keep: String(localized: "The changes of the commits taken off it go. Uncommitted changes stay.")
        case .hard: String(localized: "The changes of the commits taken off it go, and uncommitted changes too.")
        }
    }

    /// The stash it is about, unless an earlier step makes it.
    var stash: String? {
        switch self { case let .applyStash(id, _): id; case let .dropStash(id): id; default: nil }
    }
}

extension GitStep {
    /// Git makes no commit without one. An amended commit keeps the message it has.
    var needsMessage: Bool {
        switch action {
        case let .commit(message, _), let .squash(_, message): message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default: false
        }
    }
}

extension StepWarning {
    var text: String {
        switch self {
        case .pushed: String(localized: "Some of these commits are on the remote already. The next push will have to be a force push.")
        case .uncommitted: String(localized: "You have uncommitted changes, and they go. A checkpoint is taken first.")
        case .unmerged: String(localized: "This branch may have commits that are nowhere else. ⌥⌘Z brings it back.")
        }
    }
}

extension RepoModel {
    /// Opens the panel for an operation in plain words (⌘K). Asks before whether there is an agent.
    func tellOtto() {
        if let why = aiBlocker { alert = why } else if let telling { telling.called += 1 } else { telling = PlainWords() }
    }

    var canTellOtto: Bool { repo != nil && error == nil && operation == nil && !showingPlaces }
}

/// Over the end of the history, which shows how the steps will leave it: what to do, the steps in a line each, and the go-ahead.
struct PlainWordsPanel: View {
    let model: RepoModel
    let words: PlainWords
    @FocusState private var focus: Field?
    @State private var height: CGFloat = 0

    private enum Field: Hashable { case words, message(Int), name(Int) }

    private static let examples: [LocalizedStringResource] = [
        "Squash the last three commits", "Move the last commit to a new branch", "Undo the last merge but keep the files",
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(.secondary).frame(width: 18)
                TextField("What should happen?", text: Bindable(words).text, prompt: Text("Say what should happen, in any language"), axis: .vertical)
                    .textFieldStyle(.plain).font(.title3).lineLimit(1...4)
                    .focused($focus, equals: .words)
                    .disabled(words.working || words.run != nil)
                    .onSubmit(go)
                if words.asking { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 16).padding(.vertical, 13)
            if words.plan != nil || words.problem != nil || words.text.isEmpty {
                Divider()
                ScrollView {
                    middle.padding(.horizontal, 16).padding(.vertical, 11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(height, 190)) // as tall as the steps, up to that
            }
            Divider()
            footer.padding(.horizontal, 16).padding(.vertical, 10)
        }
        .frame(maxWidth: 760)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .ottoPanel), in: RoundedRectangle(cornerRadius: 14))
        // The panel's colour is see-through. The shadow is this shape's alone: on the whole panel, its text fields would cast one too.
        .background { RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .ottoPaper)).shadow(color: .black.opacity(0.5), radius: 20, y: 8) }
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(Color(nsColor: .separatorColor)) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tell Otto What to Do")
        .onAppear { DispatchQueue.main.async { focus = .words } }
        .onChange(of: words.called) { focus = .words }
        .onChange(of: words.plan == nil) { _, none in // straight to what is missing
            if !none, let n = words.plan?.steps.firstIndex(where: \.needsMessage) { focus = .message(n) }
        }
    }

    /// ↩: first the steps, then the go-ahead.
    private func go() {
        if words.plan == nil { words.ask(model) } else { words.start(model, finished: close) }
    }

    private func close() { model.telling = nil }

    @ViewBuilder private var middle: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let plan = words.plan {
                ForEach(Array(plan.steps.enumerated()), id: \.offset) { n, step in row(n, step) }
                if !plan.leftOut.isEmpty { note(plan.leftOut, "info.circle") }
                if let run = words.run, run.conflicts {
                    note(String(localized: "Step \(Int(run.done) + 1) stopped on conflicts. Close this and resolve them; the steps after it did not run."))
                } else if let problem = words.problem {
                    note(words.run.map { String(localized: "Step \(Int($0.done) + 1) failed, and the steps after it did not run.") + "\n" + problem } ?? problem)
                }
            } else if let problem = words.problem {
                note(problem)
            } else {
                ForEach(Self.examples, id: \.key) { example in
                    Button { words.text = String(localized: example); words.ask(model) } label: { Text(example) }.buttonStyle(.link)
                }
                .padding(.leading, 26)
            }
        }
    }

    private func note(_ text: String, _ icon: String = "exclamationmark.triangle") -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 18)
            Text(verbatim: text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ n: Int, _ step: GitStep) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                mark(n)
                switch step.action {
                case let .createBranch(_, start, checkout):
                    Text("Create branch").fixedSize()
                    name(n, step)
                    if let start { Text("at \(GitAction.short(start))").foregroundStyle(.secondary).lineLimit(1) }
                    if checkout { Text("and check it out").foregroundStyle(.secondary).fixedSize() }
                case let .renameBranch(old, _):
                    Text("New name of \(old):").lineLimit(1).truncationMode(.middle)
                    name(n, step)
                default:
                    Text(verbatim: step.action.title).lineLimit(2).fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                }
                if let message = step.action.message {
                    TextField("Message", text: Binding(get: { message }, set: { words.write($0, in: n, model) }), prompt: Text(prompt(n, step)), axis: .vertical)
                        .labelsHidden().textFieldStyle(.roundedBorder).lineLimit(1...5).frame(minWidth: 160)
                        .focused($focus, equals: .message(n))
                        .disabled(locked)
                        .onSubmit(go)
                } else {
                    Spacer(minLength: 0)
                }
                if step.files > 0 { Text("\(Int(step.files)) files").foregroundStyle(.secondary).fixedSize().help(files(step)) }
            }
            Group {
                if let effect = step.action.effect { Text(verbatim: effect) }
                if let id = step.action.stash, let stash = model.stashes.first(where: { $0.id == id }) { Text(verbatim: stash.message).lineLimit(1) }
            }
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.leading, 26)
            if words.badName == n, let problem = words.nameProblem { note(problem) }
            ForEach(step.warnings, id: \.self) { note($0.text) }
            if words.run == nil, let files = words.preview?.conflicts.first(where: { Int($0.step) == n })?.files {
                note(String(localized: "Conflicts are likely in \(Self.list(files)). Otto stops there and you resolve them.")).help(files.joined(separator: "\n"))
            }
        }
    }

    /// Names of a few files, without their folders.
    static func list(_ files: [String]) -> String {
        let names = files.prefix(3).map { ($0 as NSString).lastPathComponent }
        return (names + (files.count > 3 ? ["+\(files.count - 3)"] : [])).joined(separator: ", ")
    }

    private var locked: Bool { words.working || words.run != nil }

    private func name(_ n: Int, _ step: GitStep) -> some View {
        TextField("Branch name", text: Binding(get: { words.name(n) }, set: { words.rename(n, to: $0, model) }))
            .labelsHidden().textFieldStyle(.roundedBorder).frame(minWidth: 120, maxWidth: 240)
            .focused($focus, equals: .name(n))
            .disabled(locked)
            .onSubmit(go)
    }

    /// Which ones they are, for the pointer: the agent isn't told, but the user can see.
    private func files(_ step: GitStep) -> String {
        let stagedOnly = switch step.action { case .commit(_, false), .amend(_, false): true; default: false }
        let paths = Set(model.rows.filter { $0.staged || !stagedOnly }.map(\.path)).sorted()
        return (paths.prefix(20) + (paths.count > 20 ? ["…"] : [])).joined(separator: "\n")
    }

    private func prompt(_ n: Int, _ step: GitStep) -> String {
        if words.writing == n { return String(localized: "AI is writing a message…") }
        return switch step.action {
        case .amend: String(localized: "Keeps its message")
        case .stash: String(localized: "Message (optional)")
        default: String(localized: "Write a message for this commit")
        }
    }

    @ViewBuilder private func mark(_ n: Int) -> some View {
        Group {
            switch words.place(n) {
            case .done: Image(systemName: "checkmark.circle.fill").accessibilityLabel("Done")
            case .stopped: Image(systemName: "exclamationmark.circle.fill").accessibilityLabel("Stopped here")
            case .waiting: Text(verbatim: "\(n + 1)").monospacedDigit()
            }
        }
        .foregroundStyle(.secondary)
        .frame(width: 18)
    }

    /// What is going on, or why it can't go on.
    private var hint: String {
        guard let plan = words.plan else {
            if words.asking { return String(localized: "\(model.preferredAgent?.name ?? "AI") is working out the steps. Nothing changes yet.") }
            return String(localized: "You see the result before anything runs. Your words, commit messages and names of branches, tags and stashes are sent, and the changes when a commit needs a message.")
        }
        if words.run != nil || plan.steps.isEmpty { return "" }
        if words.nameProblem != nil { return String(localized: "The branch needs another name.") }
        if words.writing != nil { return String(localized: "AI is writing a message…") }
        if plan.steps.contains(where: \.needsMessage) { return String(localized: "The commit needs a message.") }
        if let preview = words.preview, !preview.coming.isEmpty || !preview.leaving.isEmpty {
            return String(localized: "Above is how the history will look. ⌥⌘Z undoes all of it.")
        }
        if plan.steps.contains(where: { $0.action == .pull }) { return String(localized: "What the pull brings is known once it has run.") }
        return String(localized: "⌥⌘Z undoes all of it.")
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if words.working || words.writing != nil { ProgressView().controlSize(.small) }
            if let run = words.run, run.done > 0 || run.conflicts, Int(run.done) < words.plan?.steps.count ?? 0 {
                Button("Undo What Was Done") {
                    model.perform { _ = try $0.undo() }
                    close()
                }
            }
            Text(verbatim: hint).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if words.run != nil {
                Button("Close", action: close).keyboardShortcut(.cancelAction)
            } else {
                Button("Cancel", action: close).keyboardShortcut(.cancelAction).disabled(words.working).fixedSize()
                if words.plan == nil {
                    Button(action: go) { label("Show") }.buttonStyle(.ottoProminent).keyboardShortcut(.defaultAction).disabled(!words.canAsk)
                } else if words.plan?.steps.isEmpty == false {
                    Button(action: go) { label("Do It") }.buttonStyle(.ottoProminent).keyboardShortcut(.defaultAction).disabled(!words.canRun)
                }
            }
        }
        .frame(minHeight: 22)
    }

    private func label(_ title: LocalizedStringKey) -> some View {
        HStack(spacing: 5) { Text(title); Image(systemName: "return").imageScale(.small).accessibilityHidden(true) }.fixedSize()
    }
}

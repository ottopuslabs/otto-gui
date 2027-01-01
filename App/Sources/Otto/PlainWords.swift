import OttoCore
import SwiftUI

/// A git operation the user describes in their own words: what was typed, the steps an agent makes of it,
/// and how far they got. Nothing runs before the user has seen the steps and agreed.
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
    private var stop = StopSignal()

    private var typed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canAsk: Bool { !typed.isEmpty && !asking && !working && plan == nil }
    /// There are steps, none has run, and every new commit has a message.
    var canRun: Bool { plan?.steps.isEmpty == false && plan?.steps.contains(where: \.needsMessage) == false && run == nil && !working }

    /// Where step `n` is after the run.
    enum Place { case waiting, done, stopped }
    func place(_ n: Int) -> Place {
        guard let run else { return .waiting }
        return n < Int(run.done) ? .done : n == Int(run.done) ? .stopped : .waiting
    }

    /// Ends the agent and drops what it said.
    func forget() {
        stop.stop()
        (plan, run, problem, asking) = (nil, nil, nil, false)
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
                case let .failure(e):
                    ActivityLog.shared.add("plain words failed: \(e.kind)")
                    self.problem = e.message
                }
            }
        }
    }

    func write(_ message: String, in step: Int) {
        guard let action = plan?.steps[step].action else { return }
        plan?.steps[step].action = action.saying(message)
    }

    /// Runs the steps. `finished` is called when all of them went through; else the steps show where it stopped.
    func start(_ model: RepoModel, finished: @escaping @MainActor () -> Void) {
        guard let repo = model.repo, let plan, canRun else { return }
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
                    if done { finished() }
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

    /// What it does, in Otto's words, not the agent's.
    var title: String {
        /// A commit's id is shown short, a name whole.
        func short(_ target: String) -> String { target.count == 40 && target.allSatisfy(\.isHexDigit) ? String(target.prefix(7)) : target }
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
    /// Opens the sheet for an operation in plain words (⌘K). Asks before whether there is an agent.
    func tellOtto() {
        if let why = aiBlocker { alert = why } else { telling = true }
    }

    var canTellOtto: Bool { repo != nil && error == nil && operation == nil && !showingPlaces }
}

struct PlainWordsSheet: View {
    let model: RepoModel
    @Environment(\.dismiss) private var dismiss
    @State private var words = PlainWords()
    @FocusState private var typing: Bool

    private static let examples: [LocalizedStringResource] = [
        "Squash the last three commits", "Move the last commit to a new branch", "Undo the last merge but keep the files",
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(.secondary)
                TextField("What should happen?", text: Bindable(words).text, prompt: Text("Say what should happen, in any language"), axis: .vertical)
                    .textFieldStyle(.plain).font(.title3).lineLimit(1...4)
                    .focused($typing)
                    .disabled(words.working || words.run != nil)
                    .onSubmit { words.ask(model) }
                if words.asking { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            buttons.padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(width: 560, height: 480)
        .interactiveDismissDisabled(words.working)
        .onAppear { typing = true }
        .onDisappear { words.forget() }
    }

    @ViewBuilder private var content: some View {
        if let plan = words.plan {
            steps(plan)
        } else if words.asking {
            Text("\(model.preferredAgent?.name ?? "AI") is working out the steps. Nothing changes yet.").foregroundStyle(.secondary)
        } else if let problem = words.problem {
            ContentUnavailableView {
                Label("No steps", systemImage: "exclamationmark.triangle")
            } description: {
                ScrollView { Text(problem).textSelection(.enabled) }
            } actions: {
                Button("Try Again") { words.ask(model) }
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text("For example:").foregroundStyle(.secondary)
                ForEach(Self.examples, id: \.key) { example in
                    Button { words.text = String(localized: example); words.ask(model) } label: { Text(example) }.buttonStyle(.link)
                }
                Spacer()
                Text("You see every step before anything runs. Your words, names of branches, tags and stashes, and commit messages are sent, no file names or contents.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func steps(_ plan: GitPlan) -> some View {
        Form {
            Section {
                if !plan.summary.isEmpty { Text(verbatim: plan.summary).textSelection(.enabled) }
                if !plan.leftOut.isEmpty {
                    Label { Text(verbatim: plan.leftOut).textSelection(.enabled) } icon: { Image(systemName: "info.circle") }
                }
                if let run = words.run, run.conflicts {
                    warning(String(localized: "Step \(Int(run.done) + 1) stopped on conflicts. Close this and resolve them; the steps after it did not run."))
                } else if let problem = words.problem {
                    warning(words.run.map { String(localized: "Step \(Int($0.done) + 1) failed, and the steps after it did not run.") + "\n" + problem } ?? problem)
                }
            }
            ForEach(Array(plan.steps.enumerated()), id: \.offset) { n, step in
                Section { row(n, step) }
            }
        }
        .formStyle(.grouped)
    }

    private func warning(_ text: String) -> some View {
        Label { Text(verbatim: text).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle") }
    }

    private func row(_ n: Int, _ step: GitStep) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                mark(n)
                Text(verbatim: step.action.title).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if step.files > 0 { Text("\(Int(step.files)) files").foregroundStyle(.secondary).fixedSize() }
            }
            Group {
                if let effect = step.action.effect { Text(verbatim: effect).foregroundStyle(.secondary) }
                if let id = step.action.stash, let stash = model.stashes.first(where: { $0.id == id }) {
                    Text(verbatim: stash.message).foregroundStyle(.secondary).lineLimit(1)
                }
                ForEach(step.commits, id: \.id) { commit in
                    HStack(spacing: 8) {
                        Text(verbatim: String(commit.id.prefix(7))).font(.callout.monospaced()).foregroundStyle(.secondary)
                        Text(verbatim: commit.summary).lineLimit(1).help(commit.summary)
                    }
                }
                if Int(step.count) > step.commits.count { Text("and \(Int(step.count) - step.commits.count) more").foregroundStyle(.secondary) }
                if let message = step.action.message {
                    TextField("Message", text: Binding(get: { message }, set: { words.write($0, in: n) }), prompt: Text(prompt(step)), axis: .vertical)
                        .labelsHidden().textFieldStyle(.roundedBorder).lineLimit(1...6)
                        .disabled(words.working || words.run != nil)
                }
                ForEach(step.warnings, id: \.self) { warning($0.text) }
            }
            .padding(.leading, 26)
        }
    }

    private func prompt(_ step: GitStep) -> String {
        switch step.action {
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

    private var buttons: some View {
        HStack {
            if words.working { ProgressView().controlSize(.small) }
            if let run = words.run, run.done > 0 || run.conflicts {
                Button("Undo What Was Done") {
                    model.perform { _ = try $0.undo() }
                    dismiss()
                }
            } else if words.canRun {
                Text("⌥⌘Z undoes all of it.").foregroundStyle(.secondary)
            }
            Spacer()
            if words.run != nil {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.ottoProminent)
            } else {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(words.working)
                if let plan = words.plan, !plan.steps.isEmpty {
                    Button("Run \(plan.steps.count) Steps") { words.start(model) { dismiss() } }
                        .buttonStyle(.ottoProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!words.canRun)
                        .help("⌘↩")
                } else {
                    Button("Show Steps") { words.ask(model) }
                        .buttonStyle(.ottoProminent)
                        .disabled(!words.canAsk)
                }
            }
        }
    }
}

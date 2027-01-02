import AppKit
import OttoCore
import SwiftUI

@main
struct OttoApp: App {
    init() {
        ActivityLog.shared.follow()
        // Messages, comments and suggested code go out as typed: no curly quotes, no long dashes, no corrected names.
        // The user's own text replacements stay.
        for key in ["NSAutomaticQuoteSubstitutionEnabled", "NSAutomaticDashSubstitutionEnabled", "NSAutomaticSpellingCorrectionEnabled"] {
            UserDefaults.standard.set(false, forKey: key)
        }
        // From Finder, PATH has the system's folders only. Reading status already runs git-lfs, so add
        // where Homebrew puts it; writes use the login shell's full PATH (core/src/ai.rs).
        setenv("PATH", "\(ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"):/opt/homebrew/bin:/usr/local/bin", 1)
        // A hook or an agent may end before it has read all that is sent to it: an error then, not the end of Otto.
        signal(SIGPIPE, SIG_IGN)
        // Needed when launched via `swift run` without an .app bundle.
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate()
    }

    var body: some Scene {
        // One repository (or worktree) per window; macOS merges windows into tabs on request.
        // A window opened without a path (first launch, ⌘N) shows the last repository.
        WindowGroup(for: String.self) { $path in RepoView(path: path) }
            .windowToolbarStyle(.unified(showsTitle: false)) // the toolbar names the repository itself
            .defaultSize(width: 1280, height: 840)
            .commands { RepositoryCommands(); UpdateCommands(); LogCommands() }
        Settings { SettingsView() }
    }
}

/// App menu ▸ Check for Updates…, right under About.
struct UpdateCommands: Commands {
    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { Task { await Updater.shared.checkNow() } }
        }
    }
}

extension ChangeRow {
    var pick: RepoModel.Pick { .init(self) }
}

/// What the window shows: the working tree, a commit from the history, a stash from the sidebar, what
/// changed since a checkpoint, or what the checked-out branch changed since it left another one.
enum HistorySelection: Hashable {
    case uncommitted
    case commit(String)
    case stash(String)
    case checkpoint(String)
    case branch(base: String)

    /// The commit whose files are shown, or compared with: stashes and checkpoints are commits too.
    var id: String? {
        switch self { case .uncommitted: nil; case let .commit(id), let .stash(id), let .checkpoint(id), let .branch(id): id }
    }
}

/// Receives watcher callbacks on a background thread and hops to the main actor.
final class WatchBridge: RepoObserver, @unchecked Sendable {
    private weak var model: RepoModel?
    init(model: RepoModel) { self.model = model }

    func onChange(event: ChangeEvent) {
        Task { @MainActor [weak model] in
            switch event {
            case .worktree: model?.refreshStatus()
            case .refs: model?.refresh()
            }
        }
    }
}

@MainActor @Observable
final class RepoModel {
    nonisolated static let logPage: UInt32 = 500

    var repo: RepoHandle?
    var branch = ""
    var rows: [ChangeRow] = []
    var log: [LogRow] = []
    /// The file whose diff is shown (the one clicked last); `marked` is everything picked in the list.
    var selected: ChangeRow? {
        didSet {
            if let s = selected, !marked.contains(Pick(s)) { marked = [Pick(s)] } // ↑/↓ and refreshes land on one file
            if selected != oldValue { loadDiff() }
        }
    }
    /// By path and side: the rows are made again on every refresh, their line counts change.
    struct Pick: Hashable {
        let path: String, staged: Bool
        init(_ row: ChangeRow) { (path, staged) = (row.path, row.staged) }
    }
    var marked: Set<Pick> = []
    var history: HistorySelection = .uncommitted {
        didSet {
            guard history != oldValue else { return }
            showingPlaces = false
            ActivityLog.shared.add("shows \(history.kind)")
            loadCommit()
            unfold(for: history)
        }
    }
    var commit: CommitDetail?
    var commitFiles: [FileChange] = []
    /// What changed since the checkpoint shown; `commitFiles` are its files. Nil while it is first read.
    private(set) var comparison: CheckpointChanges?
    /// Something changed while the first comparison was read, so it may be out of date already.
    @ObservationIgnored private var outdated = false
    /// Tests the uncommitted changes delete, take out or switch off, and those of `commitFiles`.
    private(set) var lostTests: [LostTest] = []
    private(set) var commitLostTests: [LostTest] = []
    var commitFile: FileChange? { didSet { if commitFile != oldValue { loadCommitDiff() } } }
    var commitDiff: FileDiff?
    /// The file `commitDiff` is of: the last one until the next one's diff is read.
    private(set) var commitDiffFile: FileChange?
    /// Bumped on every commit selection, so answers for a commit left behind (fast ↑/↓) are dropped.
    private var commitGeneration = 0
    private var lastCommitStep = Date.distantPast
    var diff: FileDiff?
    /// The row `diff` is of, as `commitDiffFile`.
    private(set) var diffRow: ChangeRow?
    private(set) var undoLabel: String?
    /// How often `wrote` was called: what a read that began before says about undo is out of date.
    @ObservationIgnored private var writes = 0
    var checkpoints: [Checkpoint] = []
    var branches: [BranchRow] = []
    var tags: [TagRow] = []
    var stashes: [StashRow] = []
    /// What is in the stashes shown so far, by id (see readStashFiles).
    var stashFiles: [String: [FileChange]] = [:]
    /// Files the Stash sheet is asking a message for; empty means all changes.
    var stashing: [String]?
    /// The local branch the Rename sheet is open for.
    var renaming: BranchRow?
    /// Commits by somebody else waiting for the cherry-pick sheet's answer.
    var foreignPick: ForeignPick?
    /// A branch to delete that is on a remote, or has one there, waiting for confirmation.
    var deleting: (branch: BranchRow, force: Bool)?
    /// Which refs the history walks; remembered across launches.
    var scope: LogScope = LogScope(stored: UserDefaults.standard.string(forKey: "historyScope")) {
        didSet {
            UserDefaults.standard.set(scope.stored, forKey: "historyScope")
            if scope != oldValue { viewChanged() }
        }
    }
    /// The branch or tag clicked in the sidebar: the history shows its commits instead of `scope`'s, without
    /// a checkout. Until another view is chosen, it is deleted, or another branch is checked out.
    private(set) var viewed: ViewedRef? { didSet {
            guard viewed != oldValue else { return }
            ActivityLog.shared.add(viewed == nil ? "usual history" : "history of one branch")
            viewChanged()
        }
    }
    /// What the history shows.
    var logScope: LogScope { viewed.map { .ref(name: $0.ref) } ?? scope }
    /// Search looks through all branches: asked for each time, as it is about the branch in view otherwise.
    var searchesAll = false { didSet { if searchesAll != oldValue { if asked != nil { ask() } else { search() } } } }
    /// The branch a search looks through: the one in view, else the checked-out one, whatever `scope` is.
    var searchScope: LogScope { searchesAll || listsCommits ? .all : viewed.map { .ref(name: $0.ref) } ?? .current }
    var searchedName: String { searchesAll || listsCommits ? LogScope.all.title : viewed?.name ?? branch }
    /// The search names its commits, as the one copied from an answer does: they are the same on any branch.
    var listsCommits: Bool { query.range(of: "^ *sha: *[0-9a-fA-F]{7,}([ ,]+[0-9a-fA-F]+)* *$", options: .regularExpression) != nil }

    /// The branch being checked out, until what is on screen is of it.
    private(set) var switching: ViewedRef?

    private func viewChanged() {
        reach = 0
        refresh()
        search()
    }

    /// Shows the history of a branch or tag, by its full name, from its newest commit `tip`.
    func view(_ ref: ViewedRef, tip: String) {
        showingPlaces = false
        reveal(tip)
        viewed = ref
    }

    /// Back from one branch's history to the usual one.
    func endView() {
        guard viewed != nil else { return }
        history = .uncommitted // the commit selected may not be in it
        viewed = nil
    }
    /// `scope` as a menu's checkable item: the View menu's and the history's.
    func scopeItem(_ scope: LogScope) -> Binding<Bool> {
        Binding(get: { self.viewed == nil && self.scope == scope }, set: { if $0 { self.endView(); self.scope = scope } })
    }
    /// Toolbar search: replaces the history with matching commits.
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            reading = false
            endQuestion()
            if query.isEmpty { searchesAll = false } else { showingPlaces = false } // results show in the history
            search()
        }
    }
    /// True while the user works below the history (file list, diff, commit box): the history then
    /// shrinks to a few rows so the code gets the room. Focusing the history brings it back.
    var reading = false
    /// Matching commits while searching; nil shows the full history.
    var results: [LogRow]?
    /// The question in the search field, once it was asked; `results` are then the commits of its answer.
    var asked: HistoryQuestion?
    /// Why the last search failed; it then has no results.
    private(set) var searchProblem: String?
    /// The most a search lists.
    nonisolated static let searchLimit = 1000
    /// Merged branches the history shows as one line: all of them (View ▸ Collapse Linear Branches)
    /// but those toggled, or only those toggled. Kept per repository.
    private(set) var foldAll = false
    private(set) var foldToggled: Set<String> = []
    /// The keys of the branches at the top of the sidebar. Kept per repository.
    private(set) var pins: Set<String> = []
    /// Where pins are kept; tests use their own.
    @ObservationIgnored var pinStore = UserDefaults.standard
    private var searchTask: Task<Void, Never>?
    /// The Add Repository sheet (the repository menu, ⌘O).
    var picking = false
    /// Commits the user wants to tidy up, in a sheet.
    var tidying: TidyRequest?
    /// Commits that look as if they were one; see `offer`.
    var tidyHint: TidyHint?
    /// The sheet is open in which the uncommitted changes are sorted into commits.
    var splitting = false
    /// What the user says should happen, in plain words, while the panel for it is open under the history.
    var telling: PlainWords? { didSet { if telling !== oldValue { oldValue?.end() } } }
    /// Release notes to write, in a sheet.
    var writingNotes: NotesRequest?
    /// The hook that stopped the last commit, while its sheet is open.
    var hookFailure: HookFailure? { didSet { if oldValue?.id != hookFailure?.id { oldValue?.stop.stop() } } }
    /// A push being looked at before it goes, in a sheet; `confirmedPush` is what the user agreed to there.
    var pushing: PushRequest?
    @ObservationIgnored var confirmedPush: (seen: Outgoing, force: Bool)?
    /// Pull was chosen there: it runs once the sheet is gone, which then comes back.
    @ObservationIgnored var pullsBeforePush = false
    /// The list of checkpoints is open, to delete some.
    var managingCheckpoints = false
    /// The sheet with all worktrees is open, those with these paths selected.
    var managingWorktrees: Set<String>?
    /// What to do once that sheet is gone.
    @ObservationIgnored var afterWorktrees: (@MainActor () -> Void)?
    /// The open repository's folder; empty before one is open.
    private(set) var path = ""
    /// Commit messages not committed yet, per repository: kept while looking at commits or other repositories.
    /// Not observed: the commit box writes it on every keystroke, and has the text itself.
    @ObservationIgnored var drafts: [String: (summary: String, details: String)] = [:]
    /// Bumped when an agent's message lands in `drafts`, for the commit box to show it.
    var suggested = 0
    /// Repositories an agent is writing a commit message for. Here, not in the commit box: that view
    /// is recreated when the layout turns or a commit is looked at, and would lose the answer.
    var writing: [String: StopSignal] = [:]
    /// Name of the running network operation, if any.
    var busy: String?
    /// Merges and rebases asked for while something else runs: each has its turn after it.
    private var queued: [@MainActor () -> Void] = []
    /// The operation that just finished, shown briefly in the toolbar.
    var notice: String?
    /// AI agents installed on this machine (looked up once, off the main thread).
    var installedAgents: [AgentKind] = []
    /// Those and the servers that are set up in Settings.
    var agents: [AgentKind] { installedAgents + AgentServers.shared.agents }
    /// Merge / rebase / cherry-pick / revert in progress.
    var operation: OperationState?
    var worktrees: [WorktreeRow] = []
    /// A branch that should be checked out here but is in another worktree: the window asks what to do.
    var elsewhere: Elsewhere?
    /// The window it is shown in, for going to a worktree that is already open.
    @ObservationIgnored weak var window: NSWindow?
    /// `git config otto.ai` for this repository.
    var aiEnabled = true
    /// AI proposals per conflicted file, waiting for the user's review, with the conflicts they are
    /// for: a rebase can stop on the same file again. Each answer has an id: an agent may give the same one twice.
    var proposals: [String: (regions: [ConflictRegion], answers: [Proposal], id: UUID)] = [:]
    /// Results being edited, per conflicted file.
    var merges: [String: MergeDocument] = [:]
    /// The conflicted file the merge page shows; nil while the window has its normal layout.
    var merging: String? {
        didSet { if merging != oldValue { ActivityLog.shared.add(merging == nil ? "merge page closed" : "merge page") } }
    }
    /// The files that still have conflicts, and with them the ones resolved since the operation stopped.
    private(set) var unresolved: [String] = []
    private(set) var mergeFiles: [String] = []
    @ObservationIgnored private var operating = false
    /// Files the agent is working on right now.
    var proposing: Set<String> = []
    /// Reviews by an agent, for what they are of. Kept until closed, or another repository is opened.
    var reviews: [HistorySelection: ReviewSession] = [:]
    /// Files with suggestions come first, the most serious on top.
    var bySeverity = UserDefaults.standard.object(forKey: "bySeverity") as? Bool ?? true {
        didSet { UserDefaults.standard.set(bySeverity, forKey: "bySeverity") }
    }
    /// What changed since a checkpoint, by its id. Kept until closed, or another repository is opened.
    var summaries: [String: SummarySession] = [:]
    /// The suggestion the reader went to last.
    var revealed: UUID? { didSet { if revealed != nil { revealedThread = nil } } }
    /// What is written on the checked-out branch's pull request; see `shownDiscussion`.
    var discussion: Discussion?
    var discussing = false
    var discussionProblem: String?
    /// Threads the site is being asked to resolve or reopen, by their ids.
    var settling: Set<String> = []
    /// Threads resolved here a moment ago: they stay where they were, folded, until the reader moves on.
    var settledHere: Set<String> = []
    /// Bumped when something was written on the pull request: what was asked before that is out of date.
    @ObservationIgnored var discussionChanges = 0
    var showingDiscussion = false
    @ObservationIgnored var discussionRead: Date?
    /// The thread the reader went to from the window with all of them.
    var revealedThread: String?
    var openingPullRequest = false
    /// The changes of the open pull request are being fetched to be shown.
    var fetchingPullRequest = false
    /// The open pull request a review is being written for, in a sheet.
    var postingReview: PullRequest?
    /// The page with every branch's place among the environments is shown instead of the history.
    var showingPlaces = false { didSet { if showingPlaces != oldValue { ActivityLog.shared.add(showingPlaces ? "environments page" : "environments page closed") } } }
    /// The test pool being rebuilt; shown on that page.
    var rebuild: PoolRebuild?
    /// What ⌥⌘Z is about, and its name. While a pool's conflicts are on screen: the files resolved for the
    /// one shown, not what came before it and not the user's own work, which isn't in sight.
    var undoable: (RepoModel, String?) {
        guard showingPlaces, rebuild?.conflict != nil, let build = rebuild?.build else { return (self, undoLabel) }
        return (build, build.mergeFiles.count > build.unresolved.count ? build.undoLabel : nil)
    }
    /// What Continue does instead, in a pool being built.
    @ObservationIgnored var continuing: (@MainActor () -> Void)?
    var preferredAgentName: String {
        get { UserDefaults.standard.string(forKey: "preferredAgent") ?? "Claude" }
        set { UserDefaults.standard.set(newValue, forKey: "preferredAgent") }
    }

    /// The one chosen in Settings. Another one only while none was chosen: code must not go where the user didn't send it.
    var preferredAgent: AgentKind? {
        let chosen = agents.first { $0.name == preferredAgentName }
        return chosen ?? (UserDefaults.standard.string(forKey: "preferredAgent") == nil ? agents.first : nil)
    }

    /// Why AI buttons are disabled, or nil when they work.
    var aiBlocker: String? {
        if !aiEnabled { return String(localized: "AI is off for this repository (Repository ▸ Allow AI in This Repository)") }
        if agents.isEmpty { return String(localized: "Choose an AI agent or a model in Settings to use AI") }
        if preferredAgent == nil { return String(localized: "\(AgentProvider.named(preferredAgentName).title) isn't ready. Install it or finish setting it up in Settings.") }
        return nil
    }
    /// Repository can't be read at all: replaces the content.
    var error: String?
    /// An operation failed (git's own message): shown as an alert.
    var alert: String? { didSet { if alert != nil { ActivityLog.shared.add("alert") } } }
    /// A read is running; `waiting` is the one to start after it (true: everything, false: status).
    private(set) var refreshing = false
    private var waiting: Bool?
    /// What the history, tags and checkpoints on screen were read for. They can't have changed while it's the same.
    private var shown: (refs: UInt64, scope: LogScope)?
    private var logLoading = false
    private var logDone = false
    /// Rows to load at least, to reach a commit chosen outside the history.
    private var reach: UInt32 = 0
    /// What `log` is the history of.
    private var logged: LogScope?

    /// Shows the repository at `path`, in place of the one open. Returns what went wrong, if anything;
    /// the open one then stays.
    @discardableResult
    func open(_ path: String, remember: Bool = true) -> String? {
        do {
            let repo = try RepoHandle.open(path: path)
            let root = URL(fileURLWithPath: repo.workdir()).path // `path` may be a folder inside it
            if remember { Repositories.remember(root) }
            if root == self.path { return nil }
            close()
            (self.repo, self.path) = (repo, root)
            ActivityLog.shared.add("repository opened")
            let folds = UserDefaults.standard.dictionary(forKey: "folds")?[root] as? [String: Any]
            (foldAll, foldToggled) = (folds?["all"] as? Bool ?? false, Set(folds?["toggled"] as? [String] ?? []))
            repo.setFolds(all: foldAll, toggled: Array(foldToggled))
            pins = Pins.load(root, from: pinStore)
            // First, as the read begins at once: what changes during it is then read again.
            let watching = Result { try repo.watch(observer: WatchBridge(model: self)) }
            refresh()
            loadIdentity()
            try watching.get()
            if UserDefaults.standard.object(forKey: "maintenance") as? Bool ?? true {
                Task.detached(priority: .background) { _ = try? repo.maintain() }
            }
            Task.detached(priority: .background) { repo.sweepPools() }
            if installedAgents.isEmpty {
                Task.detached {
                    let found = availableAgents()
                    await MainActor.run { self.installedAgents = found }
                }
            }
            return nil
        } catch {
            ActivityLog.shared.add("repository not opened: \(error.kind)")
            return error.message
        }
    }

    /// Forgets everything that belonged to the open repository. Work still running for it finds
    /// `isOpen` false and drops its answer.
    private func close() {
        repo?.cancelSearch()
        endQuestion()
        hookFailure = nil
        rebuild?.discard()
        rebuild = nil
        repo = nil
        (history, selected, commitFile) = (.uncommitted, nil, nil)
        (marked, lostTests) = ([], [])
        (branch, rows, log, branches, tags, stashes, stashFiles) = ("", [], [], [], [], [], [:])
        (undoLabel, checkpoints, operation, worktrees, elsewhere, managingWorktrees) = (nil, [], nil, [], nil, nil)
        (proposals, proposing, identity, error, notice) = ([:], [], nil, nil, nil)
        (merges, merging, unresolved, mergeFiles, operating) = ([:], nil, [], [], false)
        (tidyHint, tidying, splitting, writingNotes) = (nil, nil, false, nil)
        (pushing, confirmedPush, pullsBeforePush, telling) = (nil, nil, false, nil)
        reviews.values.forEach { $0.stop.stop() }
        summaries.values.forEach { $0.stop.stop() }
        summaries = [:]
        (reviews, revealed, openingPullRequest, showingPlaces) = ([:], nil, false, false)
        (discussion, discussing, discussionProblem, showingDiscussion) = (nil, false, nil, false)
        (discussionRead, revealedThread, fetchingPullRequest, postingReview) = (nil, nil, false, nil)
        (settling, settledHere) = ([], [])
        (query, results, reading, logLoading, logDone) = ("", nil, false, false, false)
        (viewed, searchesAll, searchProblem, reach, logged) = (nil, false, nil, 0, nil)
        switching = nil
        queued = []
        (refreshing, waiting, shown) = (false, nil, nil)
    }

    func isOpen(_ repo: RepoHandle) -> Bool { self.repo === repo }

    /// The branch of the same name on the remote that local branch `b` tracks. One started from
    /// origin/main tracks that too, but it isn't the branch's own to rename or delete.
    func published(_ b: BranchRow) -> BranchRow? {
        branches.first { $0.remote && $0.name == b.upstream && $0.name == "\($0.remoteName ?? "")/\(b.name)" }
    }

    /// `key` is a branch's or a folder's, see `Pins`.
    func togglePin(_ key: String) {
        pins.formSymmetricDifference([key])
        Pins.save(pins, for: path, in: pinStore)
    }

    /// Pins `name` when `b`, renamed to it in the repository at `path`, was pinned. The old name keeps
    /// its pin, for when the rename is undone. Another repository may be open by now.
    func copyPin(of b: BranchRow, to name: String, in path: String) {
        var pins = Pins.load(path, from: pinStore)
        guard pins.contains(Pins.key(b)) else { return }
        pins.insert(Pins.key(name, remote: b.remote))
        Pins.save(pins, for: path, in: pinStore)
        if path == self.path { self.pins = pins }
    }

    func refresh() { read(everything: true) }

    /// Files or the index changed: status and the open diff; history and branch can't have moved.
    func refreshStatus() { read(everything: error != nil) } // it may be readable again

    /// One read at a time, so an older one can't win. What is asked for meanwhile, however often (an
    /// agent or a rebase writing hundreds of files), is one more read after it.
    private func read(everything: Bool) {
        guard let repo else { return }
        if refreshing { waiting = everything || waiting == true; return }
        refreshing = true
        // Begun here, not in the task below: at launch the main thread is busy with the window for a while yet.
        let reading = everything ? beginReading(repo) : nil
        Task {
            if let reading { await show(reading, of: repo) } else { await readStatus(repo) }
            guard isOpen(repo) else { return }
            refreshing = false
            if let next = waiting {
                waiting = nil
                read(everything: next)
            }
        }
    }

    // Below, `async let` reads off the main thread, all at once: it takes as long as the slowest one.

    private func readStatus(_ repo: RepoHandle) async {
        async let status = try? repo.statusWithLostTests()
        async let state = try? repo.operationState()
        let (read, operation) = await (status, state)
        guard let (rows, lostTests) = read, isOpen(repo) else { return }
        if rows.count != self.rows.count { ActivityLog.shared.add("status: \(rows.count) files") } // an agent at work: many reads a minute
        (self.rows, self.lostTests) = (rows, lostTests)
        self.operation = operation
        reselect(in: rows)
        await recompare(repo)
    }

    /// Follows the working tree while a comparison is shown: the open file stays open. Part of the
    /// reads above, so however often an agent writes, one runs at a time.
    private func recompare(_ repo: RepoHandle) async {
        guard isOpen(repo), case let .checkpoint(id) = history else { return }
        guard let old = comparison else { outdated = true; return }
        let generation = commitGeneration
        // Fails when a file goes away halfway: what is shown stays until the next change.
        let read = await Task.detached { () -> (CheckpointChanges, [LostTest])? in
            guard let changes = try? repo.checkpointChanges(id: id) else { return nil }
            return (changes, repo.lostTests(.checkpoint(id: id, tree: changes.tree), among: changes.files))
        }.value
        guard let (new, lost) = read, new != old, isOpen(repo), generation == commitGeneration else { return }
        comparison = new
        guard new.tree != old.tree else { return }
        (commitFiles, commitLostTests) = (lost.leading(new.files, path: \.path), lost)
        diffed = nil
        let file = commitFiles.first { $0.path == commitFile?.path } ?? commitFiles.first
        if file == commitFile { loadCommitDiff() } else { commitFile = file }
    }

    /// What a read of everything found. The history, tags and checkpoints only when they can have `moved`.
    private struct Reading {
        let name: Result<String, Error>, status: Result<([ChangeRow], [LostTest]), Error>, log: Result<[LogRow], Error>?
        let operation: OperationState?, undoLabel: String?, stashes: [StashRow], branches: [BranchRow], worktrees: [WorktreeRow]
        let aiEnabled: Bool, tags: [TagRow]?, checkpoints: [Checkpoint]?, hint: TidyHint?
        let refs: UInt64?, moved: Bool
        /// What was asked for, and `writes` when it was.
        let scope: LogScope, history: HistorySelection, loaded: UInt32, limit: UInt32, writes: Int
    }

    private func beginReading(_ repo: RepoHandle) -> Task<Reading, Never> {
        let (scope, shown, reach, writes, selection) = (logScope, shown, reach, writes, history)
        // As many rows as are loaded: one page only would throw a reader far down back to the top.
        let loaded = scope == logged ? UInt32(log.count) : 0
        let limit = max(Self.logPage, loaded, reach)
        return Task.detached(priority: .userInitiated) {
            async let name = Result { try repo.headName() }
            async let status = Result { try repo.statusWithLostTests() }
            async let state = try? repo.operationState()
            async let undo = repo.undoLabel()
            async let stashList = (try? repo.stashes()) ?? []
            async let branchList = (try? repo.branches()) ?? []
            async let worktreeList = (try? repo.worktrees()) ?? []
            async let ai = (try? repo.aiEnabled()) ?? true
            async let version = try? repo.refsVersion()

            let refs = await version // before what depends on it: a change in between is then read next time
            let moved = refs == nil || refs != shown?.refs || scope != shown?.scope || reach > loaded
            async let history = moved ? Result { try repo.log(skip: 0, limit: limit, scope: scope) } : nil
            async let tagList = moved ? try? repo.tags() : nil
            async let checkpointList = moved ? try? repo.checkpoints() : nil
            async let tidy = moved ? (try? repo.tidyHint()) ?? nil : nil
            return await Reading(name: name, status: status, log: history, operation: state, undoLabel: undo, stashes: stashList,
                                 branches: branchList, worktrees: worktreeList, aiEnabled: ai, tags: tagList, checkpoints: checkpointList,
                                 hint: tidy, refs: refs, moved: moved, scope: scope, history: selection, loaded: loaded,
                                 limit: limit, writes: writes)
        }
    }

    private func show(_ reading: Task<Reading, Never>, of repo: RepoHandle) async {
        let read = await reading.value
        let (branch, found, log) = (read.name, read.status, read.log)
        let (stashes, branches, worktrees, tags, checkpoints) = (read.stashes, read.branches, read.worktrees, read.tags, read.checkpoints)
        let (refs, moved, scope, loaded, limit) = (read.refs, read.moved, read.scope, read.loaded, read.limit)
        guard isOpen(repo) else { return }
        // Nothing waits from here on, so it all appears together.
        aiEnabled = read.aiEnabled
        operation = read.operation
        self.worktrees = worktrees
        if writes == read.writes { undoLabel = read.undoLabel }
        self.branches = branches
        if busy == nil { switching = nil }
        self.stashes = stashes
        if moved { (self.tags, self.checkpoints, self.shown) = (tags ?? [], checkpoints ?? [], nil) }
        if moved { offer(read.hint) }
        // Applied with its removal, deleted, or taken by another tool: back to the changes. One chosen while
        // this was read may be newer than what was found; the next read knows it.
        let known = history == read.history
        if known, case let .stash(id) = self.history, !stashes.contains(where: { $0.id == id }) { self.history = .uncommitted }
        if known, case let .checkpoint(id) = self.history, let checkpoints, !checkpoints.contains(where: { $0.id == id }) { self.history = .uncommitted }
        do {
            let (branch, (rows, lostTests), log) = (try branch.get(), try found.get(), try log?.get())
            if branch != self.branch { // another branch has other changes
                reviews = reviews.filter { if case .branch = $0.key { false } else { true } }
            }
            if moved, case .branch = self.history {
                loadCommit(keeping: commitFile?.path)
                if discussion != nil { loadDiscussion() } // a new commit moves the lines the threads are on
            }
            let switched = !self.branch.isEmpty && branch != self.branch
            self.branch = branch; self.rows = rows; self.lostTests = lostTests; self.error = nil
            // A view ends with its branch, and with a checkout, which is about the branch checked out.
            if let viewed, let tags, switched || scope == logScope && !viewed.exists(branches, tags, worktrees) { self.viewed = nil }
            // More pages landed while this read ran: its rows would throw a reader far down back to the
            // top, so keep them and read again with the larger limit.
            if log != nil, scope != logScope {
                waiting = true // another view was chosen meanwhile
            } else if log != nil, loaded > 0, UInt32(self.log.count) > limit {
                waiting = true
            } else if let log {
                (self.log, logged) = (log, scope)
                logDone = log.count < limit
                if reach <= limit { reach = 0 }
                if let refs, tags != nil, checkpoints != nil { self.shown = (refs, scope) } // else read again next time
                if !query.isEmpty { search() } // what was found may have moved too
            }
            ActivityLog.shared.add("read: \(rows.count) files, \(self.log.count) commits, \(branches.count) branches, \(worktrees.count) worktrees"
                + (operation == nil ? "" : ", operation in progress"))
            reselect(in: rows)
            ActivityLog.shared.showsFirstRepository()
        } catch {
            ActivityLog.shared.add("not read: \(error.kind)")
            self.error = error.message
        }
        await recompare(repo)
    }

    /// Runs a write off the main thread; a failure becomes an alert. Refreshes afterwards
    /// (the watcher would too, but this keeps undo state and checkpoints in sync immediately).
    func perform(_ work: @escaping @Sendable (RepoHandle) throws -> Void, then success: (@MainActor () -> Void)? = nil,
                 file: StaticString = #fileID, line: UInt = #line) {
        guard let repo else { return }
        ActivityLog.shared.add("write from \(file):\(line)")
        Task.detached {
            do {
                try work(repo)
                ActivityLog.shared.add("written")
                let done = repo.undoLabel()
                await MainActor.run {
                    success?()
                    if self.isOpen(repo) { self.wrote(undo: done); self.announce(done) }
                }
            } catch {
                ActivityLog.shared.add("not written: \(error.kind)")
                await MainActor.run {
                    if case let .Hook(hook, output)? = error as? CoreError, self.isOpen(repo) {
                        self.hookFailure = HookFailure(hook: hook, output: output)
                    } else {
                        self.alert = error.message
                    }
                }
            }
            await MainActor.run { self.refresh() }
        }
    }

    /// Picks commits of your own at once; asks first when somebody else wrote any of them.
    func cherryPick(_ ids: [String]) {
        guard let repo else { return }
        Task.detached {
            let others = (try? repo.foreignCommits(ids: ids)) ?? [] // picking then fails with git's reason
            await MainActor.run {
                guard self.isOpen(repo) else { return }
                if others.isEmpty { self.perform { try $0.cherryPick(ids: ids) } } else { self.foreignPick = ForeignPick(ids: ids, commits: others) }
            }
        }
    }

    /// The name and email commits get here, for the profile in the sidebar.
    var identity: Identity?

    func loadIdentity() {
        guard let repo else { return }
        Task.detached {
            let id = try? repo.identity()
            await MainActor.run { if self.isOpen(repo) { self.identity = id } }
        }
    }

    func openInEditor(_ path: String) {
        guard let repo else { return }
        Editor.open(URL(fileURLWithPath: repo.workdir()).appending(path: path), with: (try? repo.editor()) ?? "")
    }

    /// Opens .ottoignore in the editor, creating it with a comment if needed.
    func editOttoignore() {
        guard let repo else { return }
        let url = URL(fileURLWithPath: repo.workdir()).appendingPathComponent(".ottoignore")
        if !FileManager.default.fileExists(atPath: url.path) {
            try? "# Files Otto never sends to AI, one pattern per line (like .gitignore).\n".write(to: url, atomically: true, encoding: .utf8)
        }
        openInEditor(".ottoignore")
    }

    /// Something was done that ⌥⌘Z takes back from now on, not only once the refresh is through.
    func wrote(undo label: String?) {
        undoLabel = label
        writes += 1
    }

    /// Shows what just happened in the toolbar for a few seconds.
    func announce(_ text: String?) {
        guard let text else { return }
        notice = text
        Task {
            try? await Task.sleep(for: .seconds(3))
            if notice == text { notice = nil }
        }
    }

    /// Network operation: shows `label` with a spinner and blocks a second one until it finishes.
    func sync(_ label: LocalizedStringResource, done: LocalizedStringResource, _ work: @escaping @Sendable (RepoHandle) throws -> Void,
              then success: (@MainActor () -> Void)? = nil, file: StaticString = #fileID, line: UInt = #line) {
        run(label, work, then: { _ in
            success?()
            self.announce(String(localized: done))
        }, file: file, line: line)
    }

    /// Runs `work` off the main thread while the toolbar shows `label`, then hands over what it found.
    private func run<Found: Sendable>(_ label: LocalizedStringResource, _ work: @escaping @Sendable (RepoHandle) throws -> Found,
                                      then success: @escaping @MainActor (Found) -> Void, file: StaticString, line: UInt) {
        guard busy == nil, let repo else { return }
        ActivityLog.shared.add("sync from \(file):\(line)")
        busy = String(localized: label)
        Task.detached {
            let result = Result { try work(repo) }
            ActivityLog.shared.add("sync ended")
            await MainActor.run {
                switch result {
                case let .success(found): success(found)
                case let .failure(error):
                    ActivityLog.shared.add("sync failed: \(error.kind)")
                    self.alert = error.message
                }
                self.busy = nil
                self.refresh()
                while self.busy == nil, !self.queued.isEmpty { self.queued.removeFirst()() }
            }
        }
    }

    /// The two ways to bring branches together.
    enum Joining { case merge, rebase }

    /// Merges `source` into the local branch `target`, or rebases `target` onto it. Switches to `target`
    /// first when it isn't checked out. The toolbar says that it runs and what came of it, also when
    /// there was nothing to do; conflicts have their own banner.
    func join(_ how: Joining, _ source: String, _ target: String, file: StaticString = #fileID, line: UInt = #line) {
        guard let repo else { return }
        if asksElsewhere(target) { return }
        guard busy == nil else {
            queued.append { [weak self] in self?.join(how, source, target, file: file, line: line) }
            return
        }
        run(how == .merge ? "Merging…" : "Rebasing…", { repo -> (changed: Bool, undo: String?, stopped: Bool) in
            // Asked now: `branch` is from the last refresh, and an earlier one in the queue may have switched.
            if try repo.headName() != target { try repo.checkout(name: target, remote: false) }
            let before = try repo.headCommit()
            switch how {
            case .merge: try repo.merge(branch: source)
            case .rebase: try repo.rebase(onto: source)
            }
            let stopped = try repo.operationState() != nil
            return (try stopped || repo.headCommit() != before, repo.undoLabel(), stopped)
        }, then: { [self] end in
            guard isOpen(repo) else { return }
            wrote(undo: end.undo)
            if end.stopped { return }
            if end.changed { announce(end.undo) }
            else if how == .merge { announce(String(localized: "\(target) already contains \(source)")) }
            else { announce(String(localized: "\(target) is already based on \(source)")) }
        }, file: file, line: line)
    }

    /// Asks what to do when another worktree has the local branch `name` checked out: it can't be here as well.
    func asksElsewhere(_ name: String) -> Bool {
        guard let b = branches.first(where: { !$0.remote && $0.name == name }), let worktree = holder(of: b) else { return false }
        elsewhere = Elsewhere(branch: b, worktree: worktree)
        return true
    }

    /// Switches to a branch: its row and the toolbar say so while it runs, and the toolbar once it is done.
    /// The history then shows that branch from the top, its working tree selected. One that another
    /// worktree has checked out can't be here as well: asks what to do.
    func checkout(_ b: BranchRow, then: (@MainActor () -> Void)? = nil) {
        guard !b.isHead, busy == nil, repo != nil else { return }
        if let worktree = holder(of: b) { elsewhere = Elsewhere(branch: b, worktree: worktree); return }
        let name = b.remoteName.map { String(b.name.dropFirst($0.count + 1)) } ?? b.name // the local branch it becomes
        switching = ViewedRef(b)
        sync("Switching to \(name)…", done: "Switched to \(name)", { try $0.checkout(name: b.name, remote: b.remote) }, then: { [self] in
            (viewed, history) = (nil, .uncommitted)
            then?()
        })
    }

    /// Keeps the open file across refreshes. After staging, the same file moves to the other side:
    /// follow it while its own side has nothing left.
    private func reselect(in rows: [ChangeRow]) {
        let conflicted = Set(rows.filter { $0.kind == .conflicted }.map(\.path))
        proposals = proposals.filter { conflicted.contains($0.key) } // resolved: its answers are used up
        if merges.keys.contains(where: { !conflicted.contains($0) }) { merges = merges.filter { conflicted.contains($0.key) } }
        trackMerge(rows.filter { $0.kind == .conflicted }.map(\.path))
        // Staged files follow to the other side; files that went away drop out.
        marked = Set(marked.compactMap { p in
            rows.first { Pick($0) == p }.map(Pick.init) ?? rows.first { $0.path == p.path }.map(Pick.init)
        })
        guard let s = selected else { selected = rows.first; return } // show something right away
        if rows.contains(s) { loadDiff(); return }
        // Same file and side with new line counts, else the file on the other side.
        selected = rows.first { $0.path == s.path && $0.staged == s.staged } ?? rows.first { $0.path == s.path }
            ?? listed.first { marked.contains(Pick($0)) } // gone: another picked file takes the diff
    }

    /// Keeps the merge page's files. A file resolved while it is shown makes room for the next one, and
    /// the page closes when the operation is over.
    private func trackMerge(_ conflicted: [String]) {
        let before = unresolved
        if unresolved != conflicted { unresolved = conflicted }
        let new = conflicted.filter { !mergeFiles.contains($0) }
        if !new.isEmpty { mergeFiles += new }
        let over = operating && operation == nil
        operating = operation != nil
        if conflicted.isEmpty, over || (merging == nil && operation == nil) {
            if !mergeFiles.isEmpty { mergeFiles = [] }
            if merging != nil { merging = nil }
        } else if let file = merging, !conflicted.contains(file), before.contains(file) || before.isEmpty {
            let at = mergeFiles.firstIndex(of: file).map { $0 + 1 } ?? 0
            if let next = (mergeFiles[at...] + mergeFiles[..<at]).first(where: conflicted.contains) { merging = next }
        }
    }

    /// Finishes the operation, or goes on to the next conflicts of a rebase.
    func continueMerge() {
        if let continuing { continuing(); return }
        perform({ try $0.continueOperation() }) { self.mergeFiles = [] }
    }

    func toggleStage(_ row: ChangeRow) {
        perform { row.staged ? try $0.unstage(paths: [row.path]) : try $0.stage(paths: [row.path]) }
    }

    /// The list as shown: unstaged, then staged.
    var listed: [ChangeRow] { section(staged: false) + section(staged: true) }
    func section(staged: Bool) -> [ChangeRow] { inReviewOrder(rows.filter { $0.staged == staged }, path: \.path) }

    /// The list's selection changed: the diff follows the file clicked last (the new one at the far end of a range).
    func select(_ picks: Set<Pick>) {
        let rows = listed
        let added = rows.indices.filter { picks.contains(Pick(rows[$0])) && !marked.contains(Pick(rows[$0])) }
        marked = picks
        if let last = added.last, let first = added.first {
            let old = selected.flatMap { s in rows.firstIndex(of: s) }
            selected = rows[old.map { last > $0 ? last : first } ?? last]
        } else if let s = selected, picks.contains(Pick(s)) {
            return
        } else {
            selected = rows.last { picks.contains(Pick($0)) }
        }
    }

    /// What a menu or key acts on: the whole selection when `row` is part of it, else `row` alone.
    func targets(for row: ChangeRow?) -> [ChangeRow] {
        guard let row else { return listed.filter { marked.contains(Pick($0)) } }
        return marked.contains(Pick(row)) ? listed.filter { marked.contains(Pick($0)) } : [row]
    }

    /// Each file goes to the other side.
    func toggleStage(_ rows: [ChangeRow]) {
        let unstaged = rows.filter { !$0.staged }.map(\.path)
        // A partly staged file picked on both sides gets staged in full, not toggled twice.
        let staged = rows.filter { $0.staged && !unstaged.contains($0.path) }.map(\.path)
        perform {
            if !unstaged.isEmpty { try $0.stage(paths: unstaged) }
            if !staged.isEmpty { try $0.unstage(paths: staged) }
        }
    }

    func stash(_ rows: [ChangeRow]) {
        stashing = Array(Set(rows.map(\.path))).sorted()
    }

    func stageAll(_ rows: [ChangeRow], staged: Bool) {
        let paths = rows.map(\.path)
        perform { staged ? try $0.unstage(paths: paths) : try $0.stage(paths: paths) }
    }

    func discard(_ rows: [ChangeRow]) {
        perform { try $0.discard(rows: rows) }
    }

    func applyHunk(_ hunk: Hunk, lines: [UInt32]?, action: HunkAction) {
        guard let row = diffRow else { return } // the file the hunk was shown for
        perform { try $0.applyHunk(row: row, hunk: hunk, lines: lines, action: action) }
    }

    /// `keeping` is the file to stay at, when it is still among them.
    func loadCommit(keeping: String? = nil) {
        commitGeneration += 1
        let generation = commitGeneration
        (comparison, outdated, commitLostTests) = (nil, false, [])
        guard let repo, let id = history.id else {
            (commit, commitFiles, commitFile, commitDiff) = (nil, [], nil, nil)
            return
        }
        if case .checkpoint = history { loadComparison(repo, id, generation); return }
        let history = history
        // ↓ held: steps come every ~60 ms. A step soon after another waits a moment and is dropped
        // if the next one arrives, so only the commit the arrow rests on is read and drawn.
        let now = Date.now, rapid = now.timeIntervalSince(lastCommitStep) < 0.15
        lastCommitStep = now
        Task.detached {
            if rapid {
                try? await Task.sleep(for: .milliseconds(40))
                guard await MainActor.run(body: { generation == self.commitGeneration }) else { return }
            }
            let detail: CommitDetail?
            let read: Result<[FileChange], Error>
            if case .branch = history {
                (detail, read) = (nil, Result { try repo.branchFiles(base: id) })
            } else {
                detail = try? repo.commitDetail(id: id)
                read = Result { try history == .stash(id) ? repo.stashFiles(id: id) : repo.commitFiles(id: id) }
            }
            let changed = (try? read.get()) ?? []
            let lost: [LostTest] = if case .branch = history { [] } else { repo.lostTests(.commit(id: id), among: changed) }
            let files = lost.leading(changed, path: \.path)
            // The first file's diff comes along: one redraw per commit, not two (↓ held in the history).
            let first = files.first { $0.path == keeping } ?? files.first
            let diff = first.flatMap { try? Self.readDiff(repo, history, nil, $0) }
            await MainActor.run {
                guard generation == self.commitGeneration else { return }
                if case .branch = history, case let .failure(e) = read { self.alert = e.message }
                ActivityLog.shared.add("\(history.kind): \(files.count) files, first " + (diff.map { $0.summary(of: first?.path ?? "") } ?? "without diff"))
                (self.commit, self.commitFiles, self.commitLostTests) = (detail, files, lost)
                (self.commitDiff, self.commitDiffFile, self.diffed) = (diff, first, first.map { (generation, $0) })
                self.commitFile = first
            }
        }
    }

    /// The first read of what changed since checkpoint `id`; `recompare` keeps it up to date.
    private func loadComparison(_ repo: RepoHandle, _ id: String, _ generation: Int) {
        (commit, commitFiles, commitFile) = (nil, [], nil)
        Task.detached {
            let result = Result { try repo.checkpointChanges(id: id) }
            let lost = (try? result.get()).map { repo.lostTests(.checkpoint(id: id, tree: $0.tree), among: $0.files) } ?? []
            let files = lost.leading((try? result.get().files) ?? [], path: \.path)
            let diff = files.first.flatMap { try? Self.readDiff(repo, .checkpoint(id), try? result.get().tree, $0) }
            await MainActor.run {
                guard generation == self.commitGeneration else { return }
                switch result {
                case let .success(changes):
                    let outdated = self.outdated
                    (self.comparison, self.commitFiles, self.commitLostTests, self.outdated) = (changes, files, lost, false)
                    (self.commitDiff, self.commitDiffFile, self.diffed) = (diff, files.first, files.first.map { (generation, $0) })
                    self.commitFile = files.first
                    if outdated { self.refreshStatus() }
                case let .failure(e):
                    self.alert = e.message
                    self.history = .uncommitted
                }
            }
        }
    }

    /// The commit and file `commitDiff` was read for, so selecting that file doesn't read it again.
    private var diffed: (generation: Int, file: FileChange)?

    private nonisolated static func readDiff(_ repo: RepoHandle, _ history: HistorySelection, _ tree: String?, _ file: FileChange) throws -> FileDiff? {
        switch history {
        case .uncommitted: nil
        case let .commit(id): try repo.commitFileDiff(id: id, file: file)
        case let .stash(id): try repo.stashFileDiff(id: id, file: file)
        case let .branch(base): try repo.branchFileDiff(base: base, file: file)
        case let .checkpoint(id): try tree.map { try repo.checkpointFileDiff(id: id, tree: $0, file: file) }
        }
    }

    func loadCommitDiff() {
        guard let repo, history.id != nil, let file = commitFile else { commitDiff = nil; return }
        let generation = commitGeneration
        if let d = diffed, d.generation == generation, d.file == file { return }
        let (history, tree) = (history, comparison?.tree)
        Task.detached {
            let diff = try? Self.readDiff(repo, history, tree, file)
            await MainActor.run {
                if generation == self.commitGeneration, self.comparison?.tree == tree, self.commitFile == file {
                    ActivityLog.shared.add("diff: " + (diff?.summary(of: file.path) ?? "none"))
                    (self.commitDiff, self.commitDiffFile, self.diffed) = (diff, file, (generation, file))
                }
            }
        }
    }

    /// Waits for a short typing pause, then searches off the main thread; a newer query stops the older search.
    private func search() {
        searchTask?.cancel()
        repo?.cancelSearch() // a walk already running stops; it would only compete for the CPU
        if question != nil { // waits for Return; an answer stays until the question changes
            if asked == nil { (results, searchProblem) = (nil, nil) }
            return
        }
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, let repo else { (results, searchProblem) = (nil, nil); return }
        let (scope, before) = (searchScope, searchTask)
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(150))
            // One at a time: a newer search ends an older one, so one that only starts now would end this one,
            // which would then seem to have found nothing.
            repo.cancelSearch()
            await before?.value
            guard !Task.isCancelled else { return }
            let found = await Task.detached { Result { try repo.searchCommits(query: q, scope: scope, limit: UInt32(Self.searchLimit)) } }.value
            guard !Task.isCancelled, isOpen(repo) else { return }
            ActivityLog.shared.add("search: \((try? found.get().count) ?? -1) found")
            switch found {
            case let .success(rows): (results, searchProblem) = (rows, nil)
            case let .failure(e): (results, searchProblem) = ([], e.message)
            }
        }
    }

    /// Selects a commit (from the sidebar, a parent link, a search result).
    func reveal(_ id: String) {
        reading = false
        history = .commit(id)
    }

    func loadDiff() {
        guard let repo, let row = selected, row.kind != .conflicted else { diff = nil; return }
        Task.detached {
            let diff = try? repo.diffFile(row: row)
            await MainActor.run {
                guard self.isOpen(repo), self.selected == row else { return }
                // Read again at every refresh: said when it is another one.
                if self.diffRow != row || self.diff != diff { ActivityLog.shared.add("diff: " + (diff?.summary(of: row.path) ?? "none")) }
                (self.diff, self.diffRow) = (diff, row)
            }
        }
    }

    /// Asks `agent` for proposals for each file, at most 4 at a time. Nothing is resolved until
    /// the user reviews a file and clicks Resolve File.
    func propose(_ paths: [String], with agent: AgentKind) {
        guard let repo else { return }
        let todo = paths.filter { !proposing.contains($0) }
        guard !todo.isEmpty else { return }
        proposing.formUnion(todo)
        ActivityLog.shared.add("AI asked about conflicts, files: \(todo.count)")
        Task.detached {
            await withTaskGroup(of: Void.self) { group in
                for (i, path) in todo.enumerated() {
                    if i >= 4 { await group.next() }
                    group.addTask {
                        let result = Result { (try repo.conflictRegions(path: path), try repo.proposeResolutions(path: path, agent: agent.ready())) }
                        await MainActor.run {
                            guard self.isOpen(repo) else { return }
                            self.proposing.remove(path)
                            switch result {
                            case let .success((regions, answers)):
                                ActivityLog.shared.add("AI proposals arrived")
                                if let why = self.unseen(regions, in: path) { self.alert = why }
                                self.proposals[path] = (regions, answers, UUID())
                            case let .failure(e):
                                ActivityLog.shared.add("AI proposals failed: \(e.kind)")
                                self.alert = "\(path): \(e.message)"
                            }
                        }
                    }
                }
            }
        }
    }

    /// Asks for every conflicted file that has conflicts left and no proposals yet, and goes to the merge page:
    /// the proposals are written into the results there, and nothing of them shows anywhere else.
    func proposeAll(with agent: AgentKind) {
        propose(unresolved.filter { proposals[$0] == nil && merges[$0]?.state.left != 0 }, with: agent)
        if merging == nil { merging = unresolved.first }
    }

    /// Why proposals for `regions` change nothing in the result begun for `path`, or nil when they do.
    private func unseen(_ regions: [ConflictRegion], in path: String) -> String? {
        guard let begun = merges[path] else { return nil }
        let name = URL(fileURLWithPath: path).lastPathComponent
        if !begun.fits(regions) {
            return String(localized: "\(name) changed on disk since it was opened here, so the AI's proposals don't fit what is shown. Choose Reload from Disk in the menu above the file to see them.")
        }
        if begun.state.left == 0 {
            return String(localized: "Every conflict in \(name) already has a result, so the AI's proposals were not written into it. Use AI Proposal above a conflict takes one that differs.")
        }
        return nil
    }

    /// Has `agent` (the preferred one if nil) write a message for what is staged, into this
    /// repository's draft. Every way it can't says so in an alert.
    func suggestMessage(with agent: AgentKind? = nil) {
        let asked = path
        guard let repo, writing[asked] == nil else { return }
        if let why = aiBlocker { alert = why; return }
        guard let agent = agent ?? preferredAgent else { return }
        let stop = StopSignal()
        writing[asked] = stop
        Task.detached {
            let result = Result { try repo.suggestCommitMessage(agent: agent.ready(), stop: stop) }
            await MainActor.run {
                guard !stop.stopped() else { return }
                self.writing[asked] = nil // the user may have moved on: the draft is kept for that repository
                switch result {
                case let .success(text):
                    self.drafts[asked] = splitMessage(text)
                    self.suggested += 1
                case let .failure(e): self.alert = e.message
                }
            }
        }
    }

    func stopWriting() { writing.removeValue(forKey: path)?.stop() }

    /// Where a ref's chip gets its colour, for a commit shown outside the history.
    func chip(_ ref: String, on commit: String) -> (fill: NSColor, text: NSColor) {
        let kind: RefGlyph.Kind = tags.contains { $0.name == ref } ? .tag
            : branches.contains { $0.remote && $0.name == ref } ? .remote : .local
        return NSColor.chip(kind, lane: log.first { $0.id == commit }?.col ?? 0)
    }

    /// Folds or unfolds every merged branch.
    func setFolds(all: Bool) { setFolds(all: all, toggled: []) }

    /// Folds (true) or unfolds one merged branch, named by its first commit.
    func fold(_ branch: String, _ folded: Bool) {
        var toggled = foldToggled
        if folded == foldAll { toggled.remove(branch) } else { toggled.insert(branch) }
        setFolds(all: foldAll, toggled: toggled)
    }

    // ponytail: toggled ids of branches since deleted stay in the defaults; prune them if the list grows.
    private func setFolds(all: Bool, toggled: Set<String>) {
        guard let repo, (all, toggled) != (foldAll, foldToggled) else { return }
        (foldAll, foldToggled) = (all, toggled)
        var stored = UserDefaults.standard.dictionary(forKey: "folds") ?? [:]
        stored[path] = ["all": all, "toggled": Array(toggled)]
        UserDefaults.standard.set(stored, forKey: "folds")
        repo.setFolds(all: all, toggled: Array(toggled))
        shown = nil // the same refs, other rows
        refresh()
    }

    /// A commit chosen outside the history (search, sidebar, ⌘2, a parent link) may be in a folded
    /// branch or further down than what is loaded: unfold it or load as far, and the history shows and
    /// selects it.
    private func unfold(for selection: HistorySelection) {
        guard case let .commit(id) = selection, let repo, !log.contains(where: { $0.id == id }) else { return }
        let scope = logScope
        Task.detached {
            let branch = try? repo.foldedInto(id: id, scope: scope)
            let row = try? repo.logPosition(id: id, scope: scope)
            await MainActor.run {
                guard self.isOpen(repo), self.logScope == scope else { return }
                if let branch { self.fold(branch, false); self.unfold(for: selection) }
                else if let row, row >= self.log.count { self.reach = row + Self.logPage; self.refresh() }
            }
        }
    }

    func loadMoreLog() {
        guard let repo, !logLoading, !logDone else { return }
        logLoading = true
        let skip = UInt32(log.count)
        let scope = logScope
        let shown = shown?.refs
        Task.detached {
            let read = Result { try repo.log(skip: skip, limit: Self.logPage, scope: scope) }
            let moved = shown != nil && (try? repo.refsVersion()) != shown
            await MainActor.run {
                guard self.isOpen(repo) else { return }
                self.logLoading = false
                if moved { self.refresh(); return } // the page may be of a newer history than the rows above it
                // Ignored if a refresh replaced the log meanwhile.
                guard self.log.count == skip, self.logScope == scope, self.shown?.refs == shown else { return }
                switch read {
                case let .success(page):
                    self.log += page
                    ActivityLog.shared.add("history: \(self.log.count) commits")
                    self.logDone = page.count < Self.logPage
                case let .failure(e): // said, or the list would seem to end here; ⌘R tries again
                    self.logDone = true
                    self.alert = String(localized: "The history goes on, but the rest can't be read: \(e.message)")
                }
            }
        }
    }
}

struct RepoView: View {
    let path: String?
    @State private var model: RepoModel
    @State private var addingWorktree = false
    /// Hides the history so files and diff get the whole window: a double-clicked commit, or ⌥⌘↩.
    /// In this window, so there is one at a time and Back or Esc returns.
    @State private var focusDetail = false
    /// Non-nil while the New Branch sheet is open; the inner value is the start point (nil = HEAD).
    @State private var newBranchStart: String??
    /// A hard reset waiting for confirmation.
    @State private var hardReset: String?
    @State private var searching = false
    @State private var sidebar = NavigationSplitViewVisibility.all
    /// The sidebar as it was before the merge page.
    @State private var sidebarBefore = NavigationSplitViewVisibility.all
    @State private var fullScreen = false

    /// `model` from outside is for the measurements, which drive the window through it.
    init(path: String?, model: RepoModel? = nil) {
        self.path = path
        _model = State(initialValue: model ?? RepoModel())
    }

    var body: some View {
        window
        .sheet(isPresented: Bindable(model).openingPullRequest) { PullRequestSheet(model: model) }
        .sheet(isPresented: Bindable(model).showingDiscussion) { DiscussionSheet(model: model) }
        .sheet(isPresented: Binding(get: { model.postingReview != nil }, set: { if !$0 { model.postingReview = nil } })) {
            if let pr = model.postingReview { PostReviewSheet(model: model, pullRequest: pr) }
        }
        .task(id: [model.path, model.branch]) { if !model.branch.isEmpty { model.loadDiscussion() } } // for PullRequestStrip
        .sheet(isPresented: Bindable(model).splitting) { SplitSheet(model: model) }
        .sheet(item: Bindable(model).tidying) { TidySheet(model: model, request: $0) }
        .sheet(item: Bindable(model).pushing, onDismiss: model.pushConfirmed) { PushSheet(model: model, request: $0) }
        .sheet(item: Bindable(model).writingNotes) { ReleaseNotesSheet(model: model, request: $0) }
        .sheet(item: Bindable(model).hookFailure) { HookSheet(model: model, failure: $0) }
        .sheet(isPresented: Bindable(model).managingCheckpoints) { CheckpointsSheet(model: model) }
        .sheet(isPresented: Binding(get: { model.managingWorktrees != nil }, set: { if !$0 { model.managingWorktrees = nil } }), onDismiss: {
            model.afterWorktrees?()
            model.afterWorktrees = nil
        }) { WorktreesSheet(model: model, picked: model.managingWorktrees ?? []) }
        .modifier(DeleteBranchDialog(model: model))
        .modifier(ElsewhereDialog(model: model))
        .focusedSceneValue(\.repoModel, model)
        .onDisappear { // the window was closed: nobody can finish a pool that is being built in it
            model.rebuild?.discard()
            model.rebuild = nil
        }
    }

    /// The panes and the first half of what the window can open. Apart from `body`: in one chain the compiler gives up.
    private var window: some View {
        panes
        .background { WindowBackdrop().ignoresSafeArea() }
        .background { WindowState(model: model, fullScreen: $fullScreen) }
        .tint(.ottoAccent)
        // Secondary and tertiary named too: derived from the softer text they would be too faint to read.
        .foregroundStyle(Color.ottoText, Color(nsColor: .secondaryLabelColor), Color(nsColor: .tertiaryLabelColor))
        .task { Updater.shared.start() } // idempotent: the first window starts the daily check
        .background { // ⌘1 uncommitted changes, ⌘2 HEAD commit, ⌥⌘↩ focus, ⇧⌘N new branch
            Button("") { model.showingPlaces = false; model.history = .uncommitted }.keyboardShortcut("1").hidden()
            Button("") { model.showingPlaces = false; if let head = model.log.first(where: \.isHead) { model.history = .commit(head.id) } }
                .keyboardShortcut("2").hidden()
            Button("") { withAnimation(.snappy) { focusDetail.toggle() } }
                .keyboardShortcut(.return, modifiers: [.command, .option]).hidden()
            Button("") { newBranchStart = .some(nil) }.keyboardShortcut("n", modifiers: [.command, .shift]).hidden()
            Button("") { model.picking = model.repo != nil }.keyboardShortcut("o").hidden() // the welcome view already asks
            Button("") { model.refresh() }.keyboardShortcut("r").hidden()
            Button("") { searching = true }.keyboardShortcut("f").hidden()
        }
        .sheet(isPresented: Binding(get: { newBranchStart != nil }, set: { if !$0 { newBranchStart = nil } })) {
            let start = newBranchStart ?? nil
            NewBranchSheet(start: start) { name, checkout in
                model.perform { try $0.createBranch(name: name, start: start, checkout: checkout) }
            }
        }
        .confirmationDialog("Discard all changes and reset \(model.branch) to \(hardReset?.prefix(7) ?? "")?",
                            isPresented: Binding(get: { hardReset != nil }, set: { if !$0 { hardReset = nil } })) {
            Button("Reset and Discard", role: .destructive) {
                if let id = hardReset { model.perform { try $0.reset(id: id, mode: .hard) } }
            }
        } message: {
            Text("Commits after it and uncommitted changes leave the working tree. A checkpoint is taken first, and ⌥⌘Z brings everything back.")
        }
        .alert("Git", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("OK") { model.alert = nil }
            if let original = GitMessages.original(of: model.alert) {
                Button("Copy Git’s Output") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(original, forType: .string)
                }
            }
        } message: {
            Text(model.alert ?? "")
        }
        .sheet(isPresented: Binding(get: { model.picking && model.repo != nil }, set: { model.picking = $0 })) {
            AddRepository(model: model, welcome: false)
        }
        .onChange(of: path, initial: true) { // a restored window gets its path after it appears
            if let path { model.open(path, remember: false) } // a worktree's window
            else if let last = Repositories.last { model.open(last) }
        }
        .sheet(isPresented: Binding(get: { model.stashing != nil }, set: { if !$0 { model.stashing = nil } })) {
            StashSheet(model: model, paths: model.stashing ?? [])
        }
        .sheet(isPresented: $addingWorktree) { NewWorktreeSheet(model: model) }
        .sheet(isPresented: Binding(get: { model.renaming != nil }, set: { if !$0 { model.renaming = nil } })) {
            if let branch = model.renaming { RenameBranchSheet(model: model, branch: branch) }
        }
        .sheet(isPresented: Binding(get: { model.foreignPick != nil }, set: { if !$0 { model.foreignPick = nil } })) {
            if let pick = model.foreignPick { CherryPickSheet(model: model, pick: pick) }
        }
    }

    private var panes: some View {
        NavigationSplitView(columnVisibility: $sidebar) {
            Sidebar(model: model) { newBranchStart = .some($0) }
                .frame(minWidth: 200) // the column's own minimum gives way when the window is small
                .navigationSplitViewColumnWidth(min: 200, ideal: 240)
                .toolbar(removing: model.merging == nil ? nil : .sidebarToggle)
        } detail: {
            if let file = model.merging, model.repo != nil {
                MergePage(model: model, path: file)
                    .frame(minWidth: 740, minHeight: 430)
                    .padding([.horizontal, .bottom], 10)
                    .padding(.top, 8)
                    .navigationTitle(Repositories.name(model.path))
                    .toolbar { MergeControls(model: model, fullScreen: fullScreen) }
            } else {
                Group {
                    if model.showingPlaces, model.repo != nil, model.error == nil {
                        PlacesPage(model: model).id(model.path)
                    } else {
                        Workspace(model: model, focusDetail: $focusDetail, newBranchStart: $newBranchStart, hardReset: $hardReset)
                    }
                }
                    .overlay(alignment: .bottomTrailing) { if model.telling == nil { AnswerBox(model: model) } }
                    // The least the panes fit in: files and diff side by side, below a short history. The window stops there.
                    .frame(minWidth: 570, maxWidth: .infinity, minHeight: 430, maxHeight: .infinity)
                    .padding([.horizontal, .bottom], 10)
                    .padding(.top, 8) // clear of the toolbar
                    .navigationTitle(model.path.isEmpty ? "Otto" : Repositories.name(model.path))
                    .toolbar {
                        Controls(model: model, newBranch: { newBranchStart = .some(nil) },
                                 addWorktree: { addingWorktree = true }, fullScreen: fullScreen,
                                 back: focusDetail && !model.showingPlaces ? { withAnimation(.snappy) { focusDetail = false } } : nil,
                                 sidebarHidden: sidebar == .detailOnly)
                    }
                    .modifier(Search(model: model, searching: $searching))
            }
        }
        .onChange(of: model.merging != nil) { _, merging in // the sidebar comes back as it was
            if merging { sidebarBefore = sidebar; sidebar = .detailOnly } else { sidebar = sidebarBefore }
        }
        // In full screen the toolbar is a window of its own, grey unless told otherwise.
        .toolbarBackground(fullScreen ? AnyShapeStyle(Color(nsColor: .ottoCanvas)) : AnyShapeStyle(.clear), for: .windowToolbar)
        .toolbarBackground(fullScreen ? .visible : .hidden, for: .windowToolbar)
        .background { QueryChange(model: model) { focusDetail = false } } // results show in the history
    }
}

/// The history, and the files and diff of what is selected in it. A view of its own, with the sizes and the
/// model's state it is laid out by: read in RepoView's body, each step of a drag or of the history shrinking
/// would build the toolbar again as well, with every branch in its menu.
private struct Workspace: View {
    let model: RepoModel
    @Binding var focusDetail: Bool
    @Binding var newBranchStart: String??
    @Binding var hardReset: String?
    /// History list height above the detail pane; dragged with the handle between them, nil until then.
    @AppStorage("historyHeight") private var historyHeight: Double?
    @AppStorage("historyWidth") private var historyWidth = 360.0
    @AppStorage("windowLayout") private var layout = WindowLayout.stacked
    /// Shrink the history while a diff or the commit box is in use (Settings ▸ General).
    @AppStorage("autoHistory") private var autoHistory = true

    /// The history has the place to itself, under the panel for an operation in plain words.
    private var telling: Bool { model.telling != nil }
    /// How much of the history that panel covers, from the bottom.
    @State private var covered: CGFloat = 0
    @Environment(\.colorScheme) private var scheme

    private func act(_ action: CommitAction) {
        switch action {
        case let .open(id):
            model.history = .commit(id)
            if telling { return } // the history stays in sight while it shows what the steps do
            withAnimation(.snappy) { focusDetail = true }
        case let .cherryPick(ids): model.cherryPick(ids)
        case let .tidy(ids): model.tidy(ids)
        case let .reset(id, .hard): hardReset = id
        case let .reset(id, mode): model.perform { try $0.reset(id: id, mode: mode) }
        case let .newBranch(id): newBranchStart = .some(id)
        case let .fold(branch, folded): model.fold(branch, folded)
        }
    }

    @ViewBuilder var body: some View {
        if let error = model.error {
            ContentUnavailableView("Can't read repository", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
        } else if model.repo == nil {
            ScrollView { AddRepository(model: model, welcome: true).frame(maxWidth: .infinity) }
                .defaultScrollAnchor(.center)
        } else {
            Group {
                switch layout {
                case .stacked: stacked
                case .columns: columns
                }
            }
            .overlay(alignment: .bottom) {
                if let words = model.telling {
                    PlainWordsPanel(model: model, words: words).id(ObjectIdentifier(words))
                        .padding(16)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { covered = $0 }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.25), value: telling)
        }
    }

    /// History above, files and diff below.
    private var stacked: some View {
        let compact = autoHistory && model.reading && !telling
        return GeometryReader { geo in
            let rows = CGFloat((model.results ?? model.log).count + 1) * (model.reasons.isEmpty ? LogView.Coordinator.rowHeight : LogView.Coordinator.tallRowHeight) + 32
                + (HistoryStrip.shows(model) ? HistoryStrip.height : 0) + (model.offeredTidy == nil ? 0 : TidyStrip.height)
            let (height, limit) = historySize(dragged: historyHeight, rows: rows, window: geo.size.height)
            VStack(spacing: 0) {
                if !focusDetail || telling {
                    history(compact: compact)
                        .frame(height: telling ? geo.size.height : compact ? min(150, height) : height)
                        .glassPanel()
                }
                if !telling {
                    if !focusDetail {
                        // From the height on screen, and no further than it can go: the handle never runs ahead of the panel.
                        SplitHandle(value: Binding(get: { height }, set: { historyHeight = $0 }), axis: .vertical, range: 120...limit) { model.reading = false }
                    }
                    banner
                    DetailPane(model: model)
                }
            }
        }
        .animation(.snappy(duration: 0.25), value: compact)
    }

    /// History in a column of two-line rows, files and diff beside it.
    private var columns: some View {
        GeometryReader { geo in
            let limit = max(260, min(620, geo.size.width - 520)) // room for the diff
            HStack(spacing: 0) {
                if !focusDetail || telling {
                    history(twoLine: true)
                        .frame(width: telling ? geo.size.width : max(220, min(historyWidth, geo.size.width - 520)))
                        .glassPanel()
                }
                if !focusDetail, !telling {
                    SplitHandle(value: Binding(get: { min(historyWidth, limit) }, set: { historyWidth = $0 }), axis: .horizontal, range: 260...limit)
                }
                if !telling {
                    VStack(spacing: 0) {
                        banner
                        DetailPane(model: model, wide: true)
                    }
                }
            }
        }
    }

    private func history(compact: Bool = false, twoLine: Bool = false) -> some View {
        // The scope's menu sits in the header's empty graph cell; two-line rows have no header, so a strip of its own.
        VStack(alignment: .leading, spacing: 0) {
            HistoryStrip(model: model)
            if !compact { TidyStrip(model: model) }
            if twoLine { ScopeMenu(model: model).frame(height: 24).padding(.top, 4) }
            log(compact: compact, twoLine: twoLine)
                .overlay(alignment: .topLeading) { if !twoLine { ScopeMenu(model: model).frame(height: 28) } }
                .overlay(alignment: .bottom) { shade }
        }
    }

    /// The history goes dark towards the panel over it. Less in light mode, where its text is dark too.
    private var shade: some View {
        let most = scheme == .dark ? 0.88 : 0.32
        return LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black.opacity(most * 0.6), location: 0.45),
                                      .init(color: .black.opacity(most), location: 1)], startPoint: .top, endPoint: .bottom)
            .frame(height: covered + LogView.shade)
            .opacity(telling ? 1 : 0)
            .animation(.easeInOut(duration: telling ? 0.7 : 0.35), value: telling) // slower than the panel: it settles in
            .animation(.easeInOut(duration: 0.35), value: covered)
            .allowsHitTesting(false)
    }

    private func log(compact: Bool, twoLine: Bool) -> some View {
        let preview = model.telling?.preview
        let detached = !model.branches.isEmpty && !model.branches.contains { $0.isHead && !$0.remote }
        return LogView(rows: preview?.rows ?? model.results ?? model.log, uncommitted: preview?.changes.map(Int.init) ?? model.rows.count, selection: model.history,
                compact: compact, twoLine: twoLine, loadMore: preview == nil && model.results == nil ? model.loadMoreLog : {},
                onFocus: { model.reading = false },
                onEscape: telling ? { if model.telling?.working == false { model.telling = nil } } : nil, branch: preview?.branch ?? model.branch,
                detached: preview.map { $0.branch.isEmpty } ?? detached,
                tags: Set(model.tags.map(\.name)), remotes: Set(model.branches.filter(\.remote).map(\.name)),
                reasons: preview == nil ? model.reasons : [:], coming: Set(preview?.coming ?? []), leaving: Set(preview?.leaving ?? []),
                covered: telling ? covered : 0,
                act: act) { model.history = $0 }
    }

    @ViewBuilder private var banner: some View {
        if let op = model.operation { OperationBanner(model: model, state: op).glassPanel().padding(.bottom, 8) }
        PullRequestStrip(model: model)
    }
}

/// The toolbar's search field. A modifier of its own: where `searchable` is applied, the text is read,
/// and in RepoView's body every keystroke would draw the whole window again (50 ms in a large repository).
private struct Search: ViewModifier {
    @Bindable var model: RepoModel
    @Binding var searching: Bool

    func body(content: Content) -> some View {
        content.searchable(text: $model.query, isPresented: $searching, placement: .toolbar, prompt: "Commits, authors, or ? to ask")
            .onSubmit(of: .search) { model.ask() } // only what begins with ?; a search follows the typing
            .background(SearchProgress(running: model.asked != nil && model.asked?.result == nil))
    }
}

/// A branch or tag whose history is shown, by its full name: a branch and a tag can share the short one.
struct ViewedRef: Equatable {
    let ref: String
    let name: String

    init(_ b: BranchRow) { (ref, name) = ((b.remote ? "refs/remotes/" : "refs/heads/") + b.name, b.name) }
    init(_ t: TagRow) { (ref, name) = ("refs/tags/" + t.name, t.name) }

    /// What a worktree is on without a branch: that commit.
    init(detached w: WorktreeRow) { (ref, name) = (w.head, w.checkout) }

    func exists(_ branches: [BranchRow], _ tags: [TagRow], _ worktrees: [WorktreeRow]) -> Bool {
        branches.contains { ViewedRef($0) == self } || tags.contains { ViewedRef($0) == self }
            || worktrees.contains { $0.branch == nil && ViewedRef(detached: $0) == self }
    }
}

/// The height of the history above the files, and the most it can be dragged to. Until it is dragged it is no taller
/// than its rows (a young repo leaves no blank panel); files, commit box and diff always keep 340 points.
func historySize(dragged: Double?, rows: Double, window: Double) -> (height: Double, limit: Double) {
    let limit = max(120, window - 340)
    return (max(120, min(dragged ?? min(260, rows), limit)), limit)
}

/// Above the history when it isn't the usual one: whose commits these are, and the way back. While
/// searching: where, how many were found, and why there may be none.
struct HistoryStrip: View {
    static let height: CGFloat = 30
    let model: RepoModel

    static func shows(_ model: RepoModel) -> Bool { model.results != nil || model.viewed != nil || model.question != nil }

    var body: some View {
        if model.question != nil {
            QuestionStrip(model: model)
        } else if Self.shows(model) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(.secondary)
                Text(title).lineLimit(1).truncationMode(.middle).help(title).layoutPriority(1)
                // In a narrow history the name of the branch in view goes first; the toolbar has this one too.
                if let checkedOut { ViewThatFits(in: .horizontal) { Text(checkedOut).foregroundStyle(.secondary).lineLimit(1); Color.clear.frame(width: 0, height: 0) } }
                Spacer(minLength: 8)
                if model.results != nil {
                    if model.aiBlocker == nil, !model.listsCommits {
                        Button("Ask AI") { model.askInstead() }.fixedSize().help("Have an agent find it by what you mean; or start with ? in the search field")
                    }
                    if !model.listsCommits {
                        Button(model.searchesAll ? "Search This Branch Only" : "Search All Branches") { model.searchesAll.toggle() }.fixedSize()
                    }
                } else {
                    if let branch = model.branches.first(where: { ViewedRef($0) == model.viewed }), !branch.isHead {
                        Button("Checkout") { model.checkout(branch) }.disabled(model.busy != nil).fixedSize()
                    }
                    Button("Back") { model.endView() }.fixedSize().help("Back to \(model.scope.title)")
                }
            }
            .buttonStyle(.link)
            .font(.callout)
            .padding(.horizontal, 12)
            .frame(height: Self.height)
            Divider()
        }
    }

    private var icon: String {
        if model.searchProblem != nil { return "exclamationmark.triangle" }
        return model.results != nil ? "magnifyingglass" : "arrow.triangle.branch"
    }

    /// The checked-out branch, while another one is in view.
    private var checkedOut: String? {
        guard model.results == nil, !model.branches.contains(where: { $0.isHead && ViewedRef($0) == model.viewed }) else { return nil }
        return String(localized: "Checked out: \(model.branch)")
    }

    private var title: String {
        let name = model.searchedName
        if let problem = model.searchProblem { return String(localized: "The search failed: \(problem)") }
        guard let found = model.results?.count else {
            let viewed = model.viewed?.name ?? ""
            if model.branches.contains(where: { $0.isHead && ViewedRef($0) == model.viewed }) { return String(localized: "\(viewed) (checked out)") }
            return String(localized: "Viewing \(viewed)")
        }
        if found == 0 { return String(localized: "No matches in \(name)") }
        if found == RepoModel.searchLimit { return String(localized: "Newest \(found) matches in \(name)") }
        return String(localized: "Matches in \(name): \(found)")
    }
}

/// Calls `action` when the search text changes. A view of its own: read in RepoView's body, the text
/// would draw the whole window again on every keystroke.
private struct QueryChange: View {
    let model: RepoModel
    let action: () -> Void
    var body: some View { Color.clear.onChange(of: model.query) { action() } }
}

/// How the window is arranged (Settings ▸ General).
enum WindowLayout: String {
    case stacked, columns
}

extension LogScope {
    init(stored: String?) {
        self = switch stored { case "all": .all; case "local": .local; default: .current } // Current: the checked-out branch
    }

    var stored: String {
        switch self { case .all: "all"; case .local: "local"; case .current, .ref: "current" }
    }

    /// The scopes in menus, with their key (⌥⌘ and the digit).
    static var choices: [(scope: LogScope, key: KeyEquivalent)] { [(.all, "1"), (.local, "2"), (.current, "3")] }

    var title: String {
        switch self {
        case .all: String(localized: "All Branches")
        case .local: String(localized: "Local Branches")
        case .current: String(localized: "Current Branch")
        case let .ref(name): name
        }
    }
}

extension ChangeKind {
    var letter: String {
        switch self {
        case .added: "A"
        case .modified: "M"
        case .deleted: "D"
        case .renamed: "R"
        case .typeChange: "T"
        case .untracked: "?"
        case .conflicted: "!"
        }
    }

    var symbol: String {
        switch self {
        case .added: "plus.circle.fill"
        case .modified: "pencil.circle.fill"
        case .deleted: "minus.circle.fill"
        case .renamed: "arrow.right.circle.fill"
        case .typeChange: "questionmark.circle.fill"
        case .untracked: "circle.dashed"
        case .conflicted: "exclamationmark.triangle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .added, .untracked: Color(nsColor: NSColor.Fill.green)
        case .modified, .renamed, .typeChange: Color(nsColor: NSColor.Fill.orange)
        case .deleted: Color(nsColor: NSColor.Fill.red)
        case .conflicted: Color(nsColor: NSColor.Fill.yellow)
        }
    }
}

extension Error {
    /// What went wrong, in words, instead of the enum's debug description.
    var message: String {
        switch self as? CoreError {
        case let .Git(msg)?, let .Locked(msg)?: GitMessages.text(msg)
        // Not through `text`: words such as "timed out" are the hook's own here.
        case let .Hook(hook, msg)?: String(localized: "The \(hook) hook stopped the commit") + "\n\n" + GitMessages.cleaned(msg)
        case let .Agent(msg)?: msg
        case let .Coded(code, args, msg)?: CoreMessages.text(code: code, args: args, fallback: msg)
        case nil: localizedDescription
        }
    }
}

extension AgentKind {
    var name: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .openCode: "OpenCode"
        case .copilot: "Copilot"
        case .grok: "Grok"
        case let .server(server, _): server.name
        case let .custom(command): URL(fileURLWithPath: command).lastPathComponent
        }
    }
}

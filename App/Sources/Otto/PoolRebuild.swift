import OttoCore
import SwiftUI

/// Rebuilding a test pool from a release: what goes in, the build in a worktree of its own, and the
/// replacement. Kept by the model, so that looking at the history meanwhile doesn't lose it.
@MainActor @Observable final class PoolRebuild {
    enum Stage { case choosing, building, checking, replaced }
    enum Progress { case waiting, running, done, nothing, conflict, leftOut }

    struct Step: Identifiable {
        let id: Int
        let item: PoolItem
        var progress = Progress.waiting
    }

    let model: RepoModel
    let pool: AppEnvironment
    /// What it can start from: the newest releases, then the main branch. Full names.
    let bases: [String]
    var base = "" { didSet { if base != oldValue { read() } } }

    private(set) var stage = Stage.choosing
    private(set) var plan: PoolPlan?
    private(set) var problem: String?
    /// By place in the plan: whether it is carried over. Nil while the user has to decide.
    var carried: [Bool?] = []
    /// Places of the items taken as they are now, not as they were tested.
    var newest: Set<Int> = []
    private(set) var advice: [String: PoolAdvice] = [:]
    private(set) var asking = false

    private(set) var steps: [Step] = []
    /// The new pool's worktree as a repository of its own, for its conflicts.
    private(set) var build: RepoModel?
    private var path: String?
    private(set) var made: String?
    private(set) var files: [FileChange] = []

    /// Something that changes the pool is running.
    private(set) var working = false
    private(set) var replaced: PoolReplaced?
    private(set) var pushed: String?
    /// The remote doesn't let the pool be overwritten.
    private(set) var isProtected = false
    /// Somebody pushed to the pool meanwhile: it has to be planned again.
    private(set) var isMoved = false
    /// A conflict came up in this build, so stopping may throw work away.
    private(set) var hadConflict = false
    /// What was chosen before planning again, by name.
    private var remembered: [String: Bool] = [:]
    private var stop = StopSignal()

    /// Mark what comes from the old pool among an agent's proposals.
    nonisolated static let fromOldPool = String(localized: "This is how it was resolved in the old pool.")
    nonisolated static let notInOldPool = String(localized: "The old pool had no such conflict.")

    /// Builds under way in any window, by path. Quitting throws them away.
    private static var builds: [String: RepoHandle] = [:]
    private static let quitting: Void = {
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { for (path, repo) in PoolRebuild.builds { try? repo.endPool(path: path) } }
        }
    }()

    init(model: RepoModel, pool: AppEnvironment, bases: [String]) {
        self.model = model
        self.pool = pool
        self.bases = bases
        base = bases.first ?? ""
        read()
    }

    var undecided: Int { carried.filter { $0 == nil }.count }
    var chosen: Int { carried.filter { $0 == true }.count }
    var unsure: Int { plan?.items.filter(\.unsure).count ?? 0 }
    var conflict: Step? { steps.first { $0.progress == .conflict } }

    nonisolated static func name(ofBase full: String) -> String {
        for prefix in ["refs/tags/", "refs/heads/", "refs/remotes/"] where full.hasPrefix(prefix) { return String(full.dropFirst(prefix.count)) }
        return full
    }

    private func read() {
        guard let repo = model.repo, case let .branch(pool) = self.pool.source, !self.base.isEmpty else { return }
        self.stop.stop()
        let (stop, base) = (StopSignal(), base)
        (self.stop, plan, problem, advice, asking) = (stop, nil, nil, [:], false)
        Task {
            let result = await Task.detached { Result { try repo.poolPlan(pool: pool, base: base, stop: stop) } }.value
            guard !stop.stopped() else { return }
            switch result {
            case let .success(read):
                carried = read.items.map { remembered[$0.name] ?? Self.initially($0) }
                (newest, plan) = ([], read)
            case let .failure(e): problem = e.message
            }
        }
    }

    /// What is ticked before the user looks: work that rests for months waits to be asked for.
    nonisolated static func initially(_ item: PoolItem) -> Bool? {
        switch item.choice {
        case .carryOver: !item.stale
        case .leaveOut: false
        case .decide: nil
        }
    }

    func ask() {
        guard let repo = model.repo, let plan, let agent = model.preferredAgent, !asking else { return }
        asking = true
        let stop = stop
        Task {
            let result = await Task.detached { Result { try repo.advisePool(plan: plan, agent: agent.ready(), stop: stop) } }.value
            guard !stop.stopped() else { return }
            asking = false
            switch result {
            case let .success(all): advice = Dictionary(all.map { ($0.id, $0) }) { a, _ in a }
            case let .failure(e): model.alert = e.message
            }
        }
    }

    /// Takes the agent's word for everything it was asked about.
    func followAdvice() {
        for (i, item) in (plan?.items ?? []).enumerated() where item.unsure {
            if let said = advice[item.id] { carried[i] = said.carryOver }
        }
    }

    func start() {
        guard let repo = model.repo, let plan, undecided == 0, chosen > 0 else { return }
        self.stop.stop() // the agent's answer comes too late now
        let stop = StopSignal()
        self.stop = stop
        steps = plan.items.enumerated().filter { carried[$0.offset] == true }.map { Step(id: $0.offset, item: $0.element) }
        (stage, hadConflict) = (.building, false)
        _ = Self.quitting
        Task {
            let result = await Task.detached { Result { try repo.startPool(plan: plan, stop: stop) } }.value
            switch result {
            case let .success(path):
                guard !stop.stopped() else { Self.remove(path, from: repo); return }
                self.path = path
                Self.builds[path] = repo
                let build = RepoModel()
                if let e = build.open(path, remember: false) { fail(e); return }
                follow(build)
                next()
            case let .failure(e): if !stop.stopped() { fail(e.message) }
            }
        }
    }

    private func follow(_ build: RepoModel) {
        build.continuing = { [weak self] in self?.goOn { try $0.continuePool() } }
        self.build = build
    }

    private func next() {
        guard let plan else { return }
        guard let i = steps.firstIndex(where: { $0.progress == .waiting }) else { compare(); return }
        steps[i].progress = .running
        let (item, newest, stop) = (steps[i].item, newest.contains(steps[i].id), stop)
        run(i) { try $0.addToPool(item: item, newest: newest, pool: plan.branch, stop: stop) }
    }

    private func run(_ i: Int, _ work: @escaping @Sendable (RepoHandle) throws -> PoolStep) {
        guard let repo = build?.repo else { return }
        let stop = stop
        Task {
            let result = await Task.detached { Result { try work(repo) } }.value
            guard !stop.stopped() else { return }
            switch result {
            case .success(.done): steps[i].progress = .done; next()
            case .success(.nothing): steps[i].progress = .nothing; next()
            case let .success(.conflicts(files)):
                await offer(files)
                if !stop.stopped() { steps[i].progress = .conflict; hadConflict = true }
            case let .failure(e): fail(e.message)
            }
        }
    }

    /// Puts what the old pool made of the same conflicts where an agent's proposals go.
    private func offer(_ files: [String]) async {
        guard let build, let repo = build.repo, let plan else { return }
        let known = await Task.detached {
            files.compactMap { file -> (String, [ConflictRegion], [String?])? in
                guard let regions = try? repo.conflictRegions(path: file), let old = try? repo.oldPoolResolutions(path: file, plan: plan),
                      old.count == regions.count, old.contains(where: { $0 != nil }) else { return nil }
                return (file, regions, old)
            }
        }.value
        for (file, regions, old) in known {
            build.proposals[file] = (regions, old.map {
                $0 == nil ? Proposal(resolution: nil, explanation: "", confidence: .low, error: Self.notInOldPool)
                    : Proposal(resolution: $0, explanation: Self.fromOldPool, confidence: .high, error: nil)
            }, UUID())
        }
        build.merging = files.first
        build.refresh()
    }

    private func goOn(_ work: @escaping @Sendable (RepoHandle) throws -> PoolStep) {
        guard let i = steps.firstIndex(where: { $0.progress == .conflict }) else { return }
        steps[i].progress = .running
        run(i, work)
    }

    func leaveOut() {
        guard let i = steps.firstIndex(where: { $0.progress == .conflict }), let repo = build?.repo else { return }
        steps[i].progress = .leftOut
        carried[steps[i].id] = false
        Task {
            let result = await Task.detached { Result { try repo.abortOperation() } }.value
            if case let .failure(e) = result { fail(e.message); return }
            next()
        }
    }

    private func compare() {
        guard let repo = build?.repo, let plan else { return }
        let stop = stop
        Task {
            let result = await Task.detached { Result { () throws -> (String, [FileChange]) in
                let new = try repo.headCommit()
                return (new, try repo.compareCommits(from: plan.poolId, to: new))
            } }.value
            guard !stop.stopped() else { return }
            switch result {
            case let .success(r): (made, files, stage) = (r.0, r.1, .checking)
            case let .failure(e): fail(e.message)
            }
        }
    }

    /// Back to the choice, with the build gone and the old pool as it was.
    func back() {
        discard()
        (steps, stage, stop) = ([], .choosing, StopSignal())
    }

    private func fail(_ message: String) {
        model.alert = message
        back()
    }

    func replace() {
        guard let repo = model.repo, let plan, let made, !working else { return }
        working = true
        let backup = "backup/\(plan.branch)-\(Date().formatted(.iso8601.year().month().day()))"
        Task {
            let result = await Task.detached { Result { try repo.replacePool(plan: plan, new: made, backup: backup) } }.value
            working = false
            switch result {
            case let .success(r):
                discard()
                (replaced, stage) = (r, .replaced)
            case let .failure(e):
                if e.kind == "pool_moved" { isMoved = true } else { model.alert = e.message }
            }
            model.refresh()
        }
    }

    /// Reads the pool again as it is now, after a fetch. The choices are kept.
    func planAgain() {
        guard plan?.remote != nil else { startOver(); return }
        model.sync("Fetching…", done: "Fetched", { try $0.fetch() }, then: { [weak self] in self?.startOver() })
    }

    private func startOver() {
        for (item, carried) in zip(plan?.items ?? [], carried) { if let carried { remembered[item.name] = carried } }
        discard()
        (steps, stage, made, files, replaced) = ([], .choosing, nil, [], nil)
        (pushed, isProtected, isMoved) = (nil, false, false)
        read()
    }

    /// After an undo the new pool is gone, so there is nothing to push: back to the choice.
    func noticeUndo() {
        guard stage == .replaced, !working, let repo = model.repo, let plan, let made else { return }
        Task {
            let there = await Task.detached { (try? repo.hasNewPool(plan: plan, new: made)) ?? true }.value
            guard !there, stage == .replaced, !working, self.made == made else { return }
            if pushed == nil {
                (replaced, isProtected, isMoved) = (nil, false, false)
                back()
            } else {
                model.rebuild = nil
            }
        }
    }

    /// The environment follows the branch the new pool was pushed as.
    func followPushed() {
        guard let repo = model.repo, let pushed else { return }
        let old = pool
        let new = AppEnvironment(app: old.app, name: old.name, source: .branch(name: "refs/remotes/\(pushed)"))
        Task {
            let result = await Task.detached {
                Result { try repo.setEnvironments(environments: (repo.environments() ?? []).map { $0 == old ? new : $0 }) }
            }.value
            if case let .failure(e) = result { model.alert = e.message; return }
            discard()
            model.rebuild = nil
        }
    }

    /// Over the remote's pool, or as `name` beside it.
    func push(as name: String? = nil) {
        guard let repo = model.repo, let plan, let made, !working else { return }
        working = true
        let stop = StopSignal()
        self.stop = stop
        Task {
            let result = await Task.detached { Result { try repo.pushPool(plan: plan, new: made, asBranch: name, stop: stop) } }.value
            working = false
            switch result {
            case .success: pushed = "\(plan.remote ?? "")/\(name ?? plan.branch)"
            case let .failure(e):
                switch e.kind { // the page says the first two
                case "pool_protected": isProtected = true
                case "pool_moved" where name == nil: isMoved = true
                case "stopped": break
                default: model.alert = e.message
                }
            }
            model.refresh()
        }
    }

    func stopPush() { stop.stop() }

    /// Ends whatever runs and throws the build away. The pool stays what it is.
    func discard() {
        stop.stop()
        build = nil
        if let path, let repo = model.repo { Self.remove(path, from: repo) }
        path = nil
    }

    private static func remove(_ path: String, from repo: RepoHandle) {
        builds[path] = nil
        Task.detached { try? repo.endPool(path: path) }
    }
}

/// The three steps, in place of the environments' table.
struct PoolPage: View {
    let rebuild: PoolRebuild

    var body: some View {
        VStack(spacing: 0) {
            bar
            Divider()
            Group {
                if rebuild.isMoved {
                    PoolMoved(rebuild: rebuild)
                } else {
                    switch rebuild.stage {
                    case .choosing: PoolChoices(rebuild: rebuild)
                    case .building: PoolBuild(rebuild: rebuild)
                    case .checking: PoolCheck(rebuild: rebuild)
                    case .replaced: PoolDone(rebuild: rebuild)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: rebuild.model.branches, initial: true) { rebuild.noticeUndo() }
        }
    }

    private var bar: some View {
        HStack(spacing: 10) {
            Text("Rebuild \(rebuild.pool.title)").font(.headline).lineLimit(1)
            if rebuild.stage == .choosing {
                Picker("From", selection: Bindable(rebuild).base) {
                    ForEach(rebuild.bases, id: \.self) { Text(verbatim: PoolRebuild.name(ofBase: $0)).tag($0) }
                }
                .fixedSize()
            } else {
                Text("from \(PoolRebuild.name(ofBase: rebuild.base))").foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            stages
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
    }

    private var stages: some View {
        HStack(spacing: 6) {
            stage("Choose", .choosing)
            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
            stage("Build", .building)
            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
            stage("Check and Replace", .checking)
        }
        .font(.callout)
        .lineLimit(1)
        .fixedSize()
    }

    private func stage(_ name: LocalizedStringKey, _ stage: PoolRebuild.Stage) -> some View {
        let now = rebuild.stage == stage || (stage == .checking && rebuild.stage == .replaced)
        return Text(name).fontWeight(now ? .semibold : .regular).foregroundStyle(now ? .primary : .secondary)
            .accessibilityAddTraits(now ? .isSelected : [])
    }
}

/// Below each step: what it amounts to, and the ways on.
private struct PoolFooter<Buttons: View>: View {
    let note: Text
    @ViewBuilder let buttons: Buttons

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                note.font(.callout).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 8)
                buttons.fixedSize()
            }
            .padding(.horizontal, 16)
            .frame(height: 56)
        }
    }
}

private struct PoolChoices: View {
    let rebuild: PoolRebuild
    @State private var showsLeftOut = false

    var body: some View {
        if let problem = rebuild.problem {
            VStack(spacing: 0) {
                ContentUnavailableView("Can't be read", systemImage: "exclamationmark.triangle", description: Text(verbatim: problem)).frame(maxHeight: .infinity)
                PoolFooter(note: Text(verbatim: "")) { cancel }
            }
        } else if let plan = rebuild.plan {
            VStack(spacing: 0) {
                if plan.items.isEmpty {
                    ContentUnavailableView("Nothing to carry over", systemImage: "checkmark.circle",
                                           description: Text("The release has everything that is in \(plan.branch).")).frame(maxHeight: .infinity)
                } else {
                    list(plan)
                }
                PoolFooter(note: note) {
                    cancel
                    Button("Build New Pool") { rebuild.start() }
                        .buttonStyle(.ottoProminent).keyboardShortcut(.defaultAction)
                        .disabled(rebuild.undecided > 0 || rebuild.chosen == 0)
                }
            }
        } else {
            VStack(spacing: 0) {
                ProgressView().frame(maxHeight: .infinity)
                PoolFooter(note: Text("Comparing the pool with the release…")) { cancel }
            }
        }
    }

    private var cancel: some View {
        Button("Cancel") { rebuild.discard(); rebuild.model.rebuild = nil }.keyboardShortcut(.cancelAction)
    }

    private var note: Text {
        rebuild.undecided > 0 ? Text("\(rebuild.undecided) left to decide").fontWeight(.medium).foregroundStyle(Color.ottoText) : Text("The old pool stays as it is until you replace it.")
    }

    private func list(_ plan: PoolPlan) -> some View {
        let places = Array(plan.items.indices)
        func of(_ choice: PoolChoice) -> [Int] { places.filter { plan.items[$0].choice == choice } }
        let (open, carried, left) = (of(.decide), of(.carryOver), of(.leaveOut))
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                if rebuild.unsure > 0 { agent }
                if !open.isEmpty {
                    title("Git can't tell, you decide", open.count)
                    ForEach(open, id: \.self) { PoolRow(rebuild: rebuild, place: $0, item: plan.items[$0]) }
                }
                if !carried.isEmpty {
                    title("Carry over: not in \(PoolRebuild.name(ofBase: plan.base))", carried.filter { rebuild.carried.indices.contains($0) && rebuild.carried[$0] == true }.count, of: carried.count)
                    ForEach(carried, id: \.self) { PoolRow(rebuild: rebuild, place: $0, item: plan.items[$0]) }
                }
                if !left.isEmpty {
                    Button { withAnimation(.snappy) { showsLeftOut.toggle() } } label: {
                        HStack(spacing: 6) {
                            title("Leave out: released or taken out", left.count)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).rotationEffect(.degrees(showsLeftOut ? 90 : 0)).padding(.top, 10)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if showsLeftOut { ForEach(left, id: \.self) { PoolRow(rebuild: rebuild, place: $0, item: plan.items[$0]) } }
                }
            }
            .padding(16)
        }
    }

    /// With `all`, `count` is how many of them are ticked.
    private func title(_ text: LocalizedStringKey, _ count: Int, of all: Int? = nil) -> some View {
        HStack(spacing: 6) {
            Text(text).fontWeight(.semibold)
            Text(verbatim: all == nil || all == count ? "\(count)" : "\(count) / \(all ?? 0)").foregroundStyle(.secondary).monospacedDigit()
        }
        .padding(.top, 10).padding(.bottom, 2)
    }

    private var agent: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles").foregroundStyle(.secondary)
            if rebuild.asking {
                Text("Asking \(rebuild.model.preferredAgent?.name ?? "AI")…")
                ProgressView().controlSize(.small)
            } else if !rebuild.advice.isEmpty {
                Text("Suggestions are below. They change nothing until you use them.")
                Spacer(minLength: 8)
                Button("Use All Suggestions") { rebuild.followAdvice() }
            } else {
                Text("Git isn't sure about \(rebuild.unsure) of these. An agent can suggest what to do from names, dates and commit messages.")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Ask \(rebuild.model.preferredAgent?.name ?? "AI")") { rebuild.ask() }
                    .disabled(rebuild.model.aiBlocker != nil)
                    .help(rebuild.model.aiBlocker ?? "")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.ottoText.opacity(0.05)))
    }
}

/// A branch or commit of the old pool, why it is where it is, and whether it comes along.
private struct PoolRow: View {
    let rebuild: PoolRebuild
    let place: Int
    let item: PoolItem

    private var carried: Bool? { rebuild.carried.indices.contains(place) ? rebuild.carried[place] : nil }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if item.choice != .decide {
                Toggle("Carry over \(item.name)", isOn: Binding(get: { carried == true }, set: { rebuild.carried[place] = $0 })).labelsHidden().toggleStyle(.checkbox)
                    .disabled(item.reason == .released) // the release brings it
            } else {
                Color.clear.frame(width: 16, height: 1) // in line with the others
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if item.kind == .branch { RefGlyph(kind: .remote) } else { Image(systemName: "smallcircle.filled.circle").foregroundStyle(.secondary) }
                    Text(verbatim: item.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                }
                .help(Text(verbatim: item.subjects.joined(separator: "\n")))
                Text(verbatim: item.why(asOf: rebuild.base)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let said = rebuild.advice[item.id] {
                    Label {
                        (Text(said.carryOver ? "Suggestion: carry over." : "Suggestion: leave out.").fontWeight(.medium) + Text(verbatim: " \(said.why)"))
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: { Image(systemName: "sparkles") }
                    .font(.callout)
                }
            }
            Spacer(minLength: 8)
            if item.newest != nil, carried != false {
                Picker("Version", selection: Binding(get: { rebuild.newest.contains(place) }, set: { if $0 { rebuild.newest.insert(place) } else { rebuild.newest.remove(place) } })) {
                    Text("As tested").tag(false)
                    Text("Newest, \(Int(item.newer)) more commits").tag(true)
                }
                .labelsHidden().fixedSize()
            }
            if item.choice == .decide {
                Picker("Carry over \(item.name)", selection: Binding(get: { carried }, set: { rebuild.carried[place] = $0 })) {
                    Text("Carry Over").tag(Bool?.some(true))
                    Text("Leave Out").tag(Bool?.some(false))
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
        }
        .padding(.vertical, 5)
        .padding(.trailing, 4)
    }
}

extension PoolItem {
    /// Why git puts it where it is, with what to know before deciding.
    func why(asOf base: String) -> String {
        let release = PoolRebuild.name(ofBase: base)
        var parts: [String] = []
        switch reason {
        case .notReleased: parts.append(String(localized: "In the pool since \(since.day), by \(author)."))
        case .released: parts.append(String(localized: "All of it is in \(release)."))
        case .sameChanges: parts.append(String(localized: "Probably in \(release): other commits there make the same changes."))
        case .reverted: parts.append(String(localized: "It was taken out of the pool again."))
        case .direct: parts.append(String(localized: "Committed on the pool itself on \(since.day), by \(author)."))
        case .line: parts.append(String(localized: "A shared branch, merged in on \(since.day), with commits that \(release) doesn't have."))
        }
        if choice != .leaveOut {
            if stale { parts.append(String(localized: "Nobody worked on it since \(time.day). Is it still wanted?")) }
            if newest != nil {
                parts.append(rewritten ? String(localized: "It was rebased or amended after it was merged.") : String(localized: "It went on after it was merged."))
            }
            if !brings.isEmpty { parts.append(String(localized: "Built on \(brings.formatted(.list(type: .and))), which comes along with it.")) }
        }
        return parts.joined(separator: " ")
    }
}

private struct PoolBuild: View {
    let rebuild: PoolRebuild
    @State private var stopping = false

    var body: some View {
        VStack(spacing: 0) {
            if let step = rebuild.conflict, let build = rebuild.build, let file = build.merging ?? build.mergeFiles.first {
                MergePage(model: build, path: file).padding(10)
                PoolFooter(note: Text("\(step.item.name) conflicts with what is in the new pool.")) {
                    stop
                    Button("Leave This Branch Out") { rebuild.leaveOut() }
                    Button("Continue") { build.continueMerge() }.buttonStyle(.ottoProminent).disabled(!build.unresolved.isEmpty)
                }
                .onChange(of: build.alert) { _, problem in // it has no window of its own to show it in
                    if let problem { (rebuild.model.alert, build.alert) = (problem, nil) }
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) { ForEach(rebuild.steps) { PoolStepRow(step: $0) } }.padding(16)
                }
                PoolFooter(note: Text("\(rebuild.steps.filter { $0.progress != .waiting && $0.progress != .running }.count) of \(rebuild.steps.count) added. Your files are not touched: the new pool is built in a folder of its own.")) {
                    stop
                    // What comes next, and so that Stop isn't where Build New Pool just was: a double click would hit it.
                    Button("Replace Pool") {}.buttonStyle(.ottoProminent).disabled(true)
                }
            }
        }
        .confirmationDialog("Throw the new pool away?", isPresented: $stopping) {
            Button("Throw Away", role: .destructive) { rebuild.back() }
        } message: {
            Text("The conflicts you resolved in it are lost. The old pool stays as it is.")
        }
    }

    /// Without Esc: it would throw resolved conflicts away.
    private var stop: some View {
        Button("Stop") { if rebuild.hadConflict { stopping = true } else { rebuild.back() } }.help("Throws the new pool away; the old one stays as it is")
    }
}

private struct PoolStepRow: View {
    let step: PoolRebuild.Step

    var body: some View {
        HStack(spacing: 8) {
            icon.frame(width: 18)
            Text(verbatim: step.item.name).lineLimit(1).truncationMode(.middle).foregroundStyle(step.progress == .waiting ? .secondary : .primary)
            if let words { Text(words).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var icon: some View {
        switch step.progress {
        case .waiting: Image(systemName: "circle").foregroundStyle(.tertiary)
        case .running: ProgressView().controlSize(.small)
        case .done, .nothing: Image(systemName: "checkmark.circle.fill").foregroundStyle(Color(nsColor: NSColor.Fill.green))
        case .conflict: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color(nsColor: NSColor.Fill.yellow))
        case .leftOut: Image(systemName: "minus.circle").foregroundStyle(.secondary)
        }
    }

    private var words: LocalizedStringKey? {
        switch step.progress {
        case .nothing: "came along with another one"
        case .conflict: "has conflicts"
        case .leftOut: "left out"
        default: nil
        }
    }
}

private struct PoolCheck: View {
    let rebuild: PoolRebuild
    @State private var file: FileChange?
    @State private var diff: (file: FileChange, result: Result<FileDiff, Error>)?
    @State private var steps = DiffSteps()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                summary.frame(width: 300)
                Divider()
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            PoolFooter(note: Text("The old pool is kept under a backup name. Nothing is pushed yet, and ⌥⌘Z brings the old pool back.")) {
                Button("Back") { rebuild.back() }.help("Throws the new pool away and goes back to the choice")
                Button("Replace Pool") { rebuild.replace() }.buttonStyle(.ottoProminent).disabled(rebuild.working)
            }
        }
        .task(id: file) { await read() }
    }

    private var summary: some View {
        let items = Array((rebuild.plan?.items ?? []).enumerated())
        let kept = items.filter { rebuild.carried[$0.offset] == true }, left = items.filter { rebuild.carried[$0.offset] != true }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                Text("In the new pool").fontWeight(.semibold)
                Label { Text(verbatim: PoolRebuild.name(ofBase: rebuild.base)).lineLimit(1) } icon: { RefGlyph(kind: .tag) }
                ForEach(kept, id: \.offset) { row($0.element, "plus.circle") }
                if !left.isEmpty {
                    Text("Left out").fontWeight(.semibold).padding(.top, 12)
                    ForEach(left, id: \.offset) { row($0.element, "minus.circle") }
                }
                Text(rebuild.files.isEmpty ? "The files are the same as in the old pool" : "\(rebuild.files.count) files differ from the old pool")
                    .fontWeight(.semibold).padding(.top, 12)
                ForEach(rebuild.files, id: \.path) { f in
                    Button { file = f } label: {
                        FileRow(path: f.path, oldPath: f.oldPath, kind: f.kind, added: f.added, removed: f.removed)
                            .padding(.horizontal, 6).frame(height: 24)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.ottoText.opacity(file == f ? 0.12 : 0)))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(file == f ? .isSelected : [])
                }
            }
            .padding(12)
        }
    }

    private func row(_ item: PoolItem, _ symbol: String) -> some View {
        Label { Text(verbatim: item.name).lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: symbol).foregroundStyle(.secondary) }
            .help(Text(verbatim: item.why(asOf: rebuild.base)))
    }

    @ViewBuilder private var content: some View {
        switch diff?.result {
        case let .success(shown)? where diff?.file == file:
            if let file { DiffView(diff: shown, path: file.path, row: nil, id: file.path, steps: steps, onHunk: { _, _, _ in }, step: step) }
        case let .failure(e)? where diff?.file == file:
            ContentUnavailableView("Can't be read", systemImage: "exclamationmark.triangle", description: Text(verbatim: e.message))
        default:
            if file == nil {
                Text(rebuild.files.isEmpty ? "What was tested is what is in the new pool." : "Choose a file to see how the new pool differs from the old one.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
            } else {
                Color.clear
            }
        }
    }

    private func step(_ direction: Int) {
        if steps.go(direction) { return }
        guard let i = rebuild.files.firstIndex(where: { $0 == file }), rebuild.files.indices.contains(i + direction) else { NSSound.beep(); return }
        steps.entering = (rebuild.files[i + direction].path, direction)
        file = rebuild.files[i + direction]
    }

    private func read() async {
        guard let file, let repo = rebuild.model.repo, let plan = rebuild.plan, let made = rebuild.made else { return }
        let result = await Task.detached { Result { try repo.compareFile(from: plan.poolId, to: made, file: file) } }.value
        if !Task.isCancelled { diff = (file, result) }
    }
}

/// Somebody was faster: nothing of theirs is overwritten, and the way on is a plan with their work in it.
private struct PoolMoved: View {
    let rebuild: PoolRebuild

    var body: some View {
        ContentUnavailableView {
            Label("Somebody pushed to \(rebuild.plan?.branch ?? "") meanwhile", systemImage: "arrow.triangle.branch")
        } description: {
            Text("Their work is not in the new pool, so nothing was overwritten. Plan it again with what is new; your choices are kept.")
        } actions: {
            HStack {
                Button("Not Now") { rebuild.discard(); rebuild.model.rebuild = nil }
                Button("Fetch and Plan Again") { rebuild.planAgain() }.buttonStyle(.ottoProminent)
            }
            .fixedSize() // the view around it is narrower than the buttons in some languages
            .disabled(rebuild.model.busy != nil)
        }
    }
}

private struct PoolDone: View {
    let rebuild: PoolRebuild
    @State private var confirming = false
    @State private var other = ""

    var body: some View {
        if let replaced = rebuild.replaced, let plan = rebuild.plan {
            let there = "\(plan.remote ?? "")/\(plan.branch)"
            ContentUnavailableView {
                Label("\(replaced.branch) is the new pool", systemImage: "checkmark.circle")
            } description: {
                Text("The old one is kept as \(replaced.backup).")
                if let pushed = rebuild.pushed {
                    Text("Pushed to \(pushed).")
                    if pushed != there { Text("\(rebuild.pool.title) still follows \(there) on the environments page.") }
                } else if plan.remote != nil {
                    Text(rebuild.isProtected ? "The remote doesn't let \(there) be overwritten. Push the new pool under another name, or allow it there and try again."
                                             : "It is only on this Mac so far. Pushing it overwrites \(there) for everybody.")
                }
            } actions: {
                if rebuild.pushed == nil, plan.remote != nil {
                    VStack(spacing: 12) { // side by side they are wider than a small window
                        if rebuild.isProtected {
                            HStack {
                                TextField("Branch", text: $other).textFieldStyle(.roundedBorder).frame(width: 220)
                                Button("Push Under This Name") { rebuild.push(as: other) }.buttonStyle(.ottoProminent)
                                    .disabled(rebuild.working || other.isEmpty || other == plan.branch)
                            }
                            .fixedSize()
                            .onAppear { if other.isEmpty { other = "\(plan.branch)-\(Date().formatted(.iso8601.year().month().day()))" } }
                        }
                        HStack {
                            if rebuild.working { ProgressView().controlSize(.small); Button("Stop") { rebuild.stopPush() } }
                            close("Not Now")
                            if rebuild.isProtected {
                                Button("Try Again") { confirming = true }.disabled(rebuild.working)
                            } else {
                                Button("Push…") { confirming = true }.buttonStyle(.ottoProminent).disabled(rebuild.working)
                            }
                        }
                        .fixedSize()
                    }
                } else if let pushed = rebuild.pushed, pushed != there {
                    HStack {
                        close("Leave It")
                        Button("Follow the New One") { rebuild.followPushed() }.buttonStyle(.ottoProminent)
                    }
                    .fixedSize()
                } else {
                    close("Done")
                }
            }
            .confirmationDialog("Overwrite \(there) with the new pool?", isPresented: $confirming) {
                Button("Overwrite \(there)", role: .destructive) { rebuild.push() }
            } message: {
                Text("Otto pushes only if nobody else pushed to it since the new pool was planned. The old one stays on this Mac as \(replaced.backup).")
            }
        }
    }

    private func close(_ name: LocalizedStringKey) -> some View {
        Button(name) { rebuild.discard(); rebuild.model.rebuild = nil }.disabled(rebuild.working)
    }
}

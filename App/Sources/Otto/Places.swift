import AppKit
import OttoCore
import SwiftUI

/// Which branches the page lists. Environments by their place among the columns.
enum PlacesFilter: Hashable {
    case all
    /// In an environment that is a branch, a test pool, and in no release yet.
    case waiting
    case here(Int)
    case missing(Int)
    /// First released with the release the environment is at.
    case new(Int)
}

extension Presence {
    var isThere: Bool { self == .in || self == .partly || self == .probably }
}

extension AppEnvironment {
    /// With its app, where the repository has several.
    var title: String { app.isEmpty ? name : "\(app) · \(name)" }

    var isRelease: Bool { if case let .tags(pattern) = source { !pattern.contains("-rc") } else { false } }
    var isBranch: Bool { if case .branch = source { true } else { false } }
}

extension BranchPlaces {
    /// The branches `filter` and `query` leave, those deleted only with `deleted`.
    func listed(_ filter: PlacesFilter, query: String, deleted: Bool) -> [PlacedBranch] {
        let query = query.trimmingCharacters(in: .whitespaces)
        return branches.filter { b in
            guard deleted || b.fullName != nil else { return false }
            return shows(b, filter) && (query.isEmpty || b.name.localizedCaseInsensitiveContains(query) || b.author.localizedCaseInsensitiveContains(query))
        }
    }

    private func shows(_ b: PlacedBranch, _ filter: PlacesFilter) -> Bool {
        func there(_ i: Int) -> Bool { b.cells.indices.contains(i) && b.cells[i].presence.isThere }
        switch filter {
        case .all: return true
        case .waiting:
            // Partly released still waits for the rest.
            let released = columns.indices.contains { columns[$0].environment.isRelease && (b.cells[$0].presence == .in || b.cells[$0].presence == .probably) }
            return !released && columns.indices.contains { columns[$0].environment.isBranch && there($0) }
        case let .here(i): return there(i)
        case let .missing(i): return !there(i)
        case let .new(i): return there(i) && columns.indices.contains(i) && b.cells[i].release == columns[i].at
        }
    }

    struct OutdatedPool: Equatable {
        let pool: AppEnvironment
        let release: String
        let branches: Int
    }

    /// The first pool with branches that came into it by themselves and are in the newest release too. In one
    /// rebuilt from that release they came with it, by the same commit.
    var outdatedPool: OutdatedPool? {
        for (p, pool) in columns.enumerated() where pool.environment.isBranch {
            for (r, release) in columns.enumerated() where release.environment.isRelease && release.at != nil && release.at == release.releases.first {
                let shipped = branches.filter { b in
                    b.cells[p].presence == .in && b.cells[p].commit != nil && b.cells[r].presence == .in
                        && b.cells[r].release == release.at && b.cells[p].commit != b.cells[r].commit
                }
                if !shipped.isEmpty { return OutdatedPool(pool: pool.environment, release: release.at ?? "", branches: shipped.count) }
            }
        }
        return nil
    }

    /// There is both an environment that is a branch and one of releases.
    var canWait: Bool { columns.contains { $0.environment.isBranch } && columns.contains { $0.environment.isRelease } }
}

/// Behind the page: the environments, what was read about them, and what is chosen.
@MainActor @Observable final class PlacesDesk {
    let model: RepoModel
    /// Nil until they were read; `isSetUp` is false when these are only suggested.
    private(set) var environments: [AppEnvironment]?
    private(set) var isSetUp = false
    private(set) var places: BranchPlaces?
    private(set) var reading = false
    /// Squashed and rebased branches are being looked for.
    private(set) var comparing = false
    private(set) var problem: String?
    private(set) var fetched: Date?
    var app = "" { didSet { if app != oldValue { filter = .all; cell = 0; read() } } }
    var filter = PlacesFilter.all
    var query = ""
    var showsDeleted = false
    /// The branch chosen, by name, and the environment.
    var branch: String?
    var cell = 0
    /// Releases looked at instead of the newest.
    private var releases: [AppEnvironment: String] = [:]
    private var deleted: UInt32 = 200
    private var stop: StopSignal?
    /// Answers to an older question are dropped.
    private var asked = 0

    init(_ model: RepoModel) { self.model = model }

    var apps: [String] { Array(Set((environments ?? []).map(\.app))).filter { !$0.isEmpty }.sorted() }

    /// Those of the chosen app and those all apps share.
    private var shown: [AppEnvironment] { (environments ?? []).filter { app.isEmpty || $0.app.isEmpty || $0.app == app } }

    func open() {
        guard let repo = model.repo else { return }
        Task {
            let (kept, suggested) = await Task.detached { () -> ([AppEnvironment]?, [AppEnvironment]) in
                if let kept = (try? repo.environments()) ?? nil { return (kept, []) }
                return (nil, (try? repo.suggestedEnvironments()) ?? [])
            }.value
            guard model.isOpen(repo) else { return }
            (environments, isSetUp) = (kept ?? suggested, kept != nil)
            if !apps.contains(app) { app = "" }
            read()
        }
    }

    func save(_ new: [AppEnvironment]) {
        guard let repo = model.repo else { return }
        Task {
            let result = await Task.detached { Result { try repo.setEnvironments(environments: new) } }.value
            if case let .failure(e) = result { model.alert = e.message; return }
            guard model.isOpen(repo) else { return }
            (environments, isSetUp, filter, cell) = (new, true, .all, 0)
            if !apps.contains(app) { app = "" }
            read()
        }
    }

    /// Looks at another release of an environment; nil for the newest.
    func look(at release: String?, of environment: AppEnvironment) {
        releases[environment] = release
        read()
    }

    func showMoreDeleted() {
        deleted += 1000
        read()
    }

    /// First what the history says, then what comparing the changes adds.
    func read() {
        guard let repo = model.repo, isSetUp else { return }
        end()
        asked += 1
        let (mine, stop) = (asked, StopSignal())
        let (picks, deleted) = (shown.map { EnvironmentPick(environment: $0, release: releases[$0]) }, deleted)
        (self.stop, reading) = (stop, true)
        Task {
            let quick = await Task.detached {
                (Result { try repo.branchPlaces(views: picks, deleted: deleted, compare: nil) }, repo.lastFetch())
            }.value
            guard mine == asked else { return }
            reading = false
            fetched = quick.1.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            guard take(quick.0), !picks.isEmpty else { return }
            comparing = true
            let full = await Task.detached { Result { try repo.branchPlaces(views: picks, deleted: deleted, compare: stop) } }.value
            guard mine == asked else { return }
            comparing = false
            _ = take(full)
        }
    }

    /// The comparison stops; what it found out so far is kept for the next one.
    func end() {
        stop?.stop()
        asked += 1
        (stop, reading, comparing) = (nil, false, false)
    }

    private func take(_ result: Result<BranchPlaces, Error>) -> Bool {
        switch result {
        case let .success(read):
            if places != read { places = read }
            problem = nil
            return true
        case let .failure(e):
            problem = e.message
            return false
        }
    }

    /// Shows a commit in the history of the branch or release it is in.
    func show(_ commit: String, in column: EnvironmentColumn) {
        guard let at = column.at else { return }
        if case .tags = column.environment.source, let tag = model.tags.first(where: { $0.name == at }) { model.view(ViewedRef(tag), tip: commit) }
        else if let b = model.branches.first(where: { $0.name == at }) { model.view(ViewedRef(b), tip: commit) }
    }

    /// Releases the user doesn't want to rebuild a pool for.
    private var dismissed = Set(UserDefaults.standard.stringArray(forKey: "poolOffersDismissed") ?? [])

    func offers(_ release: String) -> Bool { !dismissed.contains("\(model.path) \(release)") }

    func dismiss(_ release: String) {
        dismissed.insert("\(model.path) \(release)")
        UserDefaults.standard.set(Array(dismissed), forKey: "poolOffersDismissed")
    }

    /// Opens the way to a new pool, from the newest releases or the main branch.
    func rebuild(_ pool: AppEnvironment) {
        let releases = (places?.columns ?? []).filter(\.environment.isRelease)
        let tags = releases.flatMap { column in
            [column.at].compactMap { $0 } + column.releases.prefix(5).filter { $0 != column.at }
        }
        let main = ["main", "master", "trunk", "develop"].compactMap { name in
            self.model.branches.first { $0.remote && $0.name == "\($0.remoteName ?? "")/\(name)" } ?? self.model.branches.first { !$0.remote && $0.name == name }
        }.first
        var bases: [String] = []
        for tag in tags where !bases.contains("refs/tags/\(tag)") { bases.append("refs/tags/\(tag)") }
        if let main { bases.append(ViewedRef(main).ref) }
        guard !bases.isEmpty else { model.alert = String(localized: "There is no release or main branch to start from."); return }
        model.rebuild = PoolRebuild(model: model, pool: pool, bases: bases)
    }

    func show(_ b: PlacedBranch) {
        guard let row = model.branches.first(where: { ViewedRef($0).ref == b.fullName }) else { return }
        model.view(ViewedRef(row), tip: row.id)
    }
}

/// In the sidebar, above the branches.
struct PlacesButton: View {
    let model: RepoModel

    var body: some View {
        Button { model.showingPlaces.toggle() } label: {
            Label("Environments", systemImage: "square.stack.3d.up") // the page's whole name doesn't fit a narrow sidebar
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.ottoText.opacity(model.showingPlaces ? 0.1 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Which branch is in which release and test environment (⇧⌘E)")
        .accessibilityAddTraits(model.showingPlaces ? .isSelected : [])
    }
}

/// Every branch and where it is: a row for each, a column for each environment.
struct PlacesPage: View {
    let model: RepoModel
    @State private var desk: PlacesDesk
    @State private var editing = false
    @FocusState private var listFocused: Bool

    init(model: RepoModel) {
        self.model = model
        _desk = State(initialValue: PlacesDesk(model))
    }

    var body: some View {
        Group {
            if let rebuild = model.rebuild {
                PoolPage(rebuild: rebuild)
            } else {
                VStack(spacing: 0) {
                    PlacesBar(desk: desk, toList: { listFocused = true }) { editing = true }
                    Divider()
                    content.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .glassPanel()
        .onAppear { desk.open() }
        .onDisappear { desk.end() }
        .onChange(of: model.branches) { desk.read() }
        .onChange(of: model.tags) { desk.read() }
        .onChange(of: model.rebuild == nil) { _, over in if over { desk.open() } } // the pool may be another branch now
        .onChange(of: model.busy) { _, busy in if busy == nil { desk.read() } } // a fetch that brought nothing is news too
        .sheet(isPresented: $editing, onDismiss: { listFocused = true }) { EnvironmentsSheet(model: model, environments: desk.environments ?? []) { desk.save($0) } }
    }

    @ViewBuilder private var content: some View {
        if desk.environments == nil {
            Color.clear
        } else if !desk.isSetUp || desk.environments?.isEmpty == true {
            setup
        } else if let places = desk.places {
            VStack(spacing: 0) {
                if let old = places.outdatedPool, desk.offers(old.release) { offer(old) }
                PlacesTable(desk: desk, places: places, focused: $listFocused)
                    .onAppear { listFocused = true } // the arrow keys work at once
                Divider()
                PlacesDetail(desk: desk, places: places)
            }
        } else if let problem = desk.problem {
            ContentUnavailableView("Can't be read", systemImage: "exclamationmark.triangle", description: Text(verbatim: problem))
        } else {
            ProgressView()
        }
    }

    /// A release came out with work that the pool still has from before.
    private func offer(_ old: BranchPlaces.OutdatedPool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "shippingbox").foregroundStyle(.secondary)
                Text("\(old.release) is out, with \(old.branches) branches that \(old.pool.title) had for testing.").lineLimit(2)
                Spacer(minLength: 8)
                Button("Rebuild…") { desk.rebuild(old.pool) }.fixedSize()
                Button("Dismiss", systemImage: "xmark") { desk.dismiss(old.release) }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            Divider()
        }
    }

    private var setup: some View {
        let found = desk.environments ?? []
        return ContentUnavailableView {
            Label("See what is where", systemImage: "square.stack.3d.up")
        } description: {
            Text("Tell Otto which branches and release tags stand for your environments. It then shows for every branch whether it is in the test pool or in a release, and since when.")
            if !found.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Found in this repository:").foregroundStyle(.secondary)
                    ForEach(Array(found.prefix(8).enumerated()), id: \.offset) { _, e in
                        HStack(spacing: 6) {
                            RefGlyph(kind: e.isBranch ? .remote : .tag)
                            Text(verbatim: e.title).fontWeight(.medium)
                            Text(verbatim: e.place).foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                    }
                    if found.count > 8 { Text("and \(found.count - 8) more").foregroundStyle(.secondary) }
                }
                .padding(.top, 10)
            }
        } actions: {
            HStack {
                Button(found.isEmpty ? "Set Up Environments…" : "Change…") { editing = true }
                if !found.isEmpty { Button("Use These") { desk.save(found) }.buttonStyle(.ottoProminent).keyboardShortcut(.defaultAction) }
            }
        }
    }
}

extension AppEnvironment {
    /// The branch or tags that stand for it.
    var place: String {
        switch source {
        case let .branch(name): name.replacingOccurrences(of: "refs/heads/", with: "").replacingOccurrences(of: "refs/remotes/", with: "")
        case let .tags(pattern): pattern
        }
    }
}

/// Above the table: which app, which branches, and how fresh all of this is.
private struct PlacesBar: View {
    @Bindable var desk: PlacesDesk
    /// Gives the list the keyboard.
    let toList: () -> Void
    let edit: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text("Releases & Environments").font(.headline).lineLimit(1).fixedSize()
            if desk.isSetUp, desk.places != nil {
                if desk.apps.count > 1 {
                    Picker("App", selection: $desk.app) {
                        Text("All Apps").tag("")
                        ForEach(desk.apps, id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
                Picker("Show", selection: $desk.filter) { filters }.labelsHidden().fixedSize()
                TextField("Filter", text: $desk.query, prompt: Text("Branch or author").foregroundStyle(.tertiary))
                    .textFieldStyle(.plain)
                    .searchCapsule()
                    .frame(minWidth: 90, maxWidth: 220)
                    .onExitCommand { desk.query = ""; toList() }
                    .onSubmit(toList)
                    .onKeyPress(.downArrow) { toList(); return .handled }
            }
            Spacer(minLength: 0)
            if desk.reading || desk.comparing {
                ProgressView().controlSize(.small)
                    .help(desk.comparing ? "Looking for squashed and rebased branches by their changes…" : "Reading the history…")
            }
            if desk.isSetUp { freshness.layoutPriority(1) }
            Menu {
                Toggle("Show Deleted Branches", isOn: $desk.showsDeleted)
                Button("Edit Environments…", action: edit)
            } label: {
                Label("More", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            Button("Back to History", systemImage: "xmark") { desk.model.showingPlaces = false }
                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                .keyboardShortcut(.cancelAction)
                .help("Back to the history (Esc)")
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
    }

    @ViewBuilder private var filters: some View {
        Text("All Branches").tag(PlacesFilter.all)
        if desk.places?.canWait == true { Text("In Test, Not Released").tag(PlacesFilter.waiting) }
        let columns = desk.places?.columns ?? []
        // The column's menu sets these; a picker needs the one chosen among its items.
        switch desk.filter {
        case .all, .waiting: EmptyView()
        case let .here(i) where columns.indices.contains(i): Text("In \(columns[i].environment.title)").tag(desk.filter)
        case let .missing(i) where columns.indices.contains(i): Text("Not in \(columns[i].environment.title)").tag(desk.filter)
        case let .new(i) where columns.indices.contains(i): Text("New in \(columns[i].at ?? "")").tag(desk.filter)
        default: EmptyView()
        }
    }

    /// An old fetch gives old answers. In a narrow window its age is in the button's tooltip.
    private var freshness: some View {
        TimelineView(.everyMinute) { _ in
            let age = desk.fetched.map { Text("Fetched \($0.formatted(.relative(presentation: .named)))") } ?? Text("Not fetched yet")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    age.foregroundStyle(.secondary).lineLimit(1)
                    fetch
                }
                fetch.help(age)
            }
        }
        .font(.callout)
    }

    private var fetch: some View {
        Button("Fetch") { desk.model.sync("Fetching…", done: "Fetched") { try $0.fetch() } }
            .fixedSize()
            .disabled(desk.model.busy != nil)
    }
}

private enum PlacesLayout {
    static let branch: CGFloat = 240
    static let cell: CGFloat = 156
    /// What the list keeps free left and right of its rows.
    static let inset: CGFloat = 16
    /// Room for a scroll bar that is always shown.
    static let scroller: CGFloat = 16

    static func needed(_ columns: Int) -> CGFloat { branch + cell * CGFloat(columns) + 2 * inset + scroller }
    /// The branch column takes what is left. As a number, so that a scroll bar in the list doesn't move its cells away from the header.
    static func branch(_ columns: Int, in width: CGFloat) -> CGFloat { max(branch, branch + width - needed(columns)) }
}

private struct PlacesTable: View {
    @Bindable var desk: PlacesDesk
    let places: BranchPlaces
    let focused: FocusState<Bool>.Binding

    var body: some View {
        let rows = places.listed(desk.filter, query: desk.query, deleted: desk.showsDeleted)
        GeometryReader { geo in
            let needed = PlacesLayout.needed(places.columns.count)
            let branch = PlacesLayout.branch(places.columns.count, in: geo.size.width)
            // A scroll bar that is always shown takes its height from the table, not from what is below.
            let bar = needed > geo.size.width && NSScroller.preferredScrollerStyle == .legacy ? PlacesLayout.scroller : 0
            ScrollView(.horizontal, showsIndicators: needed > geo.size.width) {
                VStack(spacing: 0) {
                    header(branch).padding(.horizontal, PlacesLayout.inset).frame(maxWidth: .infinity, alignment: .leading).frame(height: 44)
                    Divider()
                    List(selection: $desk.branch) {
                        ForEach(rows, id: \.name) { b in
                            // In a stack: the outermost view of a row isn't told that the row is chosen (backgroundProminence).
                            HStack(spacing: 0) { PlacesRow(desk: desk, branch: b, columns: places.columns, branchWidth: branch) }
                                .listRowSeparator(.hidden)
                        }
                        if desk.showsDeleted, places.moreDeleted > 0 {
                            Button("Show More Deleted Branches (\(Int(places.moreDeleted)))") { desk.showMoreDeleted() }.buttonStyle(.link)
                        }
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
                    .focused(focused)
                    .onKeyPress(.leftArrow) { move(-1) }
                    .onKeyPress(.rightArrow) { move(1) }
                    .overlay { if rows.isEmpty { empty } }
                }
                .frame(width: max(needed, geo.size.width), height: geo.size.height - bar)
            }
        }
    }

    private func move(_ by: Int) -> KeyPress.Result {
        guard places.columns.indices.contains(desk.cell + by) else { return .ignored }
        desk.cell += by
        return .handled
    }

    private var empty: some View {
        ContentUnavailableView {
            Text(places.branches.isEmpty ? "No branches yet" : "No branches match")
        } actions: {
            if desk.filter != .all || !desk.query.isEmpty { Button("Show All") { (desk.filter, desk.query) = (.all, "") } }
        }
    }

    private func header(_ branch: CGFloat) -> some View {
        HStack(spacing: 0) {
            Text("Branch").padding(.leading, 4).frame(width: branch, alignment: .leading)
            ForEach(Array(places.columns.enumerated()), id: \.offset) { i, column in
                PlacesHeader(desk: desk, column: column, place: i).padding(.trailing, 10).frame(width: PlacesLayout.cell, alignment: .leading)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}

/// An environment's name and where it is, with what can be asked about it.
private struct PlacesHeader: View {
    let desk: PlacesDesk
    let column: EnvironmentColumn
    let place: Int

    var body: some View {
        Menu {
            Button("Only What Is Here") { desk.filter = .here(place) }
            Button("Only What Isn't Here") { desk.filter = .missing(place) }
            if let at = column.at, !column.releases.isEmpty {
                Button("Only What Is New in \(at)") { desk.filter = .new(place) }
                Divider()
                Menu("Look at Another Release") {
                    ForEach(Array(column.releases.prefix(40).enumerated()), id: \.offset) { i, release in
                        Toggle(isOn: Binding(get: { release == at }, set: { if $0 { desk.look(at: i == 0 ? nil : release, of: column.environment) } })) {
                            Text(verbatim: release)
                        }
                    }
                }
            }
            if column.environment.isBranch, column.id != nil {
                Divider()
                Button("Rebuild From a Release…") { desk.rebuild(column.environment) }
            }
            if let id = column.id {
                Divider()
                Button("Show Its History") { desk.show(id, in: column) }
            }
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: desk.app.isEmpty ? column.environment.title : column.environment.name).fontWeight(.semibold).foregroundStyle(Color.ottoText)
                if let at = column.at { Text(verbatim: at).font(.caption) } else { Text("nothing there yet").font(.caption) }
            }
            .lineLimit(1).truncationMode(.middle)
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .help(help)
    }

    private var help: String {
        guard let at = column.at, let time = column.time else { return String(localized: "No branch or tag matches \(column.environment.place)") }
        return "\(at), \(Date(timeIntervalSince1970: TimeInterval(time)).formatted(date: .abbreviated, time: .shortened))"
    }
}

private struct PlacesRow: View {
    let desk: PlacesDesk
    let branch: PlacedBranch
    let columns: [EnvironmentColumn]
    let branchWidth: CGFloat
    /// Increased on the chosen row of a focused list, whose fill is dark in light mode too.
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        if prominence == .increased { row.foregroundStyle(.white, .white.opacity(0.8), .white.opacity(0.6)) } else { row }
    }

    private var row: some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                RefGlyph(kind: branch.fullName?.hasPrefix("refs/heads/") == true ? .local : .remote).opacity(branch.fullName == nil ? 0.35 : 1)
                Text(verbatim: branch.name).lineLimit(1).truncationMode(.middle)
                if branch.fullName == nil { Text("deleted").font(.caption).foregroundStyle(.secondary) }
            }
            .help(Text(verbatim: "\(branch.name)\n\(branch.author), \(branch.time.day)"))
            .padding(.trailing, 12)
            .frame(width: branchWidth, alignment: .leading)
            ForEach(Array(branch.cells.enumerated()), id: \.offset) { i, cell in
                PlacesCell(cell: cell, empty: branch.empty)
                    .padding(.horizontal, 6)
                    .frame(width: PlacesLayout.cell - 6, height: 22, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill((prominence == .increased ? Color.white : .ottoText).opacity(chosen(i) ? 0.15 : 0)))
                    .padding(.leading, -6).padding(.trailing, 12)
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { (desk.branch, desk.cell) = (branch.name, i) })
                    .accessibilityLabel(columns.indices.contains(i) ? Text(verbatim: columns[i].environment.title) : Text(verbatim: ""))
                    .accessibilityValue(Text(verbatim: cell.words(empty: branch.empty)))
            }
        }
        .frame(height: 26)
        .contextMenu {
            if branch.fullName != nil { Button("Show Its History") { desk.show(branch) } }
            Button("Copy Name") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(branch.name, forType: .string)
            }
        }
    }

    private func chosen(_ i: Int) -> Bool { desk.branch == branch.name && desk.cell == i }
}

extension Int64 {
    /// A time in seconds as a day, with the year when it isn't this one.
    var day: String {
        let date = Date(timeIntervalSince1970: TimeInterval(self))
        let short = Date.FormatStyle.dateTime.day().month(.abbreviated)
        return date.formatted(Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year) ? short : short.year())
    }
}

extension EnvironmentCell {
    var symbol: String? {
        switch presence {
        case .in: "checkmark.circle.fill"
        case .probably: "checkmark.circle"
        case .partly: "circle.lefthalf.filled"
        case .reverted: "arrow.uturn.backward.circle"
        case .out: nil
        }
    }

    var tint: Color {
        switch presence {
        case .in, .probably: Color(nsColor: NSColor.Fill.green)
        case .partly: Color(nsColor: NSColor.Fill.orange)
        case .reverted: Color(nsColor: NSColor.Fill.red)
        case .out: .secondary
        }
    }

    /// What the table says: a day, or what is different about it.
    func words(empty: Bool) -> String {
        switch presence {
        case .in: time?.day ?? String(localized: "in it")
        case .probably: String(localized: "\(time?.day ?? "") probably")
        case .partly: reason == .rewritten ? String(localized: "older version") : String(localized: "\(Int(missing)) commits missing")
        case .reverted: String(localized: "reverted \(revertedAt?.day ?? "")")
        case .out: empty ? String(localized: "nothing of its own") : String(localized: "not in it")
        }
    }
}

private struct PlacesCell: View {
    let cell: EnvironmentCell
    let empty: Bool
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        HStack(spacing: 5) {
            if let symbol = cell.symbol {
                Image(systemName: symbol).foregroundStyle(prominence == .increased ? .white : cell.tint).frame(width: 16, alignment: .leading)
                Text(verbatim: cell.words(empty: empty)).foregroundStyle(.secondary)
            } else {
                Text(verbatim: "–").foregroundStyle(.tertiary).frame(width: 16, alignment: .leading)
            }
        }
        .font(.callout).monospacedDigit().lineLimit(1)
    }
}

/// Below the table: the chosen branch in the chosen environment, in a sentence, and the way to its commits.
private struct PlacesDetail: View {
    let desk: PlacesDesk
    let places: BranchPlaces

    var body: some View {
        Group {
            if let b = places.listed(desk.filter, query: desk.query, deleted: desk.showsDeleted).first(where: { $0.name == desk.branch }), b.cells.indices.contains(desk.cell), places.columns.indices.contains(desk.cell) {
                let (cell, column) = (b.cells[desk.cell], places.columns[desk.cell])
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: cell.symbol ?? "circle.dotted").font(.title2).foregroundStyle(cell.tint)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(headline(b, cell, column)).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: details(b, cell, column)).font(.callout).foregroundStyle(.secondary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    }
                    .textSelection(.enabled)
                    Spacer(minLength: 8)
                    if let revert = cell.revertedBy { Button("Show Revert") { desk.show(revert, in: column) } }
                    if let commit = cell.commit { Button("Show Commit") { desk.show(commit, in: column) } }
                    if b.fullName != nil { Button("Show Branch") { desk.show(b) } }
                }
            } else {
                Text("Choose a branch to see when and how it got there. ← and → go through the environments.").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 80)
    }

    private func headline(_ b: PlacedBranch, _ cell: EnvironmentCell, _ column: EnvironmentColumn) -> String {
        let place = column.environment.title
        switch cell.presence {
        case .in: return cell.time.map { String(localized: "In \(place) since \($0.day)") } ?? String(localized: "In \(place)")
        case .probably: return String(localized: "Probably in \(place) since \(cell.time?.day ?? "")")
        case .partly: return cell.reason == .rewritten ? String(localized: "An older version is in \(place)") : String(localized: "Partly in \(place): \(Int(cell.missing)) commits are missing")
        case .reverted: return String(localized: "Taken out of \(place) on \(cell.revertedAt?.day ?? "")")
        case .out: return String(localized: "Not in \(place)")
        }
    }

    private func details(_ b: PlacedBranch, _ cell: EnvironmentCell, _ column: EnvironmentColumn) -> String {
        var parts: [String] = []
        switch cell.presence {
        case .in where b.empty: parts.append(String(localized: "The branch has no commits of its own: it is new, or was merged by fast-forward."))
        case .in where cell.commit == nil: parts.append(String(localized: "It was merged by fast-forward, so git doesn't say when."))
        case .out where b.empty: parts.append(String(localized: "The branch has no commits of its own."))
        case .out where !cell.compared:
            parts.append(desk.comparing ? String(localized: "No merge brought it. Otto is comparing the changes, in case it was squashed or rebased.")
                                        : String(localized: "No merge brought it. Its changes were not compared this far back: if it was squashed or rebased, Otto can't tell."))
        case .out: parts.append(String(localized: "No merge brought it, and no commit there makes the same changes."))
        case .reverted: parts.append(String(localized: "Its changes, or some of them, were reverted. Merging the branch again doesn't bring them back; reverting the revert does."))
        default: break
        }
        switch cell.reason {
        case .sameChanges: parts.append(String(localized: "Other commits there make the same changes: it was squashed, rebased or cherry-picked."))
        case .cherryPicked: parts.append(String(localized: "Commits there say they were cherry-picked from it."))
        case .rewritten: parts.append(String(localized: "The branch was rebased or amended after it was merged on \(cell.time?.day ?? "")."))
        case nil: break
        }
        if let by = cell.by, cell.presence != .out { parts.append(String(localized: "Brought in by \(by).")) }
        if let release = cell.release { parts.append(String(localized: "First in \(release).")) }
        return parts.joined(separator: " ")
    }
}

/// The environments of a repository: a name for each, and the branch or tags that stand for it.
struct EnvironmentsSheet: View {
    struct Draft: Identifiable {
        let id = UUID()
        var app = ""
        var name = ""
        var isBranch = true
        var branch = ""
        var pattern = "v*"

        init() {}

        init(_ e: AppEnvironment) {
            (app, name) = (e.app, e.name)
            switch e.source {
            case let .branch(name): branch = name
            case let .tags(pattern): (isBranch, self.pattern) = (false, pattern)
            }
        }

        var isComplete: Bool { !name.trimmed.isEmpty && !(isBranch ? branch : pattern.trimmed).isEmpty }
        var environment: AppEnvironment {
            AppEnvironment(app: app.trimmed, name: name.trimmed, source: isBranch ? .branch(name: branch) : .tags(pattern: pattern.trimmed))
        }
    }

    let model: RepoModel
    let save: ([AppEnvironment]) -> Void
    @State private var drafts: [Draft]
    @Environment(\.dismiss) private var dismiss

    init(model: RepoModel, environments: [AppEnvironment], save: @escaping ([AppEnvironment]) -> Void) {
        (self.model, self.save) = (model, save)
        _drafts = State(initialValue: environments.isEmpty ? [Draft()] : environments.map(Draft.init))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Environments").font(.headline)
            Text("A shared branch, such as a test pool, or the tags of an app's releases. Fill in the app only if this repository ships several.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List {
                ForEach($drafts) { $draft in
                    EnvironmentRow(model: model, draft: $draft) { drafts.removeAll { $0.id == draft.id } }
                }
                .onMove { drafts.move(fromOffsets: $0, toOffset: $1) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            HStack {
                Button("Add Environment", systemImage: "plus") { drafts.append(Draft()) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save(drafts.map(\.environment)); dismiss() }
                    .buttonStyle(.ottoProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!drafts.allSatisfy(\.isComplete))
            }
        }
        .padding(16)
        .frame(width: 720, height: 460)
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespaces) }
}

private struct EnvironmentRow: View {
    let model: RepoModel
    @Binding var draft: EnvironmentsSheet.Draft
    let remove: () -> Void
    @State private var releases: [String]?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            TextField("Name", text: $draft.name, prompt: Text("Test pool")).frame(width: 150)
            TextField("App", text: $draft.app, prompt: Text("All apps")).frame(width: 120)
            Picker("Kind", selection: $draft.isBranch) {
                Text("Branch").tag(true)
                Text("Release tags").tag(false)
            }
            .labelsHidden().fixedSize()
            VStack(alignment: .leading, spacing: 3) {
                if draft.isBranch {
                    Picker("Branch", selection: $draft.branch) {
                        if draft.branch.isEmpty { Text("Choose…").tag("") }
                        else if !model.branches.contains(where: { ViewedRef($0).ref == draft.branch }) { Text("\(draft.environment.place) (gone)").tag(draft.branch) }
                        ForEach(model.branches.map(ViewedRef.init), id: \.ref) { Text(verbatim: $0.name).tag($0.ref) }
                    }
                    .labelsHidden()
                } else {
                    TextField("Pattern", text: $draft.pattern, prompt: Text(verbatim: "web/v*"))
                        .font(.system(.body, design: .monospaced))
                        .help("* stands for anything. Release candidates count only when the pattern names them: v*-rc*")
                    if let releases {
                        Group {
                            if let newest = releases.first { Text("\(releases.count) releases, newest \(newest)") } else { Text("No tag matches") }
                        }
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Remove", systemImage: "minus.circle", action: remove).labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .textFieldStyle(.roundedBorder)
        .padding(.vertical, 4)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 } // not from the first text, which is in the middle of the row
        .task(id: draft.isBranch ? nil : draft.pattern) {
            guard !draft.isBranch, let repo = model.repo else { return }
            let pattern = draft.pattern.trimmed
            let found = await Task.detached { try? repo.releases(pattern: pattern) }.value
            if !Task.isCancelled { releases = found }
        }
    }
}

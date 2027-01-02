import OttoCore
import SwiftUI

/// A push the user asked for, before it is confirmed.
struct PushRequest: Identifiable {
    let id = UUID()
    var force = false
}

extension Outgoing {
    /// The branch on the remote, as git writes it.
    var place: String { "\(remote)/\(target)" }

    /// Whether git would take the push, as far as is known here, and it would change something.
    func canPush(force: Bool) -> Bool {
        if force { return total > 0 || missingTotal > 0 || remoteHead == nil }
        return missingTotal == 0 && (total > 0 || remoteHead == nil)
    }
}

extension RepoModel {
    /// Shows what would go; nothing is pushed before the user confirms it there.
    func askToPush(force: Bool = false) {
        guard repo != nil, busy == nil else { return }
        pushing = PushRequest(force: force)
    }

    /// Once the sheet is gone: an alert that comes up while it closes would be lost.
    func pushConfirmed() {
        if pullsBeforePush {
            pullsBeforePush = false
            // Back to what would go now. After a failed pull its alert is all there is to see.
            sync("Pulling…", done: "Pulled", { try $0.pull() }, then: { self.pushing = PushRequest() })
        }
        guard let (seen, force) = confirmedPush else { return }
        confirmedPush = nil
        sync("Pushing…", done: "Pushed") { try $0.pushOutgoing(seen: seen, force: force) }
    }
}

/// The commits a push would send, with their files and diffs, and where they go.
struct PushSheet: View {
    let model: RepoModel
    @State private var force: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var seen: Outgoing?
    @State private var problem: String?
    @State private var picked = Pick.all
    @State private var files: [FileChange] = []
    @State private var file: FileChange?
    /// With what it is of: the last one stays until the next is read.
    @State private var diff: (of: Shown, diff: FileDiff)?
    @State private var steps = DiffSteps()
    @State private var fetching = false
    @AppStorage("pushListWidth") private var listWidth = 330.0
    /// The most the lists can take and leave the diff enough; from the window's size.
    @State private var listLimit = 600.0

    enum Pick: Hashable { case all, commit(String) }
    /// What the file list is of.
    private struct Listed: Equatable { let base: String?, head: String?, pick: Pick }
    private struct Shown: Equatable { let listed: Listed, file: FileChange? }

    init(model: RepoModel, request: PushRequest) {
        self.model = model
        _force = State(initialValue: request.force)
    }

    /// Without commits to take off the remote a forced push is a plain one.
    private var forcing: Bool { force && (seen?.missingTotal ?? 0) > 0 }
    private var nothing: Bool { seen.map { !$0.canPush(force: true) } ?? (problem != nil) }
    private var listed: Listed { Listed(base: seen?.base, head: seen?.head, pick: picked) }

    var body: some View {
        VStack(spacing: 0) {
            if let seen {
                header(seen).padding(.horizontal, 20).padding(.vertical, 12)
                Divider()
                if seen.missingTotal > 0 {
                    warning(seen).padding(.horizontal, 20).padding(.vertical, 10)
                    Divider()
                }
                content(seen).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let problem {
                ContentUnavailableView("Nothing to push", systemImage: "arrow.up.circle", description: Text(verbatim: problem))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Color.clear
            }
            Divider()
            buttons.padding(.horizontal, 20).padding(.vertical, 12)
        }
        .resizableSheet("push", smallest: CGSize(width: 720, height: 480), ideal: CGSize(width: 1040, height: 660))
        .background { StepKeys(step: step) }
        // Follows the branch: an agent may commit while the window is open.
        .task(id: model.branches.first { $0.isHead && !$0.remote }) { await load() }
        .task(id: listed) { await listFiles() }
        .task(id: Shown(listed: listed, file: file)) { await readDiff() }
    }

    private func header(_ seen: Outgoing) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: seen.branch).font(.headline).truncationMode(.middle).help(seen.branch)
            Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityLabel("to")
            Text(verbatim: seen.place).font(.headline).truncationMode(.middle).help(seen.place)
            if seen.remoteHead == nil {
                Text("New Branch").font(.caption.weight(.semibold)).fixedSize()
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
                    .help("The remote doesn't have this branch yet. The push makes it.")
            }
            Spacer(minLength: 12)
            if fetching { ProgressView().controlSize(.small) }
            Button("Fetch", systemImage: "arrow.triangle.2.circlepath") { fetch() }.fixedSize()
                .disabled(fetching).help("What the remote has is shown as of the last fetch")
        }
        .lineLimit(1)
    }

    private func warning(_ seen: Outgoing) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Group {
                    if forcing {
                        Text("The force push takes the commits listed under \(seen.place) off the remote. It goes through only if nobody pushed since your last fetch, and ⌥⌘Z can’t undo it.")
                    } else {
                        Text("\(seen.place) has commits that aren't here. Pull them first, or force the push and take them off the remote.")
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 14) {
                    Button("Pull") { pull() }.disabled(fetching || forcing).help("Pull, then see again what will go")
                    Toggle("Force push (with lease)", isOn: $force).toggleStyle(.checkbox).fixedSize()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func content(_ seen: Outgoing) -> some View {
        if seen.commits.isEmpty, seen.missing.isEmpty {
            if seen.remoteHead == nil {
                ContentUnavailableView("No new commits", systemImage: "arrow.triangle.branch",
                                       description: Text("The remote has all commits of this branch. The push only makes the branch there."))
            } else {
                ContentUnavailableView("Nothing to push", systemImage: "checkmark.circle",
                                       description: Text("\(seen.place) has every commit of this branch, as of the last fetch."))
            }
        } else {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    commits(seen).frame(maxHeight: height(seen)).layoutPriority(1)
                    Divider()
                    fileList.frame(minHeight: 134)
                }
                .frame(minWidth: 260, maxWidth: listWidth)
                .layoutPriority(1)
                SplitHandle(value: Binding(get: { min(listWidth, listLimit) }, set: { listWidth = $0 }), axis: .horizontal, range: 260...listLimit)
                detail.frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
            }
            .onGeometryChange(for: Double.self) { min(600, max(260, $0.size.width - 390)) } action: { listLimit = $0 }
        }
    }

    /// What the commit list needs to show all its rows. The files get the rest: with an even split the commits a
    /// force push removes were out of sight in a small window, above a file list with room to spare.
    private func height(_ seen: Outgoing) -> CGFloat {
        let commits = CGFloat(seen.commits.count + seen.missing.count) * 43
        let lines = [seen.total > 1, Int(seen.total) > seen.commits.count, Int(seen.missingTotal) > seen.missing.count]
        return 24 + commits + CGFloat(lines.count { $0 }) * 24 + CGFloat([seen.commits, seen.missing].count { !$0.isEmpty }) * 48
    }

    private func commits(_ seen: Outgoing) -> some View {
        List(selection: Binding(get: { picked }, set: { if let new = $0 { picked = new } })) {
            if forcing { missing(seen) } // first: what is lost must not be out of sight in a small window
            if !seen.commits.isEmpty {
                Section {
                    if seen.total > 1 { Text("All Changes Together").tag(Pick.all) }
                    ForEach(seen.commits, id: \.id) { row($0) }
                    if Int(seen.total) > seen.commits.count { more(Int(seen.total) - seen.commits.count) }
                } header: {
                    Text("\(Int(seen.total)) commits to push")
                }
            }
            if !forcing { missing(seen) }
        }
        .scrollContentBackground(.hidden)
        .accessibilityLabel("Commits")
    }

    /// The commits only the remote has.
    @ViewBuilder private func missing(_ seen: Outgoing) -> some View {
        if !seen.missing.isEmpty {
            Section {
                ForEach(seen.missing, id: \.id) { row($0) }
                if Int(seen.missingTotal) > seen.missing.count { more(Int(seen.missingTotal) - seen.missing.count) }
            } header: {
                if forcing {
                    Text("Will be removed from \(seen.place)").foregroundStyle(.red).lineLimit(1).truncationMode(.middle)
                } else {
                    Text("Only on \(seen.place)").lineLimit(1).truncationMode(.middle)
                }
            }
        }
    }

    private func more(_ count: Int) -> some View {
        Text("and \(count) older ones").foregroundStyle(.secondary).selectionDisabled()
    }

    private func row(_ commit: LogRow) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: commit.summary).lineLimit(1)
            HStack(spacing: 6) {
                Text(verbatim: String(commit.id.prefix(7))).monospaced()
                Text(verbatim: commit.author).truncationMode(.tail)
                Spacer(minLength: 4)
                Text(Date(timeIntervalSince1970: TimeInterval(commit.time)).formatted(.relative(presentation: .named))).fixedSize()
            }
            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.vertical, 2)
        .readableWhenChosen()
        .help(commit.summary)
        .tag(Pick.commit(commit.id))
    }

    private var fileList: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("\(files.count) files").foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(verbatim: "+\(files.reduce(0) { $0 + Int($1.added ?? 0) })").foregroundStyle(.green)
                Text(verbatim: "−\(files.reduce(0) { $0 + Int($1.removed ?? 0) })").foregroundStyle(.red)
            }
            .font(.callout.weight(.medium).monospacedDigit())
            .padding(.horizontal, 16).padding(.top, 8)
            files(in: files)
        }
    }

    private func files(in files: [FileChange]) -> some View {
        ScrollViewReader { list in
            List(files, id: \.self, selection: $file) { f in
                FileRow(path: f.path, oldPath: f.oldPath, kind: f.kind, added: f.added, removed: f.removed)
            }
            .scrollContentBackground(.hidden)
            .accessibilityLabel("Files")
            .onChange(of: file) { if let file { list.scrollTo(file) } }
        }
    }

    @ViewBuilder private var detail: some View {
        if let diff, let shown = diff.of.file, file != nil {
            DiffView(diff: diff.diff, path: shown.path, row: nil, id: id(shown, in: diff.of.listed), steps: steps, onHunk: { _, _, _ in }, step: step)
        } else if files.isEmpty {
            ContentUnavailableView("No file changes", systemImage: "doc")
        } else {
            Color.clear
        }
    }

    private var buttons: some View {
        HStack(spacing: 12) {
            if seen != nil, let problem {
                Label(problem, systemImage: "exclamationmark.triangle").lineLimit(2).textSelection(.enabled).help(problem)
            }
            Spacer(minLength: 0)
            Button(nothing ? "Close" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            if !nothing {
                // A forced push isn't one Return away.
                Button { push() } label: {
                    if forcing { Text("Force Push") } else if let total = seen?.total, total > 0 { Text("Push \(Int(total)) Commits") } else { Text("Push") }
                }
                .buttonStyle(.ottoProminent)
                .keyboardShortcut(forcing ? KeyboardShortcut(.return, modifiers: .command) : .defaultAction)
                .help(forcing ? "⌘↩" : "↩")
                .disabled(seen?.canPush(force: forcing) != true || fetching)
            }
        }
    }

    private func id(_ file: FileChange, in listed: Listed) -> String { "push \(listed.head ?? "") \(listed.pick) \(file.path)" }

    /// The next change in this file, else the first of the next file; backwards the other way round.
    private func step(_ direction: Int) {
        steps.takeFocus()
        if steps.go(direction) { return }
        guard let i = files.firstIndex(where: { $0 == file }), files.indices.contains(i + direction) else { NSSound.beep(); return }
        steps.entering = (id(files[i + direction], in: listed), direction)
        file = files[i + direction]
    }

    private func load() async {
        guard let repo = model.repo else { return }
        let read = await Task.detached { Result { try repo.outgoing() } }.value
        guard !Task.isCancelled else { return }
        switch read {
        case let .success(new):
            (seen, problem) = (new, nil)
            let known = (new.commits + new.missing).map { Pick.commit($0.id) }
            // One commit is all there is; without any, the first of the remote's.
            if new.total > 1 ? picked != .all && !known.contains(picked) : !known.contains(picked) {
                picked = new.total > 1 ? .all : known.first ?? .all
            }
        case let .failure(e): (seen, problem) = (nil, e.message)
        }
    }

    private func listFiles() async {
        guard let repo = model.repo, let seen else { files = []; file = nil; return }
        let picked = picked
        let read = await Task.detached {
            Result {
                switch picked {
                case .all: try repo.outgoingFiles(seen: seen)
                case let .commit(id): try repo.commitFiles(id: id)
                }
            }
        }.value
        guard !Task.isCancelled else { return }
        switch read {
        case let .success(new):
            let path = file?.path
            files = new
            file = new.first { $0.path == path } ?? new.first
        case let .failure(e): (files, file, problem) = ([], nil, e.message)
        }
    }

    private func readDiff() async {
        // Another commit was picked and its files are on the way: they start this again.
        guard let repo = model.repo, let seen, let file, files.contains(file) else { return }
        let (picked, shown) = (picked, Shown(listed: listed, file: file))
        let read = await Task.detached {
            Result {
                switch picked {
                case .all: try repo.outgoingFileDiff(seen: seen, file: file)
                case let .commit(id): try repo.commitFileDiff(id: id, file: file)
                }
            }
        }.value
        guard !Task.isCancelled else { return }
        switch read {
        case let .success(new): diff = (shown, new)
        case let .failure(e): (diff, problem) = (nil, e.message)
        }
    }

    private func fetch() {
        guard let repo = model.repo, !fetching else { return }
        (fetching, problem) = (true, nil)
        Task {
            let result = await Task.detached { Result { try repo.fetch() } }.value
            await load()
            fetching = false
            if case let .failure(e) = result { problem = e.message }
            model.refresh()
        }
    }

    private func push() {
        guard let seen, seen.canPush(force: forcing), !fetching else { return }
        model.confirmedPush = (seen, forcing)
        dismiss()
    }

    private func pull() {
        model.pullsBeforePush = true
        dismiss()
    }
}

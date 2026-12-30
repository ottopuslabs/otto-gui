import AppKit
import OttoCore
import SwiftUI

/// Below the history: the working tree (files, commit box, diff) or the selected commit, stash or
/// checkpoint (header, files, diff).
struct DetailPane: View {
    @Bindable var model: RepoModel
    /// The unstaged files a discard is asked for, and how many staged ones in the selection it leaves alone.
    @State private var confirmDiscard: (rows: [ChangeRow], skipped: Int) = ([], 0)
    /// Beside the history: the files sit above the diff, with the message next to them.
    var wide = false
    @AppStorage("filesWidth") private var filesWidth = 320.0
    /// The most the files can take and leave the diff enough; from the pane's size.
    @State private var filesLimit = 560.0
    @AppStorage("filesHeight") private var filesHeight = 230.0
    @State private var steps = DiffSteps()
    /// The suggestion being edited.
    @State private var editing: ReviewItem?
    /// The thread being answered.
    @State private var answering: PullRequestThread?
    /// The line a comment is being written on.
    @State private var commenting: NewComment?

    var body: some View {
        let outer = wide ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        let inner = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        outer {
            ScrollViewReader { list in
                inner {
                    if model.history == .uncommitted {
                        // Picking a file means reading its diff: the history makes room (see RepoModel.reading).
                        List(selection: Binding(get: { model.marked }, set: { model.select($0); model.reading = true })) {
                            section("Unstaged", model.section(staged: false))
                            section("Staged", model.section(staged: true))
                        }
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 96) // the commit box never squeezes the files away
                        .onKeyPress(keys: [.upArrow, .downArrow], action: arrow)
                        // Space stages / unstages the selected files, ⌫ discards them (after asking).
                        .onKeyPress(.space) {
                            let rows = model.targets(for: nil)
                            guard !rows.isEmpty else { return .ignored }
                            model.toggleStage(rows)
                            return .handled
                        }
                        .onKeyPress(.delete) {
                            guard model.targets(for: nil).contains(where: { !$0.staged }) else { return .ignored }
                            askDiscard(model.targets(for: nil))
                            return .handled
                        }
                        .confirmationDialog(confirmDiscard.rows.count == 1 ? String(localized: "Discard changes to \(confirmDiscard.rows[0].path)?")
                                                                           : String(localized: "Discard changes to \(confirmDiscard.rows.count) files?"),
                                            isPresented: Binding(get: { !confirmDiscard.rows.isEmpty }, set: { if !$0 { confirmDiscard = ([], 0) } })) {
                            Button("Discard", role: .destructive) { model.discard(confirmDiscard.rows) }
                        } message: {
                            Text(confirmDiscard.skipped > 0
                                 ? "The \(confirmDiscard.skipped) staged files in the selection are left as they are. A checkpoint is taken first, and ⌥⌘Z brings the changes back."
                                 : "A checkpoint is taken first, and ⌥⌘Z brings the changes back.")
                        }
                        Divider()
                        CommitBox(model: model)
                    } else {
                        if let stash = model.stashes.first(where: { model.history == .stash($0.id) }) {
                            StashHeader(model: model, stash: stash)
                        } else if let checkpoint = model.checkpoints.first(where: { model.history == .checkpoint($0.id) }) {
                            CheckpointHeader(model: model, checkpoint: checkpoint, wide: wide)
                                .layoutPriority(wide ? 0 : 1) // stacked, a summary gets what the files can spare
                        } else if case let .branch(base) = model.history {
                            BranchHeader(model: model, base: base, wide: wide)
                        } else if let commit = model.commit { CommitHeader(model: model, commit: commit, wide: wide) }
                        Divider()
                        List(model.listedCommitFiles, id: \.self,
                             selection: Binding(get: { model.commitFile }, set: { model.commitFile = $0; model.reading = true })) { file in
                            FileRow(path: file.path, oldPath: file.oldPath, kind: file.kind, added: file.added, removed: file.removed,
                                    lostTests: model.commitLostTests.of(file.path),
                                    suggestions: model.suggestions(for: file.path).count, threads: model.openThreads(for: file.path).count)
                                .contextMenu { fileMenu(file) }
                        }
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 84)
                        .onKeyPress(keys: [.upArrow, .downArrow], action: arrow)
                    }
                }
                // Stepping through changes walks down the files: keep the one shown in sight.
                .onChange(of: model.selected) { if let row = model.selected { list.scrollTo(RepoModel.Pick(row)) } }
                .onChange(of: model.commitFile) { if let file = model.commitFile { list.scrollTo(file) } }
            }
            // Dragged wide in a large window, the files give way in a small one and get their size back later.
            .frame(minWidth: wide ? nil : 240, maxWidth: wide ? nil : filesWidth, minHeight: wide ? 160 : nil, maxHeight: wide ? filesHeight : nil)
            .glassPanel()
            .layoutPriority(1)
            if wide {
                SplitHandle(value: Binding(get: { min(filesHeight, filesLimit) }, set: { filesHeight = $0 }), axis: .vertical, range: 160...filesLimit)
            } else {
                SplitHandle(value: Binding(get: { min(filesWidth, filesLimit) }, set: { filesWidth = $0 }), axis: .horizontal, range: 240...filesLimit)
            }
            VStack(spacing: 0) {
                if let review = model.reviews[model.history] {
                    ReviewBar(model: model, review: review)
                    Divider()
                }
                ThreadBar(model: model)
                diff.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minWidth: 320, maxWidth: .infinity, minHeight: 150, maxHeight: .infinity).paperSheet()
        }
        .onGeometryChange(for: Double.self) { wide ? min(480, max(160, $0.size.height - 160)) : min(560, max(240, $0.size.width - 330)) } action: { filesLimit = $0 }
        .sheet(item: $editing) { item in SuggestionEditor(item: item) { model.edit(item.id, $0) } }
        .sheet(item: $answering) { thread in
            if let discussion = model.discussion { ReplySheet(model: model, pullRequest: discussion.pullRequest, thread: thread) }
        }
        .sheet(item: $commenting) { new in
            if let discussion = model.discussion { ReplySheet(model: model, pullRequest: discussion.pullRequest, thread: nil, line: new.line) }
        }
        .background { StepKeys(step: step) } // also from the file list, and past files without a diff to show
    }

    private func id(of file: FileChange) -> String { "\(model.history.id ?? "") \(file.path)" }
    private func id(of row: ChangeRow) -> String { "\(row.staged ? "staged" : "unstaged") \(row.path)" }

    /// The next change in this file, else the first of the next file; backwards the other way round.
    private func step(_ direction: Int) {
        steps.takeFocus()
        stepInPlace(direction)
    }

    /// Without taking the keyboard from the file list. `wholeFile` skips the changes left in this one.
    private func stepInPlace(_ direction: Int, wholeFile: Bool = false) {
        model.reading = true
        if !wholeFile, steps.go(direction) { return }
        func neighbour<T: Equatable>(_ files: [T], of file: T?) -> T? {
            guard let i = files.firstIndex(where: { $0 == file }), files.indices.contains(i + direction) else { return nil }
            return files[i + direction]
        }
        if model.history == .uncommitted {
            guard let next = neighbour(model.listed, of: model.selected) else { NSSound.beep(); return }
            steps.entering = (id(of: next), wholeFile ? 1 : direction)
            model.selected = next
        } else {
            guard let next = neighbour(model.listedCommitFiles, of: model.commitFile) else { NSSound.beep(); return }
            steps.entering = (id(of: next), wholeFile ? 1 : direction)
            model.commitFile = next
        }
    }

    /// ↑ and ↓ in the file list walk through the changes as well; with ⌥ from file to file.
    private func arrow(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.isDisjoint(with: [.shift, .command, .control]) else { return .ignored }
        stepInPlace(press.key == .downArrow ? 1 : -1, wholeFile: press.modifiers.contains(.option))
        return .handled
    }

    @ViewBuilder private var diff: some View {
        if model.history != .uncommitted {
            if let diff = model.commitDiff, let file = model.commitDiffFile, model.commitFile != nil {
                noted(model.commitLostTests.of(file.path)) {
                    DiffView(diff: diff, path: file.path, row: nil, id: id(of: file), steps: steps, openInEditor: { model.openInEditor(file.path) },
                             onHunk: { _, _, _ in }, suggestions: suggestions(for: file.path), onFocus: { model.reading = true }, step: step)
                }
            } else if case .branch = model.history, model.commitFiles.isEmpty {
                ContentUnavailableView("No committed changes on this branch", systemImage: "checkmark.circle")
            } else if case .checkpoint = model.history {
                if model.comparison?.files.isEmpty == true {
                    ContentUnavailableView("No changes since this checkpoint", systemImage: "checkmark.circle")
                } else {
                    Color.clear
                }
            } else if model.commit != nil, model.commitFiles.isEmpty {
                ContentUnavailableView("No file changes", systemImage: "doc")
            } else {
                Color.clear
            }
        } else if let row = model.selected, row.kind == .conflicted {
            ConflictedFile(model: model, path: row.path)
        } else if let diff = model.diff, let row = model.diffRow, model.selected != nil {
            noted(model.lostTests.of(row.path)) {
                DiffView(diff: diff, path: row.path, row: row, id: id(of: row), steps: steps, openInEditor: { model.openInEditor(row.path) },
                         onHunk: { model.applyHunk($0, lines: $1, action: $2) }, suggestions: suggestions(for: row.path),
                         onFocus: { model.reading = true }, step: step)
            }
        } else if model.rows.isEmpty {
            ContentUnavailableView("Working tree clean", systemImage: "checkmark.circle")
        } else {
            ContentUnavailableView("Select a file", systemImage: "doc.text.magnifyingglass")
        }
    }

    private func noted(_ tests: [LostTest], @ViewBuilder diff: () -> some View) -> some View {
        VStack(spacing: 0) {
            if !tests.isEmpty {
                LostTestsNote(tests: tests)
                Divider()
            }
            diff()
        }
    }

    private func suggestions(for path: String) -> Suggestions {
        Suggestions(items: model.suggestions(for: path), threads: model.threads(for: path),
                    revealed: model.revealedThread.map(AnyHashable.init) ?? model.revealed.map(AnyHashable.init), act: { item, action in
            switch action {
            case .keep: model.keep(item.id)
            case .edit: editing = item
            case .dismiss: model.dismiss(item.id)
            }
        }, reply: { answering = $0 }, model: model, comment: model.shownDiscussion == nil ? nil : { line in
            let removed = line.kind == .removed
            commenting = NewComment(line: ThreadLine(path: path, line: removed ? line.oldLine : line.newLine, removed: removed, code: line.text, place: .exact))
        })
    }

    /// Take one file's change from the selected commit into the working tree.
    @ViewBuilder private func fileMenu(_ file: FileChange) -> some View {
        if let id = model.history.id {
            if case .commit = model.history {
            Button("Apply This Change to Working Tree") {
                model.perform { try $0.applyFileChange(id: id, path: file.path, oldPath: file.oldPath) }
            }
            .help("Like a cherry-pick of this file only; conflicts are left as markers")
            Button("Restore File as of This Commit") {
                model.perform { try $0.restoreFile(id: id, path: file.path) }
            }
            .disabled(file.kind == .deleted)
            Divider()
            }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(file.path, forType: .string)
            }
        }
    }

    private func askDiscard(_ rows: [ChangeRow]) {
        let unstaged = rows.filter { !$0.staged }
        guard !unstaged.isEmpty else { return }
        confirmDiscard = (unstaged, rows.count - unstaged.count)
    }

    @ViewBuilder private func section(_ title: LocalizedStringKey, _ rows: [ChangeRow]) -> some View {
        if !rows.isEmpty {
            let staged = rows[0].staged
            Section {
                // Identified by what the selection holds: with any other id the list builds every row,
                // in sight or not, on each change to find its tag (80 ms per click with 600 files).
                ForEach(rows, id: \.pick) { row in
                    FileRow(path: row.path, oldPath: nil, kind: row.kind, added: row.added, removed: row.removed,
                            lostTests: model.lostTests.of(row.path),
                            suggestions: model.suggestions(for: row.path).count,
                            action: (staged ? String(localized: "Unstage") : String(localized: "Stage"), staged ? "minus.circle" : "plus.circle", { model.toggleStage(row) }))
                        .contextMenu {
                            // On a picked file the menu is for the whole selection, else for this file only.
                            let all = model.targets(for: row)
                            let n = all.count
                            let sides = Set(all.map(\.staged))
                            let toggle = sides == [true] ? (n == 1 ? String(localized: "Unstage") : String(localized: "Unstage \(n) Files"))
                                : sides == [false] ? (n == 1 ? String(localized: "Stage") : String(localized: "Stage \(n) Files"))
                                : (n == 1 ? String(localized: "Move") : String(localized: "Move \(n) Files"))
                            Button(toggle) { model.toggleStage(all) }
                            Button(n == 1 ? String(localized: "Stash This File…") : String(localized: "Stash \(n) Files…")) { model.stash(all) }
                                .disabled(all.contains { $0.kind == .conflicted })
                            if sides.contains(false) {
                                Divider()
                                let m = all.filter { !$0.staged }.count
                                Button(m == 1 ? String(localized: "Discard Changes…") : String(localized: "Discard \(m) Files…"), role: .destructive) { askDiscard(all) }
                            }
                        }
                        // A click opens a conflicted file's page; the arrow keys only pass over it.
                        .simultaneousGesture(TapGesture(count: row.kind == .conflicted ? 1 : 2).onEnded {
                            if row.kind != .conflicted {
                                model.toggleStage(row)
                            } else if NSEvent.modifierFlags.isDisjoint(with: [.command, .shift, .control]) {
                                withAnimation(.snappy) { model.merging = row.path }
                            }
                        })
                }
            } header: {
                HStack {
                    Text(title).foregroundStyle(.secondary)
                    Text("\(rows.count)").foregroundStyle(.secondary)
                    Spacer()
                    Button(staged ? String(localized: "Unstage All") : String(localized: "Stage All")) { model.stageAll(rows, staged: staged) }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
            }
        }
    }
}

/// One changed file: status letter, name, folder (dimmed), line counts.
struct FileRow: View {
    let path: String
    let oldPath: String?
    let kind: ChangeKind
    let added: UInt32?
    let removed: UInt32?
    /// Tests this file lost: a warning beside the counts.
    var lostTests: [LostTest] = []
    /// How many suggestions a review has for it.
    var suggestions = 0
    /// How many open threads its pull request has on it.
    var threads = 0
    /// Shown instead of the line counts while the pointer is over the row: (title, symbol, run).
    var action: (String, String, () -> Void)? // title is already localized
    @State private var hovering = false

    var body: some View { row.readableWhenChosen() }

    @ViewBuilder private var row: some View {
        let url = URL(fileURLWithPath: path)
        let folder = url.deletingLastPathComponent().relativePath
        HStack(spacing: 8) {
            Text(kind.letter)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(Color.ink(on: kind.tint))
                .frame(width: 16, height: 16)
                .background(kind.tint, in: RoundedRectangle(cornerRadius: 4))
            HStack(spacing: 6) { // the name stays whole; a long folder loses its start
                Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).layoutPriority(1) // keeps the extension
                if folder != "." { FolderName(folder: folder) }
            }
            .help(oldPath.map { "\($0) → \(path)" } ?? path)
            Spacer(minLength: 4)
            if !lostTests.isEmpty {
                let why = lostTests.sentences.joined(separator: "\n")
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).help(why).accessibilityLabel(why)
            }
            if threads > 0 {
                Label("\(threads)", systemImage: "bubble.left.and.bubble.right")
                    .labelStyle(.titleAndIcon).font(.caption.monospacedDigit())
                    .help("\(threads) open threads on the pull request")
            }
            if suggestions > 0 {
                Label("\(suggestions)", systemImage: "text.bubble")
                    .labelStyle(.titleAndIcon).font(.caption.monospacedDigit())
                    .help("\(suggestions) suggestions")
            }
            if hovering, let (title, symbol, run) = action {
                Button(title, systemImage: symbol, action: run)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(title)
            } else if let added, let removed {
                LineCounts(added: Int(added), removed: Int(removed)).font(.caption)
            }
        }
        .onHover { hovering = $0 }
    }
}

/// "+12 −4", without the side that is zero.
struct LineCounts: View {
    let added: Int
    let removed: Int
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let chosen = prominence == .increased
        if added + removed > 0 {
            HStack(spacing: 4) {
                if added > 0 { Text("+\(added)").foregroundStyle(chosen ? .white : .green) }
                if removed > 0 { Text("−\(removed)").foregroundStyle(chosen ? .white : .red) }
            }
            .monospacedDigit()
        }
    }
}

extension LineCounts {
    /// Of all the files together.
    init(files: [FileChange]) {
        self.init(added: files.reduce(0) { $0 + Int($1.added ?? 0) }, removed: files.reduce(0) { $0 + Int($1.removed ?? 0) })
    }
}

/// Summary, body, author, date, id, parents and refs of the selected commit.
struct CommitHeader: View {
    let model: RepoModel
    let commit: CommitDetail
    /// Beside the file list, at its height; above it otherwise.
    var wide = false

    var body: some View {
        let (summary, body) = splitMessage(commit.message)
        let date = Date(timeIntervalSince1970: TimeInterval(commit.authorTime))
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(summary).font(.headline).textSelection(.enabled)
                if !commit.refs.isEmpty {
                    Flow(spacing: 4) {
                        ForEach(commit.refs, id: \.self) { RefBadge(name: $0, colors: model.chip($0, on: commit.id)) }
                    }
                }
                if !body.isEmpty {
                    Text(body).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
                    GridRow {
                        Text("Author").foregroundStyle(.secondary)
                        Text("\(commit.author) <\(commit.email)>").textSelection(.enabled)
                    }
                    if commit.committer != commit.author { // e.g. cherry-picked by somebody else
                        GridRow {
                            Text("Committed by").foregroundStyle(.secondary)
                            Text(commit.committer).textSelection(.enabled)
                        }
                    }
                    GridRow {
                        Text("Date").foregroundStyle(.secondary)
                        Text(date.formatted(.relative(presentation: .named)))
                            .help(date.formatted(date: .complete, time: .standard))
                    }
                    GridRow {
                        Text("Commit").foregroundStyle(.secondary)
                        HStack(spacing: 4) {
                            Text(commit.id.prefix(10)).font(.callout.monospaced()).textSelection(.enabled)
                            Button("Copy", systemImage: "doc.on.doc") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(commit.id, forType: .string)
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Copy the full commit id")
                        }
                    }
                    if !commit.parents.isEmpty {
                        GridRow {
                            Text(commit.parents.count > 1 ? String(localized: "Parents") : String(localized: "Parent")).foregroundStyle(.secondary)
                            HStack(spacing: 6) {
                                ForEach(commit.parents, id: \.self) { p in
                                    Button(String(p.prefix(8))) { model.reveal(p) }
                                        .buttonStyle(.link)
                                        .font(.callout.monospaced())
                                }
                            }
                        }
                    }
                }
                .font(.callout)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: wide ? .infinity : 220)
        .fixedSize(horizontal: false, vertical: !wide)
    }
}

/// A branch or tag name on a commit.
struct RefBadge: View {
    let name: String
    let colors: (fill: NSColor, text: NSColor)
    var body: some View {
        Text(name)
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .truncationMode(.middle)
            .help(name)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .foregroundStyle(Color(nsColor: colors.text))
            .background(Color(nsColor: colors.fill), in: Capsule())
    }
}

/// Lays views out like words: the next line starts when one doesn't fit. None gets wider than the line.
struct Flow: Layout {
    let spacing: CGFloat

    private func frames(_ width: CGFloat, _ views: Subviews) -> [CGRect] {
        var (x, y, line) = (CGFloat(0), CGFloat(0), CGFloat(0))
        return views.map { view in
            let size = view.sizeThatFits(.init(width: min(view.sizeThatFits(.unspecified).width, width), height: nil))
            if x > 0, x + size.width > width { (x, y, line) = (0, y + line + spacing, 0) }
            defer { (x, line) = (x + size.width + spacing, max(line, size.height)) }
            return CGRect(origin: CGPoint(x: x, y: y), size: size)
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let all = frames(proposal.width ?? .infinity, subviews)
        return CGSize(width: all.map(\.maxX).max() ?? 0, height: all.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(bounds.width, subviews)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .init(frame.size))
        }
    }
}

/// "summary\n\nbody" → (summary, body).
func splitMessage(_ message: String) -> (String, String) {
    let parts = message.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
    let summary = parts.first.map(String.init) ?? ""
    let body = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
    return (summary, body)
}

/// The gap between two panels; drag it to resize the one before it.
struct SplitHandle: View {
    @Binding var value: Double
    let axis: Axis
    let range: ClosedRange<Double>
    var onDrag: () -> Void = {}
    @State private var start: Double?
    @State private var hovering = false

    var body: some View {
        let vertical = axis == .vertical
        ZStack {
            Capsule()
                .fill(.secondary.opacity(hovering || start != nil ? 0.6 : 0.2))
                .frame(width: vertical ? 36 : 4, height: vertical ? 4 : 36)
        }
        .frame(maxWidth: vertical ? .infinity : 10, maxHeight: vertical ? 10 : .infinity)
        .contentShape(Rectangle())
        .onHover { inside in
            hovering = inside
            inside ? (vertical ? NSCursor.resizeUpDown : NSCursor.resizeLeftRight).push() : NSCursor.pop()
        }
        .gesture(
            DragGesture(coordinateSpace: .global)
                .onChanged { drag in
                    if start == nil { onDrag() }
                    let base = start ?? value
                    start = base
                    let delta = vertical ? drag.translation.height : drag.translation.width
                    value = min(max(base + delta, range.lowerBound), range.upperBound)
                }
                .onEnded { _ in start = nil }
        )
    }
}

/// The window's backdrop: a hint of the desktop, blurred, under the canvas colour.
struct WindowBackdrop: View {
    var body: some View { Blur().overlay(Color(nsColor: .ottoCanvas)) }
}

private struct Blur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .underWindowBackground
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

extension View {
    /// History, file list, commit box: Liquid Glass on macOS 26 and later, a material before.
    @ViewBuilder func glassPanel(_ radius: CGFloat = 14) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let filled = background(Color(nsColor: .ottoPanel)).clipShape(shape)
        if #available(macOS 26, *) {
            filled.glassEffect(.regular, in: shape)
        } else {
            filled.background(.regularMaterial, in: shape)
        }
    }

    /// The code: the one opaque surface in the window, so text never sits on blur.
    func paperSheet(_ radius: CGFloat = 14) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        // The shadow is the sheet's, not the content's: that would be worked out again from every line of
        // the diff on each frame of an animation.
        return clipShape(shape)
            .overlay(shape.strokeBorder(Color(nsColor: .separatorColor).opacity(0.5)))
            .background { shape.fill(Color(nsColor: .ottoPaper)).shadow(color: .black.opacity(0.16), radius: 12, y: 4) }
    }
}

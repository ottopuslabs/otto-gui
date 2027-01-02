import OttoCore
import SwiftUI

/// One conflicted file as a code editor: both sides above, the result below as text to edit freely.
/// Accepting a side writes its lines into the result; Resolve File writes the result as it is shown.
struct ConflictView: View {
    let model: RepoModel
    let path: String
    let steps: DiffSteps

    @State private var document: MergeDocument?
    @State private var loadError: String?
    @State private var showBase = false
    /// How wide the header is: in a narrow window its words give way, so that the file's name stays.
    @State private var width: CGFloat = 1000
    @AppStorage(Whitespace.key) private var ignoreSpace = false

    private var regions: [ConflictRegion] { document?.file.regions ?? [] }
    private var left: Int { document?.state.left ?? 0 }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let loadError {
                ContentUnavailableView("Can't show conflicts", systemImage: "exclamationmark.triangle", description: Text(loadError))
            } else if let document {
                MergeEditor(document: document, labels: labels, proposals: proposals, showBase: showBase, ignoreSpace: ignoreSpace)
                    .id(ObjectIdentifier(document))
            } else {
                Color.clear
            }
        }
        .background(Color(nsColor: .ottoPaper))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .task(id: path) { await load() }
        .onAppear { steps.conflict = { go($0) } }
        .onDisappear { steps.conflict = nil }
    }

    /// The next or previous conflict; false past the last one, so F7 goes on to the next file.
    private func go(_ direction: Int) -> Bool {
        guard let document, regions.indices.contains(document.current + direction) else { return false }
        document.current += direction
        return true
    }

    /// The branches' names. Git calls ours HEAD; in a merge that is the current branch.
    private var labels: (ours: String, theirs: String) {
        let ours = regions.first?.oursLabel ?? "", theirs = regions.first?.theirsLabel ?? ""
        return (ours == "HEAD" && model.operation?.kind == .merge && !model.branch.isEmpty ? model.branch : ours, theirs)
    }

    private var header: some View {
        let url = URL(fileURLWithPath: path)
        let folder = url.deletingLastPathComponent().relativePath
        let current = document?.current ?? 0
        let ours = labels.ours.isEmpty ? String(localized: "ours") : labels.ours
        let theirs = labels.theirs.isEmpty ? String(localized: "theirs") : labels.theirs
        return HStack(spacing: 10) {
            // In a narrow window the folder gives way first, then the name.
            HStack(spacing: 6) {
                Text(url.lastPathComponent).fontWeight(.semibold).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                if folder != "." { FolderName(folder: folder) }
            }
            .layoutPriority(1)
            .help(path)
            let count = left == 0 ? String(localized: "All conflicts resolved") : String(localized: "\(left) of \(regions.count) conflicts left")
            Group { if width < 640, left > 0 { Text(verbatim: "\(left) / \(regions.count)").help(count).accessibilityLabel(count) } else { Text(count) } }
                .font(.callout.monospacedDigit())
                .foregroundStyle(left == 0 ? Color.green : .secondary)
                .lineLimit(1)
                .fixedSize()
                .opacity(document == nil ? 0 : 1)
            Spacer(minLength: 0)
            ControlGroup {
                Button("Previous Conflict", systemImage: "chevron.up") { _ = go(-1) }
                    .help("Previous conflict (⇧F7)")
                    .disabled(current == 0)
                Button("Next Conflict", systemImage: "chevron.down") { _ = go(1) }
                    .help("Next conflict (F7)")
                    .disabled(current >= regions.count - 1)
            }
            .labelStyle(.iconOnly)
            .fixedSize()
            changesButton(ours: ours, theirs: theirs)
            aiButton
            Menu("Whole File", systemImage: "ellipsis") {
                Button("Use Entire File from \(ours)") { model.perform { try $0.resolveSide(path: path, side: .ours) } }
                    .help("Also drops what the other side changed outside the conflicts")
                Button("Use Entire File from \(theirs)") { model.perform { try $0.resolveSide(path: path, side: .theirs) } }
                    .help("Also drops what the other side changed outside the conflicts")
                Divider()
                if regions.contains(where: { $0.base != nil }) {
                    Toggle("Show Base", isOn: $showBase)
                }
                Toggle("Ignore Whitespace", isOn: $ignoreSpace)
                Button("Open in Editor") { model.openInEditor(path) }
                Button("Reload from Disk") {
                    model.merges[path] = nil
                    Task { await load() }
                }
                Button("Mark Resolved") { model.perform { try $0.markResolved(path: path) } }
                    .help("After editing the file yourself: stage it (refused while markers remain)")
            }
            .labelStyle(.iconOnly)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Whole File")
            Button("Resolve File") {
                guard let document else { return }
                let (source, text) = (document.file.source, document.text)
                model.perform { try $0.resolveText(path: path, source: source, text: text) }
            }
            .buttonStyle(.ottoProminent)
            .fixedSize()
            .disabled(document == nil || left > 0)
            .help(left > 0 ? String(localized: "Decide every conflict first") : String(localized: "Write the result and mark the file resolved"))
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .frame(height: 34)
    }

    /// What only one side changed: a click takes all of it into the result, or leaves all of it out once it is there.
    @ViewBuilder private func changesButton(ours: String, theirs: String) -> some View {
        if let document {
            let missing = document.pending(true, ignoringSpace: ignoreSpace)
            let there = document.pending(false, ignoringSpace: ignoreSpace)
            if !missing.isEmpty || !document.marked(ignoringSpace: ignoreSpace).isEmpty {
                let take = !missing.isEmpty
                let menu = Menu {
                    option("Take All", true, nil)
                    option("Take All from \(ours)", true, .ours)
                    option("Take All from \(theirs)", true, .theirs)
                    Divider()
                    option("Ignore All", false, nil)
                    option("Ignore All from \(ours)", false, .ours)
                    option("Ignore All from \(theirs)", false, .theirs)
                } label: {
                    Label(take ? "Take Non-Conflicting" : "Ignore Non-Conflicting", systemImage: take ? "text.badge.plus" : "text.badge.xmark")
                } primaryAction: {
                    document.takeAll(take, ignoringSpace: ignoreSpace)
                }
                .id(take) // a new button: the old one would keep its width, and the longer text be cut
                .disabled(!take && there.isEmpty)
                .help(take ? String(localized: "Changes only one side made that are not in the result: \(missing.count)")
                    : String(localized: "Changes only one side made that are in the result: \(there.count)"))
                words(menu, from: 880)
            }
        }
    }

    /// A button with its text, or only its icon when the header is narrower than `least`.
    @ViewBuilder private func words(_ button: some View, from least: CGFloat) -> some View {
        if width < least { button.labelStyle(.iconOnly).fixedSize() } else { button.labelStyle(.titleAndIcon).fixedSize() }
    }

    private func option(_ title: LocalizedStringKey, _ take: Bool, _ side: Side?) -> some View {
        Button(title) { document?.takeAll(take, from: side, ignoringSpace: ignoreSpace) }
            .disabled(document?.pending(take, from: side, ignoringSpace: ignoreSpace).isEmpty != false)
    }

    @ViewBuilder private var aiButton: some View {
        if model.proposing.contains(path) {
            HStack(spacing: 4) {
                ProgressView().controlSize(.small)
                Text("Asking \(model.preferredAgent?.name ?? "AI")…").foregroundStyle(.secondary)
            }
            .fixedSize()
        } else {
            words(Menu {
                ForEach(model.agents, id: \.name) { a in
                    Button("Resolve with \(a.name)") {
                        model.preferredAgentName = a.name
                        model.propose([path], with: a)
                    }
                }
            } label: {
                Label("Resolve with AI", systemImage: "sparkles")
            } primaryAction: {
                if let a = model.preferredAgent { model.propose([path], with: a) }
            }, from: 740)
            .help(model.aiBlocker ?? String(localized: "Ask \(model.preferredAgent?.name ?? "AI") for a proposal per conflict; you review before anything is staged"))
            .disabled(model.aiBlocker != nil)
        }
    }

    /// The AI's answers, if they are for the conflicts shown.
    private var proposals: (answers: [Proposal], id: UUID)? {
        guard let p = model.proposals[path], p.answers.count == regions.count, document?.fits(p.regions) == true else { return nil }
        return (p.answers, p.id)
    }

    /// Reads the file, or goes on with the result begun earlier when the file is still the same.
    private func load() async {
        guard let repo = model.repo else { return }
        let p = path
        let result = await Task.detached { Result { try repo.conflictFile(path: p) } }.value
        guard !Task.isCancelled, model.repo === repo else { return }
        switch result {
        case let .success(file):
            let begun = model.merges[path].flatMap { $0.file == file ? $0 : nil }
            let shown = begun ?? MergeDocument(path: path, file: file)
            model.merges[path] = shown
            if let direction = steps.entering?.direction { // stepped into: start at its first or last conflict
                shown.current = direction < 0 ? max(file.regions.count - 1, 0) : 0
            }
            steps.entering = nil
            document = shown
            loadError = nil
        case let .failure(e):
            document = nil
            loadError = e.message
        }
    }
}

/// Merge / rebase in progress: what it is, how many conflicts are left, continue or abort.
struct OperationBanner: View {
    let model: RepoModel
    let state: OperationState

    var body: some View {
        HStack {
            Image(systemName: "arrow.triangle.merge").foregroundStyle(.orange)
            Text(state.title).fontWeight(.medium)
            Text(state.conflicted.isEmpty ? String(localized: "All conflicts resolved") : String(localized: "\(state.conflicted.count) files with conflicts"))
                .foregroundStyle(.secondary)
            Spacer()
            ResolveAllButton(model: model)
            Button("Abort", role: .destructive) { model.perform { try $0.abortOperation() } }
            if let first = model.unresolved.first {
                Button("Resolve Conflicts") { withAnimation(.snappy) { model.merging = first } }.buttonStyle(.ottoProminent)
            } else {
                Button("Continue") { model.continueMerge() }.buttonStyle(.ottoProminent)
            }
        }
        .controlSize(.small)
        .padding(8)
        .background(.orange.opacity(0.12))
    }
}

extension OperationState {
    var title: LocalizedStringKey {
        switch kind {
        case .merge: "Merge in progress"
        case .rebase: "Rebase in progress"
        case .cherryPick: "Cherry-pick in progress"
        case .revert: "Revert in progress"
        }
    }
}

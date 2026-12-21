import AppKit
import OttoCore
import SwiftUI

/// One conflicted file, whole, in three columns that scroll together: ours, the result, theirs. What
/// merged cleanly reads the same in all three; at each conflict the result is an empty box until a
/// side is taken into it or something is typed. Resolve File splices the results in; every other byte
/// stays as it is.
struct ConflictView: View {
    let model: RepoModel
    let path: String
    let steps: DiffSteps

    @State private var file: ConflictFile?
    /// One entry per region; nil = not decided yet.
    @State private var results: [String?] = []
    @State private var loadError: String?
    /// The conflict F7 and the arrows in the bar went to.
    @State private var current = 0
    /// Long runs of merged text shown whole instead of folded.
    @State private var unfolded: Set<Int> = []
    @State private var showBase = false

    private var regions: [ConflictRegion] { file?.regions ?? [] }
    private var left: Int { results.filter { $0 == nil }.count }

    var body: some View {
        VStack(spacing: 0) {
            fileBar
            Divider()
            if let loadError {
                ContentUnavailableView("Can't show conflicts", systemImage: "exclamationmark.triangle", description: Text(loadError))
            } else if let file {
                heads
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(file.texts.indices, id: \.self) { i in
                                merged(i, file.texts[i], last: i == file.regions.count)
                                if i < file.regions.count { region(i).id(i) }
                            }
                        }
                    }
                    .onChange(of: current) { withAnimation { proxy.scrollTo(current, anchor: .center) } }
                    .task(id: file) { proxy.scrollTo(current, anchor: .center) }
                }
            }
        }
        .task(id: path) { await load() }
        .onChange(of: model.proposals[path]?.answers) { applyProposals() }
        .onAppear { steps.conflict = { go($0) } }
        .onDisappear { steps.conflict = nil }
    }

    /// The next or previous conflict; false past the last one, so F7 goes on to the next file.
    private func go(_ direction: Int) -> Bool {
        guard regions.indices.contains(current + direction) else { return false }
        current += direction
        return true
    }

    private var fileBar: some View {
        let ours = regions.first?.oursLabel ?? String(localized: "ours")
        let theirs = regions.first?.theirsLabel ?? String(localized: "theirs")
        return HStack {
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
            Text(left == 0 ? String(localized: "All conflicts resolved") : String(localized: "\(left) of \(regions.count) conflicts left"))
                .foregroundStyle(left == 0 ? Color.green : .secondary)
            Spacer()
            if regions.contains(where: { $0.base != nil }) {
                Toggle("Show Base", isOn: $showBase).toggleStyle(.button)
                    .help("Show what the lines were before either side changed them")
            }
            Menu("Whole File") {
                Button("Take \(ours)") { model.perform { try $0.resolveSide(path: path, side: .ours) } }
                Button("Take \(theirs)") { model.perform { try $0.resolveSide(path: path, side: .theirs) } }
                Divider()
                Button("Open in Editor") { model.openInEditor(path) }
                Button("Mark Resolved") { model.perform { try $0.markResolved(path: path) } }
                    .help("After editing the file yourself: stage it (refused while markers remain)")
            }
            .fixedSize()
            aiButton
            Button("Resolve File") {
                let final = results.map { $0 ?? "" }
                model.perform { try $0.resolveRegions(path: path, resolutions: final) }
            }
            .buttonStyle(.ottoProminent)
            .disabled(results.isEmpty || left > 0)
            .help(left > 0 ? String(localized: "Decide every conflict first") : String(localized: "Write the result and mark the file resolved"))
        }
        .controlSize(.small)
        .padding(8)
    }

    private var heads: some View {
        HStack(spacing: 0) {
            Text(regions.first?.oursLabel ?? "").foregroundStyle(.blue).frame(maxWidth: .infinity)
            Text("Result").frame(maxWidth: .infinity)
            Text(regions.first?.theirsLabel ?? "").foregroundStyle(.purple).frame(maxWidth: .infinity)
        }
        .font(.caption.bold())
        .padding(.vertical, 4)
    }

    // MARK: Rows

    /// Text that merged cleanly, the same in all three columns. A long run is folded down to the lines
    /// next to the conflicts; a click shows it whole.
    @ViewBuilder private func merged(_ i: Int, _ text: String, last: Bool) -> some View {
        let lines = Self.lines(text)
        let head = i == 0 ? 0 : 4, tail = last ? 0 : 4
        if lines.isEmpty {
            EmptyView()
        } else if lines.count <= head + tail + 3 || unfolded.contains(i) {
            same(lines)
        } else {
            same(Array(lines.prefix(head)))
            Button { unfolded.insert(i) } label: {
                Label("\(lines.count - head - tail) unchanged lines", systemImage: "arrow.up.and.down")
                    .font(.caption).frame(maxWidth: .infinity).padding(.vertical, 3)
                    .background(.quaternary.opacity(0.5))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            same(Array(lines.suffix(tail)))
        }
    }

    @ViewBuilder private func same(_ lines: [String]) -> some View {
        if !lines.isEmpty {
            let text = lines.joined(separator: "\n")
            HStack(alignment: .top, spacing: 0) {
                ForEach(0..<3, id: \.self) { _ in
                    code(text).foregroundStyle(.secondary).padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func region(_ i: Int) -> some View {
        let r = regions[i]
        let proposal = proposals.flatMap { $0.indices.contains(i) ? $0[i] : nil }
        let result = results[i]
        return HStack(alignment: .top, spacing: 0) {
            side(r.ours, tint: .blue, taken: result == r.ours, take: { results[i] = r.ours }, arrow: "chevron.right.2", leading: false)
            VStack(alignment: .leading, spacing: 4) {
                if showBase, let base = r.base {
                    Text("Base").font(.caption2.bold()).foregroundStyle(.secondary)
                    code(base).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(4).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 4))
                }
                TextEditor(text: Binding(get: { results[i] ?? "" }, set: { results[i] = $0 }))
                    .font(.system(size: 12, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .frame(height: height(of: [result ?? "", r.ours, r.theirs]))
                    .overlay(alignment: .topLeading) {
                        if result == nil {
                            Text("Take a side, or type the lines here").font(.caption).foregroundStyle(.tertiary)
                                .padding(.leading, 5).padding(.top, 1).allowsHitTesting(false)
                        }
                    }
                    .padding(2)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(result == nil ? Color.orange : Color.green.opacity(0.6)))
                HStack(spacing: 6) {
                    Menu("Both") {
                        Button("Both, \(r.oursLabel) first") { results[i] = r.ours + r.theirs }
                        Button("Both, \(r.theirsLabel) first") { results[i] = r.theirs + r.ours }
                    }
                    .fixedSize()
                    if let resolution = proposal?.resolution {
                        Button("Use AI Proposal") { results[i] = resolution }
                    }
                    if let proposal { confidenceBadge(proposal) }
                    Spacer()
                    if result != nil {
                        Button("Undecide", systemImage: "arrow.uturn.backward") { results[i] = nil }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                            .help("Empty the result and count this conflict as open again")
                    }
                }
                .controlSize(.small)
                if let error = proposal?.error {
                    Label("AI couldn't resolve this one: \(error)", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let explanation = proposal?.explanation, !explanation.isEmpty {
                    Label(explanation, systemImage: "sparkles").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity)
            side(r.theirs, tint: .purple, taken: result == r.theirs, take: { results[i] = r.theirs }, arrow: "chevron.left.2", leading: true)
        }
        .padding(.vertical, 4)
        .background(current == i ? Color.accentColor.opacity(0.08) : .clear)
        .overlay(alignment: .leading) {
            if current == i { Rectangle().fill(Color.accentColor).frame(width: 3) }
        }
        .contentShape(Rectangle())
        .onTapGesture { current = i }
    }

    /// One side of a conflict, with the button that takes its lines into the result next to the result.
    private func side(_ text: String, tint: Color, taken: Bool, take: @escaping () -> Void, arrow: String, leading: Bool) -> some View {
        let button = Button(action: take) { Image(systemName: arrow) }
            .buttonStyle(.borderless)
            .help("Take these lines into the result")
        return HStack(alignment: .top, spacing: 4) {
            if leading { button }
            code(text.isEmpty ? String(localized: "(no lines)") : text)
                .foregroundStyle(text.isEmpty ? .secondary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
                .background(tint.opacity(taken ? 0.22 : 0.08), in: RoundedRectangle(cornerRadius: 4))
            if !leading { button }
        }
        .padding(6)
        .frame(maxWidth: .infinity)
    }

    static func lines(_ text: String) -> [String] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return text.hasSuffix("\n") ? Array(lines.dropLast()) : lines
    }

    /// Room for the longest of `texts`, so the box seldom scrolls on its own.
    private func height(of texts: [String]) -> CGFloat {
        let lines = texts.map { Self.lines($0).count }.max() ?? 1
        return CGFloat(max(lines, 2)) * 15 + 8
    }

    private func code(_ text: String) -> some View {
        Text(verbatim: text.isEmpty ? " " : text)
            .font(.system(size: 12, design: .monospaced))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func confidenceBadge(_ p: Proposal) -> some View {
        let (text, color): (LocalizedStringKey, Color) = switch p.confidence {
        case .high: ("AI: high confidence", .green)
        case .medium: ("AI: medium confidence", .orange)
        case .low: ("AI: low confidence, review carefully", .red)
        }
        return Text(text).font(.caption.bold()).foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
    }

    @ViewBuilder private var aiButton: some View {
        if model.proposing.contains(path) {
            HStack(spacing: 4) {
                ProgressView().controlSize(.small)
                Text("Asking \(model.preferredAgent?.name ?? "AI")…").foregroundStyle(.secondary)
            }
        } else {
            Menu {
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
            }
            .fixedSize()
            .help(model.aiBlocker ?? String(localized: "Ask \(model.preferredAgent?.name ?? "AI") for a proposal per conflict; you review before anything is staged"))
            .disabled(model.aiBlocker != nil)
        }
    }

    /// The AI's answers, if they are for the conflicts shown.
    private var proposals: [Proposal]? {
        model.proposals[path].flatMap { $0.regions == regions && $0.answers.count == regions.count ? $0.answers : nil }
    }

    /// Fills each undecided region with the AI proposal, where there is one. What was typed or picked
    /// meanwhile stays; the button under the region takes the proposal instead.
    private func applyProposals() {
        for (i, p) in (proposals ?? []).enumerated() where results[i] == nil {
            results[i] = p.resolution
        }
    }

    private func load() async {
        guard let repo = model.repo else { return }
        let p = path
        let result = await Task.detached { Result { try repo.conflictFile(path: p) } }.value
        switch result {
        case let .success(f):
            // Stepped back into this file: start at its last conflict.
            let backwards = steps.entering?.direction ?? 1 < 0
            steps.entering = nil
            current = backwards ? max(f.regions.count - 1, 0) : 0
            file = f
            results = Array(repeating: nil, count: f.regions.count)
            loadError = nil
            applyProposals()
        case let .failure(e):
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
            Text(title).fontWeight(.medium)
            Text(state.conflicted.isEmpty ? String(localized: "All conflicts resolved") : String(localized: "\(state.conflicted.count) files with conflicts"))
                .foregroundStyle(.secondary)
            Spacer()
            if !state.conflicted.isEmpty, model.aiBlocker == nil, let agent = model.preferredAgent {
                let pending = state.conflicted.filter { model.proposals[$0] == nil }
                Button("Resolve All with \(agent.name)", systemImage: "sparkles") { model.propose(pending, with: agent) }
                    .help("Prepare AI proposals for every conflicted file; review each file, then Resolve File")
                    .disabled(pending.isEmpty || !model.proposing.isEmpty)
                if !model.proposing.isEmpty {
                    ProgressView().controlSize(.small)
                    Text("\(model.proposing.count) left").foregroundStyle(.secondary)
                }
            }
            Button("Abort", role: .destructive) { model.perform { try $0.abortOperation() } }
            Button("Continue") { model.perform { try $0.continueOperation() } }
                .buttonStyle(.ottoProminent)
                .disabled(!state.conflicted.isEmpty)
        }
        .controlSize(.small)
        .padding(8)
        .background(.orange.opacity(0.12))
    }

    private var title: LocalizedStringKey {
        switch state.kind {
        case .merge: "Merge in progress"
        case .rebase: "Rebase in progress"
        case .cherryPick: "Cherry-pick in progress"
        case .revert: "Revert in progress"
        }
    }
}

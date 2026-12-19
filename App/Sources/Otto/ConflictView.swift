import AppKit
import OttoCore
import SwiftUI

/// One conflicted file: each region shows ours | theirs and an editable result.
/// Resolve File splices the results in; bytes outside the regions are untouched.
struct ConflictView: View {
    let model: RepoModel
    let path: String

    @State private var regions: [ConflictRegion] = []
    /// One entry per region; nil = not decided yet.
    @State private var results: [String?] = []
    @State private var loadError: String?

    var body: some View {
        VStack(spacing: 0) {
            fileBar
            Divider()
            if let loadError {
                ContentUnavailableView("Can't show conflicts", systemImage: "exclamationmark.triangle", description: Text(loadError))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(regions.indices, id: \.self) { regionCard($0) }
                    }
                    .padding(12)
                }
            }
        }
        .task(id: path) { await load() }
        .onChange(of: model.proposals[path]?.answers) { applyProposals() }
    }

    private var fileBar: some View {
        let ours = regions.first?.oursLabel ?? String(localized: "ours")
        let theirs = regions.first?.theirsLabel ?? String(localized: "theirs")
        return HStack {
            Text("\(regions.count) conflicts").foregroundStyle(.secondary)
            Spacer()
            Button("Take \(ours)") { model.perform { try $0.resolveSide(path: path, side: .ours) } }
                .help("Use our whole version of the file")
            Button("Take \(theirs)") { model.perform { try $0.resolveSide(path: path, side: .theirs) } }
                .help("Use their whole version of the file")
            Button("Open in Editor") {
                model.openInEditor(path)
            }
            aiButton
            Button("Mark Resolved") { model.perform { try $0.markResolved(path: path) } }
                .help("After editing the file yourself: stage it (refused while markers remain)")
            Button("Resolve File") {
                let final = results.map { $0 ?? "" }
                model.perform { try $0.resolveRegions(path: path, resolutions: final) }
            }
            .buttonStyle(.ottoProminent)
            .disabled(results.isEmpty || results.contains(where: { $0 == nil }))
        }
        .controlSize(.small)
        .padding(8)
    }

    private func regionCard(_ i: Int) -> some View {
        let r = regions[i]
        let proposal = proposals.flatMap { $0.indices.contains(i) ? $0[i] : nil }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Conflict \(i + 1)").font(.headline)
                if let proposal { confidenceBadge(proposal) }
            }
            code(r.before, dim: true)
            HStack(alignment: .top, spacing: 8) {
                side(r.oursLabel, r.ours, tint: .blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Result").font(.caption.bold()).foregroundStyle(results[i] == nil ? .orange : .green)
                    TextEditor(text: Binding(get: { results[i] ?? "" }, set: { results[i] = $0 }))
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 80)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(results[i] == nil ? Color.orange : Color.green.opacity(0.6)))
                }
                .frame(maxWidth: .infinity)
                side(r.theirsLabel, r.theirs, tint: .purple)
            }
            if let proposal {
                if let error = proposal.error {
                    Label("AI couldn't resolve this one: \(error)", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                if !proposal.explanation.isEmpty {
                    Label(proposal.explanation, systemImage: "sparkles").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let base = r.base {
                DisclosureGroup("Base (common ancestor)") { code(base, dim: true) }.font(.caption)
            }
            HStack {
                Button("Use \(r.oursLabel)") { results[i] = r.ours }
                Button("Use \(r.theirsLabel)") { results[i] = r.theirs }
                Button("Both, \(r.oursLabel) first") { results[i] = r.ours + r.theirs }
                Button("Both, \(r.theirsLabel) first") { results[i] = r.theirs + r.ours }
                if let resolution = proposal?.resolution {
                    Button("Use AI Proposal") { results[i] = resolution }
                }
            }
            .controlSize(.small)
            code(r.after, dim: true)
        }
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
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

    private func side(_ label: String, _ text: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption.bold()).foregroundStyle(tint)
            code(text, dim: false)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
                .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
        }
    }

    private func code(_ text: String, dim: Bool) -> some View {
        Text(text.isEmpty ? " " : text)
            .font(.system(size: 12, design: .monospaced))
            .foregroundStyle(dim ? .secondary : .primary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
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
        let result = await Task.detached { Result { try repo.conflictRegions(path: p) } }.value
        switch result {
        case let .success(r):
            regions = r
            results = Array(repeating: nil, count: r.count)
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

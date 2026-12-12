import AppKit
import StrandCore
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
    }

    private var fileBar: some View {
        let ours = regions.first?.oursLabel ?? "ours"
        let theirs = regions.first?.theirsLabel ?? "theirs"
        return HStack {
            Text("\(regions.count) conflict\(regions.count == 1 ? "" : "s")").foregroundStyle(.secondary)
            Spacer()
            Button("Take \(ours)") { model.perform { try $0.resolveSide(path: path, side: .ours) } }
                .help("Use our whole version of the file")
            Button("Take \(theirs)") { model.perform { try $0.resolveSide(path: path, side: .theirs) } }
                .help("Use their whole version of the file")
            Button("Open in Editor") {
                if let repo = model.repo { NSWorkspace.shared.open(URL(fileURLWithPath: repo.workdir()).appendingPathComponent(path)) }
            }
            Button("Mark Resolved") { model.perform { try $0.markResolved(path: path) } }
                .help("After editing the file yourself: stage it (refused while markers remain)")
            Button("Resolve File") {
                let final = results.map { $0 ?? "" }
                model.perform { try $0.resolveRegions(path: path, resolutions: final) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(results.isEmpty || results.contains(where: { $0 == nil }))
        }
        .controlSize(.small)
        .padding(8)
    }

    private func regionCard(_ i: Int) -> some View {
        let r = regions[i]
        return VStack(alignment: .leading, spacing: 6) {
            Text("Conflict \(i + 1)").font(.headline)
            code(r.before, dim: true)
            HStack(alignment: .top, spacing: 8) {
                side(r.oursLabel, r.ours, tint: .blue)
                side(r.theirsLabel, r.theirs, tint: .purple)
            }
            if let base = r.base {
                DisclosureGroup("Base (common ancestor)") { code(base, dim: true) }.font(.caption)
            }
            HStack {
                Button("Use \(r.oursLabel)") { results[i] = r.ours }
                Button("Use \(r.theirsLabel)") { results[i] = r.theirs }
                Button("Both, \(r.oursLabel) first") { results[i] = r.ours + r.theirs }
                Button("Both, \(r.theirsLabel) first") { results[i] = r.theirs + r.ours }
            }
            .controlSize(.small)
            Text("Result").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: Binding(get: { results[i] ?? "" }, set: { results[i] = $0 }))
                .font(.system(size: 12, design: .monospaced))
                .frame(minHeight: 60)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(results[i] == nil ? Color.orange : Color.green.opacity(0.6)))
            code(r.after, dim: true)
        }
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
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

    private func load() async {
        guard let repo = model.repo else { return }
        let p = path
        let result = await Task.detached { Result { try repo.conflictRegions(path: p) } }.value
        switch result {
        case let .success(r):
            regions = r
            results = Array(repeating: nil, count: r.count)
            loadError = nil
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
            Text(state.conflicted.isEmpty ? "All conflicts resolved" : "\(state.conflicted.count) file\(state.conflicted.count == 1 ? "" : "s") with conflicts")
                .foregroundStyle(.secondary)
            Spacer()
            Button("Abort", role: .destructive) { model.perform { try $0.abortOperation() } }
            Button("Continue") { model.perform { try $0.continueOperation() } }
                .buttonStyle(.borderedProminent)
                .disabled(!state.conflicted.isEmpty)
        }
        .controlSize(.small)
        .padding(8)
        .background(.orange.opacity(0.12))
    }

    private var title: String {
        switch state.kind {
        case .merge: "Merge in progress"
        case .rebase: "Rebase in progress"
        case .cherryPick: "Cherry-pick in progress"
        case .revert: "Revert in progress"
        }
    }
}

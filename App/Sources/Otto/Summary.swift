import AppKit
import OttoCore
import SwiftUI

/// An agent's account of what changed since a checkpoint.
struct SummarySession {
    let id = UUID()
    let agent: String
    /// The files as the agent saw them.
    let tree: String
    var result: ChangeSummary?
    /// Ends the agent.
    let stop = StopSignal()
}

extension ChangeSummary {
    /// The title, then the points, or the text when there are none.
    var commitMessage: (summary: String, details: String) {
        (title, points.isEmpty ? text : points.map { "- " + $0.text }.joined(separator: "\n"))
    }

    var plainText: String {
        [title, text, points.map { "- \($0.text) (\($0.files.joined(separator: ", ")))" }.joined(separator: "\n")]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

extension RepoModel {
    /// Has the preferred agent tell what changed since the checkpoint shown.
    func summarize(with agent: AgentKind? = nil) {
        guard let repo, case let .checkpoint(id) = history, let tree = comparison?.tree else { return }
        if let running = summaries[id], running.result == nil { return }
        if let why = aiBlocker { alert = why; return }
        guard let agent = agent ?? preferredAgent else { return }
        let (before, session) = (summaries[id], SummarySession(agent: agent.name, tree: tree))
        summaries[id] = session
        // The agent's text, so in the language of the app and not of the repository.
        let language = Bundle.main.preferredLocalizations.first?.hasPrefix("tr") == true ? "Turkish" : "English"
        Task.detached {
            let result = Result { try repo.summarizeCheckpoint(id: id, tree: tree, language: language, agent: agent.ready(), stop: session.stop) }
            await MainActor.run {
                // Stopped, or another repository is open.
                guard self.isOpen(repo), self.summaries[id]?.id == session.id else { return }
                switch result {
                case let .success(summary): self.summaries[id]?.result = summary
                case let .failure(e): (self.summaries[id], self.alert) = (before, e.message)
                }
            }
        }
    }

    func closeSummary(of id: String) { summaries.removeValue(forKey: id)?.stop.stop() }

    /// Opens the first of `files`, or the one after the open one.
    func openNext(of files: [String]) {
        let shown = listedCommitFiles.filter { files.contains($0.path) }
        guard !shown.isEmpty else { return }
        let next = shown.firstIndex { $0 == commitFile }.map { ($0 + 1) % shown.count } ?? 0
        reading = true
        commitFile = shown[next]
    }

    /// Puts the summary in the commit box, whose message it replaces.
    func useAsCommitMessage(_ summary: ChangeSummary) {
        drafts[path] = summary.commitMessage
        suggested += 1
        history = .uncommitted
    }
}

/// Below the checkpoint's name: the summary, or how far it is.
struct SummaryBox: View {
    let model: RepoModel
    let checkpoint: String
    let session: SummarySession
    /// Not when what it is in does.
    let scrolls: Bool

    private var outdated: Bool { model.comparison.map { $0.tree != session.tree } == true }

    var body: some View {
        if let summary = session.result {
            VStack(alignment: .leading, spacing: 8) {
                if outdated {
                    HStack {
                        Label("Files changed after this summary.", systemImage: "clock.arrow.circlepath").font(.callout).foregroundStyle(.secondary)
                        Button("Summarize with AI", systemImage: "arrow.clockwise") { model.summarize() }.labelStyle(.iconOnly)
                            .disabled(model.aiBlocker != nil || model.comparison?.files.isEmpty != false)
                            .help(model.aiBlocker ?? String(localized: "Have an agent tell what changed since this checkpoint"))
                    }
                    .controlSize(.small)
                }
                if scrolls {
                    ViewThatFits(in: .vertical) {
                        content(summary)
                        ScrollView { content(summary) }.scrollIndicatorsFlash(onAppear: true)
                    }
                    .frame(maxHeight: 360)
                } else {
                    content(summary)
                }
                HStack {
                    Menu("Use Summary") {
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(summary.plainText, forType: .string)
                        }
                        Button("Use as Commit Message") { model.useAsCommitMessage(summary) }
                    }
                    .fixedSize()
                    Button("Close Summary", systemImage: "xmark") { model.closeSummary(of: checkpoint) }.labelStyle(.iconOnly).help("Close the summary")
                }
                .controlSize(.small)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .ottoPanel), in: RoundedRectangle(cornerRadius: 8))
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("\(session.agent) is reading the changes…").font(.callout).lineLimit(1)
                Spacer(minLength: 0)
                Button("Stop") { model.closeSummary(of: checkpoint) }.controlSize(.small)
            }
        }
    }

    private func content(_ summary: ChangeSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: summary.title).fontWeight(.semibold)
            if !summary.text.isEmpty { Text(verbatim: summary.text) }
            ForEach(Array(summary.points.enumerated()), id: \.offset) { _, point in
                Button { model.openNext(of: point.files) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: point.text).multilineTextAlignment(.leading)
                        Text(verbatim: point.files.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(point.files.joined(separator: "\n"))
            }
            if !summary.cut.isEmpty {
                Label("\(summary.cut.count) files read only in part", systemImage: "scissors").foregroundStyle(.secondary)
                    .help(summary.cut.joined(separator: "\n"))
            }
            if !summary.withheld.isEmpty {
                Label("\(summary.withheld.count) files not sent", systemImage: "hand.raised").foregroundStyle(.secondary)
                    .help(String(localized: "Kept from AI by .ottoignore or Otto's own list:") + "\n" + summary.withheld.joined(separator: "\n"))
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

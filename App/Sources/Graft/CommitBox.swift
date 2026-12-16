import GraftCore
import SwiftUI

/// Summary, description, Amend and a wide Commit button under the file list. ⌘↩ commits.
struct CommitBox: View {
    let model: RepoModel
    @State private var summary = ""
    @State private var details = ""
    @State private var amend = false
    @State private var generating = false
    @FocusState private var editing: Bool

    private var staged: Int { model.rows.filter(\.staged).count }
    private var hasStaged: Bool { staged > 0 }
    private var message: String {
        let s = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let d = details.trimmingCharacters(in: .whitespacesAndNewlines)
        return d.isEmpty ? s : "\(s)\n\n\(d)"
    }
    private var canCommit: Bool { amend || (hasStaged && !summary.trimmingCharacters(in: .whitespaces).isEmpty) }
    private var title: String {
        if amend { return "Amend Last Commit" }
        let files = staged == 1 ? "1 File" : "\(staged) Files"
        return model.branch.isEmpty ? "Commit \(files)" : "Commit \(files) to \(model.branch)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                TextField("Summary", text: $summary)
                    .focused($editing)
                    .textFieldStyle(.plain)
                    .fontWeight(.medium)
                let left = 72 - summary.count
                Text("\(left)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(left < 0 ? AnyShapeStyle(.red) : AnyShapeStyle(.tertiary))
                    .help("Characters left in a 72-character summary")
                suggestButton
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(field)

            ZStack(alignment: .topLeading) {
                TextEditor(text: $details)
                    .focused($editing)
                    .scrollContentBackground(.hidden)
                    .font(.body)
                if details.isEmpty {
                    Text("Description").foregroundStyle(.tertiary).padding(.leading, 5).allowsHitTesting(false)
                }
            }
            .frame(minHeight: 52, maxHeight: 140)
            .padding(.horizontal, 3)
            .padding(.vertical, 6)
            .background(field)

            Toggle("Amend last commit", isOn: $amend)
                .toggleStyle(.checkbox)
                .help("Replace the last commit; its message is filled in")
                .onChange(of: amend) { _, on in
                    guard let repo = model.repo, let head = try? repo.headMessage() else { return }
                    if on, summary.isEmpty, details.isEmpty { (summary, details) = splitMessage(head) }
                    if !on, message == head.trimmingCharacters(in: .whitespacesAndNewlines) { (summary, details) = ("", "") }
                }

            Button {
                let (msg, isAmend) = (message, amend)
                model.perform({ try $0.commit(message: msg, amend: isAmend) }) {
                    (summary, details, amend) = ("", "", false)
                }
            } label: {
                Text(title).lineLimit(1).frame(maxWidth: .infinity)
            }
            .keyboardShortcut(.return, modifiers: .command)
            .buttonStyle(.graftProminent)
            .controlSize(.large)
            .disabled(!canCommit)
            .help("⌘↩")
        }
        .padding(10)
        .onChange(of: editing) { _, on in if on { model.reading = true } }
        // This view goes away with every look at a commit, and serves every repository in the window.
        .onAppear { restoreDraft() }
        .onDisappear { keepDraft(of: model.path) }
        .onChange(of: model.path) { old, _ in
            keepDraft(of: old)
            restoreDraft()
        }
    }

    private func keepDraft(of repo: String) {
        // While amending, the text is the last commit's, not a draft.
        if !amend { model.drafts[repo] = (summary, details) }
    }

    private func restoreDraft() {
        (summary, details) = model.drafts[model.path] ?? ("", "")
        amend = false
    }

    private var field: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(Color(nsColor: .graftPaper))
            .strokeBorder(Color(nsColor: .separatorColor))
    }

    private var agent: AgentKind? { model.preferredAgent }

    @ViewBuilder private var suggestButton: some View {
        if generating {
            ProgressView().controlSize(.small).help("Writing a commit message…")
        } else {
            Menu {
                ForEach(model.agents, id: \.name) { a in
                    Button("Suggest with \(a.name)") {
                        model.preferredAgentName = a.name
                        suggest(a)
                    }
                }
            } label: {
                Image(systemName: "sparkles")
            } primaryAction: {
                if let agent { suggest(agent) }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .keyboardShortcut("g", modifiers: [.command, .option])
            .help(model.aiBlocker ?? "Suggest a message for the staged changes with \(agent?.name ?? "AI") (⌥⌘G)")
            .disabled(model.aiBlocker != nil || !hasStaged)
        }
    }

    private func suggest(_ agent: AgentKind) {
        guard let repo = model.repo else { return }
        let asked = model.path
        generating = true
        Task.detached {
            let result = Result { try repo.suggestCommitMessage(agent: agent) }
            await MainActor.run {
                generating = false
                switch result {
                case let .success(text) where asked == model.path: (summary, details) = splitMessage(text)
                case let .success(text): model.drafts[asked] = splitMessage(text) // the user moved on to another repository
                case let .failure(error): model.alert = error.message
                }
            }
        }
    }
}

import StrandCore
import SwiftUI

/// Message field + Commit button under the file list. ⌘↩ commits.
struct CommitBox: View {
    let model: RepoModel
    @State private var message = ""
    @State private var amend = false
    @State private var generating = false
    @AppStorage("preferredAgent") private var preferredAgent = "Claude"

    private var hasStaged: Bool { model.rows.contains(where: \.staged) }
    private var canCommit: Bool { amend || (hasStaged && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Commit message", text: $message, axis: .vertical)
                .lineLimit(3...8)
                .textFieldStyle(.roundedBorder)
            HStack {
                Toggle("Amend", isOn: $amend)
                    .toggleStyle(.checkbox)
                    .help("Replace the last commit; its message is filled in")
                    .onChange(of: amend) { _, on in
                        if on, message.isEmpty, let repo = model.repo { message = (try? repo.headMessage()) ?? "" }
                        if !on, let repo = model.repo, message == (try? repo.headMessage()) { message = "" }
                    }
                Spacer()
                suggestButton
                Button(amend ? "Amend" : "Commit") {
                    let (msg, isAmend) = (message, amend)
                    model.perform({ try $0.commit(message: msg, amend: isAmend) }) {
                        message = ""
                        amend = false
                    }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(!canCommit)
            }
        }
        .padding(10)
    }

    private var agent: AgentKind? {
        model.agents.first { $0.name == preferredAgent } ?? model.agents.first
    }

    @ViewBuilder private var suggestButton: some View {
        if generating {
            ProgressView().controlSize(.small).help("Writing a commit message…")
        } else {
            Menu {
                ForEach(model.agents, id: \.name) { a in
                    Button("Suggest with \(a.name)") {
                        preferredAgent = a.name
                        suggest(a)
                    }
                }
            } label: {
                Label("Suggest", systemImage: "sparkles")
            } primaryAction: {
                if let agent { suggest(agent) }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .keyboardShortcut("g", modifiers: [.command, .option])
            .help(agent.map { "Suggest a message for the staged changes with \($0.name) (⌥⌘G)" }
                ?? "Install Claude Code or the Codex CLI to get message suggestions")
            .disabled(agent == nil || !hasStaged)
        }
    }

    private func suggest(_ agent: AgentKind) {
        guard let repo = model.repo else { return }
        generating = true
        Task.detached {
            let result = Result { try repo.suggestCommitMessage(agent: agent) }
            await MainActor.run {
                generating = false
                switch result {
                case let .success(text): message = text
                case let .failure(error): model.alert = error.message
                }
            }
        }
    }
}

import OttoCore
import SwiftUI

/// A hook of the repository that stopped a commit, and what an agent says about it.
struct HookFailure: Identifiable {
    let id = UUID()
    /// Such as "pre-commit".
    let hook: String
    let output: String
    /// Who was asked to explain it, while it reads and afterwards.
    var agent: String?
    var explanation: HookExplanation?
    /// Why there is no explanation.
    var problem: String?
    /// Ends the agent.
    var stop = StopSignal()

    /// `text` with what stands between backticks set as code. No other Markdown: a link in there would be the agent's.
    static func withCode(_ text: String) -> AttributedString {
        let parts = text.components(separatedBy: "`")
        guard parts.count % 2 == 1 else { return AttributedString(text) } // one without its pair
        return parts.enumerated().reduce(into: AttributedString()) { all, part in
            var piece = AttributedString(part.element)
            if part.offset % 2 == 1 { piece.inlinePresentationIntent = .code }
            all += piece
        }
    }

    /// For the user's own agent, which can change the files. In English, as the output is.
    var prompt: String {
        var parts = ["The \(hook) hook of this repository stopped my commit. Fix what it found, without skipping the hook or turning a check off."]
        if let explanation {
            let steps = explanation.steps.map { step in
                "- " + [step.text, step.place.map { "(\($0))" }, step.command.map { "`\($0)`" }].compactMap { $0 }.joined(separator: " ")
            }
            parts.append("What is probably wrong: " + ([explanation.text] + steps).joined(separator: "\n"))
        }
        parts.append("The hook's output:\n\n" + output.components(separatedBy: "\n").map { "    " + $0 }.joined(separator: "\n"))
        return parts.joined(separator: "\n\n")
    }
}

extension HookStep {
    /// "src/a.ts:12"
    var place: String? { path.map { path in line.map { "\(path):\($0)" } ?? path } }
}

extension RepoModel {
    /// Has the preferred agent explain why the hook stopped the commit.
    func explainHook() {
        guard let repo, var failure = hookFailure, failure.agent == nil || failure.problem != nil else { return }
        if let why = aiBlocker { hookFailure?.problem = why; return }
        guard let agent = preferredAgent else { return }
        (failure.agent, failure.problem, failure.stop) = (agent.name, nil, StopSignal())
        hookFailure = failure
        let asked = failure
        // The agent's text, so in the language of the app and not of the repository.
        let language = Bundle.main.preferredLocalizations.first?.hasPrefix("tr") == true ? "Turkish" : "English"
        Task.detached {
            let result = Result { try repo.explainHook(hook: asked.hook, output: asked.output, language: language, agent: agent.ready(), stop: asked.stop) }
            await MainActor.run {
                // Stopped, or closed.
                guard self.hookFailure?.id == asked.id, !asked.stop.stopped() else { return }
                switch result {
                case let .success(explanation): self.hookFailure?.explanation = explanation
                case let .failure(e): self.hookFailure?.problem = e.message
                }
            }
        }
    }

    func stopExplaining() {
        hookFailure?.stop.stop()
        hookFailure?.agent = nil
    }
}

/// Says which hook stopped the commit and what it said, and has an agent explain it.
struct HookSheet: View {
    let model: RepoModel
    let failure: HookFailure
    @Environment(\.dismiss) private var dismiss
    @State private var height: CGFloat = 0
    @State private var copiedOutput = false
    @State private var copiedPrompt = false

    /// The sheet closes with the failure it was opened for still on it, so what is new comes from the model.
    private var now: HookFailure { model.hookFailure ?? failure }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("The \(failure.hook) hook stopped the commit").font(.headline)
                Text("Nothing was committed. Your changes and your message are still there.").foregroundStyle(.secondary)
            }
            explanation
            output
            HStack(spacing: 8) {
                CopyButton(title: "Copy Output", copied: "Copied", done: $copiedOutput) { failure.output }
                CopyButton(title: "Copy as Prompt", copied: "Copied", done: $copiedPrompt) { now.prompt }
                    .help("Copy what happened as a task for your own agent")
                Spacer(minLength: 8)
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 600)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var explanation: some View {
        if let explanation = now.explanation {
            ScrollView {
                content(explanation).onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(height, 300)) // as tall as its text, up to that
            .background(Color(nsColor: .ottoPanel), in: RoundedRectangle(cornerRadius: 8))
        } else if let agent = now.agent, now.problem == nil {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("\(agent) is reading the output…").lineLimit(1)
                Spacer(minLength: 0)
                Button("Stop") { model.stopExplaining() }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if let problem = now.problem {
                    Label(problem, systemImage: "exclamationmark.triangle").textSelection(.enabled).lineLimit(6)
                }
                HStack(spacing: 10) {
                    Button(now.problem == nil ? "Explain with AI" : "Try Again", systemImage: "sparkles") { model.explainHook() }
                        .buttonStyle(.ottoProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.aiBlocker != nil)
                    Text(model.aiBlocker ?? String(localized: "Sends the output and the staged changes of the files it names."))
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func content(_ explanation: HookExplanation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(HookFailure.withCode(explanation.text)).textSelection(.enabled)
            ForEach(Array(explanation.steps.enumerated()), id: \.offset) { n, step in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: "\(n + 1).").monospacedDigit().foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(HookFailure.withCode(step.text)).textSelection(.enabled)
                        if let path = step.path, let place = step.place {
                            Button { model.openInEditor(path) } label: {
                                Label { Text(verbatim: place).lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: "doc.text") }
                            }
                            .buttonStyle(.link)
                            .help("Open in Editor")
                        }
                        if let command = step.command { CommandRow(command: command) }
                    }
                }
            }
            if !explanation.withheld.isEmpty {
                Label("\(explanation.withheld.count) files not sent", systemImage: "hand.raised").font(.callout).foregroundStyle(.secondary)
                    .help(String(localized: "Kept from AI by .ottoignore or Otto's own list:") + "\n" + explanation.withheld.joined(separator: "\n"))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var output: some View {
        ScrollView([.vertical, .horizontal]) {
            Text(verbatim: failure.output)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .fixedSize()
                .padding(10)
        }
        .defaultScrollAnchor(.topLeading)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: min(220, CGFloat(failure.output.components(separatedBy: "\n").count) * 16 + 20))
        .background(Color(nsColor: .ottoPaper), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)) }
        .accessibilityLabel("Output of the hook")
    }
}

/// A command to copy. Otto doesn't run what an agent came up with.
private struct CommandRow: View {
    let command: String
    @State private var copied = false

    var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: command).font(.callout.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            CopyButton(title: "Copy", copied: "Copied", iconOnly: true, done: $copied) { command }.help("Copy")
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
    }
}

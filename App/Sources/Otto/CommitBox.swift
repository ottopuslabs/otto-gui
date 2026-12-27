import OttoCore
import SwiftUI

/// Summary, description, Amend and a wide Commit button under the file list. ⌘↩ commits.
struct CommitBox: View {
    let model: RepoModel
    @State private var summary = ""
    @State private var details = ""
    @State private var amend = false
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
        if amend { return String(localized: "Amend Last Commit") }
        return model.branch.isEmpty ? String(localized: "Commit \(staged) Files") : String(localized: "Commit \(staged) Files to \(model.branch)")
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
                    Text("Description").foregroundStyle(.secondary).padding(.leading, 5).allowsHitTesting(false)
                }
            }
            .frame(minHeight: 52, maxHeight: 140)
            .padding(.horizontal, 3)
            .padding(.vertical, 6)
            .background(field)

            HStack {
                Toggle("Amend last commit", isOn: $amend)
                    .toggleStyle(.checkbox)
                    .help("Replace the last commit; its message is filled in")
                    .onChange(of: amend) { _, on in
                        guard let repo = model.repo, let head = try? repo.headMessage() else { return }
                        if on, summary.isEmpty, details.isEmpty { (summary, details) = splitMessage(head) }
                        if !on, message == head.trimmingCharacters(in: .whitespacesAndNewlines) { (summary, details) = ("", "") }
                    }
                Spacer(minLength: 8)
                Button("Split into Commits…") { model.splitting = true }
                    .buttonStyle(.borderless)
                    .disabled(!model.canSplit)
                    .help(model.aiBlocker ?? String(localized: "Have an agent sort all uncommitted changes into several commits, for you to confirm"))
            }

            Button {
                let (msg, isAmend) = (message, amend)
                model.perform({ try $0.commit(message: msg, amend: isAmend) }) {
                    (summary, details, amend) = ("", "", false)
                }
            } label: {
                // A long branch name is left out rather than cut; the toolbar and the tooltip have it.
                ViewThatFits(in: .horizontal) {
                    Text(title)
                    Text(amend ? title : String(localized: "Commit \(staged) Files"))
                }
                .lineLimit(1).frame(maxWidth: .infinity)
            }
            .keyboardShortcut(.return, modifiers: .command)
            .buttonStyle(.ottoProminent)
            .controlSize(.large)
            .disabled(!canCommit)
            .help(Text(verbatim: "\(title) ⌘↩"))
        }
        .padding(10)
        .onChange(of: editing) { _, on in if on { model.reading = true } }
        // This view goes away with every look at a commit, and serves every repository in the window.
        .onAppear { restoreDraft() }
        .onDisappear { keepDraft(of: model.path) }
        // The draft lives in the model so an answer from an agent survives this view being recreated:
        // typing goes there at once, and what arrives there (a suggestion) is shown.
        .onChange(of: summary) { _, _ in keepDraft(of: model.path) }
        .onChange(of: details) { _, _ in keepDraft(of: model.path) }
        .onChange(of: model.suggested) { _, _ in adoptDraft() }
        .onChange(of: model.path) { old, _ in
            keepDraft(of: old)
            restoreDraft()
        }
    }

    private func keepDraft(of repo: String) {
        // While amending, the text is the last commit's, not a draft.
        if !amend { model.drafts[repo] = (summary, details) }
    }

    private func adoptDraft() {
        guard !amend, let d = model.drafts[model.path], (d.summary, d.details) != (summary, details) else { return }
        (summary, details) = d
    }

    private func restoreDraft() {
        (summary, details) = model.drafts[model.path] ?? ("", "")
        amend = false
    }

    private var field: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(Color(nsColor: .ottoPaper))
            .strokeBorder(Color(nsColor: .separatorColor))
    }

    @ViewBuilder private var suggestButton: some View {
        if model.writing[model.path] != nil {
            HStack(spacing: 4) {
                ProgressView().controlSize(.small).help("Writing a commit message…")
                Button("Stop", systemImage: "stop.circle") { model.stopWriting() }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Stop writing the message")
            }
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
                suggest(nil)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(model.aiBlocker ?? String(localized: "Suggest a message for the staged changes with \(model.preferredAgent?.name ?? "AI") (⌥⌘G)"))
            // Not on the Menu: a shortcut there doesn't reach its primary action.
            .background { Button("") { suggest(nil) }.keyboardShortcut("g", modifiers: [.command, .option]).hidden() }
        }
    }

    /// Never silent: nothing staged or AI unavailable is said in an alert.
    private func suggest(_ agent: AgentKind?) {
        if !hasStaged { model.alert = String(localized: "Stage some changes first, then ask for a message.") } else { model.suggestMessage(with: agent) }
    }
}

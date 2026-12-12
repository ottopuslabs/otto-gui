import StrandCore
import SwiftUI

/// Message field + Commit button under the file list. ⌘↩ commits.
struct CommitBox: View {
    let model: RepoModel
    @State private var message = ""
    @State private var amend = false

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
}

import OttoCore
import SwiftUI

/// Commits to cherry-pick, some of them written by somebody else.
struct ForeignPick {
    let ids: [String]
    let commits: [ForeignCommit]
}

/// Asked before other people's commits are picked: who is the author afterwards, and what the message says.
/// Always opens on git's own behaviour, so nobody takes over a commit because of an earlier choice.
struct CherryPickSheet: View {
    let model: RepoModel
    let pick: ForeignPick
    @Environment(\.dismiss) private var dismiss
    @State private var takeOver = false
    @State private var credit = true
    @State private var noteSource = false

    var body: some View {
        Form {
            Section("Written by someone else") {
                if pick.commits.count > 3 {
                    ScrollView { commits }.frame(height: 130)
                } else {
                    commits
                }
            }
            Section {
                Picker("Author", selection: $takeOver) {
                    Text("Keep the original author").tag(false)
                    Text("Make me the author").tag(true)
                }
                .pickerStyle(.radioGroup)
                if takeOver {
                    Toggle(isOn: $credit) {
                        Text("Credit the original author")
                        Text("Adds a Co-authored-by line to the message")
                    }
                }
                Toggle(isOn: $noteSource) {
                    Text("Note the original commit")
                    Text("Adds “(cherry picked from commit …)” to the message")
                }
            } footer: {
                if !takeOver {
                    Text("You are recorded as the committer.").foregroundStyle(.secondary)
                } else if pick.ids.count > pick.commits.count {
                    Text("Your own commits in the selection keep their author and date.").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Cherry-pick") {
                    let (ids, options) = (pick.ids, PickOptions(takeOver: takeOver, credit: takeOver && credit, noteSource: noteSource))
                    model.perform { try $0.cherryPickWith(ids: ids, options: options) }
                    dismiss()
                }
            }
        }
    }

    private var commits: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(pick.commits, id: \.id) { c in
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.summary).lineLimit(1)
                    Text("\(c.author) <\(c.email)>").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

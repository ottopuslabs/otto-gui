import GraftCore
import SwiftUI

/// Sidebar sections for local and remote branches.
struct BranchList: View {
    let model: RepoModel
    /// Asks the parent to show the New Branch sheet starting at the given ref (nil = HEAD).
    let newBranch: (String?) -> Void
    @AppStorage("showRemotes") private var showRemotes = false

    var body: some View {
        Section {
            ForEach(model.branches.filter { !$0.remote }, id: \.name) { row($0) }
        } header: {
            HStack {
                Text("Branches")
                Spacer()
                Button("New Branch", systemImage: "plus") { newBranch(nil) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("New Branch… (⇧⌘N)")
            }
        }
        let remotes = model.branches.filter(\.remote)
        if !remotes.isEmpty {
            Section("Remotes", isExpanded: $showRemotes) {
                ForEach(remotes, id: \.name) { row($0) }
            }
        }
    }

    private func row(_ b: BranchRow) -> some View {
        HStack {
            Label(b.name, systemImage: b.isHead ? "checkmark.circle.fill" : (b.remote ? "cloud" : "arrow.triangle.branch"))
                .fontWeight(b.isHead ? .semibold : .regular)
            Spacer()
            if b.gone {
                Text("gone").font(.caption).foregroundStyle(.secondary).help("The upstream branch was deleted")
            } else if b.ahead + b.behind > 0 {
                Text([b.ahead > 0 ? "↑\(b.ahead)" : nil, b.behind > 0 ? "↓\(b.behind)" : nil].compactMap { $0 }.joined(separator: " "))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .help("Commits ahead of / behind \(b.upstream ?? "upstream")")
            }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture(count: 2).onEnded { checkout(b) })
        .simultaneousGesture(TapGesture().onEnded { model.reveal(b.id) }) // show its tip in the history
        .contextMenu {
            Button("Checkout") { checkout(b) }.disabled(b.isHead)
            Button("New Branch from \(b.name)…") { newBranch(b.name) }
            if !b.isHead {
                Divider()
                Button("Merge \(b.name) into Current Branch") { model.perform { try $0.merge(branch: b.name) } }
                Button("Rebase Current Branch onto \(b.name)") { model.perform { try $0.rebase(onto: b.name) } }
            }
            if !b.remote {
                Divider()
                Button("Delete", role: .destructive) { model.perform { try $0.deleteBranch(name: b.name, force: false) } }
                    .disabled(b.isHead)
                Button("Force Delete (unmerged)", role: .destructive) { model.perform { try $0.deleteBranch(name: b.name, force: true) } }
                    .disabled(b.isHead)
            }
        }
    }

    private func checkout(_ b: BranchRow) {
        guard !b.isHead else { return }
        model.perform { try $0.checkout(name: b.name, remote: b.remote) }
    }
}

/// Name + "switch to it" for a new branch.
struct NewBranchSheet: View {
    let start: String?
    let create: (String, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var checkout = true

    var body: some View {
        Form {
            TextField("Name", text: $name, prompt: Text("feature/my-change"))
            Toggle("Switch to the new branch", isOn: $checkout)
            Text("Starts at \(start ?? "HEAD")").foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .frame(width: 380)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Create") {
                    create(name.trimmingCharacters(in: .whitespaces), checkout)
                    dismiss()
                }
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }
}

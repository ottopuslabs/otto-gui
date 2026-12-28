import AppKit
import OttoCore
import SwiftUI

/// What to write release notes about: a tag by its full name, or HEAD for the checked-out branch.
struct NotesRequest: Identifiable {
    static let head = "HEAD"
    let id = UUID()
    var to = head
}

extension RepoModel {
    /// Asks before the sheet opens whether there is an agent: a menu item that does nothing says nothing.
    func writeNotes(for tag: TagRow? = nil) {
        if let why = aiBlocker { alert = why } else { writingNotes = NotesRequest(to: tag.map { ViewedRef($0).ref } ?? NotesRequest.head) }
    }
}

/// Drafts release notes from the commits between two versions. The draft is the user's to edit, copy, or
/// put into CHANGELOG.md, where it is a change like any other.
struct ReleaseNotesSheet: View {
    let model: RepoModel
    let request: NotesRequest
    @Environment(\.dismiss) private var dismiss
    @State private var to = ""
    /// Empty: from the first commit on.
    @State private var from = ""
    @State private var notes: ReleaseNotes?
    @State private var text = ""
    @State private var problem: String?
    @State private var stop = StopSignal()
    @State private var asking = false
    @State private var working = false
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            range.padding(.horizontal, 20).padding(.vertical, 12)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            if notes != nil, let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .textSelection(.enabled).lineLimit(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.top, 12)
            }
            buttons.padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(minWidth: 760, idealWidth: 920, minHeight: 480, idealHeight: 640)
        .interactiveDismissDisabled(working || notes != nil)
        .task {
            guard to.isEmpty else { return }
            to = request.to
        }
        .task(id: to) { await findStart() }
        .onDisappear { stop.stop() }
    }

    private var range: some View {
        HStack(spacing: 12) {
            Picker("Since", selection: $from) {
                Text("The Beginning").tag("")
                Divider()
                ForEach(model.tags, id: \.name) { Text(verbatim: $0.name).tag(ViewedRef($0).ref) }
            }
            Picker("Up to", selection: $to) {
                Text(verbatim: model.branch).tag(NotesRequest.head)
                Divider()
                ForEach(model.tags, id: \.name) { Text(verbatim: $0.name).tag(ViewedRef($0).ref) }
            }
            Spacer(minLength: 0)
            Button(notes == nil ? "Write Draft" : "Write Again") { ask() }.fixedSize()
                .help("Have an agent sort the commits between the two into notes; this draft is replaced")
        }
        .lineLimit(1)
        .disabled(asking || working)
    }

    @ViewBuilder private var content: some View {
        if let notes {
            HStack(spacing: 0) {
                TextEditor(text: $text)
                    .font(Font(DiffMetrics.textFont))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(Color(nsColor: .ottoPaper))
                    .accessibilityLabel("Release notes")
                    .disabled(working)
                Divider()
                sources(notes).frame(width: 300)
            }
        } else if asking {
            VStack(spacing: 12) {
                ProgressView("\(model.preferredAgent?.name ?? "AI") is reading the commits…")
                Button("Stop") { stop.stop(); asking = false }
            }
        } else if let problem {
            ContentUnavailableView("No draft", systemImage: "exclamationmark.triangle", description: Text(verbatim: problem))
        } else {
            ContentUnavailableView("Draft Release Notes", systemImage: "doc.text",
                                   description: Text("An agent reads the messages of the commits between the two and writes what users will notice. No file contents are sent, except the latest section of CHANGELOG.md as an example of its style."))
        }
    }

    /// Which commits each note is about, and those that are in none: so that nothing goes missing unseen.
    private func sources(_ notes: ReleaseNotes) -> some View {
        List {
            if !notes.leftOut.isEmpty {
                Section("Not in the notes") { ForEach(notes.leftOut, id: \.id) { row($0) } }
            }
            if notes.unread > 0 {
                Text("The oldest \(Int(notes.unread)) commits didn't fit and were not read.").foregroundStyle(.secondary)
            }
            ForEach(Array(notes.notes.enumerated()), id: \.offset) { _, note in
                Section { ForEach(note.commits, id: \.id) { row($0) } } header: { Text(verbatim: note.text).lineLimit(2).help(Text(verbatim: note.text)) }
            }
        }
        .scrollContentBackground(.hidden)
    }

    private func row(_ commit: NoteCommit) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: String(commit.id.prefix(7))).font(.caption.monospaced()).foregroundStyle(.secondary)
            Text(verbatim: commit.subject).lineLimit(2)
        }
        .help(Text(verbatim: commit.subject))
        .contextMenu { Button("Copy Commit ID") { Self.copy(commit.id) } }
    }

    private var buttons: some View {
        HStack {
            if working { ProgressView().controlSize(.small) }
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
            Button(copied ? "Copied" : "Copy") { Self.copy(text); copied = true }.disabled(notes == nil)
                .onChange(of: text) { copied = false }
            Button("Insert into CHANGELOG.md") { insert() }
                .buttonStyle(.ottoProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(notes?.hasChangelog != true || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || working)
                .help(notes?.hasChangelog == false ? String(localized: "There is no CHANGELOG.md in this repository") : "⌘↩")
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// The release before the chosen one is where its notes usually start.
    private func findStart() async {
        guard let repo = model.repo, !to.isEmpty else { return }
        let to = to
        let before = await Task.detached { (try? repo.previousRelease(to: to)) ?? nil }.value
        if !Task.isCancelled { from = before ?? "" }
    }

    private func ask() {
        guard let repo = model.repo, !asking else { return }
        if let why = model.aiBlocker { problem = why; return }
        guard let agent = model.preferredAgent else { return }
        let (stop, from, to) = (StopSignal(), from, to)
        (self.stop, asking, notes, problem) = (stop, true, nil, nil)
        Task.detached {
            let result = Result { try repo.draftReleaseNotes(from: from.isEmpty ? nil : from, to: to, agent: agent.ready(), stop: stop) }
            await MainActor.run {
                guard !stop.stopped() else { return }
                asking = false
                switch result {
                case let .success(new): (notes, text, copied) = (new, new.markdown, false)
                case let .failure(e): problem = e.message
                }
            }
        }
    }

    private func insert() {
        guard let repo = model.repo, !working else { return }
        let markdown = text
        (working, problem) = (true, nil)
        Task.detached {
            let result = Result { try repo.insertReleaseNotes(markdown: markdown) }
            let label = repo.undoLabel()
            await MainActor.run {
                working = false
                switch result {
                case .success:
                    if model.repo === repo {
                        model.wrote(undo: label)
                        model.announce(label)
                        model.history = .uncommitted // where the change is
                    }
                    dismiss()
                case let .failure(e): problem = e.message
                }
                model.refresh()
            }
        }
    }
}

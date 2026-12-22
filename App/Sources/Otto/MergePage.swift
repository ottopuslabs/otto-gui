import OttoCore
import SwiftUI

/// Resolving conflicts, with the window to itself: the conflicted files at the side, the open one as a
/// code editor. The history, sidebar and commit box are out of the way until Back or Esc.
struct MergePage: View {
    let model: RepoModel
    /// The file shown: `model.merging`.
    let path: String
    @State private var steps = DiffSteps()
    /// Conflicts per file that was not opened yet.
    @State private var counts: [String: Int] = [:]

    var body: some View {
        HStack(spacing: 10) {
            files.frame(width: 230).glassPanel()
            Group {
                if model.unresolved.contains(path) {
                    ConflictView(model: model, path: path, steps: steps).id(path)
                } else {
                    resolved
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .paperSheet()
        }
        .task(id: model.unresolved) { await count() }
        .background {
            let f7 = KeyEquivalent(Character(UnicodeScalar(NSF7FunctionKey)!))
            Button("") { step(1) }.keyboardShortcut(f7, modifiers: []).hidden()
            Button("") { step(-1) }.keyboardShortcut(f7, modifiers: .shift).hidden()
            Button("") { step(1) }.keyboardShortcut(.downArrow, modifiers: [.command, .option]).hidden()
            Button("") { step(-1) }.keyboardShortcut(.upArrow, modifiers: [.command, .option]).hidden()
        }
    }

    private var files: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Conflicts").foregroundStyle(.secondary)
                Spacer()
                Text(verbatim: "\(model.mergeFiles.count - model.unresolved.count) / \(model.mergeFiles.count)")
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            .font(.callout.weight(.medium))
            .padding(.horizontal, 12)
            .frame(height: 34)
            Divider()
            ScrollView {
                LazyVStack(spacing: 2) { ForEach(model.mergeFiles, id: \.self, content: row) }.padding(6)
            }
            ResolveAllButton(model: model).controlSize(.small).padding(10)
        }
    }

    private func row(_ file: String) -> some View {
        let url = URL(fileURLWithPath: file)
        let folder = url.deletingLastPathComponent().relativePath
        let done = !model.unresolved.contains(file)
        let left = model.merges[file]?.state.left ?? counts[file]
        return Button { model.merging = file } label: {
            HStack(spacing: 8) {
                Image(systemName: done ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(done ? Color.green : Color(nsColor: NSColor.Fill.yellow))
                    .frame(width: 16)
                Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                if folder != "." { Text(folder).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head) }
                Spacer(minLength: 0)
                if model.proposing.contains(file) {
                    ProgressView().controlSize(.mini)
                } else if !done, let left {
                    Text("\(left)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(file == path ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(file)
        .accessibilityValue(done ? Text("Resolved") : Text("\(left ?? 0) conflicts left"))
        .accessibilityAddTraits(file == path ? .isSelected : [])
    }

    /// What is shown for a file that is done; after the last one, how to finish.
    private var resolved: some View {
        let finished = model.unresolved.isEmpty
        return ContentUnavailableView {
            Label(finished ? String(localized: "All conflicts resolved") : String(localized: "\(URL(fileURLWithPath: path).lastPathComponent) is resolved"),
                  systemImage: "checkmark.circle")
        } description: {
            Text("⌥⌘Z brings the last resolved file back.")
        } actions: {
            if !finished {
                Button("Next Conflict") { model.merging = model.unresolved.first }.buttonStyle(.ottoProminent).controlSize(.large)
            } else if model.operation != nil {
                Button("Continue") { model.continueMerge() }.buttonStyle(.ottoProminent).controlSize(.large)
            } else { // a stash was applied: there is nothing to continue
                Button("Done") { model.merging = nil }.buttonStyle(.ottoProminent).controlSize(.large)
            }
        }
    }

    /// The next conflict in this file, else the first of the next file.
    private func step(_ direction: Int) {
        if steps.go(direction) { return }
        let files = model.mergeFiles.filter { model.unresolved.contains($0) || $0 == path }
        guard let i = files.firstIndex(of: path), files.indices.contains(i + direction) else { NSSound.beep(); return }
        steps.entering = (files[i + direction], direction)
        model.merging = files[i + direction]
    }

    private func count() async {
        guard let repo = model.repo else { return }
        let files = model.unresolved
        counts = await Task.detached {
            Dictionary(uniqueKeysWithValues: files.compactMap { file in (try? repo.conflictRegions(path: file)).map { (file, $0.count) } })
        }.value
    }
}

/// The toolbar while the page is shown: the way back, what is in progress, and how to end it.
struct MergeControls: ToolbarContent {
    let model: RepoModel
    let fullScreen: Bool

    var body: some ToolbarContent {
        if fullScreen { ToolbarItem(placement: .navigation) { ExitFullScreenButton() } }
        ToolbarItem(placement: .navigation) {
            Button("Back", systemImage: "chevron.left") { withAnimation(.snappy) { model.merging = nil } }
                .keyboardShortcut(.cancelAction)
                .help("Back (Esc); results you have begun are kept")
        }
        ToolbarItem(placement: .principal) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.merge").foregroundStyle(.orange)
                Text(model.operation?.title ?? "Conflicts").fontWeight(.semibold)
                Text(model.unresolved.isEmpty ? String(localized: "All conflicts resolved") : String(localized: "\(model.unresolved.count) files with conflicts"))
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .padding(.horizontal, 10)
        }
        ToolbarItem(placement: .primaryAction) {
            Button("Undo", systemImage: "arrow.uturn.backward") { model.perform { _ = try $0.undo() } }
                .keyboardShortcut("z", modifiers: [.command, .option])
                .help(model.undoLabel.map { String(localized: "Undo \($0) (⌥⌘Z)") } ?? String(localized: "Nothing to undo"))
                .disabled(model.undoLabel == nil)
        }
        if model.operation != nil {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Abort", role: .destructive) { model.perform { try $0.abortOperation() } }
                Button("Continue") { model.continueMerge() }
                    .fontWeight(model.unresolved.isEmpty ? .semibold : .regular)
                    .disabled(!model.unresolved.isEmpty)
            }
        }
    }
}

/// In the window's normal layout, in place of a conflicted file's diff.
struct ConflictedFile: View {
    let model: RepoModel
    let path: String

    var body: some View {
        ContentUnavailableView {
            Label("\(URL(fileURLWithPath: path).lastPathComponent) has conflicts", systemImage: "arrow.triangle.merge")
        } actions: {
            Button("Resolve Conflicts") { withAnimation(.snappy) { model.merging = path } }.buttonStyle(.ottoProminent).controlSize(.large)
        }
    }
}

/// Asks the agent for proposals for every conflicted file that has none yet.
struct ResolveAllButton: View {
    let model: RepoModel

    var body: some View {
        if !model.unresolved.isEmpty, model.aiBlocker == nil, let agent = model.preferredAgent {
            let pending = model.unresolved.filter { model.proposals[$0] == nil }
            HStack {
                Button("Resolve All with \(agent.name)", systemImage: "sparkles") { model.propose(pending, with: agent) }
                    .help("Prepare AI proposals for every conflicted file; review each file, then Resolve File")
                    .disabled(pending.isEmpty || !model.proposing.isEmpty)
                if !model.proposing.isEmpty {
                    ProgressView().controlSize(.small)
                    Text("\(model.proposing.count) left").foregroundStyle(.secondary)
                }
            }
        }
    }
}

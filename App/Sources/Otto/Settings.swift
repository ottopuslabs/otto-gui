import AppKit
import OttoCore
import SwiftUI

/// ⌘, — app-wide preferences. Per-repository ones live in the Repository menu (stored in the repo's git config).
struct SettingsView: View {
    @AppStorage("preferredAgent") private var preferredAgent = "Claude"
    @AppStorage(ReviewLanguage.key) private var reviewLanguage = ReviewLanguage.commits
    @AppStorage("maintenance") private var maintenance = true
    @AppStorage("autoHistory") private var autoHistory = true
    @AppStorage("windowLayout") private var layout = WindowLayout.stacked
    @AppStorage("diffLayout") private var diffLayout = "auto"
    @AppStorage(Editor.key) private var editor = ""
    @AppStorage(Updater.autoKey) private var autoUpdate = true
    @State private var found: [AgentKind]?

    var body: some View {
        TabView {
            Form {
                Section("AI agent") {
                    let provider = AgentProvider.named(preferredAgent)
                    Picker("Use", selection: $preferredAgent) {
                        providers("Installed on this Mac", .cli)
                        providers("Models on this Mac", .mac)
                        providers("With an API key", .service)
                        providers("By its address", .other)
                    }
                    AgentSettings(provider: provider).id(provider.name)
                    ReviewLanguagePicker(language: $reviewLanguage)
                    LabeledContent("Installed") {
                        if let found {
                            Text(found.isEmpty ? String(localized: "none found") : found.map(\.name).joined(separator: ", "))
                                .foregroundStyle(found.isEmpty ? .orange : .secondary)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                    Text(provider.note)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Editor") {
                    EditorPicker(title: "Open files in", fallback: String(localized: "Automatic (by file type)"), app: $editor)
                    Text("A repository can use another one: click your name at the bottom of the sidebar.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Layout") {
                    Picker("History", selection: $layout) {
                        Text("Above files and diff").tag(WindowLayout.stacked)
                        Text("Beside files and diff").tag(WindowLayout.columns)
                    }
                    .pickerStyle(.radioGroup)
                    Picker("Diff", selection: $diffLayout) {
                        Text("Automatic (split when there is room)").tag("auto")
                        Text("Unified").tag("unified")
                        Text("Split").tag("split")
                    }
                    Toggle("Shrink the history while reading a diff", isOn: $autoHistory)
                        .disabled(layout == .columns) // it keeps its own column there
                    Text("Picking a file or typing a commit message gives the code the room; clicking the history brings it back.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Updates") {
                    Toggle("Check for updates automatically", isOn: $autoUpdate)
                    Text("Once a day Otto asks ottogui.app for the latest release, or GitHub when the site can't be reached. Only Otto's version is sent. Otto ▸ Check for Updates… works either way.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Performance") {
                    Toggle("Keep large histories fast", isOn: $maintenance)
                    Text("Writes git's commit-graph in the background when it is missing or a day old.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .frame(width: 480, height: 680)
            .tabItem { Label("General", systemImage: "gearshape") }

            Form {
                Section("What is sent") {
                    Text("Commit messages: the staged diff and recent commit subjects.\nHooks that stop a commit: what the hook said, the names of the staged files, the staged changes of those it names, and the commit message if the hook checks that.\nConflicts: the conflict regions, 20 lines around each, and the subjects of the commits on both sides.\nReviews: the changes you have reviewed, with 15 lines around each, and the repository's AGENTS.md and CLAUDE.md.\nSplitting into commits: all uncommitted changes and recent commit subjects.\nTidying up commits: their messages and changes, and the subjects before them.\nRebuilding a test pool: names of branches, dates and commit subjects, no file contents.\nRelease notes: commit messages and the latest section of CHANGELOG.md.\nQuestions about the history: messages, authors, dates and file names of commits, no file contents.\nGit in plain words: what you typed, names of branches, tags and stashes, how many files have changes, and commit messages; when a commit needs a message, its changes too.\nSummaries and pull request texts: the changes they are about, commit messages and the pull request template. Suggestions leave your Mac only when you post them to a pull request.")
                    Text("Installed agents run in an empty folder. Claude Code, OpenCode, GitHub Copilot and Grok get no tools that read files, so they can't see anything else. Codex can't change files, but its read-only sandbox may still read them. A server only gets the request itself.")
                        .foregroundStyle(.secondary)
                }
                Section("What is never sent") {
                    // Verbatim: a localized string reads `*` as Markdown emphasis. Mirrors DENY in core/src/ai.rs.
                    Text(verbatim: ".env*  *.pem  *.key  *.p12  id_rsa*  id_ed25519*  secrets/  .npmrc  .netrc")
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                    Text("And every pattern in a repository's .ottoignore.")
                    Text("Turn AI off for a repository: Repository ▸ Allow AI in This Repository.")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .frame(width: 480, height: 440)
            .tabItem { Label("Privacy", systemImage: "hand.raised") }
        }
        .task { found = await Task.detached { availableAgents() }.value }
    }

    private func providers(_ title: LocalizedStringKey, _ place: AgentProvider.Place) -> some View {
        Section(title) {
            ForEach(AgentProvider.all.filter { $0.place == place }) { Text(verbatim: $0.title).tag($0.name) }
        }
    }
}

extension FocusedValues {
    /// The repository of the key window, for menu commands.
    @Entry var repoModel: RepoModel?
}

/// Repository menu: settings that belong to the repository of the front window.
struct RepositoryCommands: Commands {
    @FocusedValue(\.repoModel) private var model

    var body: some Commands {
        CommandMenu("Repository") {
            Button("Add Repository…") { model?.picking = true }
            Divider()
            Button("Tell Otto What to Do…") { model?.tellOtto() }
                .keyboardShortcut("k")
                .disabled(model?.canTellOtto != true)
            Button("Review with AI") { model?.review() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(model?.canReview != true)
            Button("Split into Commits…") { model?.splitting = true }
                .disabled(model?.canSplit != true)
            Button("Show Changes on This Branch") { model?.showBranchChanges() }
                .disabled(model?.repo == nil)
            Button("Open Pull Request…") { model?.openingPullRequest = true }
                .disabled(model?.repo == nil || model?.operation != nil)
            Button("Draft Release Notes…") { model?.writeNotes() }
                .disabled(model?.repo == nil)
            Button("Releases & Environments") { model?.showingPlaces = true }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(model?.repo == nil)
            Divider()
            Toggle("Allow AI in This Repository", isOn: Binding(
                get: { model?.aiEnabled ?? false },
                set: { on in model?.perform { try $0.setAiEnabled(enabled: on) } }
            ))
            .disabled(model?.repo == nil)
            Button("Edit .ottoignore…") { model?.editOttoignore() }
            .disabled(model?.repo == nil)
        }
        CommandGroup(after: .sidebar) {
            // A section brings its own separators.
            Section("History") {
                ForEach(LogScope.choices, id: \.key) { choice in
                    Toggle(choice.scope.title, isOn: model?.scopeItem(choice.scope) ?? .constant(false))
                        .keyboardShortcut(choice.key, modifiers: [.command, .option])
                        .disabled(model?.repo == nil)
                }
            }
            // Merged branches as one line each.
            Button("Collapse Linear Branches") { model?.setFolds(all: true) }
                .disabled(model?.repo == nil || model?.foldAll == true && model?.foldToggled.isEmpty == true)
            Button("Expand All") { model?.setFolds(all: false) }
                .disabled(model?.repo == nil || model?.foldAll == false && model?.foldToggled.isEmpty == true)
        }
    }
}

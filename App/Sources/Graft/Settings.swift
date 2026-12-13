import AppKit
import GraftCore
import SwiftUI

/// ⌘, — app-wide preferences. Per-repository ones live in the Repository menu (stored in the repo's git config).
struct SettingsView: View {
    @AppStorage("preferredAgent") private var preferredAgent = "Claude"
    @AppStorage("maintenance") private var maintenance = true
    @State private var found: [AgentKind]?

    var body: some View {
        TabView {
            Form {
                Section("AI agent") {
                    Picker("Use", selection: $preferredAgent) {
                        Text("Claude Code").tag("Claude")
                        Text("Codex").tag("Codex")
                    }
                    LabeledContent("Installed") {
                        if let found {
                            Text(found.isEmpty ? "none found" : found.map(\.name).joined(separator: ", "))
                                .foregroundStyle(found.isEmpty ? .orange : .secondary)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                    Text("Graft runs the CLI you already use, signed in with your own account. No API key is needed and no token is read.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Performance") {
                    Toggle("Keep large histories fast", isOn: $maintenance)
                    Text("Writes git's commit-graph in the background when it is missing or a day old.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("General", systemImage: "gearshape") }

            Form {
                Section("What is sent") {
                    Text("Commit messages: the staged diff and recent commit subjects.\nConflicts: the conflict regions, 20 lines around each, and the subjects of the commits on both sides.")
                    Text("Requests run without tools, in an empty folder, so the agent can't read anything else.")
                        .foregroundStyle(.secondary)
                }
                Section("What is never sent") {
                    Text(".env*, *.pem, *.key, *.p12, id_rsa*, id_ed25519*, secrets/**, .npmrc, .netrc, and every pattern in a repository's .graftignore.")
                    Text("Turn AI off for a repository: Repository ▸ Allow AI in This Repository.")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Privacy", systemImage: "hand.raised") }
        }
        .frame(width: 480, height: 360)
        .task { found = await Task.detached { availableAgents() }.value }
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
            Button("Open Repository…") { model?.picking = true }
            Divider()
            Toggle("Allow AI in This Repository", isOn: Binding(
                get: { model?.aiEnabled ?? false },
                set: { on in model?.perform { try $0.setAiEnabled(enabled: on) } }
            ))
            .disabled(model?.repo == nil)
            Button("Edit .graftignore…") {
                guard let repo = model?.repo else { return }
                let url = URL(fileURLWithPath: repo.workdir()).appendingPathComponent(".graftignore")
                if !FileManager.default.fileExists(atPath: url.path) {
                    try? "# Files Graft never sends to AI, one pattern per line (like .gitignore).\n".write(to: url, atomically: true, encoding: .utf8)
                }
                NSWorkspace.shared.open(url)
            }
            .disabled(model?.repo == nil)
        }
    }
}

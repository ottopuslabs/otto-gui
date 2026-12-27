import OttoCore
import SwiftUI

/// Everything AI can be used through. What each one allows is written down in docs/AI_PROVIDERS.md.
struct AgentProvider: Identifiable {
    enum Place { case cli, mac, service, other }
    enum Key { case none, optional, required }

    /// Also the name its settings and its key are saved under, so it must not change.
    let name: String
    var title: String
    let place: Place
    var key = Key.optional
    var keyHint = ""
    /// Where a server is, unless the user says otherwise.
    var address = ""

    var id: String { name }

    static let all = [
        AgentProvider(name: "Claude", title: "Claude Code", place: .cli, keyHint: "sk-…"),
        AgentProvider(name: "Codex", title: "Codex", place: .cli, keyHint: "sk-…"),
        // It keeps the keys of everything it is connected to itself.
        AgentProvider(name: "OpenCode", title: "OpenCode", place: .cli, key: .none),
        AgentProvider(name: "Copilot", title: "GitHub Copilot", place: .cli, keyHint: "github_pat_…"),
        AgentProvider(name: "Grok", title: "Grok", place: .cli, keyHint: "xai-…"),
        AgentProvider(name: "Ollama", title: "Ollama", place: .mac, key: .none, address: "http://localhost:11434"),
        AgentProvider(name: "LM Studio", title: "LM Studio", place: .mac, address: "http://localhost:1234/v1"),
        AgentProvider(name: "Gemini", title: "Gemini", place: .service, key: .required, address: "https://generativelanguage.googleapis.com/v1beta/openai"),
        AgentProvider(name: "Hugging Face", title: "Hugging Face", place: .service, key: .required, keyHint: "hf_…", address: "https://router.huggingface.co/v1"),
        AgentProvider(name: "OpenRouter", title: "OpenRouter", place: .service, key: .required, keyHint: "sk-or-…", address: "https://openrouter.ai/api/v1"),
        AgentProvider(name: "Server", title: String(localized: "Another server"), place: .other),
    ]

    /// The one with this name; Claude for a name that isn't known.
    static func named(_ name: String) -> AgentProvider { all.first { $0.name == name } ?? all[0] }

    static func addressKey(_ name: String) -> String { "agentAddress.\(name)" }

    /// The user can say where it is.
    var isMovable: Bool { place == .mac || place == .other }

    func address(in store: UserDefaults) -> String {
        let own = isMovable ? store.string(forKey: Self.addressKey(name)) ?? "" : ""
        return own.isEmpty ? address : own
    }

    func agent(store: UserDefaults = .standard) -> AgentKind {
        let setup = AgentSetup(model: "", effort: "", apiKey: "")
        switch name {
        case "Codex": return .codex(setup: setup)
        case "OpenCode": return .openCode(setup: setup)
        case "Copilot": return .copilot(setup: setup)
        case "Grok": return .grok(setup: setup)
        case _ where place != .cli:
            return .server(server: ModelServer(name: name, address: address(in: store), ollama: name == "Ollama"), setup: setup)
        default: return .claude(setup: setup)
        }
    }

    /// Whether a request would use a key.
    func usesKey(in store: UserDefaults) -> Bool {
        switch key {
        case .none: false
        case .optional: store.bool(forKey: AgentChoice.usesKeyKey(name))
        case .required: true
        }
    }

    /// A server is there to be used once it has an address and a model: unlike a CLI, it has no default of its own.
    func isSetUp(in store: UserDefaults) -> Bool {
        place != .cli && !address(in: store).isEmpty && !AgentChoice(agent: name, store: store).model.isEmpty
    }

    /// Shown under its settings.
    var note: LocalizedStringKey {
        switch (place, name) {
        case (.cli, "OpenCode"): "Otto runs the OpenCode you already use, with every provider and local model you connected to it. Default leaves the choice to OpenCode."
        case (.cli, "Copilot"): "Otto runs the Copilot CLI you already use. Default leaves the choice to the CLI. When it is signed in, no key is needed; otherwise enter a GitHub token with the Copilot Requests permission, which is kept in the Keychain. Requests count toward your Copilot plan."
        case (.cli, _): "Otto runs the CLI you already use. Default leaves the choice to the CLI. Higher reasoning takes longer. No API key is needed when the CLI is signed in; one you enter is kept in the Keychain and given only to that CLI."
        case (.mac, "Ollama"): "Models you downloaded with Ollama, from Hugging Face too. They run on your Mac, except Ollama's cloud models. A large change needs a lot of memory."
        case (.mac, _): "Start its local server first. Models you downloaded in LM Studio, from Hugging Face too, run on your Mac. Give the model a context of 32,000 or more for reviews."
        case (.service, "Gemini"): "Requests go straight to Google with your API key, which is kept in the Keychain. Google doesn't let other apps use the sign-in of a Google account."
        case (.service, _): "Requests go straight to this service with your API key, which is kept in the Keychain. No CLI is needed."
        case (.other, _): "Any server with an OpenAI-compatible API, such as llama.cpp, vLLM, MLX or your company's own. A key is sent as it is, so use one only over https or on your own network."
        }
    }
}

/// The servers that are set up, for the menus of every window.
@MainActor @Observable final class AgentServers {
    static let shared = AgentServers()
    private(set) var agents: [AgentKind] = []
    @ObservationIgnored private let store: UserDefaults

    init(store: UserDefaults = .standard) {
        self.store = store
        refresh()
    }

    /// Call it when their settings changed.
    func refresh() { agents = AgentProvider.all.filter { $0.isSetUp(in: store) }.map { $0.agent(store: store) } }
}

/// Where a server is.
struct AgentAddress: View {
    let provider: AgentProvider
    @AppStorage private var saved: String
    @State private var typed: String

    init(provider: AgentProvider) {
        self.provider = provider
        _saved = AppStorage(wrappedValue: "", AgentProvider.addressKey(provider.name))
        _typed = State(initialValue: provider.address(in: .standard))
    }

    var body: some View {
        HStack {
            TextField("Address", text: $typed, prompt: Text(verbatim: provider.address.isEmpty ? "http://localhost:8080/v1" : provider.address))
                .autocorrectionDisabled().onSubmit(use)
            Button("Connect", action: use).disabled(trimmed == provider.address(in: .standard))
        }
    }

    private var trimmed: String { typed.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func use() {
        saved = trimmed == provider.address ? "" : trimmed
        typed = provider.address(in: .standard)
        AgentServers.shared.refresh()
    }
}

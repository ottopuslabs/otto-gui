import OttoCore
import Security
import SwiftUI

/// What the user chose for one agent. Empty: the CLI decides, as it does in the terminal.
struct AgentChoice {
    let agent: String
    var store = UserDefaults.standard

    static func modelKey(_ agent: String) -> String { "agentModel.\(agent)" }
    static func effortKey(_ agent: String) -> String { "agentEffort.\(agent)" }
    static func usesKeyKey(_ agent: String) -> String { "agentUsesKey.\(agent)" }

    var model: String { store.string(forKey: Self.modelKey(agent)) ?? "" }
    var effort: String { store.string(forKey: Self.effortKey(agent)) ?? "" }
    var usesKey: Bool { store.bool(forKey: Self.usesKeyKey(agent)) }

    /// The levels to offer with `model`. For the CLI's own choice, or a model that isn't listed, those every model has.
    static func efforts(for model: String, in models: [AgentModel]) -> [String] {
        if let known = models.first(where: { $0.id == model }) { return known.efforts }
        guard let first = models.first else { return ["low", "medium", "high"] }
        return first.efforts.filter { level in models.allSatisfy { $0.efforts.contains(level) } }
    }

    static func name(ofEffort level: String) -> String {
        switch level {
        case "low": String(localized: "Low")
        case "medium": String(localized: "Medium")
        case "high": String(localized: "High")
        case "xhigh": String(localized: "Very High")
        case "max": String(localized: "Maximum")
        default: level
        }
    }
}

extension AgentKind {
    /// The agent as the user set it up, for a request about to start. Call it off the main thread:
    /// macOS may ask whether Otto can read the key, and waits for the answer.
    func ready(store: UserDefaults = .standard, key: (String) throws -> String? = AgentKey.read) throws -> AgentKind {
        if case .custom = self { return self }
        let choice = AgentChoice(agent: name, store: store)
        var setup = AgentSetup(model: choice.model, effort: choice.effort, apiKey: "")
        if AgentProvider.named(name).usesKey(in: store) {
            // Never the signed-in account instead: that is another bill.
            guard let saved = try key(name) else { throw AgentKey.Problem.missing(name) }
            setup.apiKey = saved
        }
        switch self {
        case .claude: return .claude(setup: setup)
        case .codex: return .codex(setup: setup)
        case .openCode: return .openCode(setup: setup)
        case .copilot: return .copilot(setup: setup)
        case .grok: return .grok(setup: setup)
        case let .server(server, _): return .server(server: server, setup: setup)
        case .custom: return self
        }
    }
}

/// API keys, in the user's Keychain.
enum AgentKey {
    enum Problem: LocalizedError {
        case missing(String), keychain(OSStatus)

        var errorDescription: String? {
            switch self {
            case let .missing(agent):
                AgentProvider.named(agent).key == .required
                    ? String(localized: "No API key is saved for \(agent). Add it in Settings.")
                    : String(localized: "No API key is saved for \(agent). Add it in Settings, or choose the CLI's sign-in there.")
            case let .keychain(status): String(localized: "The Keychain didn't give access to the API key: \(SecCopyErrorMessageString(status, nil) as String? ?? String(status))")
            }
        }
    }

    private static func item(_ agent: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: (Bundle.main.bundleIdentifier ?? "Otto") + ".api-key",
         kSecAttrAccount: agent]
    }

    static func read(_ agent: String) throws -> String? {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(item(agent).merging([kSecReturnData: true]) { $1 } as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = found as? Data else { throw Problem.keychain(status) }
        return String(data: data, encoding: .utf8)
    }

    /// Without reading it, so macOS has nothing to ask.
    static func exists(_ agent: String) -> Bool { SecItemCopyMatching(item(agent) as CFDictionary, nil) == errSecSuccess }

    static func save(_ key: String, for agent: String) throws {
        try remove(agent)
        let new: [CFString: Any] = [kSecValueData: Data(key.utf8), kSecAttrLabel: "Otto: \(agent) API key"]
        let status = SecItemAdd(item(agent).merging(new) { $1 } as CFDictionary, nil)
        guard status == errSecSuccess else { throw Problem.keychain(status) }
    }

    static func remove(_ agent: String) throws {
        let status = SecItemDelete(item(agent) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Problem.keychain(status) }
    }
}

/// The models each agent offers. The CLIs are asked once, since that takes a moment. A server is asked
/// whenever its settings are shown: it can be started, stopped or given another model meanwhile.
@MainActor @Observable final class AgentModels {
    static let shared = AgentModels()
    private(set) var lists: [String: [AgentModel]] = [:]
    /// Why a server didn't say.
    private(set) var problems: [String: String] = [:]
    @ObservationIgnored private var asked: Set<String> = []

    func load(_ agent: AgentKind) async {
        if case .server = agent {
            let answer = await Task.detached { Result { try agentModels(agent: agent.ready()) } }.value
            guard !Task.isCancelled else { return } // asked again, with another address or key
            switch answer {
            case let .success(list): (lists[agent.name], problems[agent.name]) = (list, nil)
            case let .failure(error): (lists[agent.name], problems[agent.name]) = ([], error.message)
            }
            return
        }
        guard asked.insert(agent.name).inserted else { return }
        let list = await Task.detached { (try? agentModels(agent: agent)) ?? [] }.value
        lists[agent.name] = list
        if list.isEmpty { asked.remove(agent.name) } // may be installed by the next time
    }
}

/// Model and reasoning of one agent. Give it the agent as its id.
struct AgentPickers: View {
    let agent: AgentKind
    /// The name of a model that isn't listed is being typed.
    @State private var other = false
    @State private var typed = ""
    @AppStorage private var model: String
    @AppStorage private var effort: String

    init(agent: AgentKind) {
        self.agent = agent
        _model = AppStorage(wrappedValue: "", AgentChoice.modelKey(agent.name))
        _effort = AppStorage(wrappedValue: "", AgentChoice.effortKey(agent.name))
    }

    private static let otherTag = "\u{0}other"
    private var models: [AgentModel] { AgentModels.shared.lists[agent.name] ?? [] }

    /// A server has no default.
    private var mustChoose: Bool { if case .server = agent { true } else { false } }

    var body: some View {
        Picker("Model", selection: chosenModel) {
            Text(mustChoose ? "Choose…" : "Default").tag("")
            ForEach(models, id: \.id) { Text(verbatim: $0.name).tag($0.id) }
            if !model.isEmpty, !models.contains(where: { $0.id == model }) { Text(verbatim: model).tag(model) }
            Divider()
            Text("Other…").tag(Self.otherTag)
        }
        if other {
            HStack {
                TextField("Model name", text: $typed).textFieldStyle(.roundedBorder).onSubmit(useTyped).autocorrectionDisabled()
                Button("Use", action: useTyped).disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        let levels = AgentChoice.efforts(for: model, in: models)
        Picker("Reasoning", selection: $effort) {
            Text("Default").tag("")
            ForEach(levels, id: \.self) { Text(verbatim: AgentChoice.name(ofEffort: $0)).tag($0) }
            // Chosen before the list was read.
            if !effort.isEmpty, !levels.contains(effort) { Text(verbatim: AgentChoice.name(ofEffort: effort)).tag(effort) }
        }
    }

    private var chosenModel: Binding<String> {
        Binding {
            other ? Self.otherTag : model
        } set: { new in
            if new == Self.otherTag { other = true } else { choose(new) }
        }
    }

    private func choose(_ new: String) {
        (model, other) = (new, false)
        if !AgentChoice.efforts(for: new, in: models).contains(effort) { effort = "" }
        AgentServers.shared.refresh()
    }

    private func useTyped() {
        let name = typed.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        choose(name)
        typed = ""
    }
}

/// Settings of one agent: model, reasoning and what it connects with. Give it the agent as its id.
struct AgentSettings: View {
    let provider: AgentProvider
    @AppStorage private var choseKey: Bool
    @AppStorage private var ownAddress: String
    @State private var typedKey = ""
    @State private var saved: Bool
    @State private var problem: String?

    init(provider: AgentProvider) {
        self.provider = provider
        _choseKey = AppStorage(wrappedValue: false, AgentChoice.usesKeyKey(provider.name))
        _ownAddress = AppStorage(wrappedValue: "", AgentProvider.addressKey(provider.name))
        _saved = State(initialValue: AgentKey.exists(provider.name))
    }

    private var agent: AgentKind { provider.agent() }
    private var usesKey: Bool { provider.key == .required || provider.key == .optional && choseKey }
    /// Asking a server without the address or the key it needs would only bring an error.
    private var canAsk: Bool { provider.place == .cli || !provider.address(in: .standard).isEmpty && (!usesKey || saved) }

    var body: some View {
        if provider.isMovable { AgentAddress(provider: provider) }
        AgentPickers(agent: agent)
            .task(id: [ownAddress, String(usesKey), String(saved)]) { if canAsk { await AgentModels.shared.load(agent) } }
        if canAsk, let problem = AgentModels.shared.problems[provider.name] {
            Text(problem).font(.caption).foregroundStyle(.orange)
        }
        if provider.key == .optional {
            Picker("Connect with", selection: $choseKey) {
                Text(provider.place == .cli ? "The CLI's sign-in" : "No key").tag(false)
                Text("API key").tag(true)
            }
        }
        if usesKey {
            if saved {
                LabeledContent("API key") {
                    HStack {
                        Text("In the Keychain").foregroundStyle(.secondary).fixedSize()
                        Button("Remove", action: removeKey)
                    }
                }
            } else {
                HStack {
                    SecureField("API key", text: $typedKey, prompt: Text(verbatim: provider.keyHint)).textFieldStyle(.roundedBorder).onSubmit(saveKey)
                    Button("Save", action: saveKey).disabled(typedKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        if let problem { Text(problem).font(.caption).foregroundStyle(.orange) }
    }

    private func saveKey() {
        let key = typedKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        attempt {
            try checkApiKey(agent: agent, key: key)
            try AgentKey.save(key, for: agent.name)
            typedKey = ""
        }
    }

    private func removeKey() { attempt { try AgentKey.remove(agent.name) } }

    private func attempt(_ change: () throws -> Void) {
        do { try change(); problem = nil } catch { problem = error.message }
        saved = AgentKey.exists(agent.name)
    }
}

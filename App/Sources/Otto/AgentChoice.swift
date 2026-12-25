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
    static func named(_ name: String) -> AgentKind {
        let setup = AgentSetup(model: "", effort: "", apiKey: "")
        return name == "Codex" ? .codex(setup: setup) : .claude(setup: setup)
    }

    /// The agent as the user set it up, for a request about to start. Call it off the main thread:
    /// macOS may ask whether Otto can read the key, and waits for the answer.
    func ready(store: UserDefaults = .standard, key: (String) throws -> String? = AgentKey.read) throws -> AgentKind {
        let choice = AgentChoice(agent: name, store: store)
        var setup = AgentSetup(model: choice.model, effort: choice.effort, apiKey: "")
        switch self {
        case .custom: return self
        case .claude, .codex:
            if choice.usesKey {
                // Never the signed-in account instead: that is another bill.
                guard let saved = try key(name) else { throw AgentKey.Problem.missing(name) }
                setup.apiKey = saved
            }
        }
        if case .codex = self { return .codex(setup: setup) }
        return .claude(setup: setup)
    }
}

/// API keys, in the user's Keychain.
enum AgentKey {
    enum Problem: LocalizedError {
        case missing(String), keychain(OSStatus)

        var errorDescription: String? {
            switch self {
            case let .missing(agent): String(localized: "No API key is saved for \(agent). Add it in Settings, or choose the CLI's sign-in there.")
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

/// The models each agent offers, looked up once: Codex takes a moment to list them.
@MainActor @Observable final class AgentModels {
    static let shared = AgentModels()
    private(set) var lists: [String: [AgentModel]] = [:]
    @ObservationIgnored private var asked: Set<String> = []

    func load(_ agent: AgentKind) async {
        guard asked.insert(agent.name).inserted else { return }
        let list = await Task.detached { agentModels(agent: agent) }.value
        lists[agent.name] = list
        if list.isEmpty { asked.remove(agent.name) } // may be installed by the next time
    }
}

/// Model and reasoning of one agent, in Settings and in the review menu. Give it the agent as its id.
struct AgentPickers: View {
    let agent: AgentKind
    /// Names a model that isn't listed; nil where there is no room for a text field.
    var other: Binding<Bool>?
    @AppStorage private var model: String
    @AppStorage private var effort: String

    init(agent: AgentKind, other: Binding<Bool>? = nil) {
        (self.agent, self.other) = (agent, other)
        _model = AppStorage(wrappedValue: "", AgentChoice.modelKey(agent.name))
        _effort = AppStorage(wrappedValue: "", AgentChoice.effortKey(agent.name))
    }

    private static let otherTag = "\u{0}other"
    private var models: [AgentModel] { AgentModels.shared.lists[agent.name] ?? [] }

    var body: some View {
        Picker("Model", selection: chosenModel) {
            Text("Default").tag("")
            ForEach(models, id: \.id) { Text(verbatim: $0.name).tag($0.id) }
            if !model.isEmpty, !models.contains(where: { $0.id == model }) { Text(verbatim: model).tag(model) }
            if other != nil {
                Divider()
                Text("Other…").tag(Self.otherTag)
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
            other?.wrappedValue == true ? Self.otherTag : model
        } set: { new in
            other?.wrappedValue = new == Self.otherTag
            guard new != Self.otherTag else { return }
            model = new
            if !AgentChoice.efforts(for: new, in: models).contains(effort) { effort = "" }
        }
    }
}

/// Settings of one agent: model, reasoning and what it connects with. Give it the agent as its id.
struct AgentSettings: View {
    let agent: AgentKind
    @AppStorage private var model: String
    @AppStorage private var usesKey: Bool
    @State private var other = false
    @State private var typedModel = ""
    @State private var typedKey = ""
    @State private var saved: Bool
    @State private var problem: String?

    init(agent: AgentKind) {
        self.agent = agent
        _model = AppStorage(wrappedValue: "", AgentChoice.modelKey(agent.name))
        _usesKey = AppStorage(wrappedValue: false, AgentChoice.usesKeyKey(agent.name))
        _saved = State(initialValue: AgentKey.exists(agent.name))
    }

    var body: some View {
        AgentPickers(agent: agent, other: $other)
            .task { await AgentModels.shared.load(agent) }
        if other {
            HStack {
                TextField("Model name", text: $typedModel).textFieldStyle(.roundedBorder).onSubmit(useModel).autocorrectionDisabled()
                Button("Use", action: useModel).disabled(typedModel.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        Picker("Connect with", selection: $usesKey) {
            Text("The CLI's sign-in").tag(false)
            Text("API key").tag(true)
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
                    SecureField("API key", text: $typedKey, prompt: Text(verbatim: "sk-…")).textFieldStyle(.roundedBorder).onSubmit(saveKey)
                    Button("Save", action: saveKey).disabled(typedKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        if let problem { Text(problem).font(.caption).foregroundStyle(.orange) }
    }

    private func useModel() {
        let name = typedModel.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        (model, other, typedModel) = (name, false, "")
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

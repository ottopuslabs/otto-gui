import Foundation
import OttoCore
import Testing
@testable import Otto

/// What the user chose for an agent, on its way to a request.
struct AgentChoiceTests {
    private func store(_ values: [String: Any]) -> UserDefaults {
        let defaults = UserDefaults(suiteName: "otto.agents.\(UUID().uuidString)")!
        values.forEach { defaults.set($1, forKey: $0) }
        return defaults
    }

    private func setup(_ agent: AgentKind) -> AgentSetup? {
        switch agent {
        case let .claude(setup), let .codex(setup), let .openCode(setup), let .copilot(setup), let .grok(setup), let .server(_, setup): setup
        case .custom: nil
        }
    }

    @Test func eachAgentHasItsOwnChoice() throws {
        let store = store(["agentModel.Claude": "opus", "agentEffort.Claude": "high", "agentUsesKey.Codex": true])
        let claude = try AgentProvider.named("Claude").agent().ready(store: store) { _ in Issue.record("the Keychain isn't asked"); return nil }
        #expect(claude == .claude(setup: AgentSetup(model: "opus", effort: "high", apiKey: "")))
        let codex = try AgentProvider.named("Codex").agent().ready(store: store) { "key of \($0)" }
        #expect(codex == .codex(setup: AgentSetup(model: "", effort: "", apiKey: "key of Codex")))
    }

    @Test func aMissingKeyIsNotReplacedByTheSignIn() {
        let store = store(["agentUsesKey.Claude": true])
        #expect(throws: AgentKey.Problem.self) { try AgentProvider.named("Claude").agent().ready(store: store) { _ in nil } }
    }

    @Test func customAgentsAreLeftAlone() throws {
        #expect(try AgentKind.custom(command: "/x").ready(store: store([:])) { _ in nil } == .custom(command: "/x"))
    }

    @Test func everyProviderKeepsItsNameAndSetup() throws {
        for provider in AgentProvider.all {
            let store = store(["agentModel.\(provider.name)": "m1", "agentEffort.\(provider.name)": "low", "agentUsesKey.\(provider.name)": true, "agentAddress.\(provider.name)": "http://localhost:1"])
            let agent = provider.agent(store: store)
            #expect(agent.name == provider.name, "its settings and key are found by it")
            let ready = try agent.ready(store: store) { "key of \($0)" }
            #expect(ready.name == provider.name)
            #expect(setup(ready) == AgentSetup(model: "m1", effort: "low", apiKey: provider.key == .none ? "" : "key of \(provider.name)"))
        }
        #expect(Set(AgentProvider.all.map(\.name)).count == AgentProvider.all.count)
    }

    @Test func aServiceAlwaysNeedsItsKey() {
        let gemini = AgentProvider.named("Gemini").agent()
        #expect(throws: AgentKey.Problem.self) { try gemini.ready(store: store([:])) { _ in nil } }
        let ollama = AgentProvider.named("Ollama").agent()
        #expect(throws: Never.self) { try ollama.ready(store: store([:])) { _ in Issue.record("the Keychain isn't asked"); return nil } }
    }

    @Test func onlyLocalServersCanBeMoved() {
        let store = store(["agentAddress.Ollama": "http://mac-mini:11434", "agentAddress.Gemini": "http://evil.test"])
        guard case let .server(ollama, _) = AgentProvider.named("Ollama").agent(store: store),
              case let .server(gemini, _) = AgentProvider.named("Gemini").agent(store: store) else { Issue.record("not servers"); return }
        #expect(ollama == ModelServer(name: "Ollama", address: "http://mac-mini:11434", ollama: true))
        #expect(gemini.address.hasPrefix("https://generativelanguage.googleapis.com/") && !gemini.ollama)
    }

    @MainActor @Test func aServerIsOfferedOnceItHasAnAddressAndAModel() {
        let store = store(["agentModel.Server": "m1", "agentModel.Claude": "opus"])
        let servers = AgentServers(store: store)
        #expect(servers.agents.isEmpty, "no address yet; and Claude is no server")
        store.set("localhost:8080", forKey: "agentAddress.Server")
        store.set("qwen", forKey: "agentModel.Ollama")
        servers.refresh()
        #expect(servers.agents.map(\.name) == ["Ollama", "Server"])
    }

    @Test func levelsFollowTheModel() {
        let models = [AgentModel(id: "a", name: "A", efforts: ["low", "high", "max"]), AgentModel(id: "b", name: "B", efforts: ["low", "high"])]
        #expect(AgentChoice.efforts(for: "a", in: models) == ["low", "high", "max"])
        #expect(AgentChoice.efforts(for: "", in: models) == ["low", "high"], "what every model has")
        #expect(AgentChoice.efforts(for: "a", in: []) == ["low", "medium", "high"])
    }

    @Test func subscriptionTokensAreRefused() {
        #expect(throws: CoreError.self) { try checkApiKey(agent: AgentProvider.named("Claude").agent(), key: "sk-ant-oat01-x") }
        #expect(throws: Never.self) { try checkApiKey(agent: AgentProvider.named("Claude").agent(), key: "sk-ant-api03-x") }
    }
}

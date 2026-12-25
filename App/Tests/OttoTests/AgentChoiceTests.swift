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
        case let .claude(setup), let .codex(setup): setup
        case .custom: nil
        }
    }

    @Test func eachAgentHasItsOwnChoice() throws {
        let store = store(["agentModel.Claude": "opus", "agentEffort.Claude": "high", "agentUsesKey.Codex": true])
        let claude = try AgentKind.named("Claude").ready(store: store) { _ in Issue.record("the Keychain isn't asked"); return nil }
        #expect(claude == .claude(setup: AgentSetup(model: "opus", effort: "high", apiKey: "")))
        let codex = try AgentKind.named("Codex").ready(store: store) { "key of \($0)" }
        #expect(codex == .codex(setup: AgentSetup(model: "", effort: "", apiKey: "key of Codex")))
    }

    @Test func aMissingKeyIsNotReplacedByTheSignIn() {
        let store = store(["agentUsesKey.Claude": true])
        #expect(throws: AgentKey.Problem.self) { try AgentKind.named("Claude").ready(store: store) { _ in nil } }
    }

    @Test func customAgentsAreLeftAlone() throws {
        #expect(try AgentKind.custom(command: "/x").ready(store: store([:])) { _ in nil } == .custom(command: "/x"))
    }

    @Test func levelsFollowTheModel() {
        let models = [AgentModel(id: "a", name: "A", efforts: ["low", "high", "max"]), AgentModel(id: "b", name: "B", efforts: ["low", "high"])]
        #expect(AgentChoice.efforts(for: "a", in: models) == ["low", "high", "max"])
        #expect(AgentChoice.efforts(for: "", in: models) == ["low", "high"], "what every model has")
        #expect(AgentChoice.efforts(for: "a", in: []) == ["low", "medium", "high"])
    }

    @Test func subscriptionTokensAreRefused() {
        #expect(throws: CoreError.self) { try checkApiKey(agent: .named("Claude"), key: "sk-ant-oat01-x") }
        #expect(throws: Never.self) { try checkApiKey(agent: .named("Claude"), key: "sk-ant-api03-x") }
    }
}

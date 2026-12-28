import OttoCore
import SwiftUI

/// A question about the history that an agent was asked, and its answer.
struct HistoryQuestion {
    let id = UUID()
    let agent: String
    /// The branch whose history it reads.
    let place: String
    var result: HistoryAnswer?
    /// Ends the agent.
    let stop = StopSignal()
}

extension RepoModel {
    /// What the search field asks instead of searching for it: the text after a question mark. Nil for a search.
    var question: String? { Self.question(in: query) }

    nonisolated static func question(in query: String) -> String? {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasPrefix("?") ? text.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    /// Why each commit shown answers the question, by its id.
    var reasons: [String: String] {
        guard results != nil, let hits = asked?.result?.hits else { return [:] }
        return Dictionary(hits.map { ($0.row.id, $0.reason) }) { a, _ in a }
    }

    /// Has `agent` (the preferred one if nil) answer the question in the search field. The commits it names
    /// take the place of the history, like a search's.
    func ask(with agent: AgentKind? = nil) {
        guard let repo, let question, !question.isEmpty else { return }
        if let why = aiBlocker { alert = why; return }
        guard let agent = agent ?? preferredAgent else { return }
        endQuestion()
        let (session, scope) = (HistoryQuestion(agent: agent.name, place: searchedName), searchScope)
        let today = Date().formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        asked = session
        Task.detached {
            let result = Result { try repo.askHistory(question: question, scope: scope, today: today, agent: agent.ready(), stop: session.stop) }
            await MainActor.run {
                // Stopped, another question, or another repository is open.
                guard self.isOpen(repo), self.asked?.id == session.id else { return }
                switch result {
                case let .success(answer):
                    self.asked?.result = answer
                    self.results = answer.hits.map(\.row)
                case let .failure(e): (self.asked, self.alert) = (nil, e.message)
                }
            }
        }
    }

    /// Drops the answer, and ends the agent if it is still at it.
    func endQuestion() {
        guard let old = asked else { return }
        old.stop.stop()
        (asked, results) = (nil, nil)
    }

    /// Asks what was searched for.
    func askInstead() {
        query = "? " + query.trimmingCharacters(in: .whitespaces)
        ask()
    }
}

/// Above the history while the search field has a question: how to ask it, how far the agent is, its answer.
struct QuestionStrip: View {
    /// Of the answer, about: it has one to three lines.
    static let answerHeight: CGFloat = 44
    let model: RepoModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if model.asked != nil, model.asked?.result == nil {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "sparkles").foregroundStyle(.secondary)
                }
                Text(title).lineLimit(1).truncationMode(.middle).help(title).layoutPriority(1)
                if let read = model.asked?.result, read.read < read.of {
                    Text("\(Int(read.read)) of \(Int(read.of)) commits read").foregroundStyle(.secondary).lineLimit(1)
                        .help("Otto chose the ones that fit the question's words, files and dates best")
                }
                Spacer(minLength: 8)
                if model.asked == nil {
                    Button("Ask") { model.ask() }.fixedSize().disabled(model.aiBlocker != nil || model.question?.isEmpty != false)
                } else if model.asked?.result == nil {
                    Button("Stop") { model.endQuestion() }.fixedSize()
                } else {
                    Button(model.searchesAll ? "Ask About This Branch Only" : "Ask About All Branches") { model.searchesAll.toggle() }.fixedSize()
                }
            }
            .frame(height: HistoryStrip.height)
            if let answer = model.asked?.result?.answer, !answer.isEmpty {
                Text(verbatim: answer).lineLimit(3).help(Text(verbatim: answer)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 8)
            }
        }
        .buttonStyle(.link)
        .font(.callout)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        Divider()
    }

    private var title: String {
        if let asked = model.asked {
            guard let result = asked.result else { return String(localized: "\(asked.agent) is reading the history of \(asked.place)…") }
            return result.hits.isEmpty ? String(localized: "No commits in \(asked.place) answer that") : String(localized: "Commits in \(asked.place) that answer it: \(result.hits.count)")
        }
        if let why = model.aiBlocker { return why }
        if model.question?.isEmpty != false { return String(localized: "Type a question, such as: when did we change the login?") }
        return String(localized: "Press Return to ask \(model.preferredAgent?.name ?? "AI") about \(model.searchedName)")
    }
}

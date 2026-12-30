import OttoCore
import SwiftUI

/// A question about the history that an agent was asked, and its answer.
struct HistoryQuestion {
    let id = UUID()
    let agent: String
    /// The branch whose history it reads.
    let place: String
    let text: String
    let scope: LogScope
    var result: HistoryAnswer?
    /// The box with the answer was closed; the commits stay.
    var closed = false
    /// Ends the agent.
    let stop = StopSignal()
}

extension HistoryAnswer {
    /// For the search field: lists the same commits in the same order later, without asking again.
    var search: String? { hits.isEmpty ? nil : "sha:" + hits.map { String($0.row.id.prefix(10)) }.joined(separator: " ") }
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
    /// take the place of the history, like a search's. The same question isn't sent twice: Return while it runs does
    /// nothing, and afterwards it brings back the answer. A question with other words or about other branches is a new one.
    func ask(with agent: AgentKind? = nil) {
        guard let repo, let question, !question.isEmpty else { return }
        if asked?.text == question, asked?.scope == searchScope { asked?.closed = false; return }
        if let why = aiBlocker { alert = why; return }
        guard let agent = agent ?? preferredAgent else { return }
        endQuestion()
        let scope = searchScope
        let session = HistoryQuestion(agent: agent.name, place: searchedName, text: question, scope: scope)
        let today = Date().formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        asked = session
        Task.detached {
            let result = Result { try repo.askHistory(question: question, scope: scope, today: today, agent: agent.ready(), stop: session.stop) }
            await MainActor.run {
                // Stopped, another question, or another repository is open.
                guard self.isOpen(repo), self.asked?.id == session.id else { return }
                switch result {
                case let .success(answer):
                    withAnimation(.snappy) { self.asked?.result = answer }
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

/// Shows in the toolbar's search field that an agent works on the question there: a spinner where the magnifier is.
/// `searchable` has no place for one, so this finds the field in the window's toolbar.
struct SearchProgress: NSViewRepresentable {
    let running: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { context.coordinator.show(running, in: view.window) }

    @MainActor final class Coordinator {
        private let spinner = NSProgressIndicator()
        private weak var magnifier: NSView?

        static func field(in window: NSWindow?) -> NSSearchField? {
            window?.toolbar?.items.lazy.compactMap { ($0 as? NSSearchToolbarItem)?.searchField }.first
        }

        /// The magnifier's button: right in the field or, in the look of macOS 26 and later, some views deeper.
        static func button(at point: NSPoint, of field: NSView, in view: NSView) -> NSView? {
            for sub in view.subviews where field.convert(sub.bounds, from: sub).contains(point) {
                if sub is NSButton { return sub }
                if let found = button(at: point, of: field, in: sub) { return found }
            }
            return nil
        }

        func show(_ running: Bool, in window: NSWindow?) {
            guard running != (spinner.superview != nil), let field = Self.field(in: window) else { return }
            let place = field.searchButtonBounds
            if running {
                magnifier = Self.button(at: NSPoint(x: place.midX, y: place.midY), of: field, in: field)
                magnifier?.isHidden = true
                spinner.style = .spinning
                spinner.controlSize = .small
                spinner.setAccessibilityLabel(String(localized: "Asking"))
                spinner.frame = NSRect(x: place.midX - 8, y: place.midY - 8, width: 16, height: 16)
                field.addSubview(spinner)
                spinner.startAnimation(nil)
            } else {
                spinner.stopAnimation(nil)
                spinner.removeFromSuperview()
                magnifier?.isHidden = false
            }
        }
    }
}

/// The agent's answer, in a box over the window like a comment: the commits it names stay in the history behind it.
struct AnswerBox: View {
    let model: RepoModel
    @State private var height: CGFloat = 0

    var body: some View {
        if let asked = model.asked, !asked.closed, let answer = asked.result?.answer, !answer.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles").foregroundStyle(.secondary)
                    Text(verbatim: asked.agent).fontWeight(.semibold)
                    Spacer(minLength: 12)
                    Button("Close Answer", systemImage: "xmark") { model.asked?.closed = true }
                        .help("Close the answer; its commits stay in the history")
                }
                .buttonStyle(.borderless).labelStyle(.iconOnly)
                Text(verbatim: asked.text).foregroundStyle(.secondary).lineLimit(2).help(asked.text)
                ScrollView {
                    Text(verbatim: answer).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(height, 220)) // as tall as its text, up to that
                if let search = asked.result?.search {
                    Divider()
                    HStack(spacing: 8) {
                        Text(verbatim: search).font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).textSelection(.enabled)
                        Spacer(minLength: 0)
                        Button("Copy Commit Hashes") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(search, forType: .string)
                        }
                        .buttonStyle(.link).fixedSize()
                    }
                    .help("Paste it into the search field to see these commits again, without asking")
                }
            }
            .padding(14)
            .frame(maxWidth: 420, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color(nsColor: .ottoPanel), in: RoundedRectangle(cornerRadius: 12))
            .background(Color(nsColor: .ottoPaper), in: RoundedRectangle(cornerRadius: 12)) // the panel's colour is see-through
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor)) }
            .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
            .padding(14)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Answer")
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// Above the history while the search field has a question: how to ask it, how far the agent is, how many commits answer it.
struct QuestionStrip: View {
    let model: RepoModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(.secondary)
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
                    ViewThatFits(in: .horizontal) { // in a narrow history the title goes first
                        HStack(spacing: 8) { choices }.fixedSize()
                        Menu("More", systemImage: "ellipsis.circle") { choices }
                            .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    }
                }
            }
            .frame(height: HistoryStrip.height)
        }
        .buttonStyle(.link)
        .font(.callout)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        Divider()
    }

    @ViewBuilder private var choices: some View {
        if model.asked?.closed == true { Button("Show Answer") { model.asked?.closed = false } }
        Button(model.searchesAll ? "Ask About This Branch Only" : "Ask About All Branches") { model.searchesAll.toggle() }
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

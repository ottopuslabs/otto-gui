import AppKit
import StrandCore
import SwiftUI

@main
struct StrandApp: App {
    init() {
        // Needed when launched via `swift run` (no .app bundle yet; bundling lands in M4).
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate()
    }

    var body: some Scene {
        WindowGroup { RepoView() }
            .commands { CommandGroup(replacing: .newItem) {} }
    }
}

enum Pane: Hashable { case changes, history }

@MainActor @Observable
final class RepoModel {
    nonisolated static let logPage: UInt32 = 500

    var repo: RepoHandle?
    var branch = ""
    var rows: [ChangeRow] = []
    var log: [LogRow] = []
    var error: String?
    private var logLoading = false
    private var logDone = false

    func open(_ path: String) {
        do {
            repo = try RepoHandle.open(path: path)
            UserDefaults.standard.set(path, forKey: "lastRepo")
            refresh()
        } catch { self.error = "\(error)" }
    }

    func refresh() {
        guard let repo else { return }
        Task.detached {
            let result = Result { (try repo.headName(), try repo.status(), try repo.log(skip: 0, limit: Self.logPage)) }
            await MainActor.run {
                switch result {
                case let .success((branch, rows, log)):
                    self.branch = branch; self.rows = rows; self.log = log; self.error = nil
                    self.logDone = log.count < Self.logPage
                case let .failure(e): self.error = "\(e)"
                }
            }
        }
    }

    func loadMoreLog() {
        guard let repo, !logLoading, !logDone else { return }
        logLoading = true
        let skip = UInt32(log.count)
        Task.detached {
            let page = (try? repo.log(skip: skip, limit: Self.logPage)) ?? []
            await MainActor.run {
                if self.log.count == skip { self.log += page } // ignore if a refresh replaced the log meanwhile
                self.logDone = page.count < Self.logPage
                self.logLoading = false
            }
        }
    }
}

struct RepoView: View {
    @State private var model = RepoModel()
    @State private var picking = false
    @State private var pane: Pane = .changes

    var body: some View {
        NavigationSplitView {
            List(selection: $pane) {
                if model.repo != nil {
                    Section("Workspace") {
                        Label("Changes", systemImage: "square.and.pencil").badge(model.rows.count).tag(Pane.changes)
                        Label("History", systemImage: "clock.arrow.circlepath").tag(Pane.history)
                    }
                    Section("Branch") {
                        Label(model.branch, systemImage: "arrow.triangle.branch")
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 220)
        } detail: {
            content
                .navigationTitle(model.repo.map { URL(fileURLWithPath: $0.workdir()).lastPathComponent } ?? "Strand")
                .toolbar {
                    Button("Open", systemImage: "folder.badge.plus") { picking = true }
                        .keyboardShortcut("o")
                    Button("Refresh", systemImage: "arrow.clockwise") { model.refresh() }
                        .keyboardShortcut("r")
                        .disabled(model.repo == nil)
                }
        }
        .background { // ⌘1 / ⌘2 switch panes
            Button("") { pane = .changes }.keyboardShortcut("1").hidden()
            Button("") { pane = .history }.keyboardShortcut("2").hidden()
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            if case let .success(url) = result { model.open(url.path) }
        }
        .onAppear {
            if let last = UserDefaults.standard.string(forKey: "lastRepo") { model.open(last) }
        }
    }

    @ViewBuilder private var content: some View {
        if let error = model.error {
            ContentUnavailableView("Can't read repository", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
        } else if model.repo == nil {
            ContentUnavailableView {
                Label("No Repository", systemImage: "externaldrive.badge.questionmark")
            } actions: {
                Button("Open Repository…") { picking = true }
            }
        } else if pane == .history {
            LogView(rows: model.log, loadMore: model.loadMoreLog)
        } else if model.rows.isEmpty {
            ContentUnavailableView("Working tree clean", systemImage: "checkmark.circle")
        } else {
            List {
                section("Staged", model.rows.filter(\.staged))
                section("Changes", model.rows.filter { !$0.staged })
            }
        }
    }

    @ViewBuilder private func section(_ title: String, _ rows: [ChangeRow]) -> some View {
        if !rows.isEmpty {
            Section("\(title) (\(rows.count))") {
                ForEach(rows, id: \.self) { row in
                    Label(row.path, systemImage: row.kind.symbol)
                        .foregroundStyle(row.kind.tint, .primary)
                }
            }
        }
    }
}

extension ChangeKind {
    var symbol: String {
        switch self {
        case .added: "plus.circle.fill"
        case .modified: "pencil.circle.fill"
        case .deleted: "minus.circle.fill"
        case .renamed: "arrow.right.circle.fill"
        case .typeChange: "questionmark.circle.fill"
        case .untracked: "circle.dashed"
        case .conflicted: "exclamationmark.triangle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .added, .untracked: .green
        case .modified, .renamed, .typeChange: .orange
        case .deleted: .red
        case .conflicted: .yellow
        }
    }
}

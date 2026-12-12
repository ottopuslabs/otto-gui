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

@MainActor @Observable
final class RepoModel {
    var repo: RepoHandle?
    var branch = ""
    var rows: [ChangeRow] = []
    var error: String?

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
            let result = Result { (try repo.headName(), try repo.status()) }
            await MainActor.run {
                switch result {
                case let .success((branch, rows)): self.branch = branch; self.rows = rows; self.error = nil
                case let .failure(e): self.error = "\(e)"
                }
            }
        }
    }
}

struct RepoView: View {
    @State private var model = RepoModel()
    @State private var picking = false

    var body: some View {
        NavigationSplitView {
            List {
                if let repo = model.repo {
                    Section("Repository") {
                        Label(URL(fileURLWithPath: repo.workdir()).lastPathComponent, systemImage: "folder")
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

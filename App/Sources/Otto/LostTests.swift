import OttoCore
import SwiftUI

extension [LostTest] {
    func of(_ path: String) -> [LostTest] { filter { $0.path == path } }

    /// Files that lost tests come first, the others keep their order.
    func leading<T>(_ files: [T], path: (T) -> String) -> [T] {
        guard !isEmpty else { return files }
        let paths = Set(map(\.path))
        return files.filter { paths.contains(path($0)) } + files.filter { !paths.contains(path($0)) }
    }

    /// One sentence per kind, for the tests of one file.
    var sentences: [String] {
        func names(_ loss: TestLoss) -> String? {
            let all = filter { $0.loss == loss }.map(\.name)
            guard !all.isEmpty else { return nil }
            let shown = all.count > 6 ? 5 : all.count
            let more = all.count > shown ? [String(localized: "and \(all.count - shown) more")] : []
            return (all.prefix(shown) + more).joined(separator: ", ")
        }
        return [
            contains { $0.loss == .fileDeleted } ? String(localized: "This test file was deleted.") : nil,
            names(.removed).map { String(localized: "Tests removed: \($0)") },
            names(.skipped).map { String(localized: "Tests no longer run: \($0)") },
        ].compactMap { $0 }
    }
}

/// Above a file's diff: the tests the change deletes, takes out or switches off.
struct LostTestsNote: View {
    let tests: [LostTest]

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(tests.sentences, id: \.self) { Text($0) }
            }
            .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.orange.opacity(0.12))
    }
}

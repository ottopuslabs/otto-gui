import Foundation
import Testing
@testable import Otto

/// The catalog is the single source of translations: every key needs Turkish, with the same
/// arguments as the English text, and the compiled strings must resolve in Turkish.
struct LocalizationTests {
    private static let catalogURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Sources/Otto/Localizable.xcstrings")

    private func catalog() throws -> [String: [String: Any]] {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.catalogURL)) as! [String: Any]
        return json["strings"] as! [String: [String: Any]]
    }

    /// All text of one language's entry: the plain string, plural variations and substitutions.
    private func texts(_ node: Any?) -> [String] {
        guard let node = node as? [String: Any] else { return [] }
        var out: [String] = []
        if let unit = node["stringUnit"] as? [String: Any], let v = unit["value"] as? String { out.append(v) }
        if let plural = (node["variations"] as? [String: Any])?["plural"] as? [String: Any] {
            for (_, v) in plural { out += texts(v) }
        }
        for (_, sub) in node["substitutions"] as? [String: Any] ?? [:] { out += texts(sub) }
        return out
    }

    /// Argument position → type, e.g. "%2$@ %1$lld" and "%lld %@" both give [1: d, 2: @] types by order.
    private func arguments(_ text: String) -> [Int: String] {
        var found: [Int: String] = [:]
        var next = 1
        let regex = try! NSRegularExpression(pattern: #"%(?:(\d+)\$)?(?:#@\w+@|[lh]*[@dDuUfsSxXcC])"#)
        for m in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            let spec = String(text[Range(m.range, in: text)!])
            if spec.contains("#@") { continue } // a plural substitution: its own text carries the number
            let pos = m.range(at: 1).location != NSNotFound ? Int(text[Range(m.range(at: 1), in: text)!])! : next
            next += 1
            let type = spec.last! == "@" ? "@" : (spec.last! == "f" ? "f" : (spec.last! == "s" || spec.last! == "S" ? "s" : "d"))
            found[pos] = type
        }
        return found
    }

    /// The argument types of a text in order of position, e.g. ["@", "d"].
    private func types(_ text: String) -> [String] { arguments(text).sorted { $0.key < $1.key }.map(\.value) }

    @Test func everyKeyIsTranslatedWithTheSameArguments() throws {
        var problems: [String] = []
        for (key, entry) in try catalog() {
            if entry["shouldTranslate"] as? Bool == false { continue }
            let loc = entry["localizations"] as? [String: Any] ?? [:]
            let turkish = texts(loc["tr"])
            if turkish.isEmpty { problems.append("no Turkish: \(key)"); continue }
            let english = texts(loc["en"]).isEmpty ? [key] : texts(loc["en"])
            if Set(english.map(types)) != Set(turkish.map(types)) { problems.append("arguments differ: \(key)") }
        }
        #expect(problems.sorted() == [])
    }

    /// Compiles the catalog like scripts/package.sh does and returns one language's strings as a bundle.
    private func turkish() throws -> Bundle { try compiled("tr") }

    private func compiled(_ language: String) throws -> Bundle {
        let dir = FileManager.default.temporaryDirectory.appending(path: "otto-l10n-\(UUID().uuidString)")
        let resources = dir.appending(path: "T.bundle/Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        p.arguments = ["xcstringstool", "compile", Self.catalogURL.path, "-o", resources.path]
        try p.run(); p.waitUntilExit()
        #expect(p.terminationStatus == 0)
        for lang in ["en", "tr"] {
            #expect(FileManager.default.fileExists(atPath: resources.appending(path: "\(lang).lproj/Localizable.strings").path), "\(lang)")
        }
        return try #require(Bundle(path: resources.appending(path: "\(language).lproj").path))
    }

    @Test func stringsResolveInTurkish() throws {
        let tr = try turkish()
        // Plain.
        #expect(tr.localizedString(forKey: "Cancel", value: nil, table: nil) == "İptal")
        // Interpolated.
        let merge = tr.localizedString(forKey: "Merge %@ into %@", value: nil, table: nil)
        #expect(String(format: merge, "feature", "main") == "feature branch’ini main içine merge’le")
        // Plural: Turkish text, number filled in.
        let commit = tr.localizedString(forKey: "Commit %lld Files", value: nil, table: nil)
        #expect(String(format: commit, locale: Locale(identifier: "tr"), 3) == "3 dosyayı commit’le")
        // What undo takes back: translated where the name is fixed, as the core says it otherwise.
        #expect(CoreMessages.operation("Replace Pool", bundle: tr) == "Pool'u Değiştir")
        #expect(CoreMessages.operation("Checkout main", bundle: tr) == "Checkout main")
        // Core errors: code + arguments, English fallback for an unknown code.
        #expect(CoreMessages.text(code: "agent_missing", args: ["claude"], fallback: "x", bundle: tr) == "`claude` bulunamadı. Kur ve giriş yap, sonra tekrar dene.")
        #expect(CoreMessages.text(code: "not_a_code", args: [], fallback: "English text", bundle: tr) == "English text")
    }

    @Test func oneConflictIsNotPlural() throws {
        let left = try compiled("en").localizedString(forKey: "%lld of %lld conflicts left", value: nil, table: nil)
        #expect(String(format: left, locale: Locale(identifier: "en"), 1, 1) == "1 of 1 conflict left")
        #expect(String(format: left, locale: Locale(identifier: "en"), 1, 3) == "1 of 3 conflicts left")
    }

    /// Every text with arguments, formatted the way the app does it, in both languages. A plural
    /// substitution that doesn't say which argument it takes shifts the rest: "%@" then reads the
    /// number as an object and the app crashes (it did, on the commit button in Turkish).
    @Test func everyTextFormatsWithItsArguments() throws {
        var problems: [String] = []
        for language in ["en", "tr"] {
            let bundle = try compiled(language)
            for key in try catalog().keys where key.contains("%") {
                let types = types(key)
                guard !types.isEmpty else { continue }
                var expected: [String] = []
                let args: [CVarArg] = types.enumerated().map { i, type in
                    if type == "@" { expected.append("arg\(i)"); return "arg\(i)" as NSString }
                    expected.append(String(7 + i)); return 7 + i
                }
                let format = bundle.localizedString(forKey: key, value: nil, table: nil)
                let text = String(format: format, locale: Locale(identifier: language), arguments: args)
                if expected.contains(where: { !text.contains($0) }) { problems.append("\(language): \(key) → \(text)") }
            }
        }
        #expect(problems.sorted() == [])
    }

    /// Looks at build/Otto.app when scripts/package.sh has made it; otherwise nothing to check.
    @Test func packagedAppShipsBothLanguages() {
        let app = Self.catalogURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "build/Otto.app/Contents/Resources")
        guard FileManager.default.fileExists(atPath: app.path) else { return }
        for lang in ["en", "tr"] {
            #expect(FileManager.default.fileExists(atPath: app.appending(path: "\(lang).lproj/Localizable.strings").path), "\(lang)")
        }
    }
}

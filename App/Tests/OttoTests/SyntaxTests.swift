import AppKit
import Testing
@testable import Otto

/// Which colour a token gets, found by comparing with a reference token of each role, so the tests
/// don't repeat the palette.
@MainActor struct SyntaxTests {
    typealias Token = Syntax.Token

    static func hex(_ color: NSColor?) -> String? {
        var out: String?
        NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance {
            guard let c = color?.usingColorSpace(.sRGB) else { return }
            out = String(format: "%02X%02X%02X", Int(c.redComponent * 255 + 0.5), Int(c.greenComponent * 255 + 0.5), Int(c.blueComponent * 255 + 0.5))
        }
        return out
    }

    static func colored(_ path: String, _ line: String) -> NSMutableAttributedString {
        let text = NSMutableAttributedString(string: line)
        Syntax(path: path).color(text, line: line)
        return text
    }

    static let references: [String: Token] = {
        var out: [String: Token] = [:]
        for (line, token, word) in [("// c", Token.comment, "// c"), ("\"s\"", .string, "\"s\""), ("1", .number, "1"), ("let", .keyword, "let"),
                                    ("Foo", .type, "Foo"), ("f(", .function, "f")] {
            out[hex(colored("a.swift", line).attribute(.foregroundColor, at: line.range(of: word)!.lowerBound.utf16Offset(in: line), effectiveRange: nil) as? NSColor)!] = token
        }
        return out
    }()

    /// The role of `word`'s first character in `line`; nil when it stays uncoloured.
    static func role(_ word: String, in line: String, _ path: String) -> Token? {
        let at = (line as NSString).range(of: word).location
        #expect(at != NSNotFound, "\(word) is not in \(line)")
        return hex(colored(path, line).attribute(.foregroundColor, at: at, effectiveRange: nil) as? NSColor).flatMap { references[$0] }
    }

    @Test func rolesAreDistinct() { #expect(Self.references.count == 6) }

    @Test(arguments: [
        ("swift", "let x = 42 // note", ["let": Token.keyword, "42": .number, "// note": .comment, "x": nil]),
        ("rs", "pub fn run() -> Vec<u8> { 0xFF }", ["pub": .keyword, "fn": .keyword, "run": .function, "Vec": .type, "0xFF": .number]),
        ("rs", "let r: &'a str = x;", ["'a": nil]), // a lifetime alone is not a string
        ("ts", "const s = \"a\\\"b\"; `t`", ["const": .keyword, "\"a": .string, "`t`": .string]),
        ("c", "/* c */ int n = 1.5e3;", ["/* c */": .comment, "int": .keyword, "1.5e3": .number]),
        ("css", " * doc line", ["doc": .comment]),
        ("swift", "@objc func work() {}", ["@objc": .keyword, "work": .function]),
        ("swift", "print(1)", ["print": .function]),
        ("rs", "println!(x)", ["println": .function]),
        ("py", "def work(): # note", ["def": .keyword, "work": .function, "# note": .comment]),
        ("py", "s = 'a#b'", ["'a#b'": .string]),
        ("sh", "echo \"$x\" # c", ["\"$x\"": .string, "# c": .comment]),
        ("rb", "puts 7", ["puts": nil, "7": .number]),
        ("sql", "SELECT 'it''s' FROM t -- c", ["SELECT": .keyword, "'it''s'": .string, "FROM": .keyword, "-- c": .comment]),
        ("lua", "local x = 5 -- c", ["5": .number, "-- c": .comment]),
        ("yaml", "name: \"v\" # c", ["name": .type, "\"v\"": .string, "# c": .comment]),
        ("json", "  \"key\": true,", ["\"key\"": .type, "true": .keyword]),
        ("json", "  \"n\": 12", ["12": .number]),
        ("toml", "[section]", ["[section]": .type]),
        ("ini", "k = yes ; c", ["k": .type, "yes": .keyword, "; c": .comment]),
        ("html", "<a href=\"x\">&amp;</a>", ["<a": .keyword, "href": .type, "\"x\"": .string]),
        ("xml", "<!-- c --><b/>", ["<!-- c -->": .comment, "<b": .keyword]),
    ] as [(String, String, [String: Token?])])
    func roles(path ext: String, line: String, expected: [String: Token?]) {
        for (word, token) in expected { #expect(Self.role(word, in: line, "f." + ext) == token, "\(word) in \(line)") }
    }

    @Test(arguments: [
        (Syntax.slash, ["swift", "rs", "js", "jsx", "mjs", "cjs", "ts", "tsx", "go", "java", "kt", "kts", "scala", "c", "h", "cc", "cpp", "hpp", "m", "mm",
                        "cs", "fs", "dart", "php", "css", "scss", "less", "proto", "groovy", "gradle", "zig", "sol", "vue", "svelte"]),
        (.hash, ["py", "rb", "sh", "bash", "zsh", "fish", "pl", "r", "ex", "exs", "jl", "nix", "tf", "cmake", "mk", "ps1"]),
        (.data, ["yml", "yaml", "toml", "json", "jsonc", "json5", "ini", "conf", "env", "properties", "lock"]),
        (.dash, ["sql", "lua", "hs", "elm"]),
        (.markup, ["html", "htm", "xml", "plist", "svg", "xaml", "csproj", "props", "storyboard"]),
        (.plain, ["txt", "md", ""]),
    ])
    func extensions(family: Syntax, exts: [String]) {
        for e in exts {
            #expect(Syntax(path: "dir/file." + e.uppercased()) == family, "\(e)")
            #expect(Syntax(path: "dir/file." + e) == family, "\(e)")
        }
    }

    @Test func namedFiles() {
        for name in ["Makefile", "Dockerfile", "Gemfile", "Rakefile", "Podfile", "Brewfile", "makefile"] { #expect(Syntax(path: "a/b/" + name) == .hash, "\(name)") }
        #expect(Syntax(path: "README") == .plain)
    }

    @Test func plainStaysUncoloured() {
        let text = Self.colored("notes.txt", "let x = 1 // c")
        var range = NSRange()
        #expect(text.attribute(.foregroundColor, at: 0, effectiveRange: &range) == nil)
    }

    @Test(arguments: ["", " ", "\t\t"]) func blankLines(line: String) {
        for p in ["a.swift", "a.py", "a.sql", "a.json", "a.html", "a.txt"] { #expect(Self.colored(p, line).string == line) }
    }

    @Test func emoji() {
        let line = "let s = \"😀👨‍👩‍👧\" // 🎉 done"
        #expect(Self.role("\"", in: line, "a.swift") == .string)
        #expect(Self.role("//", in: line, "a.swift") == .comment)
        #expect(Self.role("done", in: line, "a.swift") == .comment)
        #expect(Self.role("let", in: "😀 let", "a.swift") == .keyword)
        #expect(Self.role("\"k😀\"", in: "{\"k😀\": 1}", "a.json") == .type)
        #expect(Self.role("<b", in: "<b a=\"🎉\">", "a.html") == .keyword)
    }

    @Test func longLines() {
        let short = "let x = 1 // " + String(repeating: "é", count: 1900)
        #expect(Self.role("let", in: short, "a.swift") == .keyword)
        let long = "let x = 1 // " + String(repeating: "a", count: 3000) // minified files stay plain
        #expect(Self.role("let", in: long, "a.swift") == nil)
        let huge = String(repeating: "x = \"a\" + 1; ", count: 20_000)
        #expect(Self.colored("a.js", huge).string == huge)
        let unclosed = "\"" + String(repeating: "\\", count: 1900)
        #expect(Self.colored("a.js", unclosed).string == unclosed)
    }
}

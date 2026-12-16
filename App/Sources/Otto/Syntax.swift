import AppKit

/// Colours code one line at a time, which is all a diff has.
/// ponytail: one regex and one keyword list for every language, not a parser. It can miss the inside
/// of a multi-line string or comment, and colour a name that is a keyword elsewhere. tree-sitter in
/// the core if that gets in the way.
enum Syntax {
    case slash, hash, dash, markup, data, plain

    init(path: String) {
        let url = URL(fileURLWithPath: path)
        self = switch url.pathExtension.lowercased() {
        case "swift", "rs", "js", "jsx", "mjs", "cjs", "ts", "tsx", "go", "java", "kt", "kts", "scala", "c", "h", "cc", "cpp", "hpp", "m", "mm",
             "cs", "fs", "dart", "php", "css", "scss", "less", "proto", "groovy", "gradle", "zig", "sol", "vue", "svelte": .slash
        case "py", "rb", "sh", "bash", "zsh", "fish", "pl", "r", "ex", "exs", "jl", "nix", "tf", "cmake", "mk", "ps1": .hash
        case "yml", "yaml", "toml", "json", "jsonc", "json5", "ini", "conf", "env", "properties", "lock": .data
        case "sql", "lua", "hs", "elm": .dash
        case "html", "htm", "xml", "plist", "svg", "xaml", "csproj", "props", "storyboard": .markup
        default: ["makefile", "dockerfile", "gemfile", "rakefile", "podfile", "brewfile"].contains(url.lastPathComponent.lowercased()) ? .hash : .plain
        }
    }

    enum Token: Int { case comment, string, number, keyword, type, function }

    /// Dark and light pairs that stay readable on the red and green of changed lines.
    private static let colors: [Token: NSColor] = [
        .comment: pair(0x8B949E, 0x6E7781), .string: pair(0xA5D6FF, 0x0A3069), .number: pair(0x79C0FF, 0x0550AE),
        .keyword: pair(0xFF8A80, 0xCF222E), .type: pair(0xFFB86B, 0x953800), .function: pair(0xD2A8FF, 0x8250DF),
    ]

    private static func pair(_ dark: Int, _ light: Int) -> NSColor {
        func rgb(_ v: Int) -> NSColor { NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1) }
        return NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? rgb(dark) : rgb(light) }
    }

    private static let keywords: Set<String> = Set("""
    abstract actor and any as assert associatedtype async await bool boolean break byte case catch chan char class const constexpr continue
    crate debugger declare def default defer deinit del delegate delete do double done dyn elif else elsif end enum except explicit export
    extends extension extern fallthrough false fi fileprivate final finally float fn for foreach from func function get global go goto guard
    if impl implements import in include indirect init inline inout instanceof int interface internal into is isolated lambda lazy let long
    loop macro map match mod module move mut mutating namespace new nil None nonisolated nonlocal not null nullptr object of open operator
    or override package pass private protected protocol pub public raise range readonly record ref repeat require rescue return sealed select
    self Self set short signed sizeof some static str string struct subscript super switch synchronized template then this throw throws trait
    true True False try type typealias typedef typeof undefined union unless unowned unsafe unsigned until use using val var virtual void
    volatile weak when where while with yield
    SELECT FROM WHERE INSERT INTO UPDATE SET DELETE CREATE TABLE INDEX DROP ALTER JOIN LEFT RIGHT INNER OUTER ON GROUP BY ORDER LIMIT
    VALUES AND OR NOT NULL PRIMARY KEY REFERENCES AS DISTINCT UNION HAVING IN IS
    select insert update create table index drop alter join left right inner outer on group by order limit values primary key references having
    """.split { $0 == " " || $0 == "\n" }.map(String.init))

    // Groups: 1 comment, 2 string, 3 number, 4 word.
    private static let string = #""(?:\\.|[^"\\])*"?|`(?:\\.|[^`\\])*`?"#
    private static let word = #"(?<![\w$])([A-Za-z_$@#][\w$]*)"#
    private static let number = #"(?<![\w$.])((?:0[xXbBoO][\da-fA-F_]+|\d[\d_]*(?:\.\d+)?(?:[eE][+-]?\d+)?)\w*)"#
    private static func regex(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }
    // ' is a string in some of these languages, but a lifetime in Rust: only a closed pair counts.
    private static let slashRegex = regex(#"(//.*|/\*.*?(?:\*/|$)|^\s*\*(?:[\s/].*)?$)|("# + string + #"|'(?:\\.|[^'\\])*')|"# + number + "|" + word)
    private static let hashRegex = regex(#"((?<![\w$&"'])#.*)|("# + string + #"|'(?:\\.|[^'\\])*'?)|"# + number + "|" + word)
    private static let dashRegex = regex(#"(--.*)|("# + string + #"|'(?:''|[^'])*'?)|"# + number + "|" + word)
    private static let dataRegex = regex(#"((?<!\S)(?:#|//|;).*)|("(?:\\.|[^"\\])*"?|'[^']*'?)|"# + number + #"|(^\s*(?:- )?[\w./-]+(?=\s*[:=])|(?<![\w-])(?:true|false|null|yes|no)(?![\w-])|^\s*\[.*\])"#)
    private static let markupRegex = regex(#"(<!--.*?(?:-->|$))|("[^"]*"?)|(&\w+;)|(</?[\w:.-]+|/?>|[\w:.-]+(?==))"#)

    private static let cache = NSCache<NSString, Spans>()
    private final class Spans { let all: [(NSRange, Token)]; init(_ all: [(NSRange, Token)]) { self.all = all } }

    func color(_ text: NSMutableAttributedString, line: String) {
        guard let regex = expression, line.utf16.count < 2000 else { return } // minified files stay plain
        let key = "\(self)\u{1}\(line)" as NSString
        let spans = Self.cache.object(forKey: key) ?? {
            let found = Spans(tokens(in: line as NSString, regex))
            Self.cache.setObject(found, forKey: key)
            return found
        }()
        for (range, token) in spans.all { text.addAttribute(.foregroundColor, value: Self.colors[token]!, range: range) }
    }

    private var expression: NSRegularExpression? {
        switch self {
        case .slash: Self.slashRegex
        case .hash: Self.hashRegex
        case .dash: Self.dashRegex
        case .data: Self.dataRegex
        case .markup: Self.markupRegex
        case .plain: nil
        }
    }

    private func tokens(in line: NSString, _ regex: NSRegularExpression) -> [(NSRange, Token)] {
        regex.matches(in: line as String, range: NSRange(location: 0, length: line.length)).compactMap { m in
            func hit(_ i: Int) -> Bool { m.range(at: i).location != NSNotFound }
            if hit(1) { return (m.range, .comment) }
            if hit(2) {
                // In data files a quoted key reads as a name, not a value.
                let rest = line.substring(from: NSMaxRange(m.range)).drop { $0 == " " }
                return (m.range, self == .data && rest.first == ":" ? .type : .string)
            }
            if hit(3) { return (m.range, .number) }
            let word = line.substring(with: m.range)
            if self == .data { return (m.range, ["true", "false", "null", "yes", "no"].contains(word) ? .keyword : .type) }
            if self == .markup { return (m.range, word.hasPrefix("<") || word.hasSuffix(">") ? .keyword : .type) }
            if Self.keywords.contains(word) || word.hasPrefix("@") || word.hasPrefix("#") { return (m.range, .keyword) }
            let next = NSMaxRange(m.range) < line.length ? line.substring(with: NSRange(location: NSMaxRange(m.range), length: 1)) : ""
            if word.first?.isUppercase == true { return (m.range, .type) }
            return next == "(" || next == "!" ? (m.range, .function) : nil
        }
    }
}

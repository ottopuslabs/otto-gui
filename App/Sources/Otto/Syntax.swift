import AppKit

/// Colours code one line at a time, which is all a diff has.
/// ponytail: one regex for each way of writing comments and strings, and one keyword list for most
/// languages, not a parser. It can miss the inside of a multi-line string or comment, and colour a name
/// that is a keyword elsewhere. tree-sitter in the core if that gets in the way.
enum Syntax {
    case slash, hash, dash, markup, data, plain
    /// Languages with comments, strings or words of their own.
    case blood, verilog, nim, ada, lisp, erlang, ocaml, pascal, basic, fortran, assembly, batch, vim, tex, markdown

    init(path: String) {
        let name = URL(fileURLWithPath: path).lastPathComponent.lowercased()
        // Names first: CMakeLists.txt is not plain text.
        self = Self.names[name] ?? Self.extensions[(name as NSString).pathExtension]
            ?? (name.hasPrefix("dockerfile.") ? .hash : name.hasPrefix(".env.") ? .data : .plain)
    }

    private static func table(_ rows: [(Syntax, String)]) -> [String: Syntax] {
        Dictionary(uniqueKeysWithValues: rows.flatMap { row in row.1.split(whereSeparator: \.isWhitespace).map { (String($0), row.0) } })
    }

    private static let extensions = table([
        (.slash, """
        swift rs js jsx mjs cjs ts tsx mts cts go mod java kt kts scala sbt sc c h cc cpp cxx hh hpp hxx inl ipp tpp ino m mm cu cuh cl metal
        cs csx fs fsi fsx dart php phtml css scss less pcss styl proto thrift fbs groovy gradle gvy zig zon sol vue svelte astro
        glsl vert frag geom comp hlsl hlsli fx cginc shader gdshader wgsl odin jai vala vapi d di hx as pde qml res resi re rei gleam move cairo
        prisma bicep cue jsonnet libsonnet kdl tsp bal chpl kql apex pbxproj xcconfig strings modulemap
        """),
        (.hash, """
        py pyi pyw pyx pxd rb rbi rake gemspec podspec ru sh bash zsh ksh fish bats command awk tcl pl pm raku r ex exs jl nix tf tfvars hcl nomad
        cmake mk mak ps1 psm1 psd1 coffee cr graphql graphqls gql bzl bazel star nu elv gd pp rego jq mojo just smk dockerfile containerfile
        """),
        (.data, """
        yml yaml toml json jsonc json5 jsonl ndjson geojson webmanifest ipynb har ini cfg cnf conf env properties lock editorconfig desktop service
        tres tscn godot import meta tfstate
        """),
        (.dash, "sql pgsql psql plsql pls ddl cql hql lua luau hs hsc elm purs idr agda dhall applescript"),
        (.markup, """
        html htm xhtml xml xsd xsl xslt wsdl rss atom plist entitlements svg xaml axaml xib storyboard resx csproj fsproj vbproj vcxproj props targets
        nuspec config erb ejs eex heex leex hbs handlebars mustache twig jinja jinja2 j2 njk liquid cshtml razor jsp aspx mdx
        """),
        (.blood, "blood"), (.verilog, "v vh sv svh"), (.nim, "nim nims nimble"), (.ada, "ada adb ads vhd vhdl"),
        (.lisp, "lisp lsp el clj cljs cljc edn scm ss rkt fnl janet hy wat wast"), (.erlang, "erl hrl escript prolog"),
        (.ocaml, "ml mli mll mly sml"), (.pascal, "pas dpr dpk lpr"), (.basic, "vb vbs vba bas"), (.fortran, "f f77 f90 f95 f03 f08"),
        (.assembly, "asm nasm s"), (.batch, "bat cmd"), (.vim, "vim"), (.tex, "tex sty ltx"), (.markdown, "md markdown mkd qmd rmd"),
    ])

    private static let names = table([
        (.hash, """
        makefile gnumakefile dockerfile containerfile gemfile rakefile podfile brewfile fastfile appfile matchfile vagrantfile guardfile dangerfile
        justfile snakefile tiltfile build workspace cmakelists.txt pkgbuild .bashrc .bash_profile .bash_aliases .profile .zshrc .zprofile .zshenv
        """),
        (.data, """
        .env .gitignore .gitattributes .gitmodules .gitconfig .dockerignore .npmignore .ottoignore .npmrc .editorconfig .prettierrc .eslintrc
        .babelrc .swcrc .clang-format .clang-tidy pipfile codeowners
        """),
        (.slash, "jenkinsfile go.work"), (.vim, ".vimrc"),
    ])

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
    """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// Words of the languages that share too few with the rest. Lowercase where case doesn't matter.
    private static let ownKeywords: [Syntax: Set<String>] = [
        .blood: """
        assert bool break catch const continue default defer dyn else ensures enum errdefer extern f16 f32 f64 fail fails false fn for fork i8 i16 i32 i64
        if impl in is layer let linear loop match move mut namespace needs priv provide pub requires return scope self Self service shareable str
        struct test trait true try type u8 u16 u32 u64 view where while
        """,
        .verilog: """
        always always_comb always_ff always_latch and assert assign automatic begin bit buf byte case casex casez class clocking constraint covergroup
        default defparam disable else end endcase endclass endfunction endgenerate endinterface endmodule endpackage endproperty endtask enum export
        extends extern final for forever fork function generate genvar if import initial inout input int integer interface join localparam logic
        longint modport module nand negedge new nor not or output package packed parameter posedge property rand real reg repeat return shortint
        signed static string struct supply0 supply1 task time tri type typedef union unique unsigned virtual void wait while wire xnor xor
        """,
        .ada: """
        abort abs abstract accept access after alias all and architecture array assert attribute begin block body buffer bus case component configuration
        constant declare delay delta digits do downto else elsif end entity entry exception exit file for function generate generic goto group guarded if
        impure in inout interface is label library limited linkage literal loop map mod nand new next nor not null of on open or others out overriding
        package port postponed pragma private procedure process protected pure raise range record register reject rem renames report requeue return
        reverse rol ror select separate severity signal shared sla sll some sra srl subtype synchronized tagged task terminate then to transport type
        unaffected units until use variable wait when while with xnor xor
        """,
        .lisp: """
        and begin case catch cond declare def define define-macro define-record-type define-syntax defclass defconstant defcustom defgeneric defmacro defmethod
        defmulti defn defn- defonce defparameter defprotocol defrecord defstruct deftype defun defvar do dolist doseq dotimes else finally fn for
        func flet global if if-let if-not import in-package labels lambda let let* let-values letfn letrec local loop module ns or param progn provide
        quote recur require result return set! setf setq struct syntax-rules throw try unless use var when when-let when-not while
        """,
        .erlang: """
        after and andalso band begin bnot bor bsl bsr bxor case catch cond div dynamic else end false fun if is let maybe mod module not of or
        orelse receive rem true try undefined when xor
        """,
        .ocaml: """
        and andalso as assert asr begin bool case char class constraint datatype do done downto else end eqtype exception external false float fn for fun
        function functor handle if in include inherit initializer int land lazy let local lor lsl lsr lxor match method mod module mutable new nonrec
        object of op open or orelse private raise rec sharing sig signature string struct structure then to true try type unit val virtual when where
        while with withtype
        """,
        .pascal: """
        absolute abstract and array as asm begin boolean byte case cardinal char class const constructor destructor div do double downto else end except
        exports external false file finalization finally for forward function goto if implementation in inherited initialization inline integer interface
        is label library mod nil not object of operator or out overload override packed private procedure program property protected public published raise
        read real record reintroduce repeat resourcestring result set shl shr string strict then threadvar to true try type unit until uses var
        virtual while with write xor
        """,
        .basic: """
        addhandler addressof and andalso as async await boolean byref byte byval call case catch class const date decimal declare dim do double each else
        elseif end enum erase error event exit explicit false finally for friend function get global gosub goto handles if implements imports in inherits
        integer interface is isnot let lib like long loop me mod module mustinherit mustoverride mybase namespace new next not nothing object of on
        option optional or orelse overloads overridable overrides paramarray preserve print private property protected public raiseevent readonly redim
        resume return select set shared short single static step stop string structure sub synclock then throw to true try typeof until using variant
        wend when while with withevents xor
        """,
        .fortran: """
        abstract allocatable allocate associate backspace block call case character class close common complex contains continue cycle data deallocate default
        deferred dimension do double elemental else elseif end enddo endif entry enum equivalence exit extends external final forall format function
        generic goto if implicit import impure in include inout inquire integer intent interface intrinsic kind len logical module namelist none
        nullify only open operator optional out parameter pass pointer precision private procedure program protected public pure read real recursive result
        return rewind save select sequence stop subroutine target then to type use value volatile where while write
        """,
        .batch: """
        call cd copy defined del do echo else endlocal equ errorlevel exist exit for geq goto gtr if in leq lss md mkdir move neq not pause popd pushd rd
        ren rmdir set setlocal shift start title type xcopy
        """,
        .vim: """
        abort augroup autocmd break call catch cnoremap colorscheme command const continue def echo echomsg else elseif end enddef endfor endfunction endif
        endtry endwhile execute export filetype final finally for function highlight if import imap in inoremap let map nmap nnoremap noremap normal onoremap
        plug return set setlocal silent source syntax throw tnoremap try unlet unmap vim9script vmap vnoremap while xnoremap
        """,
    ].mapValues { Set($0.split(whereSeparator: \.isWhitespace).map(String.init)) }.merging([.nim: keywords.union([
        "block", "cast", "concept", "converter", "discard", "distinct", "div", "iterator", "method", "proc", "ptr", "result", "seq", "tuple",
    ])]) { $1 }

    private func isKeyword(_ word: String) -> Bool {
        switch self {
        case .ada, .pascal, .basic, .fortran, .batch: Self.ownKeywords[self]!.contains(word.lowercased())
        default: (Self.ownKeywords[self] ?? Self.keywords).contains(word)
        }
    }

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

    private static let never = "((?!))"
    private static let quoted = #""(?:\\.|[^"\\])*"?"#
    // Blood has no /* */, a word after a dot is a member, and r#fn is a name.
    private static let bloodRegex = regex(#"(//.*)|("# + quoted + #"|'(?:\\[^']+|\\'|[^'\\])')|"# + number + #"|(?<![\w$#])(@?[A-Za-z_]\w*)"#)
    private static let verilogRegex = regex(#"(//.*|/\*.*?(?:\*/|$)|^\s*\*(?:[\s/].*)?$)|("# + quoted + #")|((?:\b\d[\d_]*)?'[sS]?[bBoOdDhH][\da-fA-FxXzZ?_]+|\b\d[\w.]*)|(?<![\w$])([A-Za-z_$`][\w$]*)"#)
    // X'Range is an attribute, so only one character between quotes is a string.
    private static let adaRegex = regex(#"(--.*)|("[^"]*"?|(?<!\w)'[^']')|"# + number + "|" + word)
    private static let lispRegex = regex(#"((?<!\\);.*)|((?<!\\)"# + quoted + #")|(?<![\w.*+!?<>=/-])(-?\d[\w./]*)|(?<![\w.*+!?<>=/-])([A-Za-z_*+!?<>=/-][\w.*+!?<>=/-]*)"#)
    private static let erlangRegex = regex(#"(%.*)|("# + quoted + #"|'(?:\\.|[^'\\])*')|"# + number + "|" + word)
    private static let ocamlRegex = regex(#"(\(\*.*?(?:\*\)|$))|("# + quoted + #"|'(?:\\[^']+|\\'|[^'\\])')|"# + number + #"|(?<![\w'])([A-Za-z_][\w']*)"#)
    private static let pascalRegex = regex(#"(//.*|\{.*?(?:\}|$)|\(\*.*?(?:\*\)|$))|('(?:''|[^'])*'?)|"# + number + "|" + word)
    private static let basicRegex = regex(#"('.*|(?i:^\s*rem\b.*))|("[^"]*"?)|"# + number + "|" + word)
    private static let fortranRegex = regex(#"(!.*)|("[^"]*"?|'[^']*'?)|"# + number + "|" + word)
    // An instruction is the first word of a line, after its label.
    private static let assemblyRegex = regex(#"(;.*|//.*|/\*.*?(?:\*/|$)|(?<!\S)#(?:\s.*|$))|("# + quoted + #"|'[^']*')|(?<![\w$.])(\d\w*)|(^[\w.$@]+:|(?:^|(?<=:))\s*[.%]?[A-Za-z][\w.]*)"#)
    private static let batchRegex = regex(#"((?i:^\s*@?rem\b.*)|^\s*::.*)|("[^"]*"?)|"# + number + #"|(%\w+%|!\w+!|%%?~?\w+|(?<![\w$])[A-Za-z_]\w*)"#)
    private static let vimRegex = regex(#"(^\s*".*)|("# + quoted + #"|'(?:''|[^'])*'?)|"# + number + "|" + word)
    private static let texRegex = regex(#"((?<!\\)%.*)|((?<!\\)\$(?:\\.|[^$\\])+\$)|"# + never + #"|(\\(?:[A-Za-z@]+\*?|.))"#)
    private static let markdownRegex = regex(#"(<!--.*?(?:-->|$)|^\s*>.*)|(^\s*(?:```|~~~).*|`[^`]+`)|(^\s*(?:[-*+]|\d+[.)])(?=\s))|(^#{1,6}\s.*|!?\[[^\]]*\]\([^)]*\)|\*\*[^*]+\*\*)"#)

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
        case .nim: Self.hashRegex
        case .blood: Self.bloodRegex
        case .verilog: Self.verilogRegex
        case .ada: Self.adaRegex
        case .lisp: Self.lispRegex
        case .erlang: Self.erlangRegex
        case .ocaml: Self.ocamlRegex
        case .pascal: Self.pascalRegex
        case .basic: Self.basicRegex
        case .fortran: Self.fortranRegex
        case .assembly: Self.assemblyRegex
        case .batch: Self.batchRegex
        case .vim: Self.vimRegex
        case .tex: Self.texRegex
        case .markdown: Self.markdownRegex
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
            func before(_ c: String) -> Bool { m.range.location > 0 && line.substring(with: NSRange(location: m.range.location - 1, length: 1)) == c }
            switch self {
            case .tex: return (m.range, .keyword)
            case .markdown: return (m.range, word.hasPrefix("#") ? .keyword : word.hasPrefix("**") ? .type : .function)
            case .assembly: return (m.range, word.hasSuffix(":") ? .function : .keyword)
            case .lisp where !before("("): return word.first?.isUppercase == true ? (m.range, .type) : nil
            case .lisp: return (m.range, isKeyword(word) ? .keyword : .function)
            case .batch where "%!".contains(word.first!): return (m.range, .type)
            case .blood where before("."): break
            default: if isKeyword(word) || "@#`".contains(word.first!) { return (m.range, .keyword) }
            }
            let next = NSMaxRange(m.range) < line.length ? line.substring(with: NSRange(location: NSMaxRange(m.range), length: 1)) : ""
            // A capital starts a variable in Erlang and means nothing where case doesn't matter.
            if word.first?.isUppercase == true, ![.erlang, .basic, .pascal, .fortran, .batch].contains(self) { return (m.range, .type) }
            return next == "(" || next == "!" ? (m.range, .function) : nil
        }
    }
}

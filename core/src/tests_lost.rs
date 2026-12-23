//! Tests that were deleted, taken out or switched off by a change. Everything looks green after that,
//! so it is easy to miss. Found without AI: the tests of a file before and after are compared by name,
//! and one that only moved or was renamed is recognised by its body.

use std::{collections::HashMap, fs, io::ErrorKind, path::Path};

use gix::ObjectId;

use crate::{
    CoreError, RepoHandle,
    history::{FileChange, changes_between, parse_changes},
    ops::git,
    repo::ChangeKind,
};

/// Larger files are generated or data.
const MAX_BYTES: usize = 1_000_000;
/// A merge of a long branch or a new vendor folder: too much to read for a hint.
const MAX_FILES: usize = 2_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TestLoss {
    /// The whole test file is gone.
    FileDeleted,
    Removed,
    /// Still there, but no longer run.
    Skipped,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LostTest {
    /// The file in the list of changes it belongs to.
    pub path: String,
    pub loss: TestLoss,
    /// The test's name; empty for a whole file.
    pub name: String,
}

/// Which changes to look through.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ChangeScope {
    /// The working tree against HEAD.
    Uncommitted,
    /// Against the first parent, as `commit_files`; also a stash.
    Commit { id: String },
    /// `tree` is that of `checkpoint_changes`.
    Checkpoint { id: String, tree: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Lang {
    Rust,
    Python,
    Js,
    Swift,
    Go,
    /// Java, Kotlin, C#: an annotation above a method.
    Annotated,
    Ruby,
    /// Tests aren't read, but a deleted test file is still one.
    Other,
}

fn lang(path: &str) -> Option<Lang> {
    Some(match path.rsplit_once('.')?.1 {
        "rs" => Lang::Rust,
        "py" => Lang::Python,
        "js" | "jsx" | "ts" | "tsx" | "mjs" | "cjs" | "mts" | "cts" => Lang::Js,
        "swift" => Lang::Swift,
        "go" => Lang::Go,
        "java" | "kt" | "cs" => Lang::Annotated,
        "rb" => Lang::Ruby,
        "c" | "cc" | "cpp" | "m" | "mm" | "php" | "scala" | "dart" | "ex" | "exs" | "vue" | "svelte" | "sh" => Lang::Other,
        _ => return None,
    })
}

/// By the usual names; a folder of tests counts only for code in it.
fn is_test_file(path: &str) -> bool {
    let (folder, name) = path.rsplit_once('/').unwrap_or(("", path));
    let stem = name.split_once('.').map_or(name, |(s, _)| s);
    name.contains(".test.")
        || name.contains(".spec.")
        || stem.ends_with("_test")
        || stem.ends_with("_spec")
        || stem.starts_with("test_")
        || stem.ends_with("Tests")
        || stem.ends_with("Test")
        || folder.split('/').any(|f| matches!(f, "tests" | "test" | "__tests__" | "spec"))
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Case {
    name: String,
    skipped: bool,
    /// A group of tests: only its being skipped matters.
    group: bool,
    /// What is in it, without blank lines, indentation and lone brackets.
    body: Vec<String>,
}

fn word(s: &str) -> &str {
    let end = s.find(|c: char| !(c.is_alphanumeric() || c == '_')).unwrap_or(s.len());
    &s[..end]
}

/// The name after `keyword` where the line has it as a word: `pub async fn name(` → `name`.
fn declared<'a>(line: &'a str, keyword: &str) -> Option<&'a str> {
    let mut rest = line;
    while let Some(i) = rest.find(keyword) {
        let after = &rest[i + keyword.len()..];
        if (i == 0 || rest[..i].ends_with(' ')) && after.starts_with(' ') {
            return Some(word(after.trim_start())).filter(|n| !n.is_empty());
        }
        rest = after;
    }
    None
}

/// The first quoted text in `s`.
fn quoted(s: &str) -> Option<&str> {
    let start = s.find(['"', '\'', '`'])?;
    let quote = s[start..].chars().next()?;
    let text = &s[start + 1..];
    Some(&text[..text.find(quote)?])
}

/// `it("name"`, `test.skip('name'`, `describe.only(...)`, `it.each([...])("name"`: name, skipped, group.
fn js_call(line: &str) -> Option<(String, bool, bool)> {
    let call = word(line);
    let (skipped, group) = match call {
        "it" | "test" => (false, false),
        "xit" | "xtest" => (true, false),
        "describe" | "suite" => (false, true),
        "xdescribe" => (true, true),
        _ => return None,
    };
    let rest = &line[call.len()..];
    let mods = &rest[..rest.find('(')?];
    if !mods.is_empty() && !mods.starts_with('.') {
        return None;
    }
    let mut args = &rest[mods.len()..];
    if mods.contains(".each") {
        args = args.rfind(")(").map_or(args, |i| &args[i + 1..]);
    }
    let name = quoted(args)?.to_string();
    Some((name, skipped || mods.split('.').any(|m| matches!(m, "skip" | "todo" | "fixme")), group))
}

/// Marks above a declaration, joined: does one make it a test, does one switch it off?
fn marked(lang: Lang, marks: &str, any: &[&str]) -> bool {
    let marks = if lang == Lang::Annotated { marks.replace("@org.junit.jupiter.api.", "@") } else { marks.to_string() };
    any.iter().any(|m| {
        marks.match_indices(m).any(|(i, _)| !marks[i + m.len()..].starts_with(|c: char| c.is_alphanumeric() || c == '_'))
    })
}

/// What follows the annotations at the start of a line: `@Tag("a") @Test fun x()` → `fun x()`.
fn without_marks(mut line: &str) -> &str {
    loop {
        let open = if line.starts_with('[') {
            0
        } else if let Some(name) = line.strip_prefix('@') {
            let end = 1 + name.find(|c: char| !(c.is_alphanumeric() || matches!(c, '_' | '.'))).unwrap_or(name.len());
            if !line[end..].starts_with('(') {
                line = line[end..].trim_start();
                continue;
            }
            end
        } else {
            return line;
        };
        let mut depth = 0;
        let close = line[open..].char_indices().find(|(_, c)| {
            depth += match c { '(' | '[' => 1, ')' | ']' => -1, _ => 0 };
            depth == 0
        });
        let Some((i, _)) = close else { return "" }; // goes on in the next line
        line = line[open + i + 1..].trim_start();
    }
}

fn cases(path: &str, text: &str) -> Vec<Case> {
    let Some(lang) = lang(path) else { return vec![] };
    let in_test_file = is_test_file(path);
    let mut found: Vec<Case> = vec![];
    let mut marks = String::new(); // attributes, decorators, annotations above the next declaration
    let comment = if matches!(lang, Lang::Python | Lang::Ruby) { "#" } else { "//" };
    for raw in text.lines() {
        let line = raw.trim();
        if line.is_empty() || line.starts_with(comment) || line.starts_with('*') || line.starts_with("/*") {
            continue;
        }
        let mark = match lang {
            Lang::Rust => line.starts_with("#["),
            Lang::Annotated => line.starts_with('@') || line.starts_with('['),
            Lang::Python | Lang::Swift => line.starts_with('@'),
            _ => false,
        };
        if mark {
            marks.push_str(line);
            marks.push('\n');
        }
        let case = |name: &str, skipped| Some(Case { name: name.into(), skipped, group: false, body: vec![] });
        let new = match lang {
            Lang::Rust => declared(line, "fn").filter(|_| {
                marks.lines().any(|m| word(&m[2..]) == "test" || m.contains("::test") || m.starts_with("#[rstest") || m.starts_with("#[test"))
            }).and_then(|n| case(n, marks.contains("#[ignore"))),
            Lang::Python => declared(line, "def").filter(|n| in_test_file && n.starts_with("test"))
                .and_then(|n| case(n, marked(lang, &marks, &["mark.skip", "unittest.skip", "@skip"]))),
            Lang::Swift => declared(line, "func").filter(|n| marked(lang, &marks, &["@Test"]) || (in_test_file && n.starts_with("test")))
                .and_then(|n| case(n, marks.contains(".disabled(") || line.contains(".disabled("))),
            Lang::Go => line.strip_prefix("func ").map(word).filter(|n| in_test_file && n.starts_with("Test")).and_then(|n| case(n, false)),
            Lang::Annotated => {
                let test = marked(lang, &marks, &["@Test", "@ParameterizedTest", "@RepeatedTest", "[Test", "[TestCase", "[Fact", "[Theory", "[TestMethod"]);
                let code = without_marks(line);
                let before = code.split('(').next().filter(|b| b.len() < code.len()).unwrap_or("").trim_end();
                let name = before.rsplit(|c: char| !(c.is_alphanumeric() || c == '_')).next().unwrap_or("");
                let name = if before.ends_with('`') { before.rsplit('`').nth(1).unwrap_or("") } else { name };
                Some(name).filter(|n| test && !n.is_empty())
                    .and_then(|n| case(n, marked(lang, &marks, &["@Disabled", "@Ignore", "[Ignore"]) || marks.contains("Skip =")))
            }
            Lang::Ruby if in_test_file => match word(line) {
                w @ ("it" | "xit" | "specify" | "test") => quoted(&line[w.len()..]).and_then(|n| case(n, w == "xit")),
                _ => declared(line, "def").filter(|n| n.starts_with("test_")).and_then(|n| case(n, false)),
            },
            Lang::Js => js_call(line).map(|(name, skipped, group)| Case { name, skipped, group, body: vec![] }),
            Lang::Ruby | Lang::Other => None,
        };
        if let Some(new) = new {
            found.push(new);
            marks.clear();
            continue;
        }
        if mark {
            continue;
        }
        if !marks.is_empty() && !line.ends_with([',', '(', ')', ']']) {
            marks.clear(); // they were for something else
        }
        if let Some(last) = found.last_mut() {
            // Directly in the test, so not `if testing.Short() { t.Skip() }`.
            if lang == Lang::Go && (raw.starts_with("\tt.Skip(") || raw.starts_with("\tt.SkipNow(")) {
                last.skipped = true;
            }
            if line.chars().any(char::is_alphanumeric) {
                last.body.push(line.to_string());
            }
        }
    }
    found
}

/// At least half of the lines are the same.
fn alike(a: &Case, b: &Case) -> bool {
    let mut count: HashMap<&str, i32> = HashMap::new();
    for l in &b.body {
        *count.entry(l).or_default() += 1;
    }
    let same = a.body.iter().filter(|l| count.get_mut(l.as_str()).is_some_and(|n| { *n -= 1; *n >= 0 })).count();
    same > 0 && same * 2 >= a.body.len().max(b.body.len())
}

/// A file as it was and as it is; None where it doesn't exist.
struct Pair {
    path: String,
    old_path: String,
    old: Option<String>,
    new: Option<String>,
}

fn lost(files: &[Pair]) -> Vec<LostTest> {
    let read: Vec<_> = files
        .iter()
        .map(|f| (f, f.old.as_deref().map(|t| cases(&f.old_path, t)).unwrap_or_default(), f.new.as_deref().map(|t| cases(&f.path, t)).unwrap_or_default()))
        .collect();
    let count = |cases: &[Case], name: &str| cases.iter().filter(|c| !c.group && c.name == name).count();

    // Tests that weren't in their file before: where a missing one may have gone.
    let mut added: Vec<&Case> = vec![];
    for (_, old, new) in &read {
        let mut seen: HashMap<&str, usize> = HashMap::new();
        for c in new.iter().filter(|c| !c.group) {
            let n = seen.entry(&c.name).or_default();
            *n += 1;
            if *n > count(old, &c.name) {
                added.push(c);
            }
        }
    }
    let mut out = vec![];
    for (f, old, new) in &read {
        let hit = |loss, name: &str| LostTest { path: f.path.clone(), loss, name: name.into() };
        let mut removed = vec![];
        let mut seen: HashMap<&str, usize> = HashMap::new();
        for c in old.iter().filter(|c| !c.group) {
            let n = seen.entry(&c.name).or_default();
            *n += 1;
            if *n <= count(new, &c.name) {
                continue;
            }
            let moved = added.iter().position(|a| a.name == c.name).or_else(|| added.iter().position(|a| alike(c, a)));
            match moved.map(|i| added.swap_remove(i)) {
                Some(there) if there.skipped && !c.skipped => removed.push(hit(TestLoss::Skipped, &there.name)),
                Some(_) => {}
                None => removed.push(hit(TestLoss::Removed, &c.name)),
            }
        }
        if f.new.is_none() && is_test_file(&f.old_path) {
            let tests = old.iter().filter(|c| !c.group).count();
            let name = |p: &str| p.rsplit('/').next().unwrap_or("").to_string();
            let elsewhere = files.iter().any(|g| g.old.is_none() && name(&g.path) == name(&f.old_path));
            if (tests > 0 && removed.iter().filter(|t| t.loss == TestLoss::Removed).count() == tests) || (tests == 0 && !elsewhere) {
                out.push(hit(TestLoss::FileDeleted, ""));
                continue;
            }
        }
        out.append(&mut removed);
        let mut names: Vec<(&str, bool)> = vec![];
        for c in new.iter().filter(|c| c.skipped) {
            let key = (c.name.as_str(), c.group);
            let skipped = |cases: &[Case]| cases.iter().filter(|o| (o.name.as_str(), o.group) == key && o.skipped).count();
            let ran = old.iter().any(|o| (o.name.as_str(), o.group) == key && !o.skipped);
            if ran && skipped(new) > skipped(old) && !names.contains(&key) {
                names.push(key);
                out.push(hit(TestLoss::Skipped, &c.name));
            }
        }
    }
    out
}

/// Whether `lost_tests` could find anything in a change of these files. Asks nobody, so it saves git's
/// work on every refresh where no code changed.
#[uniffi::export]
pub fn may_lose_tests(paths: Vec<String>) -> bool {
    paths.iter().any(|p| lang(p).is_some())
}

#[uniffi::export]
impl RepoHandle {
    /// Tests a change deletes, takes out or switches off, in the order of the files. Empty when the
    /// change is too large to read. Reads only; no AI is involved.
    pub fn lost_tests(&self, scope: ChangeScope) -> Result<Vec<LostTest>, CoreError> {
        let dir = self.workdir_path()?;
        let mut files: Vec<FileChange>;
        let (from, to) = match &scope {
            ChangeScope::Uncommitted => {
                let head = git(&dir, &["rev-parse", "-q", "--verify", "HEAD"], &[1])?.trim().to_string();
                if head.is_empty() {
                    return Ok(vec![]);
                }
                files = parse_changes(&git(&dir, &["diff", "--raw", "-z", "-M", "--no-ext-diff", "--ignore-submodules", &head], &[])?);
                (head, None)
            }
            ChangeScope::Commit { id } => {
                let parent = git(&dir, &["rev-parse", "-q", "--verify", &format!("{id}^")], &[1])?.trim().to_string();
                if parent.is_empty() {
                    return Ok(vec![]);
                }
                files = changes_between(&dir, &parent, id)?;
                (parent, Some(id.clone()))
            }
            ChangeScope::Checkpoint { id, tree } => {
                files = changes_between(&dir, id, tree)?;
                (id.clone(), Some(tree.clone()))
            }
        };
        // Only files with an old side can have lost a test.
        let code = |f: &FileChange| lang(f.old_path.as_deref().unwrap_or(&f.path)).is_some();
        if !files.iter().any(|f| f.kind != ChangeKind::Added && code(f)) {
            return Ok(vec![]);
        }
        if to.is_none() {
            // Where a test may have moved.
            let new = git(&dir, &["ls-files", "-z", "--others", "--exclude-standard"], &[])?;
            let new = new.split_terminator('\0').map(|p| FileChange { path: p.into(), old_path: None, kind: ChangeKind::Added, added: None, removed: None });
            files.extend(new);
        }
        files.retain(code);
        if files.len() > MAX_FILES {
            return Ok(vec![]);
        }

        let repo = self.repo.to_thread_local();
        let tree = |id: &str| {
            let oid = ObjectId::from_hex(id.as_bytes()).map_err(CoreError::git)?;
            repo.find_object(oid).map_err(CoreError::git)?.peel_to_tree().map_err(CoreError::git)
        };
        let old_tree = tree(&from)?;
        let new_tree = to.as_deref().map(tree).transpose()?;
        // Ok(None): not there. Err: there, but not to be read as text.
        let blob = |tree: &gix::Tree<'_>, path: &str| -> Result<Option<String>, ()> {
            let Some(entry) = tree.lookup_entry_by_path(path).map_err(drop)? else { return Ok(None) };
            if !entry.mode().is_blob() {
                return Err(());
            }
            text(&entry.object().map_err(drop)?.data).map(Some)
        };
        let mut pairs: Vec<Pair> = vec![];
        for f in files {
            if pairs.iter().any(|p| p.path == f.path) {
                continue; // a conflicted file is listed twice
            }
            let old_path = f.old_path.clone().unwrap_or_else(|| f.path.clone());
            let old = if f.kind == ChangeKind::Added { Ok(None) } else { blob(&old_tree, &old_path) };
            let new = match &new_tree {
                _ if f.kind == ChangeKind::Deleted => Ok(None),
                Some(t) => blob(t, &f.path),
                None => on_disk(&dir.join(&f.path)),
            };
            if let (Ok(old), Ok(new)) = (old, new) {
                pairs.push(Pair { path: f.path, old_path, old, new });
            }
        }
        Ok(lost(&pairs))
    }
}

fn text(data: &[u8]) -> Result<String, ()> {
    if data.len() > MAX_BYTES || data.contains(&0) { Err(()) } else { Ok(String::from_utf8_lossy(data).into_owned()) }
}

fn on_disk(path: &Path) -> Result<Option<String>, ()> {
    match fs::symlink_metadata(path) {
        Ok(m) if m.is_file() && m.len() <= MAX_BYTES as u64 => text(&fs::read(path).map_err(drop)?).map(Some),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        _ => Err(()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn found(path: &str, text: &str) -> Vec<(String, bool)> {
        cases(path, text).into_iter().map(|c| (c.name, c.skipped)).collect()
    }

    fn names(list: &[(&str, bool)]) -> Vec<(String, bool)> {
        list.iter().map(|(n, s)| (n.to_string(), *s)).collect()
    }

    #[test]
    fn finds_tests_in_each_language() {
        let rust = "#[test]\nfn a() {\n    x();\n}\n#[tokio::test(flavor = \"x\")]\n#[ignore]\nasync fn b() {}\n#[derive(Debug)]\nstruct S;\nfn helper() {}\n// #[test]\n// fn off() {}\n#[inline]\npub fn latest() {}\n";
        assert_eq!(found("src/lib.rs", rust), names(&[("a", false), ("b", true)]));
        let py = "import pytest\n\ndef test_a():\n    assert 1\n\n@pytest.mark.skip(reason=\"x\")\ndef test_b():\n    pass\n\n@pytest.mark.skipif(win, reason='x')\nasync def test_c():\n    pass\n\n# def test_off():\ndef helper(): pass\n";
        assert_eq!(found("tests/test_x.py", py), names(&[("test_a", false), ("test_b", true), ("test_c", false)]));
        assert_eq!(found("src/x.py", py), []);
        let js = "describe('cart', () => {\n  it('adds', () => {})\n  it.skip(\"removes\", async () => {})\n  xit(`counts`, f)\n  test.each([1, 2])('n %d', f)\n  // it('off')\n  items.forEach(f)\n  submit('x')\n})\n";
        assert_eq!(found("a.test.ts", js), names(&[("cart", false), ("adds", false), ("removes", true), ("counts", true), ("n %d", false)]));
        let swift = "@Test func a() async {}\n@Test(.disabled(\"later\"))\nfunc b() {}\nfunc testC() {}\nfunc helper() {}\n";
        assert_eq!(found("App/Tests/XTests.swift", swift), names(&[("a", false), ("b", true), ("testC", false)]));
        let go = "func TestA(t *testing.T) {\n\tif testing.Short() {\n\t\tt.Skip()\n\t}\n}\nfunc TestB(t *testing.T) {\n\tt.Skip(\"x\")\n}\nfunc helper() {}\n";
        assert_eq!(found("a_test.go", go), names(&[("TestA", false), ("TestB", true)]));
        let java = "class T {\n  @Test\n  void adds() {\n    f(1);\n  }\n  @Disabled(\"x\")\n  @Test\n  public void removes() {}\n  @Before\n  void setup() {}\n}\n";
        assert_eq!(found("TTest.java", java), names(&[("adds", false), ("removes", true)]));
        assert_eq!(found("ATests.cs", "[Fact]\npublic void Adds() {}\n[Fact(Skip = \"x\")]\npublic async Task Removes() {}\n"), names(&[("Adds", false), ("Removes", true)]));
        assert_eq!(found("a.kt", "@Test\nfun `adds two`() {\n}\n@Test fun one() {}\n"), names(&[("adds two", false), ("one", false)]));
        assert_eq!(found("spec/a_spec.rb", "it 'adds' do\nend\nxit 'removes' do\nend\n"), names(&[("adds", false), ("removes", true)]));
    }

    #[test]
    fn knows_test_files_by_name() {
        for p in ["tests/a.rs", "src/__tests__/a.js", "a.test.ts", "a.spec.tsx", "x/a_test.go", "test_a.py", "App/ATests.swift", "ATest.java"] {
            assert!(is_test_file(p), "{p}");
        }
        for p in ["src/latest.rs", "contest/a.py", "attestation.go", "src/a.ts"] {
            assert!(!is_test_file(p), "{p}");
        }
    }
}

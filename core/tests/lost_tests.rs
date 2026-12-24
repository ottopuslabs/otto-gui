//! Tests that a change deletes, takes out or switches off.

mod common;

use std::fs;

use common::{commit_file, fresh_repo, git, git_out};
use otto_core::{ChangeScope, RepoHandle, TestLoss};

const CART: &str = "def test_total():\n    cart = make()\n    cart.add(1)\n    assert total(cart) == 90\n\n\
                    def test_empty():\n    cart = make()\n    assert total(cart) == 0\n";

fn lost(repo: &RepoHandle, scope: ChangeScope) -> Vec<(String, TestLoss, String)> {
    repo.lost_tests(scope).unwrap().into_iter().map(|t| (t.path, t.loss, t.name)).collect()
}

fn hit(path: &str, loss: TestLoss, name: &str) -> (String, TestLoss, String) {
    (path.into(), loss, name.into())
}

#[test]
fn deleted_removed_and_skipped_tests_are_found() {
    let tmp = fresh_repo("lost-found");
    fs::create_dir_all(tmp.join("tests")).unwrap();
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    assert_eq!(lost(&repo, ChangeScope::Uncommitted), [], "before the first commit");
    commit_file(&tmp, "tests/test_cart.py", CART, "cart");
    commit_file(&tmp, "tests/test_gone.py", "def test_x():\n    assert f(1)\n", "gone");
    commit_file(&tmp, "tests/check.c", "int main() {}\n", "unread language");
    commit_file(&tmp, "tests/data.json", "{}\n", "data");
    commit_file(&tmp, "app.test.ts", "describe('app', () => {\n  it('runs', () => { go() })\n})\n", "ts");
    let cp = repo.create_checkpoint("cp".into()).unwrap();
    assert_eq!(lost(&repo, ChangeScope::Uncommitted), []);
    git(&tmp, &["config", "otto.ai", "false"]); // no AI is involved

    fs::write(tmp.join("tests/test_cart.py"), CART.split("\n\n").nth(1).unwrap()).unwrap();
    fs::write(tmp.join("app.test.ts"), "describe.skip('app', () => {\n  it('runs', () => { go() })\n})\n").unwrap();
    for gone in ["tests/test_gone.py", "tests/check.c", "tests/data.json"] {
        fs::remove_file(tmp.join(gone)).unwrap();
    }
    git(&tmp, &["add", "tests/test_gone.py"]); // staged or not
    let all = [
        hit("app.test.ts", TestLoss::Skipped, "app"),
        hit("tests/check.c", TestLoss::FileDeleted, ""),
        hit("tests/test_cart.py", TestLoss::Removed, "test_total"),
        hit("tests/test_gone.py", TestLoss::FileDeleted, ""),
    ];
    assert_eq!(lost(&repo, ChangeScope::Uncommitted), all);

    // The same from a checkpoint and in a commit.
    let tree = repo.checkpoint_changes(cp.id.clone()).unwrap().tree;
    assert_eq!(lost(&repo, ChangeScope::Checkpoint { id: cp.id, tree }), all);
    git(&tmp, &["add", "-A"]);
    git(&tmp, &["commit", "-q", "-m", "agent"]);
    assert_eq!(lost(&repo, ChangeScope::Uncommitted), []);
    let head = git_out(&tmp, &["rev-parse", "HEAD"]).trim().to_string();
    assert_eq!(lost(&repo, ChangeScope::Commit { id: head }), all);
    let root = git_out(&tmp, &["rev-list", "--max-parents=0", "HEAD"]).trim().to_string();
    assert_eq!(lost(&repo, ChangeScope::Commit { id: root }), []);
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn moved_renamed_and_stricter_tests_are_fine() {
    let tmp = fresh_repo("lost-fine");
    commit_file(&tmp, "test_cart.py", CART, "cart");
    commit_file(&tmp, "test_old.py", "def test_x():\n    a = f(1)\n    assert a\n", "old");
    commit_file(&tmp, "test_same.c", "int main() {}\n", "c");
    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    // One renamed, one stricter, one added already skipped.
    fs::write(
        tmp.join("test_cart.py"),
        CART.replace("test_total", "test_total_with_tax").replace("== 0\n", "== 0\n    assert not cart\n")
            + "\n@pytest.mark.skip\ndef test_new():\n    pass\n",
    )
    .unwrap();
    // Moved to files git doesn't know yet.
    fs::create_dir(tmp.join("unit")).unwrap();
    fs::remove_file(tmp.join("test_old.py")).unwrap();
    fs::write(tmp.join("unit/test_new.py"), "import x\n\ndef test_x():\n    a = f(1)\n    assert a\n").unwrap();
    fs::rename(tmp.join("test_same.c"), tmp.join("unit/test_same.c")).unwrap();
    assert_eq!(lost(&repo, ChangeScope::Uncommitted), []);

    // Moved, and switched off on the way.
    fs::write(tmp.join("unit/test_new.py"), "@pytest.mark.skip\ndef test_x():\n    a = f(1)\n    assert a\n").unwrap();
    assert_eq!(lost(&repo, ChangeScope::Uncommitted), [hit("test_old.py", TestLoss::Skipped, "test_x")]);
    // Taken out of the comments' way: a commented-out test is gone.
    fs::write(tmp.join("test_cart.py"), CART.replace("def test_empty", "# def test_empty")).unwrap();
    assert!(lost(&repo, ChangeScope::Uncommitted).contains(&hit("test_cart.py", TestLoss::Removed, "test_empty")));
    fs::remove_dir_all(&tmp).unwrap();
}

#[test]
fn only_code_can_lose_tests() {
    let may = |paths: &[&str]| otto_core::may_lose_tests(paths.iter().map(|p| p.to_string()).collect());
    assert!(may(&["README.md", "src/a.rs"]));
    assert!(!may(&["README.md", "notes.txt"]) && !may(&[]));
}

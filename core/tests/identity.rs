//! On its own, in its own process: it points git's global config at a temporary file.

use std::{fs, process::Command};

use graft_core::RepoHandle;

#[test]
fn switching_the_identity_never_copies_it_to_other_repositories() {
    let tmp = std::env::temp_dir().join(format!("graft-identity-{}", std::process::id()));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).unwrap();
    let global = tmp.join("global");
    // SAFETY: the only test in this process, before any thread or git is started.
    unsafe { std::env::set_var("GIT_CONFIG_GLOBAL", &global) };
    let git = |args: &[&str]| String::from_utf8(Command::new("git").args(args).current_dir(&tmp).output().unwrap().stdout).unwrap().trim().to_string();
    git(&["init", "-q"]);
    git(&["config", "--global", "user.name", "Home"]);
    git(&["config", "--global", "user.email", "me@home.org"]);
    git(&["config", "user.name", "Work"]);
    git(&["config", "user.email", "me@work.com"]);

    let repo = RepoHandle::open(tmp.display().to_string()).unwrap();
    let id = repo.identity().unwrap();
    assert_eq!((id.email.as_str(), id.local, id.shared_email.as_str()), ("me@work.com", true, "me@home.org"));

    // Back to the shared identity: the override goes, the shared one is as it was.
    repo.set_identity(id.shared_name, id.shared_email, false).unwrap();
    assert_eq!(git(&["config", "--global", "user.email"]), "me@home.org");
    assert_eq!(git(&["config", "--local", "user.email"]), "");
    assert_eq!(repo.identity().unwrap().email, "me@home.org");

    // An identity that comes from an included file is in use already: saving it writes nothing.
    fs::write(tmp.join("work.inc"), "[user]\n\tname = Inc\n\temail = me@inc.com\n").unwrap();
    git(&["config", "--global", "include.path", tmp.join("work.inc").to_str().unwrap()]);
    let before = fs::read_to_string(&global).unwrap();
    let id = repo.identity().unwrap();
    assert_eq!((id.email.as_str(), id.local), ("me@inc.com", false));
    repo.set_identity(id.name, id.email, false).unwrap();
    assert_eq!(fs::read_to_string(&global).unwrap(), before);

    // A real change of the shared identity is written.
    git(&["config", "--global", "--unset", "include.path"]);
    repo.set_identity("Home".into(), "new@home.org".into(), false).unwrap();
    assert_eq!(git(&["config", "--global", "user.email"]), "new@home.org");
    fs::remove_dir_all(&tmp).unwrap();
}

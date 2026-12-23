//! AI agents through the user's installed CLIs (`claude`, `codex`): their own login is used,
//! the app never sees a token. Each call is one headless, tool-less request that must answer
//! with JSON matching a schema.

use std::{
    io::{Read, Write},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::OnceLock,
    thread,
    time::{Duration, Instant},
};

use serde_json::Value;

use crate::{CoreError, ops::git};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum AgentKind {
    /// Claude Code: `claude -p` with structured output.
    Claude,
    /// OpenAI Codex CLI: `codex exec`.
    Codex,
    /// Any command that reads the prompt on stdin and prints the JSON answer on stdout.
    /// The schema is passed in OTTO_SCHEMA. Used by tests; also a hook for local models.
    Custom { command: String },
}

pub const TIMEOUT: Duration = Duration::from_secs(120);

/// Files never sent to an agent, in addition to `.ottoignore` at the repository root. Same syntax.
const DENY: &str = ".env\n.env.*\n*.pem\n*.key\n*.p12\nid_rsa*\nid_ed25519*\nsecrets/\n.npmrc\n.netrc";

/// The pattern in `patterns` (.gitignore syntax) that excludes `path`, if any: the last one that
/// matches decides, and an excluded folder takes everything in it along. Letter case is ignored,
/// since sending too little is the safe mistake.
fn excluded_by(patterns: &str, path: &str) -> Option<String> {
    let patterns: Vec<_> = patterns.lines().filter_map(gix::glob::parse).collect();
    let folders = path.match_indices('/').map(|(i, _)| (&path[..i], true));
    folders.chain([(path, false)]).find_map(|(part, is_dir)| {
        let name = part.rfind('/').map(|i| i + 1);
        let last = patterns.iter().rev().find(|p| {
            p.matches_repo_relative_path(part.into(), name, Some(is_dir), gix::glob::pattern::Case::Fold, gix::glob::wildmatch::Mode::NO_MATCH_SLASH_LITERAL)
        })?;
        (!last.is_negative()).then(|| last.to_string())
    })
}

fn agent_err(msg: impl Into<String>) -> CoreError {
    CoreError::Agent { msg: msg.into() }
}

/// PATH as the user's login shell sets it: apps started from Finder get a minimal PATH, while
/// `claude`, git-lfs, gpg and what hooks run usually live under nvm or Homebrew.
pub(crate) fn user_path() -> &'static str {
    static PATH: OnceLock<String> = OnceLock::new();
    PATH.get_or_init(|| {
        let inherited = std::env::var("PATH").unwrap_or_default();
        if cfg!(windows) {
            return inherited;
        }
        let shell = std::env::var("SHELL").unwrap_or_else(|_| "/bin/zsh".into());
        // Every write waits for this once, so a shell setup that hangs must not hang Otto.
        let (send, receive) = std::sync::mpsc::channel();
        thread::spawn(move || {
            let out = Command::new(shell)
                .args(["-ilc", "printf '\\n__OTTO_PATH__%s' \"$PATH\""])
                .stdin(Stdio::null())
                .stderr(Stdio::null())
                .output();
            let _ = send.send(out.ok());
        });
        receive
            .recv_timeout(Duration::from_secs(5))
            .ok()
            .flatten()
            .and_then(|o| String::from_utf8_lossy(&o.stdout).rsplit_once("__OTTO_PATH__").map(|(_, p)| p.trim().to_string()))
            .filter(|p| !p.is_empty())
            .map(|p| format!("{p}:{inherited}"))
            .unwrap_or(inherited)
    })
}

pub(crate) fn find(binary: &str) -> Option<PathBuf> {
    which::which_in(binary, Some(user_path()), std::env::temp_dir()).ok()
}

/// Agents installed on this machine, Claude first.
#[uniffi::export]
pub fn available_agents() -> Vec<AgentKind> {
    [("claude", AgentKind::Claude), ("codex", AgentKind::Codex)]
        .into_iter()
        .filter(|(bin, _)| find(bin).is_some())
        .map(|(_, a)| a)
        .collect()
}

/// Refuses if AI is off for this repository (`git config otto.ai false`) or any path is
/// on the deny list / in `.ottoignore`.
pub(crate) fn guard(workdir: &Path, paths: &[&str]) -> Result<(), CoreError> {
    if git(workdir, &["config", "--bool", "otto.ai"], &[1])?.trim() == "false" {
        return Err(CoreError::coded("ai_off", &[], "AI is turned off for this repository (git config otto.ai false)"));
    }
    let extra = ottoignore(workdir);
    for path in paths {
        if let Some(p) = excluded(&extra, path) {
            return Err(CoreError::coded("ai_excluded", &[path, &p], format!("{path} is excluded from AI ({p})")));
        }
    }
    Ok(())
}

pub(crate) fn ottoignore(workdir: &Path) -> String {
    std::fs::read_to_string(workdir.join(".ottoignore")).unwrap_or_default()
}

/// The pattern that keeps `path` from agents, if any: a built-in one, or one in `ottoignore`.
pub(crate) fn excluded(ottoignore: &str, path: &str) -> Option<String> {
    excluded_by(DENY, path).or_else(|| excluded_by(ottoignore, path))
}

/// Sends `prompt` to `agent` and returns its JSON answer, which the agent is asked to shape by `schema`.
pub(crate) fn ask(agent: &AgentKind, prompt: &str, schema: &Value) -> Result<Value, CoreError> {
    ask_with_timeout(agent, prompt, schema, TIMEOUT)
}

pub(crate) fn ask_with_timeout(agent: &AgentKind, prompt: &str, schema: &Value, timeout: Duration) -> Result<Value, CoreError> {
    // Empty scratch dir: no CLAUDE.md / AGENTS.md or repository files leak into the request.
    let scratch = tempdir()?;
    let schema_text = schema.to_string();
    let missing = |b: &str| CoreError::coded("agent_missing", &[b], format!("`{b}` was not found. Install it and sign in, then try again."));
    let out_file = scratch.join("answer.json");
    let mut cmd = match agent {
        AgentKind::Claude => {
            let mut c = Command::new(find("claude").ok_or_else(|| missing("claude"))?);
            c.args(["-p", "--output-format", "json", "--tools", "", "--no-session-persistence", "--strict-mcp-config", "--json-schema", &schema_text]);
            c
        }
        // ponytail: codex flags follow its documented `exec` interface but weren't run here
        // (the local install was broken); verify with `codex exec --help` when it's available.
        AgentKind::Codex => {
            let schema_file = scratch.join("schema.json");
            std::fs::write(&schema_file, &schema_text).map_err(|e| agent_err(e.to_string()))?;
            let mut c = Command::new(find("codex").ok_or_else(|| missing("codex"))?);
            c.args(["exec", "--skip-git-repo-check", "--sandbox", "read-only", "--output-schema"])
                .arg(&schema_file)
                .arg("--output-last-message")
                .arg(&out_file)
                .arg("-");
            c
        }
        AgentKind::Custom { command } => {
            let mut c = Command::new(command);
            c.env("OTTO_SCHEMA", &schema_text);
            c
        }
    };
    cmd.current_dir(&scratch)
        .env("PATH", user_path())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = cmd.spawn().map_err(|e| agent_err(format!("could not start the agent: {e}")))?;

    let mut stdin = child.stdin.take().unwrap();
    let prompt_owned = prompt.to_string();
    let writer = thread::spawn(move || stdin.write_all(prompt_owned.as_bytes()));
    let reader = |mut pipe: Box<dyn Read + Send>| {
        thread::spawn(move || {
            let mut s = String::new();
            let _ = pipe.read_to_string(&mut s);
            s
        })
    };
    let stdout = reader(Box::new(child.stdout.take().unwrap()));
    let stderr = reader(Box::new(child.stderr.take().unwrap()));

    let start = Instant::now();
    let status = loop {
        if let Some(status) = child.try_wait().map_err(|e| agent_err(e.to_string()))? {
            break status;
        }
        if start.elapsed() > timeout {
            let _ = child.kill();
            let _ = child.wait();
            let _ = std::fs::remove_dir_all(&scratch);
            return Err(CoreError::coded("agent_timeout", &[&timeout.as_secs().to_string()], format!("The agent didn't answer within {} seconds", timeout.as_secs())));
        }
        thread::sleep(Duration::from_millis(50));
    };
    let _ = writer.join();
    let (out, err) = (stdout.join().unwrap_or_default(), stderr.join().unwrap_or_default());
    let answer_file = std::fs::read_to_string(&out_file).ok();
    let _ = std::fs::remove_dir_all(&scratch);
    if !status.success() {
        // Claude says why in its JSON answer, also when it exits with an error.
        let answer = serde_json::from_str::<Value>(out.trim()).ok();
        let said = answer.as_ref().and_then(|v| v["result"].as_str()).unwrap_or(out.trim());
        let detail = if err.trim().is_empty() { said } else { err.trim() };
        return Err({ let d: String = detail.chars().take(500).collect(); CoreError::coded("agent_failed", &[&d], format!("The agent failed: {d}")) });
    }
    parse_answer(agent, &out, answer_file.as_deref())
}

fn parse_answer(agent: &AgentKind, stdout: &str, answer_file: Option<&str>) -> Result<Value, CoreError> {
    let bad = |what: &str| agent_err(format!("The agent's answer was not valid JSON ({what})"));
    match agent {
        AgentKind::Claude => {
            let envelope: Value = serde_json::from_str(stdout).map_err(|_| bad("envelope"))?;
            if envelope["is_error"] == Value::Bool(true) {
                return Err(agent_err(format!("Claude: {}", envelope["result"].as_str().unwrap_or("request failed"))));
            }
            match &envelope["structured_output"] {
                Value::Null => envelope["result"].as_str().and_then(extract_json).ok_or_else(|| bad("result")),
                v => Ok(v.clone()),
            }
        }
        AgentKind::Codex => answer_file.and_then(extract_json).ok_or_else(|| bad("last message")),
        AgentKind::Custom { .. } => extract_json(stdout).ok_or_else(|| bad("stdout")),
    }
}

/// The JSON object in `text`, tolerating ```json fences or prose around it.
fn extract_json(text: &str) -> Option<Value> {
    serde_json::from_str(text.trim()).ok().or_else(|| {
        let (start, end) = (text.find('{')?, text.rfind('}')?);
        serde_json::from_str(&text[start..=end]).ok()
    })
}

fn tempdir() -> Result<PathBuf, CoreError> {
    use std::sync::atomic::{AtomicU64, Ordering};
    static N: AtomicU64 = AtomicU64::new(0);
    let dir = std::env::temp_dir().join(format!("otto-agent-{}-{}", std::process::id(), N.fetch_add(1, Ordering::Relaxed)));
    std::fs::create_dir_all(&dir).map_err(|e| agent_err(e.to_string()))?;
    Ok(dir)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn script(name: &str, body: &str) -> String {
        let path = std::env::temp_dir().join(format!("otto-fake-{name}-{}.sh", std::process::id()));
        std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        path.display().to_string()
    }

    #[test]
    fn custom_agent_gets_prompt_and_schema_and_answers() {
        // Echo back the prompt and the schema's title, wrapped in a code fence like a chatty model.
        let cmd = script("echo", r#"p=$(cat); printf '```json\n{"prompt":"%s","title":%s}\n```' "$p" "$(echo "$OTTO_SCHEMA" | sed 's/.*"title":\("[^"]*"\).*/\1/')""#);
        let schema = serde_json::json!({"title": "t1", "type": "object"});
        let v = ask(&AgentKind::Custom { command: cmd }, "hello", &schema).unwrap();
        assert_eq!(v, serde_json::json!({"prompt": "hello", "title": "t1"}));
    }

    #[test]
    fn failures_and_timeouts_are_reported() {
        let schema = serde_json::json!({});
        let fail = script("fail", "echo 'not signed in' >&2; exit 3");
        let e = ask(&AgentKind::Custom { command: fail }, "x", &schema).unwrap_err().to_string();
        assert!(e.contains("not signed in"), "{e}");

        let expired = script("expired", r#"echo '{"cost":0,"is_error":true,"result":"Run claude auth login"}'; exit 1"#);
        let e = ask(&AgentKind::Custom { command: expired }, "x", &schema).unwrap_err().to_string();
        assert_eq!(e, "The agent failed: Run claude auth login");

        let junk = script("junk", "echo 'sorry, no json'");
        assert!(ask(&AgentKind::Custom { command: junk }, "x", &schema).unwrap_err().to_string().contains("not valid JSON"));

        let slow = script("slow", "sleep 5; echo '{}'");
        let started = Instant::now();
        let e = ask_with_timeout(&AgentKind::Custom { command: slow }, "x", &schema, Duration::from_millis(300)).unwrap_err();
        assert!(e.to_string().contains("didn't answer") && started.elapsed() < Duration::from_secs(3));
    }

    #[test]
    fn claude_envelope_parsing() {
        let ok = r#"{"type":"result","is_error":false,"result":"{\"a\":1}","structured_output":{"a":1}}"#;
        assert_eq!(parse_answer(&AgentKind::Claude, ok, None).unwrap(), serde_json::json!({"a": 1}));
        let text_only = r#"{"is_error":false,"result":"Here: {\"a\":2}"}"#;
        assert_eq!(parse_answer(&AgentKind::Claude, text_only, None).unwrap(), serde_json::json!({"a": 2}));
        let err = r#"{"is_error":true,"result":"Credit balance is too low"}"#;
        assert!(parse_answer(&AgentKind::Claude, err, None).unwrap_err().to_string().contains("Credit balance"));
    }

    #[test]
    fn guard_blocks_secrets_ottoignore_and_disabled_repos() {
        let dir = std::env::temp_dir().join(format!("otto-guard-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        git(&dir, &["init", "-q"], &[]).unwrap();
        assert!(guard(&dir, &["src/main.rs", "README.md"]).is_ok());
        for secret in [".env", "config/.env.production", "certs/server.pem", "deploy/secrets/token.txt"] {
            assert!(guard(&dir, &[secret]).is_err(), "{secret} must be blocked");
        }
        std::fs::write(dir.join(".ottoignore"), "# company code\ninternal/**\n*.sql\n").unwrap();
        assert!(guard(&dir, &["internal/billing.rs"]).is_err());
        assert!(guard(&dir, &["db/schema.sql"]).is_err());
        assert!(guard(&dir, &["src/internal.rs"]).is_ok());
        // Folders, written every way .gitignore takes them, cover what is in them at any depth.
        for folder in ["internal/", "internal", "/internal", "**/internal/"] {
            std::fs::write(dir.join(".ottoignore"), folder).unwrap();
            assert!(guard(&dir, &["internal/deep/billing.rs"]).is_err(), "{folder}");
            assert!(guard(&dir, &["src/internals.rs"]).is_ok(), "{folder}");
        }
        std::fs::write(dir.join(".ottoignore"), "docs/*\n!docs/public.md\n!.env\n").unwrap();
        assert!(guard(&dir, &["docs/plan.md"]).is_err());
        assert!(guard(&dir, &["docs/public.md"]).is_ok());
        assert!(guard(&dir, &[".env"]).is_err(), "the built-in list can't be switched off");
        assert!(guard(&dir, &["certs/Server.PEM"]).is_err());
        git(&dir, &["config", "otto.ai", "false"], &[]).unwrap();
        assert!(guard(&dir, &["src/main.rs"]).unwrap_err().to_string().contains("turned off"));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// Real round trip through the installed `claude` and the user's login. Run by hand:
    /// `cargo test -p otto-core real_claude -- --ignored`
    #[test]
    #[ignore]
    fn real_claude_round_trip() {
        assert!(available_agents().contains(&AgentKind::Claude), "claude not found on the login-shell PATH");
        let schema = serde_json::json!({"type":"object","properties":{"word":{"type":"string"}},"required":["word"]});
        let v = ask(&AgentKind::Claude, "Answer with word = \"otto\".", &schema).unwrap();
        assert_eq!(v["word"], "otto");
    }
}

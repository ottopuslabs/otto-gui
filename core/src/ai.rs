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
    /// The schema is passed in STRAND_SCHEMA. Used by tests; also a hook for local models.
    Custom { command: String },
}

pub const TIMEOUT: Duration = Duration::from_secs(120);

/// Files never sent to an agent, in addition to `.strandignore` at the repository root.
const DENY: &[&str] = &["**/.env", "**/.env.*", "**/*.pem", "**/*.key", "**/*.p12", "**/id_rsa*", "**/id_ed25519*", "**/secrets/**", "**/.npmrc", "**/.netrc"];

fn agent_err(msg: impl Into<String>) -> CoreError {
    CoreError::Agent { msg: msg.into() }
}

/// PATH as the user's login shell sets it: apps started from Finder get a minimal PATH,
/// while `claude` usually lives under nvm or Homebrew.
fn user_path() -> &'static str {
    static PATH: OnceLock<String> = OnceLock::new();
    PATH.get_or_init(|| {
        let inherited = std::env::var("PATH").unwrap_or_default();
        if cfg!(windows) {
            return inherited;
        }
        let shell = std::env::var("SHELL").unwrap_or_else(|_| "/bin/zsh".into());
        Command::new(shell)
            .args(["-ilc", "printf '\\n__STRAND_PATH__%s' \"$PATH\""])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output()
            .ok()
            .and_then(|o| String::from_utf8_lossy(&o.stdout).rsplit_once("__STRAND_PATH__").map(|(_, p)| p.trim().to_string()))
            .filter(|p| !p.is_empty())
            .map(|p| format!("{p}:{inherited}"))
            .unwrap_or(inherited)
    })
}

fn find(binary: &str) -> Option<PathBuf> {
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

/// Refuses if AI is off for this repository (`git config strand.ai false`) or any path is
/// on the deny list / in `.strandignore`.
pub(crate) fn guard(workdir: &Path, paths: &[&str]) -> Result<(), CoreError> {
    if git(workdir, &["config", "--bool", "strand.ai"], &[1])?.trim() == "false" {
        return Err(agent_err("AI is turned off for this repository (git config strand.ai false)"));
    }
    let extra = std::fs::read_to_string(workdir.join(".strandignore")).unwrap_or_default();
    let patterns: Vec<String> = DENY
        .iter()
        .map(|p| p.to_string())
        .chain(extra.lines().map(str::trim).filter(|l| !l.is_empty() && !l.starts_with('#')).map(|l| {
            // .gitignore-like: a pattern without a slash matches at any depth.
            if l.contains('/') { l.trim_start_matches('/').to_string() } else { format!("**/{l}") }
        }))
        .collect();
    let mode = gix::glob::wildmatch::Mode::NO_MATCH_SLASH_LITERAL;
    for path in paths {
        if let Some(p) = patterns.iter().find(|p| gix::glob::wildmatch(p.as_str().into(), (*path).into(), mode)) {
            return Err(agent_err(format!("{path} is excluded from AI ({p})")));
        }
    }
    Ok(())
}

/// Sends `prompt` to `agent` and returns its JSON answer, which the agent is asked to shape by `schema`.
pub(crate) fn ask(agent: &AgentKind, prompt: &str, schema: &Value) -> Result<Value, CoreError> {
    ask_with_timeout(agent, prompt, schema, TIMEOUT)
}

pub(crate) fn ask_with_timeout(agent: &AgentKind, prompt: &str, schema: &Value, timeout: Duration) -> Result<Value, CoreError> {
    // Empty scratch dir: no CLAUDE.md / AGENTS.md or repository files leak into the request.
    let scratch = tempdir()?;
    let schema_text = schema.to_string();
    let missing = |b: &str| agent_err(format!("`{b}` was not found. Install it and sign in, then try again."));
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
            c.env("STRAND_SCHEMA", &schema_text);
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
            return Err(agent_err(format!("The agent didn't answer within {} seconds", timeout.as_secs())));
        }
        thread::sleep(Duration::from_millis(50));
    };
    let _ = writer.join();
    let (out, err) = (stdout.join().unwrap_or_default(), stderr.join().unwrap_or_default());
    let answer_file = std::fs::read_to_string(&out_file).ok();
    let _ = std::fs::remove_dir_all(&scratch);
    if !status.success() {
        let detail = if err.trim().is_empty() { out.trim() } else { err.trim() };
        return Err(agent_err(format!("The agent failed: {}", detail.chars().take(500).collect::<String>())));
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
    let dir = std::env::temp_dir().join(format!("strand-agent-{}-{}", std::process::id(), N.fetch_add(1, Ordering::Relaxed)));
    std::fs::create_dir_all(&dir).map_err(|e| agent_err(e.to_string()))?;
    Ok(dir)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn script(name: &str, body: &str) -> String {
        let path = std::env::temp_dir().join(format!("strand-fake-{name}-{}.sh", std::process::id()));
        std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        path.display().to_string()
    }

    #[test]
    fn custom_agent_gets_prompt_and_schema_and_answers() {
        // Echo back the prompt and the schema's title, wrapped in a code fence like a chatty model.
        let cmd = script("echo", r#"p=$(cat); printf '```json\n{"prompt":"%s","title":%s}\n```' "$p" "$(echo "$STRAND_SCHEMA" | sed 's/.*"title":\("[^"]*"\).*/\1/')""#);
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
    fn guard_blocks_secrets_strandignore_and_disabled_repos() {
        let dir = std::env::temp_dir().join(format!("strand-guard-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        git(&dir, &["init", "-q"], &[]).unwrap();
        assert!(guard(&dir, &["src/main.rs", "README.md"]).is_ok());
        for secret in [".env", "config/.env.production", "certs/server.pem", "deploy/secrets/token.txt"] {
            assert!(guard(&dir, &[secret]).is_err(), "{secret} must be blocked");
        }
        std::fs::write(dir.join(".strandignore"), "# company code\ninternal/**\n*.sql\n").unwrap();
        assert!(guard(&dir, &["internal/billing.rs"]).is_err());
        assert!(guard(&dir, &["db/schema.sql"]).is_err());
        assert!(guard(&dir, &["src/internal.rs"]).is_ok());
        git(&dir, &["config", "strand.ai", "false"], &[]).unwrap();
        assert!(guard(&dir, &["src/main.rs"]).unwrap_err().to_string().contains("turned off"));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// Real round trip through the installed `claude` and the user's login. Run by hand:
    /// `cargo test -p strand-core real_claude -- --ignored`
    #[test]
    #[ignore]
    fn real_claude_round_trip() {
        assert!(available_agents().contains(&AgentKind::Claude), "claude not found on the login-shell PATH");
        let schema = serde_json::json!({"type":"object","properties":{"word":{"type":"string"}},"required":["word"]});
        let v = ask(&AgentKind::Claude, "Answer with word = \"strand\".", &schema).unwrap();
        assert_eq!(v["word"], "strand");
    }
}

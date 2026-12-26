//! AI agents through the user's installed CLIs (`claude`, `codex`), signed in there or with an API
//! key the user gave Otto. Each call is one headless, tool-less request that must answer
//! with JSON matching a schema.

use std::{
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::OnceLock,
    thread,
    time::Duration,
};

use serde_json::Value;

use crate::{
    CoreError,
    ops::git,
    process::{self, Ended, StopSignal},
};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum AgentKind {
    /// Claude Code: `claude -p` with structured output.
    Claude { setup: AgentSetup },
    /// OpenAI Codex CLI: `codex exec`.
    Codex { setup: AgentSetup },
    /// Any command that reads the prompt on stdin and prints the JSON answer on stdout.
    /// The schema is passed in OTTO_SCHEMA. Used by tests; also a hook for local models.
    Custom { command: String },
}

/// How the user wants an agent to work. What is empty is left to the CLI and its own settings.
#[derive(Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct AgentSetup {
    pub model: String,
    /// How much the agent reasons, one of the model's `efforts`.
    pub effort: String,
    /// Used instead of the CLI's sign-in.
    pub api_key: String,
}

impl std::fmt::Debug for AgentSetup {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        let key = if self.api_key.is_empty() { "none" } else { "hidden" };
        f.debug_struct("AgentSetup").field("model", &self.model).field("effort", &self.effort).field("api_key", &key).finish()
    }
}

impl AgentKind {
    fn setup(&self) -> Option<&AgentSetup> {
        match self {
            Self::Claude { setup } | Self::Codex { setup } => Some(setup),
            Self::Custom { .. } => None,
        }
    }

    /// The CLI's program; None for a custom command.
    fn binary(&self) -> Option<&'static str> {
        match self {
            Self::Claude { .. } => Some("claude"),
            Self::Codex { .. } => Some("codex"),
            Self::Custom { .. } => None,
        }
    }
}

/// A model an agent can be told to use.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AgentModel {
    /// What the CLI calls it.
    pub id: String,
    pub name: String,
    /// The reasoning levels it takes, from the quickest up.
    pub efforts: Vec<String>,
}

/// The levels Otto offers. Others hand work to more agents or go on for hours, and Otto waits for one answer.
const EFFORTS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];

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
    [AgentKind::Claude { setup: AgentSetup::default() }, AgentKind::Codex { setup: AgentSetup::default() }]
        .into_iter()
        .filter(|a| a.binary().and_then(find).is_some())
        .collect()
}

/// The models to offer for `agent`; empty when it can't say. Codex is asked, which takes a moment.
/// Claude Code has no such list, but names for the newest model of each family.
#[uniffi::export]
pub fn agent_models(agent: AgentKind) -> Vec<AgentModel> {
    match agent {
        AgentKind::Claude { .. } => [("fable", "Fable"), ("opus", "Opus"), ("sonnet", "Sonnet"), ("haiku", "Haiku")]
            .map(|(id, name)| AgentModel { id: id.into(), name: name.into(), efforts: EFFORTS.map(String::from).into() })
            .into(),
        AgentKind::Codex { .. } => find("codex").map(codex_models).unwrap_or_default(),
        AgentKind::Custom { .. } => vec![],
    }
}

fn codex_models(program: PathBuf) -> Vec<AgentModel> {
    let mut cmd = Command::new(program);
    cmd.args(["debug", "models"]).current_dir(std::env::temp_dir()).env("PATH", user_path());
    match process::run(&mut cmd, "", Some(Duration::from_secs(20)), &StopSignal::new()) {
        Ok(Ended::Done(o)) if o.status.success() => parse_models(&String::from_utf8_lossy(&o.stdout)),
        _ => vec![],
    }
}

fn parse_models(catalog: &str) -> Vec<AgentModel> {
    let catalog: Value = serde_json::from_str(catalog).unwrap_or_default();
    let models = catalog["models"].as_array().map(Vec::as_slice).unwrap_or_default();
    let listed = models.iter().filter(|m| m["visibility"] == "list");
    listed
        .filter_map(|m| {
            let id = m["slug"].as_str()?;
            let levels = m["supported_reasoning_levels"].as_array().map(Vec::as_slice).unwrap_or_default();
            let has = |e: &&str| levels.iter().any(|l| l["effort"] == **e);
            Some(AgentModel {
                id: id.into(),
                name: m["display_name"].as_str().unwrap_or(id).into(),
                efforts: EFFORTS.iter().filter(|e| has(e)).map(|e| e.to_string()).collect(),
            })
        })
        .collect()
}

/// Refuses a `key` that can't be used for `agent`. Claude's terms keep the tokens of
/// a subscription out of other apps' hands; the CLI's own sign-in is the way to use one.
#[uniffi::export]
pub fn check_api_key(agent: AgentKind, key: String) -> Result<(), CoreError> {
    if matches!(agent, AgentKind::Claude { .. }) && key.trim().starts_with("sk-ant-oat") {
        return Err(CoreError::coded("subscription_token", &[], "This is a subscription's sign-in token, which only Claude Code itself may keep. Enter an API key, or sign in with Claude Code and use its sign-in."));
    }
    Ok(())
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
    ask_with_timeout(agent, prompt, schema, TIMEOUT, &StopSignal::new())
}

pub(crate) fn ask_with_timeout(agent: &AgentKind, prompt: &str, schema: &Value, timeout: Duration, stop: &StopSignal) -> Result<Value, CoreError> {
    let program = match agent {
        AgentKind::Custom { command } => command.into(),
        _ => {
            let binary = agent.binary().unwrap_or_default();
            find(binary).ok_or_else(|| CoreError::coded("agent_missing", &[binary], format!("`{binary}` was not found. Install it and sign in, then try again.")))?
        }
    };
    ask_program(agent, program, prompt, schema, timeout * patience(agent), stop)
}

/// Asks until `check` can use the answer, twice at most: told what is wrong with it, an agent usually gets
/// a long list of numbers right.
pub(crate) fn ask_checked<T>(agent: &AgentKind, request: &str, schema: &Value, timeout: Duration, stop: &StopSignal, check: impl Fn(&Value) -> Result<T, String>) -> Result<T, CoreError> {
    let answer = ask_with_timeout(agent, request, schema, timeout, stop)?;
    check(&answer).or_else(|wrong| {
        let again = format!("{request}\n\nYour last answer can't be used: {wrong}. Answer again, complete.\nYour last answer:\n{answer}");
        let answer = ask_with_timeout(agent, &again, schema, timeout, stop)?;
        check(&answer).map_err(|e| CoreError::coded("proposal_unusable", &[&e], format!("The agent's proposal can't be used: {e}. Try again.")))
    })
}

/// How many times longer than usual the agent may take: more reasoning needs more time.
fn patience(agent: &AgentKind) -> u32 {
    match agent.setup().map(|s| s.effort.as_str()) {
        Some("high") => 2,
        Some("xhigh") => 3,
        Some("max") => 5,
        _ => 1,
    }
}

/// Whether Claude Code, seeing this variable, would use something else than ANTHROPIC_API_KEY: another
/// credential, a cloud provider, or its own sign-in, as it does when started from Claude's own apps.
fn outranks_key(variable: &str) -> bool {
    matches!(variable, "ANTHROPIC_AUTH_TOKEN" | "ANTHROPIC_UNIX_SOCKET" | "CLAUDE_CODE_ENTRYPOINT" | "CLAUDE_CODE_REMOTE") || variable.starts_with("CLAUDE_CODE_USE_")
}

fn ask_program(agent: &AgentKind, program: PathBuf, prompt: &str, schema: &Value, timeout: Duration, stop: &StopSignal) -> Result<Value, CoreError> {
    // Empty scratch dir: no CLAUDE.md / AGENTS.md or repository files leak into the request.
    let scratch = tempdir()?;
    let schema_text = schema.to_string();
    let out_file = scratch.join("answer.json");
    let mut cmd = Command::new(program);
    match agent {
        AgentKind::Claude { setup } => {
            cmd.args(["-p", "--output-format", "json", "--tools", "", "--no-session-persistence", "--strict-mcp-config", "--json-schema", &schema_text]);
            if !setup.model.is_empty() {
                cmd.args(["--model", &setup.model]);
            }
            if !setup.effort.is_empty() {
                cmd.args(["--effort", &setup.effort]);
            }
            if !setup.api_key.is_empty() {
                for (name, _) in std::env::vars_os().filter(|(name, _)| outranks_key(&name.to_string_lossy())) {
                    cmd.env_remove(name);
                }
                cmd.env("ANTHROPIC_API_KEY", &setup.api_key);
            }
        }
        AgentKind::Codex { setup } => {
            let schema_file = scratch.join("schema.json");
            std::fs::write(&schema_file, &schema_text).map_err(|e| agent_err(e.to_string()))?;
            cmd.args(["exec", "--skip-git-repo-check", "--sandbox", "read-only", "--output-schema"]).arg(&schema_file).arg("--output-last-message").arg(&out_file);
            if !setup.model.is_empty() {
                cmd.args(["--model", &setup.model]);
            }
            if !setup.effort.is_empty() {
                // Newer versions also have --effort; this one works in all of them.
                cmd.args(["-c", &format!("model_reasoning_effort={:?}", setup.effort)]);
            }
            if !setup.api_key.is_empty() {
                cmd.env("CODEX_API_KEY", &setup.api_key);
            }
            cmd.arg("-");
        }
        AgentKind::Custom { .. } => {
            cmd.env("OTTO_SCHEMA", &schema_text);
        }
    }
    cmd.current_dir(&scratch).env("PATH", user_path());
    let ended = process::run(&mut cmd, prompt, Some(timeout), stop);
    let answer_file = std::fs::read_to_string(&out_file).ok();
    let _ = std::fs::remove_dir_all(&scratch);
    let output = match ended.map_err(|e| agent_err(format!("could not start the agent: {e}")))? {
        Ended::Done(output) => output,
        Ended::Stopped => return Err(process::stopped()),
        Ended::TimedOut => {
            return Err(CoreError::coded("agent_timeout", &[&timeout.as_secs().to_string()], format!("The agent didn't answer within {} seconds", timeout.as_secs())));
        }
    };
    let (out, err) = (String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
    if !output.status.success() {
        // Claude says why in its JSON answer, also when it exits with an error; beside it are only warnings.
        let answer = serde_json::from_str::<Value>(out.trim()).ok();
        let said = answer.as_ref().and_then(|v| v["result"].as_str()).filter(|r| !r.trim().is_empty());
        // Codex logs its whole run there, and says last what ended it.
        let codex = matches!(agent, AgentKind::Codex { .. }).then(|| err.lines().rev().find_map(|l| l.strip_prefix("ERROR: "))).flatten();
        let detail = codex.or(said).unwrap_or(if err.trim().is_empty() { out.trim() } else { err.trim() });
        let key = agent.setup().map(|s| s.api_key.as_str()).filter(|k| !k.is_empty());
        let detail = key.map_or(detail.to_string(), |k| detail.replace(k, "…"));
        return Err({ let d: String = detail.chars().take(500).collect(); CoreError::coded("agent_failed", &[&d], format!("The agent failed: {d}")) });
    }
    parse_answer(agent, &out, answer_file.as_deref())
}

fn parse_answer(agent: &AgentKind, stdout: &str, answer_file: Option<&str>) -> Result<Value, CoreError> {
    let bad = |what: &str| agent_err(format!("The agent's answer was not valid JSON ({what})"));
    match agent {
        AgentKind::Claude { .. } => {
            let envelope: Value = serde_json::from_str(stdout).map_err(|_| bad("envelope"))?;
            if envelope["is_error"] == Value::Bool(true) {
                return Err(agent_err(format!("Claude: {}", envelope["result"].as_str().unwrap_or("request failed"))));
            }
            match &envelope["structured_output"] {
                Value::Null => envelope["result"].as_str().and_then(extract_json).ok_or_else(|| bad("result")),
                v => Ok(v.clone()),
            }
        }
        AgentKind::Codex { .. } => answer_file.and_then(extract_json).ok_or_else(|| bad("last message")),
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

    fn claude() -> AgentKind {
        AgentKind::Claude { setup: AgentSetup::default() }
    }

    fn setup(model: &str, effort: &str, api_key: &str) -> AgentSetup {
        AgentSetup { model: model.into(), effort: effort.into(), api_key: api_key.into() }
    }

    /// What a CLI is started with: its arguments, and the keys in its environment.
    fn started(agent: &AgentKind) -> (String, String) {
        let name = format!("cli-{}-{}", agent.binary().unwrap(), agent.setup().unwrap().model.len());
        let seen = std::env::temp_dir().join(format!("otto-seen-{name}-{}", std::process::id()));
        let body = format!(
            r#"echo "$*" > {0}.args; echo "a=$ANTHROPIC_API_KEY c=$CODEX_API_KEY" > {0}.env
while [ $# -gt 0 ]; do [ "$1" = --output-last-message ] && echo '{{"ok":1}}' > "$2"; shift; done
echo '{{"is_error":false,"structured_output":{{"ok":1}}}}'"#,
            seen.display()
        );
        let v = ask_program(agent, script(&name, &body).into(), "x", &serde_json::json!({}), TIMEOUT, &StopSignal::new()).unwrap();
        assert_eq!(v, serde_json::json!({"ok": 1}));
        let read = |end: &str| std::fs::read_to_string(format!("{}.{end}", seen.display())).unwrap();
        (read("args"), read("env"))
    }

    #[test]
    fn model_effort_and_key_reach_the_cli() {
        let (args, env) = started(&AgentKind::Claude { setup: setup("opus", "high", "sk-1") });
        assert!(args.contains("--model opus --effort high"), "{args}");
        assert!(!args.contains("sk-1") && env.contains("a=sk-1 "), "the key is only in the environment: {args} {env}");

        let (args, env) = started(&AgentKind::Codex { setup: setup("gpt-x", "low", "sk-2") });
        assert!(args.contains("--model gpt-x -c model_reasoning_effort=\"low\" -"), "{args}");
        assert!(!args.contains("sk-2") && env.contains("c=sk-2"), "{args} {env}");
    }

    #[test]
    fn without_a_choice_the_cli_decides() {
        for agent in [claude(), AgentKind::Codex { setup: AgentSetup::default() }] {
            let (args, env) = started(&agent);
            assert!(!args.contains("--model") && !args.contains("effort"), "{args}");
            let own = |k: &str| std::env::var(k).unwrap_or_default();
            assert_eq!(env.trim_end(), format!("a={} c={}", own("ANTHROPIC_API_KEY"), own("CODEX_API_KEY")), "its environment is as it was");
        }
    }

    #[test]
    fn the_key_stays_out_of_errors_and_debug_output() {
        let agent = AgentKind::Claude { setup: setup("", "", "sk-secret") };
        assert!(!format!("{agent:?}").contains("sk-secret"));
        let fail = script("leak", r#"echo "bad key $ANTHROPIC_API_KEY" >&2; exit 1"#);
        let e = ask_program(&agent, fail.into(), "x", &serde_json::json!({}), TIMEOUT, &StopSignal::new()).unwrap_err();
        assert!(e.to_string().contains("bad key …") && !format!("{e:?}").contains("sk-secret"), "{e:?}");
    }

    #[test]
    fn codex_says_what_ended_it_and_not_its_log() {
        let agent = AgentKind::Codex { setup: AgentSetup::default() };
        let fail = script("codex-401", "printf 'OpenAI Codex v0.180.0\\nmodel: gpt-x\\nERROR: Reconnecting... 5/5\\nERROR: 401 Unauthorized\\n' >&2; exit 1");
        let e = ask_program(&agent, fail.into(), "x", &serde_json::json!({}), TIMEOUT, &StopSignal::new()).unwrap_err();
        assert_eq!(e.to_string(), "The agent failed: 401 Unauthorized");
    }

    #[test]
    fn nothing_in_the_environment_outranks_the_key() {
        for name in ["ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_REMOTE", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX"] {
            assert!(outranks_key(name), "{name}");
        }
        assert!(!outranks_key("ANTHROPIC_BASE_URL") && !outranks_key("CLAUDE_CONFIG_DIR") && !outranks_key("PATH"));
    }

    #[test]
    fn subscription_tokens_are_refused() {
        assert!(check_api_key(claude(), " sk-ant-oat01-x".into()).is_err());
        assert!(check_api_key(claude(), "sk-ant-api03-x".into()).is_ok());
        assert!(check_api_key(AgentKind::Codex { setup: AgentSetup::default() }, "sk-x".into()).is_ok());
    }

    #[test]
    fn more_reasoning_gets_more_time() {
        let times = |effort: &str| patience(&AgentKind::Claude { setup: setup("", effort, "") });
        assert_eq!(["", "low", "medium", "high", "xhigh", "max"].map(times), [1, 1, 1, 2, 3, 5]);
    }

    #[test]
    fn codex_lists_its_models() {
        let catalog = r#"{"models":[
            {"slug":"gpt-x","display_name":"GPT-X","visibility":"list","supported_reasoning_levels":[{"effort":"low"},{"effort":"max"},{"effort":"ultra"}]},
            {"slug":"inner","display_name":"Inner","visibility":"hide","supported_reasoning_levels":[]}]}"#;
        let list = codex_models(script("models", &format!("[ \"$*\" = 'debug models' ] && cat <<'E'\n{catalog}\nE")).into());
        assert_eq!(list, [AgentModel { id: "gpt-x".into(), name: "GPT-X".into(), efforts: vec!["low".into(), "max".into()] }]);
        // An older version without the command, or an answer of another shape.
        assert!(codex_models(script("no-models", "exit 2").into()).is_empty());
        assert!(parse_models("[]").is_empty() && parse_models("not json").is_empty());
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

        let warned = script("warned", r#"echo 'connectors are disabled' >&2; echo '{"is_error":true,"result":"Invalid API key"}'; exit 1"#);
        let e = ask(&AgentKind::Custom { command: warned }, "x", &schema).unwrap_err().to_string();
        assert_eq!(e, "The agent failed: Invalid API key", "a warning doesn't hide the reason");

        let junk = script("junk", "echo 'sorry, no json'");
        assert!(ask(&AgentKind::Custom { command: junk }, "x", &schema).unwrap_err().to_string().contains("not valid JSON"));

        let slow = script("slow", "sleep 5; echo '{}'");
        let started = std::time::Instant::now();
        let e = ask_with_timeout(&AgentKind::Custom { command: slow }, "x", &schema, Duration::from_millis(300), &StopSignal::new()).unwrap_err();
        assert!(e.to_string().contains("didn't answer") && started.elapsed() < Duration::from_secs(3));
    }

    #[test]
    fn claude_envelope_parsing() {
        let ok = r#"{"type":"result","is_error":false,"result":"{\"a\":1}","structured_output":{"a":1}}"#;
        assert_eq!(parse_answer(&claude(), ok, None).unwrap(), serde_json::json!({"a": 1}));
        let text_only = r#"{"is_error":false,"result":"Here: {\"a\":2}"}"#;
        assert_eq!(parse_answer(&claude(), text_only, None).unwrap(), serde_json::json!({"a": 2}));
        let err = r#"{"is_error":true,"result":"Credit balance is too low"}"#;
        assert!(parse_answer(&claude(), err, None).unwrap_err().to_string().contains("Credit balance"));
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
        assert!(available_agents().contains(&claude()), "claude not found on the login-shell PATH");
        let schema = serde_json::json!({"type":"object","properties":{"word":{"type":"string"}},"required":["word"]});
        let v = ask(&claude(), "Answer with word = \"otto\".", &schema).unwrap();
        assert_eq!(v["word"], "otto");
    }
}

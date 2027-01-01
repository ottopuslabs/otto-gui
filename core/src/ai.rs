//! AI agents through the user's installed CLIs (`claude`, `codex`, `opencode`, …), signed in there or with an
//! API key the user gave Otto, or through a server (`ai_server.rs`). Each call is one headless, tool-less
//! request that must answer with JSON matching a schema. What each provider allows: docs/AI_PROVIDERS.md.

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
    ai_server::ModelServer,
    ops::git,
    process::{self, Ended, StopSignal},
};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum AgentKind {
    /// Claude Code: `claude -p` with structured output.
    Claude { setup: AgentSetup },
    /// OpenAI Codex CLI: `codex exec`.
    Codex { setup: AgentSetup },
    /// `opencode run`, with whatever the user connected it to.
    OpenCode { setup: AgentSetup },
    /// GitHub Copilot CLI: `copilot` with the prompt on stdin.
    Copilot { setup: AgentSetup },
    /// Grok Build: `grok` with the prompt on stdin and structured output.
    Grok { setup: AgentSetup },
    /// A model behind an HTTP address, on this Mac or elsewhere.
    Server { server: ModelServer, setup: AgentSetup },
    /// Any command that reads the prompt on stdin and prints the JSON answer on stdout.
    /// The schema is passed in OTTO_SCHEMA. Used by tests.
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
            Self::Claude { setup } | Self::Codex { setup } | Self::OpenCode { setup } | Self::Copilot { setup } | Self::Grok { setup } | Self::Server { setup, .. } => Some(setup),
            Self::Custom { .. } => None,
        }
    }

    /// The CLI's program; None for a server or a custom command.
    fn binary(&self) -> Option<&'static str> {
        match self {
            Self::Claude { .. } => Some("claude"),
            Self::Codex { .. } => Some("codex"),
            Self::OpenCode { .. } => Some("opencode"),
            Self::Copilot { .. } => Some("copilot"),
            Self::Grok { .. } => Some("grok"),
            Self::Server { .. } | Self::Custom { .. } => None,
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

pub(crate) fn agent_err(msg: impl Into<String>) -> CoreError {
    CoreError::Agent { msg: msg.into() }
}

/// `detail` is what the agent said. It may repeat the key it was given.
pub(crate) fn failed(detail: &str, key: &str) -> CoreError {
    let detail = if key.is_empty() { detail.to_string() } else { detail.replace(key, "…") };
    let detail: String = detail.chars().take(500).collect();
    CoreError::coded("agent_failed", &[&detail], format!("The agent failed: {detail}"))
}

pub(crate) fn timed_out(timeout: Duration) -> CoreError {
    CoreError::coded("agent_timeout", &[&timeout.as_secs().to_string()], format!("The agent didn't answer within {} seconds", timeout.as_secs()))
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
    let setup = AgentSetup::default;
    [AgentKind::Claude { setup: setup() }, AgentKind::Codex { setup: setup() }, AgentKind::OpenCode { setup: setup() }, AgentKind::Copilot { setup: setup() }, AgentKind::Grok { setup: setup() }]
        .into_iter()
        .filter(|a| a.binary().and_then(find).is_some())
        .collect()
}

/// The models to offer for `agent`; empty when it can't say. The CLIs and servers are asked, which takes a
/// moment, and a server may refuse. Claude Code has no such list, but names for the newest model of each family.
#[uniffi::export]
pub fn agent_models(agent: AgentKind) -> Result<Vec<AgentModel>, CoreError> {
    let asked = |binary: &str, args: &[&str], parse: fn(&str) -> Vec<AgentModel>| find(binary).map(|p| listed(p, args, parse)).unwrap_or_default();
    Ok(match agent {
        AgentKind::Claude { .. } => [("fable", "Fable"), ("opus", "Opus"), ("sonnet", "Sonnet"), ("haiku", "Haiku")]
            .map(|(id, name)| AgentModel { id: id.into(), name: name.into(), efforts: EFFORTS.map(String::from).into() })
            .into(),
        AgentKind::Codex { .. } => asked("codex", &["debug", "models"], parse_models),
        AgentKind::OpenCode { .. } => find("opencode").map(opencode_models).unwrap_or_default(),
        AgentKind::Copilot { .. } => asked("copilot", &["help", "config"], parse_copilot_models),
        AgentKind::Grok { .. } => asked("grok", &["models"], parse_grok_models),
        AgentKind::Server { server, setup } => server.models(&setup.api_key)?,
        AgentKind::Custom { .. } => vec![],
    })
}

/// What `parse` finds in the output of a CLI's command. None if the CLI doesn't know the command.
fn listed(program: PathBuf, args: &[&str], parse: fn(&str) -> Vec<AgentModel>) -> Vec<AgentModel> {
    let mut cmd = Command::new(program);
    cmd.args(args).current_dir(std::env::temp_dir()).env("PATH", user_path());
    match process::run(&mut cmd, "", Some(Duration::from_secs(20)), &StopSignal::new()) {
        Ok(Ended::Done(o)) if o.status.success() => parse(&String::from_utf8_lossy(&o.stdout)),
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

fn opencode_models(program: PathBuf) -> Vec<AgentModel> {
    if !is_opencode_2(&program) {
        return listed(program, &["models", "--verbose"], parse_opencode_models);
    }
    let known = listed(program.clone(), &["api", "--standalone", "GET", "/api/model"], parse_opencode_2_models);
    // Some versions answer that with nothing. The plain list doesn't say which levels a model has.
    if known.is_empty() { listed(program, &["models", "--standalone"], parse_opencode_ids) } else { known }
}

/// Version 2 has other options, and does its work in a service that stays in the background and has its own settings.
fn is_opencode_2(program: &Path) -> bool {
    let mut cmd = Command::new(program);
    cmd.arg("--version").current_dir(std::env::temp_dir()).env("PATH", user_path());
    let Ok(Ended::Done(o)) = process::run(&mut cmd, "", Some(Duration::from_secs(20)), &StopSignal::new()) else { return false };
    let said = String::from_utf8_lossy(&o.stdout);
    let major: String = said.chars().skip_while(|c| !c.is_ascii_digit()).take_while(char::is_ascii_digit).collect();
    major.parse::<u32>().is_ok_and(|v| v >= 2)
}

fn opencode_model(provider: &str, id: &str, name: Option<&str>, has: impl Fn(&str) -> bool) -> AgentModel {
    let id = format!("{provider}/{id}");
    AgentModel { name: name.map_or(id.clone(), |name| format!("{name} ({provider})")), id, efforts: EFFORTS.iter().filter(|e| has(e)).map(|e| e.to_string()).collect() }
}

fn parse_opencode_2_models(answer: &str) -> Vec<AgentModel> {
    let answer: Value = serde_json::from_str(answer).unwrap_or_default();
    let models = answer["data"].as_array().map(Vec::as_slice).unwrap_or_default();
    models
        .iter()
        .filter_map(|m| {
            let levels = m["variants"].as_array().map(Vec::as_slice).unwrap_or_default();
            Some(opencode_model(m["providerID"].as_str()?, m["id"].as_str()?, m["name"].as_str(), |e| levels.iter().any(|l| l["id"] == e)))
        })
        .collect()
}

fn parse_opencode_ids(list: &str) -> Vec<AgentModel> {
    let ids = list.lines().filter(|l| !l.contains(char::is_whitespace)).filter_map(|l| l.split_once('/'));
    ids.map(|(provider, id)| opencode_model(provider, id, None, |e| ["low", "medium", "high"].contains(&e))).collect()
}

/// Version 1: each model is its id on a line of its own, then JSON about it.
fn parse_opencode_models(list: &str) -> Vec<AgentModel> {
    let mut models = vec![];
    let mut rest = list;
    while let Some(start) = rest.find("\n{") {
        let id = rest[..start].lines().last().unwrap_or_default().trim();
        let mut json = serde_json::Deserializer::from_str(&rest[start + 1..]).into_iter::<Value>();
        let Some(Ok(about)) = json.next() else { break };
        if let Some((provider, id)) = id.split_once('/') {
            models.push(opencode_model(provider, id, about["name"].as_str(), |e| about["variants"][e].is_object()));
        }
        rest = &rest[start + 1 + json.byte_offset()..];
    }
    models
}

/// Copilot has no command for it, but its help lists them under `model`.
fn parse_copilot_models(help: &str) -> Vec<AgentModel> {
    let lines = help.lines().skip_while(|l| !l.trim_start().starts_with("`model`")).skip(1);
    lines
        .map_while(|l| l.trim().strip_prefix("- \"")?.strip_suffix('"'))
        .map(|id| AgentModel { id: id.into(), name: id.into(), efforts: ["low", "medium", "high", "xhigh"].map(String::from).into() })
        .collect()
}

/// Lines like "  * grok-4 (default)" and "  - grok-3".
fn parse_grok_models(list: &str) -> Vec<AgentModel> {
    list.lines()
        .filter_map(|l| l.trim().strip_prefix("* ").or(l.trim().strip_prefix("- "))?.split_whitespace().next())
        .map(|id| AgentModel { id: id.into(), name: id.into(), efforts: ["low", "medium", "high"].map(String::from).into() })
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

/// The text of the repository's own file `path`, or None when agents may not have it. A link counts as
/// what it leads to: that has to be a file of the repository too, and not one kept from agents.
pub(crate) fn repo_text(workdir: &Path, path: &Path, ottoignore: &str) -> Option<String> {
    let root = workdir.canonicalize().ok()?;
    let file = workdir.join(path).canonicalize().ok()?;
    let inside = file.strip_prefix(&root).ok()?;
    let names = [path, inside].map(|p| p.to_string_lossy().replace('\\', "/"));
    let git_folder = inside.components().any(|c| c.as_os_str().eq_ignore_ascii_case(".git"));
    if git_folder || !file.is_file() || names.iter().any(|n| excluded(ottoignore, n).is_some()) {
        return None;
    }
    std::fs::read_to_string(file).ok()
}

/// Sends `prompt` to `agent` and returns its JSON answer, which the agent is asked to shape by `schema`.
pub(crate) fn ask(agent: &AgentKind, prompt: &str, schema: &Value) -> Result<Value, CoreError> {
    ask_with_timeout(agent, prompt, schema, TIMEOUT, &StopSignal::new())
}

pub(crate) fn ask_with_timeout(agent: &AgentKind, prompt: &str, schema: &Value, timeout: Duration, stop: &StopSignal) -> Result<Value, CoreError> {
    let timeout = timeout * patience(agent);
    let program = match agent {
        AgentKind::Server { server, setup } => return server.ask(setup, prompt, schema, timeout, stop),
        AgentKind::Custom { command } => command.into(),
        _ => {
            let binary = agent.binary().unwrap_or_default();
            find(binary).ok_or_else(|| CoreError::coded("agent_missing", &[binary], format!("`{binary}` was not found. Install it and sign in, then try again.")))?
        }
    };
    ask_program(agent, program, prompt, schema, timeout, stop)
}

/// `agent`, for a request that needs no long thought. A small model in Ollama can think for minutes about
/// one line, and most take "low" as "think", so here it only thinks when asked for more than that.
pub(crate) fn for_a_short_text(agent: &AgentKind) -> AgentKind {
    let mut agent = agent.clone();
    if let AgentKind::Server { server, setup } = &mut agent
        && server.ollama
        && matches!(setup.effort.as_str(), "" | "low")
    {
        setup.effort = "none".into();
    }
    agent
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

/// How many times longer than usual the agent may take: more reasoning needs more time, and so does a model on this Mac.
fn patience(agent: &AgentKind) -> u32 {
    if matches!(agent, AgentKind::Server { server, .. } if server.local()) {
        return 5;
    }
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

/// `prompt`, for an agent that takes no schema.
pub(crate) fn with_schema(prompt: &str, schema: &Value) -> String {
    format!("{prompt}\n\nEverything you need is above; use no tools. Answer with nothing but one JSON object that matches this JSON Schema:\n{schema}\n")
}

/// An agent without tools, for OpenCode. Version 2 reads this form too.
const OPENCODE_CONFIG: &str = r#"{"share":"disabled","permission":{"*":"deny"},"agent":{"otto":{"mode":"primary","permission":{"*":"deny"}}}}"#;

fn ask_program(agent: &AgentKind, program: PathBuf, prompt: &str, schema: &Value, timeout: Duration, stop: &StopSignal) -> Result<Value, CoreError> {
    // Empty scratch dir: no CLAUDE.md / AGENTS.md or repository files leak into the request.
    let scratch = tempdir()?;
    let schema_text = schema.to_string();
    let out_file = scratch.join("answer.json");
    let mut cmd = Command::new(&program);
    let mut prompt = std::borrow::Cow::Borrowed(prompt);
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
        AgentKind::OpenCode { setup } => {
            // An agent of Otto's own: what the user allows OpenCode's agents would win over a ban for all of them.
            // A title, or it asks another model for one.
            cmd.args(["run", "--agent", "otto", "--format", "json", "--title", "Otto"]).env("OPENCODE_CONFIG_CONTENT", OPENCODE_CONFIG).env("OPENCODE_DISABLE_AUTOUPDATE", "true");
            if is_opencode_2(&program) {
                // The service in the background wouldn't see that agent.
                cmd.arg("--standalone");
                if !setup.model.is_empty() {
                    // It takes a level only together with a model.
                    let level = if setup.effort.is_empty() { String::new() } else { format!("#{}", setup.effort) };
                    cmd.args(["--model", &format!("{}{level}", setup.model)]);
                }
            } else {
                if !setup.model.is_empty() {
                    cmd.args(["--model", &setup.model]);
                }
                if !setup.effort.is_empty() {
                    cmd.args(["--variant", &setup.effort]);
                }
            }
            prompt = with_schema(&prompt, schema).into();
        }
        AgentKind::Copilot { setup } => {
            // "none" is no tool's name, so none is left.
            cmd.args(["--silent", "--no-color", "--available-tools", "none", "--disable-builtin-mcps", "--no-custom-instructions", "--no-ask-user", "--no-auto-update"]);
            if !setup.model.is_empty() {
                cmd.args(["--model", &setup.model]);
            }
            if !setup.effort.is_empty() {
                cmd.args(["--reasoning-effort", &setup.effort]);
            }
            if !setup.api_key.is_empty() {
                // With these it would use another provider than GitHub.
                for (name, _) in std::env::vars_os().filter(|(name, _)| name.to_string_lossy().starts_with("COPILOT_PROVIDER")) {
                    cmd.env_remove(name);
                }
                cmd.env("COPILOT_GITHUB_TOKEN", &setup.api_key);
            }
            prompt = with_schema(&prompt, schema).into();
        }
        AgentKind::Grok { setup } => {
            // An empty list would leave it every tool, so it keeps the one that only writes its own to-do list.
            cmd.args(["--output-format", "json", "--json-schema", &schema_text, "--tools", "todo_write", "--disallowed-tools", "search_tool,use_tool"]);
            cmd.args(["--no-subagents", "--no-memory", "--disable-web-search", "--no-auto-update"]);
            if !setup.model.is_empty() {
                cmd.args(["--model", &setup.model]);
            }
            if !setup.effort.is_empty() {
                cmd.args(["--reasoning-effort", &setup.effort]);
            }
            if !setup.api_key.is_empty() {
                // It prefers its sign-in to a key, so it must not find that.
                cmd.env("XAI_API_KEY", &setup.api_key).env("GROK_AUTH_PATH", scratch.join("no-sign-in.json"));
            }
        }
        AgentKind::Custom { .. } => {
            cmd.env("OTTO_SCHEMA", &schema_text);
        }
        AgentKind::Server { .. } => return Err(agent_err("a server is not a program")),
    }
    // PWD too: OpenCode goes by it, and would take the AGENTS.md of the folder Otto was started from along.
    cmd.current_dir(&scratch).env("PWD", &scratch).env("PATH", user_path());
    let ended = process::run(&mut cmd, &prompt, Some(timeout), stop);
    let answer_file = std::fs::read_to_string(&out_file).ok();
    let _ = std::fs::remove_dir_all(&scratch);
    let output = match ended.map_err(|e| agent_err(format!("could not start the agent: {e}")))? {
        Ended::Done(output) => output,
        Ended::Stopped => return Err(process::stopped()),
        Ended::TimedOut => return Err(timed_out(timeout)),
    };
    let (out, err) = (String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
    if matches!(agent, AgentKind::OpenCode { .. }) {
        forget_session(program, &out);
    }
    if !output.status.success() {
        // Claude says why in its JSON answer, also when it exits with an error; beside it are only warnings.
        let answer = serde_json::from_str::<Value>(out.trim()).ok();
        let said = answer.as_ref().and_then(|v| v["result"].as_str()).filter(|r| !r.trim().is_empty());
        // Codex logs its whole run there, and says last what ended it.
        let codex = matches!(agent, AgentKind::Codex { .. }).then(|| err.lines().rev().find_map(|l| l.strip_prefix("ERROR: "))).flatten();
        let event = error_event(&out);
        let detail = codex.or(said).or(event.as_deref()).unwrap_or(if err.trim().is_empty() { out.trim() } else { err.trim() });
        return Err(failed(detail, agent.setup().map_or("", |s| &s.api_key)));
    }
    parse_answer(agent, &out, answer_file.as_deref())
}

/// What went wrong, as OpenCode and Grok say it: a line of JSON of the type "error".
fn error_event(out: &str) -> Option<String> {
    let events = out.lines().rev().filter_map(|l| serde_json::from_str::<Value>(l).ok());
    let error = events.into_iter().find(|e| e["type"] == "error")?;
    // The second is how OpenCode 2 says it.
    [&error["error"]["data"]["message"], &error["error"]["message"], &error["message"]].into_iter().find_map(|m| m.as_str()).map(String::from)
}

/// OpenCode keeps every run in the list the user picks sessions from. Otto's don't belong there.
fn forget_session(program: PathBuf, events: &str) {
    let first = events.lines().find_map(|l| serde_json::from_str::<Value>(l).ok()?["sessionID"].as_str().map(String::from));
    if let Some(id) = first.filter(|id| id.starts_with("ses_")) {
        thread::spawn(move || {
            let standalone = is_opencode_2(&program).then_some("--standalone");
            let mut cmd = Command::new(program);
            cmd.args(["session", "delete", &id]).args(standalone).current_dir(std::env::temp_dir()).env("PATH", user_path());
            let _ = process::run(&mut cmd, "", Some(Duration::from_secs(20)), &StopSignal::new());
        });
    }
}

fn parse_answer(agent: &AgentKind, stdout: &str, answer_file: Option<&str>) -> Result<Value, CoreError> {
    let bad = |what: &str| agent_err(format!("The agent's answer was not valid JSON ({what})"));
    match agent {
        // Grok's JSON has the shape of Claude's.
        AgentKind::Claude { .. } | AgentKind::Grok { .. } => {
            let envelope: Value = serde_json::from_str(stdout).map_err(|_| bad("envelope"))?;
            if envelope["is_error"] == Value::Bool(true) {
                return Err(agent_err(format!("{}: {}", agent.binary().unwrap_or_default(), envelope["result"].as_str().unwrap_or("request failed"))));
            }
            match &envelope["structured_output"] {
                Value::Null => envelope["result"].as_str().and_then(extract_json).ok_or_else(|| bad("result")),
                v => Ok(v.clone()),
            }
        }
        AgentKind::Codex { .. } => answer_file.and_then(extract_json).ok_or_else(|| bad("last message")),
        AgentKind::OpenCode { .. } => {
            let events = stdout.lines().filter_map(|l| serde_json::from_str::<Value>(l).ok());
            let text: String = events.filter(|e| e["type"] == "text").filter_map(|e| e["part"]["text"].as_str().map(String::from)).collect();
            extract_json(&text).ok_or_else(|| error_event(stdout).map_or_else(|| bad("text"), |e| failed(&e, "")))
        }
        AgentKind::Copilot { .. } | AgentKind::Server { .. } | AgentKind::Custom { .. } => extract_json(stdout).ok_or_else(|| bad("stdout")),
    }
}

/// The JSON object in `text`, tolerating ```json fences, prose around it, or what a local model thought before it.
pub(crate) fn extract_json(text: &str) -> Option<Value> {
    let text = text.trim_start().strip_prefix("<think>").and_then(|t| t.split_once("</think>")).map_or(text, |(_, answer)| answer);
    serde_json::from_str(text.trim()).ok().or_else(|| {
        let (start, end) = (text.find('{')?, text.rfind('}')?);
        serde_json::from_str(&text[start..=end]).ok()
    })
}

pub(crate) fn tempdir() -> Result<PathBuf, CoreError> {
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
        let list = listed(script("models", &format!("[ \"$*\" = 'debug models' ] && cat <<'E'\n{catalog}\nE")).into(), &["debug", "models"], parse_models);
        assert_eq!(list, [AgentModel { id: "gpt-x".into(), name: "GPT-X".into(), efforts: vec!["low".into(), "max".into()] }]);
        // An older version without the command, or an answer of another shape.
        assert!(listed(script("no-models", "exit 2").into(), &["debug", "models"], parse_models).is_empty());
        assert!(parse_models("[]").is_empty() && parse_models("not json").is_empty());
    }

    #[test]
    fn opencode_copilot_and_grok_list_their_models() {
        let opencode = "opencode/zen-free\n{\n  \"id\": \"zen-free\",\n  \"name\": \"Zen\",\n  \"variants\": {}\n}\nst/org/m1\n{\n  \"name\": \"M1\",\n  \"variants\": {\"low\": {}, \"high\": {\"x\": {}}, \"odd\": {}}\n}\n";
        let got = parse_opencode_models(opencode);
        assert_eq!(got.iter().map(|m| (m.id.as_str(), m.name.as_str(), m.efforts.len())).collect::<Vec<_>>(), [("opencode/zen-free", "Zen (opencode)", 0), ("st/org/m1", "M1 (st)", 2)]);

        let opencode_2 = r#"{"data":[{"id":"org/m1","providerID":"st","name":"M1","variants":[{"id":"low"},{"id":"odd"}]},{"id":"m2","providerID":"st"}]}"#;
        let got = parse_opencode_2_models(opencode_2);
        assert_eq!(got.iter().map(|m| (m.id.as_str(), m.name.as_str(), m.efforts.len())).collect::<Vec<_>>(), [("st/org/m1", "M1 (st)", 1), ("st/m2", "st/m2", 0)]);
        assert_eq!(parse_opencode_ids("st/org/m1\nsome words/here\n").iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["st/org/m1"]);
        // The version decides how it is asked; one that answers with nothing is asked for the plain list.
        let by_version = |name: &str, version: &str, api: &str| {
            let body = format!("case \"$*\" in --version) echo {version};; 'api --standalone GET /api/model') echo '{api}';; 'models --standalone') echo st/plain;; 'models --verbose') printf 'st/old\\n{{}}\\n';; *) exit 2;; esac");
            opencode_models(script(name, &body).into()).into_iter().map(|m| m.id).collect::<Vec<_>>()
        };
        assert_eq!(by_version("oc-v1", "1.19.6", ""), ["st/old"]);
        assert_eq!(by_version("oc-v2", "opencode v2.0.32", opencode_2), ["st/org/m1", "st/m2"]);
        assert_eq!(by_version("oc-v2-empty", "opencode v2.6.7", r#"{"data":[]}"#), ["st/plain"]);

        let copilot = "  `other`: x\n    - \"no\"\n\n  `model`: AI model to use\n    - \"claude-x\"\n    - \"gpt-y\"\n\n  `contextTier`: tier\n    - When unset\n";
        assert_eq!(parse_copilot_models(copilot).iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["claude-x", "gpt-y"]);

        let grok = "You are using XAI_API_KEY.\n\nDefault model: g-4\n\nAvailable models:\n  * g-4 (default)\n  - g-3\n";
        assert_eq!(parse_grok_models(grok).iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["g-4", "g-3"]);
        for parse in [parse_opencode_models, parse_opencode_2_models, parse_opencode_ids, parse_copilot_models, parse_grok_models] {
            assert!(parse("").is_empty() && parse("something else\n{").is_empty());
        }
    }

    /// Runs `agent` with a script that writes down how it was started, then prints `answer`.
    fn seen(agent: &AgentKind, version: &str, answer: &str) -> (String, String) {
        let name = format!("seen-{}-{version}", agent.binary().unwrap());
        let file = std::env::temp_dir().join(format!("otto-{name}-{}", std::process::id()));
        let body = format!("[ \"$1\" = session ] && exit 0\n[ \"$1\" = --version ] && echo 'opencode v{version}' && exit 0\n{{ echo \"args $*\"; env; echo; cat; }} > {}\ncat <<'E'\n{answer}\nE", file.display());
        let v = ask_program(agent, script(&name, &body).into(), "the diff", &serde_json::json!({"title": "t1"}), TIMEOUT, &StopSignal::new()).unwrap();
        assert_eq!(v, serde_json::json!({"ok": 1}));
        let all = std::fs::read_to_string(&file).unwrap();
        let (args, rest) = all.split_once('\n').unwrap();
        (args.into(), rest.into())
    }

    #[test]
    fn opencode_copilot_and_grok_get_no_tools_and_their_key_only_in_the_environment() {
        let opencode = AgentKind::OpenCode { setup: setup("st/m1", "high", "") };
        let answer = "{\"type\":\"step_start\",\"sessionID\":\"ses_1\"}\n{\"type\":\"text\",\"part\":{\"text\":\"{\\\"ok\\\":\"}}\n{\"type\":\"text\",\"part\":{\"text\":\"1}\"}}";
        let (args, _) = seen(&opencode, "1.19.6", answer);
        assert!(args.contains("--agent otto") && args.contains("--model st/m1 --variant high") && !args.contains("--standalone"), "{args}");
        let (args, rest) = seen(&opencode, "2.0.32", answer);
        assert!(args.contains("--agent otto") && args.contains("--standalone --model st/m1#high"), "{args}");
        assert!(rest.contains(r#""agent":{"otto":{"mode":"primary","permission":{"*":"deny"}}}"#) && rest.contains("the diff") && rest.contains(r#"{"title":"t1"}"#), "{rest}");

        let (args, rest) = seen(&AgentKind::Copilot { setup: setup("gpt-y", "low", "gho_1") }, "1", r#"Here: {"ok":1}"#);
        assert!(args.contains("--available-tools none") && args.contains("--model gpt-y --reasoning-effort low") && !args.contains("gho_1"), "{args}");
        assert!(rest.contains("COPILOT_GITHUB_TOKEN=gho_1") && rest.contains(r#"{"title":"t1"}"#), "{rest}");

        let (args, rest) = seen(&AgentKind::Grok { setup: setup("g-4", "medium", "xai-1") }, "1", r#"{"is_error":false,"structured_output":{"ok":1}}"#);
        assert!(args.contains("--tools todo_write --disallowed-tools search_tool,use_tool") && args.contains("--model g-4 --reasoning-effort medium") && !args.contains("xai-1"), "{args}");
        assert!(rest.contains("XAI_API_KEY=xai-1") && rest.contains("GROK_AUTH_PATH=") && rest.trim_end().ends_with("the diff"), "{rest}");
    }

    #[test]
    fn opencode_and_grok_say_what_went_wrong() {
        let ask = |agent: AgentKind, name: &str, body: &str| ask_program(&agent, script(name, body).into(), "x", &serde_json::json!({}), TIMEOUT, &StopSignal::new()).unwrap_err().to_string();
        let opencode = AgentKind::OpenCode { setup: AgentSetup::default() };
        let said = r#"echo '{"type":"error","error":{"name":"E","data":{"message":"No such model"}}}'"#;
        assert_eq!(ask(opencode.clone(), "oc-1", &format!("{said}; exit 1")), "The agent failed: No such model");
        assert_eq!(ask(opencode.clone(), "oc-0", said), "The agent failed: No such model", "also when it exits as if all was well");
        assert!(ask(opencode, "oc-none", "true").contains("not valid JSON"));
        let grok = AgentKind::Grok { setup: AgentSetup::default() };
        assert_eq!(ask(grok, "grok-1", r#"echo '{"type":"error","message":"Not signed in"}'; exit 1"#), "The agent failed: Not signed in");
    }

    #[test]
    fn json_is_found_in_what_models_write_around_it() {
        for text in [r#"{"a":1}"#, "```json\n{\"a\":1}\n```", "<think>{maybe} this</think>\n{\"a\":1}", "Sure: {\"a\":1} Done."] {
            assert_eq!(extract_json(text), Some(serde_json::json!({"a": 1})), "{text}");
        }
        assert_eq!(extract_json("none"), None);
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

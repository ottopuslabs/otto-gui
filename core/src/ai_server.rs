//! Models behind an HTTP address: on this Mac (Ollama, LM Studio, llama.cpp, …) or a service with an API key.
//! Almost all of them speak OpenAI's chat completions. Requests go through curl, which every Mac has,
//! so that Cancel ends them like any other program.

use std::{path::PathBuf, process::Command, time::Duration};

use serde_json::{Value, json};

use crate::{
    CoreError,
    ai::{AgentModel, AgentSetup, agent_err, extract_json, find, with_schema},
    process::{self, Ended, StopSignal},
};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ModelServer {
    /// How the user knows it, for messages.
    pub name: String,
    pub address: String,
    /// Speaks Ollama's own API. Through the OpenAI one Ollama can't be told how much room a request
    /// needs, and silently drops what doesn't fit in the little it gives by default.
    pub ollama: bool,
}

/// The host in an address without its scheme.
fn host(rest: &str) -> &str {
    let host = rest.split(['/', '?', '#']).next().unwrap_or_default();
    let host = host.rsplit('@').next().unwrap_or_default();
    host.strip_prefix('[').map_or_else(|| host.split(':').next().unwrap_or_default(), |v6| v6.split(']').next().unwrap_or_default())
}

fn is_local(rest: &str) -> bool {
    matches!(host(rest), "localhost" | "127.0.0.1" | "::1")
}

/// Another machine in the user's own network, which rarely has a certificate.
fn is_near(rest: &str) -> bool {
    let host = host(rest);
    host.parse::<std::net::Ipv4Addr>().is_ok_and(|ip| ip.is_private() || ip.is_loopback()) || host.ends_with(".local") || !host.contains(['.', ':'])
}

impl ModelServer {
    /// The address requests start with: people paste it with or without the scheme, the version or the endpoint.
    /// Without a scheme it is http only on this Mac, or without a `key` in the local network: nothing is
    /// sent readable over a network unless the user typed http.
    fn base(&self, key: &str) -> Result<String, CoreError> {
        let bad = || CoreError::coded("server_address", &[&self.address], format!("“{}” is not the address of a server. It looks like http://localhost:8080/v1", self.address));
        let typed = self.address.trim();
        if typed.is_empty() || typed.contains(|c: char| c.is_whitespace() || c.is_control()) {
            return Err(bad());
        }
        let full = if typed.contains("://") { typed.to_string() } else { format!("{}://{typed}", if is_local(typed) || key.is_empty() && is_near(typed) { "http" } else { "https" }) };
        let mut base = full.trim_end_matches('/');
        base = base.strip_suffix("/chat/completions").unwrap_or(base);
        let (scheme, rest) = base.split_once("://").ok_or_else(bad)?;
        if !["http", "https"].contains(&scheme) || rest.is_empty() || rest.starts_with(['/', ':']) {
            return Err(bad());
        }
        Ok(match self.ollama {
            true => base.strip_suffix("/v1").unwrap_or(base).to_string(),
            false if !rest.contains('/') => format!("{base}/v1"),
            false => base.to_string(),
        })
    }

    /// On this Mac, where a model may first have to be loaded and then writes slowly.
    pub(crate) fn local(&self) -> bool {
        self.base("").is_ok_and(|base| is_local(base.split_once("://").map_or("", |(_, rest)| rest)))
    }

    pub(crate) fn models(&self, key: &str) -> Result<Vec<AgentModel>, CoreError> {
        let base = self.base(key)?;
        let url = if self.ollama { format!("{base}/api/tags") } else { format!("{base}/models") };
        let list = self.request(&url, key, None, Duration::from_secs(20), &StopSignal::new())?.accepted(self, key)?;
        let (list, id) = if self.ollama { (&list["models"], "name") } else { (&list["data"], "id") };
        let list = list.as_array().map(Vec::as_slice).unwrap_or_default();
        let mut models: Vec<_> = list
            .iter()
            .filter_map(|m| m[id].as_str())
            // Gemini lists "models/gemini-…" and takes both. Models that only turn text into numbers can't answer.
            .map(|id| id.strip_prefix("models/").unwrap_or(id))
            .filter(|id| !id.to_lowercase().contains("embed"))
            .map(|id| AgentModel { id: id.into(), name: id.into(), efforts: ["low", "medium", "high"].map(String::from).into() })
            .collect();
        models.sort_by_key(|m| m.id.to_lowercase());
        Ok(models)
    }

    pub(crate) fn ask(&self, setup: &AgentSetup, prompt: &str, schema: &Value, timeout: Duration, stop: &StopSignal) -> Result<Value, CoreError> {
        if setup.model.is_empty() {
            return Err(CoreError::coded("no_model", &[&self.name], format!("Choose a model for {} in Settings", self.name)));
        }
        let base = self.base(&setup.api_key)?;
        let post = |url: &str, body: &Value| self.request(url, &setup.api_key, Some(body), timeout, stop);
        let (text, ended) = if self.ollama {
            let mut body = ollama_request(setup, prompt, schema);
            let url = format!("{base}/api/chat");
            let mut reply = post(&url, &body)?;
            if reply.status == 400 && body["think"].is_string() {
                // Most models only think or don't, and refuse a level.
                body["think"] = json!(true);
                reply = post(&url, &body)?;
            }
            let answer = reply.accepted(self, &setup.api_key)?;
            (answer["message"]["content"].as_str().unwrap_or_default().to_string(), answer["done_reason"].clone())
        } else {
            let mut body = json!({
                "model": setup.model,
                "messages": [{"role": "user", "content": with_schema(prompt, schema)}],
                "stream": false,
                "response_format": {"type": "json_schema", "json_schema": {"name": "answer", "strict": true, "schema": schema}},
            });
            if !setup.effort.is_empty() {
                body["reasoning_effort"] = json!(setup.effort);
            }
            let url = format!("{base}/chat/completions");
            let mut reply = post(&url, &body)?;
            if matches!(reply.status, 400 | 422) {
                // Not every server or model takes a schema; the prompt has it too.
                body.as_object_mut().unwrap().remove("response_format");
                reply = post(&url, &body)?;
            }
            let answer = reply.accepted(self, &setup.api_key)?;
            let choice = &answer["choices"][0];
            (choice["message"]["content"].as_str().unwrap_or_default().to_string(), choice["finish_reason"].clone())
        };
        extract_json(&text).ok_or_else(|| match ended.as_str() {
            Some("length") => CoreError::coded("answer_cut", &[&setup.model], format!("{} ran out of room before it finished its answer. Try a model with a larger context, or fewer changes at once.", setup.model)),
            _ => agent_err(format!("The agent's answer was not valid JSON ({})", self.name)),
        })
    }

    fn request(&self, url: &str, key: &str, body: Option<&Value>, timeout: Duration, stop: &StopSignal) -> Result<Reply, CoreError> {
        // Everything goes in over stdin: arguments can be read by other programs.
        let mut config = format!("url = {}\nsilent\nshow-error\ngloboff\nproto = \"=http,https\"\nconnect-timeout = 10\nwrite-out = \"\\n%{{http_code}}\"\n", quoted(url));
        if self.local() {
            config += "noproxy = \"*\"\n";
        }
        if !key.is_empty() {
            config += &format!("header = {}\n", quoted(&format!("Authorization: Bearer {key}")));
        }
        if let Some(body) = body {
            config += &format!("header = \"Content-Type: application/json\"\nheader = \"Expect:\"\ndata-raw = {}\n", quoted(&body.to_string()));
        }
        let mut cmd = Command::new(find("curl").unwrap_or_else(|| PathBuf::from("/usr/bin/curl")));
        // -q: the user's .curlrc is not for these.
        cmd.args(["-q", "--config", "-"]).current_dir(std::env::temp_dir());
        let output = match process::run(&mut cmd, &config, Some(timeout), stop).map_err(|e| agent_err(format!("could not start curl: {e}")))? {
            Ended::Done(output) => output,
            Ended::Stopped => return Err(process::stopped()),
            Ended::TimedOut => return Err(crate::ai::timed_out(timeout)),
        };
        if !output.status.success() {
            let said = String::from_utf8_lossy(&output.stderr);
            let why = said.trim().trim_start_matches("curl: ");
            return Err(CoreError::coded("server_unreachable", &[&self.name, why], format!("{} can't be reached: {why}", self.name)));
        }
        let text = String::from_utf8_lossy(&output.stdout);
        let (body, status) = text.rsplit_once('\n').unwrap_or_default();
        Ok(Reply { status: status.trim().parse().unwrap_or_default(), body: body.to_string() })
    }
}

struct Reply {
    status: u16,
    body: String,
}

impl Reply {
    /// The answer, or the server's own words for why there is none.
    fn accepted(self, server: &ModelServer, key: &str) -> Result<Value, CoreError> {
        let answer = serde_json::from_str::<Value>(&self.body).ok();
        if (200..300).contains(&self.status) {
            return answer.ok_or_else(|| agent_err(format!("{} didn't answer with JSON. Is the address right?", server.name)));
        }
        // Gemini wraps its error in a list.
        let error = answer.as_ref().map(|a| if a.is_array() { &a[0]["error"] } else { &a["error"] });
        let said = error.and_then(|e| e["message"].as_str().or(e.as_str())).unwrap_or(self.body.trim());
        Err(crate::ai::failed(&format!("{} ({}) {said}", server.name, self.status), key))
    }
}

/// `text` as a value in curl's config file.
fn quoted(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for c in text.chars() {
        match c {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn ollama_request(setup: &AgentSetup, prompt: &str, schema: &Value) -> Value {
    let prompt = with_schema(prompt, schema);
    // Code has about three bytes to a token at worst. The rest is for thinking and the answer.
    let room = (prompt.len() / 3 + 8192).next_multiple_of(4096);
    let mut body = json!({
        "model": setup.model,
        "messages": [{"role": "user", "content": prompt}],
        "stream": false,
        "format": schema,
        "options": {"num_ctx": room},
        // An error instead of an answer about half of the diff.
        "truncate": false,
        "shift": false,
    });
    match setup.effort.as_str() {
        "" => {}
        "none" => body["think"] = json!(false),
        level => body["think"] = json!(level),
    }
    body
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::ai::{AgentKind, agent_models, ask};
    use std::{
        io::{BufRead, BufReader, Read, Write},
        net::TcpListener,
        sync::mpsc::{Receiver, channel},
        thread,
    };

    /// A server that gives `answers` one after the other. Returns its address and what it was asked: the
    /// first line, the headers in lower case, and the body.
    fn serve(answers: Vec<(u16, String)>) -> (String, Receiver<(String, String, Value)>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = format!("http://{}", listener.local_addr().unwrap());
        let (send, asked) = channel();
        thread::spawn(move || {
            for (status, answer) in answers {
                let (mut stream, _) = listener.accept().unwrap();
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let (mut first, mut headers) = (String::new(), String::new());
                reader.read_line(&mut first).unwrap();
                loop {
                    let mut line = String::new();
                    reader.read_line(&mut line).unwrap();
                    if line.trim().is_empty() {
                        break;
                    }
                    headers += &line.to_lowercase();
                }
                let length = headers.lines().find_map(|l| l.strip_prefix("content-length: ")).map_or(0, |n| n.trim().parse().unwrap());
                let mut body = vec![0; length];
                reader.read_exact(&mut body).unwrap();
                write!(stream, "HTTP/1.1 {status} X\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{answer}", answer.len()).unwrap();
                let _ = send.send((first.trim().into(), headers, serde_json::from_slice(&body).unwrap_or_default()));
            }
        });
        (address, asked)
    }

    fn agent(address: &str, ollama: bool, model: &str, effort: &str, key: &str) -> AgentKind {
        AgentKind::Server {
            server: ModelServer { name: "Mine".into(), address: address.into(), ollama },
            setup: AgentSetup { model: model.into(), effort: effort.into(), api_key: key.into() },
        }
    }

    fn chat(content: &str, end: &str) -> String {
        json!({"choices": [{"message": {"content": content}, "finish_reason": end}]}).to_string()
    }

    fn base(address: &str, ollama: bool) -> Option<String> {
        ModelServer { name: String::new(), address: address.into(), ollama }.base("").ok()
    }

    #[test]
    fn an_address_without_a_scheme_is_encrypted_beyond_the_local_network() {
        let at = |address: &str, key: &str| ModelServer { name: String::new(), address: address.into(), ollama: false }.base(key).unwrap();
        for (typed, open, with_key) in [
            ("api.x.test/v1", "https", "https"),
            ("8.8.8.8:8080", "https", "https"),
            ("localhost.evil.test", "https", "https"),
            ("localhost@evil.test", "https", "https"),
            ("evil.test?@localhost", "https", "https"),
            ("192.168.1.5:11434", "http", "https"),
            ("studio.local:1234", "http", "https"),
            ("studio:1234", "http", "https"),
            ("localhost:8080", "http", "http"),
            ("[::1]:8080", "http", "http"),
            ("http://api.x.test/v1", "http", "http"), // as typed
        ] {
            assert!(at(typed, "").starts_with(&format!("{open}://")), "{typed}");
            assert!(at(typed, "k").starts_with(&format!("{with_key}://")), "{typed} with a key");
        }
    }

    #[test]
    fn addresses_are_taken_the_way_people_paste_them() {
        for typed in ["localhost:8080", " http://localhost:8080/ ", "http://localhost:8080/v1", "http://localhost:8080/v1/chat/completions"] {
            assert_eq!(base(typed, false).as_deref(), Some("http://localhost:8080/v1"), "{typed}");
        }
        assert_eq!(base("https://x.test/v1beta/openai", false).as_deref(), Some("https://x.test/v1beta/openai"));
        assert_eq!(base("http://localhost:11434/v1", true).as_deref(), Some("http://localhost:11434"));
        for bad in ["", "  ", "ftp://x", "file:///etc/passwd", "http://", "http://:80", "a b", "http://x\nheader = y"] {
            assert_eq!(base(bad, false), None, "{bad}");
        }
        let local = |address: &str| ModelServer { name: String::new(), address: address.into(), ollama: false }.local();
        assert!(local("localhost:1") && local("http://127.0.0.1:1/v1") && local("http://[::1]:1/v1"));
        assert!(!local("https://localhost.evil.test/v1") && !local("http://localhost@evil.test/v1") && !local("https://x.test"));
    }

    #[test]
    fn a_question_reaches_the_server_whole() {
        let (address, asked) = serve(vec![(200, chat(r#"{"a":1}"#, "stop"))]);
        let prompt = "line \"one\"\n\tüç \\n 'x' $HOME `y` {z}\r\n".repeat(3000);
        let schema = json!({"type": "object", "title": "t1"});
        assert_eq!(ask(&agent(&address, false, "m1", "high", "sk-\"1"), &prompt, &schema).unwrap(), json!({"a": 1}));
        let (first, headers, body) = asked.recv().unwrap();
        assert_eq!(first, "POST /v1/chat/completions HTTP/1.1");
        assert!(headers.contains("authorization: bearer sk-\"1\r\n"), "{headers}");
        assert_eq!((&body["model"], &body["reasoning_effort"]), (&json!("m1"), &json!("high")));
        assert_eq!(body["response_format"]["json_schema"]["schema"], schema);
        let sent = body["messages"][0]["content"].as_str().unwrap();
        assert!(sent.starts_with(&prompt) && sent.contains(&schema.to_string()));
    }

    #[test]
    fn a_server_without_schemas_is_asked_again_without_one() {
        let (address, asked) = serve(vec![(400, r#"{"error":"response_format is not supported"}"#.into()), (200, chat("```json\n{\"a\":1}\n```", "stop"))]);
        assert_eq!(ask(&agent(&address, false, "m1", "", ""), "x", &json!({})).unwrap(), json!({"a": 1}));
        let (_, headers, first) = asked.recv().unwrap();
        assert!(first["response_format"].is_object() && first.get("reasoning_effort").is_none() && !headers.contains("authorization"));
        assert!(asked.recv().unwrap().2.get("response_format").is_none());
    }

    #[test]
    fn ollama_gets_room_for_the_whole_request_or_says_no() {
        let answer = json!({"message": {"content": "{\"a\":1}"}, "done_reason": "stop"}).to_string();
        let (address, asked) = serve(vec![(400, r#"{"error":"think value \"high\" is not supported"}"#.into()), (200, answer)]);
        assert_eq!(ask(&agent(&address, true, "qwen", "high", ""), &"x".repeat(60_000), &json!({"title": "t1"})).unwrap(), json!({"a": 1}));
        let (first, _, body) = asked.recv().unwrap();
        assert_eq!(first, "POST /api/chat HTTP/1.1");
        assert!(body["options"]["num_ctx"].as_u64().unwrap() >= 28_000, "{}", body["options"]);
        assert_eq!((&body["truncate"], &body["think"], &body["format"]["title"]), (&json!(false), &json!("high"), &json!("t1")));
        assert_eq!(asked.recv().unwrap().2["think"], json!(true), "a model without levels still thinks");
    }

    #[test]
    fn ollama_only_thinks_about_a_short_text_when_asked_to() {
        let think = |ollama: bool, effort: &str| {
            let AgentKind::Server { setup, .. } = crate::ai::for_a_short_text(&agent("x", ollama, "m", effort, "")) else { unreachable!() };
            (ollama_request(&setup, "p", &json!({}))["think"].clone(), setup.effort)
        };
        assert_eq!((think(true, "").0, think(true, "low").0, think(true, "high").0), (json!(false), json!(false), json!("high")));
        assert_eq!((think(false, "").1, think(false, "low").1), (String::new(), "low".into()), "other servers are asked as set");
    }

    #[test]
    fn what_goes_wrong_is_said_without_the_key() {
        let fails = |status: u16, body: &str| {
            let (address, _asked) = serve(vec![(status, body.into())]);
            ask(&agent(&address, false, "m1", "", "sk-secret"), "x", &json!({})).unwrap_err().to_string()
        };
        assert_eq!(fails(401, r#"{"error":{"message":"Bad key sk-secret"}}"#), "The agent failed: Mine (401) Bad key …");
        assert_eq!(fails(403, r#"[{"error":{"message":"API key not valid"}}]"#), "The agent failed: Mine (403) API key not valid");
        assert_eq!(fails(502, "Bad gateway"), "The agent failed: Mine (502) Bad gateway");
        assert!(fails(200, "<html>").contains("Is the address right?"));
        assert!(fails(200, &chat("sorry", "stop")).contains("not valid JSON"));
        assert!(fails(200, &chat("{\"a\":", "length")).contains("ran out of room"));

        let closed = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().to_string();
        assert!(ask(&agent(&closed, false, "m1", "", ""), "x", &json!({})).unwrap_err().to_string().contains("Mine can't be reached"));
        assert!(ask(&agent(&closed, false, "", "", ""), "x", &json!({})).unwrap_err().to_string().contains("Choose a model"));
    }

    #[test]
    fn cancel_ends_a_request() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap(); // takes the request and never answers
        let server = ModelServer { name: "Mine".into(), address: listener.local_addr().unwrap().to_string(), ollama: false };
        let setup = AgentSetup { model: "m1".into(), ..Default::default() };
        let stop = std::sync::Arc::new(StopSignal::new());
        let later = stop.clone();
        thread::spawn(move || {
            thread::sleep(Duration::from_millis(200));
            later.stop();
        });
        let e = server.ask(&setup, "x", &json!({}), Duration::from_secs(30), &stop).unwrap_err();
        assert!(process::is_stopped(&e), "{e}");
        let e = server.ask(&setup, "x", &json!({}), Duration::from_millis(200), &StopSignal::new()).unwrap_err();
        assert!(e.to_string().contains("didn't answer"), "{e}");
    }

    #[test]
    fn servers_list_their_models() {
        let ids = |agent: AgentKind| agent_models(agent).unwrap().into_iter().map(|m| m.id).collect::<Vec<_>>();
        let (address, asked) = serve(vec![(200, r#"{"data":[{"id":"models/gemini-x"},{"id":"b"},{"id":"text-embedding-3"}]}"#.into())]);
        assert_eq!(ids(agent(&address, false, "", "", "k")), ["b", "gemini-x"]);
        let (first, headers, _) = asked.recv().unwrap();
        assert!(first == "GET /v1/models HTTP/1.1" && headers.contains("bearer k"), "{first} {headers}");

        let (address, asked) = serve(vec![(200, r#"{"models":[{"name":"hf.co/me/mine:Q4"},{"name":"nomic-embed-text"}]}"#.into())]);
        assert_eq!(ids(agent(&address, true, "", "", "")), ["hf.co/me/mine:Q4"]);
        assert_eq!(asked.recv().unwrap().0, "GET /api/tags HTTP/1.1");
        assert!(agent_models(agent("ftp://x", false, "", "", "")).is_err());
    }
}

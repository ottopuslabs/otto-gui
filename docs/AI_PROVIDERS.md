# AI providers

What Otto can use for its AI features, how each one connects, and what each allows. Checked on 2026-12-26;
terms and command line flags change, so check again before relying on a line here.

| Provider | Its own sign-in | API key | What Otto runs |
| --- | --- | --- | --- |
| Claude Code | yes | yes | `claude -p` |
| Codex | yes | yes | `codex exec` |
| OpenCode | yes, everything connected in OpenCode, local models too | in OpenCode itself | `opencode run` |
| GitHub Copilot | yes | GitHub token with the Copilot Requests permission | `copilot --silent` |
| Grok | yes | yes | `grok --output-format json` |
| Ollama | not needed | – | `/api/chat` on this Mac |
| LM Studio | not needed | optional | `/v1/chat/completions` on this Mac |
| Gemini | **no, Google doesn't allow it** | required | Google's OpenAI-compatible API |
| Hugging Face | no | required | Inference Providers |
| OpenRouter | no | required | its OpenAI-compatible API |
| Another server | – | optional | `/v1/chat/completions` at the address you enter |

Otto never signs in to a provider itself. A subscription is used only through the provider's own program, which the
user installed and signed in to. Claude subscription tokens (`sk-ant-oat…`) are refused.

## What the providers say

- **Claude:** other apps may not offer a Claude.ai login or keep its tokens, and developers should use API keys. A user may
  sign in to the unmodified Claude Code with their own subscription, and use of `claude -p` counts toward its limits.
  ([legal page](https://code.claude.com/docs/en/legal-and-compliance),
  [help article](https://support.claude.com/en/articles/15036540))
- **Codex:** `codex exec` is OpenAI's documented way to run it from scripts. We found no statement about desktop apps that
  start it with the user's ChatGPT sign-in.
- **GitHub Copilot:** GitHub documents local apps using the signed-in user's Copilot CLI.
  ([docs](https://docs.github.com/en/copilot/how-tos/copilot-sdk/set-up-copilot-sdk/local-cli))
- **Grok:** headless runs and use from other tools are documented. The terms say nothing about apps that start it.
  ([docs](https://docs.grok.com/build/cli/headless-scripting))
- **Google:** a Google account's sign-in can't be used by other apps, not even through Google's own CLI, and accounts have been
  suspended for it. An API key from Google AI Studio is the way.
  ([forum answer](https://discuss.ai.google.dev/t/can-a-third-party-desktop-app-run-the-official-antigravity-cli-with-the-user-s-own-google-ai-pro-ultra-subscription/190447))

## Local models and Hugging Face

- A model from Hugging Face in GGUF form runs in Ollama with `ollama pull hf.co/<user>/<repository>`, or in LM Studio through its search.
- One you made yourself: `ollama create <name> -f Modelfile`, or serve it with llama.cpp, vLLM or MLX and choose **Another server**.
- Ollama gives a request little room unless told otherwise, and drops what doesn't fit without a word. Otto asks for enough
  room for the whole request, and for an error instead of a shortened one.
- For a commit message Otto tells Ollama not to think, unless Reasoning is Medium or higher: `qwen3:4b` on an M2 took
  7 minutes 39 seconds with thinking and 6.5 seconds without. Reviews keep it: in one try
  the same model found a planted SQL injection with thinking, and nothing without.
- Other servers have a fixed context, set when the model is loaded. Reviews send up to about 60,000 characters at a time:
  32,000 tokens is a good size.
- A request to this Mac may take five times longer than others before Otto gives up.

## What agents can reach

They run in an empty folder. Claude Code, OpenCode and Copilot get no tools; OpenCode through an agent of
Otto's own, because what a user allows OpenCode's agents wins over a general ban. OpenCode 1 and 2 are both supported. Grok keeps only its to-do list, since it takes an empty
list of tools to mean all of them. Codex can't change files, but may read them. Some agents keep a history of their runs on this
Mac; Otto removes its own from OpenCode's.

## Adding one

- Anything that speaks OpenAI's chat completions needs one line in `AgentProvider.all` (App/Sources/Otto/AgentProvider.swift).
- A CLI needs a case in `AgentKind` and its arguments in `ask_program` (core/src/ai.rs): no tools, the prompt over stdin,
  the key only in the environment.
- The real CLIs can be tried without an account by pointing them at a small stand-in server that answers with fixed JSON.

# agent-link

One daemon per Mac that lets any app ask an AI agent through the accounts you already have: an app sends a prompt
and its own tools, and agent-link runs the agent on the right account and streams the reply back.

- **agentlinkd** runs as a LaunchAgent and listens on a private unix socket
  (`~/Library/Application Support/agent-link/agent-link.sock`, mode 0600), one JSON object per line.
  [docs/protocol.md](docs/protocol.md) is the protocol's one description.
- **agent-link** is its command line: `accounts`, `connect`, `remove`, `usage` and `ask`.
- **AgentLink** is the Swift client library (Foundation only) that apps link.

```mermaid
flowchart LR
  App[App: AgentLink client or agent-link ask --json] -->|JSON lines, unix socket| D[agentlinkd]
  D -->|claude -p, stream-json| C[Claude Code: your sign-in, or one folder per extra account]
  D -->|codex app-server, JSON-RPC| X[Codex: your ~/.codex, or one CODEX_HOME per extra account]
  D -->|HTTPS, chat/completions| A[OpenAI-style server: key from the login Keychain]
```

## Accounts

- **Claude, default**: Claude Code's own sign-in, as `claude` uses it in a terminal. Nothing to set up: it runs
  without `CLAUDE_CONFIG_DIR`, and agent-link never signs it in or out.
- **Claude, extra**: `agent-link connect claude <name>` makes a private folder for the account and runs
  `claude auth login` with `CLAUDE_CONFIG_DIR` set to it. Open the address it prints and paste the code back.
  `agent-link remove <name>` signs that folder out and deletes it.
- **Codex, codex**: Codex's own sign-in in `~/.codex`, as `codex` uses it in a terminal. agent-link never signs it in
  or out. A Claude or API account named `codex` from an earlier version keeps the name until it is removed; Codex's
  own sign-in is listed as `codex` after that.
- **Codex, extra**: `agent-link connect codex <name>` makes a private folder for the account, whose config keeps its
  sign-in in a file there, and signs it in through Codex's app-server sign-in. Open the address it prints.
  `agent-link remove <name>` signs that folder out and deletes it.
- **API key**: `agent-link connect api <name> --base-url <url>` reads the key from standard input (typed without
  echo at a terminal) and keeps it in the login Keychain under service `agent-link`. Any OpenAI-style
  chat/completions server works over `https`; plain `http` is accepted only for a server on this Mac.

Claude Code runs with its own tools off, no settings files, only the MCP servers the app names, no
`ANTHROPIC_API_KEY` (the plan pays, never a key it finds), no thinking and no auto memory. Usage (five-hour and
seven-day percent used) comes only from Claude Code's own `rate_limit_event` lines; agent-link never reads a token.
Codex runs the same way: its own tools off, only the app's MCP servers, no `OPENAI_API_KEY`, and usage from its own
rate-limit readings. It runs only on a ChatGPT plan through OpenAI's own servers: an account signed in with an API
key, or set to another model provider or another OpenAI or ChatGPT address, is refused. Codex still reads the `AGENTS.md` in the account's Codex home.

When a session opens without an account named, agent-link picks the provider's account with the most room left,
counting an account with no reading as having room, then the one used longest ago. A named account wins while it
is ready and has room. When a turn hits the provider's limit, the session moves to another account of the same
provider with its conversation. [docs/protocol.md](docs/protocol.md) has the details.

## Sessions

An app opens a session (model, system prompt, MCP servers, allowed tools, working folder) and agent-link starts the
agent at once. The session stays open and warm between turns: `send` a turn, `steer` it with more words, `stop` it,
and `close` the session when done. `run` is all of that for one question. Sessions close with the connection that
opened them.

```
agent-link ask --model claude-haiku-5-5 "What day is it?"
agent-link ask --provider codex "What day is it?"   # Codex's own default model
agent-link ask --json "What day is it?"     # one event per line, for programs in other languages
agent-link usage
```

## Build, test, install

Needs macOS 26 and the Command Line Tools (no Xcode).

```
make test        # the stand-in claude and codex replay recorded streams; no Claude or Codex call
make install     # copies agentlinkd and agent-link to ~/.local/bin and loads the LaunchAgent
make uninstall
```

`AGENT_LINK_LIVE=1 make test` adds the end-to-end check on the real Claude Code, on Claude Haiku, through this
Mac's own sign-in: a few short turns of the plan. `AGENT_LINK_LIVE_LOGIN=1 make test` starts a real sign-in of a
throwaway account up to its link, then cancels it. `AGENT_LINK_LIVE_KEYCHAIN=1 make test` checks the API-key path
with one throwaway login Keychain item, which agentlinkd adds under an account name no other item has and deletes
at the end, and a stub server on loopback. `AGENT_LINK_LIVE_CODEX=1 make test` runs six short turns of Codex's
gpt-6-luna through this Mac's own Codex sign-in, and `AGENT_LINK_LIVE_CODEX_LOGIN=1 make test` starts a Codex
sign-in of a throwaway account in a scratch folder up to its link, then cancels it.

`make install LABEL=<label> AGENT_LINK_HOME=<folder> BIN_DIR=<folder>` installs a second daemon beside the real one,
on its own socket, for checking an install; `make uninstall` with the same `LABEL` and `BIN_DIR` removes it.

The daemon's log is `~/Library/Logs/agentlinkd.log`. `AGENT_LINK_HOME` moves the socket and folders elsewhere, and
`AGENT_LINK_CLAUDE` and `AGENT_LINK_CODEX` name Claude Code's and Codex's paths instead of asking the login shell.

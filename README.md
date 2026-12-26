# agent-link

One daemon per Mac that lets any app ask an AI agent through the accounts you already have: an app sends a prompt
and its own tools, and agent-link runs the agent on the right account and streams the reply back.

It is for people building Mac apps, scripts and tools that want an agent without handling sign-ins, tokens or a
provider's API. [Building an app](docs/building-an-app.md) has a Swift and a Python example to start from.

agent-link is an independent project, not affiliated with Anthropic or OpenAI.

- **agentlinkd** runs as a LaunchAgent and listens on a private unix socket
  (`~/Library/Application Support/agent-link/agent-link.sock`, mode 0600), one JSON object per line.
  [docs/protocol.md](docs/protocol.md) is the protocol's one description.
- **agent-link** is its command line: `accounts`, `connect`, `remove`, `switching`, `usage` and `ask`.
  `agent-link --version` says which version is installed.
- **AgentLink** is the Swift client library (Foundation only) that apps link.

```mermaid
flowchart LR
  App[App: AgentLink client or agent-link ask --json] -->|JSON lines, unix socket| D[agentlinkd]
  D -->|claude -p, stream-json| C[Claude Code: your sign-in, or one folder per extra account]
  D -->|codex app-server, JSON-RPC| X[Codex: your ~/.codex, or one CODEX_HOME per extra account]
  D -->|HTTPS, chat/completions| A[OpenAI-style server: key from the login Keychain]
```

## Set up

You need:

- macOS 26 and the Command Line Tools with Swift 6.2 or later (`xcode-select --install`); Xcode is not needed;
- an account to ask through, any one of:
  - [Claude Code](https://code.claude.com/docs/en/setup) 2.1.322 or later, signed in;
  - [Codex](https://learn.chatgpt.com/docs/codex/cli) (codex-cli) 0.177.4 or later, signed in with ChatGPT;
  - a key for an OpenAI-style server.

```
git clone https://github.com/revvu/agent-link.git
cd agent-link
make install                          # builds, copies both programs to ~/.local/bin and starts agentlinkd
export PATH="$HOME/.local/bin:$PATH"  # if your shell does not look there yet
agent-link accounts                   # your Claude Code (default) or Codex (codex) sign-in should say ready
```

Then ask your first question, the way that matches your account:

```
agent-link ask "What day is it?"                    # Claude Code
agent-link ask --provider codex "What day is it?"   # Codex

# a key for an OpenAI-style server: give the URL of the server that issued the key, which is where the key is sent
agent-link connect api mine --base-url <url>        # asks for the key; save it once
agent-link ask --account mine --model <model> "What day is it?"   # a model that server offers
```

`make uninstall` stops agentlinkd and removes both programs. It leaves the [stored files](#what-is-stored-where), so
`agent-link remove` any accounts you added first.

## Who pays, and the providers' rules

Every turn uses the plan of the account it runs on, or the API key's money. agent-link adds no charge and has no account
of its own. Any program running as you can use it: see [SECURITY.md](SECURITY.md).

You use Claude Code and Codex under your own agreement with Anthropic or OpenAI, and agent-link's license changes none of
that. As their pages read on Dec 24, 2026:

- **Anthropic** lets you sign in to the unmodified Claude Code, which agent-link runs, with your own plan. It
  [does not permit](https://code.claude.com/docs/en/legal-and-compliance) other apps to offer Claude.ai login or to route
  requests through plan credentials on behalf of their users, and tells developers of products to use API keys. An app
  for other people that runs on their Claude plans is a grey area.
- **OpenAI** lets local and open-source apps
  [keep using the Codex sign-in](https://developers.openai.com/codex/app-server#auth-endpoints) that agent-link uses, and
  recommends that they move to its newer Sign in with ChatGPT. It has never allowed the first in commercial or hosted
  services.

If you build a product, API keys are the route both providers document. This is one reading of their rules, not legal
advice; check them yourself.

## Accounts

- **Claude, default**: Claude Code's own sign-in, as `claude` uses it in a terminal. Nothing to set up: it runs
  without `CLAUDE_CONFIG_DIR`, and agent-link never signs it in or out.
- **Claude, extra**: `agent-link connect claude <name>` makes a private folder for the account and prints the
  `claude auth login` command that signs it in. Run it in a terminal and follow Claude Code: the sign-in is between you
  and Claude Code, and agent-link sees neither its address nor its code. Until then `agent-link accounts` lists the
  account as `signed_out`, with the command. `agent-link remove <name>` signs that folder out and deletes it.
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

A session runs on the account it names, or else on the provider's own sign-in (`default` or `codex`). When a turn
hits the provider's limit, the turn ends and says so, and the session stays on its account.

### Switching between accounts

agent-link can instead choose among a provider's accounts. It never does so until you turn it on for this Mac:

```
agent-link switching on       # prints the providers' rules it may meet
agent-link switching off
agent-link switching status   # on or off; off at first
```

On, a session with no account named opens on the provider's account with the most room left, counting an account with
no reading as having room, then the one used longest ago. A named account wins while it is ready and has room. When a
turn hits the provider's limit, the session moves to another account of the same provider with its conversation; send
the turn again to have it answered there. A change holds from the next session or limit, with no restart.

Apps can see the setting, and no call lets them change it. OpenAI's
[Sign in with ChatGPT terms](https://openai.com/policies/sign-in-with-chatgpt-terms/) forbid apps to enable or encourage
rotating accounts; agent-link uses Codex's own sign-in instead, but OpenAI may still object or restrict an account.
Anthropic's [rules for Claude Code](https://code.claude.com/docs/en/legal-and-compliance) assume ordinary, individual
use of a plan. Weigh both before you turn switching on.

[docs/protocol.md](docs/protocol.md) has the details.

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

## What is stored where

| what | where |
| --- | --- |
| Claude Code's and Codex's own sign-ins | where Claude Code and Codex keep them; agent-link never reads a token |
| an extra account's folder | `accounts/claude/<name>` or `accounts/codex/<name>` in agent-link's folder |
| API keys | the login Keychain, under service `agent-link` |
| account names, providers and server addresses | `accounts.json` in agent-link's folder |
| the last usage readings | `usage.json` in agent-link's folder |
| the switching setting | `settings.json` in agent-link's folder |
| a session's working folder, when the app names none | `sessions/<id>` in agent-link's folder, deleted when the session closes |
| the daemon's log | `~/Library/Logs/agentlinkd.log` |

agent-link's folder is `~/Library/Application Support/agent-link`. Prompts and replies are not saved in it.

`AGENT_LINK_HOME` puts that folder, the socket included, elsewhere. `AGENT_LINK_CLAUDE` and `AGENT_LINK_CODEX` name
Claude Code's and Codex's paths instead of asking the login shell.

## Contributing and license

[CONTRIBUTING.md](CONTRIBUTING.md) says how to build and test a change and what is in scope,
[SECURITY.md](SECURITY.md) how to report a security problem, and [CHANGELOG.md](CHANGELOG.md) what each version changes.

agent-link is under the [MIT license](LICENSE), copyright 2026 revvu.

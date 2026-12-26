# agent-link protocol

agentlinkd listens on a unix socket at `~/Library/Application Support/agent-link/agent-link.sock`
(or `$AGENT_LINK_HOME/agent-link.sock`). The socket is mode 0600 in a 0700 folder, and the daemon turns away a peer
of any other user. Each side writes one JSON object per line, ended by a line feed.

The Swift types in `Sources/AgentLink/Protocol.swift` are this document in code; the two must agree.

## Stability

This describes agent-link 0.1. The protocol carries no version of its own: `agent-link --version` gives the version of
the command, which `make install` installs together with the daemon.

Until 1.0, the middle number is the one that may break an app:

- **0.1.0 to 0.1.1** keeps every call, event, field and error code here, with its meaning. It may add optional request
  fields, event fields, account statuses and error codes.
- **0.1 to 0.2** may add calls and kinds of event, and may change or remove anything. The
  [changelog](../CHANGELOG.md) says what an app has to change.

So an app should ignore event fields it does not know, and treat an unknown error code as `failed` and an unknown account
status as not ready. The words of a `message` or `setup` are for people and may change at any time.

The Swift library's public types follow the same rule. What Claude Code, Codex and the models do is theirs to change, and
the agent-link files under its folder are not part of the protocol.

## Requests

Every request has an `id` the client chooses and a `call`. Every event that answers it carries the same `id`, so
one connection can run several calls at once. A call ends with exactly one `done` or one `error` event. An `id`
is unique among a connection's running calls: a second request with the `id` of a call still running gets
`bad_request` under that `id`, and the running call goes on. A line that is not a request gets `bad_request`, under
its `id` when it has one.

Sessions and sign-ins belong to the connection that started them. `send`, `steer`, `stop` and `close` name a
session of their own connection; another connection's session is `unknown_session`. When a connection closes, its sessions close, its running calls stop and its
sign-ins are cancelled, including any still starting at that moment.

One `connect`, `remove` or `open` of an account runs at a time:

- Starting a Codex sign-in (`connect` with `provider` `codex`) is `busy` while anything else of that account runs: a
  sign-in, another `connect`, a `remove` or an `open`. It never waits.
- A Claude or API `connect`, a `remove` or an `open` is `busy` while a sign-in of that account runs, and otherwise waits for
  the one running before it. That holds for an account whose first sign-in has not finished yet, too.

| call | fields | events before `done` |
| --- | --- | --- |
| `accounts` | | `accounts` |
| `connect` | `account`, `provider` (`claude`, `codex` or `api`); api: `baseURL`, `key` | claude: `run_command`; codex: `open_url` |
| `remove` | `account` | |
| `usage` | | `usage` (every Claude and Codex account) |
| `open` | `model` (optional for Codex); optional `provider`, `account`, `system`, `mcpServers`, `allowedTools`, `cwd`, `effort` | `opened` |
| `send` | `sessionId`, `text` | `text`, `tool_call`, `usage`, `cut_off` |
| `steer` | `sessionId`, `text` | |
| `stop` | `sessionId` | |
| `close` | `sessionId` | |
| `run` | as `open`, plus `text` | `opened`, then as `send` |

- `provider` is `claude` or `codex`: whose account the session runs on. Without `provider` or `account` it is
  `claude`. `account` names the account (see Routing); an account of another provider than
  `provider` is `bad_request`. An API account is named by `account` alone and is never routed.
- `default` is Claude Code's own sign-in and `codex` is Codex's own (`~/.codex`). agent-link never signs either in
  or out: `connect` and `remove` of them are refused. An account named `codex` saved by an earlier version stands
  in place of Codex's own until it is removed (see below).
- `model` is the model's full id. A Codex session without one uses the account's own default model.
- `open` starts the agent at once, so the first `send` finds it warm.
  A session stays open between turns until `close`, or until the connection that opened it closes.
- `mcpServers` is Claude Code's `mcpServers` table, passed to `--mcp-config` as given.
  `allowedTools` are allowed up front; Claude Code's own tools are all off. For Codex, see Codex sessions.
- `cwd` is the folder the agent works in. Without it, each session gets a fresh empty folder, removed at `close`.
- `steer` adds its words to the running turn. Claude Code ends the turn where it is and answers them; Codex takes
  them into the turn it is running (`turn/steer`). The rest of the reply comes on the turn's own `send` stream,
  which then ends with `done`.
- `stop` ends the running turn: its `send` stream gets `cut_off` with reason `stopped`, then `done`. The session
  stays open. `stop` with no turn running is `done` with nothing to stop.
- `run` is `open`, `send` and `close` in one call.

### Routing

A session on Claude or Codex runs on one account of that provider at a time, named in `opened`'s `account`. Which one
depends on whether switching between accounts is on for this Mac.

Switching is one setting in agent-link's own folder (`settings.json`, `{"switching": true}`), and it is off when the
file is absent or does not say. Only its owner sets it, with `agent-link switching on` or `off`: no call changes it, and
`accounts` reports it as `switching`. The daemon reads it at each `open` and each limit, so a change needs no restart.

With switching off:

- The session runs on the `account` it names, else on the provider's own sign-in, `default` or `codex`, whatever room it
  has. If that account cannot answer, the turns say what is wrong.
- A turn that ends on the provider's typed limit gets `cut_off` with reason `limit` and no `movedTo`, and the session
  stays where it is.

With switching on, the daemon picks the account at `open`:

- A named `account` wins while it is healthy: ready, and with room by its last reading.
- Otherwise the provider's accounts are tried in order, and the first healthy one wins. Each is judged once the
  session holds it, as it is then: one being signed in, no longer ready, or without room (a Codex account's
  reading taken fresh) gives way to the next. The order is the most room first, then the one whose last turn
  started longest ago (never used first; a turn counts from when the agent took it), then by name. Room is 100 less
  the fuller window's percent used; an account with no reading counts as having all its room. A window whose reset
  time has passed counts as empty. A reading the provider marked `rejected` keeps when it was said, and only a
  window that resets after that can end it. It has no room until the window that ran out (one at 100%) among those
  resets; after that its room is what its other windows leave. A refusal no full window explains has no room until
  every such window resets, and with none, until a reading says otherwise.
- With no healthy account, the session opens on the first ready one, else on the first in order, and its turns say
  what is wrong.

When a turn ends on the provider's typed limit (Claude Code's `rejected` rate limit, Codex's `usageLimitExceeded`),
the account's reading is marked `rejected`, and with switching on the session moves to another healthy account of the same provider
at the turn's end, with the conversation so far, and keeps its `sessionId`. The turn's `done` comes after the move,
and a `send` before it is refused with `busy`. The turn's `cut_off` with reason `limit` names that account in `movedTo`; without
`movedTo` no other account could take it, and the session stays where it was. The turn that hit the limit is not
run again: send it again to have it answered on the new account. The conversation reaches Claude Code as words
before the next message, and Codex as earlier messages of its new thread (`thread/inject_items`). It holds only
turns the account's session took, with the steers it took: a turn stopped before its words were sent is not part
of it. A session closed while it moves ends there, and the account it was moving to gets nothing.

### Codex sessions

Each Codex session is one `codex app-server` (codex-cli 0.177.4 or later) over standard input and output, kept warm
between turns, with one ephemeral thread: nothing of it is saved to disk. A request Codex leaves unanswered for a
minute ends that app-server. Before anything reaches the account's service (its limits, its thread, each turn),
the daemon checks with Codex's typed `config/read`, as read for the session's folder, then `account/read`, that the
account is signed in to a ChatGPT plan through OpenAI's own servers: a config (or the profile it selects) naming
another model provider, an `openai_base_url` or a `chatgpt_base_url` other than OpenAI's own
(`https://chatgpt.com/backend-api/`, which Codex reports when none is set) is `not_plan` before the account is read, since
reading it can reach the ChatGPT address, and a sign-in with an API key is `not_plan` too; nothing is sent. So is a Codex below codex-cli 0.177.4, as `too_old`, before any app-server starts. It runs with no approvals asked
(`approvalPolicy` `never`), a read-only sandbox and none of `OPENAI_API_KEY`, `CODEX_API_KEY` or the other variables
that would make Codex use a key or sign-in other than the account's own. Every request Codex makes of the daemon,
such as an approval to run a command, gets no.

Codex's own tools (its shell, web search, image tools, plugins, apps and the rest) are off, through config
overrides on the thread. The app's `mcpServers` go in the same way, each as Codex's `mcp_servers` entry: `command`,
`args`, `env`, `cwd`, or `url` with `headers` as `http_headers`. Their tools are approved up front, and when
`allowedTools` names tools in Claude Code's `mcp__<server>__<tool>` form, only those of each server are enabled.
Overrides merge into the account's own config, so every MCP server that config names, as read for the session's
folder (its project's config included), is turned off by name. An app's server with the name of one of those is
refused with `bad_request`, since it would take on that server's other settings. So is a server name, the app's or
the config's, other than letters, digits, `-` and `_`, since Codex splits an override's path at every dot, and a
config whose MCP servers cannot be read. `effort` is the model's reasoning
effort. Should one of Codex's own tools start anyway, it shows as a `tool_call` named `codex:<kind>` (such as
`codex:commandExecution`), with no `input`.

Settings of the account's own config that these overrides do not name still apply, such as its `model` when the
app names none. Codex also always reads the instructions file `AGENTS.md` in the account's Codex home (`~/.codex`
for `codex`); a working folder's `AGENTS.md` is not read.

Usage comes from Codex's `account/rateLimits/read` at `open` and its `account/rateLimits/updated` during turns.
A window of 300 minutes is `fiveHour` and one of 10080 minutes `sevenDay`; a plan that reports only one of them
shows only that one.

A turn Codex refuses with its typed `unauthorized`, a sign-in it could not refresh, ends with `not_ready` and
marks the account `signed_out` until it is signed in again: its sign-in file has a new date, or, for a sign-in kept
with no file, Codex refreshes it when asked and then reads the account's limits, which needs the sign-in to work
(Codex answers a failed refresh with the identity it had). Only a refresh asked about the current mark ends it: a
newer refusal while the refresh runs stands. A turn that started after the mark and completes ends it too. A refusal that comes after a new sign-in was saved marks nothing. No other failure marks it, whatever its words.

### Signing in an extra Codex account

1. Send `connect` with `provider` `codex` and a new `account` name.
2. The daemon makes a 0700 folder for the account, whose `config.toml` keeps its sign-in in a file there
   (`cli_auth_credentials_store = "file"`), and starts `codex app-server` with `CODEX_HOME` set to it.
3. A folder whose config keeps the sign-in other than in a file there, or sends Codex's traffic other than to
   OpenAI's own servers, is refused, and left as it was.
4. The daemon starts OpenAI's app-server sign-in (`account/login/start`, type `chatgpt`), and the call sends
   `open_url` with its `url`: the client opens it in a browser. The daemon never opens one itself.
5. The call ends with `done` once Codex reports the sign-in finished and the account signed in, or `error`.

A sign-in that does not finish leaves no account. What happens to the folder depends on how the sign-in ended: with
success, with a failure, or cut off with neither, as when the connection closed first. One cut off may have saved a
sign-in.

- An account already saved keeps its folder as it was.
- After a failure, the folder is deleted if this call made it, and left as it was if it was there before.
- Cut off, a folder that was there before is left as it was.
- Otherwise, after success or cut off in a folder this call made, the daemon signs the folder out with `codex logout` in
  it and deletes it. The folder counts as signed out once its sign-in file is gone; until that is certain it stays, and
  the `error` names it: `connect` that account again, then `remove` it.

A new account that signs in but cannot be saved is signed out again and its folder deleted, by the same rule.

`remove` of an extra Codex account signs its folder out the same way, then deletes it.

An extra account's folder is `unsafe_home` when it, its sign-in file, its `config.toml`, or agent-link's accounts
folders above it is a link (Codex follows links, its sign-in file's too when it saves one), when its sign-in file or
`config.toml` has a second name elsewhere (a hard link), when it is not directly in agent-link's Codex accounts
folder, or when its config keeps the sign-in other than in a file there. It is checked again before each turn. No
session opens or runs a turn on it, and `connect` and `remove` refuse it and leave it as it is.

An account named `codex` saved by a version before Codex accounts keeps its name and can be removed; Codex's own
sign-in is listed as `codex` once it is.

### Signing in an extra Claude account

The person signs in through Claude Code itself, in their own terminal; the daemon and the client see neither the
sign-in address nor its code.

1. Send `connect` with `provider` `claude` and a new `account` name (lowercase letters, digits and hyphens).
2. The daemon makes a 0700 folder for the account and saves the account. It starts no sign-in.
3. The call sends `run_command` with `command`, the shell command that signs the account in: `claude auth login` with
   `CLAUDE_CONFIG_DIR` set to the folder. Then it ends with `done`. Show the command to the person to run.
4. `accounts` lists the account as `signed_out`, with the command in its `setup`, until Claude Code reports it signed in.

`connect` of an account already there gives its command again and keeps its folder and any sign-in in it. A folder left
by an earlier version is taken in the same way. When the account cannot be saved, a folder this call made is deleted.
Finish or end the command in the terminal before `remove`: a sign-in that finishes after it is Claude Code's alone, and
`connect` then `remove` of the same name signs it out.

`remove` of an extra Claude account runs `claude auth logout` with that account's own `CLAUDE_CONFIG_DIR`, then
deletes its folder. API accounts keep their key in the login Keychain under service `agent-link`; `remove` deletes it.
The account is removed only once all of that is done: when Claude Code is missing, the logout fails and Claude Code
does not then report the account signed out, the folder cannot be deleted or the key cannot be deleted, `remove` ends with `error`, the account stays
listed, and `remove` can be sent again.

An API account's `baseURL` must be `https`, or plain `http` only to this Mac (`localhost`, `127.0.0.1` or `::1`),
so a key and prompts never cross a network unencrypted; any other address is `bad_request` at `connect`. An account
saved before this rule is listed with status `not_https` and is `refused` at `open`. A server's redirect is held to
the same rule: one to any other address is not followed, and the turn ends with `error`.

`connect` of an API account adds the key as a new login Keychain item, then saves the account's `baseURL` and that
item's name together in one write of the accounts file, and only then deletes the item of the key it replaced. So an
account never pairs one server's address with another server's key, even when the write fails or the daemon stops
part way, and two agent-link homes with an account of the same name keep separate keys.

When a replaced key's old item cannot be deleted, `connect` still ends with `done`, and that `done` carries a
`message` naming the unused item (service `agent-link` and its account name, never the key) so it can be deleted
by hand.

A folder or accounts file whose presence cannot be read, for example because a folder above it cannot be opened, is
never taken for absent: the call ends with `error` and nothing is removed.

## Events

| event | fields |
| --- | --- |
| `opened` | `sessionId`, `account`: the account the session runs on |
| `text` | `text`: the next piece of the reply |
| `tool_call` | `name`, `input`: a tool the agent called (it runs the tool itself, through the app's MCP server) |
| `usage` | `usage`: a list of `{account, provider, status, fiveHour, sevenDay, readAt, rejectedAt}` |
| `cut_off` | `reason`: `stopped`, `limit` (the provider refused for its rate limit; `movedTo` names the account the session moved to, if switching is on and one could take it) or `exited` (the agent ended mid-turn, or an API server's stream stopped before it said the reply was finished) |
| `open_url` | `url` |
| `run_command` | `command`: a shell command for the person to run in a terminal |
| `accounts` | `accounts`: a list of `{name, provider, status, setup, baseURL}`; `switching`: whether switching between accounts is on for this Mac |
| `done` | optional `message`, after `connect`: a note, such as an old key item that could not be deleted |
| `error` | `code`, `message` |

A window is `{usedPercent, resetsAt}`: percent used, 0 to 100, and Unix seconds. Usage comes only from what the
agent itself reports: Claude Code's `rate_limit_event` lines, so a Claude account shows no windows until a turn has
run on it, and Codex's rate-limit readings, from a session's `open` on. agent-link never reads a token. `readAt` is
when the reading was taken and `rejectedAt` when the provider last said `rejected`, both in Unix seconds;
`rejectedAt` is absent once it says otherwise.

Account `status` is `ready`, `signed_out`, `not_found`, `too_old`, `not_plan` (a Codex account signed in other
than to a ChatGPT plan through OpenAI's own servers), `unsafe_home` (an extra Codex account's folder agent-link cannot vouch
for), `no_key`, `not_https` (an API account whose saved address is plain `http` to another machine) or
`keychain_error` (the login Keychain could not be read, for example while it is locked); `setup` says what to do
when not ready.

### Error codes

`bad_request`, `unknown_account`, `unknown_session`, `not_ready` (Claude Code or Codex is missing, too old or signed
out, Codex refused the account's sign-in, is not on a ChatGPT plan, or the account's folder is unsafe; the message
is the setup line), `no_key`, `busy` (a turn is already running in the session, or the account is busy as described under the calls),
`no_turn` (steer with no turn running),
`refused`, `failed`. A client that cannot reach the socket reports `not_running`.

## Example

```
→ {"call":"run","id":"1","model":"claude-haiku-5-5","text":"Say hi"}
← {"event":"opened","id":"1","sessionId":"6f1c…","account":"default"}
← {"event":"text","id":"1","sessionId":"6f1c…","text":"Hi"}
← {"event":"usage","id":"1","sessionId":"6f1c…","usage":[{"account":"default","fiveHour":{"resetsAt":1796261400,"usedPercent":12},"provider":"claude","readAt":1796250000,"sevenDay":{"resetsAt":1796317200,"usedPercent":40},"status":"allowed"}]}
← {"event":"text","id":"1","sessionId":"6f1c…","text":" there."}
← {"event":"done","id":"1","sessionId":"6f1c…"}
```

`agent-link ask --json` prints exactly these event lines, for programs in other languages to read.

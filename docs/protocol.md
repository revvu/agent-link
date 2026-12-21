# agent-link protocol

agentlinkd listens on a unix socket at `~/Library/Application Support/agent-link/agent-link.sock`
(or `$AGENT_LINK_HOME/agent-link.sock`). The socket is mode 0600 in a 0700 folder, and the daemon turns away a peer
of any other user. Each side writes one JSON object per line, ended by a line feed.

The Swift types in `Sources/AgentLink/Protocol.swift` are this document in code; the two must agree.

## Requests

Every request has an `id` the client chooses and a `call`. Every event that answers it carries the same `id`, so
one connection can run several calls at once. A call ends with exactly one `done` or one `error` event. An `id`
is unique among a connection's running calls: a second request with the `id` of a call still running gets
`bad_request` under that `id`, and the running call goes on. A line that is not a request gets `bad_request`, under
its `id` when it has one.

Sessions and sign-ins belong to the connection that started them. `send`, `steer`, `stop` and `close` name a
session of their own connection; another connection's session is `unknown_session`. Only the connection that
started a sign-in can send its `code`. When a connection closes, its sessions close, its running calls stop and its
sign-ins are cancelled, including any still starting at that moment.

One `connect`, `remove` or `open` of an account runs at a time:

- Starting a Claude sign-in (`connect` with `provider` `claude` and no `code`) is `busy` while anything else of that
  account runs: a sign-in, an API `connect`, a `remove` or an `open`. It never waits.
- An API `connect`, a `remove` or an `open` is `busy` while a Claude sign-in of that account runs, and otherwise
  waits for the one running before it.
- Sending a sign-in's `code` is never `busy`: it goes to the sign-in this connection started, or is `bad_request`.

| call | fields | events before `done` |
| --- | --- | --- |
| `accounts` | | `accounts` |
| `connect` | `account`, `provider` (`claude` or `api`); api: `baseURL`, `key`; claude, second call: `code` | claude: `open_url`, `paste_code` |
| `remove` | `account` | |
| `usage` | | `usage` (every Claude account) |
| `open` | `model`; optional `account`, `system`, `mcpServers`, `allowedTools`, `cwd`, `effort` | `opened` |
| `send` | `sessionId`, `text` | `text`, `tool_call`, `usage`, `cut_off` |
| `steer` | `sessionId`, `text` | |
| `stop` | `sessionId` | |
| `close` | `sessionId` | |
| `run` | as `open`, plus `text` | `opened`, then as `send` |

- `account` defaults to `default`, Claude Code's own sign-in.
  agent-link never signs `default` in or out: `connect default` and `remove default` are refused.
- `open` starts the agent at once, so the first `send` finds it warm.
  A session stays open between turns until `close`, or until the connection that opened it closes.
- `mcpServers` is Claude Code's `mcpServers` table, passed to `--mcp-config` as given.
  `allowedTools` are allowed up front; Claude Code's own tools are all off.
- `cwd` is the folder the agent works in. Without it, each session gets a fresh empty folder, removed at `close`.
- `steer` ends the running turn where it is and sends its words. The rest of the reply comes on the turn's own
  `send` stream, which then ends with `done`.
- `stop` ends the running turn: its `send` stream gets `cut_off` with reason `stopped`, then `done`. The session
  stays open. `stop` with no turn running is `done` with nothing to stop.
- `run` is `open`, `send` and `close` in one call.

### Signing in an extra Claude account

1. Send `connect` with `provider` `claude` and a new `account` name (lowercase letters, digits and hyphens).
2. The daemon makes a 0700 folder for the account and runs `claude auth login` with `CLAUDE_CONFIG_DIR` set to it.
3. The call sends `open_url` with `url`: the client opens it in a browser. The daemon never opens one itself.
4. When the call sends `paste_code`, send a second `connect` for the same account with `code`.
5. The first call ends with `done` once Claude Code reports the account signed in, or `error` otherwise.

A sign-in that does not finish leaves no account. What happens to the folder depends on how the login ended: with
success, with a failure, or with no exit status, as when the connection closed before it ended. A login with no exit
status may have saved a sign-in, whether by a pasted code or in the browser alone.

- An account already saved keeps its folder as it was.
- After a failure, the folder is deleted if this call made it, and left as it was if it was there before.
- With no exit status, a folder that was there before is left as it was.
- Otherwise, after success or with no exit status in a folder this call made, the daemon signs the folder out and
  deletes it. When Claude Code cannot confirm it signed out, the folder stays and the `error` names it: `connect`
  that account again, then `remove` it.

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

A new Claude account that signs in but cannot be saved is signed out again and its folder deleted. If it cannot be
signed out for certain, the folder stays and the `error` says so.

When a replaced key's old item cannot be deleted, `connect` still ends with `done`, and that `done` carries a
`message` naming the unused item (service `agent-link` and its account name, never the key) so it can be deleted
by hand.

A folder or accounts file whose presence cannot be read, for example because a folder above it cannot be opened, is
never taken for absent: the call ends with `error` and nothing is removed.

## Events

| event | fields |
| --- | --- |
| `opened` | `sessionId` |
| `text` | `text`: the next piece of the reply |
| `tool_call` | `name`, `input`: a tool the agent called (it runs the tool itself, through the app's MCP server) |
| `usage` | `usage`: a list of `{account, provider, status, fiveHour, sevenDay, readAt}` |
| `cut_off` | `reason`: `stopped`, `limit` (the provider refused for its rate limit) or `exited` (the agent ended mid-turn, or an API server's stream stopped before it said the reply was finished) |
| `open_url` | `url` |
| `paste_code` | |
| `accounts` | `accounts`: a list of `{name, provider, status, setup, baseURL}` |
| `done` | optional `message`, after `connect`: a note, such as an old key item that could not be deleted |
| `error` | `code`, `message` |

A window is `{usedPercent, resetsAt}`: percent used, 0 to 100, and Unix seconds. Usage comes only from Claude
Code's `rate_limit_event` lines, so an account shows no windows until a turn has run on it. agent-link never reads a
token.

Account `status` is `ready`, `signed_out`, `not_found`, `too_old`, `no_key`, `not_https` (an API account whose
saved address is plain `http` to another machine) or `keychain_error` (the login Keychain could not be read, for
example while it is locked); `setup` says what to do when not ready.

### Error codes

`bad_request`, `unknown_account`, `unknown_session`, `not_ready` (Claude Code is missing, too old or signed out; the
message is the setup line), `no_key`, `busy` (a turn is already running in the session, or the account is busy as described under the calls),
`no_turn` (steer with no turn running),
`refused`, `failed`. A client that cannot reach the socket reports `not_running`.

## Example

```
→ {"call":"run","id":"1","model":"claude-haiku-5-5","text":"Say hi"}
← {"event":"opened","id":"1","sessionId":"6f1c…"}
← {"event":"text","id":"1","sessionId":"6f1c…","text":"Hi"}
← {"event":"usage","id":"1","sessionId":"6f1c…","usage":[{"account":"default","fiveHour":{"resetsAt":1796261400,"usedPercent":12},"provider":"claude","readAt":1796250000,"sevenDay":{"resetsAt":1796317200,"usedPercent":40},"status":"allowed"}]}
← {"event":"text","id":"1","sessionId":"6f1c…","text":" there."}
← {"event":"done","id":"1","sessionId":"6f1c…"}
```

`agent-link ask --json` prints exactly these event lines, for programs in other languages to read.

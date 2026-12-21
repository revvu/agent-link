# agent-link protocol

agentlinkd listens on a unix socket at `~/Library/Application Support/agent-link/agent-link.sock`
(or `$AGENT_LINK_HOME/agent-link.sock`). The socket is mode 0600 in a 0700 folder, and the daemon turns away a peer
of any other user. Each side writes one JSON object per line, ended by a line feed.

The Swift types in `Sources/AgentLink/Protocol.swift` are this document in code; the two must agree.

## Requests

Every request has an `id` the client chooses and a `call`. Every event that answers it carries the same `id`, so
one connection can run several calls at once. A call ends with exactly one `done` or one `error` event.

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
5. The first call ends with `done` once Claude Code reports the account signed in, or `error` otherwise. A sign-in
   that does not finish leaves no account and no folder behind.

`remove` of an extra Claude account runs `claude auth logout` with that account's own `CLAUDE_CONFIG_DIR`, then
deletes its folder. API accounts keep their key in the login Keychain under service `agent-link`; `remove` deletes it.

## Events

| event | fields |
| --- | --- |
| `opened` | `sessionId` |
| `text` | `text`: the next piece of the reply |
| `tool_call` | `name`, `input`: a tool the agent called (it runs the tool itself, through the app's MCP server) |
| `usage` | `usage`: a list of `{account, provider, status, fiveHour, sevenDay, readAt}` |
| `cut_off` | `reason`: `stopped`, `limit` (the provider refused for its rate limit) or `exited` (the agent ended mid-turn) |
| `open_url` | `url` |
| `paste_code` | |
| `accounts` | `accounts`: a list of `{name, provider, status, setup, baseURL}` |
| `done` | |
| `error` | `code`, `message` |

A window is `{usedPercent, resetsAt}`: percent used, 0 to 100, and Unix seconds. Usage comes only from Claude
Code's `rate_limit_event` lines, so an account shows no windows until a turn has run on it. agent-link never reads a
token.

Account `status` is `ready`, `signed_out`, `not_found`, `too_old` or `no_key`; `setup` says what to do when not ready.

### Error codes

`bad_request`, `unknown_account`, `unknown_session`, `not_ready` (Claude Code is missing, too old or signed out; the
message is the setup line), `no_key`, `busy` (a turn is already running), `no_turn` (steer with no turn running),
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

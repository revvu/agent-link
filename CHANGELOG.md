# Changelog

What changes for people and apps that use agent-link, newest first. [The protocol's stability
note](docs/protocol.md#stability) says what each kind of version may change.

## 0.1.0 - 2026-12-26

The first version.

- `agentlinkd`, one daemon per Mac, runs Claude Code, Codex or an OpenAI-style server for any app, over a private unix
  socket.
- `agent-link`, its command line: `accounts`, `connect`, `remove`, `switching`, `usage`, `ask` and `--version`.
- `AgentLink`, the Swift client library.
- Sessions stay warm between turns and can be steered and stopped, and an app can give the agent its own tools as MCP
  servers.
- Switching between a provider's accounts is off until the Mac's owner turns it on.
- A connection whose other end has closed ends alone: a write to it never ends your app or `agentlinkd`.
- A Claude Code or Codex that closes its input loses only its own turn: `agentlinkd` keeps running, and the session's
  next turn gets a fresh agent.

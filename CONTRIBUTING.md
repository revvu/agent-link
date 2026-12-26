# Contributing

Issues and pull requests are welcome. For anything larger than a fix, open an issue first, so we agree on it before you
write it.

## Build and test

You need macOS 26 and the Command Line Tools with Swift 6.2 or later (`xcode-select --install`); Xcode is not needed.

```
make build
make test
```

`make test` runs against stand-ins for Claude Code and Codex that replay recorded streams. It makes no Claude or Codex
call and needs neither installed. GitHub runs it on macOS 26 for every pull request.

If `xcode-select -p` names Xcode, run `DEVELOPER_DIR=/Library/Developer/CommandLineTools make test`: the Makefile uses
the Command Line Tools' copy of Swift Testing.

These checks use something real, so each runs only on its own switch:

| command | what it uses |
| --- | --- |
| `AGENT_LINK_LIVE=1 make test` | the real Claude Code on Claude Haiku, through this Mac's own sign-in: a few short turns of the plan |
| `AGENT_LINK_LIVE_LOGIN=1 make test` | the command `connect claude` gives for a throwaway account, up to Claude Code's sign-in link, then cancelled |
| `AGENT_LINK_LIVE_KEYCHAIN=1 make test` | one throwaway login Keychain item, which agentlinkd adds under an account name no other item has and deletes at the end, and a stub server on loopback |
| `AGENT_LINK_LIVE_CODEX=1 make test` | six short turns of Codex's gpt-6-luna, through this Mac's own Codex sign-in |
| `AGENT_LINK_LIVE_CODEX_LOGIN=1 make test` | a Codex sign-in of a throwaway account in a scratch folder, up to its link, then cancelled |

To try an install beside the one you use, give it its own label, socket and folder:

```
make install LABEL=<label> AGENT_LINK_HOME=<folder> BIN_DIR=<folder>
make uninstall LABEL=<label> BIN_DIR=<folder>
```

## What fits

agent-link does one job: it runs an agent on an account the person already has and streams the reply to an app.

In scope:

- fixes, and keeping up with new Claude Code and Codex versions;
- clearer errors and documents;
- small protocol additions that more than one app needs.

Out of scope for now:

- Linux, and macOS before 26;
- ready-made signed programs and a Homebrew formula;
- anything that reads a provider's tokens, carries its sign-in, or lets an app turn account switching on.

## Pull requests

- Keep each to one change, with a test that fails without it.
- A change to the protocol updates `Sources/AgentLink/Protocol.swift` and [docs/protocol.md](docs/protocol.md)
  together, within its [stability note](docs/protocol.md#stability).
- Add a line to [CHANGELOG.md](CHANGELOG.md) when people or apps will notice the change.
- `make test` runs the examples in [docs/building-an-app.md](docs/building-an-app.md) as they are written there.
- Name commits `type: summary`, such as `fix: close a session whose folder is gone`.

Your contribution is under this repository's [MIT license](LICENSE), as GitHub's terms set by default.

Report a security problem as [SECURITY.md](SECURITY.md) says, not in an issue.

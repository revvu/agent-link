# Building an app on agent-link

An app talks to agentlinkd, and agentlinkd runs the agent. Your app never handles a sign-in or a token.

Start with agent-link installed and an account that is ready:

```
make install          # in a copy of this repository
agent-link accounts   # default (Claude) or codex should say ready
```

There are three ways in:

| your app | use |
| --- | --- |
| wants one answer, in any language | run `agent-link ask --json "…"` and read one event per line |
| is written in Swift | link the `AgentLink` library, as in [the Swift example](#swift-a-chat-that-stays-warm) |
| is in another language, and wants a conversation or its own tools | speak the protocol over the socket, as in [the Python example](#python-an-agent-with-your-apps-own-tool) |

Both examples run as they are, and every turn is a turn of your plan. They name Claude Haiku. To use Codex, pass
`provider` `codex` and leave out `model`.

## Swift: a chat that stays warm

One session answers every line you type, so the agent starts once and remembers the conversation. Put these two files in
a new folder and run `swift run`. To build without running, name the product: `swift build --product chat`. A plain
`swift build` also compiles a plugin of one of agent-link's dependencies, which the Command Line Tools cannot link.

`Package.swift`:

```swift
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "chat",
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(url: "https://github.com/revvu/agent-link.git", .upToNextMinor(from: "0.1.0")),
    ],
    targets: [
        .executableTarget(name: "chat", dependencies: [.product(name: "AgentLink", package: "agent-link")]),
    ]
)
```

`Sources/chat/main.swift`:

```swift
import AgentLink
import Foundation

func show(_ text: String) { FileHandle.standardOutput.write(Data(text.utf8)) }

do {
    let link = try AgentLinkClient()
    let chat = try await link.open(model: "claude-haiku-5-5", system: "Answer in one or two short sentences.")
    show("Ask something. An empty line ends the chat.\n")
    while let line = readLine(), !line.isEmpty {
        for try await event in link.send(chat, line) {
            switch event.event {
            case .text: show(event.text ?? "")
            case .cutOff: show("\n(The reply ended early: \(event.reason ?? "unknown").)")
            default: break
            }
        }
        show("\n")
    }
    try await link.close(chat)
} catch let error as AgentLinkError {
    show("\(error.message)\n")
    exit(1)
}
```

`link.steer(chat, "…")` adds words to a running turn and `link.stop(chat)` ends it. Both are called while `send`'s events
are still coming, from another task.

## Python: an agent with your app's own tool

The agent has no tools but the ones your app gives it, as [MCP](https://modelcontextprotocol.io) servers. This app gives
it one, which reads the app's notes. The file is both the app and its tool server: the agent starts it again with
`--tools`.

Save it as `notes.py` and run `python3 notes.py "Where is the spare key?"`. It needs nothing but Python 3.

```python
import json, os, socket, sys

NOTES = {
    "garage": "The spare key is under the blue paint tin.",
    "groceries": "Oat milk, rye bread, two lemons.",
}


def serve_tools():
    """An MCP server on standard input and output: one JSON-RPC message per line."""
    tool = {
        "name": "read_note",
        "description": "Reads one of the user's notes. Titles: " + ", ".join(NOTES),
        "inputSchema": {"type": "object", "properties": {"title": {"type": "string"}}, "required": ["title"]},
    }
    for line in sys.stdin:
        request = json.loads(line)
        if "id" not in request:
            continue
        reply = {"jsonrpc": "2.0", "id": request["id"]}
        if request["method"] == "initialize":
            reply["result"] = {
                "protocolVersion": request["params"]["protocolVersion"],
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "notes", "version": "1.0"},
            }
        elif request["method"] == "tools/list":
            reply["result"] = {"tools": [tool]}
        elif request["method"] == "tools/call":
            note = NOTES.get(request["params"]["arguments"].get("title"), "There is no such note.")
            reply["result"] = {"content": [{"type": "text", "text": note}]}
        else:
            reply["error"] = {"code": -32601, "message": "Unknown method"}
        print(json.dumps(reply), flush=True)


def ask(question):
    home = os.environ.get("AGENT_LINK_HOME") or os.path.expanduser("~/Library/Application Support/agent-link")
    link = socket.socket(socket.AF_UNIX)
    try:
        link.connect(os.path.join(home, "agent-link.sock"))
    except OSError:
        sys.exit("agentlinkd is not running.")
    request = {
        "id": "1",
        "call": "run",
        "model": "claude-haiku-5-5",
        "system": "Answer from the user's notes, in one short sentence.",
        "mcpServers": {"notes": {"command": sys.executable, "args": [os.path.abspath(__file__), "--tools"]}},
        "allowedTools": ["mcp__notes__read_note"],
        "text": question,
    }
    link.sendall(json.dumps(request).encode() + b"\n")
    for line in link.makefile(encoding="utf-8", newline="\n"):
        event = json.loads(line)
        if event["event"] == "text":
            print(event["text"], end="", flush=True)
        elif event["event"] == "tool_call":
            print(f"[{event['name']} {json.dumps(event.get('input'))}]", file=sys.stderr)
        elif event["event"] == "cut_off":
            print(f"\nThe reply ended early: {event['reason']}.", file=sys.stderr)
        elif event["event"] == "error":
            sys.exit(event["message"])
        elif event["event"] == "done":
            print()
            return
    sys.exit("agentlinkd closed the connection.")


if sys.argv[1:] == ["--tools"]:
    serve_tools()
else:
    ask(" ".join(sys.argv[1:]) or "Where is the spare key?")
```

## What to plan for

- **No account is ready.** `open`, `send` and `run` can end with `not_ready`, and the message says what the person
  should do. Show it as it is. Handle it when sending too: a signed-out Claude Code can still answer `open` with
  `opened`.
- **The plan's limit.** The turn ends with `cut_off` and reason `limit`. The message was not answered: let the person send
  it again later. If the event has `movedTo`, sending it again now is enough.
- **The connection owns its sessions.** When your app quits or closes the connection, its sessions close. Nothing is saved,
  so keep the conversation yourself if you want it back.
- **Who pays.** Each turn uses the plan or key of the person running your app. Read
  [who pays, and the providers' rules](../README.md#who-pays-and-the-providers-rules) before you hand your app to others.
- **Versions.** [The stability note](protocol.md#stability) says what may change. In Swift, `.upToNextMinor` keeps you
  within what stays the same.

[protocol.md](protocol.md) describes every call, event and error.

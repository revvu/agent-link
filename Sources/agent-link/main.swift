import AgentLink
import ArgumentParser
import Foundation

// agent-link: the command line for agentlinkd. Apps in other languages call `agent-link ask --json` as a
// subprocess and read one event per line; docs/protocol.md describes the events.

@main
struct AgentLinkCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent-link",
        abstract: "Talk to agentlinkd: accounts, sign-ins, usage and one-shot questions.",
        subcommands: [Accounts.self, Connect.self, Remove.self, UsageCommand.self, Ask.self]
    )
}

/// Connects or prints the one line that says agentlinkd is not running, and exits 1.
func client() throws -> AgentLinkClient {
    do {
        return try AgentLinkClient()
    } catch let e as AgentLinkError {
        fail(e.message)
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("agent-link: \(message)\n".utf8))
    Foundation.exit(1)
}

func printJSON<T: Encodable>(_ value: T) {
    FileHandle.standardOutput.write(Wire.line(value))
}

struct Accounts: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List accounts and whether each can answer.")
    @Flag(help: "Print the accounts as one JSON array.") var json = false

    func run() async throws {
        let c = try client()
        do {
            let list = try await c.accounts()
            if json { printJSON(list); return }
            for a in list {
                let tail = a.setup.map { " (\($0))" } ?? ""
                print("\(a.name)\t\(a.provider)\t\(a.status)\(tail)")
            }
        } catch let e as AgentLinkError { fail(e.message) }
    }
}

struct Connect: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Add an account: claude <name> signs in a new Claude account; api <name> saves a key.",
        discussion: "The account named default is Claude Code's own sign-in and is always there. For api, the key is read from standard input and kept in the login Keychain.")
    @Argument(help: "claude or api") var provider: String
    @Argument(help: "The account's name: lowercase letters, digits and hyphens.") var name: String
    @Option(name: .customLong("base-url"), help: "api: the OpenAI-style server, for example https://openrouter.ai/api/v1.")
    var baseURL: String?
    @Flag(name: .customLong("no-open"), help: "claude: print the sign-in address without opening the browser.")
    var noOpen = false

    func run() async throws {
        let c = try client()
        do {
            switch provider {
            case "api":
                guard let baseURL else { fail("connect api needs --base-url.") }
                guard let key = readLine(strippingNewline: true), !key.isEmpty else { fail("Give the key on standard input.") }
                _ = try await c.collect(Request(id: c.nextID(), call: .connect, account: name, provider: "api",
                                                baseURL: baseURL, key: key))
                print("Saved \(name).")
            case "claude":
                for try await e in c.call(Request(id: c.nextID(), call: .connect, account: name, provider: "claude")) {
                    switch e.event {
                    case .openURL:
                        guard let url = e.url else { continue }
                        print("Sign in to the Claude account for \(name) at:\n\(url)")
                        if !noOpen, URL(string: url)?.scheme == "https" {
                            let open = Process()
                            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                            open.arguments = [url]
                            try? open.run()
                        }
                    case .pasteCode:
                        FileHandle.standardOutput.write(Data("Paste the code the page shows: ".utf8))
                        let code = readLine(strippingNewline: true) ?? ""
                        _ = try await c.collect(Request(id: c.nextID(), call: .connect, account: name, provider: "claude", code: code))
                    case .done:
                        print("Signed in \(name).")
                    default:
                        break
                    }
                }
            default:
                fail("provider is claude or api.")
            }
        } catch let e as AgentLinkError { fail(e.message) }
    }
}

struct Remove: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Remove an account you added; default stays.")
    @Argument var name: String

    func run() async throws {
        let c = try client()
        do {
            _ = try await c.collect(Request(id: c.nextID(), call: .remove, account: name))
            print("Removed \(name).")
        } catch let e as AgentLinkError { fail(e.message) }
    }
}

struct UsageCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "usage",
        abstract: "Five-hour and seven-day use of each Claude account, as its last turn reported it.")
    @Flag(help: "Print the usage as one JSON array.") var json = false

    func run() async throws {
        let c = try client()
        do {
            let list = try await c.usage()
            if json { printJSON(list); return }
            func show(_ w: Window?) -> String {
                guard let w else { return "unknown" }
                let resets = w.resetsAt.map {
                    " until " + Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened)
                } ?? ""
                return "\(w.usedPercent.formatted())% used\(resets)"
            }
            for u in list {
                print("\(u.account)\t5-hour: \(show(u.fiveHour))\t7-day: \(show(u.sevenDay))")
            }
        } catch let e as AgentLinkError { fail(e.message) }
    }
}

struct Ask: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Ask one question and print the reply as it streams.",
        discussion: "With --json every event is one JSON line on standard output, ending with done or error; the exit status is 0 only after done.")
    @Option(help: "The model's full id.") var model = "claude-opus-5-5"
    @Option(help: "The system prompt.") var system: String?
    @Option(help: "The account to ask through; default is Claude Code's own sign-in.") var account: String?
    @Flag(help: "Print each event as one JSON line.") var json = false
    @Argument(help: "What to ask.") var prompt: String

    func run() async throws {
        let c: AgentLinkClient
        do {
            c = try AgentLinkClient()
        } catch let e as AgentLinkError {
            if json { printJSON(Event(id: "", event: .error, code: e.code, message: e.message)) }
            fail(e.message)
        }
        let request = Request(id: c.nextID(), call: .run, account: account, model: model, system: system, text: prompt)
        do {
            for try await e in c.call(request) {
                if json { printJSON(e); continue }
                switch e.event {
                case .text: FileHandle.standardOutput.write(Data((e.text ?? "").utf8))
                case .cutOff: FileHandle.standardError.write(Data("\nagent-link: the reply was cut off (\(e.reason ?? "")).\n".utf8))
                case .done: print("")
                default: break
                }
            }
        } catch let e as AgentLinkError {
            if json { printJSON(Event(id: request.id, event: .error, code: e.code, message: e.message)) }
            fail(e.message)
        }
    }
}

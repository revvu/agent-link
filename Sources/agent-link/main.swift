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
    Terminal.restore(ending: true)
    Foundation.exit(1)
}

/// The terminal's settings while a secret is typed with echo off, so a command that ends during that wait (the
/// sign-in finished in the browser, an error, Ctrl-C) gives the terminal its echo back.
enum Terminal {
    enum Hidden { case hidden, failed, ending }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var saved: termios?
    /// Set once the command is ending: a reader thread that comes late must not turn echo off again.
    nonisolated(unsafe) private static var ending = false

    static func hideEcho() -> Hidden {
        lock.withLock {
            guard !ending else { return .ending }
            var current = termios()
            guard tcgetattr(STDIN_FILENO, &current) == 0 else { return .failed }
            var quiet = current
            quiet.c_lflag &= ~tcflag_t(ECHO)
            // Kept for the signal handler before echo goes off, so an interrupt at any point restores it.
            interruptedSettings = current
            signal(SIGINT, restoreAndExit)
            signal(SIGTERM, restoreAndExit)
            guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &quiet) == 0 else { return .failed }
            saved = current
            return .hidden
        }
    }

    static func restore(ending: Bool = false) {
        lock.withLock {
            if ending { Self.ending = true }
            guard var s = saved else { return }
            tcsetattr(STDIN_FILENO, TCSAFLUSH, &s)
            saved = nil
        }
    }
}

/// Read by the signal handler, which can take no lock: tcsetattr and _exit are safe to call from one.
nonisolated(unsafe) private var interruptedSettings = termios()

/// TCSAFLUSH also drops what was typed but not yet read, so part of a hidden key never reaches the shell.
private func restoreAndExit(_ signal: Int32) {
    tcsetattr(STDIN_FILENO, TCSAFLUSH, &interruptedSettings)
    _exit(128 + signal)
}

func printJSON<T: Encodable>(_ value: T) {
    guard let line = try? Wire.line(value) else { fail("Could not write the answer as JSON.") }
    FileHandle.standardOutput.write(line)
}

/// Writes straight to standard output, unbuffered, so a line is there before the command waits on input.
func say(_ text: String) {
    FileHandle.standardOutput.write(Data(text.utf8))
}

/// One line of standard input. At a terminal the typing is not echoed, so a key or code never shows on screen or
/// in the scrollback; piped input is read as it comes.
func readSecretLine(prompt: String) -> String? {
    guard isatty(STDIN_FILENO) == 1 else { return readLine(strippingNewline: true) }
    // Echo goes off before the prompt shows, so nothing typed at the prompt can appear.
    switch Terminal.hideEcho() {
    case .ending: return nil
    case .failed: fail("Could not turn off the terminal's echo, so no secret is read from it; pipe it in instead.")
    case .hidden: break
    }
    FileHandle.standardError.write(Data(prompt.utf8))
    defer {
        Terminal.restore()
        FileHandle.standardError.write(Data("\n".utf8))
    }
    return readLine(strippingNewline: true)
}

/// Reads the sign-in code on a thread of its own, so the command keeps reading the daemon's events meanwhile and
/// ends as soon as the sign-in does. Nothing is sent for an empty line or the end of input: the sign-in may still
/// finish in the browser.
func readCodeInBackground(_ got: @escaping @Sendable (String) -> Void) {
    let thread = Thread {
        if let code = readSecretLine(prompt: "Paste the code the page shows: "), !code.isEmpty { got(code) }
    }
    thread.name = "agent-link code"
    thread.start()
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
        abstract: "Add an account: claude <name> or codex <name> signs in a new account; api <name> saves a key.",
        discussion: "The accounts named default and codex are Claude Code's and Codex's own sign-ins and are always there, except that a Claude or API account named codex from an earlier version stands in place of Codex's own until it is removed. For api, the key is read from standard input and kept in the login Keychain.")
    @Argument(help: "claude, codex or api") var provider: String
    @Argument(help: "The account's name: lowercase letters, digits and hyphens.") var name: String
    @Option(name: .customLong("base-url"), help: "api: the OpenAI-style server, for example https://openrouter.ai/api/v1.")
    var baseURL: String?
    @Flag(name: .customLong("no-open"), help: "claude, codex: print the sign-in address without opening the browser.")
    var noOpen = false

    func run() async throws {
        let c = try client()
        do {
            switch provider {
            case "api":
                guard let baseURL else { fail("connect api needs --base-url.") }
                guard let key = readSecretLine(prompt: "Key for \(name): "), !key.isEmpty else {
                    fail("Give the key on standard input.")
                }
                let events = try await c.collect(Request(id: c.nextID(), call: .connect, account: name, provider: "api",
                                                         baseURL: baseURL, key: key))
                print("Saved \(name).")
                if let note = events.last?.message { FileHandle.standardError.write(Data("agent-link: \(note)\n".utf8)) }
            case "claude":
                for try await e in c.call(Request(id: c.nextID(), call: .connect, account: name, provider: "claude")) {
                    switch e.event {
                    case .openURL:
                        guard let url = e.url else { continue }
                        say("Sign in to the Claude account for \(name) at:\n\(url)\n")
                        if !noOpen, URL(string: url)?.scheme == "https" {
                            let open = Process()
                            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                            open.arguments = [url]
                            try? open.run()
                        }
                    case .pasteCode:
                        let name = self.name
                        readCodeInBackground { code in
                            Task {
                                do {
                                    _ = try await c.collect(Request(id: c.nextID(), call: .connect, account: name,
                                                                    provider: "claude", code: code))
                                } catch let e as AgentLinkError {
                                    fail(e.message)
                                }
                            }
                        }
                    case .done:
                        // The code reader may still be waiting on standard input; the sign-in is over.
                        Terminal.restore(ending: true)
                        say("Signed in \(name).\n")
                        Foundation.exit(0)
                    default:
                        break
                    }
                }
            case "codex":
                for try await e in c.call(Request(id: c.nextID(), call: .connect, account: name, provider: "codex")) {
                    switch e.event {
                    case .openURL:
                        guard let url = e.url else { continue }
                        say("Sign in to the ChatGPT account for \(name) at:\n\(url)\n")
                        if !noOpen, URL(string: url)?.scheme == "https" {
                            let open = Process()
                            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                            open.arguments = [url]
                            try? open.run()
                        }
                    case .done:
                        say("Signed in \(name).\n")
                    default:
                        break
                    }
                }
            default:
                fail("provider is claude, codex or api.")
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
        abstract: "Five-hour and seven-day use of each Claude and Codex account, as its agent last reported it.")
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
    @Option(help: "The model's full id; claude-opus-5-5 for Claude, and Codex's own default for Codex.") var model: String?
    @Option(help: "The system prompt.") var system: String?
    @Option(help: "The account to ask through, while it is ready and has room; without it agent-link picks one.") var account: String?
    @Option(help: "claude or codex: whose accounts agent-link picks from when no account is named.") var provider: String?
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
        // Claude and API accounts need a model and Codex has its own default. A named account's provider is the
        // daemon's to say: its usage list names every Claude and Codex account without checking any sign-in.
        var model = self.model
        if model == nil {
            var codex = provider == "codex"
            if let account, let listed = try? await c.usage().first(where: { $0.account == account }) {
                codex = listed.provider == "codex"
            }
            if !codex { model = "claude-opus-5-5" }
        }
        let request = Request(id: c.nextID(), call: .run, account: account, provider: provider, model: model, system: system,
                              text: prompt)
        do {
            for try await e in c.call(request) {
                if json { printJSON(e); continue }
                switch e.event {
                case .text: FileHandle.standardOutput.write(Data((e.text ?? "").utf8))
                case .cutOff:
                    FileHandle.standardError.write(Data("\nagent-link: the reply was cut off (\(e.reason ?? "")).\n".utf8))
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

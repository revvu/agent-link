import AgentLink
import AgentLinkSettings
import ArgumentParser
import Foundation

// agent-link: the command line for agentlinkd. Apps in other languages call `agent-link ask --json` as a
// subprocess and read one event per line; docs/protocol.md describes the events.

@main
struct AgentLinkCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent-link",
        abstract: "Talk to agentlinkd: accounts, sign-ins, switching, usage and one-shot questions.",
        version: "0.1.0",
        subcommands: [Accounts.self, Connect.self, Remove.self, SwitchingCommand.self, UsageCommand.self, Ask.self]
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
    Terminal.restore()
    Foundation.exit(1)
}

/// The terminal's settings while a key is typed with echo off, so a command that ends during that wait (an error,
/// Ctrl-C) gives the terminal its echo back.
enum Terminal {

    private static let lock = NSLock()
    nonisolated(unsafe) private static var saved: termios?

    /// False when the terminal's echo could not be turned off.
    static func hideEcho() -> Bool {
        lock.withLock {
            var current = termios()
            guard tcgetattr(STDIN_FILENO, &current) == 0 else { return false }
            var quiet = current
            quiet.c_lflag &= ~tcflag_t(ECHO)
            // Kept for the signal handler before echo goes off, so an interrupt at any point restores it.
            interruptedSettings = current
            signal(SIGINT, restoreAndExit)
            signal(SIGTERM, restoreAndExit)
            guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &quiet) == 0 else { return false }
            saved = current
            return true
        }
    }

    static func restore() {
        lock.withLock {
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

/// One line of standard input. At a terminal the typing is not echoed, so a key never shows on screen or
/// in the scrollback; piped input is read as it comes.
func readSecretLine(prompt: String) -> String? {
    guard isatty(STDIN_FILENO) == 1 else { return readLine(strippingNewline: true) }
    // Echo goes off before the prompt shows, so nothing typed at the prompt can appear.
    guard Terminal.hideEcho() else {
        fail("Could not turn off the terminal's echo, so no secret is read from it; pipe it in instead.")
    }
    FileHandle.standardError.write(Data(prompt.utf8))
    defer {
        Terminal.restore()
        FileHandle.standardError.write(Data("\n".utf8))
    }
    return readLine(strippingNewline: true)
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
        abstract: "Add an account: claude <name> prints the command that signs it in, codex <name> signs it in, api <name> saves a key.",
        discussion: "The accounts named default and codex are Claude Code's and Codex's own sign-ins and are always there, except that a Claude or API account named codex from an earlier version stands in place of Codex's own until it is removed. For claude, Claude Code does the sign-in itself, in your terminal; agent-link sees neither its address nor its code. For api, the key is read from standard input and kept in the login Keychain.")
    @Argument(help: "claude, codex or api") var provider: String
    @Argument(help: "The account's name: lowercase letters, digits and hyphens.") var name: String
    @Option(name: .customLong("base-url"), help: "api: the OpenAI-style server, for example https://openrouter.ai/api/v1.")
    var baseURL: String?
    @Flag(name: .customLong("no-open"), help: "codex: print the sign-in address without opening the browser.")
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
                let events = try await c.collect(Request(id: c.nextID(), call: .connect, account: name, provider: "claude"))
                guard let command = events.first(where: { $0.event == .runCommand })?.command else {
                    fail("agentlinkd gave no sign-in command; it may be another version than this agent-link.")
                }
                print("Added \(name). To sign it in, run this in a terminal and follow Claude Code:\n\n\(command)\n")
                print("Then agent-link accounts lists \(name) as ready.")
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

struct SwitchingCommand: AsyncParsableCommand {
    enum Action: String, ExpressibleByArgument, CaseIterable { case on, off, status }

    static let configuration = CommandConfiguration(commandName: "switching",
        abstract: "Turn switching between accounts on or off for this Mac, or say which it is; off at first.",
        discussion: "On, a session opens on the provider's account with the most room and moves to another at a limit. Off, it runs on the account it names, or else on the provider's own sign-in, and stops at the limit. Only this command changes it: apps can see the setting but have no call to change it. It holds from the next session or limit, with no restart.")
    @Argument(help: "on, off or status") var action: Action = .status

    /// Shown when switching goes on: whose rules it may meet is for the person turning it on to weigh.
    static let rules = """

        Before you use it (the providers' rules as read on Dec 24, 2026; not legal advice):
        - Use only accounts that are your own.
        - OpenAI: its Sign in with ChatGPT terms forbid apps to enable or encourage rotating accounts. agent-link uses
          Codex's own sign-in, not that one, but OpenAI may still object, or restrict an account.
          https://openai.com/policies/sign-in-with-chatgpt-terms/
        - Anthropic: plan limits assume ordinary, individual use of Claude Code, and it does not permit other apps to
          route requests through plan credentials on behalf of their users. It may enforce this without notice.
          https://code.claude.com/docs/en/legal-and-compliance
        """

    func run() async throws {
        let setting = Switching(home: AgentLinkHome.url())
        let before = setting.state
        do {
            switch action {
            case .on:
                try setting.set(true)
                print(before == .on ? "Switching is on already." : "Switching is on for this Mac." + "\n" + Self.rules)
            case .off:
                try setting.set(false)
                print(before == .off ? "Switching is off already." : "Switching is off for this Mac.")
            case .status:
                switch before {
                case .on: print("on")
                case .off: print("off")
                case .unreadable(let why):
                    print("off")
                    FileHandle.standardError.write(Data(("agent-link: \(setting.file.path) cannot be read, so switching counts as off; "
                                                         + "set it again with agent-link switching on or off. \(why)\n").utf8))
                }
            }
        } catch { fail("Could not save the setting: \(error)") }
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
    @Option(help: "The account to ask through; without it, the provider's own sign-in. With switching on: the account to use while it is ready and has room; without it agent-link picks one.") var account: String?
    @Option(help: "claude or codex: whose account to ask through when none is named.") var provider: String?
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

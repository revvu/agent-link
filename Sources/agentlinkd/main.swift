import AgentLink
import AgentLinkDaemon
import Foundation

// agentlinkd: the one daemon per Mac, run by launchd as a LaunchAgent (see LaunchAgent/ and the Makefile's
// install). It listens on AGENT_LINK_HOME's socket (default ~/Library/Application Support/agent-link) until
// SIGTERM or SIGINT, then stops every agent it started.

let home = AgentLinkHome.url()
let env = ProcessInfo.processInfo.environment
let daemon = Daemon(home: home, claude: env["AGENT_LINK_CLAUDE"], codex: env["AGENT_LINK_CODEX"])
let server = SocketServer(path: AgentLinkHome.socket().path, daemon: daemon)
do {
    try server.start()
} catch {
    FileHandle.standardError.write(Data("agentlinkd: \(error)\n".utf8))
    exit(1)
}
FileHandle.standardError.write(Data("agentlinkd: listening on \(server.path)\n".utf8))

var signals: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler {
        server.stop()
        // Each Claude Code and Codex gets its terminate, then a kill after a second's grace.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { exit(0) }
    }
    source.resume()
    signals.append(source)
}
dispatchMain()

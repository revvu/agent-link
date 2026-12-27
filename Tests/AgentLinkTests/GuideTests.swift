import AgentLink
@testable import agent_link
import ArgumentParser
import Foundation
import Testing

private let repository = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// The code block under `title` in docs/building-an-app.md, the last one in `language`.
private func example(_ title: String, _ language: String) throws -> String {
    let guide = try String(contentsOf: repository.appendingPathComponent("docs/building-an-app.md"), encoding: .utf8)
    let section = try #require(guide.components(separatedBy: "\n## ").first { $0.hasPrefix(title) })
    let block = try #require(section.components(separatedBy: "```\(language)\n").dropFirst().last)
    return try #require(block.components(separatedBy: "\n```").first)
}

/// Runs a program to its end with `input` on its standard input.
private func run(_ program: String, _ arguments: [String], input: String = "",
                 environment: [String: String] = [:]) async throws -> (status: Int32, output: String, error: String) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("al-run-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    // Files, not pipes: a program that fills one unread pipe while the other is being read would never end.
    func file(_ name: String, _ text: String = "") throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }
    let (inFile, outFile, errorFile) = (try file("in", input), try file("out"), try file("error"))
    let process = Process()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = arguments
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
    process.standardInput = try FileHandle(forReadingFrom: inFile)
    process.standardOutput = try FileHandle(forWritingTo: outFile)
    process.standardError = try FileHandle(forWritingTo: errorFile)
    try await runToEnd(process)
    return (process.terminationStatus, try String(contentsOf: outFile, encoding: .utf8),
            try String(contentsOf: errorFile, encoding: .utf8))
}

// Intent: the app guide's Swift and Python examples run as they are written, and
// agent-link --version names the version the changelog describes.
@Suite(.serialized, .timeLimit(.minutes(2))) struct GuideTests {
    @Test func theSwiftExampleChatsInOneWarmSession() async throws {
        let h = try Harness()
        let build = h.home.appendingPathComponent("chat")
        try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
        let main = build.appendingPathComponent("main.swift")
        try example("Swift", "swift").write(to: main, atomically: true, encoding: .utf8)
        let library = try FileManager.default.contentsOfDirectory(
            at: repository.appendingPathComponent("Sources/AgentLink"), includingPropertiesForKeys: nil)
            .map(\.path).filter { $0.hasSuffix(".swift") }
        let built = try await run("/usr/bin/swiftc", [
            "-swift-version", "5", "-parse-as-library", "-emit-library", "-static", "-emit-module", "-module-name", "AgentLink",
            "-emit-module-path", build.path + "/AgentLink.swiftmodule", "-o", build.path + "/libAgentLink.a"] + library)
        #expect(built.status == 0, "\(built.error)")
        // Swift 6, as a new package made from the guide compiles it.
        let linked = try await run("/usr/bin/swiftc", [
            "-swift-version", "6", "-I", build.path, "-L", build.path, "-lAgentLink", "-o", build.path + "/chat", main.path])
        #expect(linked.status == 0, "\(linked.error)")

        let chat = try await run(build.path + "/chat", [], input: "first\nsecond\n\n", environment: ["AGENT_LINK_HOME": h.home.path])
        #expect(chat.status == 0)
        #expect(chat.output == """
            Ask something. An empty line ends the chat.
            Reply to: first.
            Reply to: second.

            """)
        #expect(h.logged("launch").count == 1)
    }

    @Test func thePythonExampleAsksAndServesItsOwnTool() async throws {
        let h = try Harness()
        let script = h.home.appendingPathComponent("notes.py")
        try example("Python", "python").write(to: script, atomically: true, encoding: .utf8)
        let asked = try await run("/usr/bin/env", ["python3", script.path, "Where is the spare key?"],
                            environment: ["AGENT_LINK_HOME": h.home.path])
        #expect(asked.status == 0, "\(asked.error)")
        #expect(asked.output == "Reply to: Where is the spare key?.\n")

        // The stand-in starts no MCP server, so this starts the one Claude Code was given and calls the tool it was allowed.
        let argv = try #require(h.logged("launch").first?["argv"] as? [String])
        func after(_ flag: String) throws -> String { argv[try #require(argv.firstIndex(of: flag)) + 1] }
        let config = try Wire.decode(JSONValue.self, Data(after("--mcp-config").utf8))
        guard case .object(let top) = config, case .object(let servers)? = top["mcpServers"],
              case .object(let notes)? = servers["notes"], case .string(let command)? = notes["command"],
              case .array(let arguments)? = notes["args"] else {
            Issue.record("No notes server in \(config.jsonText)")
            return
        }
        #expect(try after("--allowedTools") == "mcp__notes__read_note")
        let served = try await run(command, arguments.compactMap { if case .string(let s) = $0 { s } else { nil } }, input: """
            {"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{}}}
            {"jsonrpc":"2.0","method":"notifications/initialized"}
            {"jsonrpc":"2.0","id":1,"method":"tools/list"}
            {"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"read_note","arguments":{"title":"garage"}}}

            """)
        let replies = served.output.split(separator: "\n")
        #expect(replies.count == 3, "\(served.error)")
        #expect(replies.dropFirst().first?.contains(#""name": "read_note""#) == true)
        #expect(replies.last?.contains("The spare key is under the blue paint tin.") == true)
    }

    @Test func theVersionIsTheChangelogsNewest() throws {
        let changelog = try String(contentsOf: repository.appendingPathComponent("CHANGELOG.md"), encoding: .utf8)
        let newest = try #require(changelog.split(separator: "\n").first { $0.hasPrefix("## ") }?.split(separator: " ").dropFirst().first)
        var printed = ""
        do { _ = try AgentLinkCommand.parseAsRoot(["--version"]) } catch { printed = AgentLinkCommand.message(for: error) }
        #expect(printed == newest)
    }
}

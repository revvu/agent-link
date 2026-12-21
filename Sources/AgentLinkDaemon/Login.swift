import Foundation
import Subprocess
import System

/// One `claude auth login` for an extra account, run with that account's CLAUDE_CONFIG_DIR. The daemon never
/// opens a browser or sees a token: it hands the sign-in address and the code prompt to the client, passes the code
/// it is given to the login's input, and Claude Code keeps the sign-in in the account's own folder.
final class ClaudeLogin: @unchecked Sendable {
    enum Step: Equatable {
        case openURL(String)
        case pasteCode
    }

    /// What the login prints for the client; it ends when the output ends, or earlier when the call is cancelled.
    let steps: AsyncStream<Step>
    private let codes: AsyncStream<String>.Continuation
    private let sent = Guarded(false)
    /// The login process; its value is the exit status, nil when it gave none (ended on a signal or never ran).
    private var task: Task<Int32?, Never>?

    init(claude: String, environment: [String: String], folder: URL) {
        let (steps, out) = AsyncStream.makeStream(of: Step.self)
        let (codeStream, codes) = AsyncStream.makeStream(of: String.self)
        self.steps = steps
        self.codes = codes
        task = Task.detached {
            var options = PlatformOptions()
            options.teardownSequence = ClaudeProcess.stopSequence
            let seen = Guarded((url: false, paste: false, text: ""))
            // Claude Code prints the address on one line and the prompt with no line feed after it, so the
            // output is scanned as it arrives, not line by line.
            @Sendable func scan(_ chunk: String) {
                let found = seen.with { s -> [Step] in
                    s.text += chunk
                    var steps: [Step] = []
                    if !s.url, let url = Self.signInURL(in: s.text) { s.url = true; steps.append(.openURL(url)) }
                    if s.url, !s.paste, s.text.contains("Paste code") { s.paste = true; steps.append(.pasteCode) }
                    return steps
                }
                for step in found { out.yield(step) }
            }
            let result = try? await Subprocess.run(
                .path(FilePath(claude)), arguments: ["auth", "login"],
                environment: .custom(ClaudeCode.keyed(environment)), workingDirectory: FilePath(folder.path),
                platformOptions: options, input: .inputWriter, output: .sequence, error: .sequence
            ) { execution in
                let writer = execution.standardInputWriter
                async let written: Void = {
                    for await code in codeStream { _ = try? await writer.write(code + "\n") }
                    try? await writer.finish()
                }()
                async let errors: Void = {
                    for try await buffer in execution.standardError {
                        scan(buffer.withUnsafeBytes { String(decoding: $0, as: UTF8.self) })
                    }
                }()
                for try await buffer in execution.standardOutput {
                    scan(buffer.withUnsafeBytes { String(decoding: $0, as: UTF8.self) })
                }
                try? await errors
                codes.finish()
                await written
            }
            out.finish()
            if case .exited(let code) = result?.terminationStatus { return code }
            return nil
        }
    }

    /// The first https address after "visit:", or else the first https address at all; nil until a whole one
    /// (ended by white space) has arrived.
    static func signInURL(in text: String) -> String? {
        let from = text.range(of: "visit:").map { text[$0.upperBound...] } ?? text[...]
        guard let start = from.range(of: "https://") else { return nil }
        let rest = from[start.lowerBound...]
        guard let end = rest.firstIndex(where: { $0.isWhitespace }) else { return nil }
        return String(rest[..<end])
    }

    func paste(_ code: String) {
        sent.with { $0 = true }
        codes.yield(code.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Whether a code was handed to the login, which could then have saved a sign-in.
    var codeSent: Bool { sent.with { $0 } }

    func cancel() {
        codes.finish()
        task?.cancel()
    }

    /// Returns once the login process has ended and its output is read, with its exit status: nil when it gave
    /// none.
    func wait() async -> Int32? { await task?.value ?? nil }
}

import Foundation
import System

/// The pipe to an agent's input. agentlinkd's own, not swift-subprocess's `.inputWriter`: that one (1.0.2) writes with
/// a plain write and keeps its descriptor to itself, so an agent that has closed its input would end agentlinkd, and
/// every app's sessions, with SIGPIPE. Here the write fails with EPIPE instead. The signal is off on this pipe alone,
/// not for the whole process, because an ignored signal stays ignored in the programs a process starts.
final class AgentInput: @unchecked Sendable {
    /// The agent's end. Pass it with `closeAfterSpawningProcess`, so only the agent holds it once it runs.
    let readEnd: FileDescriptor
    private let writeEnd: FileDescriptor
    /// A write blocks while the pipe is full, so it runs here and never on Swift's own threads; an agent that is
    /// stopped frees it. `closed` is read and written on this queue only.
    private let queue = DispatchQueue(label: "agent-link.agent-input")
    private var closed = false

    init() throws {
        (readEnd, writeEnd) = try FileDescriptor.pipe()
        guard fcntl(writeEnd.rawValue, F_SETNOSIGPIPE, 1) == 0,
              // Held open by another agent, the write end would keep this one from ever seeing its input end.
              fcntl(writeEnd.rawValue, F_SETFD, FD_CLOEXEC) == 0, fcntl(readEnd.rawValue, F_SETFD, FD_CLOEXEC) == 0 else {
            let failure = Errno(rawValue: errno)
            try? readEnd.close()
            try? writeEnd.close()
            throw failure
        }
    }

    /// Writes each line until `lines` ends, then closes the input. An agent that has closed its input can never
    /// answer, so the first write that fails calls `stop`, which must end the agent: its output then ends, and with
    /// it whatever waits there, after anything the agent had already printed.
    func write(_ lines: AsyncStream<String>, orStop stop: () async -> Void) async {
        do {
            for await line in lines { try await write(line + "\n") }
            close()
        } catch {
            await stop()
        }
    }

    private func write(_ text: String) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async {
                done.resume(with: Result {
                    guard !self.closed else { throw Errno.badFileDescriptor }
                    try self.writeEnd.writeAll(Array(text.utf8))
                })
            }
        }
    }

    func close() {
        queue.async {
            guard !self.closed else { return }
            self.closed = true
            try? self.writeEnd.close()
        }
    }
}

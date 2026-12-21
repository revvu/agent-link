import AgentLink
import Foundation

/// The daemon's unix socket: mode 0600 inside a 0700 folder, and a peer of any other user is turned away even if
/// it got that far. One thread accepts; each connection gets a thread reading its lines and a task per request.
public final class SocketServer: @unchecked Sendable {
    public let path: String
    let daemon: Daemon
    private var listener: Int32 = -1
    private let counter = Guarded(0)

    public init(path: String, daemon: Daemon) {
        self.path = path
        self.daemon = daemon
    }

    public struct StartError: Error, CustomStringConvertible {
        public let description: String
    }

    /// Binds and listens, then accepts on a thread of its own. Refuses to start when another daemon answers on the
    /// socket; a socket file nobody answers on (a crashed daemon's) is replaced.
    public func start() throws {
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
        try Folders.makePrivate(folder)
        var addr = try UnixAddress(path)
        if FileManager.default.fileExists(atPath: path) {
            if let fd = try? AgentLinkClient.connect(path) {
                Darwin.close(fd)
                throw StartError(description: "Another agentlinkd is already running at \(path).")
            }
            unlink(path)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StartError(description: "socket failed: errno \(errno)") }
        // The 0700 folder keeps other users out between bind and chmod. A umask is not used for this: it is
        // process-wide, and would change the mode of files other threads create meanwhile.
        let bound = withUnsafePointer(to: &addr.raw) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0 else {
            let code = errno
            Darwin.close(fd)
            unlink(path)
            throw StartError(description: "bind \(path) failed: errno \(code)")
        }
        guard listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw StartError(description: "listen failed: errno \(errno)")
        }
        listener = fd
        let thread = Thread { [self] in acceptLoop() }
        thread.name = "agentlinkd accept"
        thread.start()
    }

    /// Stops accepting, closes every session and removes the socket file.
    public func stop() {
        if listener >= 0 {
            Darwin.shutdown(listener, SHUT_RDWR)
            Darwin.close(listener)
            listener = -1
        }
        daemon.closeEverything()
        unlink(path)
    }

    private func acceptLoop() {
        let fd = listener
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
                Darwin.close(client)
                continue
            }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            let owner = counter.with { $0 += 1; return $0 }
            let connection = Connection(fd: client, owner: owner, daemon: daemon)
            let thread = Thread { connection.serve() }
            thread.name = "agentlinkd connection \(owner)"
            thread.start()
        }
    }
}

/// One client connection: requests in, events out, writes kept whole by a lock.
final class Connection: @unchecked Sendable {
    let fd: Int32
    let owner: Int
    let daemon: Daemon
    private let writeLock = NSLock()
    /// Set under writeLock when the descriptor is closed, so a late event is never written to a reused number.
    private var closed = false
    private let tasks = Guarded<[String: Task<Void, Never>]>([:])

    init(fd: Int32, owner: Int, daemon: Daemon) {
        self.fd = fd
        self.owner = owner
        self.daemon = daemon
    }

    func serve() {
        var reader = LineReader(fd: fd)
        while let line = reader.next() {
            guard !line.isEmpty else { continue }
            guard let request = try? Wire.decode(Request.self, line) else {
                let id = (try? JSONSerialization.jsonObject(with: line) as? [String: Any])?["id"] as? String ?? ""
                write(.error(id, .badRequest, "Not a request this daemon knows."))
                continue
            }
            let task = Task { [self] in
                await daemon.handle(request, owner: owner) { [weak self] e in self?.write(e) }
                tasks.with { _ = $0.removeValue(forKey: request.id) }
            }
            tasks.with { $0[request.id] = task }
        }
        // The client went: its calls stop and its sessions close.
        for t in tasks.with({ Array($0.values) }) { t.cancel() }
        daemon.closeAll(owner: owner)
        writeLock.withLock { closed = true; Darwin.close(fd) }
    }

    func write(_ event: Event) {
        let data = Wire.line(event)
        writeLock.withLock {
            guard !closed else { return }
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if n <= 0 { return }
                    offset += n
                }
            }
        }
    }
}

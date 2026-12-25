import AgentLink
import AgentLinkSettings
import Foundation

/// The daemon's unix socket: mode 0600 inside a 0700 folder, and a peer of any other user is turned away even if
/// it got that far. One thread accepts; each connection gets a thread reading its lines and a task per request.
///
/// A lock file beside the socket, held with flock for as long as the server runs, decides which daemon owns the
/// socket: the holder may replace a socket file left by a daemon that died, and no one else touches it. Anything
/// else at the path - a file that is not a socket, or a socket something still answers on - is left alone and the
/// server does not start. At stop the server removes the socket file only if it is still the one this server bound.
public final class SocketServer: @unchecked Sendable {
    public let path: String
    let daemon: Daemon
    private let state = Guarded<(listener: Int32, lock: Int32, bound: (dev: dev_t, ino: ino_t)?, connections: [Int: Connection])>(
        (-1, -1, nil, [:]))
    private let counter = Guarded(0)

    public init(path: String, daemon: Daemon) {
        self.path = path
        self.daemon = daemon
    }

    public struct StartError: Error, CustomStringConvertible {
        public let description: String
    }

    var lockPath: String { path + ".lock" }

    /// Takes the lock, binds and listens, then accepts on a thread of its own. Refuses to start while another
    /// daemon holds the lock.
    public func start() throws {
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
        try Folders.makePrivate(folder)
        var addr = try UnixAddress(path)
        let lock = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw StartError(description: "Could not open \(lockPath): errno \(errno)") }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(lock)
            throw StartError(description: "Another agentlinkd is already running at \(path).")
        }
        func give(_ fd: Int32, _ why: String) -> StartError {
            if fd >= 0 { Darwin.close(fd) }
            Darwin.close(lock)
            return StartError(description: why)
        }
        var old = stat()
        if lstat(path, &old) == 0 {
            guard old.st_mode & S_IFMT == S_IFSOCK else { throw give(-1, "\(path) is not a socket; it is left as it is.") }
            switch Self.probe(&addr) {
            case .listening: throw give(-1, "Something is already listening at \(path).")
            case .unknown(let code): throw give(-1, "Could not tell whether anything listens at \(path) (errno \(code)); it is left as it is.")
            case .stale: break
            }
            // Removed only if it is still the very socket found stale, not one bound there since.
            var now = stat()
            if lstat(path, &now) == 0 {
                guard now.st_dev == old.st_dev, now.st_ino == old.st_ino else {
                    throw give(-1, "\(path) changed while it was checked; it is left as it is.")
                }
                if unlink(path) != 0, errno != ENOENT { throw give(-1, "Could not remove the old socket \(path): errno \(errno)") }
            } else if errno != ENOENT {
                throw give(-1, "Could not read \(path): errno \(errno)")
            }
        } else if errno != ENOENT {
            throw give(-1, "Could not read \(path): errno \(errno)")
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw give(-1, "socket failed: errno \(errno)") }
        // The 0700 folder keeps other users out between bind and chmod. A umask is not used for this: it is
        // process-wide, and would change the mode of files other threads create meanwhile.
        let bound = withUnsafePointer(to: &addr.raw) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else { throw give(fd, "bind \(path) failed: errno \(errno)") }
        var st = stat()
        guard chmod(path, 0o600) == 0, lstat(path, &st) == 0 else {
            unlink(path)
            throw give(fd, "Could not make \(path) private: errno \(errno)")
        }
        guard listen(fd, 16) == 0 else {
            unlink(path)
            throw give(fd, "listen failed: errno \(errno)")
        }
        state.with { $0 = (fd, lock, (st.st_dev, st.st_ino), [:]) }
        let thread = Thread { [self] in acceptLoop(fd) }
        thread.name = "agentlinkd accept"
        thread.start()
    }

    enum Probe: Equatable {
        case listening
        /// Refused: a socket file no process listens on.
        case stale
        /// The probe could not tell, with this errno.
        case unknown(Int32)
    }

    /// Connects to the socket at `addr` to see whether something listens there. Only a refused connect, or no file
    /// there any more, proves it stale; anything else that fails is unknown, and the file is then left alone.
    static func probe(_ addr: inout UnixAddress) -> Probe {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .unknown(errno) }
        defer { Darwin.close(fd) }
        let result = withUnsafePointer(to: &addr.raw) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result == 0 { return .listening }
        let code = errno
        return code == ECONNREFUSED || code == ENOENT ? .stale : .unknown(code)
    }

    /// Stops accepting, ends every connection, closes every session, removes this server's own socket file and
    /// releases the lock.
    public func stop() {
        let (listener, lock, bound, connections) = state.with { s in
            defer { s = (-1, -1, nil, [:]) }
            return s
        }
        guard listener >= 0 else { return }
        Darwin.shutdown(listener, SHUT_RDWR)
        Darwin.close(listener)
        daemon.closeEverything()
        for c in connections.values { c.socket.shutdown() }
        var st = stat()
        if let bound, lstat(path, &st) == 0, st.st_dev == bound.dev, st.st_ino == bound.ino { unlink(path) }
        Darwin.close(lock)
    }

    private func acceptLoop(_ fd: Int32) {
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
            daemon.opened(owner: owner)
            let connection = Connection(socket: SocketLine(fd: client), owner: owner, daemon: daemon)
            let kept = state.with { s -> Bool in
                guard s.listener == fd else { return false }
                s.connections[owner] = connection
                return true
            }
            guard kept else {
                connection.socket.close()
                daemon.closeAll(owner: owner)
                return
            }
            let thread = Thread { [self] in
                connection.serve()
                state.with { _ = $0.connections.removeValue(forKey: owner) }
            }
            thread.name = "agentlinkd connection \(owner)"
            thread.start()
        }
    }
}

/// One client connection: requests in, events out.
final class Connection: @unchecked Sendable {
    let socket: SocketLine
    let owner: Int
    let daemon: Daemon
    /// Each running call by its id, with a token so a call that ends removes only its own entry.
    private let tasks = Guarded<[String: (token: UUID, task: Task<Void, Never>?)]>([:])

    init(socket: SocketLine, owner: Int, daemon: Daemon) {
        self.socket = socket
        self.owner = owner
        self.daemon = daemon
    }

    func serve() {
        var reader = LineReader(fd: socket.fd)
        while let line = reader.next() {
            guard !line.isEmpty else { continue }
            guard let request = try? Wire.decode(Request.self, line) else {
                write(.error(Wire.id(of: line) ?? "", .badRequest, "Not a request this daemon knows."))
                continue
            }
            let token = UUID()
            let reserved = tasks.with { all -> Bool in
                guard all[request.id] == nil else { return false }
                all[request.id] = (token, nil)
                return true
            }
            guard reserved else {
                write(.error(request.id, .badRequest, "A call with id \(request.id) is already running."))
                continue
            }
            let task = Task { [self] in
                await daemon.handle(request, owner: owner) { [weak self] e in self?.write(e) }
                tasks.with { all in if all[request.id]?.token == token { all.removeValue(forKey: request.id) } }
            }
            tasks.with { all in if all[request.id]?.token == token { all[request.id]?.task = task } }
        }
        // The client went: its calls stop and its sessions and sign-ins end.
        for t in tasks.with({ all in all.values.compactMap(\.task) }) { t.cancel() }
        daemon.closeAll(owner: owner)
        socket.close()
    }

    func write(_ event: Event) {
        let line = (try? Wire.line(event))
            ?? (try? Wire.line(Event.error(event.id, .failed, "agentlinkd could not encode an event of this call.")))
        if let line { socket.write(line) }
    }
}

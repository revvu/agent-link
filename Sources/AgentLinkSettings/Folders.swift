import Foundation

package enum Folders {
    /// Whether something is at `url`. Only a lookup that says no such file means absent; any other failure, such
    /// as a folder above it that cannot be read, throws, so it is never taken for nothing there.
    package static func exists(_ url: URL) throws -> Bool {
        var st = stat()
        if lstat(url.path, &st) == 0 { return true }
        let code = errno
        if code == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO, userInfo: [NSFilePathErrorKey: url.path])
    }

    /// Makes `url` and any missing parents, and sets `url` itself to 0700.
    package static func makePrivate(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    /// Replaces `file` with `data` in one rename, from a file made 0600 before it holds anything: when this
    /// throws, `file` is as it was.
    package static func replace(_ file: URL, with data: Data) throws {
        let temporary = file.deletingLastPathComponent().appendingPathComponent("." + file.lastPathComponent + ".new")
        unlink(temporary.path)
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path])
        }
        guard rename(temporary.path, file.path) == 0 else {
            let code = errno
            unlink(temporary.path)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}

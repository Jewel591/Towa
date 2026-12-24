import Foundation
import Darwin

/// One owner for all copies installed by this user. Keep the same inode across
/// launches so a concurrent opener can never lock a replacement file.
final class HostInstance {
    private let descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }
    deinit { close(descriptor) }

    static func acquire(in directory: URL) throws -> HostInstance? {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("host.lock")
        let fd = url.withUnsafeFileSystemRepresentation { path in
            open(path!, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK, 0o600)
        }
        if fd >= 0 { return HostInstance(descriptor: fd) }
        let failure = errno
        if failure == EWOULDBLOCK { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
    }
}

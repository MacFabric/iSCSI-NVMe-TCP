import Darwin
import Foundation

/// Keep the same lock files for the CLI and the app, including older CLI writers.
private final class NamespaceFileLock: Sendable {
    let fd: Int32

    init(path: String) throws {
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let descriptor = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        fd = descriptor
    }

    func lock(_ operation: Int32) throws {
        while flock(fd, operation) != 0 {
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func lockForWriting() async throws {
        while true {
            try Task.checkCancellation()
            do {
                try lock(LOCK_EX | LOCK_NB)
                return
            } catch let error as POSIXError where error.code.rawValue == EWOULDBLOCK {
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    deinit { close(fd) }
}

public final class NamespaceWriteLock: Sendable {
    private let writer: NamespaceFileLock
    private let snapshot: NamespaceFileLock

    fileprivate init(volume: URL) throws {
        writer = try NamespaceFileLock(path: volume.path + ".lock")
        snapshot = try NamespaceFileLock(path: volume.path + ".snapshot.lock")
    }

    fileprivate func lockForWriting() throws {
        try writer.lock(LOCK_EX)
        try snapshot.lock(LOCK_EX)
    }

    public static func acquire(at volume: URL) async throws -> NamespaceWriteLock {
        let lock = try NamespaceWriteLock(volume: volume)
        try await lock.writer.lockForWriting()
        try await lock.snapshot.lockForWriting()
        try Task.checkCancellation()
        return lock
    }

    /// Finder's eject notification describes an earlier attachment. Probe again
    /// under the writer lock before allowing cleanup of anything at its path.
    public static func acquireForEjectCleanup(at volume: URL,
                                              isImageAttached: @Sendable () async -> Bool) async throws -> NamespaceWriteLock? {
        let lock = try await acquire(at: volume)
        let attached = await isImageAttached()
        try Task.checkCancellation()
        return attached ? nil : lock
    }
}

public func withNamespaceWriteLock<T>(at volume: URL, _ body: () throws -> T) throws -> T {
    let lock = try NamespaceWriteLock(volume: volume)
    try lock.lockForWriting()
    return try withExtendedLifetime(lock, body)
}

public func withNamespaceReadLock<T>(at volume: URL, _ body: () throws -> T) throws -> T {
    let lock = try NamespaceFileLock(path: volume.path + ".snapshot.lock")
    try lock.lock(LOCK_SH)
    return try withExtendedLifetime(lock, body)
}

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

    fileprivate func lockForWriting(at volume: URL) throws {
        var wait = NamespaceLockWait(volume: volume)
        try wait.acquire { try writer.lock(LOCK_EX | LOCK_NB) }
        try wait.acquire { try snapshot.lock(LOCK_EX | LOCK_NB) }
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
                                              imageListed: @Sendable () async -> Bool?) async throws -> NamespaceWriteLock? {
        let lock = try await acquire(at: volume)
        let listed = await imageListed()
        try Task.checkCancellation()
        return listed == true ? nil : lock
    }
}

/// One CLI namespace operation shares its warning and time budget across locks.
struct NamespaceLockWait {
    let volume: URL
    var timeout: TimeInterval = 30
    var report: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
    private var deadline: TimeInterval?

    init(volume: URL) { self.volume = volume }

    struct Timeout: LocalizedError {
        let errorDescription: String?
    }

    mutating func acquire(_ tryLock: () throws -> Void) throws {
        while true {
            do {
                try tryLock()
                return
            } catch let error as POSIXError where error.code.rawValue == EWOULDBLOCK {
                let now = ProcessInfo.processInfo.systemUptime
                let end = deadline ?? (now + timeout)
                if deadline == nil {
                    deadline = end
                    report("Waiting for another operation on namespace \(volume.lastPathComponent)…")
                }
                Thread.sleep(forTimeInterval: max(0, min(0.05, end - now)))
                if ProcessInfo.processInfo.systemUptime >= end {
                    throw Timeout(errorDescription: "Timed out after \(timeout.formatted()) seconds waiting for another operation on namespace \(volume.lastPathComponent).")
                }
            }
        }
    }
}

public func withNamespaceWriteLock<T>(at volume: URL, _ body: () throws -> T) throws -> T {
    let lock = try NamespaceWriteLock(volume: volume)
    try lock.lockForWriting(at: volume)
    return try withExtendedLifetime(lock, body)
}

public func withNamespaceReadLock<T>(at volume: URL, _ body: () throws -> T) throws -> T {
    let lock = try NamespaceFileLock(path: volume.path + ".snapshot.lock")
    var wait = NamespaceLockWait(volume: volume)
    try wait.acquire { try lock.lock(LOCK_SH | LOCK_NB) }
    return try withExtendedLifetime(lock, body)
}

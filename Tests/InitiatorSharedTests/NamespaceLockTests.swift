import Darwin
import Foundation
@testable import InitiatorShared
import Testing

struct NamespaceLockTests {
    @Test(arguments: [".lock", ".snapshot.lock"])
    func cancellingAWaiterFinishesBeforeHolderReleases(_ suffix: String) async throws {
        let volume = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { removeLockFiles(for: volume) }
        let fd = open(volume.path + suffix, O_CREAT | O_RDWR, 0o600)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX) == 0)
        let completed = DispatchGroup()
        completed.enter()
        let waiter = Task {
            defer { completed.leave() }
            return try await NamespaceWriteLock.acquire(at: volume)
        }
        try await Task.sleep(for: .milliseconds(100))
        waiter.cancel()
        let cancelledWhileHeld = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: completed.wait(timeout: .now() + 2) == .success)
            }
        }
        // Release even on regression so the waiter's result can be collected.
        flock(fd, LOCK_UN)
        #expect(cancelledWhileHeld)
        await #expect(throws: CancellationError.self) { try await waiter.value }
        _ = try await NamespaceWriteLock.acquire(at: volume)
    }

    @Test func queuedEjectCleanupRechecksAfterReattach() async throws {
        let volume = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { removeLockFiles(for: volume) }
        let image = volume.appendingPathExtension("image")
        defer { try? FileManager.default.removeItem(at: image) }
        let cleanup: Task<NamespaceWriteLock?, Error>
        do {
            let writer = try await NamespaceWriteLock.acquire(at: volume)
            defer { withExtendedLifetime(writer) {} }
            let (started, signal) = AsyncStream<Void>.makeStream()
            cleanup = Task {
                signal.yield(())
                signal.finish()
                return try await NamespaceWriteLock.acquireForEjectCleanup(at: volume) {
                    FileManager.default.fileExists(atPath: image.path)
                }
            }
            for await _ in started { break }
            // The old image was gone when cleanup was requested. Publish its
            // replacement while the reattach operation still owns the lock.
            try Data().write(to: image)
        }
        let permission = try await cleanup.value
        #expect(permission == nil)
        try FileManager.default.removeItem(at: image)
        let absent = try await NamespaceWriteLock.acquireForEjectCleanup(at: volume) { false }
        #expect(absent != nil)
    }

    @Test func ejectCleanupProceedsWhenImageProbeGivesNoAnswer() async throws {
        let volume = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { removeLockFiles(for: volume) }
        let permission = try await NamespaceWriteLock.acquireForEjectCleanup(at: volume) { nil }
        #expect(permission != nil)
    }

    @Test func cliWaitReportsContentionOnceAcrossBothLocks() throws {
        let volume = URL(fileURLWithPath: "/tmp/test-namespace")
        var wait = NamespaceLockWait(volume: volume)
        var messages: [String] = []
        wait.report = { messages.append($0) }
        try wait.acquire {}
        #expect(messages.isEmpty)
        for _ in 0..<2 {
            var firstAttempt = true
            try wait.acquire {
                if firstAttempt {
                    firstAttempt = false
                    throw POSIXError(.EAGAIN)
                }
            }
        }
        #expect(messages.count == 1)
        #expect(messages.first?.contains(volume.lastPathComponent) == true)
    }

    @Test func cliWaitTimesOutWithoutEnteringTheCriticalSection() {
        var wait = NamespaceLockWait(volume: URL(fileURLWithPath: "/tmp/test-namespace"))
        wait.timeout = 0.01
        var warnings = 0
        wait.report = { _ in warnings += 1 }
        #expect(throws: NamespaceLockWait.Timeout.self) {
            try wait.acquire { throw POSIXError(.EAGAIN) }
        }
        #expect(warnings == 1)
    }

    private func removeLockFiles(for volume: URL) {
        for suffix in [".lock", ".snapshot.lock"] {
            try? FileManager.default.removeItem(atPath: volume.path + suffix)
        }
    }
}

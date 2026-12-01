import Darwin
import Dispatch
import Foundation
import NVMeKit
import os

/// One stderr sink per invocation, shared by all of its connections.
final class NVMeCLILogger: Sendable {
    enum Output {
        case direct
        case buffered(command: String)
    }

    let level: NVMeTracingTransport.Level?
    private let buffer: Buffer?
    private let writable = OSAllocatedUnfairLock(initialState: true)
    private static let timeFormat = Date.ISO8601FormatStyle(
        timeZoneSeparator: .colon, includingFractionalSeconds: true, timeZone: .current)

    // Darwin can send SIGPIPE to the process on a closed pipe. Configure this
    // on the first log write without changing the inherited descriptor's flags.
    private static let ignoreBrokenPipe: Void = { _ = signal(SIGPIPE, SIG_IGN) }()

    private final class Buffer: Sendable {
        let queue = DispatchQueue(label: "iscsictl.nvme.stderr")
        let available = DispatchSemaphore(value: 1024)
        let dropped = OSAllocatedUnfairLock(initialState: 0)
        let command: String

        init(command: String) { self.command = command }
    }

    init(level: NVMeTracingTransport.Level?, output: Output) {
        self.level = level
        switch output {
        case .buffered(let command) where level != nil: buffer = Buffer(command: command)
        default: buffer = nil
        }
    }

    func log(_ message: String) {
        guard writable.withLock({ $0 }) else { return }
        guard let buffer else {
            write(line(message))
            return
        }
        guard buffer.available.wait(timeout: .now()) == .success else {
            buffer.dropped.withLock { $0 += 1 }
            return
        }
        let data = line(message)
        buffer.queue.async { [self] in
            defer { buffer.available.signal() }
            write(data)
        }
    }

    private func line(_ message: String) -> Data {
        guard level != nil else { return Data((message + "\n").utf8) }
        let timestamp = Date.now.formatted(Self.timeFormat)
        var id: UInt64 = 0
        let thread = pthread_threadid_np(nil, &id) == 0 ? String(id) : "unknown"
        return Data("\(timestamp) [tid=\(thread)] \(message)\n".utf8)
    }

    func flush() {
        guard let buffer else { return }
        let drained = DispatchSemaphore(value: 0)
        buffer.queue.async { [self] in
            defer { drained.signal() }
            let count = buffer.dropped.withLock { $0 }
            if count > 0 {
                write(Data("\(buffer.command): dropped \(count) trace lines while stderr was busy\n".utf8))
            }
        }
        _ = drained.wait(timeout: .now() + .seconds(1))
    }

    private func write(_ data: Data) {
        guard writable.withLock({ $0 }) else { return }
        _ = Self.ignoreBrokenPipe
        do {
            try FileHandle.standardError.write(contentsOf: data)
        } catch {
            writable.withLock { $0 = false }
        }
    }
}

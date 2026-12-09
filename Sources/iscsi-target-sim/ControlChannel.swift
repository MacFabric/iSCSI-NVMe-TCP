import Foundation
import Network
import os

/// A line-protocol control socket (`printf 'crash\n' | nc 127.0.0.1 3261`),
/// dumb enough for shell scripts. Binding to loopback is the whole of the
/// access control: a fixture that corrupts data on demand must never be
/// reachable from the network the target serves.
actor ControlChannel {
    /// Bound concurrent control connections and line length (D-08).
    private static let maxConnections = 8
    private static let maxLineBytes = 4096

    private let listener: NWListener
    private let queue = DispatchQueue(label: "targetsim.control")
    private let connQueue = DispatchQueue(label: "targetsim.control.conn", attributes: .concurrent)
    private let activeConnections = OSAllocatedUnfairLock(initialState: 0)
    private let handle: @Sendable (String) async -> String
    public private(set) var port: UInt16 = 0

    init(port: UInt16, handler: @escaping @Sendable (String) async -> String) throws {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw NWError.posix(.EINVAL)
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // Bind to 127.0.0.1 by pinning the local endpoint. Passing both this
        // and `on:` is rejected with EINVAL — the port is already implied here.
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: endpointPort)
        self.listener = try NWListener(using: parameters)
        self.handle = handler
    }

    @discardableResult
    func start() async throws -> UInt16 {
        let listener = self.listener
        let handle = self.handle
        let connQueue = self.connQueue
        let activeConnections = self.activeConnections
        listener.newConnectionHandler = { connection in
            let admitted = activeConnections.withLock { count -> Bool in
                guard count < Self.maxConnections else { return false }
                count += 1
                return true
            }
            guard admitted else {
                connection.cancel()
                return
            }
            connection.start(queue: connQueue)
            Task {
                defer { activeConnections.withLock { $0 -= 1 } }
                await ControlChannel.serve(connection, handle)
            }
        }
        let bound: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let p = listener.port?.rawValue, once.claim() {
                        continuation.resume(returning: p)
                    }
                case .failed(let error):
                    if once.claim() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        port = bound
        return bound
    }

    func stop() {
        listener.cancel()
    }

    private static func serve(
        _ connection: NWConnection,
        _ handle: @Sendable (String) async -> String
    ) async {
        defer { connection.cancel() }
        var pending = Data()
        while true {
            let received: Data?
            do {
                received = try await receive(connection)
            } catch {
                return
            }
            guard let chunk = received else { break } // peer closed
            if chunk.isEmpty { continue }
            pending.append(chunk)
            if pending.count > maxLineBytes && !pending.contains(0x0A) {
                try? await send(connection, Data("err line too long\n".utf8))
                return
            }
            while let newline = pending.firstIndex(of: 0x0A) {
                let lineBytes = pending[pending.startIndex ..< newline]
                pending = pending[pending.index(after: newline)...]
                if lineBytes.count > maxLineBytes {
                    try? await send(connection, Data("err line too long\n".utf8))
                    return
                }
                let line = String(decoding: lineBytes, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty { continue }
                let reply = await handle(line)
                try? await send(connection, Data((reply + "\n").utf8))
                // Close immediately on any unrecognized verb: blocks cross-
                // protocol HTTP POST / browser SSRF smuggling against loopback.
                if reply.hasPrefix("err unknown verb") { return }
            }
        }
        // A command sent without a trailing newline is still a command.
        if pending.count <= maxLineBytes {
            let trailing = String(decoding: pending, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trailing.isEmpty {
                let reply = await handle(trailing) + "\n"
                try? await send(connection, Data(reply.utf8))
            }
        }
    }

    private static func receive(_ connection: NWConnection) async throws -> Data? {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data?, any Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, isComplete, error in
                if let error {
                    c.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    c.resume(returning: data)
                } else if isComplete {
                    c.resume(returning: nil)
                } else {
                    c.resume(returning: nil)
                }
            }
        }
    }

    private static func send(_ connection: NWConnection, _ data: Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            })
        }
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    /// True exactly once.
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if used { return false }
        used = true
        return true
    }
}

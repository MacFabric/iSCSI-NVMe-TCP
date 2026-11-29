import Foundation
import InitiatorShared
import iSCSIKit
import Synchronization

/// Every byte the initiator has put on the wire and taken off it since the
/// daemon started: PDUs whole, headers and digests and keep-alives included,
/// for every session, discovery and redirect, iSCSI and NVMe alike. That is
/// TCP payload, not packets: the IP and TCP headers under it are the kernel's.
///
/// Atomics rather than actor state, so `daemonInfo` reads it without waiting
/// on the core: that call has to answer while the engine is wedged.
public final class TrafficCounter: Sendable {
    private let sent = Atomic<UInt64>(0)
    private let received = Atomic<UInt64>(0)

    public init() {}

    public var totals: TrafficTotals {
        TrafficTotals(bytesSent: sent.load(ordering: .relaxed),
                      bytesReceived: received.load(ordering: .relaxed))
    }

    func countSent(_ bytes: Int) { sent.wrappingAdd(UInt64(bytes), ordering: .relaxed) }
    func countReceived(_ bytes: Int) { received.wrappingAdd(UInt64(bytes), ordering: .relaxed) }

    /// `transport`, counted. A transport that reports its interface
    /// (`NetworkTransport`) is wrapped in one that still does:
    /// `ConnectedPathBox` finds the interface with `as?`, and a wrapper that
    /// hid it would blank the Interface row of the target's Connection group.
    func counting(_ transport: any ConnectionTransport) -> any ConnectionTransport {
        if let reporting = transport as? any ConnectionTransport & ConnectionPathReporting {
            return CountedPathReportingTransport(inner: reporting, counter: self)
        }
        return CountedTransport(inner: transport, counter: self)
    }
}

/// Counts what passes through, and otherwise is the transport it wraps. Bytes
/// count once the send returns, since one that throws may not have left.
struct CountedTransport: ConnectionTransport {
    let inner: any ConnectionTransport
    let counter: TrafficCounter

    func send(_ data: Data) async throws {
        try await inner.send(data)
        counter.countSent(data.count)
    }

    /// Forwarded as several parts, not joined here: `NetworkTransport` sends
    /// them without copying the payload, which the protocol's default would.
    func send(contentsOf parts: [Data]) async throws {
        try await inner.send(contentsOf: parts)
        counter.countSent(parts.reduce(0) { $0 + $1.count })
    }

    func receive() async throws -> Data? {
        let data = try await inner.receive()
        if let data { counter.countReceived(data.count) }
        return data
    }

    func close() async { await inner.close() }
}

/// The same, for a transport that knows which interface it connected over.
struct CountedPathReportingTransport: ConnectionTransport, ConnectionPathReporting {
    private let counted: CountedTransport
    private let reporting: any ConnectionTransport & ConnectionPathReporting

    init(inner: any ConnectionTransport & ConnectionPathReporting, counter: TrafficCounter) {
        counted = CountedTransport(inner: inner, counter: counter)
        reporting = inner
    }

    var connectedPath: ConnectedPath { reporting.connectedPath }

    func send(_ data: Data) async throws { try await counted.send(data) }
    func send(contentsOf parts: [Data]) async throws { try await counted.send(contentsOf: parts) }
    func receive() async throws -> Data? { try await counted.receive() }
    func close() async { await counted.close() }
}

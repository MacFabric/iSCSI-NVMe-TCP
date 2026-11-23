import Foundation
import Testing
@testable import iSCSIMockTarget
@testable import iSCSIDaemon
@testable import InitiatorShared
@testable import iSCSIKit

@Suite("Integration: traffic counting", .timeLimit(.minutes(1)))
struct TrafficCounterTests {
    @Test func countsBothSendFormsAndReceives() async throws {
        let counter = TrafficCounter()
        let (ours, peer) = MemoryPipe.pair()
        let counted = counter.counting(ours)

        try await counted.send(Data(count: 10))
        try await counted.send(contentsOf: [Data(count: 3), Data(count: 4)])
        #expect(counter.totals == TrafficTotals(bytesSent: 17, bytesReceived: 0))
        // The peer got all of it, in order.
        var got = 0
        while got < 17, let chunk = try await peer.receive() { got += chunk.count }
        #expect(got == 17)

        try await peer.send(Data(count: 5))
        let received = try await counted.receive()
        #expect(received?.count == 5)
        #expect(counter.totals == TrafficTotals(bytesSent: 17, bytesReceived: 5))

        // EOF counts nothing.
        await peer.close()
        #expect(try await counted.receive() == nil)
        #expect(counter.totals.bytesReceived == 5)
    }

    @Test func aSendThatFailsIsNotCounted() async throws {
        let counter = TrafficCounter()
        let (ours, _) = MemoryPipe.pair()
        let counted = counter.counting(ours)
        await counted.close()
        await #expect(throws: TransportError.closed) { try await counted.send(Data(count: 8)) }
        #expect(counter.totals.bytesSent == 0)
    }

    /// `ConnectedPathBox` finds the interface by casting the transport; the
    /// counted one has to keep answering, and must not start answering for a
    /// transport that never could.
    @Test func keepsWhetherTheTransportReportsItsPath() {
        let counter = TrafficCounter()
        let path = ConnectedPath(interfaceName: "en7")
        let reporting = PathReportingTransport(MemoryPipe.pair().0, path: path)
        let counted = counter.counting(reporting) as? ConnectionPathReporting
        #expect(counted?.connectedPath.interfaceName == "en7")
        #expect(counter.counting(MemoryPipe.pair().0) as? ConnectionPathReporting == nil)
    }

    @Test func daemonCountsASessionsTraffic() async throws {
        let disk = RAMDisk(blockSize: 512, capacityBlocks: 4096)
        let harnesses = HarnessBox()
        let core = DaemonCore(initiatorName: "iqn.2026-08.com.example:daemon") { _, _, _ in
            let (initiatorSide, targetSide) = MemoryPipe.pair()
            let target = MockTarget(config: MockTargetConfig(), disk: disk, transport: targetSide)
            harnesses.add(Task { await target.run() })
            return initiatorSide
        }
        defer { harnesses.cancelAll() }
        #expect(core.traffic.totals == TrafficTotals(bytesSent: 0, bytesReceived: 0))

        let handle = try await core.login(host: "nas", port: 3260,
                                          targetIQN: "iqn.2026-08.test.example:disk0", lun: 0)
        let afterLogin = core.traffic.totals
        #expect(afterLogin.bytesSent > 0 && afterLogin.bytesReceived > 0)

        let payload = Data(repeating: 0xA5, count: 64 * 1024)
        try await core.write(handle, offset: 0, data: payload)
        _ = try await core.read(handle, offset: 0, length: payload.count)
        try await core.logout(handle)

        // The payload each way, plus the PDUs around it.
        let after = core.traffic.totals
        #expect(after.bytesSent - afterLogin.bytesSent > UInt64(payload.count))
        #expect(after.bytesReceived - afterLogin.bytesReceived > UInt64(payload.count))
    }
}

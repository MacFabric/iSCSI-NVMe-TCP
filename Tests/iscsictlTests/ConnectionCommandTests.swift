import Darwin
import Foundation
import NVMeMockTarget
import InitiatorShared
import iSCSIKit
import NVMeKit
import Testing
@testable import iscsictl

private final class CommandBundleMarker: NSObject {}

struct ConnectionCommandTests {
    enum Handshake: Sendable, CaseIterable { case silent, closed }

    @Test(arguments: Handshake.allCases)
    func directCommands(_ handshake: Handshake) async throws {
        // CI uses --no-parallel. Share one login deadline's worth of wall time.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for name in ["discover", "verify", "read-bench", "write-bench", "cache-bench"] {
                group.addTask { try await Self.check(name, handshake: handshake) }
            }
            try await group.waitForAll()
        }
    }

    private static func check(_ name: String, handshake: Handshake) async throws {
        let server = try MockTargetServer { transport in
            // Consume ICReq before closing so the client sees EOF, not a reset.
            var bytes = 0
            while bytes < 128, let chunk = try? await transport.receive() { bytes += chunk.count }
            if handshake == .silent { _ = try? await transport.receive() }
            await transport.close()
        }
        let port = try await server.start()
        let subsystem = "nqn.2026-12.io.test:timeout"
        let process = Process()
        let products = Bundle(for: CommandBundleMarker.self).bundleURL.deletingLastPathComponent()
        process.executableURL = products.appendingPathComponent("iscsictl")
        var args = ["nvme", name, "127.0.0.1", "--port", String(port), "--host-nqn", "nqn.2026-12.io.test:host"]
        if name != "discover" { args += ["--subsystem", subsystem, "--nsid", "5"] }
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardError = pipe
        do {
            try process.run()
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while process.isRunning && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(!process.isRunning, "\(name) did not exit")
        } catch {
            if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() }
            await server.stop()
            throw error
        }
        await server.stop()
        let stderr = String(decoding: try pipe.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        #expect(await server.acceptedCount == 1, "\(name): \(stderr)")
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 1, "\(name): \(stderr)")
        if handshake == .closed {
            #expect(stderr.contains("connectionLost"), "\(name): \(stderr)")
            #expect(!stderr.contains("timed out"), "\(name): \(stderr)")
            return
        }
        let reason = name == "discover" ? "NVMe discovery" : "Connection to NVMe target"
        #expect(stderr.contains("Error: \(reason) timed out after "), "\(name): \(stderr)")
        let target = "s.\n  Target:    127.0.0.1:\(port)\n"
        let fields = name == "discover" ? "" : "  Subsystem: \(subsystem)\n  NSID:      5\n"
        #expect(stderr.hasSuffix(target + fields), "\(name): \(stderr)")
    }

    @Test func stalledReadAfterActivationIsAnIOTimeout() async throws {
        let config = MockNVMeConfig()
        let faults = FaultBox()
        let subsystem = MockNVMeSubsystem(config: config, disk: RAMDisk(blockSize: 4096, capacityBlocks: 128),
                                          faultBox: faults)
        let server = try MockTargetServer { await subsystem.serve($0) }
        let port = try await server.start()
        do {
            let options = try NVMeOptions.parse(["127.0.0.1", "--port", String(port),
                                                 "--host-nqn", "nqn.2026-12.io.test:host"])
            var policy = SessionPolicy()
            policy.taskTimeout = .seconds(1)
            policy.taskRetries = 0
            let controller = try await options.connect(subsystem: config.subsystemNQN, nsid: config.nsid,
                                                       logger: options.makeLogger(), policy: policy)
            let device = NVMeBlockDevice(controller: controller, nsid: config.nsid)
            let capacity = try await device.readCapacity()
            faults.mutate { $0.stallCommands = true }
            await #expect(throws: SessionError.taskTimedOut) {
                try await device.read(offset: 0, length: capacity.blockSize)
            }
            #expect(await subsystem.stalledCIDs.count == 1)
            try await controller.logout()
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }
}

struct NVMeConnectionTests {
    @Test func discoveryTimeoutShowsOnlyPortal() async throws {
        let options = try NVMeOptions.parse(["::1", "--port", "8009"])
        do {
            try await options.duringConnection(.discovery) { throw DeadlineError.timedOut }
            Issue.record("Expected discovery to time out")
        } catch let error as NamespaceError {
            #expect(error.message.hasPrefix("NVMe discovery timed out after "))
            #expect(error.message.split(separator: "\n").dropFirst() == ["  Target:    [::1]:8009"])
        }
    }

    @Test func activationTimeoutMatchesAttach() async throws {
        let options = try NVMeOptions.parse(["127.0.0.1"])
        let target = "nqn.2026-11.io.ceph:cnode1"
        do {
            try await options.duringConnection(.namespace(target, 5)) { throw DeadlineError.timedOut }
            Issue.record("Expected activation to time out")
        } catch let error as NamespaceError {
            #expect(error.message.hasPrefix("Connection to NVMe target timed out after "))
            #expect(error.message.hasSuffix("Target:    127.0.0.1:4420\n  Subsystem: \(target)\n  NSID:      5"))
        }
    }

    @Test func unrelatedErrorsPassThrough() async throws {
        let options = try NVMeOptions.parse(["nas.local"])
        await #expect(throws: SessionError.taskTimedOut) {
            try await options.duringConnection(.discovery) { throw SessionError.taskTimedOut }
        }
    }
}

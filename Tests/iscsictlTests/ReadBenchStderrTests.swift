import Darwin
import Foundation
import NVMeMockTarget
import Testing

private final class TestBundleMarker: NSObject {}

struct ReadBenchStderrTests {
    @Test(arguments: [false, true])
    func inheritedStderrPipe(readerClosed: Bool) async throws {
        let config = MockNVMeConfig()
        let subsystem = MockNVMeSubsystem(config: config, disk: RAMDisk(blockSize: 4096, capacityBlocks: 1024))
        let server = try MockTargetServer { await subsystem.serve($0) }
        let port = try await server.start()
        do {
            try await runBench(port: port, subsystem: config.subsystemNQN, readerClosed: readerClosed)
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    private func runBench(port: UInt16, subsystem: String, readerClosed: Bool) async throws {
        let products = Bundle(for: TestBundleMarker.self).bundleURL.deletingLastPathComponent()
        let process = Process()
        process.executableURL = products.appendingPathComponent("iscsictl")
        process.arguments = ["nvme", "read-bench", "127.0.0.1", "--port", String(port), "--subsystem", subsystem,
                             "--megabytes", "1", "--log-level", "1"]
        let stdout = Pipe()
        process.standardOutput = stdout
        let stderr = Pipe()
        let reader = stderr.fileHandleForReading
        let writer = stderr.fileHandleForWriting
        if readerClosed { try reader.close() }
        // Keep our copy of the write end to check its flags after the child exits.
        process.standardError = writer
        let before = fcntl(writer.fileDescriptor, F_GETNOSIGPIPE)
        try #require(before == 0)
        try process.run()
        let logs = Task.detached {
            readerClosed ? Data() : try reader.readToEnd() ?? Data()
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while process.isRunning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        if process.isRunning {
            Issue.record("read-bench timed out")
            kill(process.processIdentifier, SIGKILL)
            try writer.close()
            return
        }
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 0)
        #expect(fcntl(writer.fileDescriptor, F_GETNOSIGPIPE) == before)
        try writer.close()
        let trace = String(decoding: try await logs.value, as: UTF8.self)
        if !readerClosed {
            #expect(trace.contains("NVMeReadBench.run"))
            #expect(trace.contains("NVMeBlockDevice.readChunk"))
        }
        let output = try stdout.fileHandleForReading.readToEnd() ?? Data()
        #expect(String(decoding: output, as: UTF8.self).contains("MB/s"))
    }
}

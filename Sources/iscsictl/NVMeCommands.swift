import ArgumentParser
import Foundation
import NVMeKit
import iSCSIDaemon
import InitiatorShared
import iSCSIKit

// iscsictl nvme — the NVMe/TCP one-shots, mirroring discover / verify /
// read-bench. Separate options rather than `GlobalOptions`: the port
// default is 4420, there is no CHAP, and the trace is the NVMe deframer.

struct NVMe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "nvme",
        abstract: "NVMe/TCP operations against a subsystem: discover, verify, read-bench, cache-bench.",
        subcommands: enabledSubcommands
    )

    /// Assembled for the same reason as `ISCSICtl.enabledSubcommands`.
    static var enabledSubcommands: [any ParsableCommand.Type] {
        var commands: [any ParsableCommand.Type] =
            [NVMeAdd.self, NVMeList.self, NVMeRemove.self, NVMeAttach.self, NVMeDetach.self,
             NVMeShowHostNQN.self, NVMeDiscover.self, NVMeVerify.self, NVMeReadBench.self, NVMeCacheBench.self]
        #if ISCSICTL_DESTRUCTIVE
        commands.append(NVMeWriteBench.self)
        #endif
        return commands
    }
}

struct NVMeShowHostNQN: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "show-hostnqn",
        abstract: "Print the default NVMe host NQN for this Mac."
    )

    func run() throws {
        guard let uuid = HostIdentity.platformUUID() else {
            throw ValidationError("no platform UUID to derive a host NQN from")
        }
        print(NVMeHostIdentity.derived(fromPlatformUUID: uuid).nqn)
    }
}

enum NVMeConnectionOperation {
    case discovery
    case namespace(String, UInt64)

    func timeout(host: String, port: Int, elapsed: Duration) -> NamespaceError {
        let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let seconds = elapsed.formatted(.units(allowed: [.seconds], width: .narrow, fractionalPart: .show(length: 1))
            .locale(Locale(identifier: "en_US_POSIX")))
        let target = "  Target:    \(address):\(port)"
        switch self {
        case .discovery:
            return NamespaceError("NVMe discovery timed out after \(seconds).\n\(target)")
        case let .namespace(subsystem, nsid):
            return NamespaceError("""
                \(ISCSIError.nvmeConnectTimeout) after \(seconds).
                \(target)
                  Subsystem: \(subsystem)
                  NSID:      \(nsid)
                """)
        }
    }
}

struct NVMeOptions: ParsableArguments {
    @Argument(help: "Subsystem host (IP or DNS name).")
    var host: String

    @Option(help: "NVMe/TCP port.")
    var port: UInt16 = 4420

    @Option(help: ArgumentHelp(
        "Host NQN to present.",
        discussion: "Defaults to the same platform-derived NQN the daemon presents, so one "
            + "allowed-hosts entry on the NAS covers both. Or set $NVME_HOST_NQN."))
    var hostNQN: String?

    @Flag(help: "Do not offer header and data digests.")
    var noDigests = false

    @Option(help: ArgumentHelp(
        "I/O queues to ask for, each a TCP connection of its own.",
        discussion: "The controller may allow fewer. The daemon opens one unless "
            + "$NVME_IO_QUEUES says otherwise."))
    var ioQueues = 1

    enum LogLevel: Int, ExpressibleByArgument {
        case useful = 1
        case debug = 2
    }

    @Option(help: "Trace to stderr: 1 = Useful log (connection and command summaries, plus read-bench function calls), 2 = Debug log (includes level 1 and protocol PDU fields).")
    var logLevel: LogLevel?

    @Flag(help: .hidden) var debug = false

    private var effectiveLevel: LogLevel? { logLevel ?? (debug ? .debug : nil) }

    func makeLogger(output: NVMeCLILogger.Output = .direct) -> NVMeCLILogger {
        let level: NVMeTracingTransport.Level? = effectiveLevel.map { $0 == .debug ? .debug : .useful }
        return NVMeCLILogger(level: level, output: output)
    }

    func identity() throws -> NVMeHostIdentity {
        if let explicit = hostNQN ?? ProcessInfo.processInfo.environment["NVME_HOST_NQN"], !explicit.isEmpty {
            do { return try NVMeHostIdentity(nqn: explicit) }
            catch { throw ValidationError("\(explicit) is not a valid NQN") }
        }
        guard HostIdentity.platformUUID() != nil else {
            throw ValidationError("no platform UUID to derive a host NQN from; pass --host-nqn")
        }
        return HostIdentity.nvmeHost()
    }

    @Option(help: ArgumentHelp(
        "Network interface to connect over, by BSD name (e.g. en18).",
        discussion: "Strict: the connection fails rather than use any other interface. "
            + "Omit to let macOS routing choose."))
    var interface: String?

    func openTransport(logger: NVMeCLILogger) async throws -> any ConnectionTransport {
        #if canImport(Network)
        let tcp = try await NetworkTransport.connect(
            host: host, port: port,
            binding: InterfaceBinding.named(interface, fallback: false))
        if interface != nil {
            logger.log("connected via \(tcp.connectedPath.interfaceName ?? "an unknown interface")")
        }
        guard let level = logger.level else { return tcp }
        let connectionID = UUID()
        logger.log("Connected to \(host):\(port) over TCP connection=\(connectionID.uuidString)")
        return NVMeTracingTransport(tcp, label: host, level: level, connectionID: connectionID, sink: logger.log,
                                    describeFailure: { ISCSIError.nsError(from: $0).localizedDescription })
        #else
        throw ValidationError("Network.framework unavailable on this platform")
        #endif
    }

    // Scope this to setup so later I/O failures retain their own diagnostics.
    func duringConnection<T>(_ operation: NVMeConnectionOperation, _ body: () async throws -> T) async throws -> T {
        let start = ContinuousClock.now
        do { return try await body() }
        catch DeadlineError.timedOut {
            throw operation.timeout(host: host, port: Int(port), elapsed: start.duration(to: .now))
        }
    }

    func connect(subsystem: String, nsid: UInt32, logger: NVMeCLILogger,
                 traceReads: Bool = false, policy: SessionPolicy = SessionPolicy()) async throws -> NVMeController {
        var config = NVMeControllerConfig(host: try identity(), subsystemNQN: subsystem)
        config.requestDigests = !noDigests
        config.ioQueueCount = max(1, ioQueues)
        if traceReads, logger.level != nil {
            config.debugLog = { [host] message in logger.log("[\(host)] \(message)") }
        }
        let controller = NVMeController(config: config, policy: policy) { try await openTransport(logger: logger) }
        try await duringConnection(.namespace(subsystem, UInt64(nsid))) {
            try await controller.activate()
        }
        return controller
    }
}

// MARK: discover

struct NVMeDiscover: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "discover",
        abstract: "Read the discovery log page and list the subsystems it advertises."
    )

    @OptionGroup var options: NVMeOptions

    func run() async throws {
        let host = try options.identity()
        let logger = options.makeLogger()
        logger.log("host NQN: \(host.nqn)")
        let found = try await options.duringConnection(.discovery) {
            try await NVMeDiscovery.getLogPage(
                transport: try await options.openTransport(logger: logger), host: host,
                requestDigests: !options.noDigests)
        }
        if found.isEmpty {
            print("(no NVM subsystems advertised over TCP)")
        }
        for target in found {
            print("\(target.name)\t\(target.addresses.joined(separator: ","))")
        }
    }
}

// MARK: verify

struct NVMeVerify: AsyncParsableCommand {
    #if ISCSICTL_DESTRUCTIVE
    static let configuration = CommandConfiguration(
        commandName: "verify",
        abstract: "Connect, identify, and run a read (or read/write/verify with --write) against a namespace. --write is DESTRUCTIVE."
    )
    #else
    static let configuration = CommandConfiguration(
        commandName: "verify",
        abstract: "Connect, identify, and read from a namespace."
    )
    #endif

    @OptionGroup var options: NVMeOptions

    @Option(help: "Subsystem NQN to connect to.")
    var subsystem: String

    @Option(help: "Namespace ID.")
    var nsid: UInt32 = 1

    #if ISCSICTL_DESTRUCTIVE
    @Flag(help: "Also write (DESTRUCTIVE — only use a scratch namespace).")
    var write = false
    #endif

    @Flag(help: "Hex-dump the blocks read (read-only inspection of what is on the namespace).")
    var dump = false

    @Option(help: "Starting LBA.")
    var lba: UInt64 = 0

    @Option(help: "Number of blocks per I/O.")
    var blocks: UInt32 = 8

    func run() async throws {
        let host = try options.identity()
        print("host NQN: \(host.nqn)")
        let controller = try await options.connect(subsystem: subsystem, nsid: nsid, logger: options.makeLogger())
        let pairs = await controller.displayPairs
        print("Connected. CNTLID=\(pairs["CNTLID"] ?? "?") model=\(pairs["Model"] ?? "?") "
              + "serial=\(pairs["Serial"] ?? "?") firmware=\(pairs["Firmware"] ?? "?")")
        print("  HeaderDigest=\(pairs["HeaderDigest"] ?? "?") DataDigest=\(pairs["DataDigest"] ?? "?") "
              + "MDTS=\(pairs["MDTS"] ?? "?") IOCCSZ=\(pairs["IOCCSZ"] ?? "?") VWC=\(pairs["VWC"] ?? "?")")
        print("  MQES=\(pairs["MQES"] ?? "?") MAXCMD=\(pairs["MAXCMD"] ?? "?") "
              + "I/O queue entries=\(pairs["IOQueueEntries"] ?? "?")")
        let namespaces = try await controller.activeNamespaces()
        print("  namespaces: \(namespaces.map(String.init).joined(separator: ", "))")

        guard blocks > 0 else { throw ValidationError("--blocks must be positive") }
        let device = NVMeBlockDevice(controller: controller, nsid: nsid, writeThrough: true)
        let (blockSize, blockCount) = try await device.readCapacity()
        let capacityBytes = try safeCapacityBytes(blockSize: blockSize, blockCount: blockCount)
        print("  NSID \(nsid): \(blockCount) blocks × \(blockSize) bytes = "
              + "\(capacityBytes / 1_048_576) MiB")

        let (byteCountU64, byteOverflow) = UInt64(blocks).multipliedReportingOverflow(by: UInt64(blockSize))
        guard !byteOverflow, byteCountU64 <= UInt64(Int.max) else {
            throw ValidationError("--blocks \(blocks) × \(blockSize) bytes overflows transfer size")
        }
        let byteCount = Int(byteCountU64)
        let (offset, offOverflow) = lba.multipliedReportingOverflow(by: UInt64(blockSize))
        guard !offOverflow else { throw ValidationError("--lba \(lba) × \(blockSize) bytes overflows 64 bits") }
        func readBlocks() async throws {
            let readback = try await device.read(offset: offset, length: byteCount)
            print("  READ: \(readback.count) bytes at LBA \(lba)\(verifyReadNote)")
            if dump { hexdump(readback, base: offset) }
        }
        #if ISCSICTL_DESTRUCTIVE
        if write {
            let pattern = Data((0 ..< byteCount).map { UInt8(($0 &* 0x9E) & 0xFF) })
            try await device.write(offset: offset, data: pattern)
            try await device.flush()
            let readback = try await device.read(offset: offset, length: byteCount)
            if readback == pattern {
                print("  VERIFY: OK (\(byteCount) bytes round-tripped at LBA \(lba), FUA + Flush)")
            } else {
                print("  VERIFY: FAILED — data mismatch")
                throw ExitCode(1)
            }
        } else {
            try await readBlocks()
        }
        #else
        try await readBlocks()
        #endif
        let started = ContinuousClock.now
        try await controller.logout()
        let shutdown = await controller.shutdownAcknowledged ? "shutdown acknowledged (CSTS.SHST)" : "no shutdown acknowledgement"
        print("Disconnected: \(shutdown) in \((ContinuousClock.now - started).formatted(.units(allowed: [.milliseconds]))).")
    }
}

/// Classic 16-bytes-per-line dump; runs of identical all-zero lines collapse to "*".
private func hexdump(_ data: Data, base: UInt64) {
    var index = data.startIndex
    var lastLineZero = false
    while index < data.endIndex {
        let end = min(index + 16, data.endIndex)
        let line = data[index ..< end]
        let zero = line.allSatisfy { $0 == 0 }
        if zero && lastLineZero {
            index = end
            continue
        }
        if zero && !lastLineZero && index != data.startIndex { print("*") }
        lastLineZero = zero
        if zero { index = end; continue }
        let hex = line.map { String(format: "%02x", $0) }.joined(separator: " ")
        let ascii = String(line.map { (0x20 ... 0x7E).contains($0) ? Character(UnicodeScalar($0)) : "." })
        let offsetText = String(format: "%010llx", base + UInt64(index - data.startIndex))
        print("\(offsetText)  \(hex.padding(toLength: 47, withPad: " ", startingAt: 0))  |\(ascii)|")
        index = end
    }
}

// MARK: read-bench

struct NVMeReadBench: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "read-bench",
        abstract: "Sequential read throughput over raw NVMe/TCP (no filesystem, no disk image).",
        discussion: "Trace output is buffered. Log formatting still occurs during the measurement. At exit, the command waits up to one second for buffered traces and may discard remaining lines."
    )

    @OptionGroup var options: NVMeOptions

    @Option(help: "Subsystem NQN to connect to.")
    var subsystem: String

    @Option(help: "Namespace ID.")
    var nsid: UInt32 = 1

    @Option(help: "Megabytes to read.")
    var megabytes: Int = 512

    @Option(help: "Bytes per request.")
    var chunk: Int = 1 << 20

    @Option(help: "Starting offset in megabytes (skip cached regions).")
    var offsetMB: Int = 0

    @Option(help: "Requests to keep outstanding at once.")
    var queueDepth: Int = 1

    @Option(help: "Cap on a single NVMe command; a larger request is split into several issued together.")
    var maxTransfer: Int = 256 << 10

    func run() async throws {
        guard queueDepth >= 1 else { throw ValidationError("--queue-depth must be at least 1") }
        guard chunk > 0, maxTransfer > 0, megabytes > 0, offsetMB >= 0 else {
            throw ValidationError("--chunk, --max-transfer and --megabytes must be positive, and --offset-mb non-negative")
        }
        let logger = options.makeLogger(output: .buffered(command: "read-bench"))
        defer { logger.flush() }
        if logger.level != nil {
            logger.log("[\(options.host)] NVMeReadBench.\(#function) subsystem=\(subsystem) port=\(options.port) nsid=\(nsid) "
                       + "megabytes=\(megabytes) offsetMB=\(offsetMB) chunk=\(chunk) "
                       + "queueDepth=\(queueDepth) maxTransfer=\(maxTransfer)")
        }
        let controller = try await options.connect(subsystem: subsystem, nsid: nsid, logger: logger, traceReads: true)
        let device = NVMeBlockDevice(controller: controller, nsid: nsid, maxTransferBytes: maxTransfer)
        let (blockSize, blockCount) = try await device.readCapacity()
        let capacity = try safeCapacityBytes(blockSize: blockSize, blockCount: blockCount)
        print("capacity \(capacity / 1_048_576) MiB, blockSize \(blockSize), "
              + "chunk \(chunk), maxTransfer \(maxTransfer), queueDepth \(queueDepth), "
              + "MDTS \(await controller.displayPairs["MDTS"] ?? "?")")

        let (rawOffset, offOverflow) = UInt64(offsetMB).multipliedReportingOverflow(by: 1_048_576)
        guard !offOverflow else { throw ValidationError("--offset-mb overflows 64 bits") }
        var offset = rawOffset - (rawOffset % UInt64(blockSize))
        var plan: [(offset: UInt64, length: Int)] = []
        let (totalBytes, remOverflow) = megabytes.multipliedReportingOverflow(by: 1_048_576)
        guard !remOverflow else { throw ValidationError("--megabytes overflows") }
        var remaining = totalBytes
        while remaining > 0, offset < capacity {
            var n = min(chunk, remaining, Int(min(capacity - offset, UInt64(Int.max))))
            n -= n % blockSize
            guard n > 0 else { break }
            plan.append((offset, n))
            offset += UInt64(n)
            remaining -= n
        }

        let start = Date()
        var moved = 0
        if queueDepth == 1 {
            for request in plan {
                _ = try await device.read(offset: request.offset, length: request.length)
                moved += request.length
            }
        } else {
            moved = try await withThrowingTaskGroup(of: Int.self) { group in
                var issued = 0
                var total = 0
                for _ in 0 ..< min(queueDepth, plan.count) {
                    let request = plan[issued]
                    issued += 1
                    group.addTask {
                        _ = try await device.read(offset: request.offset, length: request.length)
                        return request.length
                    }
                }
                while let done = try await group.next() {
                    total += done
                    guard issued < plan.count else { continue }
                    let request = plan[issued]
                    issued += 1
                    group.addTask {
                        _ = try await device.read(offset: request.offset, length: request.length)
                        return request.length
                    }
                }
                return total
            }
        }
        let el = Date().timeIntervalSince(start)
        let mbps = Double(moved) / el / 1_000_000
        print(String(format: "read %.2f GB in %.2fs = %.1f MB/s", Double(moved) / 1e9, el, mbps))
        try await controller.logout()
    }
}

#if ISCSICTL_DESTRUCTIVE
// MARK: write-bench

/// Sequential write throughput over raw NVMe/TCP — the write-side twin of
/// `read-bench`, and the way to compare transports without the FSKit path in
/// the way (it measured TCP's Nagle setting, 2026-10-05). DESTRUCTIVE.
struct NVMeWriteBench: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "write-bench",
        abstract: "Sequential write throughput over raw NVMe/TCP. DESTRUCTIVE — scratch namespaces only."
    )

    @OptionGroup var options: NVMeOptions

    @Option(help: "Subsystem NQN to connect to.")
    var subsystem: String

    @Option(help: "Namespace ID.")
    var nsid: UInt32 = 1

    @Option(help: "Megabytes to write.")
    var megabytes: Int = 512

    @Option(help: "Bytes per request.")
    var chunk: Int = 1 << 20

    @Option(help: "Starting offset in megabytes.")
    var offsetMB: Int = 0

    @Option(help: "Requests to keep outstanding at once.")
    var queueDepth: Int = 1

    @Option(help: "Cap on a single NVMe command; a larger request is split into several issued together.")
    var maxTransfer: Int = 256 << 10

    @Flag(help: "Send every write with FUA (what the shipping daemon does by default).")
    var fua = false

    func run() async throws {
        guard queueDepth >= 1 else { throw ValidationError("--queue-depth must be at least 1") }
        guard chunk > 0, maxTransfer > 0, megabytes > 0, offsetMB >= 0 else {
            throw ValidationError("--chunk, --max-transfer and --megabytes must be positive, and --offset-mb non-negative")
        }
        let controller = try await options.connect(subsystem: subsystem, nsid: nsid, logger: options.makeLogger())
        let device = NVMeBlockDevice(controller: controller, nsid: nsid,
                                     maxTransferBytes: maxTransfer, writeThrough: fua)
        let (blockSize, blockCount) = try await device.readCapacity()
        let capacity = try safeCapacityBytes(blockSize: blockSize, blockCount: blockCount)
        print("capacity \(capacity / 1_048_576) MiB, blockSize \(blockSize), "
              + "chunk \(chunk), maxTransfer \(maxTransfer), queueDepth \(queueDepth), fua \(fua)")

        let (rawOffset, offOverflow) = UInt64(offsetMB).multipliedReportingOverflow(by: 1_048_576)
        guard !offOverflow else { throw ValidationError("--offset-mb overflows 64 bits") }
        var offset = rawOffset - (rawOffset % UInt64(blockSize))
        var plan: [(offset: UInt64, length: Int)] = []
        let (totalBytes, remOverflow) = megabytes.multipliedReportingOverflow(by: 1_048_576)
        guard !remOverflow else { throw ValidationError("--megabytes overflows") }
        var remaining = totalBytes
        while remaining > 0, offset < capacity {
            var n = min(chunk, remaining, Int(min(capacity - offset, UInt64(Int.max))))
            n -= n % blockSize
            guard n > 0 else { break }
            plan.append((offset, n))
            offset += UInt64(n)
            remaining -= n
        }
        // One pattern, sliced per request: what is written does not matter,
        // only that it is not all zeros a target could shortcut.
        let pattern = Data((0 ..< chunk).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })

        let start = Date()
        var moved = 0
        if queueDepth == 1 {
            for request in plan {
                try await device.write(offset: request.offset, data: pattern.prefix(request.length))
                moved += request.length
            }
        } else {
            moved = try await withThrowingTaskGroup(of: Int.self) { group in
                var issued = 0
                var total = 0
                for _ in 0 ..< min(queueDepth, plan.count) {
                    let request = plan[issued]
                    issued += 1
                    group.addTask {
                        try await device.write(offset: request.offset, data: pattern.prefix(request.length))
                        return request.length
                    }
                }
                while let done = try await group.next() {
                    total += done
                    guard issued < plan.count else { continue }
                    let request = plan[issued]
                    issued += 1
                    group.addTask {
                        try await device.write(offset: request.offset, data: pattern.prefix(request.length))
                        return request.length
                    }
                }
                return total
            }
        }
        let el = Date().timeIntervalSince(start)
        let mbps = Double(moved) / el / 1_000_000
        print(String(format: "wrote %.2f GB in %.2fs = %.1f MB/s", Double(moved) / 1e9, el, mbps))
        try await controller.logout()
    }
}
#endif // ISCSICTL_DESTRUCTIVE

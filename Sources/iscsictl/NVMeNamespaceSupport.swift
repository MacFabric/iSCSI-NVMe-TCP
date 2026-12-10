import ArgumentParser
import Darwin
import Foundation
import os
import NVMeKit
import InitiatorShared
import iSCSIKit

struct NVMeNamespaceOptions: ParsableArguments {
    @Argument(help: "Subsystem host (IP or DNS name).") var host: String
    @Option(help: "NVMe/TCP port.") var port: UInt16 = 4420
    @Option(help: "Subsystem NQN.") var subsystem: String
    @Option(help: "Namespace ID.") var nsid: UInt32 = 1

    func validate() throws {
        guard geteuid() != 0 else { throw NamespaceError("Run as the logged-in user without sudo. Targets belong to each account.") }
        guard port > 0, nsid > 0, nsid < UInt32.max, NQN.isValid(subsystem),
              !subsystem.contains("/"),
              MountResourceURL.make(host: host, port: port, target: subsystem, lun: UInt64(nsid)) != nil
        else { throw ValidationError("Invalid portal, subsystem NQN, or namespace ID.") }
    }

    func withVolume(_ body: (URL, URL) throws -> Void) throws {
        try validate()
        let records = try namespaceTargets()
        guard let record = NamespaceLifecycle.record(in: records, host: host, port: port,
                                                     subsystem: subsystem, nsid: UInt64(nsid)),
              let resource = MountResourceURL.make(host: record.host, port: record.port,
                                                   target: record.targetIQN, lun: record.lun)
        else { throw NamespaceError("Namespace is not configured. Add it with nvme add first.") }
        let volume = namespaceVolume(for: record)
        try withNamespaceWriteLock(at: volume) {
            try body(resource, volume)
        }
    }
}

func namespaceMountMatches(_ mount: MountTableEntry, volume: URL, resource: URL) -> Bool {
    guard mount.on == volume.path, let source = URL(string: mount.from),
          source.scheme == resource.scheme, source.user == nil, source.password == nil, source.fragment == nil else { return false }
    if mount.from == resource.absoluteString || mount.from.hasPrefix(resource.absoluteString + "?") { return true }
    guard case let .daemon(host, port, target, unit) = MountResourceURL.parse(source),
          case let .daemon(expectedHost, expectedPort, expectedTarget, expectedUnit) = MountResourceURL.parse(resource)
    else { return false }
    return host.caseInsensitiveCompare(expectedHost) == .orderedSame && port == expectedPort
        && target == expectedTarget && unit == expectedUnit
}

func namespaceVolume(for record: TargetRecord, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
    let portal = MountpointTag.portal(host: record.host, port: record.port)
    let tag = MountpointTag.derive(portal: portal, targetIQN: record.targetIQN, lun: record.lun)
    return home.appendingPathComponent("Library/Caches/me.herko.iSCSIInitiator")
        .appendingPathComponent(tag, isDirectory: true)
}

func namespaceImage(in volume: URL) -> URL {
    volume.appendingPathComponent("lun0.img", isDirectory: false)
}

struct NamespaceError: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func namespaceTargets() throws -> [TargetRecord] {
    let data: Data
    do {
        data = try namespaceRequest { proxy, finish in proxy.listTargets(reply: finish) }
    } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
        [NSXPCConnectionInterrupted, NSXPCConnectionInvalid, NSXPCConnectionCodeSigningRequirementFailure].contains(error.code) {
        throw NamespaceError("Cannot read saved targets from iscsid. Check that the daemon is enabled. A release daemon requires the project's Developer ID signed iscsictl. (\(error.domain) \(error.code))")
    }
    return try JSONDecoder().decode([TargetRecord].self, from: data)
}

func namespaceRequest(
    _ request: (ISCSIDaemonProtocol, @escaping @Sendable (Data?, Error?) -> Void) throws -> Void
) throws -> Data {
    let connection = NSXPCConnection(machServiceName: iscsiDaemonServiceName, options: .privileged)
    connection.remoteObjectInterface = NSXPCInterface(with: ISCSIDaemonProtocol.self)
    connection.resume()
    defer { connection.invalidate() }
    let semaphore = DispatchSemaphore(value: 0)
    let result = OSAllocatedUnfairLock<Result<Data, Error>?>(initialState: nil)
    let finish: @Sendable (Data?, Error?) -> Void = { data, error in
        result.withLock { value in
            guard value == nil else { return }
            value = error.map { .failure($0) } ?? .success(data ?? Data())
            semaphore.signal()
        }
    }
    guard let proxy = connection.remoteObjectProxyWithErrorHandler({ finish(nil, $0) }) as? ISCSIDaemonProtocol
    else { throw NamespaceError("Cannot connect to iscsid.") }
    try request(proxy, finish)
    guard semaphore.wait(timeout: .now() + 30) == .success else { throw NamespaceError("iscsid did not reply.") }
    return try result.withLock { try $0!.get() }
}

func namespaceMounts() throws -> [MountTableEntry] {
    var buffer: UnsafeMutablePointer<statfs>?
    let count = getmntinfo_r_np(&buffer, MNT_NOWAIT)
    guard count > 0, let buffer else { throw NamespaceError("Cannot read mount table.") }
    defer { free(buffer) }
    return (0..<Int(count)).map { index in
        var entry = buffer[index]
        let from = withUnsafeBytes(of: &entry.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let on = withUnsafeBytes(of: &entry.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return MountTableEntry(from: from, on: on)
    }
}

func namespaceImages() throws -> [[String: Any]] {
    let data = try runNamespaceCommand("/usr/bin/hdiutil", ["info", "-plist"], output: .captureStdout)
    guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let images = plist["images"] as? [[String: Any]] else { throw NamespaceError("Cannot read image list.") }
    return images
}

func namespaceDevice(image: String) throws -> String? {
    NamespaceLifecycle.device(in: try namespaceImages(), imagePath: image)
}

func detachNamespaceDevice(image: String) throws {
    guard let disk = try namespaceDevice(image: image) else { return }
    do { try runNamespaceCommand("/usr/bin/hdiutil", ["detach", disk], output: .hdiutil(.detach)) }
    catch { if try namespaceDevice(image: image) != nil { throw error } }
}

func unmountNamespace(_ path: String) throws {
    // After a stalled target's disk goes, the volume stays busy for some
    // seconds and then comes free, so a refusal is not yet the final answer.
    // A volume nothing is using unmounts on the first try.
    let deadline = Date().addingTimeInterval(30)
    while true {
        guard try namespaceMounts().contains(where: { $0.on == path }) else { return }
        do { try runNamespaceCommand("/sbin/umount", [path], output: .quiet); return }
        catch {
            if try !namespaceMounts().contains(where: { $0.on == path }) { return }
            if Date() >= deadline { throw error }
            Thread.sleep(forTimeInterval: 1)
        }
    }
}

enum HdiutilDeprecation: String {
    case attach = "hdiutil: WARNING: 'hdiutil attach -nomount ...' is deprecated. Please use 'diskutil image attach --noMount ...' instead."
    case detach = "hdiutil: WARNING: 'hdiutil detach ...' is deprecated. Please use 'diskutil eject ...' instead."

    // Match a whole line without decoding or normalizing other diagnostics.
    func filteredStderr(_ data: Data) -> Data {
        let warning = Data(rawValue.utf8)
        var result = Data()
        var remaining = data[...]
        while !remaining.isEmpty {
            let line = remaining.prefix { $0 != 0x0a }
            let bytes = remaining.prefix(line.count + 1)
            if line != warning { result.append(bytes) }
            remaining = remaining.dropFirst(bytes.count)
        }
        return result
    }
}

enum NamespaceCommandOutput {
    case inherit
    case captureStdout
    case quiet  // Use stderr as the error message on failure.
    case hdiutil(HdiutilDeprecation, stderr: FileHandle = .standardError)
}

@discardableResult
func runNamespaceCommand(_ path: String, _ arguments: [String],
                         output: NamespaceCommandOutput = .inherit) throws -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    // Create a private (0600, O_EXCL | O_NOFOLLOW) temporary file inside the
    // user's 0700 cache directory to avoid pipe backpressure and world-readable
    // /tmp leaks when $TMPDIR is overridden.
    let cacheDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/me.herko.iSCSIInitiator")
    try? FileManager.default.createDirectory(
        at: cacheDir, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    let tempBase = FileManager.default.fileExists(atPath: cacheDir.path)
        ? cacheDir : FileManager.default.temporaryDirectory
    let file = tempBase.appendingPathComponent(".cmd-\(UUID().uuidString)")
    let fd = open(file.path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW, 0o600)
    guard fd >= 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close(); try? FileManager.default.removeItem(at: file) }
    switch output {
    case .inherit: break
    case .captureStdout: process.standardOutput = handle
    case .quiet: process.standardError = handle
    case let .hdiutil(operation, _):
        if operation == .attach { process.standardOutput = FileHandle.nullDevice }
        process.standardError = handle
    }
    // Forward diagnostics on failure and timeout as well as success.
    defer {
        if case let .hdiutil(operation, stderr) = output,
           let data = try? Data(contentsOf: file) {
            stderr.write(operation.filteredStderr(data))
        }
    }
    try process.run()
    let deadline = Date().addingTimeInterval(60)
    while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    if process.isRunning {
        process.terminate()
        let grace = Date().addingTimeInterval(2)
        while process.isRunning && Date() < grace { Thread.sleep(forTimeInterval: 0.05) }
        if process.isRunning {
            let pid = process.processIdentifier
            if pid > 0 {
                guard kill(pid, SIGKILL) == 0 || errno == ESRCH else {
                    throw NamespaceError("Cannot terminate \(path): \(String(cString: strerror(errno))).")
                }
            }
        }
        // Reap the terminated child before callers inspect or tear down the
        // state it may have created. Sending a signal alone is asynchronous.
        process.waitUntilExit()
        throw NamespaceError("\(path) timed out after 60 seconds. Inspect attachment state before retrying.")
    }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        var said = ""
        if case .quiet = output {
            said = String(decoding: (try? Data(contentsOf: file)) ?? Data(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        throw NamespaceError(said.isEmpty ? "\(path) failed with status \(process.terminationStatus)." : said)
    }
    if case .captureStdout = output { return try Data(contentsOf: file) }
    return Data()
}

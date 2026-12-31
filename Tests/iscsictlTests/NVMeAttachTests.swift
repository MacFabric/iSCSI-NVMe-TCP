import Foundation
import InitiatorShared
import iSCSIKit
import Testing
@testable import iscsictl

struct NVMeAttachTests {
    @Test(arguments: ["fdbd:dc05:5:718::45", "nas.local", "127.0.0.1"])
    func reportsTargetTimeout(_ host: String) throws {
        let target = "nqn.2026-11.io.ceph:cnode1"
        let resource = try #require(MountResourceURL.make(host: host, port: 4421, target: target, lun: 5))
        let daemon = ISCSIError.nsError(from: DeadlineError.timedOut, context: "Connecting to \(target)")
        let mount = try #require(ISCSIError.nvmeMountTimeout(for: daemon, resource: resource))
        #expect(mount.code == Int(ETIMEDOUT))
        let stderr = "mount: Loading resource: \(mount.localizedDescription)\nmount: Unable to invoke task"
        let message = try #require(NVMeAttach.mountFailure(stderr, resource: resource, elapsed: .milliseconds(10580))).message
        let address = host.contains(":") ? "[\(host)]" : host
        #expect(message.hasPrefix("Connection to NVMe target timed out after 10.6s."))
        #expect(message.hasSuffix("Target:    \(address):4421\n  Subsystem: \(target)\n  NSID:      5"))
    }

    @Test(arguments: [true, false])
    func mountStderrAndStatus(timeout: Bool) throws {
        let resource = try #require(URL(string: "nvme://nas.local:4421/nqn.2026-11.io.ceph:cnode1/5"))
        let reason = timeout ? ISCSIError.nvmeConnectTimeout : "Input/output error"
        let raw = "mount: Loading resource: \(reason)\nmount: Unable to invoke task\n"
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting
        // Exercise the same child process and stderr handling without registering an extension.
        do {
            try runNamespaceCommand("/bin/sh", ["-c", #"printf '%s' "$1" >&2; exit 69"#, "mount", raw],
                                    stderr: writer) {
                NVMeAttach.mountFailure($0, resource: resource, elapsed: .seconds(10))
            }
            Issue.record("Expected mount failure")
        } catch let error as NamespaceError {
            if timeout {
                #expect(error.message.hasPrefix("Connection to NVMe target timed out after 10.0s."))
            } else {
                #expect(error.message == "/bin/sh failed with status 69.")
            }
        }
        try writer.close()
        let replayed = try pipe.fileHandleForReading.readToEnd() ?? Data()
        #expect(replayed == (timeout ? Data() : Data(raw.utf8)))
    }

    @Test func recognizesOlderDaemon() throws {
        let resource = try #require(URL(string: "nvme://nas.local:4420/nqn.2026-11.io.ceph:cnode1/5"))
        let old = NSError(domain: ISCSIError.domain, code: ISCSIError.Code.cannotConnect.rawValue,
                          userInfo: [ISCSIError.underlyingKey: "timedOut"])
        #expect(ISCSIError.nvmeMountTimeout(for: old, resource: resource) != nil)
    }

    @Test(arguments: ["iscsi://nas.local/iqn.2026-11.io.test:disk/0", "iscsi://proto/setup-probe",
                      "nvme://nas.local/iqn.2026-11.io.test:disk/1", "iscsi://nas.local/nqn.2026-11.io.test:disk/1"])
    func leavesISCSIAndMismatchedResourcesAlone(_ url: String) throws {
        let resource = try #require(URL(string: url))
        let error = ISCSIError.nsError(from: DeadlineError.timedOut)
        #expect(ISCSIError.nvmeMountTimeout(for: error, resource: resource) == nil)
        #expect(NVMeAttach.mountFailure(ISCSIError.nvmeConnectTimeout, resource: resource, elapsed: .seconds(10)) == nil)
    }

    @Test func otherFailuresAreNotTargetTimeouts() throws {
        let unavailable = TransportError.interfaceUnavailable(name: "en1", reason: "missing")
        let resource = try #require(URL(string: "nvme://nas.local:4420/nqn.2026-11.io.ceph:cnode1/5"))
        for error in [ISCSIError.nsError(from: unavailable), ISCSIError.nsError(from: SessionError.taskTimedOut),
                      POSIXError(.ETIMEDOUT) as NSError] {
            #expect(ISCSIError.nvmeMountTimeout(for: error, resource: resource) == nil)
        }
        for text in ["mount: Loading resource: Input/output error", "/sbin/mount failed with status 69.",
                     "/sbin/mount timed out after 60 seconds."] {
            #expect(NVMeAttach.mountFailure(text, resource: resource, elapsed: .seconds(10)) == nil)
        }
    }
}

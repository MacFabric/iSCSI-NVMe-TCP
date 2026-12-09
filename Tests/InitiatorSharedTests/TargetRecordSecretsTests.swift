import Testing
@testable import InitiatorShared

/// The daemon deletes a target's CHAP secrets when an edit points it at
/// another endpoint (`TargetStore.save`), and the target editor stops calling
/// the secret "Saved" on the same rule. Both ask `keepsSecrets`.
@Suite("Target record secrets follow the endpoint")
struct TargetRecordSecretsTests {
    private let saved = TargetRecord(id: "t1", displayName: "NAS", host: "nas.local",
                                     port: 3260, targetIQN: "iqn.x:disk0", lun: 0,
                                     chapUser: "herko")

    @Test("the same endpoint keeps them, whatever else changes")
    func sameEndpoint() {
        #expect(saved.keepsSecrets(host: "nas.local", port: 3260, targetIQN: "iqn.x:disk0"))
        // The host compared without case, as the daemon has always done.
        #expect(saved.keepsSecrets(host: "NAS.local", port: 3260, targetIQN: "iqn.x:disk0"))
        var renamed = saved
        renamed.displayName = "Other"
        renamed.lun = 3
        renamed.chapUser = "someone"
        #expect(saved.keepsSecrets(as: renamed))
    }

    @Test("another host, port or target name loses them")
    func otherEndpoint() {
        #expect(!saved.keepsSecrets(host: "nas2.local", port: 3260, targetIQN: "iqn.x:disk0"))
        #expect(!saved.keepsSecrets(host: "nas.local", port: 13260, targetIQN: "iqn.x:disk0"))
        #expect(!saved.keepsSecrets(host: "nas.local", port: 3260, targetIQN: "iqn.x:disk1"))
        // Target names are compared exactly: the daemon never folded them.
        #expect(!saved.keepsSecrets(host: "nas.local", port: 3260, targetIQN: "IQN.x:disk0"))
    }
}

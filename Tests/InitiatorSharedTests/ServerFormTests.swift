import Testing
@testable import InitiatorShared

/// The server editor's fields, and the record and discovery secret they
/// save as.
@Suite("Server form")
struct ServerFormTests {

    private func form(name: String = "", host: String = "nas.local", port: String = "3260",
                      nvme: Bool = false, chapUser: String = "",
                      interface: String? = nil, fallback: Bool = false) -> ServerForm {
        ServerForm(name: name, host: host, port: port, isNVMe: nvme, chapUser: chapUser,
                   networkInterface: interface, interfaceFallback: fallback)
    }

    @Test("the name is trimmed, and a blank one saves as none, so the title is the address")
    func nameTrimmedAndBlankIsNone() {
        #expect(form(name: "  Photos NAS ").record(id: "a", defaultPort: 3260).displayName == "Photos NAS")
        #expect(form(name: "   ").record(id: "a", defaultPort: 3260).displayName == nil)
        #expect(form(name: "").record(id: "a", defaultPort: 3260).title == "nas.local")
    }

    @Test("the address is saved as a record must hold it: trimmed, without IPv6 brackets")
    func addressNormalized() {
        #expect(form(host: "  nas.local \n").record(id: "a", defaultPort: 3260).host == "nas.local")
        #expect(form(host: "[fe80::1]").record(id: "a", defaultPort: 3260).host == "fe80::1")
        #expect(!form(host: "  ").hasAddress)
        #expect(form(host: " nas.local ").hasAddress)
    }

    @Test("an empty or unparsable port is the protocol's default; port 0 is not a port")
    func portFallsBackToTheDefault() {
        #expect(form(port: "3261").record(id: "a", defaultPort: 3260).port == 3261)
        #expect(form(port: "").record(id: "a", defaultPort: 3260).port == 3260)
        #expect(form(port: "iscsi").record(id: "a", defaultPort: 3260).port == 3260)
        #expect(form(port: "70000").record(id: "a", defaultPort: 3260).port == 3260)
        #expect(form(port: "0").record(id: "a", defaultPort: 3260).port == 3260)
        #expect(form(port: " 4421 ", nvme: true).record(id: "a", defaultPort: 4420).port == 4421)
    }

    @Test("an NVMe/TCP server keeps no CHAP user and is given no secret")
    func nvmeHasNoCHAP() {
        let nvme = form(port: "4420", nvme: true, chapUser: "admin")
        let record = nvme.record(id: "a", defaultPort: 4420)
        #expect(record.isNVMe)
        #expect(record.chapUser == nil)
        #expect(nvme.secretToSave(typed: "a long enough secret") == nil)
        #expect(!nvme.credentialIncomplete(typedSecret: "", hasStoredSecret: false))
        #expect(!nvme.secretTooShort(typed: "short"))
    }

    @Test("an iSCSI server's CHAP user is trimmed, and a blank one is none")
    func iscsiCHAPUser() {
        #expect(form(chapUser: " admin ").record(id: "a", defaultPort: 3260).chapUser == "admin")
        #expect(form(chapUser: "  ").record(id: "a", defaultPort: 3260).chapUser == nil)
    }

    @Test("a typed secret replaces the stored one; nothing typed leaves it")
    func secretToSave() {
        let withUser = form(chapUser: "admin")
        #expect(withUser.secretToSave(typed: "twelve chars") == "twelve chars")
        #expect(withUser.secretToSave(typed: "") == nil)
        // No user: nothing is sent, and the model deletes the stored secret,
        // as a target with no user keeps none.
        #expect(form(chapUser: "").secretToSave(typed: "twelve chars") == nil)
    }

    @Test("a typed secret under 12 bytes is too short; none typed is not")
    func secretLength() {
        let withUser = form(chapUser: "admin")
        #expect(withUser.secretTooShort(typed: "eleven char"))
        #expect(!withUser.secretTooShort(typed: "twelve chars"))
        #expect(!withUser.secretTooShort(typed: ""))
    }

    @Test("a CHAP user needs a secret, typed or already saved")
    func credentialIncomplete() {
        let withUser = form(chapUser: "admin")
        #expect(withUser.credentialIncomplete(typedSecret: "", hasStoredSecret: false))
        #expect(!withUser.credentialIncomplete(typedSecret: "", hasStoredSecret: true))
        #expect(!withUser.credentialIncomplete(typedSecret: "twelve chars", hasStoredSecret: false))
        #expect(!form(chapUser: " ").credentialIncomplete(typedSecret: "", hasStoredSecret: false))
    }

    @Test("the fallback is stored only with an interface chosen")
    func fallbackOnlyWithAnInterface() {
        let automatic = form(interface: nil, fallback: true).record(id: "a", defaultPort: 3260)
        #expect(automatic.networkInterface == nil)
        #expect(automatic.interfaceFallback == nil)
        let pinned = form(interface: "en18", fallback: true).record(id: "a", defaultPort: 3260)
        #expect(pinned.networkInterface == "en18")
        #expect(pinned.interfaceFallback == true)
        #expect(form(interface: "en18", fallback: false).record(id: "a", defaultPort: 3260)
            .interfaceFallback == false)
    }

    @Test("a saved server's fields save as that server, unchanged")
    func editingRoundTrips() {
        let saved = ServerRecord(id: "s1", displayName: "Backup", host: "backup.lan", port: 3261,
                                 isNVMe: false, chapUser: "admin",
                                 networkInterface: "en0", interfaceFallback: true)
        #expect(ServerForm(editing: saved).record(id: saved.id, defaultPort: 3260) == saved)

        let implied = ServerRecord(id: "s2", host: "192.168.20.1", port: 4420, isNVMe: true)
        #expect(ServerForm(editing: implied).record(id: implied.id, defaultPort: 4420) == implied)
    }
}

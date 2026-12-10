import Foundation
import Testing
@testable import iscsictl

struct NVMeAttachTests {
    private let warning = "hdiutil: WARNING: 'hdiutil attach -nomount ...' is deprecated. Please use 'diskutil image attach --noMount ...' instead."

    @Test func onlyExactWarningLinesAreRemoved() {
        let other = Data("hdiutil: WARNING: another warning\n\nprefix \(warning)\n\(warning) extra\n".utf8)
        let tail = Data([0xff, 0x41])
        let input = other + Data("\(warning)\n\(warning)\n".utf8) + tail
        #expect(NVMeAttach.filteredAttachStderr(input) == other + tail)
        #expect(NVMeAttach.filteredAttachStderr(Data(warning.utf8)).isEmpty)
    }

    @Test(arguments: [0, 1])
    func forwardsStderrAndDiscardsStdout(status: Int) throws {
        var forwarded = Data()
        let script = #"echo ignored; echo "$1" >&2; printf 'disk error' >&2; exit "$2""#
        do {
            try runNamespaceCommand("/bin/sh", ["-c", script, "test", warning, String(status)],
                                    output: .discardStdoutAndForwardStderr {
                forwarded = NVMeAttach.filteredAttachStderr($0)
            })
            #expect(status == 0)
        } catch is NamespaceError {
            #expect(status == 1)
        }
        #expect(forwarded == Data("disk error".utf8))
    }
}

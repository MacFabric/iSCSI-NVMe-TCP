import Foundation
import Testing
@testable import iscsictl

struct NVMeAttachTests {
    private let attach = "hdiutil: WARNING: 'hdiutil attach -nomount ...' is deprecated. Please use 'diskutil image attach --noMount ...' instead."
    private let detach = "hdiutil: WARNING: 'hdiutil detach ...' is deprecated. Please use 'diskutil eject ...' instead."

    @Test(arguments: [HdiutilDeprecation.attach, .detach])
    func onlyExactWarningLinesAreRemoved(operation: HdiutilDeprecation) {
        let warning = operation == .attach ? attach : detach
        let unrelated = operation == .attach ? detach : attach
        let other = Data("\(unrelated)\nhdiutil: WARNING: another warning\n\nprefix \(warning)\n\(warning) extra\n".utf8)
        let tail = Data([0xff, 0x41])
        let input = other + Data("\(warning)\n\(warning)\n".utf8) + tail
        #expect(operation.filteredStderr(input) == other + tail)
        #expect(operation.filteredStderr(Data(warning.utf8)).isEmpty)
    }

    @Test(arguments: [HdiutilDeprecation.attach, .detach], [0, 1])
    func forwardsOtherStderr(operation: HdiutilDeprecation, status: Int) throws {
        let warning = operation == .attach ? attach : detach
        let pipe = Pipe()
        let script = #"echo "$1" >&2; printf 'disk error' >&2; exit "$2""#
        do {
            try runNamespaceCommand("/bin/sh", ["-c", script, "test", warning, String(status)],
                                    output: .hdiutil(operation, stderr: pipe.fileHandleForWriting))
            #expect(status == 0)
        } catch is NamespaceError {
            #expect(status == 1)
        }
        try pipe.fileHandleForWriting.close()
        let forwarded = try pipe.fileHandleForReading.readToEnd()
        #expect(forwarded == Data("disk error".utf8))
    }
}

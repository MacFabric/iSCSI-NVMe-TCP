import Foundation
import Testing
@testable import InitiatorShared

/// The AppleScripts Setup and the uninstaller run through `osascript` to
/// install and remove `/usr/local/bin/iscsictl`. They live in Swift strings,
/// where `\"` is a bare quote, so a quote meant for the shell inside an
/// AppleScript string ends the AppleScript string instead. Build 62.1 shipped
/// both scripts that way: Install Command failed every time with
/// "syntax error: Expected end of line, etc. but found unknown token (-2741)",
/// before any password prompt. Only compiling them catches that.
@Suite("Command-line scripts")
struct CommandLineScriptTests {
    @Test("the install and remove scripts compile", arguments: [
        ("install", CommandLineLink.installScript),
        ("remove", CommandLineLink.removeScript),
    ])
    func compiles(name: String, script: String) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdline-script-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("\(name).applescript")
        try script.write(to: source, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
        process.arguments = ["-o", dir.appendingPathComponent("\(name).scpt").path, source.path]
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let output = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0,
                "\(name) script: \(String(decoding: output, as: UTF8.self))")
    }

    /// The quotes the shell needs must reach it: `osacompile` accepts a
    /// script whose shell command has lost them, as long as the AppleScript
    /// itself parses.
    @Test("the shell commands keep their quotes")
    func shellQuotesSurvive() {
        #expect(CommandLineLink.installScript.contains(#"\"$tmp\""#))
        #expect(CommandLineLink.removeScript.contains(#"\"$dest\""#))
    }
}

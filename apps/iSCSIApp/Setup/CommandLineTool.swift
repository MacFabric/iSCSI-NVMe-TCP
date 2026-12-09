//
//  CommandLineTool.swift
//  Optional setup step: `iscsictl` on the PATH, in /usr/local/bin.
//
//  Since 1.0.1 a root-owned copy, not a link into the bundle, which an account
//  that can write the bundle could swap under `sudo iscsictl`. Up to 1.0.0 it
//  was a link, and a link there is still recognized and removed. A copy has
//  a cost the link did not: an update replaces the bundle, and the copy does
//  not follow, so it no longer matches this app's tool. /usr/local/bin is
//  already in /etc/paths, but it is root's, and a clean Mac does not have it.
//  The scripts themselves are in `CommandLineLink`, where a test compiles them.
//
//  An administrator prompt and not a call into iscsid. The daemon could do this
//  with no prompt, but then any account, administrator or not, could change a
//  system directory through it, and a root daemon would carry another path that
//  writes to the filesystem, for the sake of one link.
//
//  `osascript` and not `NSAppleScript`, which is main-thread only and would
//  freeze the app for as long as the password dialog stays up. The cost is that
//  the dialog is headed "osascript", which `with prompt` makes up for.
//
//  No `consentPrompt`: that dialog is the consent, and says what it is for.
//

import Foundation
import InitiatorShared
import iSCSIKit

@MainActor
final class CommandLineTool: SetupStep {
    let id = "command-line"
    let title = String(localized: "iscsictl on the command line")
    let isOptional = true
    private(set) var state: StepState = .checking
    /// Why the last attempt failed. Cancelling the prompt is not a failure.
    private var failure: String?

    func check() async {
        let path = CommandLineLink.path
        switch Self.currentLink() {
        case .ours:
            failure = nil
            state = .satisfied(String(localized: "\(path) is installed from this app"))
        case .absent:
            state = .actionable(failure ?? String(localized: "Optional. Installs a root-owned copy of iscsictl in /usr/local/bin so it runs from any Terminal, for every account on this Mac. macOS asks for an administrator's password."))
        case .otherLink(let destination):
            state = .blocked(String(localized: "\(path) already links to \(destination), so it is left alone."))
        case .notALink:
            state = .blocked(String(localized: "\(path) already exists and is not from this app, so it is left alone."))
        }
    }

    var actionLabel: String? {
        if case .actionable = state { return String(localized: "Install Command") }
        return nil
    }

    func perform() async {
        failure = nil
        guard Bundle.main.bundleURL.path.hasPrefix("/Applications/") else {
            failure = String(localized: "Move the app to /Applications before installing iscsictl.")
            return
        }
        let tool = Self.tool
        let prompt = String(localized: "iSCSI/NVMe/TCP Initiator wants to install the iscsictl command in /usr/local/bin.")
        // Off the main actor, like every subprocess the app waits on: this one
        // waits for a person to type a password.
        let outcome = await Task.detached {
            Self.asAdministrator(CommandLineLink.installScript, arguments: [tool, prompt])
        }.value
        if case .failed(let why) = outcome {
            failure = String(localized: "The command could not be installed: \(why)")
        }
    }

    // MARK: - Shared with the uninstaller

    enum Outcome: Sendable, Equatable {
        case done
        case cancelled
        case failed(String)
    }

    /// The tool in this copy of the app.
    nonisolated static var tool: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/iscsictl").path
    }

    /// `lstat`, not `fileExists`, which follows the link and calls a dangling
    /// one absent. Recognizes both a root-owned regular file copy matching
    /// `Self.tool` and a legacy symlink pointing to `Self.tool` so Uninstall
    /// cleanly handles either.
    nonisolated static func currentLink() -> CommandLineLink {
        var info = stat()
        let exists = lstat(CommandLineLink.path, &info) == 0
        let isSymlink = exists && (info.st_mode & S_IFMT) == S_IFLNK
        let destination = isSymlink
            ? (try? FileManager.default.destinationOfSymbolicLink(atPath: CommandLineLink.path))
            : nil
        let installedMatchesTool: Bool = {
            guard exists, !isSymlink,
                  (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_uid == 0, (info.st_mode & 0o022) == 0 else { return false }
            return FileManager.default.contentsEqual(atPath: CommandLineLink.path, andPath: tool)
        }()
        return .decide(exists: exists, destination: destination, tool: tool,
                       installedMatchesTool: installedMatchesTool)
    }

    /// Only after `currentLink()` says `.ours`: the privileged script also
    /// re-verifies ownership/identity atomically under root to prevent TOCTOU.
    nonisolated static func removeLink() async -> Outcome {
        let tool = Self.tool
        let prompt = String(localized: "iSCSI/NVMe/TCP Initiator wants to remove the iscsictl command from /usr/local/bin.")
        return await Task.detached { asAdministrator(CommandLineLink.removeScript, arguments: [tool, prompt]) }.value
    }

    // MARK: - Privileged commands



    private nonisolated static func asAdministrator(
        _ script: String, arguments: [String] = []
    ) -> Outcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        // `--` ends osascript's option parsing so script arguments beginning
        // with `-` (e.g. localized prompts) are never interpreted as flags.
        process.arguments = ["-e", script, "--"] + arguments
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        do {
            try process.run()
        } catch {
            return .failed(error.localizedDescription)
        }
        let output = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus != 0 else { return .done }

        // `0:17: execution error: User canceled. (-128)`
        let text = String(decoding: output, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasSuffix("(-128)") { return .cancelled }
        return .failed(text.components(separatedBy: "execution error: ").last ?? text)
    }
}

//
//  CommandLineTool.swift
//  Optional setup step: `iscsictl` on the PATH, by a link in /usr/local/bin.
//
//  A link and not a copy, because an update replaces the bundle at the same
//  path: the link goes on pointing at the current tool with nothing to do,
//  where a copy would go stale. A process started through it is still the
//  signed tool, by its real path, and satisfies the daemon's requirement
//  (26.7.2 VM, 2026-11-04). /usr/local/bin is already in /etc/paths, but it is
//  root's, and a clean Mac does not have it, hence `mkdir -p`.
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
            Self.asAdministrator(Self.addScript, arguments: [tool, prompt])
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
        return await Task.detached { asAdministrator(removeScript, arguments: [tool, prompt]) }.value
    }

    // MARK: - Privileged commands

    /// Installs a root-owned (`0755 root:wheel`) regular copy rather than a
    /// symlink into the user-owned app bundle, eliminating cross-account / sudo
    /// binary replacement. Verifies `/usr/local` and `/usr/local/bin` are not
    /// symlinks and never replaces an existing entry.
    private nonisolated static let addScript = """
        on run argv
            set src to quoted form of (item 1 of argv)
            set cmd to "set -e; " ¬
                & "if [ -L /usr/local ] || [ -L /usr/local/bin ]; then echo 'Refusing symlinked system directory' >&2; exit 1; fi; " ¬
                & "if [ ! -d /usr/local/bin ]; then /bin/mkdir -p -m 0755 /usr/local/bin && /usr/sbin/chown root:wheel /usr/local/bin; fi; " ¬
                & "if [ -e \(CommandLineLink.path) ] || [ -L \(CommandLineLink.path) ]; then echo '\(CommandLineLink.path) already exists' >&2; exit 1; fi; " ¬
                & "if [ ! -f " & src & " ] || [ -L " & src & " ]; then echo 'Invalid source tool' >&2; exit 1; fi; " ¬
                & "tmp=$(/usr/bin/mktemp /usr/local/bin/.iscsictl.XXXXXX); " ¬
                & "trap '/bin/rm -f -- \"$tmp\"' EXIT; " ¬
                & "/usr/bin/install -m 0755 -o root -g wheel " & src & " \"$tmp\"; " ¬
                & "/bin/mv -n -- \"$tmp\" \(CommandLineLink.path); " ¬
                & "if [ -e \"$tmp\" ]; then echo '\(CommandLineLink.path) appeared concurrently' >&2; exit 1; fi; " ¬
                & "trap - EXIT"
            do shell script cmd ¬
                with prompt (item 2 of argv) ¬
                with administrator privileges
        end run
        """

    /// Re-verifies under root (closing the password-prompt TOCTOU window) that
    /// `/usr/local` and `/usr/local/bin` are real directories and that
    /// `/usr/local/bin/iscsictl` is either our legacy symlink or a regular file
    /// matching our tool before removing it.
    private nonisolated static let removeScript = """
        on run argv
            set src to quoted form of (item 1 of argv)
            set cmd to "set -e; " ¬
                & "if [ -L /usr/local ] || [ -L /usr/local/bin ]; then echo 'Refusing symlinked system directory' >&2; exit 1; fi; " ¬
                & "if [ -L \(CommandLineLink.path) ]; then " ¬
                & "  dest=$(/usr/bin/readlink \(CommandLineLink.path)); " ¬
                & "  [ \"$dest\" = " & src & " ] || { echo '\(CommandLineLink.path) no longer points to this app' >&2; exit 1; }; " ¬
                & "elif [ -f \(CommandLineLink.path) ]; then " ¬
                & "  /usr/bin/cmp -s \(CommandLineLink.path) " & src & " || { echo '\(CommandLineLink.path) does not match this app' >&2; exit 1; }; " ¬
                & "else " ¬
                & "  echo '\(CommandLineLink.path) is not installed by this app' >&2; exit 1; " ¬
                & "fi; " ¬
                & "/bin/rm -- \(CommandLineLink.path)"
            do shell script cmd ¬
                with prompt (item 2 of argv) ¬
                with administrator privileges
        end run
        """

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

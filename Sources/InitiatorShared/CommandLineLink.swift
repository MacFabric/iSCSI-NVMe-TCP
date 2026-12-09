//
//  CommandLineLink.swift
//  What is at /usr/local/bin/iscsictl, and so what setup may do about it.
//
//  That directory belongs to everything on the Mac and `iscsictl` is not a name
//  only this app could use, so the rule is that nothing there is this app's
//  unless it provably is: a link to the tool in this copy of the app. Anything
//  else is left alone, including a link that dangles, which setup cannot tell
//  from a link to a volume that is not mounted right now.
//

import Foundation

public enum CommandLineLink: Sendable, Equatable {
    /// Nothing there: setup may offer to add the link.
    case absent
    /// A link to this copy's tool. The only case uninstall may remove.
    case ours
    /// A link to anything else.
    case otherLink(String)
    /// A file or a directory.
    case notALink

    public static let path = "/usr/local/bin/iscsictl"

    /// - Parameters:
    ///   - exists: `lstat` found something, which a dangling link counts as.
    ///   - destination: where it points; nil when it is not a link.
    ///   - tool: the tool in this copy of the app.
    ///   - installedMatchesTool: true when the path is a root-owned regular
    ///     file whose contents match `tool` (the hardened install mode).
    public static func decide(exists: Bool, destination: String?, tool: String,
                              installedMatchesTool: Bool = false) -> CommandLineLink {
        guard exists else { return .absent }
        guard let destination else { return installedMatchesTool ? .ours : .notALink }
        return destination == tool ? .ours : .otherLink(destination)
    }


    /// Run by `osascript` with two arguments: the tool in this copy of the
    /// app, and the prompt. Installs a root-owned (`0755 root:wheel`) regular
    /// copy rather than a link into the app bundle, verifies `/usr/local` and
    /// `/usr/local/bin` are not links, and never replaces an existing entry.
    ///
    /// A Swift string, so a quote the shell needs inside an AppleScript string
    /// is written `\\\"`, so that AppleScript sees `\"`. A bare `\"` here
    /// ends the AppleScript string (62.1, CommandLineScriptTests).
    public static let installScript = """
    on run argv
        set src to quoted form of (item 1 of argv)
        set cmd to "set -e; " ¬
            & "if [ -L /usr/local ] || [ -L /usr/local/bin ]; then echo 'Refusing symlinked system directory' >&2; exit 1; fi; " ¬
            & "if [ ! -d /usr/local/bin ]; then /bin/mkdir -p -m 0755 /usr/local/bin && /usr/sbin/chown root:wheel /usr/local/bin; fi; " ¬
            & "if [ -e \(path) ] || [ -L \(path) ]; then echo '\(path) already exists' >&2; exit 1; fi; " ¬
            & "if [ ! -f " & src & " ] || [ -L " & src & " ]; then echo 'Invalid source tool' >&2; exit 1; fi; " ¬
            & "tmp=$(/usr/bin/mktemp /usr/local/bin/.iscsictl.XXXXXX); " ¬
            & "trap '/bin/rm -f -- \\\"$tmp\\\"' EXIT; " ¬
            & "/usr/bin/install -m 0755 -o root -g wheel " & src & " \\\"$tmp\\\"; " ¬
            & "/bin/mv -n -- \\\"$tmp\\\" \(path); " ¬
            & "if [ -e \\\"$tmp\\\" ]; then echo '\(path) appeared concurrently' >&2; exit 1; fi; " ¬
            & "trap - EXIT"
        do shell script cmd ¬
            with prompt (item 2 of argv) ¬
            with administrator privileges
    end run
    """

    /// Run like `installScript`. Re-verifies under root, closing the window
    /// while the password prompt is up, that `/usr/local` and `/usr/local/bin`
    /// are real directories and that `path` is this app's legacy link or a
    /// regular file matching the tool, before removing it.
    public static let removeScript = """
    on run argv
        set src to quoted form of (item 1 of argv)
        set cmd to "set -e; " ¬
            & "if [ -L /usr/local ] || [ -L /usr/local/bin ]; then echo 'Refusing symlinked system directory' >&2; exit 1; fi; " ¬
            & "if [ -L \(path) ]; then " ¬
            & "  dest=$(/usr/bin/readlink \(path)); " ¬
            & "  [ \\\"$dest\\\" = " & src & " ] || { echo '\(path) no longer points to this app' >&2; exit 1; }; " ¬
            & "elif [ -f \(path) ]; then " ¬
            & "  /usr/bin/cmp -s \(path) " & src & " || { echo '\(path) does not match this app' >&2; exit 1; }; " ¬
            & "else " ¬
            & "  echo '\(path) is not installed by this app' >&2; exit 1; " ¬
            & "fi; " ¬
            & "/bin/rm -- \(path)"
        do shell script cmd ¬
            with prompt (item 2 of argv) ¬
            with administrator privileges
    end run
    """
}

/// A public key as a server's `authorized_keys` holds it: type, key in base64, comment.
public struct AuthorizedKey: Hashable, Sendable {
    /// The key's algorithm, such as `ssh-ed25519`.
    public let type: String
    /// The key in SSH wire format, in base64.
    public let blob: String
    /// What tells the user which key this is. May be empty.
    public let comment: String

    /// Reads a public key line, as `ssh-keygen` writes it to a `.pub` file. Returns `nil`
    /// for anything else, including a line with options before the key.
    ///
    /// Characters of the comment that a shell could read as its own are replaced by `_`,
    /// so that `line` can stand inside double quotes in a script.
    public init?(line: String) {
        let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
        guard parts.count >= 2 else { return nil }
        let type = String(parts[0]), blob = String(parts[1])
        guard !type.isEmpty, type.unicodeScalars.allSatisfy(Self.typeCharacters.contains),
              type.hasPrefix("ssh-") || type.hasPrefix("ecdsa-") || type.hasPrefix("sk-"),
              blob.count >= 16, blob.unicodeScalars.allSatisfy(Self.blobCharacters.contains)
        else { return nil }
        self.type = type
        self.blob = blob
        let comment = parts.dropFirst(2).joined(separator: " ")
        self.comment = String(String.UnicodeScalarView(comment.unicodeScalars.map { scalar in
            Self.commentCharacters.contains(scalar) ? scalar : "_"
        }))
    }

    /// The line for `authorized_keys`, without a line break.
    public var line: String {
        comment.isEmpty ? "\(type) \(blob)" : "\(type) \(blob) \(comment)"
    }

    private static let letters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".unicodeScalars)
    private static let typeCharacters = letters.union("-@.".unicodeScalars)
    private static let blobCharacters = letters.union("+/=".unicodeScalars)
    private static let commentCharacters = letters.union(" -@._+=:/,".unicodeScalars)
}

/// Adds a public key to the account's `~/.ssh/authorized_keys` on a server, over a
/// connection that is already logged in: what `ssh-copy-id` does.
public enum AuthorizedKeyInstall {
    public enum Outcome: Hashable, Sendable {
        case added
        /// The file already had the key, so nothing was written.
        case alreadyPresent
    }

    /// The command to run on the server. It prints `added` or `present`.
    ///
    /// It makes `~/.ssh` and the file if they are missing, readable by the account only,
    /// ends an unfinished last line before adding its own, and adds nothing when a line
    /// of the file already holds this key, whatever that line's comment is. A line that
    /// only contains the key's text, such as one in quotation marks, does not count: the
    /// server does not accept such a line.
    ///
    /// The script runs in `sh` whatever the account's shell is. It is one line with no
    /// single quote and no exclamation mark, so the one pair of quotes around it is read
    /// the same way by sh, bash, zsh and csh.
    public static func command(for key: AuthorizedKey) -> String {
        // Lines that are comments are skipped; in the others, two fields next to each
        // other must be the key's type and the key.
        let find = "substr(\\$1, 1, 1) == \\\"#\\\" { next } "
            + "{ for (i = 1; i < NF; i++) if ((\\$i \\\" \\\" \\$(i + 1)) == k) found = 1 } "
            + "END { exit found ? 0 : 1 }"
        let script = [
            "umask 077",
            "k=\"\(key.type) \(key.blob)\"",
            "d=\"$HOME/.ssh\"",
            "f=\"$d/authorized_keys\"",
            "mkdir -p \"$d\" || exit 1",
            "if [ -f \"$f\" ] && awk -v k=\"$k\" \"\(find)\" \"$f\"; then echo present; exit 0; fi",
            // An unfinished last line would otherwise run into the new one.
            "if [ -s \"$f\" ] && [ -n \"$(tail -c 1 \"$f\")\" ]; then echo >> \"$f\" || exit 1; fi",
            "printf \"%s\\n\" \"\(key.line)\" >> \"$f\" || exit 1",
            "echo added",
        ].joined(separator: "; ")
        return "exec sh -c '\(script)'"
    }

    /// What the command did, or `nil` if it failed.
    public static func outcome(of result: CommandResult) -> Outcome? {
        guard result.status.succeeded else { return nil }
        switch result.text {
        case "added": return .added
        case "present": return .alreadyPresent
        default: return nil
        }
    }
}

import Foundation

/// The version `tmux -V` prints, such as `tmux 3.4`, `tmux 3.2a` or `tmux next-3.5`.
public struct TmuxVersion: Hashable, Sendable, CustomStringConvertible {
    /// The text after `tmux `.
    public let text: String
    /// `nil` when the text holds no number, as in `tmux master`.
    public let major: Int?
    public let minor: Int?

    public init(_ line: String) {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("tmux ") { text.removeFirst(5) }
        self.text = text
        // The first "digits.digits" in the text: "3.2a" -> 3.2, "next-3.5" -> 3.5,
        // "openbsd-7.4" -> 7.4.
        var numbers: [Int] = []
        var digits = ""
        for character in text + " " {
            if character.isASCII, character.isNumber {
                digits.append(character)
            } else {
                if let number = Int(digits) { numbers.append(number) }
                digits = ""
                if character != "." || numbers.count == 2, !numbers.isEmpty { break }
            }
        }
        major = numbers.first
        minor = numbers.count > 1 ? numbers[1] : (numbers.isEmpty ? nil : 0)
    }

    public var description: String { text }

    /// Whether the app uses control mode with this tmux. It needs 3.2 for flow control
    /// (`pause-after`). A build with no number in its version is a development build,
    /// which is newer than any release the app has to turn away.
    public var supportsControlMode: Bool {
        guard let major, let minor else { return true }
        return (major, minor) >= (3, 2)
    }
}

/// A tmux session on a host, as the session chooser shows it.
public struct TmuxSession: Hashable, Sendable, Identifiable {
    public let id: SessionID
    /// The name as tmux prints it: tmux writes control characters in a name as escapes.
    public let name: String
    public let windows: Int
    /// The number of clients attached to the session now.
    public let attachedClients: Int
    public let created: Date
    public let lastActivity: Date

    /// The name comes last because it is the one field that may hold a colon's
    /// neighbours: tmux never leaves a colon in a session name, but the chooser must not
    /// depend on what else a name may hold.
    static let format = "#{session_id}:#{session_windows}:#{session_attached}:#{session_created}:#{session_activity}:#{session_name}"

    /// Reads one line of `list-sessions -F` with `format`. `nil` for another form.
    public init?(line: String) {
        let fields = line.split(separator: ":", maxSplits: 5, omittingEmptySubsequences: false)
        guard fields.count == 6, fields[0].first == "$", let id = Int(fields[0].dropFirst()),
              let windows = Int(fields[1]), let attached = Int(fields[2]),
              let created = TimeInterval(fields[3]), let activity = TimeInterval(fields[4]), !fields[5].isEmpty
        else { return nil }
        self.id = SessionID(id)
        name = String(fields[5])
        self.windows = windows
        attachedClients = attached
        self.created = Date(timeIntervalSince1970: created)
        lastActivity = Date(timeIntervalSince1970: activity)
    }
}

/// What the app learns about tmux on a host before it attaches.
public enum TmuxProbe: Equatable, Sendable {
    /// The host has no tmux that the probe could find.
    case missing
    /// tmux is at `path`. `sessions` is empty when no tmux server runs.
    case found(path: String, version: TmuxVersion, sessions: [TmuxSession])

    /// A command for the user's shell, run with no terminal. It prints tmux's path, its
    /// version and the sessions, most recently used first after `parse`.
    ///
    /// A command run over SSH gets a short search path. On a Mac it leaves out the
    /// folders Homebrew and MacPorts install into, so the probe adds them, and the app
    /// then starts tmux by the full path the probe printed. Exit status 127 means that
    /// tmux was not found. `-u` makes tmux print names as UTF-8; without it, in the plain
    /// locale of such a command, it prints `_` for every other character.
    public static let command = """
        PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:/opt/local/bin"; \
        t=$(command -v tmux) || exit 127; echo "$t"; "$t" -V || exit 127; \
        "$t" -u list-sessions -F \(TmuxQuote.shell(TmuxSession.format)) 2>/dev/null; exit 0
        """

    /// Reads the probe's output. `exitCode` is the command's exit status, or `nil` when
    /// it ended another way. Anything but the expected form counts as no tmux: the
    /// user's shell may not be one that understands the probe.
    public static func parse(output: String, exitCode: Int?) -> TmuxProbe {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard exitCode == 0, lines.count >= 2, lines[0].hasPrefix("/"), lines[1].hasPrefix("tmux ") else {
            return .missing
        }
        let sessions = lines.dropFirst(2).compactMap(TmuxSession.init(line:))
            .sorted { ($0.lastActivity, $1.name) > ($1.lastActivity, $0.name) }
        return .found(path: lines[0], version: TmuxVersion(lines[1]), sessions: sessions)
    }
}

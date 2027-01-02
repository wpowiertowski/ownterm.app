/// Rules and suggestions for tmux session names.
public enum SessionName {
    /// Why the app does not take a typed name for a new session.
    public enum Problem: Error, Equatable, Sendable {
        case empty
        /// One of `.`, `:`, `#`, `$` and `\`. tmux turns `.` and `:` in a new session's
        /// name into `_`, reads `#` as the start of a format, doubles a backslash and
        /// puts two before a `$` that a letter follows, so the session would not get the
        /// name the user typed. Tested against tmux 3.4.
        case reservedCharacter
        /// A name must start with a letter or a digit. tmux reads a leading `@`, `%`,
        /// `=`, `-` or `~` in a target as something other than a name.
        case firstCharacter
        /// Control characters, which tmux would store as escapes, and a space at the end.
        case unprintable
        case tooLong
        /// A session with this name is already on the host.
        case taken
    }

    public static let lengthLimit = 64
    public static let reserved: Set<Character> = [".", ":", "#", "$", "\\"]

    /// Checks a name for a new session against the names on the host.
    public static func problem(in name: String, existing: some Sequence<String>) -> Problem? {
        guard let first = name.first else { return .empty }
        guard first.isLetter || first.isNumber else { return .firstCharacter }
        if name.contains(where: { reserved.contains($0) }) { return .reservedCharacter }
        if name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) || name.last == " " {
            return .unprintable
        }
        if name.count > lengthLimit { return .tooLong }
        if existing.contains(name) { return .taken }
        return nil
    }

    /// A name from the server, made safe to show: control characters are removed, so a
    /// name cannot move the cursor or hide text in the app's lists.
    public static func display(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }))
    }

    /// A name such as `amber-fox` that is not among `existing`: lower-case letters and a
    /// hyphen, so it needs no quoting and reads well in a list.
    public static func generate(avoiding existing: some Sequence<String>,
                                using generator: inout some RandomNumberGenerator) -> String {
        let taken = Set(existing)
        for _ in 0..<32 {
            let name = adjectives.randomElement(using: &generator)! + "-" + animals.randomElement(using: &generator)!
            if !taken.contains(name) { return name }
        }
        // Nearly every pair is taken, which no real host will reach. Add a number.
        let base = adjectives.randomElement(using: &generator)! + "-" + animals.randomElement(using: &generator)!
        var number = 2
        while taken.contains("\(base)-\(number)") { number += 1 }
        return "\(base)-\(number)"
    }

    public static func generate(avoiding existing: some Sequence<String>) -> String {
        var generator = SystemRandomNumberGenerator()
        return generate(avoiding: existing, using: &generator)
    }

    static let adjectives = [
        "amber", "azure", "brisk", "calm", "clever", "coral", "crisp", "dusky",
        "eager", "early", "gentle", "golden", "green", "hazel", "ivory", "jade",
        "keen", "lively", "lucky", "mellow", "misty", "noble", "olive", "quiet",
        "rapid", "rustic", "silver", "steady", "sunny", "swift", "tidy", "vivid",
    ]

    static let animals = [
        "badger", "bison", "crane", "deer", "dove", "eagle", "falcon", "finch",
        "fox", "gecko", "hare", "heron", "ibis", "koala", "lark", "lynx",
        "marten", "moose", "newt", "otter", "owl", "panda", "quail", "raven",
        "robin", "seal", "shrike", "stoat", "swan", "tern", "wolf", "wren",
    ]
}

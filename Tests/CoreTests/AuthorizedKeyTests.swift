import Foundation
import Testing
@testable import Core

private let blob = "AAAAC3NzaC1lZDI1NTE5AAAAIN/fqkPm3KmuR7K7WmxS5w8TLZlS4XV+sGl+ugK5S7kE"
private let otherLine = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPBpMptESaRrGrXdy11r5BZMLzos7W6vNAK7BXt+JmL+ laptop"

@Test func readsAPublicKeyLine() throws {
    let key = try #require(AuthorizedKey(line: "ssh-ed25519 \(blob) ownterm-test\n"))
    #expect(key.type == "ssh-ed25519" && key.blob == blob && key.comment == "ownterm-test")
    #expect(key.line == "ssh-ed25519 \(blob) ownterm-test")

    let bare = try #require(AuthorizedKey(line: "ecdsa-sha2-nistp256\t\(blob)"))
    #expect(bare.comment.isEmpty && bare.line == "ecdsa-sha2-nistp256 \(blob)")

    let spaced = try #require(AuthorizedKey(line: "ssh-rsa \(blob) Ada's  key"))
    #expect(spaced.comment == "Ada_s key")
}

@Test func refusesWhatIsNotAPublicKeyLine() {
    let lines = [
        "", "ssh-ed25519", "ssh-ed25519 short", "\u{201C}ssh-ed25519 \(blob) ownterm-test\u{201D}",
        "command=\"ls\" ssh-ed25519 \(blob)", "ssh-ed25519 \(blob.dropLast())$ x", "rsa \(blob)",
        "ssh-ed25519 AAAA\"$(id)\"AAAAAAAAAAAAAAAA",
    ]
    for line in lines {
        #expect(AuthorizedKey(line: line) == nil, "\(line)")
    }
}

@Test func theCommentCannotLeaveItsQuotes() throws {
    let key = try #require(AuthorizedKey(line: "ssh-ed25519 \(blob) a\"b$c`d\\e'f!g;h\u{201D}"))
    #expect(key.comment == "a_b_c_d_e_f_g_h_")
    let command = AuthorizedKeyInstall.command(for: key)
    #expect(command.hasPrefix("exec sh -c '") && command.hasSuffix("'"))
    let script = command.dropFirst("exec sh -c '".count).dropLast()
    #expect(!script.contains("'") && !script.contains("!") && !script.contains("\n"))
}

@Test func readsTheCommandsAnswer() {
    func result(_ text: String, code: Int) -> CommandResult {
        CommandResult(output: Data(text.utf8), errorOutput: Data(), truncated: false,
                      status: ExitStatus(code: code, signal: nil))
    }
    #expect(AuthorizedKeyInstall.outcome(of: result("added\n", code: 0)) == .added)
    #expect(AuthorizedKeyInstall.outcome(of: result("present\n", code: 0)) == .alreadyPresent)
    #expect(AuthorizedKeyInstall.outcome(of: result("", code: 1)) == nil)
    #expect(AuthorizedKeyInstall.outcome(of: result("added\n", code: 1)) == nil)
    #expect(AuthorizedKeyInstall.outcome(of: result("Welcome\nadded\n", code: 0)) == nil)
}

#if os(macOS) || os(Linux)
/// A home directory for one run of the command, as the account's shell would run it.
private struct Home {
    let directory: URL
    var file: URL { directory.appendingPathComponent(".ssh/authorized_keys") }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ownterm-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func write(_ text: String) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    var text: String? { try? String(contentsOf: file, encoding: .utf8) }

    func mode(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }

    func run(_ command: String, shell: String) throws -> (output: String, status: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-c", command]
        process.environment = ["HOME": directory.path, "PATH": "/usr/bin:/bin"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (String(decoding: data, as: UTF8.self), process.terminationStatus)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

private let shells = ["/bin/sh", "/bin/bash", "/bin/zsh", "/bin/ksh", "/bin/dash", "/bin/csh", "/bin/tcsh"]
    .filter { FileManager.default.isExecutableFile(atPath: $0) }

@Test(arguments: shells)
func addsTheKeyOnce(shell: String) throws {
    let key = try #require(AuthorizedKey(line: "ssh-ed25519 \(blob) ownterm-test"))
    let command = AuthorizedKeyInstall.command(for: key)
    let home = try Home()
    defer { home.remove() }

    let first = try home.run(command, shell: shell)
    #expect(first.output == "added\n" && first.status == 0)
    #expect(home.text == key.line + "\n")
    #expect(home.mode(home.file) == 0o600)
    #expect(home.mode(home.file.deletingLastPathComponent()) == 0o700)

    let second = try home.run(command, shell: shell)
    #expect(second.output == "present\n" && second.status == 0)
    #expect(home.text == key.line + "\n")
}

@Test(arguments: shells)
func keepsTheLinesThatAreThere(shell: String) throws {
    let key = try #require(AuthorizedKey(line: "ssh-ed25519 \(blob) ownterm-test"))
    let command = AuthorizedKeyInstall.command(for: key)
    // The last line has no line break, and the earlier ones only look like the key.
    let before = [
        "# ssh-ed25519 \(blob) commented out",
        "\u{201C}ssh-ed25519 \(blob) ownterm-test\u{201D}",
        "\"ssh-ed25519 \(blob) ownterm-test\"",
        otherLine,
    ].joined(separator: "\n")
    let home = try Home()
    defer { home.remove() }
    try home.write(before)

    let result = try home.run(command, shell: shell)
    #expect(result.output == "added\n" && result.status == 0)
    #expect(home.text == before + "\n" + key.line + "\n")

    try home.write("")
    #expect(try home.run(command, shell: shell).output == "added\n")
    #expect(home.text == key.line + "\n")
}

@Test(arguments: shells)
func findsTheKeyUnderAnotherComment(shell: String) throws {
    let key = try #require(AuthorizedKey(line: "ssh-ed25519 \(blob) ownterm-test"))
    let command = AuthorizedKeyInstall.command(for: key)
    let home = try Home()
    defer { home.remove() }
    for line in ["ssh-ed25519 \(blob)", "ssh-ed25519 \(blob) phone", "no-pty,command=\"uptime\" ssh-ed25519 \(blob) phone"] {
        let before = otherLine + "\n" + line + "\n"
        try home.write(before)
        let result = try home.run(command, shell: shell)
        #expect(result.output == "present\n" && result.status == 0, "\(line)")
        #expect(home.text == before)
    }
}

@Test func failsWhenTheFileCannotBeWritten() throws {
    let key = try #require(AuthorizedKey(line: "ssh-ed25519 \(blob) ownterm-test"))
    let home = try Home()
    defer { home.remove() }
    // A directory where the file should be.
    try FileManager.default.createDirectory(at: home.file, withIntermediateDirectories: true)
    let result = try home.run(AuthorizedKeyInstall.command(for: key), shell: "/bin/sh")
    #expect(result.status != 0 && result.output.isEmpty)
}
#endif

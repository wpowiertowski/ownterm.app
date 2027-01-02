import Core
import Foundation
import Testing
import TestSupport
import TmuxKit
@testable import SessionCore

// The backend against a tmux that the test plays. The tests against real tmux are in
// BridgeKitTests; here are the cases that real tmux does not produce on request.

private let size = TerminalSize(columns: 20, rows: 5)!

/// Plays tmux for one pane, `%0`. `snapshot` gives what stands between the lines tmux
/// writes for a snapshot's four commands, by the number of the snapshot.
private func tmux(snapshot: @escaping @Sendable (Int) -> String) -> FakeChannel {
    let channel = FakeChannel()
    let counter = Numbers()
    channel.onWrite = { line, channel in
        let number = counter.next()
        if line.contains("capture-pane") {
            channel.say(snapshot(counter.nextSnapshot()))
        } else if line.contains("#{pane_id}") {
            channel.say("%begin 1 \(number) 1\n%0\n%end 1 \(number) 1\n")
        } else if line.hasPrefix("detach-client") {
            channel.say("%begin 1 \(number) 1\n%end 1 \(number) 1\n%exit\n")
            channel.end()
        } else {
            channel.say("%begin 1 \(number) 1\n%end 1 \(number) 1\n")
        }
    }
    channel.say("%begin 1 1 0\n%end 1 1 0\n")
    return channel
}

private final class Numbers: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 100
    private var snapshots = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
    func nextSnapshot() -> Int { lock.withLock { snapshots += 1; return snapshots } }
}

/// tmux's four replies for a pane of 20 by 5 that shows `screen` with the cursor behind
/// the first row's text.
private func replies(screen: [String]) -> String {
    let state = "%0:20:5:0:0:\(screen[0].count):0:4294967295:4294967295:1:0:0:0:1:0:0:0:0:0:0:0:4:8,16:"
    func block(_ lines: [String]) -> String { "%begin 1 50 1\n" + lines.map { $0 + "\n" }.joined() + "%end 1 50 1\n" }
    return block([state]) + block(screen) + block([""]) + block([screen[0]])
}

private func attach(_ channel: FakeChannel) async throws -> (TmuxPaneBackend, TerminalScreen) {
    let backend = TmuxPaneBackend(channel: channel, size: size, pauseAfter: nil)
    let screen = TerminalScreen(size: size)
    Task {
        for await event in backend.events { screen.apply(event) }
    }
    try await backend.start()
    return (backend, screen)
}

private func wait(_ what: String, until condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("\(what) did not happen")
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@Test(.timeLimit(.minutes(1))) func outputFromBeforeTheSnapshotIsNotDrawnASecondTime() async throws {
    // tmux sends the pane's output and the snapshot's replies on one stream. What comes
    // before the replies is already in the snapshot; what comes after is not.
    let channel = tmux { _ in "%output %0 OLD\n" + replies(screen: ["shown"]) + "%output %0 NEW\n" }
    let (backend, screen) = try await attach(channel)
    try await wait("the output after the snapshot") { screen.rows[0] == "shownNEW" }
    #expect(screen.rows == ["shownNEW", "", "", "", ""])
    #expect(screen.resets == 1)
    #expect(await backend.pane == PaneID(0))
    await backend.close()
    try await wait("the end") { screen.ended != nil }
    #expect(screen.ended == .closed)
}

@Test(.timeLimit(.minutes(1))) func aChangeOfLayoutAndAPauseBringANewSnapshot() async throws {
    let channel = tmux { number in replies(screen: ["snapshot \(number)"]) }
    let (backend, screen) = try await attach(channel)
    try await wait("the first snapshot") { screen.rows[0] == "snapshot 1" }

    channel.say("%output %0 !\n%layout-change @0 b25d,20x5,0,0,0 b25d,20x5,0,0,0 *\n%output %0 dropped\n")
    try await wait("the second snapshot") { screen.rows[0] == "snapshot 2" }
    #expect(screen.resets == 2)

    // tmux paused the pane: it is resumed first, since nothing it writes while paused
    // is sent, and then read again.
    channel.say("%pause %0\n")
    try await wait("the third snapshot") { screen.rows[0] == "snapshot 3" }
    let lines = channel.written
    let resume = try #require(lines.lastIndex { $0.hasPrefix("refresh-client -A") })
    #expect(lines[resume + 1].contains("capture-pane"))

    // Another pane's output and pause are not this terminal's.
    channel.say("%output %7 other\n%pause %7\n%output %0 .\n")
    try await wait("the output") { screen.rows[0] == "snapshot 3." }
    #expect(screen.resets == 3)
    await backend.close()
}

@Test(.timeLimit(.minutes(1))) func typingAndPastingBecomeTmuxCommandsForThePane() async throws {
    let channel = tmux { _ in replies(screen: ["$ "]) }
    let (backend, screen) = try await attach(channel)
    try await wait("the snapshot") { screen.resets == 1 }
    await backend.send(Data("ls\r".utf8))
    await backend.paste("two\nlines")
    await backend.resize(TerminalSize(columns: 100, rows: 40)!)
    // The backend hands the lines to the client, which writes them from a task of its own.
    try await wait("the lines") { channel.written.last?.hasPrefix("refresh-client -C 100") == true }
    let lines = channel.written.suffix(4)
    #expect(Array(lines) == [
        "send-keys -t %0 -H 6c 73 0d\n",
        "set-buffer -b \"ownterm-paste\" -- \"two\\012lines\"\n",
        "paste-buffer -p -r -d -b \"ownterm-paste\" -t %0\n",
        "refresh-client -C 100,40\n",
    ])
    await backend.close()
}

@Test(.timeLimit(.minutes(1))) func aPaneThatCannotBeReadEndsTheBackendInsteadOfAskingForEver() async throws {
    let channel = tmux { _ in
        let block = "%begin 1 50 1\nnot a pane state\n%end 1 50 1\n"
        return block + block + block + block
    }
    let (_, screen) = try await attach(channel)
    try await wait("the end") { screen.ended != nil }
    #expect(screen.ended == .lost("tmux's description of the pane could not be read"))
    #expect(channel.written.filter { $0.contains("capture-pane") }.count == 3)
    #expect(screen.resets == 0)
}

@Test(.timeLimit(.minutes(1))) func theEndOfTmuxEndsTheBackend() async throws {
    let channel = tmux { _ in replies(screen: ["$ "]) }
    let (_, screen) = try await attach(channel)
    try await wait("the snapshot") { screen.resets == 1 }
    channel.say("%exit server exited\n")
    channel.end()
    try await wait("the end") { screen.ended != nil }
    #expect(screen.ended == .exited("server exited"))

    // The connection goes away without a word from tmux.
    let second = tmux { _ in replies(screen: ["$ "]) }
    let (_, other) = try await attach(second)
    try await wait("the snapshot") { other.resets == 1 }
    second.end(SSHError(.connectionLost, "the connection was lost"))
    try await wait("the end") { other.ended != nil }
    #expect(other.ended == .lost("the connection was lost"))

    // tmux refuses the session.
    let refused = FakeChannel()
    refused.say("%begin 1 1 0\ncan't find session: work\n%error 1 1 0\n%exit\n")
    refused.end()
    let backend = TmuxPaneBackend(channel: refused, size: size)
    await #expect(throws: TmuxError.rejected("can't find session: work")) { try await backend.start() }
}

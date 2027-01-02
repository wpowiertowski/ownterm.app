import Core
import Foundation
import Testing
@testable import TmuxKit

/// A channel that plays tmux: the test decides what "tmux" says and sees what was written.
final class FakeChannel: SSHChannel, @unchecked Sendable {
    let output: AsyncThrowingStream<Data, any Error>
    let errorOutput = AsyncThrowingStream<Data, any Error> { $0.finish() }
    private let feed: AsyncThrowingStream<Data, any Error>.Continuation
    private let lock = NSLock()
    private var lines: [String] = []
    private var closes = 0
    /// Called with each line the client writes.
    var onWrite: (@Sendable (String, FakeChannel) -> Void)?
    var failWrites = false

    init() {
        (output, feed) = AsyncThrowingStream<Data, any Error>.makeStream()
    }

    var written: [String] { lock.withLock { lines } }
    var closeCount: Int { lock.withLock { closes } }

    func say(_ text: String) { feed.yield(Data(text.utf8)) }
    func end(_ error: (any Error)? = nil) { feed.finish(throwing: error) }

    func write(_ data: Data) async throws(SSHError) {
        if failWrites { throw SSHError(.connectionLost, "the connection was lost") }
        let line = String(decoding: data, as: UTF8.self)
        lock.withLock { lines.append(line) }
        onWrite?(line, self)
    }

    func closeInput() async throws(SSHError) {}
    func resize(_ size: TerminalSize) async throws(SSHError) {}
    func exitStatus(timeout: Duration) async -> Core.ExitStatus? { nil }
    func close() async {
        lock.withLock { closes += 1 }
        feed.finish()
    }
}

/// Collects what the handler is given.
actor Seen {
    private(set) var events: [ControlModeEvent] = []
    func add(_ event: ControlModeEvent) { events.append(event) }
}

/// A fake tmux that answers command number n with the command's own text.
private func echoingChannel() -> FakeChannel {
    let channel = FakeChannel()
    let counter = Counter()
    channel.onWrite = { line, channel in
        let number = counter.next()
        let command = line.dropLast()
        if command == "bogus" {
            channel.say("%begin 1 \(number) 1\nunknown command: bogus\n%error 1 \(number) 1\n")
        } else if command == "detach-client" {
            channel.say("%begin 1 \(number) 1\n%end 1 \(number) 1\n%exit\n")
            channel.end()
        } else {
            channel.say("%begin 1 \(number) 1\nran \(command)\n%end 1 \(number) 1\n")
        }
    }
    return channel
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 100
    func next() -> Int { lock.withLock { value += 1; return value } }
}

@Test(.timeLimit(.minutes(1))) func nothingIsSentBeforeTmuxAnswers() async throws {
    // Until tmux has answered the command that started it, the terminal echoes and the
    // shell may be the reader, so a command waits.
    let channel = echoingChannel()
    let client = TmuxControlClient(channel: channel) { _ in }
    let reply = Task { try await client.command("list-windows") }
    try await Task.sleep(for: .milliseconds(100))
    #expect(channel.written.isEmpty)
    channel.say("\u{1B}P1000p%begin 1 99 0\r\n%end 1 99 0\r\n")
    #expect(try await reply.value.text == ["ran list-windows"])
    await client.close()
}

@Test(.timeLimit(.minutes(1))) func repliesFindTheirCommands() async throws {
    let channel = echoingChannel()
    let seen = Seen()
    let client = TmuxControlClient(channel: channel) { await seen.add($0) }
    channel.say("%begin 1 99 0\n%end 1 99 0\n%session-changed $0 work\n")
    try await client.attached()

    // Sent together, answered in order.
    async let first = client.command("list-windows")
    async let second = client.command("list-panes")
    let replies = try await [first, second]
    #expect(Set(replies.flatMap(\.text)) == ["ran list-windows", "ran list-panes"])
    for reply in replies {
        let sentAs = channel.written.firstIndex(of: String(reply.text[0].dropFirst(4)) + "\n")
        #expect(sentAs.map { $0 + 101 } == reply.number)
    }

    await #expect(throws: TmuxError.rejected("unknown command: bogus")) { try await client.command("bogus") }
    #expect(try await client.command("after-the-error").text == ["ran after-the-error"])

    // Lines that tmux would not answer are never sent.
    for line in ["", "  ", "# comment", "a\nb", "a\r"] {
        await #expect(throws: TmuxError.invalidCommand) { try await client.command(line) }
    }
    #expect(channel.written.count == 4)

    try await client.command(TmuxCommand.detach)
    #expect(await client.ended() == .exited(reason: nil))
    await #expect(throws: TmuxError.ended(.exited(reason: nil))) { try await client.command("list-windows") }
    #expect(await seen.events == [.sessionChanged(SessionID(0), name: "work"), .exit(reason: nil)])
    // The channel is closed once the client has ended, from a task of its own.
    for _ in 0..<100 where channel.closeCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(channel.closeCount >= 1)
}

@Test(.timeLimit(.minutes(1))) func aRefusedSessionFailsTheAttach() async {
    let channel = FakeChannel()
    let client = TmuxControlClient(channel: channel) { _ in }
    let attached = Task { try await client.attached() }
    channel.say("%begin 1 5 0\ncan't find session: work\n%error 1 5 0\n%exit\n")
    channel.end()
    await #expect(throws: TmuxError.rejected("can't find session: work")) { try await attached.value }
    #expect(await client.ended() == .exited(reason: nil))
}

@Test(.timeLimit(.minutes(1))) func waitingCommandsFailWhenTheClientEnds() async {
    // tmux never answers; then the server goes away.
    let channel = FakeChannel()
    let client = TmuxControlClient(channel: channel) { _ in }
    channel.say("%begin 1 5 0\n%end 1 5 0\n")
    let reply = Task { try await client.command("list-windows") }
    while channel.written.isEmpty { await Task.yield() }
    channel.say("%exit server exited\n")
    channel.end()
    await #expect(throws: TmuxError.ended(.exited(reason: "server exited"))) { try await reply.value }

    // The channel ends with no word from tmux, before the attach is answered.
    let silent = FakeChannel()
    let second = TmuxControlClient(channel: silent) { _ in }
    silent.end(SSHError(.connectionLost, "the connection was lost"))
    await #expect(throws: TmuxError.ended(.failed("the connection was lost"))) { try await second.attached() }

    // A write fails.
    let broken = FakeChannel()
    broken.failWrites = true
    let third = TmuxControlClient(channel: broken) { _ in }
    broken.say("%begin 1 5 0\n%end 1 5 0\n")
    await #expect(throws: TmuxError.ended(.failed("the connection was lost"))) { try await third.command("list-windows") }

    // Not tmux at all.
    let noise = FakeChannel()
    let fourth = TmuxControlClient(channel: noise) { _ in }
    for _ in 0...8 { noise.say(String(repeating: "x", count: 1 << 20)) }
    guard case .failed = await fourth.ended() else {
        Issue.record("the client went on reading")
        return
    }
}

@Test(.timeLimit(.minutes(1))) func aSilentTmuxEndsTheClient() async throws {
    // tmux answers one command and then says nothing more, as tmux 3.4 can.
    let channel = FakeChannel()
    channel.onWrite = { line, channel in
        if line == "first\n" { channel.say("%begin 1 101 1\n%end 1 101 1\n") }
    }
    let client = TmuxControlClient(channel: channel, answerTimeout: .milliseconds(300)) { _ in }
    channel.say("%begin 1 99 0\n%end 1 99 0\n")
    try await client.command("first")
    // No command waits: silence is not held against tmux.
    try await Task.sleep(for: .milliseconds(600))
    try await client.command("first")
    let clock = ContinuousClock()
    let started = clock.now
    await #expect(throws: TmuxError.ended(.unresponsive)) { try await client.command("second") }
    #expect(clock.now - started < .seconds(5))
    #expect(await client.ended() == .unresponsive)

    // A tmux that never gives its first answer.
    let mute = FakeChannel()
    let second = TmuxControlClient(channel: mute, answerTimeout: .milliseconds(300)) { _ in }
    await #expect(throws: TmuxError.ended(.unresponsive)) { try await second.attached() }

    // A handler that takes longer than the timeout is not tmux being silent.
    let slow = echoingChannel()
    let third = TmuxControlClient(channel: slow, answerTimeout: .milliseconds(300)) { event in
        if case .output = event { try? await Task.sleep(for: .milliseconds(900)) }
    }
    slow.say("%begin 1 99 0\n%end 1 99 0\n%output %0 slow\n")
    #expect(try await third.command("list-windows").text == ["ran list-windows"])
    await third.close()
}

@Test(.timeLimit(.minutes(1))) func theHandlerHoldsTheReaderBack() async throws {
    // While the handler has not returned, the next event is not delivered and a reply
    // behind it is not matched: output and replies keep tmux's order.
    let channel = echoingChannel()
    let gate = Gate()
    let seen = Seen()
    let client = TmuxControlClient(channel: channel) { event in
        await seen.add(event)
        if case .output = event { await gate.wait() }
    }
    channel.say("%begin 1 5 0\n%end 1 5 0\n%output %0 one\n%output %0 two\n")
    try await client.attached()
    async let reply = client.command("list-windows")
    try await Task.sleep(for: .milliseconds(100))
    #expect(await seen.events == [.output(PaneID(0), Array("one".utf8), age: nil)])
    await gate.open()
    #expect(try await reply.text == ["ran list-windows"])
    #expect(await seen.events.count == 2)
    await client.close()
    #expect(await client.ended() == .closed)
}

actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

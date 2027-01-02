import Core
import Foundation
import Testing
import TestSupport
@testable import SessionCore

private let size = TerminalSize(columns: 80, rows: 24)!
private func output(_ text: String) -> BackendEvent { .output(Data(text.utf8)) }

private func all(_ backend: PTYBackend) async -> [BackendEvent] {
    var events: [BackendEvent] = []
    for await event in backend.events { events.append(event) }
    return events
}

@Test(.timeLimit(.minutes(1))) func aShellsOutputIsPassedOnAndItsEndEndsTheBackend() async {
    let channel = FakeChannel()
    let backend = PTYBackend(channel: channel, size: size)
    await backend.start()
    channel.say("hello")
    channel.say(" world")
    channel.status = ExitStatus(code: 0, signal: nil)
    channel.end()
    #expect(await all(backend) == [.reset(size), output("hello"), output(" world"), .ended(.exited(nil))])
}

@Test(.timeLimit(.minutes(1))) func theEndSaysHowTheShellEnded() async {
    let failed = FakeChannel()
    failed.status = ExitStatus(code: 3, signal: nil)
    let first = PTYBackend(channel: failed, size: size)
    await first.start()
    failed.end()
    #expect(await all(first).last == .ended(.exited("status 3")))

    let killed = FakeChannel()
    killed.status = ExitStatus(code: nil, signal: "HUP")
    let second = PTYBackend(channel: killed, size: size)
    await second.start()
    killed.end()
    #expect(await all(second).last == .ended(.exited("signal HUP")))

    let lost = FakeChannel()
    let third = PTYBackend(channel: lost, size: size)
    await third.start()
    lost.end(SSHError(.connectionLost, "the connection was lost"))
    #expect(await all(third).last == .ended(.lost("the connection was lost")))

    // Closed by the user: not an end to report as the shell's.
    let open = FakeChannel()
    let fourth = PTYBackend(channel: open, size: size)
    await fourth.start()
    await fourth.close()
    #expect(await all(fourth).last == .ended(.closed))
    #expect(open.closeCount == 1)

    // A write that fails ends it.
    let broken = FakeChannel()
    let fifth = PTYBackend(channel: broken, size: size)
    await fifth.start()
    broken.failWrites = true
    await fifth.send(Data("x".utf8))
    #expect(await all(fifth).last == .ended(.lost("the connection was lost")))
}

@Test(.timeLimit(.minutes(1))) func typedBytesAndSizesGoToTheChannel() async {
    let channel = FakeChannel()
    let backend = PTYBackend(channel: channel, size: size)
    await backend.start()
    await backend.send(Data("ls\r".utf8))
    await backend.send(Data())
    #expect(channel.written == ["ls\r"])
    let wide = TerminalSize(columns: 120, rows: 30)!
    await backend.resize(size)
    await backend.resize(wide)
    await backend.resize(wide)
    #expect(channel.resizes == [wide])
    await backend.close()
}

@Test(.timeLimit(.minutes(1))) func pastedTextIsMarkedWhenTheProgramAskedForIt() async {
    let channel = FakeChannel()
    let backend = PTYBackend(channel: channel, size: size)
    await backend.start()
    var events = backend.events.makeAsyncIterator()
    #expect(await events.next() == .reset(size))

    // Line breaks go as the Return key sends them.
    await backend.paste("a\nb\r\nc")
    await backend.paste("")
    #expect(channel.written == ["a\rb\rc"])

    // The program turns bracketed paste on; the sequence comes in two pieces.
    channel.say("prompt \u{1B}[?20")
    channel.say("04h")
    _ = await events.next()
    _ = await events.next()
    await backend.paste("x\ny")
    #expect(channel.written.last == "\u{1B}[200~x\ry\u{1B}[201~")

    // Text that holds the end marker, also one that only forms when another is taken
    // out, cannot end the paste early.
    await backend.paste("rm \u{1B}[20\u{1B}[201~1~-rf\n")
    #expect(channel.written.last == "\u{1B}[200~rm -rf\r\u{1B}[201~")

    channel.say("\u{1B}[?2004l")
    _ = await events.next()
    await backend.paste("plain\n")
    #expect(channel.written.last == "plain\r")
    await backend.close()
}

@Test func findsTheLastPasteModeInOutput() {
    func mode(_ text: String) -> Bool? { PTYBackend.lastPasteMode(in: Array(text.utf8)) }
    #expect(mode("no mode here") == nil)
    #expect(mode("\u{1B}[?2004h") == true)
    #expect(mode("a\u{1B}[?2004hb\u{1B}[?2004lc") == false)
    #expect(mode("\u{1B}[?2004l\u{1B}[?2004h") == true)
    #expect(mode("\u{1B}[?2004") == nil)
    #expect(mode("\u{1B}[?25h") == nil)
}

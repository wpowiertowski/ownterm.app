import Core
import Foundation
import Testing
@testable import SessionCore

private let size = TerminalSize(columns: 80, rows: 24)!
private func output(_ text: String) -> BackendEvent { .output(Data(text.utf8)) }

private actor Flag {
    private(set) var isSet = false
    func set() { isSet = true }
}

@Test(.timeLimit(.minutes(1))) func eventsComeInOrderAndTheStreamEndsWithTheBackend() async {
    let queue = BackendEvents()
    await queue.put(.reset(size))
    await queue.put(output("one"))
    let stream = queue.stream
    Task {
        await queue.put(output("two"))
        await queue.put(.ended(.closed))
        // Nothing comes after the end.
        await queue.put(output("three"))
    }
    var events: [BackendEvent] = []
    for await event in stream { events.append(event) }
    #expect(events == [.reset(size), output("one"), output("two"), .ended(.closed)])
}

@Test(.timeLimit(.minutes(1))) func aResetDropsTheOutputThatWaits() async {
    // What the terminal has not drawn yet need not be drawn: the reset starts it over.
    let queue = BackendEvents()
    await queue.put(.reset(size))
    await queue.put(output("stale 1"))
    await queue.put(output("stale 2"))
    let wide = TerminalSize(columns: 120, rows: 30)!
    await queue.put(.reset(wide))
    await queue.put(output("fresh"))
    await queue.put(.ended(.exited(nil)))
    var events: [BackendEvent] = []
    for await event in queue.stream { events.append(event) }
    #expect(events == [.reset(wide), output("fresh"), .ended(.exited(nil))])
}

@Test(.timeLimit(.minutes(1))) func aFullQueueHoldsTheProducerUntilTheTerminalHasCaughtUp() async throws {
    let queue = BackendEvents(limit: 10)
    var events = queue.stream.makeAsyncIterator()
    await queue.put(output("12345678"))
    let second = Flag()
    let producer = Task {
        await queue.put(output("abcdefgh"))
        await second.set()
    }
    // 16 bytes wait and 10 may: the producer stands still.
    try await Task.sleep(for: .milliseconds(100))
    #expect(await second.isSet == false)
    // 8 bytes still wait, more than half the limit.
    #expect(await events.next() == output("12345678"))
    try await Task.sleep(for: .milliseconds(100))
    #expect(await second.isSet == false)
    #expect(await events.next() == output("abcdefgh"))
    await producer.value
    #expect(await second.isSet)
}

@Test(.timeLimit(.minutes(1))) func aHeldProducerGoesOnWhenTheQueueIsResetOrItsReaderGivesUp() async throws {
    let queue = BackendEvents(limit: 4)
    let held = Task { await queue.put(output("too much")) }
    try await Task.sleep(for: .milliseconds(50))
    await queue.put(.reset(size))
    await held.value

    let other = BackendEvents(limit: 4)
    let reader = Task {
        var events: [BackendEvent] = []
        for await event in other.stream { events.append(event) }
        return events
    }
    try await Task.sleep(for: .milliseconds(50))
    reader.cancel()
    #expect(await reader.value.isEmpty)
    // No one reads any more: the producer is not held, whatever it puts.
    await other.put(output("more than four bytes"))
    await other.put(output("and more"))
}

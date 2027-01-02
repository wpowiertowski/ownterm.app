import Core
import Foundation

/// The events of one backend, handed to the terminal one at a time.
///
/// It holds the producer back: once more than `limit` bytes of output wait for the
/// terminal, `put` does not return until the terminal has taken most of them. For a tmux
/// pane that stops the reading of tmux's stream, and tmux's flow control then pauses the
/// pane, so a program that writes faster than the terminal draws does not fill memory.
actor BackendEvents {
    private var waiting: [BackendEvent] = []
    private var waitingBytes = 0
    private var finished = false
    private var reader: CheckedContinuation<BackendEvent?, Never>?
    private var writers: [CheckedContinuation<Void, Never>] = []
    private let limit: Int

    init(limit: Int = 1 << 20) {
        self.limit = limit
    }

    /// The events as a stream that takes one event from the queue each time it is asked
    /// for the next. For one consumer.
    nonisolated var stream: AsyncStream<BackendEvent> {
        AsyncStream(unfolding: { await self.next() }, onCancel: { Task { await self.stopWaiting() } })
    }

    /// Adds an event. A `.reset` drops the output that waits: what follows it draws
    /// everything again. `.ended` is the last event.
    func put(_ event: BackendEvent) async {
        guard !finished else { return }
        switch event {
        case .reset:
            waiting.removeAll()
            waitingBytes = 0
            release()
        case .ended:
            finished = true
        case .output:
            break
        }
        if let reader {
            self.reader = nil
            reader.resume(returning: event)
        } else {
            waiting.append(event)
            if case .output(let bytes) = event { waitingBytes += bytes.count }
        }
        if finished {
            release()
        } else if waitingBytes > limit {
            await withCheckedContinuation { writers.append($0) }
        }
    }

    private func next() async -> BackendEvent? {
        if !waiting.isEmpty {
            let event = waiting.removeFirst()
            if case .output(let bytes) = event { waitingBytes -= bytes.count }
            if waitingBytes <= limit / 2 { release() }
            return event
        }
        if finished { return nil }
        return await withCheckedContinuation { reader = $0 }
    }

    /// The consumer gave up: its wait ends, and no producer waits for it any more.
    private func stopWaiting() {
        reader?.resume(returning: nil)
        reader = nil
        finished = true
        release()
    }

    private func release() {
        for writer in writers { writer.resume() }
        writers = []
    }
}

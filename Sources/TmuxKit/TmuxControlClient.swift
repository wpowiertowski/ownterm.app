import Core
import Foundation

/// How a control-mode client ended.
public enum TmuxEnd: Equatable, Sendable {
    /// tmux said `%exit`: after a detach with no reason, otherwise with one, such as
    /// "server exited" or "too far behind".
    case exited(reason: String?)
    /// The channel ended and tmux had not said `%exit`.
    case closed
    /// The channel failed, or what arrived was not the control-mode protocol.
    case failed(String)
    /// tmux sent nothing for the answer timeout while a command waited for its reply, or
    /// before its first answer. The channel is closed; attaching again gives a client
    /// that works.
    ///
    /// tmux 3.4 does this with flow control on (`TmuxCommand.pauseAfter`): when it pauses
    /// a pane while other notifications are queued behind that pane's output, it queues
    /// `%pause` too and then never writes to the client again. Seen in this project's
    /// tests, where other clients changed sessions on the same server during a flood.
    case unresponsive
}

public enum TmuxError: Error, Equatable, Sendable {
    /// tmux answered the command with an error. The text is tmux's.
    case rejected(String)
    /// The client ended before the command was answered.
    case ended(TmuxEnd)
    /// The line cannot be sent as one command: it is empty, holds a line break, or is a
    /// comment. tmux answers such a line with no reply, or treats an empty one as a
    /// request to detach, and later replies would then go to the wrong commands.
    case invalidCommand
}

/// A tmux client in control mode, on a channel that runs `tmux -CC` (see `TmuxLaunch`).
///
/// Commands are answered in the order they were sent, which is how replies find their
/// commands. Everything else tmux says goes to the handler, one event at a time and in
/// order: the client does not read on until the handler returns. A handler that is slow
/// to take a pane's output therefore slows the reading down, and tmux's own flow control
/// (`pause-after`) then pauses the pane instead of this client's memory filling up.
public actor TmuxControlClient {
    public typealias Handler = @Sendable (ControlModeEvent) async -> Void
    /// Takes the replies to one line of commands: see `send(_:parts:answer:)`.
    public typealias Answer = @Sendable ([Result<CommandReply, TmuxError>]) async -> Void
    private typealias Continuation = CheckedContinuation<Result<CommandReply, TmuxError>, Never>

    /// Who gets the next reply.
    private enum Waiter {
        /// A caller of `command`.
        case caller(Continuation)
        /// One part of a line sent with `send`: the replies so far, how many parts the
        /// line has, and where they go.
        case part(Collected, of: Int, Answer)
    }

    /// The replies to one line, gathered as they arrive.
    private final class Collected {
        var replies: [Result<CommandReply, TmuxError>] = []
    }

    /// What the reader does with an event after the client has seen it.
    private enum Delivery {
        case nothing
        case handler
        case answer(Answer, [Result<CommandReply, TmuxError>])
    }

    private let channel: any SSHChannel
    private let outbox: AsyncStream<Data>.Continuation

    /// Commands sent and not yet answered, oldest first, and when each was sent.
    private var waiting: [Waiter] = []
    private var waitingSince: [ContinuousClock.Instant] = []
    /// Since when the reader has been waiting for bytes; `nil` while it has some to work
    /// through. Only silence counts against tmux, not a handler that takes its time.
    private var quietSince: ContinuousClock.Instant? = ContinuousClock.now
    private let started = ContinuousClock.now
    private let answerTimeout: Duration
    /// The reply to the command that started the client.
    private var launch: Result<CommandReply, TmuxError>?
    private var launchWaiters: [Continuation] = []
    private var exitReason: String??
    private var end: TmuxEnd?
    private var endWaiters: [CheckedContinuation<TmuxEnd, Never>] = []

    /// Starts reading. `channel` must run tmux in control mode, opened with
    /// `TmuxLaunch.request`. A client whose tmux says nothing for `answerTimeout` while
    /// it owes an answer ends as `.unresponsive`.
    public init(channel: any SSHChannel, answerTimeout: Duration = .seconds(15), handler: @escaping Handler) {
        self.channel = channel
        self.answerTimeout = answerTimeout
        let (lines, outbox) = AsyncStream<Data>.makeStream()
        self.outbox = outbox
        // One task writes, so commands reach tmux in the order they were queued in.
        Task {
            for await line in lines {
                do throws(SSHError) {
                    try await channel.write(line)
                } catch {
                    await self.finish(.failed(error.message))
                    return
                }
            }
        }
        // Looks for a tmux that has stopped answering.
        let interval = min(answerTimeout / 4, .seconds(1))
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: interval)
                guard let self, await !self.checkAnswers() else { return }
            }
        }
        Task {
            var parser = ControlModeParser()
            var pieces = channel.output.makeAsyncIterator()
            do {
                while let piece = try await pieces.next() {
                    await self.reading(true)
                    for event in try parser.consume(piece) {
                        switch await self.take(event) {
                        case .nothing: break
                        case .handler: await handler(event)
                        case .answer(let answer, let replies): await answer(replies)
                        }
                    }
                    await self.reading(false)
                }
                await self.finish(nil)
            } catch let failure as ControlModeParser.Failure {
                await self.finish(.failed("not the tmux control protocol: \(failure)"))
            } catch {
                await self.finish(.failed((error as? SSHError)?.message ?? "\(error)"))
            }
        }
    }

    /// Ends the client if tmux has been silent for too long while it owes an answer.
    /// Returns whether the client has ended.
    private func checkAnswers() -> Bool {
        guard end == nil else { return true }
        guard let quietSince, let owedSince = launch == nil ? started : waitingSince.first else { return false }
        if ContinuousClock.now - max(quietSince, owedSince) > answerTimeout { finish(.unresponsive) }
        return end != nil
    }

    private func reading(_ busy: Bool) {
        quietSince = busy ? nil : ContinuousClock.now
    }

    /// Waits for tmux's answer to the command that started it. Throws `.rejected` with
    /// tmux's message when the session could not be attached or created, such as
    /// "can't find session: name" or "duplicate session: name".
    public func attached() async throws(TmuxError) {
        if launch == nil, end == nil {
            _ = await withCheckedContinuation { launchWaiters.append($0) }
        }
        switch launch ?? .failure(.ended(end ?? .closed)) {
        case .success: return
        case .failure(let error): throw error
        }
    }

    /// Sends one command and returns its reply. `line` is one tmux command with its
    /// arguments quoted for tmux, as `TmuxCommand` builds them. It must be a single
    /// command: tmux answers each command of a `;` list separately.
    ///
    /// Nothing is sent before tmux has answered the command that started it: until then
    /// the terminal still echoes, and the shell may still be the one reading.
    @discardableResult
    public func command(_ line: String) async throws(TmuxError) -> CommandReply {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard !trimmed.isEmpty, trimmed.first != "#", !line.utf8.contains(where: { $0 == 0x0A || $0 == 0x0D }) else {
            throw .invalidCommand
        }
        try await attached()
        if let end { throw .ended(end) }
        let result = await withCheckedContinuation { (waiter: Continuation) in
            waiting.append(.caller(waiter))
            waitingSince.append(ContinuousClock.now)
            outbox.yield(Data((line + "\n").utf8))
        }
        switch result {
        case .success(let reply): return reply
        case .failure(let error): throw error
        }
    }

    /// Sends one line of `parts` commands separated by ` ; ` and gives their replies to
    /// `answer` in the reader's order: after the handler has seen every event that tmux
    /// sent before the replies, and before it sees any that tmux sent after them. That
    /// is what a snapshot of a pane needs, to know which output it already holds.
    ///
    /// tmux runs the commands of one line with nothing in between, and drops the rest of
    /// the line after a command that fails. So `answer` gets one reply for each part, or
    /// fewer with a failure last. If the client ends first it gets what had arrived and
    /// `.ended` last.
    ///
    /// `answer` runs on the reader, like the handler: it must not wait for a reply.
    public func send(_ line: String, parts: Int = 1, answer: @escaping Answer) async {
        guard parts > 0, !line.utf8.contains(where: { $0 == 0x0A || $0 == 0x0D }) else {
            await answer([.failure(.invalidCommand)])
            return
        }
        do {
            try await attached()
        } catch {
            await answer([.failure(error)])
            return
        }
        if let end {
            await answer([.failure(.ended(end))])
            return
        }
        let collected = Collected()
        for _ in 0..<parts {
            waiting.append(.part(collected, of: parts, answer))
            waitingSince.append(ContinuousClock.now)
        }
        outbox.yield(Data((line + "\n").utf8))
    }

    /// Returns when the client has ended, and how.
    public func ended() async -> TmuxEnd {
        if let end { return end }
        return await withCheckedContinuation { endWaiters.append($0) }
    }

    /// Ends the client by closing its channel, which hangs up tmux's terminal. The tmux
    /// session keeps running.
    public func close() async {
        await channel.close()
        finish(.closed)
    }

    /// Takes an event from the reader and says what the reader does with it next.
    private func take(_ event: ControlModeEvent) -> Delivery {
        switch event {
        case .reply(let reply):
            let result: Result<CommandReply, TmuxError> = reply.isError
                ? .failure(.rejected(reply.text.joined(separator: "\n")))
                : .success(reply)
            if reply.fromClient {
                guard !waiting.isEmpty else { return .nothing }
                waitingSince.removeFirst()
                switch waiting.removeFirst() {
                case .caller(let continuation):
                    continuation.resume(returning: result)
                case .part(let collected, let parts, let answer):
                    collected.replies.append(result)
                    if reply.isError {
                        // tmux has dropped the rest of the line: nothing answers them.
                        while case .part(let next, _, _)? = waiting.first, next === collected {
                            waiting.removeFirst()
                            waitingSince.removeFirst()
                        }
                        return .answer(answer, collected.replies)
                    }
                    if collected.replies.count == parts { return .answer(answer, collected.replies) }
                }
            } else if launch == nil {
                launch = result
                for waiter in launchWaiters { waiter.resume(returning: result) }
                launchWaiters = []
            }
            return .nothing
        case .exit(let reason):
            exitReason = .some(reason)
            return .handler
        default:
            return .handler
        }
    }

    /// Ends the client once. `nil` means that the channel's output ended by itself.
    private func finish(_ cause: TmuxEnd?) {
        guard end == nil else { return }
        let end: TmuxEnd = if let exitReason { .exited(reason: exitReason) } else { cause ?? .closed }
        self.end = end
        outbox.finish()
        for waiter in launchWaiters { waiter.resume(returning: .failure(.ended(end))) }
        var unanswered: [(Collected, Answer)] = []
        for waiter in waiting {
            switch waiter {
            case .caller(let continuation):
                continuation.resume(returning: .failure(.ended(end)))
            case .part(let collected, _, let answer):
                if !unanswered.contains(where: { $0.0 === collected }) { unanswered.append((collected, answer)) }
            }
        }
        launchWaiters = []
        waiting = []
        waitingSince = []
        // The reader has stopped, so these cannot overtake anything. Who waits for the
        // end hears of it after the lines have their answers.
        let answers = unanswered.map { ($0.1, $0.0.replies + [.failure(.ended(end))]) }
        let waiters = endWaiters
        endWaiters = []
        if answers.isEmpty {
            for waiter in waiters { waiter.resume(returning: end) }
        } else {
            Task {
                for (answer, replies) in answers { await answer(replies) }
                for waiter in waiters { waiter.resume(returning: end) }
            }
        }
        Task { [channel] in await channel.close() }
    }
}

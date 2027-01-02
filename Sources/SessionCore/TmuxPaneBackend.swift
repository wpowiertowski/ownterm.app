import Core
import Foundation
import TmuxKit

/// A terminal's connection to a tmux session in control mode. It shows one pane: the
/// active pane of the session's current window, and follows when that changes.
///
/// The terminal is brought up to date by a snapshot (`TmuxCommand.snapshot`,
/// `PaneRestore`): when the client attaches, when the shown pane or its size changes, and
/// after tmux has paused the pane. After a snapshot the pane's output is passed on as it
/// comes. tmux puts its replies and the panes' output on one stream, and the client hands
/// both over in that order, so the backend knows for every piece of output whether the
/// snapshot already holds it.
public actor TmuxPaneBackend: TerminalBackend {
    public nonisolated let events: AsyncStream<BackendEvent>
    private let queue: BackendEvents

    private let channel: any SSHChannel
    private let historyLines: Int
    private let pauseAfter: Int?
    private let answerTimeout: Duration
    private var client: TmuxControlClient?
    private var size: TerminalSize

    /// The pane on screen, once tmux has said which it is.
    public private(set) var pane: PaneID?
    /// Counts snapshots asked for. A reply to an older one is dropped: a newer one is
    /// on its way.
    private var snapshots = 0
    /// True from a snapshot's request to its reply. Output that arrives meanwhile was
    /// written before the snapshot and is in it.
    private var waitingForSnapshot = false
    /// A snapshot has been applied, so the terminal shows the pane.
    private var showing = false
    /// Snapshots in a row that could not be read.
    private var failedSnapshots = 0
    private var closing = false

    /// `channel` runs tmux in control mode (`TmuxLaunch`). `historyLines` is how much
    /// scrollback a snapshot brings. With `pauseAfter`, tmux pauses the pane when the
    /// terminal is that many seconds behind, and the backend takes a new snapshot.
    public init(channel: any SSHChannel, size: TerminalSize, historyLines: Int = 2000, pauseAfter: Int? = 2,
                answerTimeout: Duration = .seconds(15)) {
        self.channel = channel
        self.size = size
        self.historyLines = historyLines
        self.pauseAfter = pauseAfter
        self.answerTimeout = answerTimeout
        queue = BackendEvents()
        events = queue.stream
    }

    /// Waits for tmux's answer to the command that started it, then sets the size and
    /// asks for the first snapshot. Throws tmux's refusal, such as "can't find session".
    public func start() async throws(TmuxError) {
        let client = TmuxControlClient(channel: channel, answerTimeout: answerTimeout) { [weak self] event in
            await self?.take(event)
        }
        self.client = client
        do {
            try await client.attached()
        } catch {
            await queue.put(.ended(.lost("\(error)")))
            throw error
        }
        Task { [weak self] in
            let end = await client.ended()
            await self?.ended(end)
        }
        await client.send(TmuxCommand.resize(size)) { _ in }
        if let pauseAfter {
            await client.send(TmuxCommand.pauseAfter(seconds: pauseAfter)) { _ in }
        }
        await findPane()
    }

    // MARK: - From tmux, in the order tmux sent it

    private func take(_ event: ControlModeEvent) async {
        switch event {
        case .output(let source, let bytes, _):
            guard source == pane, showing, !waitingForSnapshot else { return }
            await queue.put(.output(Data(bytes)))
        case .paused(let source):
            guard source == pane else { return }
            // tmux drops what the pane writes until it is resumed, so the snapshot comes
            // after the resume.
            await client?.send(TmuxCommand.resume(source)) { _ in }
            await snapshot()
        case .layoutChanged:
            // A snapshot that is on its way was taken after this change: tmux sent the
            // notification first.
            if !waitingForSnapshot { await snapshot() }
        case .windowPaneChanged, .sessionWindowChanged, .windowClosed:
            await findPane()
        default:
            break
        }
    }

    /// Asks tmux which pane the client shows, and takes a snapshot if it is a new one.
    private func findPane() async {
        await client?.send(TmuxCommand.currentPane) { [weak self] replies in
            await self?.foundPane(replies)
        }
    }

    private func foundPane(_ replies: [Result<CommandReply, TmuxError>]) async {
        guard case .success(let reply)? = replies.first, let line = reply.text.first,
              line.first == "%", let number = Int(line.dropFirst())
        else { return }
        let found = PaneID(number)
        guard found != pane else { return }
        pane = found
        await snapshot()
    }

    private func snapshot() async {
        guard let pane, let client else { return }
        snapshots += 1
        let number = snapshots
        waitingForSnapshot = true
        await client.send(TmuxCommand.snapshot(of: pane, history: historyLines), parts: TmuxCommand.snapshotParts) { [weak self] replies in
            await self?.apply(replies, number: number)
        }
    }

    private func apply(_ replies: [Result<CommandReply, TmuxError>], number: Int) async {
        guard number == snapshots else { return }
        waitingForSnapshot = false
        let read = replies.compactMap { try? $0.get() }
        guard read.count == replies.count, let snapshot = PaneSnapshot(replies: read) else {
            // The pane is gone, as when its program ended. tmux says which one is
            // current now; if the session ended with it, the client ends.
            pane = nil
            showing = false
            failedSnapshots += 1
            if failedSnapshots < 3 {
                await findPane()
            } else {
                // Not a pane that went away: this tmux answers in a form that cannot be
                // read. Asking again would go on for ever.
                await queue.put(.ended(.lost("tmux's description of the pane could not be read")))
                await client?.close()
            }
            return
        }
        failedSnapshots = 0
        showing = true
        await queue.put(.reset(snapshot.state.size))
        await queue.put(.output(Data(PaneRestore.output(for: snapshot))))
    }

    private func ended(_ end: TmuxEnd) async {
        let reason: BackendEnd = switch end {
        case .exited(let reason): closing ? .closed : .exited(reason)
        case .closed: closing ? .closed : .lost("the connection to tmux ended")
        case .failed(let message): closing ? .closed : .lost(message)
        case .unresponsive: .lost("tmux stopped answering")
        }
        await queue.put(.ended(reason))
    }

    // MARK: - From the terminal

    public func send(_ bytes: Data) async {
        guard let pane, let client, !bytes.isEmpty else { return }
        for command in TmuxCommand.sendKeys(bytes, to: pane) {
            await client.send(command) { _ in }
        }
    }

    public func paste(_ text: String) async {
        guard let pane, let client else { return }
        for command in TmuxCommand.paste(text, into: pane) {
            await client.send(command) { _ in }
        }
    }

    /// Tells tmux the terminal's size. If the pane's size changes with it, tmux says so
    /// and a snapshot follows.
    public func resize(_ size: TerminalSize) async {
        guard size != self.size else { return }
        self.size = size
        await client?.send(TmuxCommand.resize(size)) { _ in }
    }

    /// Detaches from the session, which keeps running, and closes the channel.
    public func close() async {
        guard let client, !closing else { return }
        closing = true
        await client.send(TmuxCommand.detach) { _ in }
        // tmux answers a detach with `%exit` and ends; if it does not, hang up.
        let waiting = Task { _ = await client.ended() }
        let limit = Task {
            try? await Task.sleep(for: .seconds(2))
            await client.close()
        }
        await waiting.value
        limit.cancel()
    }
}

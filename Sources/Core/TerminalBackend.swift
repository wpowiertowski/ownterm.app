import Foundation

/// What a terminal is connected to: a tmux pane in control mode, plain tmux, or a login
/// shell. The terminal does not know which.
///
/// The terminal applies the events in order. A backend that can rebuild its contents,
/// as tmux can after a reconnect, a pause or a change of size, sends `.reset` and then
/// output that draws everything again.
public protocol TerminalBackend: Sendable {
    /// Ends after `.ended`. Read by one consumer.
    var events: AsyncStream<BackendEvent> { get }
    /// Bytes for the program: keys as the terminal encodes them, and its replies.
    func send(_ bytes: Data) async
    /// Text from the pasteboard. The backend marks it as pasted if the program asked for
    /// that (bracketed paste).
    func paste(_ text: String) async
    /// The terminal's size in cells has changed.
    func resize(_ size: TerminalSize) async
    /// Leaves the program running where the backend can (tmux) and ends the backend.
    func close() async
}

public enum BackendEvent: Equatable, Sendable {
    /// Forget everything: screen, scrollback, modes and title. The contents that follow
    /// are laid out for this size, which can differ from the size last asked for, since
    /// another client of the same tmux session may be smaller.
    case reset(TerminalSize)
    /// Output to interpret.
    case output(Data)
    /// Nothing follows.
    case ended(BackendEnd)
}

public enum BackendEnd: Equatable, Sendable {
    /// The program or the tmux session ended, or the client was detached. The text is
    /// tmux's reason, if it gave one.
    case exited(String?)
    /// The backend was closed by the app.
    case closed
    /// The connection was lost or the backend stopped answering. Attaching again may
    /// work.
    case lost(String)
}

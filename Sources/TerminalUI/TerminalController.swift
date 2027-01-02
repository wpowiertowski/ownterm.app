#if os(iOS)
import Core
import Foundation
import Observation
import SwiftTerm
import UIKit

/// Connects a terminal view to a backend: the backend's events go to the view, and what
/// is typed, pasted and the view's size go to the backend, each in order.
///
/// The backend is made once the view knows its size, so a tmux session is attached at
/// the size it will be shown at and is read only once.
@MainActor
@Observable
public final class TerminalController {
    public enum State: Equatable, Sendable {
        /// The view has not been laid out yet.
        case waiting
        case connecting
        case running
        case ended(BackendEnd)
        /// The backend could not be made. The text is for the user.
        case failed(String)
    }

    /// Makes the backend for a terminal of the given size, started.
    public typealias Connect = @MainActor (TerminalSize) async throws -> any TerminalBackend

    public private(set) var state = State.waiting
    /// The title the program set, or the pane's title.
    public private(set) var title = ""
    /// The size of the program's terminal, once the backend has said it.
    public private(set) var size: TerminalSize?
    /// Counts what programs put on the clipboard, so that the screen can say so.
    public private(set) var copies = 0

    public let theme: TerminalTheme
    public let fontSize: CGFloat

    private enum Input {
        case bytes(Data)
        case paste(String)
        case size(TerminalSize)
        case close
    }

    @ObservationIgnored private let connect: Connect
    @ObservationIgnored private let inputs: AsyncStream<Input>
    @ObservationIgnored private let input: AsyncStream<Input>.Continuation
    @ObservationIgnored private var backend: (any TerminalBackend)?
    @ObservationIgnored private(set) weak var view: TerminalView?
    @ObservationIgnored let bridge = ViewBridge()

    /// The size the view's frame gives, and the size the engine has. They differ while
    /// the engine follows a pane that tmux keeps at another size.
    @ObservationIgnored private var viewSize: TerminalSize?
    @ObservationIgnored private var engineSize: TerminalSize?
    var engineRows: Int? { engineSize?.rows }
    /// The last size the backend has been told.
    @ObservationIgnored private var delivered: TerminalSize?
    /// The pane's size while the engine is held at it and not at the frame's.
    @ObservationIgnored private var followed: TerminalSize?
    @ObservationIgnored private var followingPane = false
    @ObservationIgnored private var closing = false
    @ObservationIgnored private var start: Task<Void, Never>?

    public init(theme: TerminalTheme = .default, fontSize: CGFloat = 12, connect: @escaping Connect) {
        self.theme = theme
        self.fontSize = fontSize
        self.connect = connect
        (inputs, input) = AsyncStream<Input>.makeStream()
        bridge.controller = self
    }

    // MARK: - From the screen

    /// Sends bytes as if they were typed, for a key bar.
    public func send(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        input.yield(.bytes(bytes))
    }

    /// Pastes text. The backend marks it as pasted if the program asked for that.
    public func paste(_ text: String) {
        guard !text.isEmpty else { return }
        input.yield(.paste(text))
    }

    /// Ends the terminal: detaches from a tmux session, which keeps running, or ends a
    /// shell. The state becomes `.ended(.closed)`.
    public func close() {
        guard !closing else { return }
        closing = true
        switch state {
        case .waiting, .failed:
            start?.cancel()
            state = .ended(.closed)
        case .connecting, .running:
            // While connecting, the backend is closed as soon as it is there.
            input.yield(.close)
        case .ended:
            break
        }
    }

    // MARK: - From the view

    func attach(_ view: TerminalView) {
        self.view = view
    }

    /// The view's engine has a new size, from the view's frame or because the controller
    /// set it.
    func sized(columns: Int, rows: Int) {
        guard let size = TerminalSize(columns: columns, rows: rows) else { return }
        engineSize = size
        guard !followingPane else { return }
        if size == viewSize, let followed {
            // A layout pass put the engine back to the frame's size. tmux still holds
            // the pane at its own.
            follow(followed)
            return
        }
        viewSize = size
        followed = nil
        switch state {
        case .waiting:
            // The first layout passes can give sizes that do not last. Connect with the
            // one that stands a moment later.
            guard start == nil else { return }
            start = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                await self?.run()
            }
        case .connecting, .running:
            input.yield(.size(size))
        case .ended, .failed:
            break
        }
    }

    func typed(_ bytes: ArraySlice<UInt8>) {
        input.yield(.bytes(Data(bytes)))
    }

    func titled(_ title: String) {
        self.title = title
    }

    func copied(_ content: Data) {
        // A megabyte is more than anyone copies by hand, and a program gets no way to
        // fill the clipboard without bound.
        guard content.count <= 1 << 20, let text = String(data: content, encoding: .utf8) else { return }
        UIPasteboard.general.string = text
        copies += 1
    }

    // MARK: - The backend

    private func run() async {
        guard state == .waiting, let size = viewSize else { return }
        state = .connecting
        let backend: any TerminalBackend
        do {
            backend = try await connect(size)
        } catch {
            state = closing ? .ended(.closed) : .failed(Self.describe(error))
            return
        }
        self.backend = backend
        delivered = size
        state = .running
        // The first event is applied before anything is sent, so that a first size
        // which has changed meanwhile is compared with what the backend started with.
        var events = backend.events.makeAsyncIterator()
        if let first = await events.next() { apply(first) }
        Task { [weak self, inputs] in
            for await input in inputs {
                switch input {
                case .bytes(let bytes): await backend.send(bytes)
                case .paste(let text): await backend.paste(text)
                case .size(let size):
                    await backend.resize(size)
                    self?.delivered = size
                case .close:
                    await backend.close()
                    return
                }
            }
        }
        while let event = await events.next() { apply(event) }
        if case .running = state { state = .ended(.closed) }
        input.finish()
    }

    private func apply(_ event: BackendEvent) {
        switch event {
        case .reset(let size):
            self.size = size
            if size != engineSize {
                // The engine is at the frame's size and the backend has not been told
                // that size yet: it will be, and a tmux pane is then read again.
                let newerSizeIsOnItsWay = size == delivered && engineSize == viewSize && viewSize != delivered
                // Otherwise tmux keeps the pane at a size that was not asked for, as
                // when a smaller terminal is attached to the session too. The engine
                // takes it, or nothing the pane draws would be in its place.
                if !newerSizeIsOnItsWay { follow(size) }
            } else if size == viewSize {
                followed = nil
            }
            view?.feed(byteArray: Self.fullReset[...])
        case .output(let bytes):
            view?.feed(byteArray: [UInt8](bytes)[...])
        case .ended(let end):
            state = .ended(closing ? .closed : end)
        }
    }

    private func follow(_ size: TerminalSize) {
        guard let view else { return }
        followingPane = true
        view.resize(cols: size.columns, rows: size.rows)
        followingPane = false
        engineSize = size
        followed = size == viewSize ? nil : size
    }

    /// `ESC c`: the engine starts over, with an empty screen and no scrollback.
    private static let fullReset: [UInt8] = [0x1B, 0x63]

    private static func describe(_ error: any Error) -> String {
        if let error = error as? SSHError { return error.message }
        return (error as? any LocalizedError)?.errorDescription ?? "\(error)"
    }
}

/// The view's delegate. An object of its own, so that the delegate's methods are not
/// part of the controller's interface.
@MainActor
final class ViewBridge: TerminalViewDelegate {
    weak var controller: TerminalController?

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        controller?.sized(columns: newCols, rows: newRows)
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        controller?.typed(data)
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        controller?.titled(title)
    }

    func clipboardCopy(source: TerminalView, content: Data) {
        controller?.copied(content)
    }

    /// A program on the server never reads the device's clipboard.
    func clipboardRead(source: TerminalView) -> Data? { nil }

    func bell(source: TerminalView) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
#endif

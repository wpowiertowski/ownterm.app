import Core
import Foundation

/// A terminal's connection to a program on a channel with a terminal of its own: a login
/// shell, or tmux without control mode. The channel's output goes to the terminal as it
/// is, and nothing can be rebuilt after a reconnect.
public actor PTYBackend: TerminalBackend {
    public nonisolated let events: AsyncStream<BackendEvent>
    private let queue: BackendEvents
    private let channel: any SSHChannel
    private var size: TerminalSize
    private var started = false
    private var closing = false
    /// Whether the program asked for pasted text to be marked (mode 2004), read from
    /// its output.
    private var bracketedPaste = false
    /// The end of the output seen so far, for a mode sequence split between two pieces.
    private var tail: [UInt8] = []

    /// `channel` was opened with a terminal of `size`.
    public init(channel: any SSHChannel, size: TerminalSize) {
        self.channel = channel
        self.size = size
        queue = BackendEvents()
        events = queue.stream
    }

    public func start() async {
        guard !started else { return }
        started = true
        await queue.put(.reset(size))
        Task { [weak self, channel] in
            do {
                for try await piece in channel.output {
                    await self?.take(piece)
                }
                let status = await channel.exitStatus(timeout: .seconds(2))
                await self?.ended(.exited(status.flatMap { status in
                    status.succeeded ? nil : status.signal.map { "signal \($0)" } ?? status.code.map { "status \($0)" }
                }))
            } catch {
                await self?.ended(.lost((error as? SSHError)?.message ?? "\(error)"))
            }
        }
    }

    private func take(_ piece: Data) async {
        let bytes = tail + piece
        if let mode = Self.lastPasteMode(in: bytes) { bracketedPaste = mode }
        tail = Array(bytes.suffix(Self.pasteOn.count - 1))
        await queue.put(.output(piece))
    }

    private func ended(_ end: BackendEnd) async {
        await queue.put(.ended(closing ? .closed : end))
    }

    private static let pasteEnd = "\u{1B}[201~"
    private static let pasteOn = Array("\u{1B}[?2004h".utf8)
    private static let pasteOff = Array("\u{1B}[?2004l".utf8)

    /// The paste mode that the last mode sequence in `bytes` sets, if there is one.
    static func lastPasteMode(in bytes: [UInt8]) -> Bool? {
        var mode: Bool?
        var index = 0
        while index + pasteOn.count <= bytes.count {
            if bytes[index] == 0x1B {
                let candidate = bytes[index..<(index + pasteOn.count)]
                if candidate.elementsEqual(pasteOn) { mode = true } else if candidate.elementsEqual(pasteOff) { mode = false }
            }
            index += 1
        }
        return mode
    }

    public func send(_ bytes: Data) async {
        guard !bytes.isEmpty else { return }
        do {
            try await channel.write(bytes)
        } catch {
            await ended(.lost(error.message))
        }
    }

    /// Line breaks become carriage returns, as a terminal sends them, and the text is
    /// marked as pasted if the program asked for that. A marker inside the text is
    /// removed, so that the text cannot end the paste early.
    public func paste(_ text: String) async {
        guard !text.isEmpty else { return }
        var content = text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        if bracketedPaste {
            // Again until none is left: taking one out can join the pieces of another.
            while content.contains(Self.pasteEnd) {
                content = content.replacingOccurrences(of: Self.pasteEnd, with: "")
            }
            content = "\u{1B}[200~" + content + Self.pasteEnd
        }
        await send(Data(content.utf8))
    }

    public func resize(_ size: TerminalSize) async {
        guard size != self.size else { return }
        self.size = size
        try? await channel.resize(size)
    }

    public func close() async {
        closing = true
        await channel.close()
    }
}

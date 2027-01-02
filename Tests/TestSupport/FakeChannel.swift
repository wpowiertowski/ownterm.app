import Core
import Foundation

/// A channel that plays the program at the far end: the test decides what it says and
/// sees what was written to it.
public final class FakeChannel: SSHChannel, @unchecked Sendable {
    public let output: AsyncThrowingStream<Data, any Error>
    public let errorOutput = AsyncThrowingStream<Data, any Error> { $0.finish() }
    private let feed: AsyncThrowingStream<Data, any Error>.Continuation
    private let lock = NSLock()
    private var lines: [String] = []
    private var sizes: [TerminalSize] = []
    private var closes = 0
    /// Called with each piece that is written.
    public var onWrite: (@Sendable (String, FakeChannel) -> Void)?
    public var failWrites = false
    /// How the program is said to have ended.
    public var status: Core.ExitStatus?

    public init() {
        (output, feed) = AsyncThrowingStream<Data, any Error>.makeStream()
    }

    public var written: [String] { lock.withLock { lines } }
    public var resizes: [TerminalSize] { lock.withLock { sizes } }
    public var closeCount: Int { lock.withLock { closes } }

    public func say(_ text: String) { feed.yield(Data(text.utf8)) }
    public func end(_ error: (any Error)? = nil) { feed.finish(throwing: error) }

    public func write(_ data: Data) async throws(SSHError) {
        if failWrites { throw SSHError(.connectionLost, "the connection was lost") }
        let line = String(decoding: data, as: UTF8.self)
        lock.withLock { lines.append(line) }
        onWrite?(line, self)
    }

    public func closeInput() async throws(SSHError) {}
    public func resize(_ size: TerminalSize) async throws(SSHError) { lock.withLock { sizes.append(size) } }
    public func exitStatus(timeout: Duration) async -> Core.ExitStatus? { status }
    public func close() async {
        lock.withLock { closes += 1 }
        feed.finish()
    }
}

import Foundation
import Testing
@testable import BridgeKit

// These run against the linked Go bridge. None starts a tailnet node: that needs a
// Tailscale account and is covered on a device (docs/SPIKES.md).

@Test func stoppedNodeReportsStopped() async {
    let status = await TailnetSpike.status()
    #expect(status == .stopped)
    #expect(!status.isRunning && !status.needsLogin)
}

@Test func nodeCommandsFailWhileStopped() async {
    await #expect(throws: BridgeError(message: "tailnet node is not started")) { try await TailnetSpike.rebind() }
    await #expect(throws: BridgeError(message: "tailnet node is not started")) { try await TailnetSpike.login() }
    await #expect(throws: BridgeError(message: "tailnet node is not started")) {
        _ = try await TailnetSpike.networkChanged(interface: "en0")
    }
    // Stopping a stopped node is not an error.
    await #expect(throws: Never.self) { try await TailnetSpike.stop() }
}

@Test func dialThroughStoppedNodeFails() async {
    let result = await TailnetSpike.sshBanner(address: "host", viaTailnet: true, timeout: .seconds(2))
    #expect(!result.succeeded)
    #expect(result.error == "tailnet node is not started")
}

@Test func bannerFromClosedPortFails() async {
    // Port 1 on loopback: nothing listens there.
    let result = await TailnetSpike.sshBanner(address: "127.0.0.1:1", viaTailnet: false, timeout: .seconds(5))
    #expect(result.banner == nil)
    #expect(result.error?.isEmpty == false)
}

@Test(.enabled(if: TestServers.shouldRun, "test servers are not running: run Tests/Servers/up.sh"))
func bannerFromTestServers() async throws {
    let servers = try TestServers.load()
    for name in ["OWNTERM_TEST_SSH_TMUX", "OWNTERM_TEST_SSH_NO_TMUX"] {
        let address = try #require(servers[name], "\(name) is not in .env.test")
        let result = await TailnetSpike.sshBanner(address: address, viaTailnet: false)
        #expect(result.banner?.hasPrefix("SSH-2.0-OpenSSH") == true, "\(name) at \(address): \(result)")
    }
}

@Test func decodesStatusFromTheBridge() throws {
    let json = """
    {"started":true,"state":"Running","tailnet":"example.org","selfName":"ownterm-iphone",
     "ips":["100.64.0.7","fd7a:115c:a1e0::7"],"keyExpiry":"2027-06-30T12:00:00.123456789Z",
     "peers":[{"name":"alpha","dnsName":"alpha.tail1234.ts.net","os":"linux","online":true},
              {"name":"beta","dnsName":"beta.tail1234.ts.net","online":false}]}
    """
    let status = try TailnetSpike.parse(TailnetStatus.self, Data(json.utf8)).get()
    #expect(status.isRunning)
    #expect(status.authURL == nil)
    #expect(status.ips.count == 2)
    #expect(status.peers.map(\.name) == ["alpha", "beta"])
    #expect(status.peers[1].os == nil)
    let expiry = try #require(status.keyExpiry)
    #expect(abs(expiry.timeIntervalSince1970 - 1_814_356_800.123) < 0.001)
}

@Test func decodesSignInAddressAndWholeSecondDates() throws {
    let json = #"{"started":true,"state":"NeedsLogin","authURL":"https://login.tailscale.com/a/abc123","keyExpiry":"2027-06-30T12:00:00Z"}"#
    let status = try TailnetSpike.parse(TailnetStatus.self, Data(json.utf8)).get()
    #expect(status.needsLogin)
    #expect(status.authURL?.host() == "login.tailscale.com")
    #expect(status.keyExpiry?.timeIntervalSince1970 == 1_814_356_800)
    #expect(status.peers.isEmpty && status.health.isEmpty)
}

@Test func unreadableReplyIsAnError() {
    let result = TailnetSpike.parse(TailnetStatus.self, Data("not json".utf8))
    #expect(throws: BridgeError.self) { try result.get() }
}

/// Addresses of the containerised SSH servers, as Tests/Servers/up.sh wrote them.
enum TestServers {
    struct NotRunning: Error, CustomStringConvertible {
        let description = "test servers are required but Tests/Servers/.env.test is missing: run Tests/Servers/up.sh"
    }

    private static let file = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Servers/.env.test")

    /// Tests that need the servers are skipped when they are not running, unless
    /// OWNTERM_REQUIRE_TEST_SERVERS is set, as it is in CI: there a skip would hide a
    /// missing server, so the test runs and fails in `load()`.
    static var shouldRun: Bool {
        FileManager.default.fileExists(atPath: file.path(percentEncoded: false))
            || ProcessInfo.processInfo.environment["OWNTERM_REQUIRE_TEST_SERVERS"]?.isEmpty == false
    }

    static func load() throws -> [String: String] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { throw NotRunning() }
        var values: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let separator = line.firstIndex(of: "=") else { continue }
            values[String(line[..<separator])] = String(line[line.index(after: separator)...])
        }
        return values
    }
}

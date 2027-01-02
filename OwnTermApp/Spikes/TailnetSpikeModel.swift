import BridgeKit
import Foundation
import Network
import Observation
import UIKit

/// Drives spike S1 (docs/ARCHITECTURE.md, Appendix A): start the embedded Tailscale node,
/// sign in, dial a host, and record how the node behaves after the app was suspended.
///
/// The log is the spike's output: it is what gets copied into the architecture plan.
@MainActor
@Observable
final class TailnetSpikeModel {
    struct LogEntry: Identifiable {
        let id = UUID()
        let time: Date
        let text: String
    }

    private(set) var status = TailnetStatus.stopped
    private(set) var log: [LogEntry] = []
    private(set) var busy = false
    private(set) var lastBanner: SSHBannerResult?
    private(set) var memoryFootprint: UInt64?

    private let webAuth = WebAuthPresenter()
    private var backgroundedAt: Date?
    private var loggedState = ""
    /// Counts the app's moves to the background and back. A recovery that finds it has
    /// moved on since it began stops: see `becameActive`.
    private var lifecycle = 0
    /// The recovery that set `busy`, if one is under way.
    private var recovering: Int?

    /// The system's view of the network. tsnet does not watch it on iOS; the app passes
    /// each change on (docs/ARCHITECTURE.md, section 4.3).
    private let pathMonitor = NWPathMonitor()
    private var watchingNetwork = false
    private var reportedNetwork: NetworkPath?

    /// What the node needs to know about a network path, in a form that can cross actors.
    struct NetworkPath: Equatable, Sendable, CustomStringConvertible {
        /// The preferred interface, such as `en0` or `pdp_ip0`; nil with no network.
        let interface: String?
        let kind: String

        init(_ path: NWPath) {
            let preferred = path.status == .satisfied ? path.availableInterfaces.first : nil
            interface = preferred?.name
            kind = switch preferred?.type {
            case .wifi: "Wi-Fi"
            case .cellular: "cellular"
            case .wiredEthernet: "Ethernet"
            case .loopback: "loopback"
            case .other: "other"
            case nil: "none"
            @unknown default: "unknown"
            }
        }

        var description: String { interface.map { "\($0) (\(kind))" } ?? "no network" }
    }

    /// How long the node may take to reach `Running` after a restart.
    private static let restartDeadline: Duration = .seconds(15)
    /// The pass criterion of S1: a dial succeeds within this long after foregrounding.
    private static let foregroundDialTimeout: Duration = .seconds(5)

    // MARK: - Status

    /// Polls the node while the screen is visible. Cancel the task to stop.
    func poll() async {
        append("device \(Device.model), iOS \(UIDevice.current.systemVersion), bridge \(Bridge.version)")
        watchNetwork()
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    func refresh() async {
        status = await TailnetSpike.status()
        memoryFootprint = MemoryFootprint.current()
        if status.state != loggedState {
            loggedState = status.state
            append("node state: \(status.state)\(status.error.map { " (\($0))" } ?? "")")
        }
        // There is no callback address: the sign-in is over when the node is running.
        if status.isRunning, webAuth.isPresenting {
            append("signed in; closing the sign-in sheet")
            webAuth.dismiss()
        }
    }

    // MARK: - Network changes

    private func watchNetwork() {
        guard !watchingNetwork else { return }
        watchingNetwork = true
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let network = NetworkPath(path)
            Task { @MainActor in await self?.networkPathChanged(to: network) }
        }
        pathMonitor.start(queue: .global(qos: .utility))
    }

    /// Passes a new network path on to the node. While the app is in the background the
    /// system delivers no updates; `becameActive` catches up.
    private func networkPathChanged(to network: NetworkPath) async {
        guard network != reportedNetwork else { return }
        let first = reportedNetwork == nil
        append(first ? "network: \(network)" : "network changed: \(reportedNetwork.map(String.init(describing:)) ?? "unknown") to \(network)")
        guard backgroundedAt == nil else { return }
        await reportNetwork(network, because: first ? "first path" : "path changed")
    }

    /// Tells the node about the network and logs what the node made of it.
    @discardableResult
    private func reportNetwork(_ network: NetworkPath, because reason: String) async -> Bool {
        reportedNetwork = network
        guard status.started else { return false }
        let clock = ContinuousClock()
        let started = clock.now
        do {
            let change = try await TailnetSpike.networkChanged(interface: network.interface)
            let took = (clock.now - started).formatted(.units(allowed: [.milliseconds], width: .narrow))
            let before = change.interfaceBefore ?? "none"
            let after = change.interfaceAfter ?? "none"
            append("node told of \(network) (\(reason)); its default interface: \(before == after ? after : "\(before) to \(after)"); took \(took)")
            return true
        } catch {
            append("telling the node of \(network) failed: \(error)")
            return false
        }
    }

    // MARK: - Node actions

    func start() async {
        await perform("start node") {
            try await TailnetSpike.start(stateDirectory: try Self.stateDirectory(), hostname: Self.hostname)
        }
        // A node that starts after the first network path was seen has not heard of it.
        await refresh()
        await reportNetwork(NetworkPath(pathMonitor.currentPath), because: "node started")
    }

    func stop() async {
        await perform("stop node") { try await TailnetSpike.stop() }
    }

    func signOut() async {
        await perform("sign out") { try await TailnetSpike.logout() }
    }

    func rebind() async {
        await perform("rebind") { try await TailnetSpike.rebind() }
    }

    /// Opens the sign-in page, asking the control server for one first if the node has none.
    func signIn() async {
        if status.authURL == nil {
            await perform("request sign-in page") { try await TailnetSpike.login() }
            for _ in 0..<20 where status.authURL == nil {
                try? await Task.sleep(for: .milliseconds(250))
                await refresh()
            }
        }
        guard let url = status.authURL else {
            append("no sign-in page was offered")
            return
        }
        append("presenting sign-in sheet")
        webAuth.present(url) { [weak self] outcome in
            self?.append("sign-in sheet closed: \(outcome)")
        }
    }

    // MARK: - Dialling

    func dial(host: String, viaTailnet: Bool) async {
        let address = host.trimmingCharacters(in: .whitespaces)
        guard !address.isEmpty else { return }
        busy = true
        defer { busy = false }
        let result = await TailnetSpike.sshBanner(address: address, viaTailnet: viaTailnet)
        lastBanner = result
        append("dial \(address) \(route(viaTailnet)): \(describe(result))")
    }

    // MARK: - Suspend and resume

    func enteredBackground() {
        // Whatever recovery is under way belongs to the foreground period that just ended.
        lifecycle += 1
        backgroundedAt = .now
        append("app entered the background; node \(status.state)")
    }

    /// The recovery procedure of section 4.3: tell the node of the network as it is now,
    /// dial, and restart the node only if that dial fails. The log lines starting with
    /// RESULT answer S1's suspend question.
    ///
    /// iOS can make the app active for a moment while the phone is being locked and
    /// suspend it in the middle of this procedure. The rest then runs an hour later, next
    /// to the recovery of the real return. So each run checks after every wait that no
    /// later background or foreground event has replaced it, and stops if one has.
    func becameActive(host: String, viaTailnet: Bool, redial: Bool) async {
        guard let backgroundedAt else { return }
        self.backgroundedAt = nil
        lifecycle += 1
        let run = lifecycle
        let away = Self.format(Date.now.timeIntervalSince(backgroundedAt))
        let clock = ContinuousClock()
        let foregrounded = clock.now
        func elapsed() -> String { "\((clock.now - foregrounded).formatted(.units(allowed: [.milliseconds], width: .narrow))) after foreground" }
        func replaced(before step: String) -> Bool {
            guard run != lifecycle else { return false }
            append("recovery after \(away) away abandoned before \(step), \(elapsed()): the app left the foreground meanwhile")
            return true
        }

        append("app became active after \(away) away; node \(status.state)")
        let address = host.trimmingCharacters(in: .whitespaces)
        guard redial, !address.isEmpty else { return }
        recovering = run
        busy = true
        defer {
            // A later run may have taken over; then `busy` is its to clear.
            if recovering == run {
                recovering = nil
                busy = false
            }
        }

        // Also when the dial is direct: the node has to recover either way.
        let network = NetworkPath(pathMonitor.currentPath)
        if network != reportedNetwork {
            append("network changed while away: \(reportedNetwork.map(String.init(describing:)) ?? "unknown") to \(network)")
        }
        let told = await reportNetwork(network, because: "app became active")
        if replaced(before: "the dial") { return }
        if told {
            append("node recovery asked for, \(elapsed())")
        }
        var result = await TailnetSpike.sshBanner(address: address, viaTailnet: viaTailnet, timeout: Self.foregroundDialTimeout)
        if replaced(before: "the dial's result was read") { return }
        lastBanner = result
        if result.succeeded {
            append("RESULT after \(away) away: dial \(route(viaTailnet)) succeeded\(viaTailnet ? " without a node restart" : ""), \(elapsed())")
            return
        }
        append("dial \(route(viaTailnet)) failed, \(elapsed()): \(result.error ?? "unknown error")")
        guard viaTailnet else {
            append("RESULT after \(away) away: direct dial failed")
            return
        }

        // Stop and start are not split by a check: a run that stopped the node starts it.
        append("restarting the node")
        do {
            try await TailnetSpike.stop()
            try await TailnetSpike.start(stateDirectory: try Self.stateDirectory(), hostname: Self.hostname)
        } catch {
            append("RESULT after \(away) away: node restart failed: \(error)")
            return
        }
        if replaced(before: "the restarted node was running") { return }
        let deadline = clock.now + Self.restartDeadline
        await refresh()
        while !status.isRunning, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(200))
            await refresh()
            if replaced(before: "the restarted node was running") { return }
        }
        guard status.isRunning else {
            append("RESULT after \(away) away: node is \(status.state) after restart, \(elapsed()); a new sign-in may be needed")
            return
        }
        result = await TailnetSpike.sshBanner(address: address, viaTailnet: true, timeout: Self.foregroundDialTimeout)
        if replaced(before: "the second dial's result was read") { return }
        lastBanner = result
        if result.succeeded {
            append("RESULT after \(away) away: dial succeeded only after a node restart, \(elapsed())")
        } else {
            append("RESULT after \(away) away: dial failed even after a node restart: \(result.error ?? "unknown error")")
        }
    }

    // MARK: - Log

    var logText: String {
        log.map { "\($0.time.formatted(.iso8601.time(includingFractionalSeconds: true)))  \($0.text)" }
            .joined(separator: "\n")
    }

    func clearLog() {
        log.removeAll()
    }

    private func append(_ text: String) {
        let memory = MemoryFootprint.current().map { " [\(MemoryFootprint.format($0))]" } ?? ""
        log.append(LogEntry(time: .now, text: text + memory))
    }

    private func perform(_ name: String, _ action: () async throws -> Void) async {
        busy = true
        defer { busy = false }
        let clock = ContinuousClock()
        let started = clock.now
        do {
            try await action()
            append("\(name): done in \((clock.now - started).formatted(.units(allowed: [.milliseconds], width: .narrow)))")
        } catch {
            append("\(name) failed: \(error)")
        }
        await refresh()
    }

    private func route(_ viaTailnet: Bool) -> String { viaTailnet ? "through the tailnet" : "directly" }

    private func describe(_ result: SSHBannerResult) -> String {
        if let banner = result.banner {
            return "\(banner) (connected in \(result.dialMillis) ms, banner after \(result.totalMillis) ms)"
        }
        return "failed after \(result.totalMillis) ms: \(result.error ?? "unknown error")"
    }

    private static func format(_ interval: TimeInterval) -> String {
        Duration.seconds(interval).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
    }

    // MARK: - Node identity and storage

    /// Name the node takes in the tailnet.
    private static var hostname: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "ownterm-ipad" : "ownterm-iphone"
    }

    /// Where the node keeps its state during the spike. It holds the node's private key, so
    /// it stays out of backups: a restored backup must not clone the node onto another
    /// device. The Keychain replaces this directory after the spike (section 4.6).
    private static func stateDirectory() throws -> URL {
        var url = try FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: "Tailnet", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        return url
    }
}

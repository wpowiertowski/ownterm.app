import BridgeKit
import SwiftUI

/// Spike S1 (docs/ARCHITECTURE.md, Appendix A) as a screen. See docs/SPIKES.md for the steps.
struct TailnetSpikeView: View {
    @State private var model = TailnetSpikeModel()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("spike.s1.host") private var host = ""
    @AppStorage("spike.s1.viaTailnet") private var viaTailnet = true
    @AppStorage("spike.s1.redial") private var redialOnForeground = true

    var body: some View {
        List {
            nodeSection
            dialSection
            if !model.status.peers.isEmpty {
                peersSection
            }
            logSection
        }
        .navigationTitle("S1: Tailscale node")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await model.opened(host: host, viaTailnet: viaTailnet, redial: redialOnForeground)
            // `-spikeStartNode YES` starts the node without a tap, for scripted runs.
            if UserDefaults.standard.bool(forKey: "spikeStartNode"), !model.status.started { await model.start() }
            await model.poll()
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                model.enteredBackground()
            case .active:
                Task { await model.becameActive(host: host, viaTailnet: viaTailnet, redial: redialOnForeground) }
            default:
                break
            }
        }
    }

    private var nodeSection: some View {
        Section {
            LabeledContent("State", value: model.status.state)
            if let tailnet = model.status.tailnet {
                LabeledContent("Tailnet", value: tailnet)
            }
            if let name = model.status.selfName {
                LabeledContent("This device", value: name)
            }
            if !model.status.ips.isEmpty {
                LabeledContent("Addresses", value: model.status.ips.joined(separator: ", "))
            }
            if let expiry = model.status.keyExpiry {
                LabeledContent("Key expires", value: expiry.formatted(date: .abbreviated, time: .shortened))
            }
            ForEach(model.status.health, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle").font(.footnote)
            }
            if let memory = model.memoryFootprint {
                LabeledContent("App memory", value: MemoryFootprint.format(memory))
            }

            if !model.status.started {
                Button("Start node") { Task { await model.start() } }
            } else {
                if model.status.needsLogin {
                    Button("Sign in to Tailscale") { Task { await model.signIn() } }
                }
                Button("Rebind sockets") { Task { await model.rebind() } }
                Button("Stop node") { Task { await model.stop() } }
                if model.status.isRunning {
                    Button("Sign out", role: .destructive) { Task { await model.signOut() } }
                }
            }
        } header: {
            Text("Node")
        } footer: {
            Text("The node is a separate device in your tailnet. Its state stays on this device and is kept out of backups.")
        }
        .disabled(model.busy)
    }

    private var dialSection: some View {
        Section {
            TextField("Host or host:port", text: $host)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Toggle("Through the tailnet", isOn: $viaTailnet)
            Toggle("Dial again when the app returns", isOn: $redialOnForeground)
            Button("Read SSH banner") { Task { await model.dial(host: host, viaTailnet: viaTailnet) } }
                .disabled(model.busy || host.trimmingCharacters(in: .whitespaces).isEmpty)
            if let result = model.lastBanner {
                if let banner = result.banner {
                    LabeledContent("Banner", value: banner)
                    LabeledContent("Connected in", value: "\(result.dialMillis) ms")
                } else {
                    Label(result.error ?? "Failed", systemImage: "xmark.octagon")
                        .foregroundStyle(.red)
                        .font(.footnote)
                }
            }
        } header: {
            Text("Dial")
        } footer: {
            Text("Connects to port 22 and reads the server's first line. Nothing is sent and no login is attempted. With Dial again when the app returns on, a return from the background dials, and so does opening this screen after iOS ended the app while the node was running: the node is started again first.")
        }
    }

    private var peersSection: some View {
        Section("Tailnet devices") {
            ForEach(model.status.peers) { peer in
                Button {
                    host = peer.name
                    viaTailnet = true
                } label: {
                    HStack {
                        Image(systemName: "circle.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(peer.online ? .green : .secondary)
                            .accessibilityLabel(peer.online ? "Online" : "Offline")
                        Text(peer.name)
                        Spacer()
                        Text(peer.os ?? "").foregroundStyle(.secondary)
                    }
                }
                .tint(.primary)
            }
        }
    }

    private var logSection: some View {
        Section {
            ForEach(model.log.reversed()) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.time.formatted(date: .omitted, time: .standard))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(entry.text)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
            }
        } header: {
            HStack {
                Text("Log")
                Spacer()
                ShareLink(item: model.logText) { Text("Share") }
                    .disabled(model.log.isEmpty)
                Button("Clear") { model.clearLog() }
                    .disabled(model.log.isEmpty)
            }
        } footer: {
            Text("Newest first. Lines starting with RESULT answer the suspend question of spike S1; RESULT cold start is the return after the app's process was ended. Each line ends with the app's memory use.")
        }
    }
}

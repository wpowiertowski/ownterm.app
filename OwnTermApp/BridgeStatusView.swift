import BridgeKit
import SwiftUI

/// First screen of milestone M1: shows that this build reaches the Go bridge on the device,
/// and leads to the spikes. It is replaced by the host list in milestone M6.
struct BridgeStatusView: View {
    private let status = BridgeStatus.read()
    @State private var path = Spike.launchPath

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section("Go bridge") {
                    LabeledContent("Version", value: status.version)
                    LabeledContent("C API") {
                        HStack(spacing: 6) {
                            Image(systemName: status.abiMatches ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            Text(status.abiText)
                        }
                        .foregroundStyle(status.abiMatches ? .green : .red)
                    }
                    .accessibilityIdentifier("bridge-abi")
                }
                Section("App") {
                    LabeledContent("Version", value: status.appVersion)
                }
                Section {
                    NavigationLink("M1: SSH session", value: Spike.ssh)
                } header: {
                    Text("Milestone tests")
                } footer: {
                    Text("Logs in to a server and runs a shell, through the Go bridge.")
                }
                Section {
                    NavigationLink("S1: Tailscale node", value: Spike.tailnet)
                    NavigationLink("S3: Password AutoFill", value: Spike.passwordSheet)
                } header: {
                    Text("Spikes")
                } footer: {
                    Text("Experiments that settle the open questions of the architecture plan on a real device.")
                }
            }
            .navigationTitle("OwnTerm")
            .navigationDestination(for: Spike.self) { spike in
                switch spike {
                case .tailnet: TailnetSpikeView()
                case .passwordSheet: PasswordSheetSpikeView()
                case .ssh: SSHSpikeView()
                }
            }
        }
    }
}

/// What the app can say about the linked bridge without connecting to anything.
struct BridgeStatus {
    let version: String
    let abiMatches: Bool
    let abiText: String
    let appVersion: String

    static func read(bundle: Bundle = .main) -> BridgeStatus {
        let abiMatches: Bool
        let abiText: String
        do {
            try Bridge.checkABI()
            abiMatches = true
            abiText = "matches"
        } catch {
            abiMatches = false
            abiText = "header \(error.header), linked \(error.linked)"
        }
        let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return BridgeStatus(
            version: Bridge.version,
            abiMatches: abiMatches,
            abiText: abiText,
            appVersion: "\(short) (\(build))"
        )
    }
}

/// The test screens. The launch argument `-spike s1`, `-spike s3` or `-spike m1` opens one directly,
/// which is how a screen is reached without taps when the app is started from a script.
enum Spike: String, Hashable {
    case tailnet = "s1"
    case passwordSheet = "s3"
    case ssh = "m1"

    static var launchPath: [Spike] {
        UserDefaults.standard.string(forKey: "spike").flatMap(Spike.init(rawValue:)).map { [$0] } ?? []
    }
}

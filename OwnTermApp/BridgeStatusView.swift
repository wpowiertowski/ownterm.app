import BridgeKit
import SwiftUI

/// First screen of milestone M1: shows that this build reaches the Go bridge on the device.
/// It is replaced by the host list in milestone M6.
struct BridgeStatusView: View {
    private let status = BridgeStatus.read()

    var body: some View {
        NavigationStack {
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
            }
            .navigationTitle("OwnTerm")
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

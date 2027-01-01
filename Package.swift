// swift-tools-version: 6.0
import PackageDescription

// Module layout and dependency rules: docs/ARCHITECTURE.md, section 5.
// Targets that need Apple frameworks compile to nothing on Linux, so the whole
// package builds and tests there.
// The Go bridge is linked only when OWNTERM_BRIDGE_LIB_DIR names the directory that holds
// libowntermbridge.a for this machine. `scripts/test.sh` builds the archive and sets it.
// Without it, plain `swift build` and `swift test` cover the pure Swift targets and need no
// Go toolchain.
//
// The directory name contains a hash of the archive, so a rebuilt archive changes the
// linker arguments and forces a relink. SwiftPM does not track the archive itself.
//
// iOS is not wired up here yet. The app target will link OwnTermBridge.xcframework
// (`scripts/build-bridge.sh ios`) in milestone M1; the settings below are host-only.
let bridgeLibraryDirectory = Context.environment["OWNTERM_BRIDGE_LIB_DIR"].flatMap { $0.isEmpty ? nil : $0 }

var products: [Product] = [
    .library(name: "Core", targets: ["Core"]),
    .library(name: "TmuxKit", targets: ["TmuxKit"]),
    .library(name: "SessionCore", targets: ["SessionCore"]),
    .library(name: "Storage", targets: ["Storage"]),
    .library(name: "CredentialKit", targets: ["CredentialKit"]),
    .library(name: "SyncKit", targets: ["SyncKit"]),
    .library(name: "TerminalUI", targets: ["TerminalUI"]),
]

var targets: [Target] = [
    // Foundation only. Imports nothing from this package.
    .target(name: "Core"),

    // Foundation only.
    .target(name: "TmuxKit", dependencies: ["Core"]),
    .target(name: "SessionCore", dependencies: ["Core", "TmuxKit"]),
    .target(name: "Storage", dependencies: ["Core"]),

    // Apple frameworks (Security, CryptoKit, CloudKit, UIKit).
    .target(name: "CredentialKit", dependencies: ["Core"]),
    .target(name: "SyncKit", dependencies: ["Core", "Storage"]),
    .target(name: "TerminalUI", dependencies: ["Core"]),

    .testTarget(name: "CoreTests", dependencies: ["Core"]),
    .testTarget(name: "TmuxKitTests", dependencies: ["TmuxKit"]),
]

if let bridgeLibraryDirectory {
    let host: [Platform] = [.macOS, .linux]
    products.append(.library(name: "BridgeKit", targets: ["BridgeKit"]))
    targets += [
        // C header of the Go bridge. The implementation is linked from the Go archive.
        .target(
            name: "COwnTermBridge",
            linkerSettings: [
                .unsafeFlags(["-L" + bridgeLibraryDirectory], .when(platforms: host)),
                .linkedLibrary("owntermbridge", .when(platforms: host)),
                // What a Go c-archive needs from the system.
                .linkedFramework("CoreFoundation", .when(platforms: [.macOS])),
                .linkedFramework("Security", .when(platforms: [.macOS])),
                .linkedLibrary("resolv", .when(platforms: [.macOS])),
                .linkedLibrary("pthread", .when(platforms: [.linux])),
            ]
        ),
        .target(name: "BridgeKit", dependencies: ["Core", "COwnTermBridge"]),
        .testTarget(name: "BridgeKitTests", dependencies: ["BridgeKit"]),
    ]
}

let package = Package(
    name: "OwnTerm",
    platforms: [
        .iOS("27.0"),
        .macOS(.v14),
    ],
    products: products,
    targets: targets
)

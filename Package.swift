// swift-tools-version: 6.0
import PackageDescription

// Module layout and dependency rules: docs/ARCHITECTURE.md, section 5.
// Targets that need Apple frameworks compile to nothing on Linux, so the whole
// package builds and tests there.
// BridgeKit and the bridge's C header are always part of the package, so the app target
// can depend on them. What differs is where the Go archive comes from:
//
// - iOS: the app target links OwnTermBridge.xcframework (`scripts/build-bridge.sh ios`,
//   referenced from project.yml). The package adds only the system libraries the archive
//   needs.
// - macOS and Linux hosts: the archive is linked only when OWNTERM_BRIDGE_LIB_DIR names the
//   directory that holds libowntermbridge.a for this machine. `scripts/test.sh` builds the
//   archive and sets it. Without it, plain `swift build` and `swift test` still compile
//   BridgeKit but link nothing that needs Go, and the BridgeKit tests are left out.
//
// The directory name contains a hash of the archive, so a rebuilt archive changes the
// linker arguments and forces a relink. SwiftPM does not track the archive itself.
let bridgeLibraryDirectory = Context.environment["OWNTERM_BRIDGE_LIB_DIR"].flatMap { $0.isEmpty ? nil : $0 }

let host: [Platform] = [.macOS, .linux]
let apple: [Platform] = [.macOS, .iOS]

// What a Go c-archive needs from the system.
var bridgeLinkerSettings: [LinkerSetting] = [
    .linkedFramework("CoreFoundation", .when(platforms: apple)),
    .linkedFramework("Security", .when(platforms: apple)),
    .linkedLibrary("resolv", .when(platforms: apple)),
    .linkedLibrary("pthread", .when(platforms: [.linux])),
]
if let bridgeLibraryDirectory {
    bridgeLinkerSettings += [
        .unsafeFlags(["-L" + bridgeLibraryDirectory], .when(platforms: host)),
        .linkedLibrary("owntermbridge", .when(platforms: host)),
    ]
}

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

    // C header of the Go bridge. The implementation is linked from the Go archive.
    .target(name: "COwnTermBridge", linkerSettings: bridgeLinkerSettings),
    .target(name: "BridgeKit", dependencies: ["Core", "COwnTermBridge"]),

    .testTarget(name: "CoreTests", dependencies: ["Core"]),
    .testTarget(name: "TmuxKitTests", dependencies: ["TmuxKit"]),
]

if bridgeLibraryDirectory != nil {
    // TmuxKit is here for the tests that run tmux's control mode over a real SSH channel.
    targets.append(.testTarget(name: "BridgeKitTests", dependencies: ["BridgeKit", "TmuxKit"]))
}

let package = Package(
    name: "OwnTerm",
    platforms: [
        .iOS("27.0"),
        .macOS(.v14),
    ],
    products: [
        .library(name: "Core", targets: ["Core"]),
        .library(name: "TmuxKit", targets: ["TmuxKit"]),
        .library(name: "SessionCore", targets: ["SessionCore"]),
        .library(name: "Storage", targets: ["Storage"]),
        .library(name: "CredentialKit", targets: ["CredentialKit"]),
        .library(name: "SyncKit", targets: ["SyncKit"]),
        .library(name: "TerminalUI", targets: ["TerminalUI"]),
        .library(name: "BridgeKit", targets: ["BridgeKit"]),
    ],
    targets: targets
)

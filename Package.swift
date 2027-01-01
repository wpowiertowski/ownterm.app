// swift-tools-version: 6.0
import PackageDescription

// Module layout and dependency rules: docs/ARCHITECTURE.md, section 5.
// Targets that need Apple frameworks compile to nothing on Linux, so the whole
// package builds and tests there.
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
    ],
    targets: [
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
)

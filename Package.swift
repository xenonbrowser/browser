// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "XenonCore",
    platforms: [.iOS("18.3"), .macOS(.v14)],
    products: [
        .library(name: "XenonCore", targets: ["XenonCore"])
    ],
    dependencies: [
        // FeedbackIntakeClient after v1.0.3, with fixes that have no release note (FBK-24).
        .package(
            url: "https://github.com/MaudeCode/feedback-intake.git",
            revision: "c6663ab87fec911d77d0e75885fff6dfcbc7286c"
        ),
        // Certificate parsing for the Connection panel: 1.22.0, its ASN.1 reader 1.7.6 and Swift Crypto 5.2.0.
        .package(url: "https://github.com/apple/swift-certificates.git", revision: "64101f4859486cba9480e325a1faeac9343a1300"),
        .package(url: "https://github.com/apple/swift-asn1.git", revision: "811e7af3a1829600a9bc34e03ff70d2e849c28c7"),
        .package(url: "https://github.com/apple/swift-crypto.git", revision: "b0b1963823fe828065ef49c09c8c9489f43cf7be"),
        // libsodium for Xenon Sync: XChaCha20-Poly1305 and Argon2id, which neither CryptoKit nor Swift Crypto offers.
        .package(url: "https://github.com/jedisct1/swift-sodium.git", revision: "fe3e08a4baada3ce1892a6d396e74b1fc668cf19")
    ],
    targets: [
        .binaryTarget(name: "AdblockFFI", path: ".build/AdblockFFI.xcframework"),
        .target(
            name: "XenonCore",
            dependencies: [
                "AdblockFFI",
                .product(name: "FeedbackIntakeClient", package: "feedback-intake"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "CryptoExtras", package: "swift-crypto"),
                // Only package tests on the Mac. Dev builds select the iOS slice in Config/Sync.xcconfig.
                .product(name: "Clibsodium", package: "swift-sodium", condition: .when(platforms: [.macOS]))
            ],
            path: "Core/Sources/XenonCore",
            resources: [.copy("Resources/PageScripts")]
        ),
        .executableTarget(
            name: "SettingsTool",
            dependencies: ["XenonCore"],
            path: "scripts/settings"
        ),
        .testTarget(
            name: "XenonCoreTests",
            dependencies: [
                "XenonCore",
                .product(name: "FeedbackIntakeClient", package: "feedback-intake"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
                .product(name: "Crypto", package: "swift-crypto")
            ],
            path: "Core/Tests/XenonCoreTests",
            exclude: ["SyncFixtures"]
        )
    ]
)

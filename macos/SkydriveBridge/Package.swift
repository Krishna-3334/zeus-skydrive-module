// swift-tools-version: 6.0
// Skydrive macOS app (SkydriveApp) and the Swift side of the Swift <-> Node brain protocol v1.
// Input injection exists only in SkydriveExecutor and runs only after the Swift safety gate / user confirmation.
// The app asks for the macOS permissions it uses when it opens (PermissionSetup.swift).
import PackageDescription

let package = Package(
    name: "SkydriveBridge",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SkydriveProtocol", targets: ["SkydriveProtocol"]),
        .library(name: "SkydriveSafety", targets: ["SkydriveSafety"]),
        .library(name: "SkydriveBrainClient", targets: ["SkydriveBrainClient"]),
        .library(name: "SkydriveAccessibility", targets: ["SkydriveAccessibility"]),
        .library(name: "SkydriveAppCore", targets: ["SkydriveAppCore"]),
        .executable(name: "Skydrive", targets: ["SkydriveApp"]),
        .executable(name: "skydrive-bridge", targets: ["skydrive-bridge"]),
        .executable(name: "skydrive-probe", targets: ["skydrive-probe"]),
    ],
    targets: [
        .target(name: "SkydriveProtocol"),
        .target(name: "SkydriveSafety", dependencies: ["SkydriveProtocol"]),
        .target(name: "SkydriveBrainClient", dependencies: ["SkydriveProtocol", "SkydriveSafety"]),
        .target(name: "SkydriveAccessibility", dependencies: ["SkydriveSafety"]),
        .target(name: "SkydriveCapture"),
        .target(name: "SkydriveExecutor"),
        .target(name: "SkydriveAppCore", dependencies: ["SkydriveProtocol", "SkydriveSafety", "SkydriveBrainClient", "SkydriveAccessibility",
                                                        "SkydriveCapture", "SkydriveExecutor"]),
        .executableTarget(name: "SkydriveApp", dependencies: ["SkydriveAppCore"]),
        .executableTarget(name: "skydrive-bridge", dependencies: ["SkydriveBrainClient"]),
        // Real-Mac validation tool (development only): real capture, real brain, executor on its own test window.
        .executableTarget(name: "skydrive-probe", dependencies: ["SkydriveAppCore", "SkydriveCapture", "SkydriveExecutor", "SkydriveBrainClient"]),
        .testTarget(name: "SkydriveBridgeTests", dependencies: ["SkydriveProtocol", "SkydriveSafety", "SkydriveBrainClient", "SkydriveAccessibility", "SkydriveAppCore",
                                                                     "SkydriveCapture", "SkydriveExecutor", "SkydriveApp"]),
    ]
)

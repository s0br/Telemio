// swift-tools-version: 5.10
import PackageDescription
import Foundation
let engine = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("engine/target/release").path
let package = Package(
    name: "Telemio",
    platforms: [.macOS(.v14)],
    targets: [
        .systemLibrary(name: "CMotion"),
        .executableTarget(name: "Telemio", dependencies: ["CMotion"],
                          linkerSettings: [.unsafeFlags(["-L", engine]), .linkedLibrary("motion")]),
        .testTarget(name: "TelemioTests", dependencies: ["Telemio"])
    ]
)

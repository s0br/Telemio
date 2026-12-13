// swift-tools-version: 5.10
import PackageDescription
import Foundation
let engine = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("engine/target/release").path
let package = Package(
    name: "LieToMe",
    platforms: [.macOS(.v14)],
    targets: [
        .systemLibrary(name: "CMotion"),
        .executableTarget(name: "LieToMe", dependencies: ["CMotion"],
                          linkerSettings: [.unsafeFlags(["-L", engine]), .linkedLibrary("motion")]),
        .testTarget(name: "LieToMeTests", dependencies: ["LieToMe"])
    ]
)

// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PortToIos",
    platforms: [.macOS(.v14)],
    products: [.library(name: "PortCore", targets: ["PortCore"]), .executable(name: "PortToIos", targets: ["PortToIos"]), .executable(name: "SimsUpdateInstaller", targets: ["SimsUpdateInstaller"])],
    targets: [
        .target(name: "PortCore"),
        .executableTarget(name: "PortToIos", dependencies: ["PortCore"]),
        .executableTarget(name: "SimsUpdateInstaller", dependencies: ["PortCore"]),
        .testTarget(name: "PortCoreTests", dependencies: ["PortCore"])
    ],
    swiftLanguageModes: [.v6]
)

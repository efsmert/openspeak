// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "OpenSpeak",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(name: "OpenSpeak", path: "Sources/OpenSpeak")
    ]
)

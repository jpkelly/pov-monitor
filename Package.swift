// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "POVRecorder",
    platforms: [.macOS(.v13), .iOS(.v16)],
    targets: [
        .target(name: "POVRecorder", path: "POVMonitor/Camera"),
        .testTarget(name: "POVRecorderTests", dependencies: ["POVRecorder"], path: "Tests")
    ]
)

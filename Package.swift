// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Orange",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Orange", path: "Sources/Orange")
    ]
)

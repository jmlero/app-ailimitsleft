// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "ailimitsleft",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "ailimitsleft", path: "Sources/ailimitsleft"),
        .testTarget(name: "ailimitsleftTests", dependencies: ["ailimitsleft"], path: "Tests/ailimitsleftTests"),
    ]
)

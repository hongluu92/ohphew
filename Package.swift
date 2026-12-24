// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "agent-undo",
    platforms: [.macOS(.v13)],
    targets: [.executableTarget(name: "agent-undo", swiftSettings: [.define("TESTHOOKS", .when(configuration: .debug))])]
)

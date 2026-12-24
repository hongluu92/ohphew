// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ohphew",
    platforms: [.macOS(.v13)],
    targets: [.executableTarget(name: "ohphew", swiftSettings: [.define("TESTHOOKS", .when(configuration: .debug))])]
)

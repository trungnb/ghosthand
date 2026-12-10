// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "ghosthand",
  platforms: [.macOS(.v13)],
  targets: [
    // Pure logic (no OS calls): tree text, diff, keys, coordinates, allowlist.
    .target(name: "AXCore"),
    // MCP stdio server + macOS Accessibility / CGEvent layer.
    .executableTarget(name: "ghosthand", dependencies: ["AXCore"]),
    .testTarget(name: "AXCoreTests", dependencies: ["AXCore"]),
  ],
  swiftLanguageModes: [.v5]
)

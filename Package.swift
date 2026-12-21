// swift-tools-version:5.9
import PackageDescription

var products: [Product] = [
    .library(name: "CommittoCore", targets: ["CommittoCore"]),
    .executable(name: "committo", targets: ["committo-cli"]),
]
var targets: [Target] = [
    // Foundation-first engine: git, providers, agents, scanning, CI, MCP. Builds on macOS and Linux.
    .target(name: "CommittoCore"),
    // `committo mcp` (stdio MCP server), `committo ci-serve`, `committo scan`.
    .executableTarget(name: "committo-cli", dependencies: ["CommittoCore"]),
    // SPEC §16 benchmarks, run by Scripts/bench.sh; never part of `swift test`.
    .executableTarget(name: "committo-bench", dependencies: ["CommittoCore"]),
    .testTarget(name: "CommittoCoreTests", dependencies: ["CommittoCore"]),
]
#if os(macOS)
// SwiftUI menu-bar + window app.
products.append(.executable(name: "CommittoApp", targets: ["CommittoApp"]))
// Sparkle 2 self-update (SPEC §12). Linked in the app target only: Core stays Foundation-only and builds on Linux.
let sparkle: [Package.Dependency] = [.package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0")]
targets.append(.executableTarget(name: "CommittoApp", dependencies: ["CommittoCore", .product(name: "Sparkle", package: "Sparkle")]))
targets.append(.testTarget(name: "CommittoAppTests", dependencies: ["CommittoApp"]))
#endif

var dependencies: [Package.Dependency] = []
#if os(macOS)
dependencies += sparkle
#endif

let package = Package(name: "Committo", platforms: [.macOS(.v14)], products: products, dependencies: dependencies, targets: targets)

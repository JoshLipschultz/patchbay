// swift-tools-version: 6.0
import PackageDescription

// Patchbay: a prototype of the routing layer of a macOS audio utility.
//
// RoutingKit is pure logic (Foundation only): the snapshot model, grouping processes into apps,
// findings, and events with attribution. Tests run it on fixtures.
// RoutingKitHAL reads and watches CoreAudio and makes the few changes the prototype allows.
let package = Package(
    name: "Patchbay",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Patchbay", targets: ["Patchbay"]),
        .executable(name: "patchbay-dump", targets: ["PatchbayDump"]),
    ],
    targets: [
        .target(name: "RoutingKit"),
        .target(name: "RoutingKitHAL", dependencies: ["RoutingKit"]),
        .executableTarget(name: "Patchbay", dependencies: ["RoutingKit", "RoutingKitHAL"]),
        // Prints the current state, and with --watch the events, without any UI.
        .executableTarget(name: "PatchbayDump", dependencies: ["RoutingKit", "RoutingKitHAL"]),
        .testTarget(name: "RoutingKitTests", dependencies: ["RoutingKit"]),
    ],
    swiftLanguageModes: [.v6]
)

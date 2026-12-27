// swift-tools-version: 5.10
import PackageDescription

// No UIKit in here: `swift test` runs it on the Mac build machine without a simulator.
// BubbleNet (the real engine) is a module of this package so that the same test run covers it.
let package = Package(
    name: "BubbleCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "BubbleCore", targets: ["BubbleCore"]),
        .library(name: "BubbleNet", targets: ["BubbleNet"])
    ],
    dependencies: [
        .package(url: "https://github.com/PhoneNumberKit/PhoneNumberKit", from: "5.1.1"),
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.12.1")
    ],
    targets: [
        .target(name: "BubbleCore", dependencies: [.product(name: "PhoneNumberKit", package: "PhoneNumberKit")]),
        .target(name: "BubbleNet", dependencies: ["BubbleCore", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "BubbleCoreTests", dependencies: ["BubbleCore"]),
        .testTarget(name: "BubbleNetTests", dependencies: ["BubbleNet"])
    ]
)

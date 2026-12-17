// swift-tools-version:6.0
// Swift 6 and later build with this manifest, in the Swift 6 language mode. Swift 5.9 and 5.10 use Package.swift, which
// is the same apart from the language mode: keep the two in step.

import PackageDescription

let package = Package(
    name: "RpmsgReader",
    products: [
        .library(name: "RpmsgReader", targets: ["RpmsgReader"]),
    ],
    dependencies: [
        .package(url: "https://github.com/hughbe/CompoundFileReader", from: "2.1.1"),
        .package(url: "https://github.com/hughbe/Inflate", from: "1.0.0"),
    ],
    targets: [
        .target(name: "RpmsgReader", dependencies: ["CompoundFileReader", "Inflate"]),
        .testTarget(name: "RpmsgReaderTests", dependencies: ["RpmsgReader"], resources: [.copy("Resources")]),
    ],
    swiftLanguageModes: [.v6]
)

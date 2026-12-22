// swift-tools-version:5.9
// Swift 5.9 and 5.10 build with this manifest. Swift 6 and later use Package@swift-6.0.swift, which is the same but
// builds in the Swift 6 language mode: keep the two in step.

import PackageDescription

let package = Package(
    name: "RpmsgReader",
    products: [
        .library(name: "RpmsgReader", targets: ["RpmsgReader"]),
    ],
    dependencies: [
        .package(url: "https://github.com/hughbe/CompoundFileReader", from: "2.1.6"),
        .package(url: "https://github.com/hughbe/Inflate", from: "1.0.0"),
    ],
    targets: [
        .target(name: "RpmsgReader", dependencies: ["CompoundFileReader", "Inflate"]),
        .testTarget(name: "RpmsgReaderTests", dependencies: ["RpmsgReader"], resources: [.copy("Resources")]),
    ]
)

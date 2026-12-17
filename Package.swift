// swift-tools-version: 6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "SwiftFTP",
    products: [
        // Products define the executables and libraries a package produces, making them visible to other packages.
        .library(name: "SwiftFTP", targets: ["SwiftFTP"])
    ],
    targets: [
        // Targets are the basic building blocks of a package, defining a module or a test suite.
        // Targets can depend on other targets in this package and products from dependencies.
        .target(
            name: "SwiftFTP",
            dependencies: [
                .target(name: "CCurl", condition: .when(platforms: [.macOS, .iOS, .macCatalyst]))
            ], swiftSettings: [.enableUpcomingFeature("ApproachableConcurrency")]),
        .binaryTarget(
            name: "curl",
            url:
                "https://github.com/nohackjustnoobb/curl-apple/releases/download/8.24.0/curl.xcframework.zip",
            checksum: "a5ab12cf9987212120e36f3c321fb7b16318d4618cfbd60a548c3d5e6b294d12"),
        // The XCFramework publishes C headers without a module map.
        .target(
            name: "CCurl", dependencies: ["curl"],
            linkerSettings: [
                .linkedFramework("CoreFoundation"), .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration", .when(platforms: [.macOS])),
                .linkedLibrary("ldap", .when(platforms: [.macOS])), .linkedLibrary("z")
            ]),
        .testTarget(
            name: "SwiftFTPTests", dependencies: ["SwiftFTP"],
            swiftSettings: [.enableUpcomingFeature("ApproachableConcurrency")])
    ])

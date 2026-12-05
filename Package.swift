// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "WiFiChillShield",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "WiFiChillShieldCore",
            targets: ["WiFiChillShieldCore"]
        ),
        .library(
            name: "WiFiChillShieldApp",
            targets: ["WiFiChillShieldApp"]
        ),
        .executable(
            name: "wifichillshieldd",
            targets: ["wifichillshieldd"]
        ),
        .executable(
            name: "WiFiChillShield",
            targets: ["WiFiChillShield"]
        )
    ],
    targets: [
        .target(
            name: "WiFiChillShieldCore",
            path: "Sources/WiFiChillShieldCore",
            linkerSettings: [
                .linkedFramework("Network")
            ]
        ),
        .target(
            name: "WiFiChillShieldApp",
            dependencies: ["WiFiChillShieldCore"],
            path: "Sources/WiFiChillShieldApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("WebKit"),
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "wifichillshieldd",
            dependencies: ["WiFiChillShieldCore"],
            path: "Sources/wifichillshieldd",
            linkerSettings: [
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("IOKit"),
                .linkedFramework("Network")
            ]
        ),
        .executableTarget(
            name: "WiFiChillShield",
            dependencies: ["WiFiChillShieldApp"],
            path: "Sources/WiFiChillShield"
        ),
        .testTarget(
            name: "WiFiChillShieldTests",
            dependencies: ["WiFiChillShieldCore", "WiFiChillShieldApp"],
            path: "Tests/WiFiChillShieldTests",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit")
            ]
        )
    ]
)

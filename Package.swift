// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "DNSChanger",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "DNSChangerCore",
            targets: ["DNSChangerCore"]
        ),
        .library(
            name: "DNSChangerApp",
            targets: ["DNSChangerApp"]
        ),
        .executable(
            name: "dnschangerd",
            targets: ["dnschangerd"]
        ),
        .executable(
            name: "DNSChanger",
            targets: ["DNSChanger"]
        )
    ],
    targets: [
        .target(
            name: "DNSChangerCore",
            path: "Sources/DNSChangerCore"
        ),
        .target(
            name: "DNSChangerApp",
            dependencies: ["DNSChangerCore"],
            path: "Sources/DNSChangerApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("WebKit"),
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "dnschangerd",
            dependencies: ["DNSChangerCore"],
            path: "Sources/dnschangerd",
            linkerSettings: [
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("IOKit")
            ]
        ),
        .executableTarget(
            name: "DNSChanger",
            dependencies: ["DNSChangerApp"],
            path: "Sources/DNSChanger"
        ),
        .testTarget(
            name: "DNSChangerTests",
            dependencies: ["DNSChangerCore", "DNSChangerApp"],
            path: "Tests/DNSChangerTests",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit")
            ]
        )
    ]
)

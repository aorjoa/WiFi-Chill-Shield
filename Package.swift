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
            dependencies: ["DNSChangerCore"],
            path: "Sources/DNSChanger",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("WebKit"),
                .linkedFramework("Security")
            ]
        ),
        .testTarget(
            name: "DNSChangerTests",
            dependencies: ["DNSChangerCore"],
            path: "Tests/DNSChangerTests"
        )
    ]
)

// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "Audialis",
    platforms: [
        .macOS("14.4")
    ],
    dependencies: [],
    targets: [
        // Shared by the app and the driver: shared memory layout, clock, renderer.
        .target(
            name: "AudialisCore",
            linkerSettings: [.linkedFramework("CoreAudio")]
        ),
        // The HAL plug-in. package.sh builds it as Audialis.driver; this target only lets tests load it.
        .target(
            name: "AudialisDriver",
            dependencies: ["AudialisCore"],
            linkerSettings: [.linkedFramework("CoreAudio"), .linkedFramework("CoreFoundation")]
        ),
        .executableTarget(
            name: "Audialis",
            dependencies: ["AudialisCore"]
        ),
        // Plays the part of coreaudiod, so the driver can be tested without installing it.
        .target(
            name: "DriverHarness",
            dependencies: ["AudialisCore", "AudialisDriver"],
            path: "Tests/DriverHarness"
        ),
        .testTarget(
            name: "AudialisTests",
            dependencies: ["Audialis", "AudialisCore", "DriverHarness"]
        ),
    ]
)

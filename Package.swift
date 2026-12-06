// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SuperCastViewer",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "SuperCastViewer", targets: ["SuperCastViewer"]),
    ],
    targets: [
        .systemLibrary(
            name: "CLibUSB",
            path: "Sources/CLibUSB"
        ),
        .executableTarget(
            name: "SuperCastViewer",
            dependencies: ["CLibUSB"],
            path: "Sources/SuperCastViewer",
            swiftSettings: [
                .unsafeFlags([
                    "-I/opt/homebrew/include",
                ], .when(platforms: [.macOS])),
            ],
            linkerSettings: [
                .linkedLibrary("usb-1.0"),
                .unsafeFlags([
                    "-L/opt/homebrew/lib",
                ], .when(platforms: [.macOS])),
            ]
        ),
    ]
)

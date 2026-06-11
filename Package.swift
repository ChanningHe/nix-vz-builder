// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "nix-vz-builder",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "nix-vz-builder",
            path: "Sources/nix-vz-builder",
            linkerSettings: [
                .linkedFramework("Virtualization")
            ]
        )
    ]
)

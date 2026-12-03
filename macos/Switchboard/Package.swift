// swift-tools-version:6.0
// Builds with the Xcode Command Line Tools alone; see ../build.sh for the .app bundle.
import PackageDescription

let package = Package(
    name: "Switchboard",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(name: "Switchboard", path: "Sources/Switchboard"),
    ],
    swiftLanguageModes: [.v5]
)

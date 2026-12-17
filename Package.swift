// swift-tools-version:6.0
import Foundation
import PackageDescription

// Embed Resources/Info.plist into the executable's __TEXT,__info_plist section so the
// bare binary has a bundle identifier (its own preferences domain, a stable code-signing
// identifier, LSUIElement) without needing an .app bundle.
let infoPlist = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("Resources/Info.plist")
    .path

let package = Package(
    name: "applewtf",
    platforms: [.macOS("15.0")],
    targets: [
        .executableTarget(
            name: "applewtf",
            path: "Sources/applewtf",
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", infoPlist,
                ]),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)

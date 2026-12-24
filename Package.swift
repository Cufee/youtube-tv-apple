// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "YouTubeTVKit",
    platforms: [.tvOS(.v16), .iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "YouTubeTVKit", targets: ["YouTubeTVKit"])
    ],
    targets: [
        .binaryTarget(
            name: "YouTubeTVCore",
            url: "https://github.com/Cufee/youtube-tv-core/releases/download/v0.14.0/YouTubeTVCore-0.14.0.xcframework.zip",
            checksum: "db45eed9362bf23058aad26fdcfa06a77d8d763b024b6a5d75a8cfeb53811521"
        ),
        .target(
            name: "YouTubeTVKit",
            dependencies: ["YouTubeTVCore"],
            path: "Sources/YouTubeTVKit",
            resources: [.copy("Resources/NSig"), .copy("Resources/Notices")],
            linkerSettings: [
                .linkedFramework("JavaScriptCore")
            ]
        ),
        .testTarget(
            name: "YouTubeTVKitTests",
            dependencies: ["YouTubeTVKit"],
            resources: [.copy("Fixtures")]
        )
    ]
)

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
            url: "https://github.com/Cufee/youtube-tv-core/releases/download/v0.9.5/YouTubeTVCore-0.9.5.xcframework.zip",
            checksum: "dd150055f009592430cfc2d6a043e0c50e2b286c0001bbb4f9984ca680f07eae"
        ),
        .target(
            name: "YouTubeTVKit",
            dependencies: ["YouTubeTVCore"],
            path: "Sources/YouTubeTVKit",
            resources: [.copy("Resources/NSig")],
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

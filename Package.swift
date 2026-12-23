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
            url: "https://github.com/Cufee/youtube-tv-core/releases/download/v0.9.3/YouTubeTVCore-0.9.3.xcframework.zip",
            checksum: "0b87399bb606e4d6d804d6ec76e35913c77a6c8cdaae9f66c8c7cf871ed81b06"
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

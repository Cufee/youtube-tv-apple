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
            url: "https://github.com/Cufee/youtube-tv-core/releases/download/v0.17.3/YouTubeTVCore-0.17.3.xcframework.zip",
            checksum: "d995ed7e19db03a67e9ee5f3ce805ef1564bb719b4928b80a498572a06a9bb39"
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

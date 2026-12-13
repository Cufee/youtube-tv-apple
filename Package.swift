// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "YouTubeTVKit",
    platforms: [.tvOS(.v16), .iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "YouTubeTVKit", targets: ["YouTubeTVKit"])
    ],
    targets: [
        .target(
            name: "YouTubeTVCore",
            path: "Sources/YouTubeTVCore",
            publicHeadersPath: "include",
            linkerSettings: [
                .unsafeFlags(["-L", "$(PLUGIN_WORKDIR)") ,
                .linkedLibrary("youtube_tv_core")
            ]
        ),
        .plugin(
            name: "YouTubeTVCoreArtifact",
            capability: .buildTool()
        ),
        .target(
            name: "YouTubeTVKit",
            dependencies: ["YouTubeTVCore"],
            path: "Sources/YouTubeTVKit",
            resources: [.copy("Resources/youtube-playback.js"), .copy("Resources/NSig")],
            linkerSettings: [
                .linkedFramework("JavaScriptCore"),
                .unsafeFlags(["-L", "$(PLUGIN_WORKDIR)"), .linkedLibrary("youtube_tv_core")
            ],
            plugins: [.plugin(name: "YouTubeTVCoreArtifact")]
        ),
        .testTarget(
            name: "YouTubeTVKitTests",
            dependencies: ["YouTubeTVKit"],
            resources: [.copy("Fixtures")]
        )
    ]
)

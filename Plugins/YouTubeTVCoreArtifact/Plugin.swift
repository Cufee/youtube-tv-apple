import Foundation
import PackagePlugin

@main
struct YouTubeTVCoreArtifact: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) async throws -> [Command] {
        let directory = context.package.directory.appending(".core")
        let archive = directory.appending("YouTubeTVCore.xcframework.zip")
        let framework = directory.appending("YouTubeTVCore.xcframework")
        let url = URL(string: "https://github.com/Cufee/youtube-tv-core/releases/download/v0.6.0/YouTubeTVCore-0.6.0.xcframework.zip")!
        return [
            .prebuildCommand(
                displayName: "Download and verify YouTubeTVCore.xcframework",
                executable: .init("/usr/bin/python3"),
                arguments: [
                    context.package.directory.appending("Scripts/download_core.py").string,
                    url.absoluteString,
                    archive.string,
                    framework.string,
                    "faaa53b8169ba8d400fef084b45c897ef13338ab8112ef5fcd0fc35ca44ac531",
                ],
                outputFilesDirectory: directory
            )
        ]
    }
}

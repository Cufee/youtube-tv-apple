# youtube-tv-apple

Apple adapter for the portable [youtube-tv-core](https://github.com/Cufee/youtube-tv-core).

The package provides:

- TV device sign-in and account sessions in the Keychain.
- InnerTube catalog and player requests over `URLSession`.
- JavaScriptCore execution for the n-parameter solver and playback extension.
- Playback preparation with deduplication and short-lived caching.
- Generated HLS through `AVAssetResourceLoader`, including separate video/audio streams,
  language tracks, and MP4 `sidx` fragments.
- An opaque playable-asset handle with an explicit ownership boundary.

It contains no consumer UI or application policy. Portable protocol code lives in
`youtube-tv-core`; Go and other hosts use its C ABI instead of this package.

## Installation

Add the package and import `YouTubeTVKit`:

```swift
import YouTubeTVKit

let client = YouTubeTV.client()
let playback = try await client.playback(videoID: videoID)
let asset = try playback.makeAVAsset()
```

Keep `playback` alive for as long as its generated asset is in use. The playback value retains the
resource loader, so no global registry is required.

## Optional preloading

```swift
await client.prepare(videoID: videoID) // schedules work; does not wait for the network
let playback = try await client.playback(videoID: videoID)
```

`prepare` shares in-flight work and completed results with `playback`. It is only a latency hint;
callers do not manage the cache.

## Rust binary distribution

The Rust static library is downloaded from a versioned `youtube-tv-core` release and verified
against a pinned SHA-256. It is not committed to this repository. `Scripts/fetch_core.sh` uses the
GitHub CLI for private release downloads; `GH_TOKEN` or `GITHUB_TOKEN` must have read access to the
release. The script writes the platform-appropriate library to the consumer's build directory.

Run `Scripts/fetch_core.sh` before a direct `swift build`, or let the consumer's pre-build phase run
it. `Package.swift` contains only the small C system module, not the Rust implementation.

## Tests

```sh
swift test
```

Tests use scripted transports and loopback servers; no account credentials are required. Live
network tests are opt-in.

## Platform support

tvOS 16+, iOS 16+, and macOS 13+ on Apple Silicon. Codec support depends on the device and selected
player backend; this package does not promise that every device can decode VP9 or AV1.

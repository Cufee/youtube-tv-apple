# youtube-tv-apple

Apple adapter for the portable [youtube-tv-core](https://github.com/Cufee/youtube-tv-core).

This package owns Apple-only authentication storage, URLSession transport, JavaScriptCore,
AVFoundation playback assets, and generated HLS presentation. It contains no consumer UI or
application policy. The portable protocol implementation lives in `youtube-tv-core`; Go and other
hosts use its C ABI instead of this package.

```swift
import YouTubeTVKit

let client = YouTubeTV.client()
let playback = try await client.playback(videoID: videoID)
let asset = try playback.makeAVAsset()
```

The XCFramework is downloaded from a versioned `youtube-tv-core` release and verified against a
pinned SHA-256 by `Scripts/fetch_core.sh`. It is not committed to this repository. Run that script
before `swift build`, or let the consumer's pre-build phase run it.

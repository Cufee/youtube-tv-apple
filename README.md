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

The XCFramework is a build artifact of `youtube-tv-core`; update it from that repository's build
script rather than editing it here.

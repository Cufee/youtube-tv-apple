# youtube-tv-apple

Apple adapter for the portable [youtube-tv-core](https://github.com/Cufee/youtube-tv-core).

The package provides:

- TV device sign-in and account sessions in the Keychain, or in private files (`sessionDirectory`)
  for Mac apps signed without a developer team.
- Core player resolution with an optional account credential and no separate anonymous workflow.
- Core control calls for catalog, account actions, and watch reports.
- JavaScriptCore execution only for player-script challenges.
- Playback preparation with deduplication and short-lived caching.
- HLS delivery from Core's local HTTP server for eligible separate MP4 streams.
- `AVAssetResourceLoader` fallback for generated HLS when Core supplies no manifest.
- An opaque playable-asset handle with an explicit ownership boundary.

It contains no consumer UI or application policy. Portable protocol code lives in
`youtube-tv-core`; Go and other hosts use its C ABI instead of this package.

## Installation

Add `https://github.com/Cufee/youtube-tv-apple.git` in Xcode and link the `YouTubeTVKit` product.
For SwiftPM, add `.package(url: "https://github.com/Cufee/youtube-tv-apple.git", from: "0.6.15")`
and `.product(name: "YouTubeTVKit", package: "youtube-tv-apple")` to your target's dependencies.

```swift
import YouTubeTVKit

let client = YouTubeTV.client()
let playback = try await client.playback(videoID: videoID)
let asset = try playback.makeAVAsset()
```

Use `makeAVAsset()` for both local and remote manifests. A loopback URL works only in the
running app. Don't save or share it. Keep `playback` alive while playing so it retains any
fallback resource loader. After `playback.expiresAt`, resolve again before starting a new
session. You don't need to interrupt a video that's already playing.

Reuse your `AVPlayer` and attach `AVPlayerItem(asset: asset)` as soon as you know which stream
to play. If you only need variants for the quality menu, load them from the same asset while
playback starts. Wait for them first if they determine which stream the viewer can play.

## Metadata and cards

The same client works signed in and signed out. Use an 11-character video ID or a channel ID
starting with `UC` followed by 22 characters. A video refusal is a record with an `availability`
status and optional reason. Use `video.isPrivate` to distinguish a private video from a generic
sign-in, age or bot check. Transport failures and invalid inputs throw.

```swift
let video = try await client.videoMetadata(id: videoID)
let header = try await client.channelMetadata(id: channelID)
let home = try await client.channel(id: channelID)
let uploads = try await client.uploads(id: channelID)
if let token = uploads.continuation {
    let next = try await client.uploads(id: channelID, continuation: token)
    print(next.cards.count)
}
let details = try await client.video(id: videoID) // rating, subscription and related page
let related = details.relatedCards
```

`uploads.cards` follows the public Videos tab, newest first, even when signed in. It excludes
the separate Shorts tab. Start at page one when upgrading from the mixed uploads playlist in
0.6.9 or 0.6.10. Pass a continuation only to `uploads` for the same channel. A nil continuation
means the last page. `home.page`
and the legacy `home.uploadCards` include curated Home shelves and recommendations.

Swift passes `parts` and the supplied pages to Core. See the
[Core README](https://github.com/Cufee/youtube-tv-core/blob/v0.10.9/core/README.md#control-api)
for source selection and fallback rules and the
[C header](https://github.com/Cufee/youtube-tv-core/blob/v0.10.9/core/include/youtube_tv_core.h)
for the underlying entry points. During playback,
`playback.metadata` reads the same player answer locally. Use `metadata?.storyboard` for expanded
sheets and `metadata?.chapters` for sprite crops. A missing duration does not remove chapters.
When `storyboard.intervalSeconds` is zero, the sheets are available but their timing is unknown.
Only select a frame by playback time when the interval is positive.
`publishedDate` preserves a date without inventing a time. Use `contentKind.kind` and `.source`
as supplied, including `unknown` when no signal exists.

Header metadata includes `thumbnails` (avatars), `banner`, `handle` and `subscriberLabel` when
available. Use `home.page` and `details.related` for Home and related video sections and pagination.

## Feed video kinds

`homeFeed()` and `loadMore(_:)` expose Core's `contentKind` on each `YouTubeTVVideo` without
fetching video details. `isMovie` is true only for `kind == "movie"`. Episodes and unclassified
videos stay visible. Filter after merging pages: `appendingUniqueVideos(_:)` keeps the original
position and watch state when a later copy identifies a movie.

```swift
var page = try await client.homeFeed()
if let cursor = page.continuation {
    page = page.appendingUniqueVideos(try await client.loadMore(cursor))
}
let visible = page.videos.filter { !$0.isMovie }
let fixture = YouTubeTVVideo(id: "movie000001", title: "Example", contentKind: .init(kind: "movie"))
```

## Offline replay

These methods parse supplied JSON (`Data`) and optional HTML (`String`) without a session or
network request. Omit `html` to read only the JSON.

```swift
let video = try await client.parseVideo(json: playerData, html: watchHTML, videoID: videoID)
let channel = try await client.parseChannel(channelID: channelID, json: browseData, html: channelHTML)
let cards = try await client.parseCards(json: browseData) // also accepts search and next
let avatar = cards.first?.ownerAvatar?.url
```

For `parseChannel`, pass a TV browse response or the web page's `ytInitialData` object as
`json:`. Core checks the TV header first, then the web header, then the page in `html:`.

Scripted clients can keep the original cards alongside their sections. Omit the card argument
for an empty array. Both arrays are read-only outside the package.

```swift
let home = YouTubeTVChannelPage(channel: owner, page: videos, uploadCards: cards)
let uploads = YouTubeTVUploadsPage(channelID: owner.id, cards: uploadCards)
let related = try await client.parseCards(json: nextData)
let details = YouTubeTVVideoDetails(videoID: videoID, title: title, related: suggestions, relatedCards: related)
```

For isolated replay, use these methods on a scripted `YouTubeTVClient`. Keep HTTPS artwork URLs
and positive dimensions in the input. Map the parsed URLs to local assets before loading them,
reject unmapped URLs and preserve sprite crops.

## Playback failures

Call `playback` once, whether signed in or out. Core tries public playback first. The player
opens public media directly, so media transport failures can occur after `playback` returns.
Core tries an available account credential if the video requires one or the public player
request returns HTTP 403, 429 or 5xx. Only the account route checks the media address
before returning it and retries transient refusals for up to 20 seconds.
The optional diagnostic callback reports the probe's attempt count.

```swift
let playback = try await client.playback(videoID: videoID) { failure in
    print(failure.stage.rawValue, failure.category.rawValue, failure.httpStatus as Any)
}
```

The synchronous `@Sendable` callback runs once per failed caller before the usual error is
thrown, even when callers share an in-flight preparation. Cancellation does not trigger it.
`YouTubeTVPlaybackFailure` contains only closed categories, flags, counts and numeric status.
`nil` means unobserved. `authenticated` describes the selected answer after fallback. Compare
`formatCount`, `directCount` and `cipherOnlyCount` with `resolvedCount` to see where streams
were lost. A `mediaProbe` failure can include the HTTP status of the rejected media request.
Log the report rather than the thrown error, which may contain server text.

## Optional preloading

```swift
await client.prepare(videoID: videoID) // schedules work; does not wait for the network
let playback = try await client.playback(videoID: videoID)
```

`prepare` shares in-flight work and completed results with `playback`. It is only a latency hint;
callers do not manage the cache.

## Rust binary distribution

SwiftPM downloads the versioned XCFramework from a public `youtube-tv-core` release and verifies
its SHA-256. No download script, credentials, or pre-build phase is required; adding this package
is sufficient. The binary is not committed to this repository.

Keep the package resource bundle in your app. It contains the [license notices](Sources/YouTubeTVKit/Resources/Notices)
alongside the scripts.

## Tests

```sh
swift test
```

Tests use scripted transports and loopback servers; no account credentials are required. Live
network tests are opt-in.

`YouTubeTV.client(_:)` is a live client. For loopback tests set `authBaseURL` to the OAuth root
and `apiBaseURL` to the fixture root followed by `/youtubei/v1`. Swift uses the API path as given.
As of 0.5.0, Core sends authenticated requests to the same site, appending `/youtubei/v1` if
absent. The site also serves watch reports, TV pages and player scripts. Use trusted endpoints and a unique
`keychainServiceName` so tests cannot send saved credentials. `urlSession` controls only Swift
requests. Media URLs in responses and redirects can still point elsewhere.

## Platform support

The package supports tvOS 16+, iOS 16+, and macOS 13+ on Apple Silicon. The tvOS and iOS
simulator builds include arm64 and x86_64. Codec support depends on the device and selected
player backend; this package does not promise that every device can decode VP9 or AV1.

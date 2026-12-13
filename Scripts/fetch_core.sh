#!/bin/zsh
set -e
cd "$(dirname "$0")/.."
exec /usr/bin/python3 Scripts/download_core.py \
  "https://github.com/Cufee/youtube-tv-core/releases/download/v0.6.0/YouTubeTVCore-0.6.0.xcframework.zip" \
  "$PWD/.core/YouTubeTVCore.xcframework.zip" \
  "$PWD/.core/YouTubeTVCore.xcframework" \
  "faaa53b8169ba8d400fef084b45c897ef13338ab8112ef5fcd0fc35ca44ac531"

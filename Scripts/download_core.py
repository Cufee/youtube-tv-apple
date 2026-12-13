import hashlib
import os
import shutil
import subprocess
import sys
import zipfile

url, archive, framework, expected = sys.argv[1:]
output_directory = os.environ.get("TARGET_BUILD_DIR") or os.path.dirname(archive)
os.makedirs(output_directory, exist_ok=True)
os.makedirs(os.path.dirname(archive), exist_ok=True)
# The framework and its per-platform libraries are linked from this package-local directory.

if not os.path.exists(archive):
    command = ["/usr/bin/curl", "--fail", "--location", "--retry", "3", "--output", archive]
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token:
        command += ["--header", f"Authorization: Bearer {token}"]
    subprocess.run(command + [url], check=True)
actual = hashlib.sha256(open(archive, "rb").read()).hexdigest()
if actual != expected:
    raise SystemExit(f"YouTubeTVCore checksum mismatch: {actual} != {expected}")
if not os.path.isdir(framework):
    with zipfile.ZipFile(archive) as bundle:
        bundle.extractall(os.path.dirname(framework))

# Keep one stable library name per Apple platform for the module map's link directive.
import platform as host_platform
import shutil
for slice_name, destination in [
    ("ios-arm64", "libyoutube_tv_core_ios.a"),
    ("ios-arm64-simulator", "libyoutube_tv_core_sim.a"),
    ("tvos-arm64", "libyoutube_tv_core_tvos.a"),
    ("tvos-arm64-simulator", "libyoutube_tv_core_tvos_sim.a"),
    ("macos-arm64", "libyoutube_tv_core_macos.a"),
]:
    source = os.path.join(framework, slice_name, "libyoutube_tv_core.a")
    if os.path.exists(source):
        shutil.copyfile(source, os.path.join(output_directory, destination))

# Select the slice for the current build. The system module links this stable filename.
import os as _os
_platform = _os.environ.get("PLATFORM_NAME", "macosx")
_slice = {
    "iphoneos": "ios-arm64",
    "iphonesimulator": "ios-arm64-simulator",
    "appletvos": "tvos-arm64",
    "appletvsimulator": "tvos-arm64-simulator",
    "macosx": "macos-arm64",
}.get(_platform, "macos-arm64")
_selected = os.path.join(framework, _slice, "libyoutube_tv_core.a")
if os.path.exists(_selected):
    shutil.copyfile(_selected, os.path.join(output_directory, "libyoutube_tv_core.a"))

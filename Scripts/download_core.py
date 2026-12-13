import hashlib
import os
import shutil
import subprocess
import sys
import zipfile

url, archive, framework, expected = sys.argv[1:]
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

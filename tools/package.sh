#!/bin/sh
# Release packaging, from any machine with zig, the myzig CLI and makensis:
#
#     tools/package.sh [out-dir]          # default: release/
#
# Runs `myzig build --platform windows --arch x86_64` (which runs
# tools/bundle-service.sh, so MyExplorerIndexService.exe sits next to
# MyExplorer.exe in the zip and the NSIS installer) and lays out the release
# assets under VeloFiles-style names:
#
#   MyExplorer-v<ver>-windows-x64-setup.exe   installer
#   MyExplorer-<ver>-windows-x86_64.zip       portable zip (MyExplorer/MyExplorer.exe + service)
#   myexplorer-<ver>-windows-x86_64.exe       the signed in-app update payload
#   update-windows-x86_64.json, latest.json   updater manifest (latest.json is a copy)
#   SHA256SUMS.txt
#
# Environment: MYZIG (the CLI, default `myzig`), ZIG, and
# MYZIG_UPDATER_PRIVATE_KEY (the update signing key; without it no update
# payload or manifest is made, with a warning from the CLI).
set -eu
cd "$(dirname "$0")/.."
out="${1:-release}"
MYZIG="${MYZIG:-myzig}"
version=$(sed -n 's/^ *\.version = "\(.*\)",.*/\1/p' build.zig.zon)
[ -n "$version" ] || { echo "no .version in build.zig.zon" >&2; exit 1; }

"$MYZIG" build --platform windows --arch x86_64 --out dist
d=dist/windows-x86_64

rm -rf "$out"
mkdir -p "$out"
cp "$d/myexplorer-setup-$version-x86_64.exe" "$out/MyExplorer-v$version-windows-x64-setup.exe"
cp "$d/myexplorer-portable-$version-x86_64.zip" "$out/MyExplorer-$version-windows-x86_64.zip"
if [ -f "$d/update-windows-x86_64.json" ]; then
  cp "$d/myexplorer-$version-windows-x86_64.exe" "$out/"
  cp "$d/update-windows-x86_64.json" "$out/"
  cp "$d/update-windows-x86_64.json" "$out/latest.json"
else
  echo "warning: no update manifest (MYZIG_UPDATER_PRIVATE_KEY not set?)" >&2
fi

# Both packages must carry the index service.
unzip -l "$out/MyExplorer-$version-windows-x86_64.zip" | grep -q MyExplorerIndexService.exe ||
  { echo "the zip lacks MyExplorerIndexService.exe" >&2; exit 1; }

(cd "$out" && : > SHA256SUMS.txt && for f in *; do
  [ "$f" = SHA256SUMS.txt ] || sha256sum "$f" >> SHA256SUMS.txt
done)
ls -l "$out"

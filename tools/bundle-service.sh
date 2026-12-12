#!/bin/sh
# Builds MyExplorerIndexService.exe and puts it in resources/, where
# `myzig build` picks up everything but the icon and ships it beside
# MyExplorer.exe (zip and NSIS installer). Run by myzig.zon's build_command;
# runs on Linux, macOS and Windows (Git Bash). ZIG names the compiler.
set -eu
cd "$(dirname "$0")/.."
ZIG="${ZIG:-zig}"
prefix=.myzig/service
rm -rf "$prefix"
"$ZIG" build --prefix "$prefix" -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSmall -Dstrip=true
mkdir -p resources
cp "$prefix/bin/MyExplorerIndexService.exe" resources/MyExplorerIndexService.exe
echo "bundled resources/MyExplorerIndexService.exe"

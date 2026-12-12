# MyExplorer

A fast, native file explorer for Windows 10/11, written in Zig on
[myzig](https://github.com/hunghg255/myzig): native UI drawn on the GPU
(Direct3D 11), no webview, no JavaScript, a single small binary.

A full rewrite of [VeloFiles](https://github.com/shixiaozhong/VeloFiles)
(NSH + Rust), aiming at feature parity: tabs and multi-window, dual pane,
File Shelf, Git status overlays, cloud drives and WSL, Quick Look (code,
Markdown, images, PDF, 3D models), virtual archives, DiskTree, and a
zero-UAC NTFS full-disk search service.

## Build

```sh
git clone --recursive <this repo>
zig build -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSmall
zig build test
```

Requires Zig 0.17.0. See [CLAUDE.md](CLAUDE.md) for the layout and rules,
and [docs/port/](docs/port/) for the porting spec.

## License

MIT. Based on VeloFiles by shixiaozhong (MIT).

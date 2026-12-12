//! Quick Look's audio player over `myzig.audio`: WAV, Ogg Vorbis and MP3
//! files play inline (play / pause, back and forward 10 s, a seek bar, the
//! time, mute and volume, loop). The file opens as a stream when Play is
//! first pressed, so showing the preview reads nothing more. Other audio
//! formats (FLAC, AAC, WMA...) and files inside archives open externally.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const audio = myzig.audio;
const theme = @import("../theme.zig");
const common = @import("../widgets/common.zig");
const app = @import("../../app/app.zig");
const native_errors = @import("../../glue/native_errors.zig");
const L = @import("../../i18n/i18n.zig").L;

/// The output the engine opens: tests set `.manual` (no sound).
pub var device: @FieldType(audio.Options, "device") = .system;

/// Extensions myzig decodes.
const playable = [_][]const u8{ "wav", "wave", "mp3", "ogg", "oga" };

/// Whether `path` (a real file, not inside an archive) can play inline.
pub fn canPlay(path: []const u8) bool {
    if (app.paths.isNonDirectoryPath(path)) return false;
    const ext = std.fs.path.extension(path);
    if (ext.len < 2) return false;
    for (playable) |p| if (std.ascii.eqlIgnoreCase(ext[1..], p)) return true;
    return false;
}

pub const Audio = struct {
    engine: ?*audio.Engine = null,
    player: ?audio.Player = null,
    /// Why the file could not open (shown instead of the controls).
    failed: ?anyerror = null,
    volume: f32 = 0.8,
    muted: bool = false,
    loop: bool = false,
    /// The seek bar while it is dragged, in seconds.
    seek_pos: f32 = 0,
    seeking: bool = false,

    /// Stops and lets the player go (another entry, or Quick Look closed).
    pub fn stop(a: *Audio) void {
        if (a.player) |p| {
            p.stop();
            p.release();
        }
        a.player = null;
        a.failed = null;
        a.seeking = false;
        a.seek_pos = 0;
    }

    pub fn deinit(a: *Audio) void {
        a.stop();
        if (a.engine) |e| e.destroy();
        a.engine = null;
    }

    pub fn playing(a: *const Audio) bool {
        return if (a.player) |p| p.playing() else false;
    }

    /// Play, opening `path` on first use; pause when playing.
    pub fn toggle(a: *Audio, gpa: std.mem.Allocator, io: std.Io, path: []const u8) void {
        if (a.player) |p| {
            if (p.playing()) p.pause() else p.play();
            return;
        }
        const e = a.engine orelse blk: {
            const created = audio.Engine.create(gpa, io, .{ .device = device }) catch |err| {
                a.failed = err;
                return;
            };
            a.engine = created;
            break :blk created;
        };
        const p = e.openStream(path) catch |err| {
            a.failed = err;
            return;
        };
        a.player = p;
        a.apply();
        p.play();
    }

    /// Volume, mute and loop onto the player.
    fn apply(a: *Audio) void {
        const p = a.player orelse return;
        _ = p.setVolume(if (a.muted) 0 else a.volume).setLoop(a.loop);
    }

    pub fn skip(a: *Audio, seconds: f64) void {
        const p = a.player orelse return;
        const d = p.duration() orelse std.math.floatMax(f64);
        p.seek(std.math.clamp(p.position() + seconds, 0, d));
    }
};

fn clock(c: *ui.Context, seconds: f64) []const u8 {
    const s: u64 = @intFromFloat(@max(0, seconds));
    if (s >= 3600) return c.print("{d}:{d:0>2}:{d:0>2}", .{ s / 3600, s / 60 % 60, s % 60 });
    return c.print("{d}:{d:0>2}", .{ s / 60, s % 60 });
}

/// The controls under the poster.
pub fn controls(c: *ui.Context, a: *Audio, gpa: std.mem.Allocator, io: std.Io, path: []const u8) void {
    const th = c.theme;
    const sz = theme.fontSize(c, 12);
    if (a.failed) |err| {
        ui.text(c, L.quickLook.t(c, .audioError, .{ .code = native_errors.errorText(err) }), .{ .size = sz, .color = th.danger });
        return;
    }
    const pos: f64 = if (a.player) |p| p.position() else 0;
    const dur: ?f64 = if (a.player) |p| p.duration() else null;
    if (a.playing()) c.animationFrame();
    _ = c.open(.{ .direction = .row, .gap = 6, .align_items = .center, .padding = .xy(10, 6), .radius = 10, .background = th.surface, .border = th.border }, "ql-audio");
    defer c.end();
    const on = a.playing();
    if (common.iconButton(c, if (on) "pause" else "play", .{ .size = 30, .icon_size = 16, .label = if (on) L.quickLook.text(.pause) else L.quickLook.text(.play), .key = "ql-audio-play" }).clicked) a.toggle(gpa, io, path);
    if (common.iconButton(c, "rotate-ccw", .{ .size = 26, .icon_size = 14, .label = L.quickLook.text(.seekBack10), .disabled = a.player == null, .key = "ql-audio-back" }).clicked) a.skip(-10);
    if (common.iconButton(c, "rotate-cw", .{ .size = 26, .icon_size = 14, .label = L.quickLook.text(.seekForward10), .disabled = a.player == null, .key = "ql-audio-fwd" }).clicked) a.skip(10);
    ui.text(c, clock(c, if (a.seeking) a.seek_pos else pos), .{ .size = sz, .color = th.muted });
    // The seek bar: dragged, it moves on release.
    const max: f32 = @floatCast(dur orelse 0);
    if (!a.seeking) a.seek_pos = @floatCast(pos);
    var held = false;
    _ = ui.slider(c, &a.seek_pos, .{ .min = 0, .max = @max(max, 0.001), .width = .{ .px = 220 }, .label = L.quickLook.text(.playbackPosition), .held = &held });
    if (a.seeking and !held) if (a.player) |p| p.seek(a.seek_pos);
    a.seeking = held and a.player != null and max > 0;
    ui.text(c, if (dur) |d| clock(c, d) else "--:--", .{ .size = sz, .color = th.muted });
    if (common.iconButton(c, if (a.muted) "volume-x" else "volume-2", .{ .size = 26, .icon_size = 14, .selected = a.muted, .label = if (a.muted) L.quickLook.text(.unmuteAudio) else L.quickLook.text(.muteAudio), .key = "ql-audio-mute" }).clicked) {
        a.muted = !a.muted;
        a.apply();
    }
    if (ui.slider(c, &a.volume, .{ .min = 0, .max = 1, .width = .{ .px = 80 }, .label = L.quickLook.text(.volume) })) {
        a.muted = false;
        a.apply();
    }
    if (common.iconButton(c, "repeat", .{ .size = 26, .icon_size = 14, .selected = a.loop, .label = if (a.loop) L.quickLook.text(.loopOn) else L.quickLook.text(.loopOff), .key = "ql-audio-loop" }).clicked) {
        a.loop = !a.loop;
        a.apply();
    }
}

test "which files play inline" {
    try std.testing.expect(canPlay("C:\\music\\a.MP3"));
    try std.testing.expect(canPlay("/x/b.wav"));
    try std.testing.expect(canPlay("/x/c.ogg"));
    try std.testing.expect(!canPlay("/x/d.flac"));
    try std.testing.expect(!canPlay("/x/e.m4a"));
    try std.testing.expect(!canPlay("/x/noext"));
}

test "a WAV plays, pauses, seeks and loops on a manual engine" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // One second of silence at 8 kHz, mono, 16 bits.
    var samples: [8000]f32 = @splat(0);
    var buf: [64 * 1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try audio.wav.write(&w, &samples, 8000, 1, .pcm16);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.wav", .data = w.buffered() });
    const path = try tmp.dir.realPathFileAlloc(io, "a.wav", gpa);
    defer gpa.free(path);

    const saved = device;
    device = .manual;
    defer device = saved;
    var a: Audio = .{};
    defer a.deinit();
    a.toggle(gpa, io, path);
    try std.testing.expect(a.failed == null);
    try std.testing.expect(a.playing());
    try std.testing.expectApproxEqAbs(@as(f64, 1), a.player.?.duration().?, 0.01);
    a.skip(0.5);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), a.player.?.position(), 0.05);
    a.toggle(gpa, io, path);
    try std.testing.expect(!a.playing());
    a.loop = true;
    a.apply();
    a.stop();
    try std.testing.expect(a.player == null);
}

test "a missing file reports instead of playing" {
    const saved = device;
    device = .manual;
    defer device = saved;
    var a: Audio = .{};
    defer a.deinit();
    a.toggle(std.testing.allocator, std.testing.io, "/nonexistent/x.mp3");
    try std.testing.expect(!canPlay(app.paths.archive_prefix ++ "x.zip/a.mp3"));
    try std.testing.expect(a.failed != null);
    try std.testing.expect(!a.playing());
}

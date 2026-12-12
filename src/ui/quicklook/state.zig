//! What a Quick Look view keeps between frames: the entry it shows, the
//! preview being read for it on a worker (core/preview `Task`), and per
//! kind of preview the code editor, the Markdown state, the picture's
//! zoom, the PDF page and the 3D camera.
//!
//! The state must stay where it is while a preview is being read (the
//! worker hands the result to its address): keep it in a window's
//! long-lived struct, not on the stack of a frame.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const preview = @import("../../core/preview/preview.zig");
const fs = @import("../../core/fs/fs.zig");
const pixels = @import("pixels.zig");
const raster = @import("raster.zig");
const audio_player = @import("audio_player.zig");

const Allocator = std.mem.Allocator;

pub const State = struct {
    gpa: Allocator,
    io: std.Io,
    opts: preview.Options,
    /// A details pane's preview (small pictures, the first 8 KB of text).
    compact: bool,
    /// The entry's path the preview is for (owned).
    path: ?[]u8 = null,
    modified_ms: i64 = 0,
    task: ?*preview.Task = null,
    loading: bool = false,
    result: ?preview.Preview = null,
    failure: ?anyerror = null,
    editor: ?ui.CodeEditor = null,
    md: ?ui.Markdown = null,
    wrap: bool = false,
    /// The picture's zoom: 1 fits it.
    zoom: f32 = 1,
    /// The PDF page shown, its page being rendered and its pixels.
    page: u32 = 0,
    page_task: ?*preview.Task = null,
    page_loading: bool = false,
    page_result: ?preview.Preview = null,
    /// The 3D viewer.
    camera: raster.Camera = .{},
    wireframe: bool = false,
    grid: bool = true,
    /// Shows the 3MF's embedded thumbnail instead of the 3D view.
    show_thumbnail: bool = false,
    drag_from: ?ui.Point = null,
    drag_pan: bool = false,
    /// What the 3D picture was last drawn for, and its pixels.
    model_hash: u64 = 0,
    model_px: []u8 = &.{},
    model_size: [2]u32 = .{ 0, 0 },
    /// The atlas's pictures: the image (or poster, page, thumbnail), the 3D view.
    dialog: ui.OverlayState = .{},
    picture: pixels.Slot = .{ .key = 0 },
    render: pixels.Slot = .{ .key = 0 },
    /// The inline audio player (Quick Look only).
    audio: audio_player.Audio = .{},

    /// Quick Look's state: whole previews (512 KB of text, pages 1200 wide).
    pub fn init(gpa: Allocator, io: std.Io) State {
        return .{ .gpa = gpa, .io = io, .opts = .{}, .compact = false };
    }

    /// A details pane's state: the first 8 KB of text, smaller pages.
    pub fn initPanel(gpa: Allocator, io: std.Io) State {
        return .{ .gpa = gpa, .io = io, .opts = .{ .max_text_bytes = 8 * 1024, .pdf_width = 600 }, .compact = true };
    }

    pub fn deinit(s: *State) void {
        s.clear();
        s.audio.deinit();
        s.* = undefined;
    }

    /// Lets the atlas's pictures go (call with the window's context before
    /// `deinit`, or when the view is hidden, to free their pixels now).
    pub fn release(s: *State, c: *ui.Context) void {
        s.slots();
        s.picture.release(c);
        s.render.release(c);
    }

    fn slots(s: *State) void {
        if (s.picture.key == 0) s.picture = .of(s, 0);
        if (s.render.key == 0) s.render = .of(s, 1);
    }

    /// Shows `entry`: reads its preview unless it is the one shown (same
    /// path, same modification time).
    pub fn sync(s: *State, entry: fs.FileEntry) void {
        s.slots();
        if (s.path) |p| if (std.mem.eql(u8, p, entry.path) and s.modified_ms == entry.modified_ms) return;
        s.clear();
        s.path = s.gpa.dupe(u8, entry.path) catch {
            s.failure = error.OutOfMemory;
            return;
        };
        s.modified_ms = entry.modified_ms;
        s.loading = true;
        // Without worker threads (tests) the task runs, and is delivered, now.
        const t = preview.Task.start(s.gpa, s.io, entry.path, .{ .inspect = s.opts }, s, delivered) catch |e| {
            s.loading = false;
            s.failure = e;
            return;
        };
        if (s.loading) s.task = t;
    }

    /// Forgets the entry: the next `sync` reads again.
    pub fn clear(s: *State) void {
        s.audio.stop();
        if (s.task) |t| t.abandon();
        if (s.page_task) |t| t.abandon();
        s.task = null;
        s.page_task = null;
        s.loading = false;
        s.page_loading = false;
        if (s.result) |*r| r.deinit();
        if (s.page_result) |*r| r.deinit();
        s.result = null;
        s.page_result = null;
        s.failure = null;
        if (s.editor) |*e| e.deinit();
        if (s.md) |*m| m.deinit();
        s.editor = null;
        s.md = null;
        if (s.path) |p| s.gpa.free(p);
        s.path = null;
        s.gpa.free(s.model_px);
        s.model_px = &.{};
        s.model_hash = 0;
        s.zoom = 1;
        s.page = 0;
        s.camera = .{};
        s.show_thumbnail = false;
        s.drag_from = null;
        s.picture.changed();
        s.render.changed();
    }

    fn delivered(owner: *anyopaque, t: *preview.Task) void {
        const s: *State = @ptrCast(@alignCast(owner));
        s.task = null;
        s.loading = false;
        s.result = t.take() catch |e| {
            s.failure = e;
            return;
        };
        s.prepare();
    }

    /// Readies the views of the preview just read.
    fn prepare(s: *State) void {
        const p = &(s.result orelse return);
        s.picture.changed();
        switch (p.mode) {
            .code, .text => if (!s.compact) {
                var ed = ui.CodeEditor.init(s.gpa, p.content, if (s.path) |path| std.fs.path.basename(path) else null);
                ed.read_only = true;
                if (ed.syntax.language == null and p.language.len > 0) ed.setLanguage(p.language);
                s.editor = ed;
            },
            .markdown => if (!s.compact) {
                s.md = ui.Markdown.init(s.gpa);
            },
            .model3d => {
                s.camera = .{};
                s.show_thumbnail = false;
            },
            .pdf => if (p.pdf) |pg| {
                s.page = pg.page_index;
            },
            else => {},
        }
    }

    /// Shows PDF page `index` (from 0), rendering it on a worker.
    pub fn goToPage(s: *State, index: u32) void {
        const p = s.result orelse return;
        const pg = p.pdf orelse return;
        if (index >= pg.page_count or index == s.page) return;
        if (s.page_task) |t| t.abandon();
        s.page_task = null;
        s.page = index;
        s.page_loading = true;
        const path = s.path orelse return;
        const t = preview.Task.start(s.gpa, s.io, path, .{ .pdf_page = .{ .index = index, .width = s.opts.pdf_width } }, s, pageDelivered) catch {
            s.page_loading = false;
            return;
        };
        if (s.page_loading) s.page_task = t;
    }

    fn pageDelivered(owner: *anyopaque, t: *preview.Task) void {
        const s: *State = @ptrCast(@alignCast(owner));
        s.page_task = null;
        s.page_loading = false;
        const r = t.take() catch return;
        if (s.page_result) |*old| old.deinit();
        s.page_result = r;
        s.picture.changed();
    }

    /// The PDF page shown: the one rendered last, else the first.
    pub fn pdfPage(s: *const State) ?preview.PdfPage {
        if (s.page_result) |r| if (r.pdf) |pg| return pg;
        const r = s.result orelse return null;
        return r.pdf;
    }

    pub fn ready(s: *const State) ?*const preview.Preview {
        return if (s.result) |*r| r else null;
    }
};

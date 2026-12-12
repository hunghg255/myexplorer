//! Loading and saving the app's settings through `persist.Store` in the
//! config dir (`myzig.appPath(.config)`): prefs, folder layouts, tags and
//! the primary window's tab session. Failures are logged and ignored: a
//! broken file never stops the app.
const std = @import("std");
const app = @import("../app/app.zig");
const Explorer = @import("explorer.zig").Explorer;
const Win = @import("window.zig").Win;
const persist = app.persist;
const log = std.log.scoped(.persistence);

fn store(ex: *Explorer) ?persist.Store {
    const d = ex.config_dir orelse return null;
    return .{ .io = ex.io, .dir = d };
}

fn read(ex: *Explorer, key: []const u8) ?[]u8 {
    const s = store(ex) orelse return null;
    return s.read(ex.gpa, key) catch |e| {
        log.warn("reading {s}: {s}", .{ key, @errorName(e) });
        return null;
    };
}

/// Loads prefs, layouts, tags and keeps the session text for the primary window.
pub fn load(ex: *Explorer) void {
    const gpa = ex.gpa;
    if (read(ex, persist.keys.prefs)) |t| {
        defer gpa.free(t);
        persist.loadPrefs(&ex.prefs, t) catch {};
        ex.prefs.dirty = false;
    }
    if (read(ex, persist.keys.folder_layouts)) |t| {
        defer gpa.free(t);
        persist.loadLayouts(&ex.layouts, t) catch {};
        ex.layouts.dirty = false;
    }
    if (read(ex, persist.keys.tags)) |t| {
        defer gpa.free(t);
        ex.tags.load(t) catch {};
    }
    ex.session_text = read(ex, persist.keys.session);
}

fn write(ex: *Explorer, key: []const u8, data: []const u8) void {
    const s = store(ex) orelse return;
    s.write(key, data) catch |e| log.warn("writing {s}: {s}", .{ key, @errorName(e) });
}

/// Writes what is dirty.
pub fn save(ex: *Explorer) void {
    if (store(ex) == null) return;
    const gpa = ex.gpa;
    if (ex.prefs.dirty) if (persist.savePrefs(gpa, &ex.prefs)) |t| {
        defer gpa.free(t);
        write(ex, persist.keys.prefs, t);
        ex.prefs.dirty = false;
    } else |_| {};
    if (ex.layouts.dirty) if (persist.saveLayouts(gpa, &ex.layouts)) |t| {
        defer gpa.free(t);
        write(ex, persist.keys.folder_layouts, t);
        ex.layouts.dirty = false;
    } else |_| {};
    if (ex.tags.dirty) if (ex.tags.save(gpa)) |t| {
        defer gpa.free(t);
        write(ex, persist.keys.tags, t);
        ex.tags.dirty = false;
    } else |_| {};
}

fn apply(ex: *Explorer, w: app.session.Write) void {
    switch (w) {
        .skip => {},
        .remove => if (store(ex)) |s| s.remove(persist.keys.session) catch {},
        .text => |t| {
            defer ex.gpa.free(t);
            write(ex, persist.keys.session, t);
        },
    }
}

/// The debounced session save of a primary window.
pub fn saveSession(ex: *Explorer, w: *Win) void {
    if (store(ex) == null) return;
    const wr = app.session.pendingWrite(ex.gpa, &w.tabs) catch return;
    apply(ex, wr);
}

/// On close / quit.
pub fn flushSession(ex: *Explorer, w: *Win) void {
    const wr = (app.session.flush(ex.gpa, &w.tabs) catch return) orelse return;
    if (store(ex) == null) {
        if (wr == .text) ex.gpa.free(wr.text);
        return;
    }
    apply(ex, wr);
}

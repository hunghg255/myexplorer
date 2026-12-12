//! The index service's pipe protocol (Rust `service_ipc.rs`): one request
//! and one response per connection, UTF-8 JSON terminated by "\n".
//!
//!     {"cmd":"status"}
//!     {"cmd":"heartbeat","idle":false}          idle defaults to false
//!     {"cmd":"set_idle","idle":true}
//!     {"cmd":"rebuild","include_drives":["C"]}  include_drives defaults to []
//!     {"cmd":"search","query":"..","scope":"all","current_dir":"..","limit":50}
//!
//!     {"kind":"status","state":"ready","indexed_files":1,"indexed_volumes":["C:\\"],
//!      "scan_ms":820.5,"usn_watching":true,"error":null,"service_version":"0.5.0"}
//!     {"kind":"search","items":[{"id","kind","name","path","parent_dir","extension","score"}],
//!      "elapsed_ms":1.25,"total_indexed":1}
//!     {"kind":"ack","message":"ok"}   {"kind":"error","message":".."}
const std = @import("std");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// Responses larger than this are rejected by the client.
pub const max_response = 8 * 1024 * 1024;

pub const Request = union(enum) {
    status,
    heartbeat: struct { idle: bool = false },
    set_idle: struct { idle: bool },
    rebuild: struct { include_drives: []const []const u8 = &.{} },
    search: struct { query: []const u8, scope: []const u8, current_dir: []const u8, limit: u32 },
};

pub const Status = struct {
    state: []const u8,
    indexed_files: u32,
    indexed_volumes: []const []const u8,
    scan_ms: f64,
    usn_watching: bool,
    error_message: ?[]const u8 = null,
    /// Absent from old services.
    service_version: ?[]const u8 = null,
};

pub const Response = union(enum) {
    status: Status,
    search: struct { items: []const types.SearchHit, elapsed_ms: f64, total_indexed: u32 },
    ack: []const u8,
    err: []const u8,
};

const Out = struct {
    aw: std.Io.Writer.Allocating,
    w: std.json.Stringify,

    fn kv(o: *Out, key: []const u8, v: anytype) !void {
        try o.w.objectField(key);
        try o.w.write(v);
    }
};

fn begin(o: *Out, gpa: Allocator) void {
    o.aw = .init(gpa);
    o.w = .{ .writer = &o.aw.writer };
}

fn finish(o: *Out) Allocator.Error![]u8 {
    o.aw.writer.writeByte('\n') catch return error.OutOfMemory;
    return o.aw.toOwnedSlice();
}

/// The request as one JSON line (with "\n"); caller frees.
pub fn encodeRequest(gpa: Allocator, req: Request) Allocator.Error![]u8 {
    var o: Out = undefined;
    begin(&o, gpa);
    errdefer o.aw.deinit();
    writeRequest(&o, req) catch return error.OutOfMemory;
    return finish(&o);
}

fn writeRequest(o: *Out, req: Request) !void {
    try o.w.beginObject();
    try o.kv("cmd", @tagName(req));
    switch (req) {
        .status => {},
        .heartbeat => |h| try o.kv("idle", h.idle),
        .set_idle => |s| try o.kv("idle", s.idle),
        .rebuild => |r| try o.kv("include_drives", r.include_drives),
        .search => |s| {
            try o.kv("query", s.query);
            try o.kv("scope", s.scope);
            try o.kv("current_dir", s.current_dir);
            try o.kv("limit", s.limit);
        },
    }
    try o.w.endObject();
}

/// The response as one JSON line (with "\n"); caller frees.
pub fn encodeResponse(gpa: Allocator, resp: Response) Allocator.Error![]u8 {
    var o: Out = undefined;
    begin(&o, gpa);
    errdefer o.aw.deinit();
    writeResponse(&o, resp) catch return error.OutOfMemory;
    return finish(&o);
}

fn writeResponse(o: *Out, resp: Response) !void {
    try o.w.beginObject();
    switch (resp) {
        .status => |s| {
            try o.kv("kind", "status");
            try o.kv("state", s.state);
            try o.kv("indexed_files", s.indexed_files);
            try o.kv("indexed_volumes", s.indexed_volumes);
            try o.kv("scan_ms", s.scan_ms);
            try o.kv("usn_watching", s.usn_watching);
            try o.kv("error", s.error_message);
            try o.kv("service_version", s.service_version);
        },
        .search => |s| {
            try o.kv("kind", "search");
            try o.w.objectField("items");
            try o.w.beginArray();
            for (s.items) |h| try o.w.write(.{ .id = h.id, .kind = h.kind.name(), .name = h.name, .path = h.path, .parent_dir = h.parent_dir, .extension = h.extension, .score = h.score });
            try o.w.endArray();
            try o.kv("elapsed_ms", s.elapsed_ms);
            try o.kv("total_indexed", s.total_indexed);
        },
        .ack => |m| {
            try o.kv("kind", "ack");
            try o.kv("message", m);
        },
        .err => |m| {
            try o.kv("kind", "error");
            try o.kv("message", m);
        },
    }
    try o.w.endObject();
}

pub const DecodeError = error{ Malformed, OutOfMemory };

fn parseObject(arena: Allocator, line: []const u8) DecodeError!std.json.ObjectMap {
    const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
    if (trimmed.len == 0) return error.Malformed;
    const v = std.json.parseFromSliceLeaky(Value, arena, trimmed, .{}) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Malformed;
    if (v != .object) return error.Malformed;
    return v.object;
}

fn str(o: std.json.ObjectMap, key: []const u8) DecodeError![]const u8 {
    const v = o.get(key) orelse return error.Malformed;
    return if (v == .string) v.string else error.Malformed;
}

fn optStr(o: std.json.ObjectMap, key: []const u8) DecodeError!?[]const u8 {
    const v = o.get(key) orelse return null;
    return switch (v) {
        .null => null,
        .string => |s| s,
        else => error.Malformed,
    };
}

fn boolean(o: std.json.ObjectMap, key: []const u8, default: ?bool) DecodeError!bool {
    const v = o.get(key) orelse return default orelse error.Malformed;
    return if (v == .bool) v.bool else error.Malformed;
}

fn int(comptime T: type, o: std.json.ObjectMap, key: []const u8) DecodeError!T {
    const v = o.get(key) orelse return error.Malformed;
    return switch (v) {
        .integer => |i| std.math.cast(T, i) orelse error.Malformed,
        else => error.Malformed,
    };
}

fn float(o: std.json.ObjectMap, key: []const u8) DecodeError!f64 {
    const v = o.get(key) orelse return error.Malformed;
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => error.Malformed,
    };
}

fn strings(arena: Allocator, o: std.json.ObjectMap, key: []const u8, optional: bool) DecodeError![]const []const u8 {
    const v = o.get(key) orelse return if (optional) &.{} else error.Malformed;
    if (v != .array) return error.Malformed;
    const out = try arena.alloc([]const u8, v.array.items.len);
    for (v.array.items, out) |item, *s| s.* = if (item == .string) item.string else return error.Malformed;
    return out;
}

/// Parses one request line; strings live in `arena`.
pub fn decodeRequest(arena: Allocator, line: []const u8) DecodeError!Request {
    const o = try parseObject(arena, line);
    const cmd = try str(o, "cmd");
    if (std.mem.eql(u8, cmd, "status")) return .status;
    if (std.mem.eql(u8, cmd, "heartbeat")) return .{ .heartbeat = .{ .idle = try boolean(o, "idle", false) } };
    if (std.mem.eql(u8, cmd, "set_idle")) return .{ .set_idle = .{ .idle = try boolean(o, "idle", null) } };
    if (std.mem.eql(u8, cmd, "rebuild")) return .{ .rebuild = .{ .include_drives = try strings(arena, o, "include_drives", true) } };
    if (std.mem.eql(u8, cmd, "search")) return .{ .search = .{
        .query = try str(o, "query"),
        .scope = try str(o, "scope"),
        .current_dir = try str(o, "current_dir"),
        .limit = try int(u32, o, "limit"),
    } };
    return error.Malformed;
}

/// Parses one response line; strings live in `arena`.
pub fn decodeResponse(arena: Allocator, line: []const u8) DecodeError!Response {
    const o = try parseObject(arena, line);
    const kind = try str(o, "kind");
    if (std.mem.eql(u8, kind, "status")) return .{ .status = .{
        .state = try str(o, "state"),
        .indexed_files = try int(u32, o, "indexed_files"),
        .indexed_volumes = try strings(arena, o, "indexed_volumes", false),
        .scan_ms = try float(o, "scan_ms"),
        .usn_watching = try boolean(o, "usn_watching", null),
        .error_message = try optStr(o, "error"),
        .service_version = try optStr(o, "service_version"),
    } };
    if (std.mem.eql(u8, kind, "search")) {
        const items_v = o.get("items") orelse return error.Malformed;
        if (items_v != .array) return error.Malformed;
        const items = try arena.alloc(types.SearchHit, items_v.array.items.len);
        for (items_v.array.items, items) |iv, *h| {
            if (iv != .object) return error.Malformed;
            const io = iv.object;
            h.* = .{
                .id = try str(io, "id"),
                .kind = types.Kind.parse(try str(io, "kind")),
                .name = try str(io, "name"),
                .path = try str(io, "path"),
                .parent_dir = try str(io, "parent_dir"),
                .extension = try str(io, "extension"),
                .score = try int(i32, io, "score"),
            };
        }
        return .{ .search = .{ .items = items, .elapsed_ms = try float(o, "elapsed_ms"), .total_indexed = try int(u32, o, "total_indexed") } };
    }
    if (std.mem.eql(u8, kind, "ack")) return .{ .ack = try str(o, "message") };
    if (std.mem.eql(u8, kind, "error")) return .{ .err = try str(o, "message") };
    return error.Malformed;
}

const testing = std.testing;

test "round trips service IPC messages (Rust vectors)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = try encodeRequest(a, .{ .search = .{ .query = "Plater.cpp", .scope = "all", .current_dir = "F:\\repos", .limit = 40 } });
    try testing.expectEqualStrings("{\"cmd\":\"search\",\"query\":\"Plater.cpp\",\"scope\":\"all\",\"current_dir\":\"F:\\\\repos\",\"limit\":40}\n", raw);
    const parsed = try decodeRequest(a, raw);
    try testing.expectEqualStrings("Plater.cpp", parsed.search.query);
    try testing.expectEqual(@as(u32, 40), parsed.search.limit);

    try testing.expect((try decodeRequest(a, "{\"cmd\":\"heartbeat\",\"idle\":true}")).heartbeat.idle);
    try testing.expect(!(try decodeRequest(a, "{\"cmd\":\"heartbeat\"}")).heartbeat.idle);
    try testing.expect((try decodeRequest(a, try encodeRequest(a, .{ .set_idle = .{ .idle = true } }))).set_idle.idle);
    try testing.expectEqual(@as(usize, 0), (try decodeRequest(a, "{\"cmd\":\"rebuild\"}")).rebuild.include_drives.len);
    try testing.expectEqualStrings("{\"cmd\":\"status\"}\n", try encodeRequest(a, .status));
    try testing.expectError(error.Malformed, decodeRequest(a, "{\"cmd\":\"nope\"}"));
    try testing.expectError(error.Malformed, decodeRequest(a, "not json"));

    const resp = try encodeResponse(a, .{ .status = .{ .state = "ready", .indexed_files = 123_456, .indexed_volumes = &.{ "C:\\", "F:\\" }, .scan_ms = 820.5, .usn_watching = true, .service_version = "0.5.0" } });
    const back = try decodeResponse(a, resp);
    try testing.expectEqual(@as(u32, 123_456), back.status.indexed_files);
    try testing.expect(back.status.usn_watching);
    try testing.expectEqual(@as(f64, 820.5), back.status.scan_ms);
    try testing.expectEqualStrings("F:\\", back.status.indexed_volumes[1]);
    try testing.expect(back.status.error_message == null);

    // Legacy status payload without `service_version`.
    const legacy = try decodeResponse(a, "{\"kind\":\"status\",\"state\":\"ready\",\"indexed_files\":10,\"indexed_volumes\":[\"C:\\\\\"],\"scan_ms\":12.0,\"usn_watching\":true,\"error\":null}");
    try testing.expect(legacy.status.service_version == null);

    const hits = [_]types.SearchHit{.{ .id = "C:\\a.txt", .kind = .file, .name = "a.txt", .path = "C:\\a.txt", .parent_dir = "C:\\", .extension = "txt", .score = -5 }};
    const sr = try decodeResponse(a, try encodeResponse(a, .{ .search = .{ .items = &hits, .elapsed_ms = 1.25, .total_indexed = 9 } }));
    try testing.expectEqual(@as(usize, 1), sr.search.items.len);
    try testing.expectEqual(@as(i32, -5), sr.search.items[0].score);
    try testing.expectEqual(types.Kind.file, sr.search.items[0].kind);
    try testing.expectEqualStrings("oops", (try decodeResponse(a, try encodeResponse(a, .{ .err = "oops" }))).err);
    try testing.expectEqualStrings("ok", (try decodeResponse(a, "{\"kind\":\"ack\",\"message\":\"ok\"}\n")).ack);
}

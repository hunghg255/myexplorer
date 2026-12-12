//! The index service executable's modules (root: main.zig); this file
//! gathers them for `zig build test`.
pub const server = @import("server.zig");
pub const Server = server.Server;
pub const scan = @import("scan.zig");
pub const pipe_server = @import("pipe_server.zig");
pub const scm = @import("scm.zig");
pub const install = @import("install.zig");
pub const main = @import("main.zig");

test {
    _ = @import("../platform/win32/service.zig");
    const std = @import("std");
    inline for (.{ server, Server, scan, pipe_server, scm, install, main }) |T| std.testing.refAllDecls(T);
}

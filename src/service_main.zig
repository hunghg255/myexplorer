//! Root of the index service executable (Windows): sits in src/ so the
//! service can import core/search.
pub const main = @import("service/main.zig").main;

test {
    _ = @import("service/service.zig");
    _ = @import("core/search/search.zig");
}

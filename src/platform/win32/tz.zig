//! The local time zone's offset from UTC, for dates shown in local time.
//! Windows: GetTimeZoneInformation; elsewhere 0 (UTC).
const std = @import("std");
const builtin = @import("builtin");

const SYSTEMTIME = extern struct { y: u16, mo: u16, dow: u16, d: u16, h: u16, mi: u16, s: u16, ms: u16 };
const TIME_ZONE_INFORMATION = extern struct {
    bias: i32,
    std_name: [32]u16,
    std_date: SYSTEMTIME,
    std_bias: i32,
    dlt_name: [32]u16,
    dlt_date: SYSTEMTIME,
    dlt_bias: i32,
};

extern "kernel32" fn GetTimeZoneInformation(tz: *TIME_ZONE_INFORMATION) callconv(.winapi) u32;

/// Minutes east of UTC now (daylight saving included).
pub fn offsetMinutes() i32 {
    if (builtin.os.tag != .windows) return 0;
    var tz: TIME_ZONE_INFORMATION = std.mem.zeroes(TIME_ZONE_INFORMATION);
    const r = GetTimeZoneInformation(&tz);
    if (r == 0xFFFF_FFFF) return 0;
    const extra: i32 = switch (r) {
        1 => tz.std_bias,
        2 => tz.dlt_bias,
        else => 0,
    };
    return -(tz.bias + extra);
}

test "offset is 0 off Windows" {
    if (builtin.os.tag != .windows) try std.testing.expectEqual(@as(i32, 0), offsetMinutes());
}

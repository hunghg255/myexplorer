//! The x86 BCJ filter decoder (7z's BCJ coder, xz filter 0x04), after
//! xz-embedded: relative CALL/JMP targets were made absolute by the
//! encoder; this turns them back. Up to four trailing bytes wait for more
//! input before they are converted.
const std = @import("std");
const Stream = @import("stream.zig").Stream;

pub const X86 = struct {
    inner: Stream,
    buf: [16 * 1024]u8 = undefined,
    start: usize = 0,
    filtered: usize = 0,
    end: usize = 0,
    pos: u32 = 0,
    prev_mask: u32 = 0,
    eof: bool = false,

    pub fn init(inner: Stream, start_offset: u32) X86 {
        return .{ .inner = inner, .pos = start_offset };
    }

    pub fn read(x: *X86, out: []u8) anyerror!usize {
        while (true) {
            if (x.start < x.filtered) {
                const n = @min(out.len, x.filtered - x.start);
                @memcpy(out[0..n], x.buf[x.start..][0..n]);
                x.start += n;
                return n;
            }
            const tail = x.end - x.filtered;
            std.mem.copyForwards(u8, x.buf[0..tail], x.buf[x.filtered..x.end]);
            x.start = 0;
            x.filtered = 0;
            x.end = tail;
            if (x.eof) {
                if (x.end == 0) return 0;
                x.filtered = x.end; // the last bytes stay as they are
                continue;
            }
            const n = try x.inner.read(x.buf[x.end..]);
            if (n == 0) {
                x.eof = true;
                continue;
            }
            x.end += n;
            const done = x.filter(x.buf[0..x.end]);
            x.filtered = done;
            x.pos +%= @intCast(done);
        }
    }

    fn testMsByte(b: u8) bool {
        return b == 0x00 or b == 0xFF;
    }

    /// Converts `buf` in place; returns how many bytes are final.
    fn filter(x: *X86, buf: []u8) usize {
        const allowed = [8]bool{ true, true, true, false, true, false, false, false };
        const bit_num = [8]u8{ 0, 1, 2, 2, 3, 3, 3, 3 };
        if (buf.len <= 4) return 0;
        const size = buf.len - 4;
        var prev_pos: usize = std.math.maxInt(usize);
        var prev_mask = x.prev_mask;
        var i: usize = 0;
        while (i < size) : (i += 1) {
            if (buf[i] & 0xFE != 0xE8) continue;
            prev_pos = i -% prev_pos;
            if (prev_pos > 3) {
                prev_mask = 0;
            } else {
                prev_mask = (prev_mask << @intCast(prev_pos - 1)) & 7;
                if (prev_mask != 0) {
                    const b = buf[i + 4 - bit_num[prev_mask]];
                    if (!allowed[prev_mask] or testMsByte(b)) {
                        prev_pos = i;
                        prev_mask = (prev_mask << 1) | 1;
                        continue;
                    }
                }
            }
            prev_pos = i;
            if (testMsByte(buf[i + 4])) {
                var src = std.mem.readInt(u32, buf[i + 1 ..][0..4], .little);
                var dest: u32 = undefined;
                while (true) {
                    dest = src -% (x.pos +% @as(u32, @intCast(i)) +% 5);
                    if (prev_mask == 0) break;
                    const j: u5 = @intCast(@as(u32, bit_num[prev_mask]) * 8);
                    const b: u8 = @truncate(dest >> (24 - j));
                    if (!testMsByte(b)) break;
                    src = dest ^ ((@as(u32, 1) << (31 - j) << 1) - 1);
                }
                dest &= 0x01FF_FFFF;
                dest |= 0 -% (dest & 0x0100_0000);
                std.mem.writeInt(u32, buf[i + 1 ..][0..4], dest, .little);
                i += 4;
            } else {
                prev_mask = (prev_mask << 1) | 1;
            }
        }
        prev_pos = i -% prev_pos;
        x.prev_mask = if (prev_pos > 3) 0 else prev_mask << @intCast(prev_pos - 1);
        return i;
    }
};

test "bcj leaves plain data alone" {
    const SliceStream = @import("stream.zig").SliceStream;
    var s: SliceStream = .{ .data = "plain text without calls, long enough to filter" };
    var x: X86 = .init(s.stream(), 0);
    var out: [128]u8 = undefined;
    const n = try Stream.of(X86, &x).readFull(&out);
    try std.testing.expectEqualStrings(s.data, out[0..n]);
}

test "bcj converts an absolute call back" {
    const SliceStream = @import("stream.zig").SliceStream;
    // A CALL at offset 0 whose encoded absolute target is 0x105 -> relative 0x100.
    var s: SliceStream = .{ .data = &.{ 0xE8, 0x05, 0x01, 0x00, 0x00, 0x90, 0x90, 0x90, 0x90 } };
    var x: X86 = .init(s.stream(), 0);
    var out: [16]u8 = undefined;
    const n = try Stream.of(X86, &x).readFull(&out);
    try std.testing.expectEqualSlices(u8, &.{ 0xE8, 0x00, 0x01, 0x00, 0x00, 0x90, 0x90, 0x90, 0x90 }, out[0..n]);
}

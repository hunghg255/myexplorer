//! ZIP encryption: traditional PKWARE "ZipCrypto" and WinZip AES (AE-1/AE-2,
//! PBKDF2-HMAC-SHA1 keys, AES-CTR with a little-endian counter, a 10-byte
//! HMAC-SHA1 tag). Decrypting readers for extraction, encryptors for
//! compression. AES-192 is not in std and reports error.UnsupportedMethod.
const std = @import("std");
const Stream = @import("stream.zig").Stream;

const aes = std.crypto.core.aes;
const HmacSha1 = std.crypto.auth.hmac.HmacSha1;

const crc_table = blk: {
    @setEvalBranchQuota(10000);
    var t: [256]u32 = undefined;
    for (&t, 0..) |*e, i| {
        var c: u32 = i;
        for (0..8) |_| c = if (c & 1 != 0) (c >> 1) ^ 0xEDB88320 else c >> 1;
        e.* = c;
    }
    break :blk t;
};

/// The three-key state of ZipCrypto.
pub const Keys = struct {
    k: [3]u32 = .{ 0x12345678, 0x23456789, 0x34567890 },

    pub fn init(password: []const u8) Keys {
        var keys: Keys = .{};
        for (password) |c| keys.update(c);
        return keys;
    }

    fn crc(v: u32, b: u8) u32 {
        return crc_table[(v ^ b) & 0xFF] ^ (v >> 8);
    }

    fn update(keys: *Keys, p: u8) void {
        keys.k[0] = crc(keys.k[0], p);
        keys.k[1] = (keys.k[1] +% (keys.k[0] & 0xFF)) *% 134775813 +% 1;
        keys.k[2] = crc(keys.k[2], @truncate(keys.k[1] >> 24));
    }

    fn streamByte(keys: *const Keys) u8 {
        const t: u16 = @truncate(keys.k[2] | 2);
        return @truncate((@as(u32, t) * (t ^ 1)) >> 8);
    }

    pub fn decrypt(keys: *Keys, buf: []u8) void {
        for (buf) |*b| {
            b.* ^= keys.streamByte();
            keys.update(b.*);
        }
    }

    pub fn encrypt(keys: *Keys, buf: []u8) void {
        for (buf) |*b| {
            const p = b.*;
            b.* = p ^ keys.streamByte();
            keys.update(p);
        }
    }
};

/// Checks the 12-byte encryption header; error.InvalidPassword when its
/// last byte is not `check` (the CRC's or the time's high byte).
pub fn zipCryptoStart(password: []const u8, header: *const [12]u8, check: u8) !Keys {
    var keys: Keys = .init(password);
    var h = header.*;
    keys.decrypt(&h);
    if (h[11] != check) return error.InvalidPassword;
    return keys;
}

pub const ZipCryptoReader = struct {
    inner: Stream,
    keys: Keys,

    pub fn read(r: *ZipCryptoReader, buf: []u8) anyerror!usize {
        const n = try r.inner.read(buf);
        r.keys.decrypt(buf[0..n]);
        return n;
    }
};

pub const Strength = enum(u8) {
    aes128 = 1,
    aes192 = 2,
    aes256 = 3,

    pub fn keyLen(s: Strength) usize {
        return switch (s) {
            .aes128 => 16,
            .aes192 => 24,
            .aes256 => 32,
        };
    }

    pub fn saltLen(s: Strength) usize {
        return s.keyLen() / 2;
    }
};

const Cipher = union(enum) {
    a128: aes.AesEncryptCtx(aes.Aes128),
    a256: aes.AesEncryptCtx(aes.Aes256),

    fn encryptBlock(c: *const Cipher, out: *[16]u8, in: *const [16]u8) void {
        switch (c.*) {
            inline else => |ctx| ctx.encrypt(out, in),
        }
    }
};

/// AES-CTR (WinZip flavour) and the HMAC over the ciphertext.
pub const AesState = struct {
    cipher: Cipher,
    mac: HmacSha1,
    counter: u64 = 0,
    stream: [16]u8 = undefined,
    used: usize = 16,

    /// Derives keys from `password` and `salt`; returns the state and the
    /// two-byte password verifier.
    pub fn init(strength: Strength, password: []const u8, salt: []const u8) !struct { AesState, [2]u8 } {
        if (strength == .aes192) return error.UnsupportedMethod;
        const kl = strength.keyLen();
        var dk: [66]u8 = undefined;
        try std.crypto.pwhash.pbkdf2(dk[0 .. 2 * kl + 2], password, salt, 1000, HmacSha1);
        const cipher: Cipher = switch (strength) {
            .aes128 => .{ .a128 = aes.Aes128.initEnc(dk[0..16].*) },
            else => .{ .a256 = aes.Aes256.initEnc(dk[0..32].*) },
        };
        return .{ .{ .cipher = cipher, .mac = HmacSha1.init(dk[kl .. 2 * kl]) }, dk[2 * kl ..][0..2].* };
    }

    fn xor(s: *AesState, buf: []u8) void {
        for (buf) |*b| {
            if (s.used == 16) {
                s.counter += 1;
                var block: [16]u8 = @splat(0);
                std.mem.writeInt(u64, block[0..8], s.counter, .little);
                s.cipher.encryptBlock(&s.stream, &block);
                s.used = 0;
            }
            b.* ^= s.stream[s.used];
            s.used += 1;
        }
    }

    pub fn decrypt(s: *AesState, buf: []u8) void {
        s.mac.update(buf);
        s.xor(buf);
    }

    pub fn encrypt(s: *AesState, buf: []u8) void {
        s.xor(buf);
        s.mac.update(buf);
    }

    /// The 10-byte authentication code.
    pub fn tag(s: *AesState) [10]u8 {
        var full: [HmacSha1.mac_length]u8 = undefined;
        s.mac.final(&full);
        return full[0..10].*;
    }
};

/// Decrypts `left` bytes of WinZip AES data from `src`, then checks the
/// authentication code that follows them (error.InvalidPassword on mismatch).
pub const AesReader = struct {
    src: Stream,
    state: AesState,
    left: u64,

    /// Reads salt and verifier from `src`; error.InvalidPassword on a wrong password.
    pub fn init(src: Stream, strength: Strength, password: []const u8, data_len: u64) !AesReader {
        var salt: [16]u8 = undefined;
        const sl = strength.saltLen();
        try src.readAll(salt[0..sl]);
        var verifier: [2]u8 = undefined;
        try src.readAll(&verifier);
        const st, const want = try AesState.init(strength, password, salt[0..sl]);
        if (!std.mem.eql(u8, &verifier, &want)) return error.InvalidPassword;
        const overhead = sl + 2 + 10;
        if (data_len < overhead) return error.CorruptArchive;
        return .{ .src = src, .state = st, .left = data_len - overhead };
    }

    pub fn read(r: *AesReader, buf: []u8) anyerror!usize {
        if (r.left == 0) return 0;
        const want: usize = @intCast(@min(buf.len, r.left));
        const n = try r.src.read(buf[0..want]);
        if (n == 0) return error.EndOfStream;
        r.state.decrypt(buf[0..n]);
        r.left -= n;
        if (r.left == 0) {
            var code: [10]u8 = undefined;
            try r.src.readAll(&code);
            const t = r.state.tag();
            if (!std.mem.eql(u8, &code, &t)) return error.InvalidPassword;
        }
        return n;
    }
};

test "zipcrypto round trip and wrong password" {
    var header: [12]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 0xAB };
    var data = "secret data".*;
    var enc: Keys = .init("pw");
    enc.encrypt(&header);
    enc.encrypt(&data);
    var dec = try zipCryptoStart("pw", &header, 0xAB);
    dec.decrypt(&data);
    try std.testing.expectEqualStrings("secret data", &data);
    try std.testing.expectError(error.InvalidPassword, zipCryptoStart("nope", &header, 0xAB));
}

test "aes encrypt then decrypt with tag" {
    const SliceStream = @import("stream.zig").SliceStream;
    const salt: [16]u8 = @splat(7);
    var st, const verifier = try AesState.init(.aes256, "pw", &salt);
    var body = "hello winzip aes, more than one block of text".*;
    st.encrypt(&body);
    const t = st.tag();
    var blob: [16 + 2 + body.len + 10]u8 = undefined;
    @memcpy(blob[0..16], &salt);
    @memcpy(blob[16..18], &verifier);
    @memcpy(blob[18..][0..body.len], &body);
    @memcpy(blob[18 + body.len ..], &t);
    var s: SliceStream = .{ .data = &blob };
    var r = try AesReader.init(s.stream(), .aes256, "pw", blob.len);
    var out: [64]u8 = undefined;
    const n = try Stream.of(AesReader, &r).readFull(&out);
    try std.testing.expectEqualStrings("hello winzip aes, more than one block of text", out[0..n]);
    var s2: SliceStream = .{ .data = &blob };
    try std.testing.expectError(error.InvalidPassword, AesReader.init(s2.stream(), .aes256, "bad", blob.len));
}

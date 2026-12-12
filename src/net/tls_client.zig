const std = @import("std");
pub const Client = @import("../vendor/crypto/tls/Client.zig");
pub const Profile = @import("../vendor/crypto/tls/Profile.zig");
pub const Certificate = std.crypto.Certificate;

test "fork compiles" {
    _ = Client.init;
    _ = Certificate.Bundle;
    _ = Profile.sleepycat;
}

test "client hello matches sleepycat profile" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    var in_buf: [20000]u8 = @splat(0);
    var in_reader = std.Io.Reader.fixed(&in_buf);
    var out_buf: [16384]u8 = undefined;
    var out_writer = std.Io.Writer.fixed(&out_buf);
    var read_buffer: [20000]u8 = undefined;
    var write_buffer: [20000]u8 = undefined;
    var entropy: [Client.Options.entropy_len]u8 = @splat(0xA5);
    _ = Client.init(&in_reader, &out_writer, .{
        .host = .{ .explicit = "example.com" },
        .ca = .no_verification,
        .write_buffer = write_buffer[0..20000],
        .read_buffer = read_buffer[0..20000],
        .entropy = &entropy,
        .realtime_now = std.Io.Clock.real.now(io),
        .profile = Profile.sleepycat,
    }) catch {};
    const rec = out_writer.buffered();
    try std.testing.expect(rec.len > 100);
    try std.testing.expectEqual(@as(u8, 22), rec[0]);
    var p: usize = 5 + 4;
    p += 2 + 32;
    const sess_len = rec[p];
    p += 1 + sess_len;
    const cipher_len = std.mem.readInt(u16, rec[p..][0..2], .big);
    p += 2;
    var ciphers: std.ArrayList(u16) = .empty;
    defer ciphers.deinit(std.testing.allocator);
    var ci: usize = 0;
    while (ci < cipher_len) : (ci += 2) {
        try ciphers.append(std.testing.allocator, std.mem.readInt(u16, rec[p + ci ..][0..2], .big));
    }
    try std.testing.expectEqualSlices(u16, Profile.sleepycat.ciphers, ciphers.items);
    p += cipher_len;
    p += 2;
    const ext_total = std.mem.readInt(u16, rec[p..][0..2], .big);
    p += 2;
    const ext_end = p + ext_total;
    var saw_groups = false;
    var saw_keyshare = false;
    var saw_alpn = false;
    var saw_sni = false;
    var keyshare_groups: std.ArrayList(u16) = .empty;
    defer keyshare_groups.deinit(std.testing.allocator);
    while (p < ext_end) {
        const etype = std.mem.readInt(u16, rec[p..][0..2], .big);
        const elen = std.mem.readInt(u16, rec[p + 2 ..][0..2], .big);
        const payload = rec[p + 4 .. p + 4 + elen];
        switch (etype) {
            43 => {
                try std.testing.expectEqual(@as(u8, 4), payload[0]);
                try std.testing.expectEqual(@as(u16, 0x0304), std.mem.readInt(u16, payload[1..][0..2], .big));
                try std.testing.expectEqual(@as(u16, 0x0303), std.mem.readInt(u16, payload[3..][0..2], .big));
            },
            10 => {
                saw_groups = true;
                const glen = std.mem.readInt(u16, payload[0..2], .big);
                try std.testing.expectEqual(@as(usize, Profile.sleepycat.groups.len * 2), glen);
                for (Profile.sleepycat.groups, 0..) |g, gi| {
                    try std.testing.expectEqual(g, std.mem.readInt(u16, payload[2 + gi * 2 ..][0..2], .big));
                }
            },
            51 => {
                saw_keyshare = true;
                const llen = std.mem.readInt(u16, payload[0..2], .big);
                var kp: usize = 2;
                while (kp < 2 + llen) {
                    const g = std.mem.readInt(u16, payload[kp..][0..2], .big);
                    const klen = std.mem.readInt(u16, payload[kp + 2 ..][0..2], .big);
                    try keyshare_groups.append(std.testing.allocator, g);
                    kp += 4 + klen;
                }
            },
            16 => {
                saw_alpn = true;
                try std.testing.expect(std.mem.indexOf(u8, payload, "h2") != null);
                try std.testing.expect(std.mem.indexOf(u8, payload, "http/1.1") != null);
            },
            0 => {
                saw_sni = true;
                try std.testing.expect(std.mem.indexOf(u8, payload, "example.com") != null);
            },
            13 => {
                const slen = std.mem.readInt(u16, payload[0..2], .big);
                try std.testing.expectEqual(@as(usize, Profile.sleepycat.sigalgs.len * 2), slen);
                for (Profile.sleepycat.sigalgs, 0..) |s, si| {
                    try std.testing.expectEqual(s, std.mem.readInt(u16, payload[2 + si * 2 ..][0..2], .big));
                }
            },
            else => {},
        }
        p += 4 + elen;
    }
    try std.testing.expect(saw_groups and saw_keyshare and saw_alpn and saw_sni);
    try std.testing.expectEqualSlices(u16, Profile.sleepycat.key_share_groups, keyshare_groups.items);
}

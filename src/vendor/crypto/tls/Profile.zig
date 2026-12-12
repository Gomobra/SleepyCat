pub const Profile = struct {
    ciphers: []const u16 = &.{ 0x1301, 0x1302, 0x1303, 0xC02F, 0xC030, 0xCCA8 },
    groups: []const u16 = &.{ 4588, 29, 23, 24 },
    key_share_groups: []const u16 = &.{ 4588, 29, 23, 24 },
    sigalgs: []const u16 = &.{ 0x0403, 0x0804, 0x0401, 0x0503, 0x0805, 0x0501, 0x0806, 0x0601, 0x0807 },
    alpn: []const []const u8 = &.{ "h2", "http/1.1" },
};

pub const sleepycat = Profile{};

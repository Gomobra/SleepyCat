const std = @import("std");
const huffman = @import("hpack_huffman.zig");

pub const Header = struct { name: []const u8, value: []const u8 };
pub const Request = struct {
    method: []const u8,
    path: []const u8,
    authority: []const u8,
    scheme: []const u8,
    headers: []const Header,
    body: ?[]const u8 = null,
};
pub const Response = struct {
    status: u16,
    headers: []const Header,
    body: []const u8,
};

const static_table = [_]Header{
    .{ .name = ":authority", .value = "" },
    .{ .name = ":method", .value = "GET" },
    .{ .name = ":method", .value = "POST" },
    .{ .name = ":path", .value = "/" },
    .{ .name = ":path", .value = "/index.html" },
    .{ .name = ":scheme", .value = "http" },
    .{ .name = ":scheme", .value = "https" },
    .{ .name = ":status", .value = "200" },
    .{ .name = ":status", .value = "204" },
    .{ .name = ":status", .value = "206" },
    .{ .name = ":status", .value = "304" },
    .{ .name = ":status", .value = "400" },
    .{ .name = ":status", .value = "404" },
    .{ .name = ":status", .value = "500" },
    .{ .name = "accept-charset", .value = "" },
    .{ .name = "accept-encoding", .value = "gzip, deflate" },
    .{ .name = "accept-language", .value = "" },
    .{ .name = "accept-ranges", .value = "" },
    .{ .name = "accept", .value = "" },
    .{ .name = "access-control-allow-origin", .value = "" },
    .{ .name = "age", .value = "" },
    .{ .name = "allow", .value = "" },
    .{ .name = "authorization", .value = "" },
    .{ .name = "cache-control", .value = "" },
    .{ .name = "content-disposition", .value = "" },
    .{ .name = "content-encoding", .value = "" },
    .{ .name = "content-language", .value = "" },
    .{ .name = "content-length", .value = "" },
    .{ .name = "content-location", .value = "" },
    .{ .name = "content-range", .value = "" },
    .{ .name = "content-type", .value = "" },
    .{ .name = "cookie", .value = "" },
    .{ .name = "date", .value = "" },
    .{ .name = "etag", .value = "" },
    .{ .name = "expect", .value = "" },
    .{ .name = "expires", .value = "" },
    .{ .name = "from", .value = "" },
    .{ .name = "host", .value = "" },
    .{ .name = "if-match", .value = "" },
    .{ .name = "if-modified-since", .value = "" },
    .{ .name = "if-none-match", .value = "" },
    .{ .name = "if-range", .value = "" },
    .{ .name = "if-unmodified-since", .value = "" },
    .{ .name = "last-modified", .value = "" },
    .{ .name = "link", .value = "" },
    .{ .name = "location", .value = "" },
    .{ .name = "max-forwards", .value = "" },
    .{ .name = "proxy-authenticate", .value = "" },
    .{ .name = "proxy-authorization", .value = "" },
    .{ .name = "range", .value = "" },
    .{ .name = "referer", .value = "" },
    .{ .name = "refresh", .value = "" },
    .{ .name = "retry-after", .value = "" },
    .{ .name = "server", .value = "" },
    .{ .name = "set-cookie", .value = "" },
    .{ .name = "strict-transport-security", .value = "" },
    .{ .name = "transfer-encoding", .value = "" },
    .{ .name = "user-agent", .value = "" },
    .{ .name = "vary", .value = "" },
    .{ .name = "via", .value = "" },
    .{ .name = "www-authenticate", .value = "" },
};

const DynEntry = struct { name: []const u8, value: []const u8, size: usize };
const Decoder = struct {
    alloc: std.mem.Allocator,
    dyn: std.ArrayList(DynEntry) = .empty,
    dyn_size: usize = 0,
    max_size: usize = 4096,

    fn entrySize(name: []const u8, value: []const u8) usize {
        return name.len + value.len + 32;
    }
    fn get(self: *Decoder, index: usize) ?Header {
        if (index == 0) return null;
        if (index <= static_table.len) return static_table[index - 1];
        const di = index - static_table.len - 1;
        if (di < self.dyn.items.len) {
            const e = self.dyn.items[di];
            return .{ .name = e.name, .value = e.value };
        }
        return null;
    }
    fn add(self: *Decoder, name: []const u8, value: []const u8) !void {
        const sz = entrySize(name, value);
        if (sz > self.max_size) return;
        while (self.dyn_size + sz > self.max_size and self.dyn.items.len > 0) {
            const old = self.dyn.swapRemove(self.dyn.items.len - 1);
            self.dyn_size -= old.size;
        }
        try self.dyn.insert(self.alloc, 0, .{ .name = name, .value = value, .size = sz });
        self.dyn_size += sz;
    }
    fn setMax(self: *Decoder, new_max: usize) void {
        self.max_size = new_max;
        while (self.dyn.items.len > 0 and self.dyn_size > self.max_size) {
            const old = self.dyn.swapRemove(self.dyn.items.len - 1);
            self.dyn_size -= old.size;
        }
    }
};

const Cursor = struct {
    data: []const u8,
    pos: usize = 0,
    fn readByte(self: *Cursor) !u8 {
        if (self.pos >= self.data.len) return error.HpackTruncated;
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }
    fn readVarint(self: *Cursor, prefix_bits: u5) !usize {
        const mask: usize = (@as(usize, 1) << prefix_bits) - 1;
        var value: usize = (try self.readByte()) & mask;
        if (value < mask) return value;
        var shift: u6 = 0;
        while (true) {
            const b = try self.readByte();
            value += (@as(usize, b & 0x7F) << shift);
            shift += 7;
            if (b & 0x80 == 0) break;
            if (shift >= 64) return error.HpackInvalid;
        }
        return value;
    }
    fn readRawBytes(self: *Cursor, n: usize) ![]const u8 {
        if (self.pos + n > self.data.len) return error.HpackTruncated;
        const s = self.data[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }
    fn huffmanDecode(alloc: std.mem.Allocator, data: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var code: u32 = 0;
        var clen: u8 = 0;
        var bits_left: u8 = 0;
        for (data) |byte| {
            bits_left = 8;
            var shift: i32 = 7;
            while (shift >= 0) : (shift -= 1) {
                const bit: u32 = (byte >> @intCast(shift)) & 1;
                code = (code << 1) | bit;
                clen += 1;
                bits_left -= 1;
                if (clen <= 30) {
                    for (huffman.code_lengths, 0..) |l, sym| {
                        if (l == clen and huffman.codes[sym] == code) {
                            if (sym == 256) return error.HpackInvalid;
                            try out.append(alloc, @intCast(sym));
                            code = 0;
                            clen = 0;
                            break;
                        }
                    }
                }
                if (clen > 30) return error.HpackInvalid;
            }
        }
        if (clen >= 8) return error.HpackInvalid;
        return out.toOwnedSlice(alloc);
    }
    fn readString(self: *Cursor, alloc: std.mem.Allocator) ![]const u8 {
        if (self.pos >= self.data.len) return error.HpackTruncated;
        const huff = self.data[self.pos] & 0x80 != 0;
        const len = try self.readVarint(7);
        const raw = try self.readRawBytes(len);
        if (!huff) return alloc.dupe(u8, raw);
        return huffmanDecode(alloc, raw);
    }
};

fn decodeName(dec: *Decoder, cur: *Cursor, first_byte: u8, prefix_bits: u5, alloc: std.mem.Allocator) !struct { name: []const u8, name_index: usize } {
    _ = first_byte;
    const idx = try cur.readVarint(prefix_bits);
    if (idx == 0) {
        const name = try cur.readString(alloc);
        return .{ .name = name, .name_index = 0 };
    }
    const e = dec.get(idx) orelse return error.HpackInvalid;
    return .{ .name = e.name, .name_index = idx };
}

fn hpackDecode(dec: *Decoder, block: []const u8, alloc: std.mem.Allocator) ![]Header {
    var out: std.ArrayList(Header) = .empty;
    defer out.deinit(alloc);
    var cur: Cursor = .{ .data = block };
    while (cur.pos < block.len) {
        const b = cur.data[cur.pos];
        if (b & 0x80 != 0) {
            cur.pos += 1;
            var tmp: Cursor = .{ .data = block, .pos = cur.pos - 1 };
            const idx = try tmp.readVarint(7);
            cur.pos = tmp.pos;
            const e = dec.get(idx) orelse return error.HpackInvalid;
            try out.append(alloc, .{ .name = try alloc.dupe(u8, e.name), .value = try alloc.dupe(u8, e.value) });
        } else if (b & 0x40 != 0) {
            cur.pos += 1;
            var tmp: Cursor = .{ .data = block, .pos = cur.pos - 1 };
            const name_res = try decodeName(dec, &tmp, b, 6, alloc);
            cur.pos = tmp.pos;
            const value = try cur.readString(alloc);
            try dec.add(try alloc.dupe(u8, name_res.name), try alloc.dupe(u8, value));
            try out.append(alloc, .{ .name = name_res.name, .value = value });
        } else if (b & 0x20 != 0) {
            var tmp: Cursor = .{ .data = block, .pos = cur.pos };
            const new_size = try tmp.readVarint(5);
            cur.pos = tmp.pos;
            dec.setMax(new_size);
        } else {
            cur.pos += 1;
            var tmp: Cursor = .{ .data = block, .pos = cur.pos - 1 };
            const name_res = try decodeName(dec, &tmp, b, 4, alloc);
            cur.pos = tmp.pos;
            const value = try cur.readString(alloc);
            try out.append(alloc, .{ .name = name_res.name, .value = value });
        }
    }
    return out.toOwnedSlice(alloc);
}

fn writeVarint(w: *std.Io.Writer, prefix_bits: u5, prefix: u8, value_in: usize) !void {
    const mask: usize = (@as(usize, 1) << prefix_bits) - 1;
    if (value_in < mask) {
        try w.writeByte(prefix | @as(u8, @intCast(value_in)));
        return;
    }
    try w.writeByte(prefix | @as(u8, @intCast(mask)));
    var v = value_in - mask;
    while (v >= 0x80) {
        try w.writeByte(@as(u8, @intCast(v & 0x7F)) | 0x80);
        v >>= 7;
    }
    try w.writeByte(@as(u8, @intCast(v)));
}
fn writeString(w: *std.Io.Writer, s: []const u8) !void {
    try writeVarint(w, 7, 0, s.len);
    try w.writeAll(s);
}
fn staticExactIndex(name: []const u8, value: []const u8) ?usize {
    for (static_table, 1..) |e, i| {
        if (std.ascii.eqlIgnoreCase(e.name, name) and std.mem.eql(u8, e.value, value)) return i;
    }
    return null;
}
fn staticNameIndex(name: []const u8) usize {
    for (static_table, 1..) |e, i| {
        if (std.ascii.eqlIgnoreCase(e.name, name)) return i;
    }
    return 0;
}
fn encodeHeader(w: *std.Io.Writer, name: []const u8, value: []const u8) !void {
    if (staticExactIndex(name, value)) |idx| {
        try writeVarint(w, 7, 0x80, idx);
        return;
    }
    const name_idx = staticNameIndex(name);
    try writeVarint(w, 4, 0, name_idx);
    if (name_idx == 0) try writeString(w, name);
    try writeString(w, value);
}
fn encodeBlock(alloc: std.mem.Allocator, req: Request) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    const w = &aw.writer;
    try encodeHeader(w, ":method", req.method);
    try encodeHeader(w, ":authority", req.authority);
    try encodeHeader(w, ":scheme", req.scheme);
    try encodeHeader(w, ":path", req.path);
    for (req.headers) |h| {
        const lname = try alloc.dupe(u8, h.name);
        _ = std.ascii.lowerString(lname, lname);
        try encodeHeader(w, lname, h.value);
    }
    if (req.body) |body| {
        var has_len = false;
        for (req.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "content-length")) {
            has_len = true;
        };
        if (!has_len) {
            try encodeHeader(w, "content-length", try std.fmt.allocPrint(alloc, "{d}", .{body.len}));
        }
    }
    return aw.toOwnedSlice();
}

const Frame = struct { ftype: u8, flags: u8, stream: u32, payload: []const u8 };
fn writeFrame(w: *std.Io.Writer, underlying: ?*std.Io.Writer, ftype: u8, flags: u8, stream: u32, payload: []const u8) !void {
    var hdr: [9]u8 = undefined;
    hdr[0] = @intCast((payload.len >> 16) & 0xFF);
    hdr[1] = @intCast((payload.len >> 8) & 0xFF);
    hdr[2] = @intCast(payload.len & 0xFF);
    hdr[3] = ftype;
    hdr[4] = flags;
    std.mem.writeInt(u32, hdr[5..9], stream & 0x7FFFFFFF, .big);
    try w.writeAll(&hdr);
    try w.writeAll(payload);
    try w.flush();
    if (underlying) |u| try u.flush();
}
fn readExactAlloc(reader: *std.Io.Reader, alloc: std.mem.Allocator, n: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var remaining = n;
    while (remaining > 0) {
        const chunk_len = @min(remaining, 8192);
        const chunk = reader.take(chunk_len) catch return error.EndOfStream;
        try out.appendSlice(alloc, chunk);
        remaining -= chunk.len;
        if (chunk.len == 0) return error.EndOfStream;
    }
    return out.toOwnedSlice(alloc);
}
fn readFrame(reader: *std.Io.Reader, alloc: std.mem.Allocator) !Frame {
    const hdr = reader.takeArray(9) catch return error.EndOfStream;
    const len: usize = (@as(usize, hdr[0]) << 16) | (@as(usize, hdr[1]) << 8) | hdr[2];
    const payload = try readExactAlloc(reader, alloc, len);
    return .{
        .ftype = hdr[3],
        .flags = hdr[4],
        .stream = std.mem.readInt(u32, hdr[5..9], .big) & 0x7FFFFFFF,
        .payload = payload,
    };
}
fn stripPadAndPriority(payload: []const u8, flags: u8, is_headers: bool) struct { rest: []const u8 } {
    var rest = payload;
    var pad: usize = 0;
    if (flags & 0x8 != 0) {
        if (rest.len == 0) return .{ .rest = &.{ } };
        pad = rest[0];
        rest = rest[1..];
    }
    if (is_headers and flags & 0x20 != 0) {
        if (rest.len < 5) return .{ .rest = &.{} };
        rest = rest[5..];
    }
    if (pad > 0) {
        if (rest.len < pad) return .{ .rest = &.{} };
        rest = rest[0 .. rest.len - pad];
    }
    return .{ .rest = rest };
}

pub fn request(alloc: std.mem.Allocator, reader: *std.Io.Reader, writer: *std.Io.Writer, underlying: ?*std.Io.Writer, req: Request) !Response {
    try writer.writeAll("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n");
    var settings_buf: [36]u8 = undefined;
    const settings_vals = [_][2]u32{
        .{ 1, 4096 },
        .{ 2, 0 },
        .{ 3, 100 },
        .{ 4, 1048576 },
        .{ 6, 65536 },
    };
    for (settings_vals, 0..) |sv, i| {
        std.mem.writeInt(u16, settings_buf[i * 6 ..][0..2], @intCast(sv[0]), .big);
        std.mem.writeInt(u32, settings_buf[i * 6 + 2 ..][0..4], sv[1], .big);
    }
    try writeFrame(writer, underlying, 0x4, 0, 0, settings_buf[0 .. settings_vals.len * 6]);
    var wu_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &wu_buf, 1048576, .big);
    try writeFrame(writer, underlying, 0x8, 0, 0, &wu_buf);

    const header_block = try encodeBlock(alloc, req);
    if (std.c.getenv("SLEEPYCAT_H2_TRACE") != null) {
        std.debug.print("hpack block ({d} bytes): {x}\n", .{ header_block.len, header_block });
    }
    const has_body = req.body != null;
    var offset: usize = 0;
    var first_frame = true;
    while (offset < header_block.len or first_frame) {
        const chunk_len = @min(16384, header_block.len - offset);
        const chunk = header_block[offset .. offset + chunk_len];
        var flags: u8 = 0;
        if (offset + chunk_len >= header_block.len) flags |= 0x4;
        if (first_frame and !has_body) flags |= 0x1;
        const ftype: u8 = if (first_frame) 0x1 else 0x9;
        try writeFrame(writer, underlying, ftype, flags, 1, chunk);
        first_frame = false;
        offset += chunk_len;
        if (offset >= header_block.len) break;
    }
    if (bodyData(req.body)) |body| {
        var boff: usize = 0;
        while (true) {
            const chunk_len = @min(16384, body.len - boff);
            const chunk = body[boff .. boff + chunk_len];
            const last = boff + chunk_len >= body.len;
            try writeFrame(writer, underlying, 0x0, if (last) @as(u8, 0x1) else 0, 1, chunk);
            boff += chunk_len;
            if (last) break;
        }
    }

    var dec: Decoder = .{ .alloc = alloc };
    var resp_headers: std.ArrayList(Header) = .empty;
    defer resp_headers.deinit(alloc);
    var body_out: std.ArrayList(u8) = .empty;
    defer body_out.deinit(alloc);
    var frag: std.ArrayList(u8) = .empty;
    defer frag.deinit(alloc);
    var status: u16 = 0;
    var end_stream = false;
    var iterations: usize = 0;
    while (!end_stream) {
        iterations += 1;
        if (iterations > 100000) return error.Http2TooManyFrames;
        const fr = try readFrame(reader, alloc);
        switch (fr.ftype) {
            0x4 => {
                if (fr.flags & 0x1 == 0) {
                    var si: usize = 0;
                    while (si + 6 <= fr.payload.len) : (si += 6) {
                        const sid = std.mem.readInt(u16, fr.payload[si..][0..2], .big);
                        const sval = std.mem.readInt(u32, fr.payload[si + 2 ..][0..4], .big);
                        if (sid == 1) dec.setMax(sval);
                    }
                    try writeFrame(writer, underlying, 0x4, 0x1, 0, &.{});
                }
            },
            0x6 => {
                if (fr.flags & 0x1 == 0) try writeFrame(writer, underlying, 0x6, 0x1, 0, fr.payload);
            },
            0x1, 0x9 => {
                if (fr.stream != 1) continue;
                const stripped = stripPadAndPriority(fr.payload, fr.flags, fr.ftype == 0x1);
                try frag.appendSlice(alloc, stripped.rest);
                if (fr.flags & 0x1 != 0) end_stream = true;
                if (fr.flags & 0x4 != 0) {
                    const decoded = try hpackDecode(&dec, frag.items, alloc);
                    frag.clearRetainingCapacity();
                    for (decoded) |h| {
                        if (std.mem.eql(u8, h.name, ":status")) {
                            status = @intFromFloat(std.fmt.parseFloat(f64, h.value) catch 0);
                        } else {
                            try resp_headers.append(alloc, h);
                        }
                    }
                }
            },
            0x0 => {
                if (fr.stream != 1) continue;
                const stripped = stripPadAndPriority(fr.payload, fr.flags, false);
                try body_out.appendSlice(alloc, stripped.rest);
                if (fr.flags & 0x1 != 0) end_stream = true;
            },
            0x7 => {
                if (!end_stream) return error.Http2Goaway;
            },
            0x3 => {
                if (fr.stream == 1) return error.Http2Reset;
            },
            else => {},
        }
    }
    return .{
        .status = status,
        .headers = try resp_headers.toOwnedSlice(alloc),
        .body = try body_out.toOwnedSlice(alloc),
    };
}
fn bodyData(body: ?[]const u8) ?[]const u8 {
    return body;
}

test "hpack roundtrip and rfc example" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dec: Decoder = .{ .alloc = a };
    const block = try encodeBlock(a, .{
        .method = "GET",
        .path = "/index.html?x=1",
        .authority = "example.com",
        .scheme = "https",
        .headers = &.{ .{ .name = "user-agent", .value = "Sleepycat/0.1.0" }, .{ .name = "x-custom", .value = "v" } },
    });
    const decoded = try hpackDecode(&dec, block, a);
    try std.testing.expectEqualStrings(":method", decoded[0].name);
    try std.testing.expectEqualStrings("GET", decoded[0].value);
    try std.testing.expectEqualStrings("example.com", decoded[1].value);
    try std.testing.expectEqualStrings("Sleepycat/0.1.0", decoded[4].value);
    var dec2: Decoder = .{ .alloc = a };
    const rfc_block = [_]u8{ 65, 140, 241, 227, 194, 229, 242, 58, 107, 160, 171, 144, 244, 255 };
    const rfc_decoded = try hpackDecode(&dec2, &rfc_block, a);
    try std.testing.expectEqual(@as(usize, 1), rfc_decoded.len);
    try std.testing.expectEqualStrings(":authority", rfc_decoded[0].name);
    try std.testing.expectEqualStrings("www.example.com", rfc_decoded[0].value);
    var dec3: Decoder = .{ .alloc = a };
    const huff_block = [_]u8{ 0x00, 0x8c, 0xf1, 0xe3, 0xc2, 0xe5, 0xf2, 0x3a, 0x6b, 0xa0, 0xab, 0x90, 0xf4, 0xff, 0x00 };
    const huff_decoded = try hpackDecode(&dec3, &huff_block, a);
    try std.testing.expectEqualStrings("www.example.com", huff_decoded[0].name);
}

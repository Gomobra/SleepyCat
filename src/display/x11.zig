const std = @import("std");
const page_mod = @import("../browser/page.zig");
const input = @import("input.zig");
const cdp = @import("../server/cdp.zig");

const Z3 = [_]u8{ 0, 0, 0 };

const DisplayAddr = struct { host: ?[]const u8, num: u32, num_str: []const u8, path_override: ?[]const u8 };
const Auth = struct { name: []const u8, data: []const u8 };
const SetupInfo = struct { base: u32, mask: u32, root: u32, visual: u32, depth: u8, min_kc: u8, max_kc: u8 };

fn parseDisplay(d: []const u8) ?DisplayAddr {
    if (d.len > 0 and d[0] == '/') {
        const dot = std.mem.indexOfScalar(u8, d, '.') orelse d.len;
        const base = std.mem.lastIndexOfScalar(u8, d[0..dot], 'X') orelse return null;
        const ns = d[base + 1 .. dot];
        return .{ .host = null, .num = std.fmt.parseInt(u32, ns, 10) catch return null, .num_str = ns, .path_override = d[0..dot] };
    }
    const ci = std.mem.lastIndexOfScalar(u8, d, ':') orelse return null;
    const host = d[0..ci];
    const rest = d[ci + 1 ..];
    const dot = std.mem.indexOfScalar(u8, rest, '.') orelse rest.len;
    const ns = rest[0..dot];
    return .{ .host = if (host.len == 0) null else host, .num = std.fmt.parseInt(u32, ns, 10) catch return null, .num_str = ns, .path_override = null };
}
fn pad4Len(n: usize) usize {
    return (4 - (n % 4)) % 4;
}
fn envStr(name: [*:0]const u8) ?[]const u8 {
    const p = std.c.getenv(name) orelse return null;
    return std.mem.span(p);
}
fn fieldBE(data: []const u8, pos: *usize) ?[]const u8 {
    if (pos.* + 2 > data.len) return null;
    const n: usize = std.mem.readInt(u16, data[pos.*..][0..2], .big);
    pos.* += 2;
    if (pos.* + n > data.len) return null;
    defer pos.* += n;
    return data[pos.* .. pos.* + n];
}
fn findCookie(alloc: std.mem.Allocator, io: std.Io, disp_num: []const u8) ?Auth {
    const path = envStr("XAUTHORITY") orelse blk: {
        const home = envStr("HOME") orelse return null;
        break :blk std.fmt.allocPrint(alloc, "{s}/.Xauthority", .{home}) catch return null;
    };
    var f = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer f.close(io);
    const st = f.stat(io) catch return null;
    var buf: [8192]u8 = undefined;
    var fr = f.reader(io, &buf);
    const data = fr.interface.readAllocAll(alloc, @intCast(st.size)) catch return null;
    var pos: usize = 0;
    while (pos + 2 <= data.len) {
        pos += 2;
        _ = fieldBE(data, &pos) orelse return null;
        const number = fieldBE(data, &pos) orelse return null;
        const name = fieldBE(data, &pos) orelse return null;
        const auth_data = fieldBE(data, &pos) orelse return null;
        if (std.mem.eql(u8, number, disp_num)) {
            return .{ .name = alloc.dupe(u8, name) catch return null, .data = alloc.dupe(u8, auth_data) catch return null };
        }
    }
    return null;
}
fn parseSetup(buf: []const u8) ?SetupInfo {
    if (buf.len < 40) return null;
    const vendor_len: usize = std.mem.readInt(u16, buf[24..][0..2], .little);
    const nformats: usize = buf[29];
    const screen_off: usize = 40 + vendor_len + pad4Len(vendor_len) + 8 * nformats;
    if (screen_off + 40 > buf.len) return null;
    return .{
        .base = std.mem.readInt(u32, buf[12..][0..4], .little),
        .mask = std.mem.readInt(u32, buf[16..][0..4], .little),
        .root = std.mem.readInt(u32, buf[screen_off..][0..4], .little),
        .visual = std.mem.readInt(u32, buf[screen_off + 32 ..][0..4], .little),
        .depth = buf[screen_off + 38],
        .min_kc = buf[34],
        .max_kc = buf[35],
    };
}

const Conn = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,
    rbuf: [8192]u8 = undefined,
    wbuf: [8192]u8 = undefined,
    reader: std.Io.net.Stream.Reader,
    writer: std.Io.net.Stream.Writer,
    seq: u32 = 0,
    next_id: u32 = 1,
    base: u32 = 0,
    mask: u32 = 0,
    root: u32 = 0,
    visual: u32 = 0,
    depth: u8 = 24,
    min_kc: u8 = 8,
    max_kc: u8 = 255,
    keysyms: []u32 = &.{},
    keysyms_per: usize = 0,

    fn allocId(self: *Conn) u32 {
        defer self.next_id += 1;
        return self.base | (self.next_id & self.mask);
    }
    fn send(self: *Conn, bytes: []const u8) !void {
        self.seq += 1;
        try self.writer.interface.writeAll(bytes);
        try self.writer.interface.flush();
    }
    fn skipExtra(self: *Conn, pkt: *const [32]u8) !void {
        var rem: usize = @as(usize, std.mem.readInt(u32, pkt[4..][0..4], .little)) * 4;
        var tmp: [8192]u8 = undefined;
        while (rem > 0) {
            const n = @min(rem, tmp.len);
            try self.reader.interface.readSliceAll(tmp[0..n]);
            rem -= n;
        }
    }
    fn keysymFor(self: *Conn, keycode: u8, state: u16) u32 {
        if (self.keysyms_per == 0 or keycode < self.min_kc) return 0;
        const idx: usize = @as(usize, keycode - self.min_kc) * self.keysyms_per;
        if (idx >= self.keysyms.len) return 0;
        var ks = self.keysyms[idx];
        if ((state & 1) != 0 and self.keysyms_per > 1 and self.keysyms[idx + 1] != 0) ks = self.keysyms[idx + 1];
        return ks;
    }
};

fn connectStream(alloc: std.mem.Allocator, io: std.Io, disp: DisplayAddr) !std.Io.net.Stream {
    if (disp.path_override) |path| {
        const ua = try std.Io.net.UnixAddress.init(path);
        return ua.connect(io);
    }
    const h = disp.host;
    if (h == null or std.mem.eql(u8, h.?, "unix")) {
        const path = try std.fmt.allocPrint(alloc, "/tmp/.X11-unix/X{d}", .{disp.num});
        const ua = try std.Io.net.UnixAddress.init(path);
        return ua.connect(io) catch blk: {
            const addr = try std.Io.net.IpAddress.parse("127.0.0.1", @intCast(6000 + disp.num));
            break :blk try addr.connect(io, .{ .mode = .stream });
        };
    }
    const addr = try std.Io.net.IpAddress.parse(h.?, @intCast(6000 + disp.num));
    return addr.connect(io, .{ .mode = .stream });
}

fn readSetup(conn: *Conn) !SetupInfo {
    var hdr: [8]u8 = undefined;
    try conn.reader.interface.readSliceAll(&hdr);
    const extra_len: usize = @as(usize, std.mem.readInt(u16, hdr[6..][0..2], .little)) * 4;
    const extra = try conn.alloc.alloc(u8, extra_len);
    defer conn.alloc.free(extra);
    if (extra_len > 0) try conn.reader.interface.readSliceAll(extra);
    switch (hdr[0]) {
        1 => {
            const buf = try conn.alloc.alloc(u8, 8 + extra_len);
            defer conn.alloc.free(buf);
            @memcpy(buf[0..8], &hdr);
            @memcpy(buf[8..], extra);
            return parseSetup(buf) orelse return error.InvalidSetup;
        },
        0 => return error.XAuthFailed,
        else => return error.XAuthMore,
    }
}

fn connectOnce(alloc: std.mem.Allocator, io: std.Io, disp: DisplayAddr, auth: Auth) !*Conn {
    const stream = try connectStream(alloc, io, disp);
    const conn = try alloc.create(Conn);
    conn.alloc = alloc;
    conn.io = io;
    conn.stream = stream;
    conn.reader = stream.reader(io, &conn.rbuf);
    conn.writer = stream.writer(io, &conn.wbuf);
    var head: [12]u8 = @splat(0);
    head[0] = 'l';
    std.mem.writeInt(u16, head[2..][0..2], 11, .little);
    std.mem.writeInt(u16, head[6..][0..2], @intCast(auth.name.len), .little);
    std.mem.writeInt(u16, head[8..][0..2], @intCast(auth.data.len), .little);
    try conn.writer.interface.writeAll(&head);
    try conn.writer.interface.writeAll(auth.name);
    const np = pad4Len(auth.name.len);
    const dp = pad4Len(auth.data.len);
    if (np > 0) try conn.writer.interface.writeAll(Z3[0..np]);
    try conn.writer.interface.writeAll(auth.data);
    if (dp > 0) try conn.writer.interface.writeAll(Z3[0..dp]);
    try conn.writer.interface.flush();
    const setup = readSetup(conn) catch |e| {
        stream.socket.close(io);
        return e;
    };
    conn.base = setup.base;
    conn.mask = setup.mask;
    conn.root = setup.root;
    conn.visual = setup.visual;
    conn.depth = setup.depth;
    conn.min_kc = setup.min_kc;
    conn.max_kc = setup.max_kc;
    return conn;
}

fn fetchKeysyms(conn: *Conn) !void {
    var req: [8]u8 = @splat(0);
    req[0] = 101;
    req[1] = conn.min_kc;
    std.mem.writeInt(u16, req[2..][0..2], 2, .little);
    req[4] = conn.max_kc -% conn.min_kc +% 1;
    try conn.send(&req);
    var pkt: [32]u8 = undefined;
    while (true) {
        try conn.reader.interface.readSliceAll(&pkt);
        switch (pkt[0]) {
            1 => {
                const per: usize = pkt[1];
                const extra_len: usize = @as(usize, std.mem.readInt(u32, pkt[4..][0..4], .little)) * 4;
                const extra = try conn.alloc.alloc(u8, extra_len);
                defer conn.alloc.free(extra);
                if (extra_len > 0) try conn.reader.interface.readSliceAll(extra);
                const count: usize = conn.max_kc -% conn.min_kc +% 1;
                conn.keysyms_per = per;
                conn.keysyms = try conn.alloc.alloc(u32, count * per);
                @memset(conn.keysyms, 0);
                const n = @min(extra_len / 4, conn.keysyms.len);
                for (0..n) |i| conn.keysyms[i] = std.mem.readInt(u32, extra[i * 4 ..][0..4], .little);
                return;
            },
            0 => continue,
            else => {
                if (pkt[0] >= 35) try conn.skipExtra(&pkt);
                continue;
            },
        }
    }
}

fn w16(b: *std.ArrayList(u8), alloc: std.mem.Allocator, v: u16) !void {
    var t: [2]u8 = undefined;
    std.mem.writeInt(u16, &t, v, .little);
    try b.appendSlice(alloc, &t);
}
fn w32(b: *std.ArrayList(u8), alloc: std.mem.Allocator, v: u32) !void {
    var t: [4]u8 = undefined;
    std.mem.writeInt(u32, &t, v, .little);
    try b.appendSlice(alloc, &t);
}
fn wi16(b: *std.ArrayList(u8), alloc: std.mem.Allocator, v: i16) !void {
    try w16(b, alloc, @bitCast(v));
}

const Gui = struct {
    alloc: std.mem.Allocator,
    conn: *Conn,
    page: *page_mod.Page,
    window_id: u32,
    gc_id: u32,
    bgra: []u8 = &.{},
};

fn renderFrame(g: *Gui) !void {
    const fb = g.page.captureFramebuffer(g.alloc) catch return;
    defer g.alloc.free(fb.rgba);
    const need: usize = @as(usize, fb.w) * fb.h * 4;
    if (g.bgra.len != need) {
        if (g.bgra.len > 0) g.alloc.free(g.bgra);
        g.bgra = try g.alloc.alloc(u8, need);
    }
    var i: usize = 0;
    while (i + 4 <= fb.rgba.len) : (i += 4) {
        g.bgra[i] = fb.rgba[i + 2];
        g.bgra[i + 1] = fb.rgba[i + 1];
        g.bgra[i + 2] = fb.rgba[i];
        g.bgra[i + 3] = fb.rgba[i + 3];
    }
    const w: usize = fb.w;
    const h: usize = fb.h;
    const max_data: usize = 65535 * 4 - 24;
    const band_rows: usize = @max(1, max_data / @max(1, w * 4));
    var dst_y: usize = 0;
    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(g.alloc);
    while (dst_y < h) {
        const rows = @min(band_rows, h - dst_y);
        const data_len = w * rows * 4;
        req.clearRetainingCapacity();
        try req.appendSlice(g.alloc, &.{ 72, 2 });
        try w16(&req, g.alloc, @intCast((24 + data_len) / 4));
        try w32(&req, g.alloc, g.window_id);
        try w32(&req, g.alloc, g.gc_id);
        try w16(&req, g.alloc, @intCast(w));
        try w16(&req, g.alloc, @intCast(rows));
        try wi16(&req, g.alloc, 0);
        try wi16(&req, g.alloc, @intCast(dst_y));
        try req.appendSlice(g.alloc, &.{ 0, g.conn.depth, 0, 0 });
        g.conn.seq += 1;
        try g.conn.writer.interface.writeAll(req.items);
        try g.conn.writer.interface.writeAll(g.bgra[dst_y * w * 4 ..][0..data_len]);
        try g.conn.writer.interface.flush();
        dst_y += rows;
    }
}

const CdpArgs = struct { gpa: std.mem.Allocator, io: std.Io, port: u16 };
fn cdpMain(a: CdpArgs) void {
    cdp.serve(a.gpa, a.io, a.port) catch {};
}
fn startCdp(alloc: std.mem.Allocator, io: std.Io, port: u16, page: *page_mod.Page, ctx: *page_mod.Context) !void {
    cdp.setAdopted(page, ctx);
    const t = try std.Thread.spawn(.{}, cdpMain, .{CdpArgs{ .gpa = alloc, .io = io, .port = port }});
    t.detach();
}

pub fn run(alloc: std.mem.Allocator, io: std.Io, url: []const u8, width: u32, height: u32, cdp_port: ?u16) !void {
    var ctx = try page_mod.Context.init(alloc, io);
    const page = try alloc.create(page_mod.Page);
    page.* = try page_mod.Page.init(alloc, &ctx, url);
    try page.setViewport(width, height);
    try page.goto(url);
    _ = try page.ensureEngine();
    if (cdp_port) |p| startCdp(alloc, io, p, page, &ctx) catch {};
    const disp_str = envStr("DISPLAY") orelse ":0";
    const disp = parseDisplay(disp_str) orelse return error.InvalidDisplay;
    const conn = connectOnce(alloc, io, disp, .{ .name = "", .data = "" }) catch |e| blk: {
        if (e != error.XAuthFailed and e != error.XAuthMore and e != error.ConnectionRefused) return e;
        const cookie = findCookie(alloc, io, disp.num_str) orelse return e;
        break :blk try connectOnce(alloc, io, disp, cookie);
    };
    fetchKeysyms(conn) catch {};
    const window_id = conn.allocId();
    const gc_id = conn.allocId();
    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(alloc);
    const event_mask: u32 = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 13) | (1 << 15) | (1 << 17);
    try req.appendSlice(alloc, &.{ 1, 0 });
    try w16(&req, alloc, 10);
    try w32(&req, alloc, window_id);
    try w32(&req, alloc, conn.root);
    try wi16(&req, alloc, 0);
    try wi16(&req, alloc, 0);
    try w16(&req, alloc, @intCast(width));
    try w16(&req, alloc, @intCast(height));
    try w16(&req, alloc, 0);
    try w16(&req, alloc, 1);
    try w32(&req, alloc, conn.visual);
    try w32(&req, alloc, 0x802);
    try w32(&req, alloc, 0xFFFFFF);
    try w32(&req, alloc, event_mask);
    try conn.send(req.items);
    req.clearRetainingCapacity();
    const title = try std.fmt.allocPrint(alloc, "Sleepycat - {s}", .{url});
    try req.appendSlice(alloc, &.{ 18, 0 });
    try w16(&req, alloc, @intCast((24 + title.len + pad4Len(title.len)) / 4));
    try w32(&req, alloc, window_id);
    try w32(&req, alloc, 39);
    try w32(&req, alloc, 31);
    try req.appendSlice(alloc, &.{ 8, 0, 0, 0 });
    try w32(&req, alloc, @intCast(title.len));
    try req.appendSlice(alloc, title);
    const tp = pad4Len(title.len);
    if (tp > 0) try req.appendSlice(alloc, Z3[0..tp]);
    try conn.send(req.items);
    req.clearRetainingCapacity();
    try req.appendSlice(alloc, &.{ 55, 0 });
    try w16(&req, alloc, 4);
    try w32(&req, alloc, gc_id);
    try w32(&req, alloc, window_id);
    try w32(&req, alloc, 0);
    try conn.send(req.items);
    req.clearRetainingCapacity();
    try req.appendSlice(alloc, &.{ 8, 0 });
    try w16(&req, alloc, 2);
    try w32(&req, alloc, window_id);
    try conn.send(req.items);
    var g = Gui{ .alloc = alloc, .conn = conn, .page = page, .window_id = window_id, .gc_id = gc_id };
    {
        page_mod.guiLock();
        defer page_mod.guiUnlock();
        try renderFrame(&g);
    }
    var pkt: [32]u8 = undefined;
    while (true) {
        conn.reader.interface.readSliceAll(&pkt) catch break;
        page_mod.guiLock();
        defer page_mod.guiUnlock();
        switch (pkt[0]) {
            1, 35...255 => try conn.skipExtra(&pkt),
            0 => continue,
            2 => {
                const kc = pkt[1];
                const state = std.mem.readInt(u16, pkt[28..][0..2], .little);
                const ks = conn.keysymFor(kc, state);
                if (ks == 0xFF08) {
                    input.backspace(alloc, page);
                    try renderFrame(&g);
                } else if (ks >= 32 and ks != 0x7F) {
                    input.appendText(alloc, page, ks);
                    try renderFrame(&g);
                }
            },
            4 => {
                if (pkt[1] != 1) continue;
                const x: f64 = @floatFromInt(std.mem.readInt(i16, pkt[24..][0..2], .little));
                const y: f64 = @floatFromInt(std.mem.readInt(i16, pkt[26..][0..2], .little));
                if (page.elementAtPoint(x, y)) |hit| {
                    _ = page.dispatchOnNode(hit, "mousedown", true);
                    if (hit.kind == .element and (std.mem.eql(u8, hit.tag, "input") or std.mem.eql(u8, hit.tag, "textarea"))) input.focusElement(alloc, page, hit);
                    page.pumpWorkers();
                    try renderFrame(&g);
                }
            },
            5 => {
                if (pkt[1] != 1) continue;
                const x: f64 = @floatFromInt(std.mem.readInt(i16, pkt[24..][0..2], .little));
                const y: f64 = @floatFromInt(std.mem.readInt(i16, pkt[26..][0..2], .little));
                if (page.elementAtPoint(x, y)) |hit| {
                    _ = page.dispatchOnNode(hit, "mouseup", true);
                    page.clickNode(hit);
                    page.pumpWorkers();
                    try renderFrame(&g);
                }
            },
            6 => {
                const x: f64 = @floatFromInt(std.mem.readInt(i16, pkt[24..][0..2], .little));
                const y: f64 = @floatFromInt(std.mem.readInt(i16, pkt[26..][0..2], .little));
                if (page.elementAtPoint(x, y)) |hit| {
                    _ = page.dispatchOnNode(hit, "mousemove", true);
                }
            },
            12 => try renderFrame(&g),
            22 => {
                const w: u32 = std.mem.readInt(u16, pkt[20..][0..2], .little);
                const h: u32 = std.mem.readInt(u16, pkt[22..][0..2], .little);
                if (w > 0 and h > 0) {
                    page.setViewport(w, h) catch {};
                    page.pumpWorkers();
                    try renderFrame(&g);
                }
            },
            34 => fetchKeysyms(conn) catch {},
            else => continue,
        }
    }
}

test "x11 parse display" {
    const a = parseDisplay(":0").?;
    try std.testing.expectEqual(@as(u32, 0), a.num);
    try std.testing.expect(a.host == null);
    const b = parseDisplay("127.0.0.1:99").?;
    try std.testing.expectEqual(@as(u32, 99), b.num);
    try std.testing.expectEqualSlices(u8, "127.0.0.1", b.host.?);
    const c = parseDisplay("host.example:2.0").?;
    try std.testing.expectEqual(@as(u32, 2), c.num);
    try std.testing.expect(parseDisplay("noport") == null);
}
test "x11 parse setup" {
    var buf: [128]u8 = @splat(0);
    buf[0] = 1;
    std.mem.writeInt(u32, buf[12..][0..4], 0x100000, .little);
    std.mem.writeInt(u32, buf[16..][0..4], 0x1FFFFF, .little);
    std.mem.writeInt(u16, buf[24..][0..2], 5, .little);
    buf[29] = 1;
    buf[34] = 8;
    buf[35] = 255;
    const screen_off: usize = 40 + 5 + pad4Len(5) + 8;
    std.mem.writeInt(u32, buf[screen_off..][0..4], 0x123, .little);
    std.mem.writeInt(u32, buf[screen_off + 32 ..][0..4], 0x21, .little);
    buf[screen_off + 38] = 24;
    const s = parseSetup(&buf).?;
    try std.testing.expectEqual(@as(u32, 0x100000), s.base);
    try std.testing.expectEqual(@as(u32, 0x1FFFFF), s.mask);
    try std.testing.expectEqual(@as(u32, 0x123), s.root);
    try std.testing.expectEqual(@as(u32, 0x21), s.visual);
    try std.testing.expectEqual(@as(u8, 24), s.depth);
    try std.testing.expectEqual(@as(u8, 8), s.min_kc);
    try std.testing.expectEqual(@as(u8, 255), s.max_kc);
}

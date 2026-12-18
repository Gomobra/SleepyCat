const std = @import("std");
const builtin = @import("builtin");
const page_mod = @import("../browser/page.zig");
const input = @import("input.zig");
const cdp = @import("../server/cdp.zig");

const CdpArgs = struct { gpa: std.mem.Allocator, io: std.Io, port: u16 };
fn cdpMain(a: CdpArgs) void {
    cdp.serve(a.gpa, a.io, a.port) catch {};
}
fn startCdp(alloc: std.mem.Allocator, io: std.Io, port: u16, page: *page_mod.Page, ctx: *page_mod.Context) !void {
    cdp.setAdopted(page, ctx);
    const t = try std.Thread.spawn(.{}, cdpMain, .{CdpArgs{ .gpa = alloc, .io = io, .port = port }});
    t.detach();
}

const TermSize = struct { w: u32, h: u32 };

const TIOCGWINSZ = 0x5413;

const CSBI = extern struct {
    dwSize: extern struct { X: i16, Y: i16 },
    dwCursorPosition: extern struct { X: i16, Y: i16 },
    wAttributes: u16,
    wWindow: extern struct { Left: i16, Top: i16, Right: i16, Bottom: i16 },
    dwMaximumWindowSize: extern struct { X: i16, Y: i16 },
};
extern "kernel32" fn GetStdHandle(i32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetConsoleScreenBufferInfo(?*anyopaque, *CSBI) callconv(.winapi) i32;
extern "kernel32" fn SetConsoleMode(?*anyopaque, u32) callconv(.winapi) i32;

fn termSize(alloc: std.mem.Allocator) TermSize {
    if (builtin.os.tag == .windows) {
        const h = GetStdHandle(-11) orelse return .{ .w = 100, .h = 30 };
        var info: CSBI = undefined;
        if (GetConsoleScreenBufferInfo(h, &info) != 0) {
            const w: u32 = @intCast(info.dwMaximumWindowSize.X);
            const hgt: u32 = @intCast(info.dwMaximumWindowSize.Y);
            if (w > 0 and hgt > 0) return .{ .w = w, .h = hgt };
        }
        return .{ .w = 100, .h = 30 };
    }
    var ws: extern struct {
        ws_row: u16,
        ws_col: u16,
        ws_xpixel: u16,
        ws_ypixel: u16,
    } = undefined;
    const rc = std.os.linux.ioctl(0, TIOCGWINSZ, @intFromPtr(&ws));
    if (rc == 0 and ws.ws_col > 0 and ws.ws_row > 0) {
        return .{ .w = ws.ws_col, .h = ws.ws_row };
    }
    _ = alloc;
    return .{ .w = 100, .h = 30 };
}

const Input = struct {
    quit: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    dirty: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn threadFn(alloc: std.mem.Allocator, io: std.Io, page: *page_mod.Page, self: *Input) void {
        var buf: [64]u8 = undefined;
        var stdin = std.Io.File.stdin().reader(io, &buf);
        while (!self.quit.load(.seq_cst)) {
            const n = stdin.interface.readSliceShort(&buf) catch {
                std.Io.sleep(io, .fromMilliseconds(100), .awake) catch {};
                continue;
            };
            if (n == 0) {
                std.Io.sleep(io, .fromMilliseconds(100), .awake) catch {};
                continue;
            }
            var i: usize = 0;
            while (i < n) {
                if (self.quit.load(.seq_cst)) break;
                if (buf[i] == 'q' or buf[i] == 0x03) {
                    self.quit.store(true, .seq_cst);
                    break;
                }
                if (buf[i] == 0x1b and i + 2 < n and buf[i + 1] == '[') {
                    const code = buf[i + 2];
                    i += 3;
                    const dy: f64 = switch (code) {
                        'A' => -20,
                        'B' => 20,
                        else => 0,
                    };
                    const dx: f64 = switch (code) {
                        'D' => -20,
                        'C' => 20,
                        else => 0,
                    };
                    if (dy != 0 or dx != 0) {
                        const expr = std.fmt.allocPrint(alloc, "window.scrollBy({d},{d})", .{ dx, dy }) catch return;
                        _ = page.eval(expr) catch {};
                        self.dirty.store(true, .seq_cst);
                    }
                    continue;
                }
                if (buf[i] == 0x7f or buf[i] == 0x08) {
                    input.backspace(alloc, page);
                    self.dirty.store(true, .seq_cst);
                    i += 1;
                    continue;
                }
                if (buf[i] >= 0x20 and buf[i] != 0x7f) {
                    input.appendText(alloc, page, buf[i]);
                    self.dirty.store(true, .seq_cst);
                }
                i += 1;
            }
        }
    }
};

fn enableVt() void {
    if (builtin.os.tag == .windows) {
        _ = SetConsoleMode(GetStdHandle(-11), 0x0004);
    }
}

pub fn run(alloc: std.mem.Allocator, io: std.Io, url: []const u8, width: u32, height: u32, cdp_port: ?u16) !void {
    var ctx = try page_mod.Context.init(alloc, io);
    const page = try alloc.create(page_mod.Page);
    page.* = try page_mod.Page.init(alloc, &ctx, url);
    var w = width;
    var h = height;
    if (w == 0 or h == 0) {
        const ts = termSize(alloc);
        w = ts.w;
        h = ts.h;
    }
    if (std.mem.startsWith(u8, url, "file:")) {
        const path = if (url.len > 7 and url[7] == '/') url[8..] else url[5..];
        const f = try std.Io.Dir.openFileAbsolute(io, path, .{});
        defer f.close(io);
        var fbuf: [8192]u8 = undefined;
        var fr = f.reader(io, &fbuf);
        const st = try f.stat(io);
        const html = try fr.interface.readAllocAll(alloc, @intCast(st.size));
        try page.loadHtml(html, url);
    } else {
        try page.goto(url);
    }
    try page.setViewport(@intCast(@max(20, w)), @intCast(@max(10, h)));
    _ = try page.ensureEngine();
    for (0..20) |_| {
        page.pumpWorkers();
        std.Io.sleep(io, .fromMilliseconds(100), .awake) catch {};
    }
    if (cdp_port) |p| startCdp(alloc, io, p, page, &ctx) catch {};

    enableVt();
    var ob: [64]u8 = undefined;
    var ow = std.Io.File.stdout().writer(io, &ob);
    ow.interface.writeAll("\x1b[?25l\x1b[2J\x1b[H") catch {};
    ow.interface.flush() catch {};

    var inp = Input{};
    const th = try std.Thread.spawn(.{}, Input.threadFn, .{ alloc, io, page, &inp });
    th.detach();

    var out_buf: [1 << 20]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &out_buf);
    var last_fg: u32 = 0xFFFFFFFE;
    var last_bg: u32 = 0xFFFFFFFE;
    var tick: u64 = 0;
    while (!inp.quit.load(.seq_cst)) {
        if (page_mod.gui_dirty.swap(false, .seq_cst) or inp.dirty.swap(false, .seq_cst) or tick >= 20) {
            tick = 0;
            page_mod.guiLock();
            const fb = page.captureFramebuffer(alloc) catch {
                page_mod.guiUnlock();
                std.Io.sleep(io, .fromMilliseconds(200), .awake) catch {};
                continue;
            };
            page_mod.guiUnlock();
            const cols: usize = @max(1, fb.w);
            const rows: usize = @max(1, fb.h);
            var y: usize = 0;
            while (y < rows) : (y += 2) {
                try fw.interface.writeAll("\x1b[");
                try fw.interface.print("{d}", .{ y / 2 + 1 });
                try fw.interface.writeAll(";1H");
                var x: usize = 0;
                while (x < cols) : (x += 1) {
                    const ti = (y * cols + x) * 4;
                    const bi = (@min(rows - 1, y + 1) * cols + x) * 4;
                    const top = std.mem.readInt(u32, fb.rgba[ti..][0..4], .little);
                    const bottom = std.mem.readInt(u32, fb.rgba[bi..][0..4], .little);
                    if (top != last_fg or bottom != last_bg) {
                        if (top != last_fg) {
                            try fw.interface.print("\x1b[38;2;{d};{d};{d}m", .{ top & 0xFF, (top >> 8) & 0xFF, (top >> 16) & 0xFF });
                            last_fg = top;
                        }
                        if (bottom != last_bg) {
                            try fw.interface.print("\x1b[48;2;{d};{d};{d}m", .{ bottom & 0xFF, (bottom >> 8) & 0xFF, (bottom >> 16) & 0xFF });
                            last_bg = bottom;
                        }
                    }
                    try fw.interface.writeAll("\xE2\x96\x80");
                }
                try fw.interface.writeAll("\x1b[0m");
            }
            last_fg = 0xFFFFFFFF;
            last_bg = 0xFFFFFFFF;
            try fw.interface.flush();
        }
        tick += 1;
        std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
    }
    ow.interface.writeAll("\x1b[0m\x1b[?25h\n") catch {};
    ow.interface.flush() catch {};
}

const std = @import("std");
const builtin = @import("builtin");
pub const dom = @import("dom/dom.zig");
pub const js = @import("js/engine.zig");
pub const page = @import("browser/page.zig");
pub const cdp = @import("server/cdp.zig");
pub const webdriver = @import("server/webdriver.zig");
pub const display = @import("display/win32.zig");
const tui = @import("display/tui.zig");
pub const x11 = @import("display/x11.zig");
pub const render = @import("render/render.zig");
pub const css = @import("render/css.zig");
pub const fontmod = @import("render/font.zig");
pub const imagemod = @import("render/image.zig");

pub fn main(min: std.process.Init.Minimal) !void {
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = std.heap.c_allocator;
    var it = try std.process.Args.Iterator.initAllocator(min.args, gpa);
    defer it.deinit();
    var args_list: std.ArrayList([]const u8) = .empty;
    defer args_list.deinit(gpa);
    while (it.next()) |a| {
        try args_list.append(gpa, a);
    }
    const args = args_list.items;
    var stdout_buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buf);
    const w = &stdout.interface;
    if (args.len < 2) {
        try w.print("usage: sleepycat fetch <url> [--dump] [--robots] | eval <js> | serve [--port 9222]\n", .{});
        try w.flush();
        return;
    }
    if (std.mem.eql(u8, args[1], "eval")) {
        if (args.len < 3) return error.MissingArgument;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var ctx = try page.Context.init(alloc, io);
        var pg = try page.Page.init(alloc, &ctx, "about:blank");
        _ = pg.eval(args[2]) catch |err| {
            try w.print("error: {s}: {s}\n", .{ @errorName(err), pg.last_eval_text });
            try w.flush();
            return;
        };
        try w.print("{s}\n", .{pg.last_eval_text});
        try w.flush();
        return;
    }
    if (std.mem.eql(u8, args[1], "fetch")) {
        if (args.len < 3) return error.MissingArgument;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var ctx = try page.Context.init(alloc, io);
        for (args[3..]) |a| {
            if (std.mem.eql(u8, a, "--robots")) ctx.obey_robots = true;
        }
        var pg = try page.Page.init(alloc, &ctx, args[2]);
        try pg.goto(args[2]);
        const out = try dom.outerHtml(alloc, pg.doc.?);
        try w.writeAll(out);
        try w.writeByte('\n');
        try w.flush();
        return;
    }
    if (std.mem.eql(u8, args[1], "screenshot")) {
        if (args.len < 4) return error.MissingArgument;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var ctx = try page.Context.init(alloc, io);
        var pg = try page.Page.init(alloc, &ctx, args[2]);
        var i: usize = 4;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--width") and i + 1 < args.len) {
                pg.viewport_w = std.fmt.parseInt(u32, args[i + 1], 10) catch pg.viewport_w;
                i += 1;
            } else if (std.mem.eql(u8, args[i], "--height") and i + 1 < args.len) {
                pg.viewport_h = std.fmt.parseInt(u32, args[i + 1], 10) catch pg.viewport_h;
                i += 1;
            }
        }
        if (std.mem.startsWith(u8, args[2], "file:")) {
            pg.viewport_w = @max(1, pg.viewport_w);
            const path = args[2][5..];
            var f = try std.Io.Dir.openFileAbsolute(io, path, .{});
            defer f.close(io);
            var buf: [8192]u8 = undefined;
            var fr = f.reader(io, &buf);
            const st = try f.stat(io);
            const html = try fr.interface.readAllocAll(alloc, @intCast(st.size));
            try pg.loadHtml(html, args[2]);
        } else {
            try pg.goto(args[2]);
        }
        const png = try pg.captureScreenshotPng(alloc, null);
        var out = try std.Io.Dir.cwd().createFile(io, args[3], .{});
        defer out.close(io);
        var obuf: [8192]u8 = undefined;
        var ow = out.writer(io, &obuf);
        try ow.interface.writeAll(png);
        try ow.interface.flush();
        return;
    }
    if (std.mem.eql(u8, args[1], "gui")) {
        if (args.len < 3) return error.MissingArgument;
        var gw: u32 = 800;
        var gh: u32 = 600;
        var cdp_port: ?u16 = null;
        var i: usize = 3;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--width") and i + 1 < args.len) {
                gw = std.fmt.parseInt(u32, args[i + 1], 10) catch gw;
                i += 1;
            } else if (std.mem.eql(u8, args[i], "--height") and i + 1 < args.len) {
                gh = std.fmt.parseInt(u32, args[i + 1], 10) catch gh;
                i += 1;
            } else if (std.mem.eql(u8, args[i], "--cdp-port") and i + 1 < args.len) {
                cdp_port = std.fmt.parseInt(u16, args[i + 1], 10) catch null;
                i += 1;
            }
        }
        const backend_env = if (std.c.getenv("SLEEPYCAT_DISPLAY_BACKEND")) |p| std.mem.span(p) else "";
        if (std.mem.eql(u8, backend_env, "tui")) {
            try tui.run(gpa, io, args[2], gw, gh, cdp_port);
        } else if (std.mem.eql(u8, backend_env, "x11")) {
            try x11.run(gpa, io, args[2], gw, gh, cdp_port);
        } else if (builtin.os.tag == .windows) {
            try display.run(gpa, io, args[2], gw, gh, cdp_port);
        } else if (builtin.os.tag == .linux) {
            try x11.run(gpa, io, args[2], gw, gh, cdp_port);
        } else return error.UnsupportedPlatform;
        return;
    }
    if (std.mem.eql(u8, args[1], "tui")) {
        if (args.len < 3) return error.MissingArgument;
        var gw: u32 = 0;
        var gh: u32 = 0;
        var cdp_port: ?u16 = null;
        var i: usize = 3;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--width") and i + 1 < args.len) {
                gw = std.fmt.parseInt(u32, args[i + 1], 10) catch 0;
                i += 1;
            } else if (std.mem.eql(u8, args[i], "--height") and i + 1 < args.len) {
                gh = std.fmt.parseInt(u32, args[i + 1], 10) catch 0;
                i += 1;
            } else if (std.mem.eql(u8, args[i], "--cdp-port") and i + 1 < args.len) {
                cdp_port = std.fmt.parseInt(u16, args[i + 1], 10) catch null;
                i += 1;
            }
        }
        try tui.run(gpa, io, args[2], gw, gh, cdp_port);
        return;
    }
    if (std.mem.eql(u8, args[1], "webdriver")) {
        var port: u16 = 4444;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--port") and i + 1 < args.len) {
                port = std.fmt.parseInt(u16, args[i + 1], 10) catch return error.InvalidPort;
                i += 1;
            }
        }
        try webdriver.serve(gpa, io, port);
        return;
    }
    if (std.mem.eql(u8, args[1], "serve")) {
        var port: u16 = 9222;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--port") and i + 1 < args.len) {
                port = std.fmt.parseInt(u16, args[i + 1], 10) catch return error.InvalidPort;
                i += 1;
            }
        }
        try cdp.serve(gpa, io, port);
        return;
    }
    try w.print("unknown command: {s}\n", .{args[1]});
    try w.flush();
    return error.UnknownCommand;
}

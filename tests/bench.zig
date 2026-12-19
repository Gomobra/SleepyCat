const std = @import("std");
const page_mod = @import("page_mod");
const dom = page_mod.dom;

const Case = struct {
    name: []const u8,
    ms: f64,
    ops: usize,
};

fn nowMs(io: std.Io) f64 {
    const ts = std.Io.Timestamp.now(io, .awake);
    return @floatCast(@as(f64, @floatFromInt(ts.toMilliseconds())));
}

fn runCase(
    io: std.Io,
    alloc: std.mem.Allocator,
    label: []const u8,
    comptime f: fn (std.mem.Allocator, std.Io) anyerror!usize,
) !Case {
    var best: f64 = std.math.floatMax(f64);
    var ops: usize = 0;
    for (0..5) |_| {
        const t0 = nowMs(io);
        const n = try f(alloc, io);
        const dt = nowMs(io) - t0;
        if (dt < best) best = dt;
        ops = n;
    }
    return .{ .name = label, .ms = best, .ops = ops };
}

const HEAD =
    \\<!DOCTYPE html><html><head><title>bench</title>
    \\<style>body{font-family:sans-serif}div{margin:4px}</style>
    \\</head><body><div id="root">
;

const TAIL =
    \\</div>
    \\<script>var x=0;for(var i=0;i<1000;i++){x+=i;}document.title="done"+x;</script>
    \\</body></html>
;

fn buildHtml(alloc: std.mem.Allocator, divs: usize) ![]u8 {
    var row = std.ArrayList(u8).empty;
    defer row.deinit(alloc);
    for (0..divs) |i| {
        try row.print(alloc, "<div class='r'>row {d} <span class='t'>text {d}</span></div>\n", .{ i, i });
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, HEAD);
    try out.appendSlice(alloc, row.items);
    try out.appendSlice(alloc, TAIL);
    return out.toOwnedSlice(alloc);
}

fn benchParse(alloc: std.mem.Allocator, io: std.Io) !usize {
    _ = io;
    const html = try buildHtml(alloc, 500);
    defer alloc.free(html);
    const doc = try dom.parse(alloc, html);
    defer alloc.destroy(doc);
    return html.len;
}

fn benchQuery(alloc: std.mem.Allocator, io: std.Io) !usize {
    _ = io;
    const html = try buildHtml(alloc, 500);
    defer alloc.free(html);
    const doc = try dom.parse(alloc, html);
    defer alloc.destroy(doc);
    var found: usize = 0;
    for (0..50) |_| {
        const nodes = try dom.querySelectorAll(alloc, doc, "div.r");
        found += nodes.len;
    }
    return found;
}

fn benchEval(alloc: std.mem.Allocator, io: std.Io) !usize {
    const html = try buildHtml(alloc, 100);
    defer alloc.free(html);
    var ctx = try page_mod.page.Context.init(alloc, io);
    const page = try alloc.create(page_mod.page.Page);
    page.* = try page_mod.page.Page.init(alloc, &ctx, "about:blank");
    try page.loadHtml(html, "about:blank");
    var sum: u64 = 0;
    for (0..200) |_| {
        const v = try page.eval("document.querySelectorAll('div.r').length + (function(){var s=0;for(var i=0;i<1000;i++){s+=i;}return s;})()");
        sum += switch (v) { .num => @intFromFloat(v.num), else => 0 };
    }
    return sum;
}

pub fn main() !void {
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const alloc = std.heap.page_allocator;

    const cases = [_]Case{
        try runCase(io, alloc, "dom.parse(500 divs)", benchParse),
        try runCase(io, alloc, "querySelectorAll x50", benchQuery),
        try runCase(io, alloc, "page.eval x200", benchEval),
    };
    std.debug.print("Sleepycat benchmark (best of 5)\n", .{});
    for (cases) |c| {
        std.debug.print("  {s}  {d} ms  ({d} ops)\n", .{ c.name, c.ms, c.ops });
    }
}

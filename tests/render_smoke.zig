const std = @import("std");
const page_mod = @import("page_mod");

pub fn main() !void {
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const alloc = std.heap.page_allocator;
    var ctx = try page_mod.page.Context.init(alloc, io);
    const page = try alloc.create(page_mod.page.Page);
    defer alloc.destroy(page);
    page.* = try page_mod.page.Page.init(alloc, &ctx, "about:blank");
    try page.loadHtml("<html><body style=\"margin:0\"><h1 style=\"margin:0\">HelloTUI</h1></body></html>", "about:blank");
    try page.setViewport(300, 45);
    const fb = try page.captureFramebuffer(alloc);
    defer alloc.free(fb.rgba);
    var any: usize = 0;
    var top: usize = 0;
    const w: usize = fb.w;
    const h: usize = fb.h;
    for (0..h) |y| {
        for (0..w) |x| {
            const i = (y * w + x) * 4;
            if (fb.rgba[i] != 255 or fb.rgba[i + 1] != 255 or fb.rgba[i + 2] != 255) {
                any += 1;
                if (y < 20) top += 1;
            }
        }
    }
    if (any <= 100 or top <= 50) return error.RenderSmokeFailed;
    std.debug.print("SMOKE OK nonwhite={d} top20={d}\n", .{ any, top });
}
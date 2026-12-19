const std = @import("std");
const page_mod = @import("page_mod");
const dom = page_mod.dom;

pub fn main() !void {
    const html =
        \\<html><body><div class="r">a</div><div class="r">b</div><span class="r">c</span></body></html>
    ;
    const doc = try dom.parse(std.heap.page_allocator, html);
    const n1 = try dom.querySelectorAll(std.heap.page_allocator, doc, "div.r");
    std.debug.print("div.r = {d}\n", .{n1.len});
    const n2 = try dom.querySelectorAll(std.heap.page_allocator, doc, ".r");
    std.debug.print(".r = {d}\n", .{n2.len});
    const n3 = try dom.querySelectorAll(std.heap.page_allocator, doc, "div");
    std.debug.print("div = {d}\n", .{n3.len});
    const n4 = try dom.querySelectorAll(std.heap.page_allocator, doc, "span.r");
    std.debug.print("span.r = {d}\n", .{n4.len});
    const n5 = try dom.querySelectorAll(std.heap.page_allocator, doc, "div span");
    std.debug.print("div span = {d}\n", .{n5.len});
}

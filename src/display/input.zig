const std = @import("std");
const page_mod = @import("../browser/page.zig");
const dom = @import("../dom/dom.zig");
const js = @import("../js/engine.zig");

pub fn focusElement(alloc: std.mem.Allocator, page: *page_mod.Page, node: *dom.Node) void {
    _ = alloc;
    const e = page.ensureEngine() catch return;
    _ = js.setProperty(e, .{ .obj = e.global }, "__sleepycat_wd_el", page.wrapNode(node)) catch {};
    _ = page.eval("(() => { try { globalThis.__sleepycat_wd_el.focus(); } catch (_) {} })()") catch {};
}

pub fn appendText(alloc: std.mem.Allocator, page: *page_mod.Page, cp: u32) void {
    if (cp > 0x10FFFF) return;
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(@intCast(cp), &buf) catch return;
    const lit = std.json.Stringify.valueAlloc(alloc, buf[0..n], .{}) catch return;
    const expr = std.fmt.allocPrint(alloc, "(() => {{ const el = document.activeElement || document.body; if (el && (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA')) {{ el.value = (el.value || '') + {s}; el.dispatchEvent(new Event('input', {{bubbles:true}})); }} }})()", .{lit}) catch return;
    _ = page.eval(expr) catch {};
}

pub fn backspace(alloc: std.mem.Allocator, page: *page_mod.Page) void {
    _ = alloc;
    _ = page.eval("(() => { const el = document.activeElement; if (el && (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA')) { el.value = (el.value || '').slice(0, -1); el.dispatchEvent(new Event('input', {bubbles:true})); } })()") catch {};
}

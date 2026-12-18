const std = @import("std");
const builtin = @import("builtin");
const page_mod = @import("../browser/page.zig");
const dom = @import("../dom/dom.zig");
const js = @import("../js/engine.zig");
const input = @import("input.zig");
const cdp = @import("../server/cdp.zig");

const WNDPROC = *const fn (?*anyopaque, u32, usize, isize) callconv(.winapi) isize;
const WNDCLASSEXW = extern struct {
    cbSize: u32,
    style: u32,
    lpfnWndProc: WNDPROC,
    cbClsExtra: i32,
    cbWndExtra: i32,
    hInstance: ?*anyopaque,
    hIcon: ?*anyopaque,
    hCursor: ?*anyopaque,
    hbrBackground: ?*anyopaque,
    lpszMenuName: [*c]const u16,
    lpszClassName: [*c]const u16,
    hIconSm: ?*anyopaque,
};
const BITMAPINFO = extern struct {
    biSize: u32,
    biWidth: i32,
    biHeight: i32,
    biPlanes: u16,
    biBitCount: u16,
    biCompression: u32,
    biSizeImage: u32,
    biXPelsPerMeter: i32,
    biYPelsPerMeter: i32,
    biClrUsed: u32,
    biClrImportant: u32,
};
extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(.winapi) u16;
extern "user32" fn CreateWindowExW(u32, [*c]const u16, [*c]const u16, u32, i32, i32, i32, i32, ?*anyopaque, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "user32" fn ShowWindow(?*anyopaque, i32) callconv(.winapi) i32;
extern "user32" fn UpdateWindow(?*anyopaque) callconv(.winapi) i32;
extern "user32" fn GetMessageW(*anyopaque, ?*anyopaque, u32, u32) callconv(.winapi) i32;
extern "user32" fn PeekMessageW(*anyopaque, ?*anyopaque, u32, u32, u32) callconv(.winapi) i32;
extern "user32" fn TranslateMessage(*const anyopaque) callconv(.winapi) i32;
extern "user32" fn DispatchMessageW(*const anyopaque) callconv(.winapi) isize;
extern "user32" fn DefWindowProcW(?*anyopaque, u32, usize, isize) callconv(.winapi) isize;
extern "user32" fn PostQuitMessage(i32) callconv(.winapi) void;
extern "user32" fn GetDC(?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "user32" fn ReleaseDC(?*anyopaque, ?*anyopaque) callconv(.winapi) i32;
extern "user32" fn GetModuleHandleW([*c]const u16) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn StretchDIBits(?*anyopaque, i32, i32, i32, i32, i32, i32, i32, i32, *const anyopaque, *const BITMAPINFO, u32, u32) callconv(.winapi) i32;

const GuiState = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    page: *page_mod.Page,
    hwnd: ?*anyopaque = null,
    bgra: []u8 = &.{},
    fb_w: u32 = 0,
    fb_h: u32 = 0,
};
var g_state: ?*GuiState = null;

fn renderFrame(state: *GuiState) void {
    const hwnd = state.hwnd orelse return;
    const fb = state.page.captureFramebuffer(state.alloc) catch return;
    defer state.alloc.free(fb.rgba);
    const need: usize = @as(usize, fb.w) * fb.h * 4;
    if (state.bgra.len != need) {
        if (state.bgra.len > 0) state.alloc.free(state.bgra);
        state.bgra = state.alloc.alloc(u8, need) catch return;
    }
    var i: usize = 0;
    while (i + 4 <= fb.rgba.len) : (i += 4) {
        state.bgra[i] = fb.rgba[i + 2];
        state.bgra[i + 1] = fb.rgba[i + 1];
        state.bgra[i + 2] = fb.rgba[i];
        state.bgra[i + 3] = fb.rgba[i + 3];
    }
    state.fb_w = fb.w;
    state.fb_h = fb.h;
    const hdc = GetDC(hwnd) orelse return;
    defer _ = ReleaseDC(hwnd, hdc);
    const bmi = BITMAPINFO{
        .biSize = @sizeOf(BITMAPINFO),
        .biWidth = @intCast(fb.w),
        .biHeight = -@as(i32, @intCast(fb.h)),
        .biPlanes = 1,
        .biBitCount = 32,
        .biCompression = 0,
        .biSizeImage = @intCast(need),
        .biXPelsPerMeter = 0,
        .biYPelsPerMeter = 0,
        .biClrUsed = 0,
        .biClrImportant = 0,
    };
    _ = StretchDIBits(hdc, 0, 0, @intCast(fb.w), @intCast(fb.h), 0, 0, @intCast(fb.w), @intCast(fb.h), state.bgra.ptr, &bmi, 0, 0x00CC0020);
}

fn wndProc(hwnd: ?*anyopaque, msg: u32, wParam: usize, lParam: isize) callconv(.winapi) isize {
    const state = g_state orelse return DefWindowProcW(hwnd, msg, wParam, lParam);
    switch (msg) {
        0x000F => {
            page_mod.guiLock();
            defer page_mod.guiUnlock();
            renderFrame(state);
            return 0;
        },
        0x0005 => {
            page_mod.guiLock();
            defer page_mod.guiUnlock();
            const w: u32 = @intCast(lParam & 0xFFFF);
            const h: u32 = @intCast((lParam >> 16) & 0xFFFF);
            if (w > 0 and h > 0) {
                state.page.setViewport(w, h) catch {};
                state.page.pumpWorkers();
                renderFrame(state);
            }
            return 0;
        },
        0x0201 => {
            page_mod.guiLock();
            defer page_mod.guiUnlock();
            const x: f64 = @floatFromInt(@as(i16, @intCast(lParam & 0xFFFF)));
            const y: f64 = @floatFromInt(@as(i16, @intCast((lParam >> 16) & 0xFFFF)));
            if (state.page.elementAtPoint(x, y)) |hit| {
                _ = state.page.dispatchOnNode(hit, "mousedown", true);
                if (hit.kind == .element and (std.mem.eql(u8, hit.tag, "input") or std.mem.eql(u8, hit.tag, "textarea"))) input.focusElement(state.alloc, state.page, hit);
                state.page.pumpWorkers();
                renderFrame(state);
            }
            return 0;
        },
        0x0202 => {
            page_mod.guiLock();
            defer page_mod.guiUnlock();
            const x: f64 = @floatFromInt(@as(i16, @intCast(lParam & 0xFFFF)));
            const y: f64 = @floatFromInt(@as(i16, @intCast((lParam >> 16) & 0xFFFF)));
            if (state.page.elementAtPoint(x, y)) |hit| {
                _ = state.page.dispatchOnNode(hit, "mouseup", true);
                state.page.clickNode(hit);
                state.page.pumpWorkers();
                renderFrame(state);
            }
            return 0;
        },
        0x0200 => {
            page_mod.guiLock();
            defer page_mod.guiUnlock();
            const x: f64 = @floatFromInt(@as(i16, @intCast(lParam & 0xFFFF)));
            const y: f64 = @floatFromInt(@as(i16, @intCast((lParam >> 16) & 0xFFFF)));
            if (state.page.elementAtPoint(x, y)) |hit| {
                _ = state.page.dispatchOnNode(hit, "mousemove", true);
            }
            return 0;
        },
        0x0100 => {
            page_mod.guiLock();
            defer page_mod.guiUnlock();
            if (wParam == 8) {
                input.backspace(state.alloc, state.page);
                renderFrame(state);
            }
            return 0;
        },
        0x0102 => {
            page_mod.guiLock();
            defer page_mod.guiUnlock();
            const ch: u16 = @intCast(wParam);
            if (ch >= 32 and ch != 127) {
                input.appendText(state.alloc, state.page, ch);
                renderFrame(state);
            }
            return 0;
        },
        0x0002 => {
            PostQuitMessage(0);
            return 0;
        },
        else => return DefWindowProcW(hwnd, msg, wParam, lParam),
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

fn runWindows(alloc: std.mem.Allocator, io: std.Io, url: []const u8, width: u32, height: u32, cdp_port: ?u16) !void {
    var ctx = try page_mod.Context.init(alloc, io);
    const page = try alloc.create(page_mod.Page);
    page.* = try page_mod.Page.init(alloc, &ctx, url);
    try page.setViewport(width, height);
    try page.goto(url);
    _ = try page.ensureEngine();
    if (cdp_port) |p| startCdp(alloc, io, p, page, &ctx) catch {};
    const state = try alloc.create(GuiState);
    state.* = .{ .alloc = alloc, .io = io, .page = page };
    g_state = state;
    const class_name = std.unicode.utf8ToUtf16LeStringLiteral("Sleepycat");
    const wc = WNDCLASSEXW{
        .cbSize = @sizeOf(WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = &wndProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = GetModuleHandleW(null),
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = class_name,
        .hIconSm = null,
    };
    if (RegisterClassExW(&wc) == 0) return error.WindowRegistrationFailed;
    const title16 = try std.unicode.utf8ToUtf16LeAllocZ(alloc, try std.fmt.allocPrint(alloc, "Sleepycat - {s}", .{url}));
    const cw_default: i32 = -2147483648;
    const hwnd = CreateWindowExW(0, class_name, title16.ptr, 0x00CF0000, cw_default, cw_default, @intCast(width + 16), @intCast(height + 39), null, null, GetModuleHandleW(null), null) orelse return error.WindowCreationFailed;
    state.hwnd = hwnd;
    _ = ShowWindow(hwnd, 5);
    _ = UpdateWindow(hwnd);
    page_mod.guiLock();
    renderFrame(state);
    page_mod.guiUnlock();
    var msg_buf: [48]u8 align(8) = undefined;
    if (cdp_port != null) {
        while (true) {
            const r = PeekMessageW(@ptrCast(&msg_buf), null, 0, 0, 1);
            if (r != 0) {
                if (std.mem.readInt(u32, msg_buf[8..12], .little) == 0x0012) break;
                _ = TranslateMessage(@ptrCast(&msg_buf));
                _ = DispatchMessageW(@ptrCast(&msg_buf));
            } else {
                if (page_mod.gui_dirty.swap(false, .seq_cst)) {
                    page_mod.guiLock();
                    renderFrame(state);
                    page_mod.guiUnlock();
                }
                std.Io.sleep(io, .fromMilliseconds(16), .awake) catch {};
            }
        }
    } else {
        while (true) {
            const r = GetMessageW(@ptrCast(&msg_buf), null, 0, 0);
            if (r <= 0) break;
            _ = TranslateMessage(@ptrCast(&msg_buf));
            _ = DispatchMessageW(@ptrCast(&msg_buf));
        }
    }
}

pub fn run(alloc: std.mem.Allocator, io: std.Io, url: []const u8, width: u32, height: u32, cdp_port: ?u16) !void {
    if (builtin.os.tag == .windows) {
        return runWindows(alloc, io, url, width, height, cdp_port);
    }
    return error.UnsupportedPlatform;
}

const std = @import("std");
const builtin = @import("builtin");

pub const GlyphBitmap = struct {
    w: usize,
    h: usize,
    left: i32,
    top: i32,
    advance: f64,
    alpha: []const u8,
};

pub const Font = struct {
    alloc: std.mem.Allocator,
    data: []const u8,
    upem: u16,
    index_to_loc: i16,
    num_glyphs: u16,
    ascent: i16,
    descent: i16,
    num_h_metrics: u16,
    head_off: usize,
    maxp_off: usize,
    hhea_off: usize,
    hmtx_off: usize,
    loca_off: usize,
    glyf_off: usize,
    cmap_off: usize,

    fn u16be(data: []const u8, off: usize) u16 {
        return std.mem.readInt(u16, data[off..][0..2], .big);
    }
    fn i16be(data: []const u8, off: usize) i16 {
        return std.mem.readInt(i16, data[off..][0..2], .big);
    }
    fn u32be(data: []const u8, off: usize) u32 {
        return std.mem.readInt(u32, data[off..][0..4], .big);
    }
    fn tableOff(data: []const u8, tag: []const u8) ?usize {
        if (data.len < 12) return null;
        const num = u16be(data, 4);
        var i: usize = 0;
        while (i < num) : (i += 1) {
            const rec = 12 + i * 16;
            if (rec + 16 > data.len) return null;
            if (std.mem.eql(u8, data[rec..][0..4], tag)) {
                return u32be(data, rec + 8);
            }
        }
        return null;
    }
};

fn isAbsPath(p: []const u8) bool {
    if (p.len == 0) return false;
    if (p[0] == '/') return true;
    if (builtin.os.tag == .windows) {
        if (p.len >= 3 and p[1] == ':' and (p[2] == '\\' or p[2] == '/')) return true;
        if (p.len >= 2 and p[0] == '\\' and p[1] == '\\') return true;
    }
    return false;
}
pub fn loadFont(alloc: std.mem.Allocator, io: std.Io, path: []const u8) !*Font {
    if (!isAbsPath(path)) return error.InvalidFont;
    var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    const st = try file.stat(io);
    var rbuf: [8192]u8 = undefined;
    var reader = file.reader(io, &rbuf);
    const data = try reader.interface.readAllocAll(alloc, @intCast(st.size));
    return parseFont(alloc, data);
}
pub fn parseFont(alloc: std.mem.Allocator, data: []const u8) !*Font {
    const head_off = Font.tableOff(data, "head") orelse return error.InvalidFont;
    const maxp_off = Font.tableOff(data, "maxp") orelse return error.InvalidFont;
    const hhea_off = Font.tableOff(data, "hhea") orelse return error.InvalidFont;
    const hmtx_off = Font.tableOff(data, "hmtx") orelse return error.InvalidFont;
    const loca_off = Font.tableOff(data, "loca") orelse return error.InvalidFont;
    const glyf_off = Font.tableOff(data, "glyf") orelse return error.InvalidFont;
    const cmap_off = Font.tableOff(data, "cmap") orelse return error.InvalidFont;
    const f = try alloc.create(Font);
    f.* = .{
        .alloc = alloc,
        .data = data,
        .upem = Font.u16be(data, head_off + 18),
        .index_to_loc = Font.i16be(data, head_off + 50),
        .num_glyphs = Font.u16be(data, maxp_off + 4),
        .ascent = Font.i16be(data, hhea_off + 4),
        .descent = Font.i16be(data, hhea_off + 6),
        .num_h_metrics = Font.u16be(data, hhea_off + 34),
        .head_off = head_off,
        .maxp_off = maxp_off,
        .hhea_off = hhea_off,
        .hmtx_off = hmtx_off,
        .loca_off = loca_off,
        .glyf_off = glyf_off,
        .cmap_off = cmap_off,
    };
    return f;
}
pub fn loadDefault(alloc: std.mem.Allocator, io: std.Io) ?*Font {
    const candidates = [_][]const u8{
        "C:\\Windows\\Fonts\\arial.ttf",
        "C:\\Windows\\Fonts\\segoeui.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
        "/usr/share/fonts/TTF/DejaVuSans.ttf",
        "/system/fonts/Roboto-Regular.ttf",
        "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
    };
    if (std.c.getenv("SLEEPYCAT_FONT")) |p| {
        const path = std.mem.span(p);
        if (loadFont(alloc, io, path)) |f| return f else |_| {}
    }
    for (candidates) |cand| {
        if (loadFont(alloc, io, cand)) |f| return f else |_| continue;
    }
    return null;
}

const Pt = struct { x: f64, y: f64, on: bool };
const Contour = struct { pts: []Pt };

fn glyphOffset(f: *Font, gid: u16) [2]usize {
    if (f.index_to_loc == 0) {
        const a = Font.u16be(f.data, f.loca_off + @as(usize, gid) * 2) * 2;
        const b = Font.u16be(f.data, f.loca_off + (@as(usize, gid) + 1) * 2) * 2;
        return .{ a, b };
    }
    const a = Font.u32be(f.data, f.loca_off + @as(usize, gid) * 4);
    const b = Font.u32be(f.data, f.loca_off + (@as(usize, gid) + 1) * 4);
    return .{ a, b };
}
pub fn advanceWidth(f: *Font, gid: u16) f64 {
    const idx: usize = @min(gid, f.num_h_metrics - 1);
    return @floatFromInt(Font.u16be(f.data, f.hmtx_off + idx * 4));
}
fn cmapFormat4(f: *Font, off: usize, cp: u32) ?u16 {
    if (cp > 0xFFFF) return null;
    const seg_count = Font.u16be(f.data, off + 6) / 2;
    const end_off = off + 14;
    var s: usize = 0;
    while (s < seg_count) : (s += 1) {
        const end_code = Font.u16be(f.data, end_off + s * 2);
        if (cp <= end_code) {
            const start_off = end_off + 2 * seg_count + 2 + s * 2;
            const start_code = Font.u16be(f.data, start_off);
            if (cp < start_code) return null;
            const delta_off = start_off + 2 * seg_count;
            const delta = Font.i16be(f.data, delta_off + s * 2);
            const range_off = delta_off + 2 * seg_count + s * 2;
            const range_delta = Font.u16be(f.data, range_off);
            if (range_delta == 0) {
                return @intCast((@as(i32, @intCast(cp)) + delta) & 0xFFFF);
            }
            const glyph_index_off = range_off + 2 * seg_count + (cp - start_code) * 2 - 2 * seg_count + range_delta;
            _ = glyph_index_off;
            const gi_off = range_off + (cp - start_code) * 2;
            const gi = Font.u16be(f.data, gi_off);
            if (gi == 0) return 0;
            return @intCast((@as(i32, @intCast(gi)) + delta) & 0xFFFF);
        }
    }
    return null;
}
fn cmapFormat12(f: *Font, off: usize, cp: u32) ?u16 {
    const n_groups = Font.u32be(f.data, off + 12);
    var lo: usize = 0;
    var hi: usize = n_groups;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const goff = off + 16 + mid * 12;
        const start = Font.u32be(f.data, goff);
        const end = Font.u32be(f.data, goff + 4);
        if (cp < start) {
            hi = mid;
        } else if (cp > end) {
            lo = mid + 1;
        } else {
            const base = Font.u32be(f.data, goff + 8);
            return @intCast(base + (cp - start));
        }
    }
    return null;
}
pub fn glyphId(f: *Font, cp: u32) u16 {
    const data = f.data;
    const off = f.cmap_off;
    if (off + 4 > data.len) return 0;
    const num_tables = Font.u16be(data, off + 2);
    var best_fmt12: ?usize = null;
    var best_fmt4: ?usize = null;
    var i: usize = 0;
    while (i < num_tables) : (i += 1) {
        const rec = off + 4 + i * 8;
        if (rec + 8 > data.len) break;
        const sub_off = off + Font.u32be(data, rec + 4);
        if (sub_off + 2 > data.len) continue;
        const fmt = Font.u16be(data, sub_off);
        if (fmt == 12 and best_fmt12 == null) best_fmt12 = sub_off;
        if (fmt == 4 and best_fmt4 == null) best_fmt4 = sub_off;
    }
    if (best_fmt12) |o| {
        if (cmapFormat12(f, o, cp)) |g| return g;
    }
    if (best_fmt4) |o| {
        if (cmapFormat4(f, o, cp)) |g| return g;
    }
    return 0;
}
fn parseSimpleGlyph(f: *Font, glyf_start: usize, glyf_end: usize, contours: *std.ArrayList(Contour)) !void {
    const data = f.data;
    const num_contours = Font.i16be(data, glyf_start);
    _ = num_contours;
    const end_pts_off = glyf_start + 10;
    const n_contours: usize = @intCast(Font.i16be(data, glyf_start));
    var end_pts = try f.alloc.alloc(usize, n_contours);
    defer f.alloc.free(end_pts);
    var total_pts: usize = 0;
    for (0..n_contours) |i| {
        end_pts[i] = Font.u16be(data, end_pts_off + i * 2);
        total_pts = end_pts[i] + 1;
    }
    const instr_len = Font.u16be(data, end_pts_off + n_contours * 2);
    var pos = end_pts_off + n_contours * 2 + 2 + instr_len;
    if (pos > glyf_end) return error.InvalidFont;
    var flags = try f.alloc.alloc(u8, total_pts);
    defer f.alloc.free(flags);
    var fi: usize = 0;
    while (fi < total_pts) {
        if (pos >= glyf_end) return error.InvalidFont;
        const fl = data[pos];
        pos += 1;
        flags[fi] = fl;
        fi += 1;
        if (fl & 0x08 != 0) {
            if (pos >= glyf_end) return error.InvalidFont;
            const rep = data[pos];
            pos += 1;
            var r: usize = 0;
            while (r < rep and fi < total_pts) : (r += 1) {
                flags[fi] = fl;
                fi += 1;
            }
        }
    }
    const xs = try f.alloc.alloc(i32, total_pts);
    defer f.alloc.free(xs);
    var x: i32 = 0;
    var xi: usize = 0;
    while (xi < total_pts) : (xi += 1) {
        const fl = flags[xi];
        if (fl & 0x02 != 0) {
            if (pos >= glyf_end) return error.InvalidFont;
            const dx: i32 = data[pos];
            pos += 1;
            if (fl & 0x10 != 0) x += dx else x -= dx;
        } else {
            if (fl & 0x10 != 0) {
                x += 0;
            } else {
                if (pos + 1 >= glyf_end + 1) {}
                const dx = Font.i16be(data, pos);
                pos += 2;
                x += dx;
            }
        }
        xs[xi] = x;
    }
    const ys = try f.alloc.alloc(i32, total_pts);
    defer f.alloc.free(ys);
    var y: i32 = 0;
    var yi: usize = 0;
    while (yi < total_pts) : (yi += 1) {
        const fl = flags[yi];
        if (fl & 0x04 != 0) {
            if (pos >= glyf_end) return error.InvalidFont;
            const dy: i32 = data[pos];
            pos += 1;
            if (fl & 0x20 != 0) y += dy else y -= dy;
        } else {
            if (fl & 0x20 != 0) {
                y += 0;
            } else {
                const dy = Font.i16be(data, pos);
                pos += 2;
                y += dy;
            }
        }
        ys[yi] = y;
    }
    var start_idx: usize = 0;
    for (end_pts) |end_idx| {
        var pts = try f.alloc.alloc(Pt, end_idx - start_idx + 1);
        var k: usize = start_idx;
        while (k <= end_idx) : (k += 1) {
            pts[k - start_idx] = .{ .x = @floatFromInt(xs[k]), .y = @floatFromInt(ys[k]), .on = flags[k] & 1 != 0 };
        }
        try contours.append(f.alloc, .{ .pts = pts });
        start_idx = end_idx + 1;
    }
}
fn transformPoints(pts: []Pt, scale_x: f64, scale_y: f64, dx: f64, dy: f64) void {
    for (pts) |*p| {
        p.x = p.x * scale_x + dx;
        p.y = p.y * scale_y + dy;
    }
}
fn collectContours(f: *Font, gid: u16, contours: *std.ArrayList(Contour), depth: usize) !void {
    if (depth > 4 or gid >= f.num_glyphs) return;
    const offs = glyphOffset(f, gid);
    const gs = offs[0] + f.glyf_off;
    const ge = offs[1] + f.glyf_off;
    if (gs >= ge or ge > f.data.len) return;
    const num_contours = Font.i16be(f.data, gs);
    if (num_contours >= 0) {
        try parseSimpleGlyph(f, gs, ge, contours);
        return;
    }
    var pos = gs + 10;
    while (true) {
        if (pos + 4 > ge) break;
        const flags = Font.u16be(f.data, pos);
        const comp_gid = Font.u16be(f.data, pos + 2);
        pos += 4;
        var dx: f64 = 0;
        var dy: f64 = 0;
        if (flags & 0x0001 != 0) {
            if (pos + 4 > ge) break;
            dx = @floatFromInt(Font.i16be(f.data, pos));
            dy = @floatFromInt(Font.i16be(f.data, pos + 2));
            pos += 4;
        } else {
            if (pos + 2 > ge) break;
            dx = @floatFromInt(@as(i8, @bitCast(f.data[pos])));
            dy = @floatFromInt(@as(i8, @bitCast(f.data[pos + 1])));
            pos += 2;
        }
        var sx: f64 = 1;
        var sy: f64 = 1;
        if (flags & 0x0008 != 0) {
            if (pos + 2 > ge) break;
            const s: f64 = @as(f64, @floatFromInt(Font.i16be(f.data, pos))) / 16384.0;
            sx = s;
            sy = s;
            pos += 2;
        } else if (flags & 0x0040 != 0) {
            if (pos + 4 > ge) break;
            sx = @as(f64, @floatFromInt(Font.i16be(f.data, pos))) / 16384.0;
            sy = @as(f64, @floatFromInt(Font.i16be(f.data, pos + 2))) / 16384.0;
            pos += 4;
        } else if (flags & 0x0080 != 0) {
            if (pos + 8 > ge) break;
            sx = @as(f64, @floatFromInt(Font.i16be(f.data, pos))) / 16384.0;
            sy = @as(f64, @floatFromInt(Font.i16be(f.data, pos + 4))) / 16384.0;
            pos += 8;
        }
        const before = contours.items.len;
        try collectContours(f, comp_gid, contours, depth + 1);
        for (contours.items[before..]) |c| transformPoints(c.pts, sx, sy, dx, dy);
        if (flags & 0x0020 == 0) break;
    }
}
fn midPoint(a: Pt, b: Pt) Pt {
    return .{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2, .on = true };
}
fn flattenQuad(alloc: std.mem.Allocator, out: *std.ArrayList(Pt), p0: Pt, p1: Pt, p2: Pt, depth: usize) !void {
    const mx = (p0.x + 2 * p1.x + p2.x) / 4;
    const my = (p0.y + 2 * p1.y + p2.y) / 4;
    const dx = mx - (p0.x + p2.x) / 2;
    const dy = my - (p0.y + p2.y) / 2;
    const flat = dx * dx + dy * dy < 0.09;
    if (flat or depth > 8) {
        try out.append(alloc, p2);
        return;
    }
    const m01 = midPoint(p0, p1);
    const m12 = midPoint(p1, p2);
    const mm = midPoint(m01, m12);
    try flattenQuad(alloc, out, p0, m01, mm, depth + 1);
    try flattenQuad(alloc, out, mm, m12, p2, depth + 1);
}
pub fn rasterize(f: *Font, gid: u16, px_size: f64) !GlyphBitmap {
    const scale = px_size / @as(f64, @floatFromInt(f.upem));
    var contours: std.ArrayList(Contour) = .empty;
    defer {
        for (contours.items) |c| f.alloc.free(c.pts);
        contours.deinit(f.alloc);
    }
    try collectContours(f, gid, &contours, 0);
    var polys: std.ArrayList([]Pt) = .empty;
    defer {
        for (polys.items) |p| f.alloc.free(p);
        polys.deinit(f.alloc);
    }
    var min_x: f64 = std.math.inf(f64);
    var max_x: f64 = -std.math.inf(f64);
    var min_y: f64 = std.math.inf(f64);
    var max_y: f64 = -std.math.inf(f64);
    for (contours.items) |c| {
        var poly: std.ArrayList(Pt) = .empty;
        // scale points into pixel space, collect start
        var pts = try f.alloc.alloc(Pt, c.pts.len);
        for (c.pts, 0..) |p, i| {
            pts[i] = .{ .x = p.x * scale, .y = p.y * scale, .on = p.on };
        }
        if (pts.len == 0) continue;
        // find starting on-curve point
        var start_pt: Pt = undefined;
        var idx: usize = 0;
        if (pts[0].on) {
            start_pt = pts[0];
        } else if (pts[pts.len - 1].on) {
            start_pt = pts[pts.len - 1];
            idx = 0;
        } else {
            start_pt = midPoint(pts[pts.len - 1], pts[0]);
        }
        try poly.append(f.alloc, start_pt);
        var cur = start_pt;
        var i: usize = idx;
        var guard: usize = 0;
        while (guard < pts.len + 1) : (guard += 1) {
            const p = pts[i % pts.len];
            const next_p = pts[(i + 1) % pts.len];
            if (p.on) {
                try poly.append(f.alloc, p);
                cur = p;
                i += 1;
            } else {
                var end_pt: Pt = undefined;
                if (next_p.on) {
                    end_pt = next_p;
                    i += 2;
                } else {
                    end_pt = midPoint(p, next_p);
                    i += 1;
                }
                try flattenQuad(f.alloc, &poly, cur, p, end_pt, 0);
                cur = end_pt;
            }
            if (i >= pts.len and guard > 0) {
                // continue loop to close remaining segment if on-curve start
                if (pts[idx].on and i >= pts.len) break;
                if (!pts[idx].on) break;
            }
            if (i >= pts.len) break;
        }
        f.alloc.free(pts);
        if (poly.items.len > 1) {
            for (poly.items) |p| {
                min_x = @min(min_x, p.x);
                max_x = @max(max_x, p.x);
                min_y = @min(min_y, p.y);
                max_y = @max(max_y, p.y);
            }
            try polys.append(f.alloc, try poly.toOwnedSlice(f.alloc));
        } else {
            poly.deinit(f.alloc);
        }
    }
    const adv = advanceWidth(f, gid) * scale;
    if (polys.items.len == 0 or max_x <= min_x or max_y <= min_y) {
        return .{ .w = 0, .h = 0, .left = 0, .top = 0, .advance = adv, .alpha = try f.alloc.alloc(u8, 0) };
    }
    const x0: i32 = @intFromFloat(@floor(min_x));
    const x1: i32 = @intFromFloat(@ceil(max_x));
    const y0: i32 = @intFromFloat(@floor(min_y));
    const y1: i32 = @intFromFloat(@ceil(max_y));
    const w: usize = @intCast(@max(0, x1 - x0));
    const h: usize = @intCast(@max(0, y1 - y0));
    var alpha = try f.alloc.alloc(u8, w * h);
    @memset(alpha, 0);
    const ss = 4;
    for (0..h) |py| {
        var sy: usize = 0;
        while (sy < ss) : (sy += 1) {
            const yy = @as(f64, @floatFromInt(@as(i32, @intCast(py)) + y0)) + (@as(f64, @floatFromInt(sy)) + 0.5) / @as(f64, 4);
            var xs_list: std.ArrayList(f64) = .empty;
            defer xs_list.deinit(f.alloc);
            for (polys.items) |poly| {
                if (poly.len < 2) continue;
                var ei: usize = 0;
                while (ei < poly.len) : (ei += 1) {
                    const a = poly[ei];
                    const b = poly[(ei + 1) % poly.len];
                    if ((a.y <= yy and b.y > yy) or (b.y <= yy and a.y > yy)) {
                        const t = (yy - a.y) / (b.y - a.y);
                        try xs_list.append(f.alloc, a.x + t * (b.x - a.x));
                    }
                }
            }
            std.mem.sort(f64, xs_list.items, {}, std.sort.asc(f64));
            var xi: usize = 0;
            while (xi + 1 < xs_list.items.len) : (xi += 2) {
                const sx0 = xs_list.items[xi];
                const sx1 = xs_list.items[xi + 1];
                const px_start: i32 = @intFromFloat(@floor(sx0));
                const px_end: i32 = @intFromFloat(@ceil(sx1));
                var px = px_start;
                while (px < px_end) : (px += 1) {
                    if (px < x0 or px >= x1) continue;
                    const col: f64 = @floatFromInt(px);
                    const cover = @min(sx1, col + 1) - @max(sx0, col);
                    if (cover <= 0) continue;
                    const idx = py * w + @as(usize, @intCast(px - x0));
                    const add: usize = @intFromFloat(cover * 255.0 / 4.0);
                    const cur: usize = alpha[idx];
                    alpha[idx] = @intCast(@min(255, cur + add));
                }
            }
        }
    }
    return .{
        .w = w,
        .h = h,
        .left = x0,
        .top = y1,
        .advance = adv,
        .alpha = alpha,
    };
}
pub fn measureAdvance(f: *Font, cp: u32, px_size: f64) f64 {
    const gid = glyphId(f, cp);
    return advanceWidth(f, gid) * px_size / @as(f64, @floatFromInt(f.upem));
}
pub fn ascentPx(f: *Font, px_size: f64) f64 {
    return @as(f64, @floatFromInt(f.ascent)) * px_size / @as(f64, @floatFromInt(f.upem));
}
pub fn descentPx(f: *Font, px_size: f64) f64 {
    return @as(f64, @floatFromInt(f.descent)) * px_size / @as(f64, @floatFromInt(f.upem));
}

test "font load and rasterize" {
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    const io = threaded.io();
    const font = loadDefault(alloc, io) orelse return error.SkipZigTest;
    defer alloc.destroy(font);
    defer alloc.free(font.data);
    const gid = glyphId(font, 'A');
    try std.testing.expect(gid != 0);
    const adv = measureAdvance(font, 'A', 20);
    try std.testing.expect(adv > 5);
    const bmp = try rasterize(font, gid, 20);
    defer alloc.free(bmp.alpha);
    try std.testing.expect(bmp.w > 0 and bmp.h > 0);
    var any: bool = false;
    for (bmp.alpha) |a| if (a > 0) {
        any = true;
    };
    try std.testing.expect(any);
}

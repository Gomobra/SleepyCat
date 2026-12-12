const std = @import("std");

pub const Image = struct {
    w: u32,
    h: u32,
    rgba: []u8,
};

pub fn decode(alloc: std.mem.Allocator, data: []const u8) !Image {
    if (data.len >= 8 and std.mem.eql(u8, data[0..8], "\x89PNG\r\n\x1a\n")) return decodePng(alloc, data);
    if (data.len >= 2 and data[0] == 0xFF and data[1] == 0xD8) return decodeJpeg(alloc, data);
    if (data.len >= 6 and (std.mem.eql(u8, data[0..6], "GIF87a") or std.mem.eql(u8, data[0..6], "GIF89a"))) return decodeGif(alloc, data);
    return error.UnsupportedImage;
}

fn be16(data: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, data[off..][0..2], .big);
}
fn be32(data: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, data[off..][0..4], .big);
}

fn decodePng(alloc: std.mem.Allocator, data: []const u8) !Image {
    var w: u32 = 0;
    var h: u32 = 0;
    var bit_depth: u32 = 8;
    var color_type: u32 = 6;
    var interlace: u8 = 0;
    var palette: std.ArrayList([3]u8) = .empty;
    defer palette.deinit(alloc);
    var trns_alpha: std.ArrayList(u8) = .empty;
    defer trns_alpha.deinit(alloc);
    var trns_gray: ?u16 = null;
    var trns_rgb: ?[3]u16 = null;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(alloc);
    var pos: usize = 8;
    while (pos + 8 <= data.len) {
        const len: usize = be32(data, pos);
        const ctype = data[pos + 4 .. pos + 8];
        const chunk = data[pos + 8 .. @min(data.len, pos + 8 + len)];
        if (std.mem.eql(u8, ctype, "IHDR")) {
            w = be32(chunk, 0);
            h = be32(chunk, 4);
            bit_depth = chunk[8];
            color_type = chunk[9];
            interlace = chunk[12];
        } else if (std.mem.eql(u8, ctype, "PLTE")) {
            var i: usize = 0;
            while (i + 3 <= chunk.len) : (i += 3) try palette.append(alloc, .{ chunk[i], chunk[i + 1], chunk[i + 2] });
        } else if (std.mem.eql(u8, ctype, "tRNS")) {
            if (color_type == 3) {
                try trns_alpha.appendSlice(alloc, chunk);
            } else if (color_type == 0 and chunk.len >= 2) {
                trns_gray = be16(chunk, 0);
            } else if (color_type == 2 and chunk.len >= 6) {
                trns_rgb = .{ be16(chunk, 0), be16(chunk, 2), be16(chunk, 4) };
            }
        } else if (std.mem.eql(u8, ctype, "IDAT")) {
            try idat.appendSlice(alloc, chunk);
        } else if (std.mem.eql(u8, ctype, "IEND")) {
            break;
        }
        pos += 8 + len + 4;
    }
    if (w == 0 or h == 0) return error.InvalidImage;
    if (interlace != 0) return error.UnsupportedImage;
    if (bit_depth != 1 and bit_depth != 2 and bit_depth != 4 and bit_depth != 8 and bit_depth != 16) return error.InvalidImage;
    const channels: usize = switch (color_type) {
        0 => 1,
        2 => 3,
        3 => 1,
        4 => 2,
        6 => 4,
        else => return error.InvalidImage,
    };
    const bits_per_pixel: usize = channels * bit_depth;
    const row_bytes = (@as(usize, w) * bits_per_pixel + 7) / 8;
    var br = std.Io.Reader.fixed(idat.items);
    const window = try alloc.alloc(u8, std.compress.flate.max_window_len);
    defer alloc.free(window);
    var dec = std.compress.flate.Decompress.init(&br, .zlib, window);
    var aw: std.Io.Writer.Allocating = .init(alloc);
    _ = dec.reader.streamRemaining(&aw.writer) catch return error.InvalidImage;
    const raw = try aw.toOwnedSlice();
    const expected = row_bytes * h;
    if (raw.len < expected + h) return error.InvalidImage;
    const bpp_filter = @max(1, bits_per_pixel / 8);
    var pixels = try alloc.alloc(u8, row_bytes * h);
    defer alloc.free(pixels);
    for (0..@as(usize, h)) |row| {
        const raw_off = row * (row_bytes + 1);
        const ftype = raw[raw_off];
        const src = raw[raw_off + 1 .. raw_off + 1 + row_bytes];
        const dst = pixels[row * row_bytes .. (row + 1) * row_bytes];
        const up: ?[]const u8 = if (row > 0) pixels[(row - 1) * row_bytes .. row * row_bytes] else null;
        for (dst, 0..) |*dst_b, i| {
            const left: i32 = if (i >= bpp_filter) dst[i - bpp_filter] else 0;
            const upv: i32 = if (up) |u| u[i] else 0;
            const up_left: i32 = if (up != null and i >= bpp_filter) up.?[i - bpp_filter] else 0;
            const val: i32 = switch (ftype) {
                0 => src[i],
                1 => @mod(@as(i32, src[i]) + left, 256),
                2 => @mod(@as(i32, src[i]) + upv, 256),
                3 => @mod(@as(i32, src[i]) + @divTrunc(left + upv, 2), 256),
                4 => blk: {
                    const p = left + upv - up_left;
                    const pa = @abs(p - left);
                    const pb = @abs(p - upv);
                    const pc = @abs(p - up_left);
                    const pred = if (pa <= pb and pa <= pc) left else if (pb <= pc) upv else up_left;
                    break :blk @mod(@as(i32, src[i]) + pred, 256);
                },
                else => return error.InvalidImage,
            };
            dst_b.* = @intCast(val);
        }
    }
    var rgba = try alloc.alloc(u8, @as(usize, w) * h * 4);
    errdefer alloc.free(rgba);
    const scaleGray = struct {
        fn f(v: u32, bd: u32) u8 {
            if (bd == 8) return @intCast(v);
            if (bd == 16) return @intCast(v >> 8);
            const maxv: u32 = (@as(u32, 1) << @intCast(bd)) - 1;
            return @intCast(v * 255 / maxv);
        }
    };
    for (0..@as(usize, h)) |py| {
        for (0..@as(usize, w)) |px| {
            const out_i = (py * @as(usize, w) + px) * 4;
            var samples: [4]u32 = .{ 0, 0, 0, 0 };
            if (bit_depth < 8) {
                const bit_pos = px * bits_per_pixel;
                const byte_idx = py * row_bytes + bit_pos / 8;
                const shift_val: usize = 8 - bit_depth - (bit_pos % 8);
                const shift: u3 = @intCast(shift_val);
                const mask: u32 = (@as(u32, 1) << @intCast(bit_depth)) - 1;
                samples[0] = (pixels[byte_idx] >> shift) & @as(u8, @intCast(mask));
            } else if (bit_depth == 8) {
                const base = py * row_bytes + px * channels;
                for (0..channels) |c| samples[c] = pixels[base + c];
            } else {
                const base = py * row_bytes + px * channels * 2;
                for (0..channels) |c| samples[c] = be16(pixels, base + c * 2);
            }
            switch (color_type) {
                0 => {
                    const g = scaleGray.f(samples[0], bit_depth);
                    rgba[out_i] = g;
                    rgba[out_i + 1] = g;
                    rgba[out_i + 2] = g;
                    rgba[out_i + 3] = if (trns_gray != null and samples[0] == trns_gray.?) 0 else 255;
                },
                2 => {
                    rgba[out_i] = scaleGray.f(samples[0], bit_depth);
                    rgba[out_i + 1] = scaleGray.f(samples[1], bit_depth);
                    rgba[out_i + 2] = scaleGray.f(samples[2], bit_depth);
                    rgba[out_i + 3] = if (trns_rgb != null and samples[0] == trns_rgb.?[0] and samples[1] == trns_rgb.?[1] and samples[2] == trns_rgb.?[2]) 0 else 255;
                },
                3 => {
                    const idx: usize = @intCast(samples[0]);
                    if (idx < palette.items.len) {
                        rgba[out_i] = palette.items[idx][0];
                        rgba[out_i + 1] = palette.items[idx][1];
                        rgba[out_i + 2] = palette.items[idx][2];
                    }
                    rgba[out_i + 3] = if (idx < trns_alpha.items.len) trns_alpha.items[idx] else 255;
                },
                4 => {
                    const g = scaleGray.f(samples[0], bit_depth);
                    rgba[out_i] = g;
                    rgba[out_i + 1] = g;
                    rgba[out_i + 2] = g;
                    rgba[out_i + 3] = scaleGray.f(samples[1], bit_depth);
                },
                6 => {
                    rgba[out_i] = scaleGray.f(samples[0], bit_depth);
                    rgba[out_i + 1] = scaleGray.f(samples[1], bit_depth);
                    rgba[out_i + 2] = scaleGray.f(samples[2], bit_depth);
                    rgba[out_i + 3] = scaleGray.f(samples[3], bit_depth);
                },
                else => unreachable,
            }
        }
    }
    return .{ .w = w, .h = h, .rgba = rgba };
}

const HuffTable = struct {
    counts: [16]u8 = @splat(0),
    symbols: [256]u8 = @splat(0),
    nsyms: usize = 0,
    codes: [256]u32 = @splat(0),
    lens: [256]u8 = @splat(0),
    fn build(self: *HuffTable) void {
        var code: u32 = 0;
        var idx: usize = 0;
        for (1..16) |len_u| {
            const len: usize = len_u;
            var k: usize = 0;
            while (k < self.counts[len]) : (k += 1) {
                self.codes[idx] = code;
                self.lens[idx] = @intCast(len);
                idx += 1;
                code += 1;
            }
            code <<= 1;
        }
        self.nsyms = idx;
    }
    fn decode(self: *HuffTable, br: *BitReader) !u8 {
        var code: u32 = 0;
        var len: u8 = 0;
        var idx: usize = 0;
        while (len < 16) {
            code = (code << 1) | (try br.readBit());
            len += 1;
            const count = self.counts[len];
            var k: usize = 0;
            while (k < count) : (k += 1) {
                if (self.lens[idx + k] == len and self.codes[idx + k] == code) {
                    return self.symbols[idx + k];
                }
            }
            idx += count;
        }
        return error.InvalidImage;
    }
};
const BitReader = struct {
    data: []const u8,
    pos: usize = 0,
    bit_buf: u32 = 0,
    bit_cnt: u8 = 0,
    restart_pending: bool = false,
    fn fill(self: *BitReader) !void {
        while (self.bit_cnt <= 24) {
            if (self.pos >= self.data.len) {
                self.bit_buf = (self.bit_buf << 8) | 0xFF;
                self.bit_cnt += 8;
                continue;
            }
            const b: u8 = self.data[self.pos];
            if (b == 0xFF) {
                if (self.pos + 1 >= self.data.len) {
                    self.bit_buf = (self.bit_buf << 8) | 0xFF;
                    self.bit_cnt += 8;
                    self.pos += 1;
                    continue;
                }
                const nb = self.data[self.pos + 1];
                if (nb == 0x00) {
                    self.pos += 2;
                } else if (nb >= 0xD0 and nb <= 0xD7) {
                    self.restart_pending = true;
                    self.pos += 2;
                    self.bit_buf = 0;
                    self.bit_cnt = 0;
                    return;
                } else {
                    self.restart_pending = true;
                    self.pos += 1;
                    self.bit_buf = 0;
                    self.bit_cnt = 0;
                    return;
                }
            } else {
                self.pos += 1;
            }
            self.bit_buf = (self.bit_buf << 8) | b;
            self.bit_cnt += 8;
        }
    }
    fn readBit(self: *BitReader) !u32 {
        if (self.bit_cnt == 0) try self.fill();
        if (self.bit_cnt == 0) return error.InvalidImage;
        self.bit_cnt -= 1;
        const shift: u5 = @intCast(self.bit_cnt);
        return (self.bit_buf >> shift) & 1;
    }
    fn readBits(self: *BitReader, n: u8) !u32 {
        var v: u32 = 0;
        var i: u8 = 0;
        while (i < n) : (i += 1) v = (v << 1) | (try self.readBit());
        return v;
    }
    fn alignByte(self: *BitReader) void {
        self.bit_cnt = 0;
        self.bit_buf = 0;
    }
};
fn receiveExtend(br: *BitReader, s: u8) !i32 {
    if (s == 0) return 0;
    const v = try br.readBits(s);
    const threshold: i32 = @as(i32, 1) << @as(u5, @intCast(s - 1));
    if (@as(i32, @intCast(v)) < threshold) {
        return @as(i32, @intCast(v)) - ((@as(i32, 1) << @as(u5, @intCast(s))) - 1);
    }
    return @intCast(v);
}
const JpegComp = struct {
    id: u8,
    h_samp: usize,
    v_samp: usize,
    qtable: usize = 0,
    dc_table: usize = 0,
    ac_table: usize = 0,
    dc_pred: i32 = 0,
    w_blocks: usize = 0,
    h_blocks: usize = 0,
    plane: []i32 = &.{},
    stride: usize = 0,
};
const zigzag_order = [_]usize{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  14, 21, 28, 35,
    42, 49, 56, 57, 50, 43, 36, 29,
    22, 15, 7,  23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
};
const inv_zigzag = blk: {
    var inv: [64]usize = @splat(0);
    for (zigzag_order, 0..) |n, k| inv[n] = k;
    break :blk inv;
};
fn idctBlock(out: []i32, coeff: [64]i32, quant: []const u16) void {
    var tmp: [64]f64 = undefined;
    for (0..8) |y| {
        for (0..8) |x| {
            var sum: f64 = 0;
            const odd_x: f64 = @floatFromInt(2 * x + 1);
            for (0..8) |u| {
                const cu: f64 = if (u == 0) 0.7071067811865476 else 1.0;
                const idx = y * 8 + u;
                const fval: f64 = @floatFromInt(coeff[idx] * @as(i32, quant[inv_zigzag[idx]]));
                const uu: f64 = @floatFromInt(u);
                sum += cu * fval * @cos(odd_x * uu * std.math.pi / 16.0);
            }
            tmp[y * 8 + x] = sum * 0.5;
        }
    }
    for (0..8) |x| {
        for (0..8) |y| {
            var sum: f64 = 0;
            const odd_y: f64 = @floatFromInt(2 * y + 1);
            for (0..8) |v| {
                const cv: f64 = if (v == 0) 0.7071067811865476 else 1.0;
                const vv: f64 = @floatFromInt(v);
                sum += cv * tmp[v * 8 + x] * @cos(odd_y * vv * std.math.pi / 16.0);
            }
            const val: i32 = @intFromFloat(@round(sum * 0.5 + 128.0));
            out[y * 8 + x] = std.math.clamp(val, 0, 255);
        }
    }
}
fn decodeJpeg(alloc: std.mem.Allocator, data: []const u8) !Image {
    var quant_tables: [4]?[]u16 = @splat(null);
    var dc_tables: [4]?HuffTable = @splat(null);
    var ac_tables: [4]?HuffTable = @splat(null);
    var restart_interval: usize = 0;
    var img_w: usize = 0;
    var img_h: usize = 0;
    var comps: [4]JpegComp = @splat(.{ .id = 0, .h_samp = 1, .v_samp = 1 });
    var ncomp: usize = 0;
    var pos: usize = 2;
    var scan_pos: usize = 0;
    var found_scan = false;
    while (pos + 1 < data.len) {
        if (data[pos] != 0xFF) {
            pos += 1;
            continue;
        }
        var marker = data[pos + 1];
        while (marker == 0xFF) {
            pos += 1;
            if (pos + 1 >= data.len) break;
            marker = data[pos + 1];
        }
        if (marker == 0x01 or (marker >= 0xD0 and marker <= 0xD9)) {
            pos += 2;
            continue;
        }
        if (pos + 3 >= data.len) break;
        const seg_len: usize = be16(data, pos + 2);
        if (seg_len < 2 or pos + 2 + seg_len > data.len) return error.InvalidImage;
        const seg = data[pos + 4 .. pos + 2 + seg_len];
        switch (marker) {
            0xDB => {
                var sp: usize = 0;
                while (sp < seg.len) {
                    const pq_tq = seg[sp];
                    sp += 1;
                    const tq: usize = pq_tq & 0x0F;
                    const prec16 = pq_tq >> 4;
                    var table = try alloc.alloc(u16, 64);
                    if (prec16 == 0) {
                        for (0..64) |k| {
                            table[k] = seg[sp + k];
                        }
                        sp += 64;
                    } else {
                        for (0..64) |k| {
                            table[k] = be16(seg, sp + k * 2);
                        }
                        sp += 128;
                    }
                    if (tq < 4) quant_tables[tq] = table;
                }
            },
            0xC4 => {
                var sp: usize = 0;
                while (sp < seg.len) {
                    const tc_th = seg[sp];
                    sp += 1;
                    const is_ac = tc_th >> 4 == 1;
                    const tid: usize = tc_th & 0x0F;
                    var table: HuffTable = .{};
                    for (1..16) |li| table.counts[li] = seg[sp + li - 1];
                    sp += 16;
                    var total: usize = 0;
                    for (1..16) |li| total += table.counts[li];
                    for (0..total) |k| table.symbols[k] = seg[sp + k];
                    sp += total;
                    table.build();
                    if (tid < 4) {
                        if (is_ac) ac_tables[tid] = table else dc_tables[tid] = table;
                    }
                }
            },
            0xC0, 0xC1 => {
                if (seg.len < 6) return error.InvalidImage;
                img_h = be16(seg, 1);
                img_w = be16(seg, 3);
                ncomp = seg[5];
                if (ncomp == 0 or ncomp > 4) return error.InvalidImage;
                var sp: usize = 6;
                for (0..ncomp) |ci| {
                    comps[ci].id = seg[sp];
                    comps[ci].h_samp = seg[sp + 1] >> 4;
                    comps[ci].v_samp = seg[sp + 1] & 0x0F;
                    comps[ci].qtable = seg[sp + 2];
                    sp += 3;
                }
            },
            0xC2 => return error.UnsupportedImage,
            0xDD => {
                if (seg.len >= 2) restart_interval = be16(seg, 0);
            },
            0xDA => {
                if (seg.len < 1) return error.InvalidImage;
                const ns = seg[0];
                var sp: usize = 1;
                for (0..ns) |ci| {
                    if (ci >= ncomp) break;
                    const cid = seg[sp];
                    const tt = seg[sp + 1];
                    sp += 2;
                    for (comps[0..ncomp]) |*c| {
                        if (c.id == cid) {
                            c.dc_table = tt >> 4;
                            c.ac_table = tt & 0x0F;
                        }
                    }
                }
                scan_pos = pos + 2 + seg_len;
                found_scan = true;
                break;
            },
            else => {},
        }
        pos += 2 + seg_len;
    }
    if (!found_scan or img_w == 0 or img_h == 0 or ncomp == 0) return error.InvalidImage;
    var h_max: usize = 1;
    var v_max: usize = 1;
    for (comps[0..ncomp]) |c| {
        h_max = @max(h_max, c.h_samp);
        v_max = @max(v_max, c.v_samp);
    }
    const mcu_w = h_max * 8;
    const mcu_h = v_max * 8;
    const mcus_x = (img_w + mcu_w - 1) / mcu_w;
    const mcus_y = (img_h + mcu_h - 1) / mcu_h;
    for (comps[0..ncomp]) |*c| {
        c.w_blocks = mcus_x * c.h_samp;
        c.h_blocks = mcus_y * c.v_samp;
        c.stride = c.w_blocks * 8;
        c.plane = try alloc.alloc(i32, c.stride * c.h_blocks * 8);
    }
    defer for (comps[0..ncomp]) |c| alloc.free(c.plane);
    var br: BitReader = .{ .data = data[scan_pos..] };
    var mcus_done: usize = 0;
    const total_mcus = mcus_x * mcus_y;
    var coeff: [64]i32 = @splat(0);
    while (mcus_done < total_mcus) {
        if (restart_interval > 0 and mcus_done > 0 and mcus_done % restart_interval == 0) {
            br.alignByte();
            br.restart_pending = false;
            for (comps[0..ncomp]) |*c| c.dc_pred = 0;
            if (br.pos + 1 < br.data.len and br.data[br.pos] == 0xFF and br.data[br.pos + 1] >= 0xD0 and br.data[br.pos + 1] <= 0xD7) {
                br.pos += 2;
            }
        }
        const my = mcus_done / mcus_x;
        const mx = mcus_done % mcus_x;
        for (comps[0..ncomp]) |*c| {
            var dc_tab = dc_tables[c.dc_table] orelse return error.InvalidImage;
            var ac_tab = ac_tables[c.ac_table] orelse return error.InvalidImage;
            const quant = quant_tables[c.qtable] orelse return error.InvalidImage;
            for (0..c.v_samp) |vy| {
                for (0..c.h_samp) |hx| {
                    @memset(&coeff, 0);
                    const s = try dc_tab.decode(&br);
                    const diff = try receiveExtend(&br, s);
                    c.dc_pred += diff;
                    coeff[0] = c.dc_pred;
                    var k: usize = 1;
                    while (k < 64) {
                        const run_size = try ac_tab.decode(&br);
                        const run = run_size >> 4;
                        const size = run_size & 0x0F;
                        if (size == 0) {
                            if (run != 15) break;
                            k += 16;
                            continue;
                        }
                        k += run;
                        if (k >= 64) break;
                        coeff[zigzag_order[k]] = try receiveExtend(&br, size);
                        k += 1;
                    }
                    const bx = (mx * c.h_samp + hx) * 8;
                    const by = (my * c.v_samp + vy) * 8;
                    var block_out: [64]i32 = @splat(0);
                    idctBlock(&block_out, coeff, quant);
                    for (0..8) |yy| {
                        for (0..8) |xx| {
                            const px = bx + xx;
                            const py = by + yy;
                            if (px < c.stride and py < c.h_blocks * 8) {
                                c.plane[py * c.stride + px] = block_out[yy * 8 + xx];
                            }
                        }
                    }
                }
            }
        }
        mcus_done += 1;
    }
    var rgba = try alloc.alloc(u8, img_w * img_h * 4);
    errdefer alloc.free(rgba);
    for (0..img_h) |py| {
        for (0..img_w) |px| {
            const oi = (py * img_w + px) * 4;
            var samples: [4]i32 = .{ 0, 0, 0, 255 };
            for (comps[0..ncomp], 0..) |c, ci| {
                const sx = @min(px * c.h_samp / h_max, c.stride - 1);
                const sy = @min(py * c.v_samp / v_max, c.h_blocks * 8 - 1);
                samples[ci] = c.plane[sy * c.stride + sx];
            }
            if (ncomp == 1) {
                const g: u8 = @intCast(std.math.clamp(samples[0], 0, 255));
                rgba[oi] = g;
                rgba[oi + 1] = g;
                rgba[oi + 2] = g;
                rgba[oi + 3] = 255;
            } else if (ncomp >= 3) {
                const yy = @as(f64, @floatFromInt(samples[0]));
                const cb = @as(f64, @floatFromInt(samples[1])) - 128.0;
                const cr = @as(f64, @floatFromInt(samples[2])) - 128.0;
                const r: i32 = @intFromFloat(@round(yy + 1.402 * cr));
                const g: i32 = @intFromFloat(@round(yy - 0.344136 * cb - 0.714136 * cr));
                const b: i32 = @intFromFloat(@round(yy + 1.772 * cb));
                rgba[oi] = @intCast(std.math.clamp(r, 0, 255));
                rgba[oi + 1] = @intCast(std.math.clamp(g, 0, 255));
                rgba[oi + 2] = @intCast(std.math.clamp(b, 0, 255));
                rgba[oi + 3] = 255;
            }
        }
    }
    return .{ .w = @intCast(img_w), .h = @intCast(img_h), .rgba = rgba };
}

fn decodeGif(alloc: std.mem.Allocator, data: []const u8) !Image {
    if (data.len < 13) return error.InvalidImage;
    const pk = data[10];
    var pos: usize = 13;
    var gct: std.ArrayList([3]u8) = .empty;
    defer gct.deinit(alloc);
    if (pk & 0x80 != 0) {
        const n: usize = @as(usize, 1) << @as(u6, @intCast((pk & 0x07) + 1));
        var i: usize = 0;
        while (i < n and pos + 3 <= data.len) : (i += 1) {
            try gct.append(alloc, .{ data[pos], data[pos + 1], data[pos + 2] });
            pos += 3;
        }
    }
    var transparent_index: ?u8 = null;
    var img: ?Image = null;
    while (pos < data.len) {
        const marker = data[pos];
        pos += 1;
        if (marker == 0x3B) break;
        if (marker == 0x21) {
            if (pos >= data.len) break;
            const label = data[pos];
            pos += 1;
            if (label == 0xF9) {
                if (pos + 1 + 4 <= data.len) {
                    const block_len: usize = data[pos];
                    if (block_len >= 4 and pos + 1 + block_len <= data.len) {
                        const flags = data[pos + 2];
                        if (flags & 1 != 0) transparent_index = data[pos + 5];
                    }
                }
            }
            while (pos < data.len) {
                const sub_len: usize = data[pos];
                pos += 1;
                if (sub_len == 0) break;
                pos += sub_len;
            }
            continue;
        }
        if (marker != 0x2C) return error.InvalidImage;
        if (pos + 9 > data.len) return error.InvalidImage;
        const iw = be16(data, pos + 4);
        const ih = be16(data, pos + 6);
        const ipk = data[pos + 8];
        pos += 9;
        var lct: std.ArrayList([3]u8) = .empty;
        defer lct.deinit(alloc);
        if (ipk & 0x80 != 0) {
            const n: usize = @as(usize, 1) << @as(u6, @intCast((ipk & 0x07) + 1));
            var i: usize = 0;
            while (i < n and pos + 3 <= data.len) : (i += 1) {
                try lct.append(alloc, .{ data[pos], data[pos + 1], data[pos + 2] });
                pos += 3;
            }
        }
        if (pos >= data.len) return error.InvalidImage;
        const min_code = data[pos];
        pos += 1;
        var comp: std.ArrayList(u8) = .empty;
        defer comp.deinit(alloc);
        while (pos < data.len) {
            const sub_len: usize = data[pos];
            pos += 1;
            if (sub_len == 0) break;
            if (pos + sub_len > data.len) return error.InvalidImage;
            try comp.appendSlice(alloc, data[pos .. pos + sub_len]);
            pos += sub_len;
        }
        const indices = try lzwDecode(alloc, comp.items, min_code, @as(usize, iw) * ih) orelse return error.InvalidImage;
        defer alloc.free(indices);
        const palette_items = if (lct.items.len > 0) lct.items else gct.items;
        var rgba = try alloc.alloc(u8, @as(usize, iw) * ih * 4);
        errdefer alloc.free(rgba);
        const interlaced = ipk & 0x40 != 0;
        const row_map = if (!interlaced) blk: {
            var m = try alloc.alloc(usize, ih);
            for (0..@as(usize, ih)) |i| m[i] = i;
            break :blk m;
        } else blk: {
            var m = try alloc.alloc(usize, ih);
            var dst: usize = 0;
            const passes = [_][2]usize{ .{ 0, 8 }, .{ 4, 8 }, .{ 2, 4 }, .{ 1, 2 } };
            for (passes) |pass| {
                var row = pass[0];
                while (row < ih) : (row += pass[1]) {
                    if (dst < ih) {
                        m[dst] = row;
                        dst += 1;
                    }
                }
            }
            break :blk m;
        };
        defer alloc.free(row_map);
        for (0..@as(usize, ih)) |sy| {
            const dy = row_map[sy];
            for (0..@as(usize, iw)) |px| {
                const si = sy * @as(usize, iw) + px;
                if (si >= indices.len) break;
                const idx = indices[si];
                const oi = (dy * @as(usize, iw) + px) * 4;
                if (idx < palette_items.len) {
                    rgba[oi] = palette_items[idx][0];
                    rgba[oi + 1] = palette_items[idx][1];
                    rgba[oi + 2] = palette_items[idx][2];
                }
                rgba[oi + 3] = if (transparent_index != null and idx == transparent_index.?) 0 else 255;
            }
        }
        img = .{ .w = iw, .h = ih, .rgba = rgba };
        break;
    }
    return img orelse error.InvalidImage;
}
fn lzwDecode(alloc: std.mem.Allocator, data: []const u8, min_code: u8, expected: usize) !?[]u8 {
    if (min_code < 2 or min_code > 8) return null;
    const clear_code: usize = @as(usize, 1) << @as(u6, @intCast(min_code));
    const eoi_code: usize = clear_code + 1;
    var dict: std.ArrayList([]u8) = .empty;
    defer {
        for (dict.items) |e| alloc.free(e);
        dict.deinit(alloc);
    }
    const reset = struct {
        fn f(a: std.mem.Allocator, d: *std.ArrayList([]u8), mc: u8) !void {
            for (d.items) |e| a.free(e);
            d.clearRetainingCapacity();
            const singles: usize = @as(usize, 1) << @as(u6, @intCast(mc));
            for (0..singles) |i| {
                const s = try a.alloc(u8, 1);
                s[0] = @intCast(i);
                try d.append(a, s);
            }
            try d.append(a, &.{}); // clear
            try d.append(a, &.{}); // eoi
        }
    };
    try reset.f(alloc, &dict, min_code);
    var code_size: u8 = min_code + 1;
    var bit_pos: usize = 0;
    var prev: ?[]const u8 = null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    while (true) {
        if (bit_pos / 8 >= data.len) break;
        var code: usize = 0;
        var bi: u8 = 0;
        while (bi < code_size) : (bi += 1) {
            const byte_pos = bit_pos / 8;
            if (byte_pos >= data.len) return null;
            const bit: usize = (data[byte_pos] >> @intCast(bit_pos % 8)) & 1;
            code |= bit << @as(u6, @intCast(bi));
            bit_pos += 1;
        }
        if (code == clear_code) {
            try reset.f(alloc, &dict, min_code);
            code_size = min_code + 1;
            prev = null;
            continue;
        }
        if (code == eoi_code) break;
        var entry: []const u8 = undefined;
        var needs_first: bool = false;
        if (code < dict.items.len) {
            entry = dict.items[code];
        } else if (code == dict.items.len and prev != null) {
            var tmp = try alloc.alloc(u8, prev.?.len + 1);
            @memcpy(tmp[0..prev.?.len], prev.?);
            tmp[prev.?.len] = prev.?[0];
            entry = tmp;
            needs_first = true;
            defer if (needs_first) alloc.free(tmp);
        } else {
            return null;
        }
        try out.appendSlice(alloc, entry);
        if (out.items.len > expected + 4096) return null;
        if (prev) |p| {
            const ne = try alloc.alloc(u8, p.len + 1);
            @memcpy(ne[0..p.len], p);
            ne[p.len] = entry[0];
            try dict.append(alloc, ne);
            if (dict.items.len == (@as(usize, 1) << @as(u6, @intCast(code_size))) and code_size < 12) code_size += 1;
        }
        prev = entry;
        if (needs_first) {
            // entry backed by tmp which is freed at loop end; prev points to dict-managed copy below
            const p = prev.?;
            const copy = try alloc.alloc(u8, p.len);
            @memcpy(copy, p);
            try dict.append(alloc, copy);
            prev = copy;
        }
    }
    const owned: []u8 = try out.toOwnedSlice(alloc);
    return owned;
}

test "png roundtrip via stored zlib" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rgba = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 255 };
    var png: std.ArrayList(u8) = .empty;
    defer png.deinit(a);
    try png.appendSlice(a, "\x89PNG\r\n\x1a\n");
    try appendChunk(a, &png, "IHDR", &.{ 0, 0, 0, 2, 0, 0, 0, 1, 8, 6, 0, 0, 0 });
    const raw = [_]u8{ 0, 255, 0, 0, 255, 0, 255, 0, 255 };
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(a);
    try idat.appendSlice(a, &.{ 0x78, 0x01 });
    try idat.append(a, 1);
    try idat.appendSlice(a, &.{ 9, 0, 0xF6, 0xFF });
    try idat.appendSlice(a, &raw);
    const adler: u32 = blk: {
        var s1: u32 = 1;
        var s2: u32 = 0;
        for (raw) |b| {
            s1 = (s1 + b) % 65521;
            s2 = (s2 + s1) % 65521;
        }
        break :blk (s2 << 16) | s1;
    };
    var adler_b: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler_b, adler, .big);
    try idat.appendSlice(a, &adler_b);
    try appendChunk(a, &png, "IDAT", idat.items);
    try appendChunk(a, &png, "IEND", &.{});
    const img = try decode(a, png.items);
    try std.testing.expectEqual(@as(u32, 2), img.w);
    try std.testing.expectEqualSlices(u8, &rgba, img.rgba);
    try std.testing.expectError(error.UnsupportedImage, decode(a, "garbage"));
}
fn appendChunk(alloc: std.mem.Allocator, out: *std.ArrayList(u8), typ: []const u8, data: []const u8) !void {
    var lenb: [4]u8 = undefined;
    std.mem.writeInt(u32, &lenb, @intCast(data.len), .big);
    try out.appendSlice(alloc, &lenb);
    const crc_input = try std.mem.concat(alloc, u8, &.{ typ, data });
    defer alloc.free(crc_input);
    const crc = std.hash.Crc32.hash(crc_input);
    try out.appendSlice(alloc, typ);
    try out.appendSlice(alloc, data);
    var crcb: [4]u8 = undefined;
    std.mem.writeInt(u32, &crcb, crc, .big);
    try out.appendSlice(alloc, &crcb);
}

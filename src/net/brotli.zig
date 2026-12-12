const std = @import("std");
const dictmod = @import("brotli_dict.zig");

pub const Error = error{ InvalidBrotli, OutOfMemory };

const BitReader = struct {
    data: []const u8,
    bitpos: usize = 0,
    fn readBit(self: *BitReader) Error!u32 {
        const byte_idx = self.bitpos / 8;
        if (byte_idx >= self.data.len) return error.InvalidBrotli;
        const bit = (self.data[byte_idx] >> @intCast(self.bitpos % 8)) & 1;
        self.bitpos += 1;
        return bit;
    }
    fn readBits(self: *BitReader, n: u6) Error!u32 {
        var v: u32 = 0;
        var i: u6 = 0;
        while (i < n) : (i += 1) {
            v |= (try self.readBit()) << @as(u5, @intCast(i));
        }
        return v;
    }
    fn alignByte(self: *BitReader) void {
        self.bitpos = (self.bitpos + 7) & ~@as(usize, 7);
    }
    fn readBytes(self: *BitReader, n: usize) Error![]const u8 {
        const byte_idx = self.bitpos / 8;
        if (self.bitpos % 8 != 0) return error.InvalidBrotli;
        if (byte_idx + n > self.data.len) return error.InvalidBrotli;
        self.bitpos += n * 8;
        return self.data[byte_idx .. byte_idx + n];
    }
};

const Huffman = struct {
    counts: [16]u16 = @splat(0),
    symbols: []u16 = &.{},
    offsets: [17]u16 = @splat(0),
    first_code: [16]u32 = @splat(0),
    max_len: u8 = 0,
    counts_total: u16 = 0,
    single: bool = false,
    single_sym: u16 = 0,

    fn decode(self: *const Huffman, br: *BitReader) Error!u16 {
        if (self.single) return self.single_sym;
        var code: u32 = 0;
        var first: u32 = 0;
        var index: u16 = 0;
        var len: usize = 1;
        while (len <= self.max_len) : (len += 1) {
            code = (code << 1) | (try br.readBit());
            const cnt = self.counts[len];
            if (cnt > 0 and code >= first and code - first < cnt) {
                return self.symbols[index + (code - first)];
            }
            index += cnt;
            first = (first + cnt) << 1;
        }
        return error.InvalidBrotli;
    }
};

fn buildHuffman(alloc: std.mem.Allocator, lengths_in: []const u8) Error!Huffman {
    var h = Huffman{};
    var nonzero: usize = 0;
    var only_sym: u16 = 0;
    for (lengths_in, 0..) |len, sym| {
        if (len > 15) return error.InvalidBrotli;
        if (len > 0) {
            nonzero += 1;
            only_sym = @intCast(sym);
            h.counts[len] += 1;
            h.max_len = @max(h.max_len, len);
        }
    }
    if (nonzero == 0) return error.InvalidBrotli;
    if (nonzero == 1) {
        h.single = true;
        h.single_sym = only_sym;
        h.max_len = 0;
        return h;
    }
    var kraft: u32 = 0;
    for (lengths_in) |len| {
        if (len > 0) kraft += @as(u32, 1) << @as(u5, @intCast(15 - len));
    }
    if (kraft != (1 << 15)) return error.InvalidBrotli;
    h.symbols = try alloc.alloc(u16, nonzero);
    h.counts_total = @intCast(nonzero);
    var code: u32 = 0;
    var next_code: [16]u32 = @splat(0);
    var next_idx: [16]u16 = @splat(0);
    var idx: u16 = 0;
    for (1..16) |len| {
        code = (code + h.counts[len - 1]) << 1;
        next_code[len] = code;
        h.first_code[len] = code;
        h.offsets[len] = idx;
        next_idx[len] = idx;
        idx += h.counts[len];
    }
    h.offsets[16] = idx;
    for (lengths_in, 0..) |len, sym| {
        if (len > 0) {
            const pos = next_idx[len];
            h.symbols[pos] = @intCast(sym);
            next_idx[len] += 1;
            next_code[len] += 1;
        }
    }
    return h;
}

fn alphabetBits(alphabet_size: usize) u6 {
    var bits: u6 = 0;
    var v: usize = 1;
    while (v < alphabet_size) : (v <<= 1) bits += 1;
    return bits;
}

fn readHuffmanCode(alloc: std.mem.Allocator, br: *BitReader, alphabet_size: usize) Error!Huffman {
    const first2 = try br.readBits(2);
    var lengths = try alloc.alloc(u8, alphabet_size);
    @memset(lengths, 0);
    errdefer alloc.free(lengths);
    if (first2 == 1) {
        const nsym: usize = @as(usize, try br.readBits(2)) + 1;
        const abits = alphabetBits(alphabet_size);
        var syms: [4]u16 = undefined;
        for (0..nsym) |i| {
            const s = try br.readBits(abits);
            if (s >= alphabet_size) return error.InvalidBrotli;
            for (syms[0..i]) |prev| {
                if (prev == s) return error.InvalidBrotli;
            }
            syms[i] = @intCast(s);
        }
        if (nsym == 1) {
            var h = Huffman{};
            h.single = true;
            h.single_sym = syms[0];
            return h;
        }
        const sym_lens: [4]u8 = blk: {
            switch (nsym) {
                2 => break :blk .{ 1, 1, 0, 0 },
                3 => break :blk .{ 1, 2, 2, 0 },
                else => {
                    const ts = try br.readBit();
                    break :blk if (ts == 0) .{ 2, 2, 2, 2 } else .{ 1, 2, 3, 3 };
                },
            }
        };
        for (0..nsym) |i| lengths[syms[i]] = sym_lens[i];
        return buildHuffman(alloc, lengths);
    }
    const hskip: usize = @intCast(first2);
    const clen_order = [_]usize{ 1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    var clen_lengths: [18]u8 = @splat(0);
    var space: i32 = 32;
    var nonzero_clen: usize = 0;
    var oi: usize = hskip;
    while (oi < clen_order.len) {
        if (space == 0) break;
        const l = try readClenLength(br);
        clen_lengths[clen_order[oi]] = l;
        if (l > 0) {
            space -= @as(i32, 32) >> @as(u5, @intCast(l));
            if (space < 0) return error.InvalidBrotli;
            nonzero_clen += 1;
        }
        oi += 1;
    }
    const clen_tree = try buildHuffman(alloc, &clen_lengths);
    var filled: usize = 0;
    var prev_len: u8 = 8;
    var prev_repeat_code: u8 = 0;
    var prev_repeat_len: usize = 0;
    var kraft_sum: u32 = 0;
    while (filled < alphabet_size and kraft_sum < 32768) {
        const sym = try clen_tree.decode(br);
        switch (sym) {
            0 => {
                lengths[filled] = 0;
                filled += 1;
                prev_repeat_code = 0;
            },
            1...15 => {
                lengths[filled] = @intCast(sym);
                prev_len = @intCast(sym);
                kraft_sum += @as(u32, 1) << @intCast(15 - sym);
                filled += 1;
                prev_repeat_code = 0;
            },
            16 => {
                const extra: usize = @as(usize, try br.readBits(2)) + 3;
                var new_len: usize = undefined;
                if (prev_repeat_code == 16) {
                    new_len = 4 * (prev_repeat_len - 2) + extra;
                } else {
                    new_len = extra;
                }
                const emit: usize = if (prev_repeat_code == 16) new_len - prev_repeat_len else new_len;
                if (filled + emit > alphabet_size) return error.InvalidBrotli;
                if (prev_len > 0) kraft_sum += @as(u32, @intCast(emit)) * (@as(u32, 1) << @intCast(15 - prev_len));
                for (0..emit) |_| {
                    lengths[filled] = prev_len;
                    filled += 1;
                }
                prev_repeat_code = 16;
                prev_repeat_len = new_len;
            },
            17 => {
                const extra: usize = @as(usize, try br.readBits(3)) + 3;
                var new_len: usize = undefined;
                if (prev_repeat_code == 17) {
                    new_len = 8 * (prev_repeat_len - 2) + extra;
                } else {
                    new_len = extra;
                }
                const emit: usize = if (prev_repeat_code == 17) new_len - prev_repeat_len else new_len;
                if (filled + emit > alphabet_size) return error.InvalidBrotli;
                for (0..emit) |_| {
                    lengths[filled] = 0;
                    filled += 1;
                }
                prev_repeat_code = 17;
                prev_repeat_len = new_len;
            },
            else => return error.InvalidBrotli,
        }
    }
    return buildHuffman(alloc, lengths);
}
fn readClenLength(br: *BitReader) Error!u8 {
    const b1 = try br.readBit();
    if (b1 == 0) {
        const b2 = try br.readBit();
        return if (b2 == 0) 0 else 3;
    }
    const b2 = try br.readBit();
    if (b2 == 0) return 4;
    const b3 = try br.readBit();
    if (b3 == 0) return 2;
    const b4 = try br.readBit();
    return if (b4 == 0) 1 else 5;
}
fn readNTypes(br: *BitReader) Error!u32 {
    if (try br.readBit() == 0) return 1;
    const a = try br.readBits(3);
    if (a == 0) return 2;
    const extra = try br.readBits(@intCast(a));
    return (@as(u32, 1) << @intCast(a)) + 1 + extra;
}
const block_count_extra = [_]u6{ 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 7, 8, 9, 10, 11, 12, 13, 24 };
const block_count_offset = [_]u32{ 1, 5, 9, 13, 17, 25, 33, 41, 49, 65, 81, 97, 113, 145, 177, 209, 241, 305, 369, 497, 753, 1265, 2289, 4337, 8433, 16625 };
fn readBlockCount(br: *BitReader, tree: *const Huffman) Error!u32 {
    const sym = try tree.decode(br);
    if (sym >= 26) return error.InvalidBrotli;
    const extra = if (block_count_extra[sym] > 0) try br.readBits(block_count_extra[sym]) else 0;
    return block_count_offset[sym] + extra;
}
const BlockState = struct {
    num_types: u32 = 1,
    cur_type: u32 = 0,
    prev_type: u32 = 1,
    count: u32 = 16777216,
    type_tree: Huffman = .{},
    count_tree: Huffman = .{},
    fn readSwitch(self: *BlockState, br: *BitReader) Error!void {
        const sym = try self.type_tree.decode(br);
        var new_type: u32 = undefined;
        if (sym == 0) {
            new_type = self.prev_type;
        } else if (sym == 1) {
            new_type = self.cur_type + 1;
            if (new_type == self.num_types) new_type = 0;
        } else {
            new_type = sym - 2;
        }
        if (new_type >= self.num_types) return error.InvalidBrotli;
        self.prev_type = self.cur_type;
        self.cur_type = new_type;
        self.count = try readBlockCount(br, &self.count_tree);
    }
    fn maybeSwitch(self: *BlockState, br: *BitReader) Error!void {
        if (self.num_types >= 2 and self.count == 0) try self.readSwitch(br);
    }
};
fn readContextMap(alloc: std.mem.Allocator, br: *BitReader, num_ctx: usize, num_trees: u32) Error![]u8 {
    var rlemax: u32 = 0;
    if (try br.readBit() != 0) {
        rlemax = (try br.readBits(4)) + 1;
    }
    const alphabet: usize = @intCast(num_trees + rlemax);
    const tree = try readHuffmanCode(alloc, br, alphabet);
    var values = try alloc.alloc(u8, num_ctx);
    errdefer alloc.free(values);
    var filled: usize = 0;
    while (filled < num_ctx) {
        const sym = try tree.decode(br);
        if (sym == 0) {
            values[filled] = 0;
            filled += 1;
        } else if (sym <= rlemax) {
            const extra = try br.readBits(@intCast(sym));
            const run: usize = (@as(usize, 1) << @intCast(sym)) + extra;
            if (filled + run > num_ctx) return error.InvalidBrotli;
            for (0..run) |i| values[filled + i] = 0;
            filled += run;
        } else {
            values[filled] = @intCast(sym - rlemax);
            filled += 1;
        }
    }
    if (try br.readBit() != 0) {
        var mtf: [256]u8 = undefined;
        for (0..256) |i| mtf[i] = @intCast(i);
        for (values) |*v| {
            const index = v.*;
            const value = mtf[index];
            v.* = value;
            var j: usize = index;
            while (j > 0) : (j -= 1) mtf[j] = mtf[j - 1];
            mtf[0] = value;
        }
    }
    return values;
}
const lut0 = [_]u8{
    0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 4, 0, 0, 4, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    8, 12, 16, 12, 12, 20, 12, 16, 24, 28, 12, 12, 32, 12, 36, 12,
    44, 44, 44, 44, 44, 44, 44, 44, 44, 44, 32, 32, 24, 40, 28, 12,
    12, 48, 52, 52, 52, 48, 52, 52, 52, 48, 52, 52, 52, 52, 52, 48,
    52, 52, 52, 52, 52, 48, 52, 52, 52, 52, 52, 24, 12, 28, 12, 12,
    12, 56, 60, 60, 60, 56, 60, 60, 60, 56, 60, 60, 60, 60, 60, 56,
    60, 60, 60, 60, 60, 56, 60, 60, 60, 60, 60, 24, 12, 28, 12, 0,
    0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1,
    0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1,
    0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1,
    0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1,
    2, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 3,
    2, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 3,
    2, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 3,
    2, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 3,
};
const lut1 = [_]u8{
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1,
    1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1,
    1, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3,
    3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 1, 1, 1, 1, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
};
const lut2 = [_]u8{
    0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
    3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3,
    3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3,
    3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3,
    3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3,
    4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
    4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
    4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
    4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
    5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5,
    5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5,
    5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5,
    6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 7,
};
const doffset = blk: {
    var arr: [25]usize = @splat(0);
    var acc: usize = 0;
    for (0..25) |len| {
        arr[len] = acc;
        const nw: usize = if (len < 4) 0 else (@as(usize, 1) << dictmod.ndbits[len]);
        acc += len * nw;
    }
    break :blk arr;
};
fn ferment(word: []u8, pos: usize) usize {
    if (word[pos] < 192) {
        if (word[pos] >= 97 and word[pos] <= 122) word[pos] ^= 32;
        return 1;
    } else if (word[pos] < 224) {
        if (pos + 1 < word.len) word[pos + 1] ^= 32;
        return 2;
    } else {
        if (pos + 2 < word.len) word[pos + 2] ^= 5;
        return 3;
    }
}
const Decoder = struct {
    br: BitReader,
    out: std.ArrayList(u8),
    alloc: std.mem.Allocator,
    window: usize,
    p1: u8 = 0,
    p2: u8 = 0,
    last_dists: [4]u32 = .{ 4, 11, 15, 16 },
    scratch: [64]u8 = undefined,

    fn appendByte(self: *Decoder, b: u8) Error!void {
        self.out.append(self.alloc, b) catch return error.OutOfMemory;
        self.p2 = self.p1;
        self.p1 = b;
    }
    fn appendSlice(self: *Decoder, bs: []const u8) Error!void {
        self.out.appendSlice(self.alloc, bs) catch return error.OutOfMemory;
        if (bs.len >= 1) {
            self.p2 = if (bs.len >= 2) bs[bs.len - 2] else self.p1;
            self.p1 = bs[bs.len - 1];
        }
    }
    fn dictWord(self: *Decoder, length: usize, dist: u64, max_allowed: usize) Error![]const u8 {
        if (length < 4 or length > 24) return error.InvalidBrotli;
        const word_id = dist - (@as(u64, max_allowed) + 1);
        const ndb = dictmod.ndbits[length];
        const nwords: u64 = @as(u64, 1) << @intCast(ndb);
        const index: usize = @intCast(word_id % nwords);
        const transform_id: usize = @intCast(word_id / nwords);
        if (transform_id > 120) return error.InvalidBrotli;
        const base = dictmod.dict_data[doffset[length] + index * length .. doffset[length] + (index + 1) * length];
        var word_buf: [38]u8 = undefined;
        var wlen: usize = 0;
        const prefix = dictmod.transform_prefix[transform_id];
        const suffix = dictmod.transform_suffix[transform_id];
        @memcpy(word_buf[wlen..][0..prefix.len], prefix);
        wlen += prefix.len;
        const kind = dictmod.transform_kind[transform_id];
        var core_start: usize = 0;
        var core_end: usize = base.len;
        if (kind >= 3 and kind <= 11) {
            const k: usize = kind - 2;
            core_start = @min(k, base.len);
        } else if (kind >= 12 and kind <= 20) {
            const k: usize = kind - 11;
            core_end = if (base.len > k) base.len - k else 0;
        }
        @memcpy(word_buf[wlen..][0 .. core_end - core_start], base[core_start..core_end]);
        wlen += core_end - core_start;
        if (kind == 1) {
            if (wlen > 0) _ = ferment(word_buf[prefix.len..wlen], 0);
        } else if (kind == 2) {
            var i: usize = 0;
            const seg = word_buf[prefix.len..wlen];
            while (i < seg.len) {
                i += ferment(seg, i);
            }
        }
        @memcpy(word_buf[wlen..][0..suffix.len], suffix);
        wlen += suffix.len;
        @memcpy(self.scratch[0..wlen], word_buf[0..wlen]);
        return self.scratch[0..wlen];
    }
    fn contextId(self: *Decoder, mode: u32) usize {
        return switch (mode) {
            0 => self.p1 & 0x3F,
            1 => @as(usize, self.p1 >> 2),
            2 => @as(usize, lut0[self.p1]) | @as(usize, lut1[self.p2]),
            else => (@as(usize, lut2[self.p1]) << 3) | @as(usize, lut2[self.p2]),
        };
    }
};
const insert_extra = [_]u6{ 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 12, 14, 24 };
const insert_offset = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 8, 10, 14, 18, 26, 34, 50, 66, 98, 130, 194, 322, 578, 1090, 2114, 6210, 22594 };
const copy_extra = [_]u6{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 24 };
const copy_offset = [_]u32{ 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 14, 18, 22, 30, 38, 54, 70, 102, 134, 198, 326, 582, 1094, 2118 };
const cmd_cells = [_]struct { ins: u32, copy: u32, dist0: bool }{
    .{ .ins = 0, .copy = 0, .dist0 = true },
    .{ .ins = 0, .copy = 8, .dist0 = true },
    .{ .ins = 0, .copy = 0, .dist0 = false },
    .{ .ins = 0, .copy = 8, .dist0 = false },
    .{ .ins = 8, .copy = 0, .dist0 = false },
    .{ .ins = 8, .copy = 8, .dist0 = false },
    .{ .ins = 0, .copy = 16, .dist0 = false },
    .{ .ins = 16, .copy = 0, .dist0 = false },
    .{ .ins = 8, .copy = 16, .dist0 = false },
    .{ .ins = 16, .copy = 8, .dist0 = false },
    .{ .ins = 16, .copy = 16, .dist0 = false },
};
fn readWindowBits(br: *BitReader) Error!u32 {
    if (try br.readBit() == 0) return 16;
    const n = try br.readBits(3);
    if (n != 0) return 17 + n;
    const m = try br.readBits(3);
    if (m == 0) return 17;
    if (m == 1) return error.InvalidBrotli;
    return 8 + m;
}
fn readNTypesL(br: *BitReader) Error!u32 {
    return readNTypes(br);
}
pub fn decompress(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var arena_inst = std.heap.ArenaAllocator.init(alloc);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var dec = Decoder{
        .br = .{ .data = input },
        .out = .empty,
        .alloc = alloc,
        .window = 0,
    };
    const wbits = try readWindowBits(&dec.br);
    dec.window = (@as(usize, 1) << @intCast(wbits)) - 16;
    while (true) {
        const is_last = try dec.br.readBit() != 0;
        if (is_last and try dec.br.readBit() != 0) break;
        const mnib_code = try dec.br.readBits(2);
        if (mnib_code == 3) {
            if (try dec.br.readBit() != 0) return error.InvalidBrotli;
            const mskipbytes = try dec.br.readBits(2);
            var mskiplen: usize = 0;
            if (mskipbytes > 0) {
                mskiplen = @as(usize, try dec.br.readBits(@intCast(mskipbytes * 8))) + 1;
            }
            dec.br.alignByte();
            _ = try dec.br.readBytes(mskiplen);
            continue;
        }
        const mnibbles: u32 = @as(u32, mnib_code) + 4;
        const mlen_minus1 = try dec.br.readBits(@intCast(mnibbles * 4));
        const mlen: usize = @as(usize, mlen_minus1) + 1;
        if (!is_last and try dec.br.readBit() != 0) {
            dec.br.alignByte();
            const raw = try dec.br.readBytes(mlen);
            try dec.appendSlice(raw);
            continue;
        }
        var cats: [3]BlockState = @splat(.{});
        const cat_order = [_]usize{ 0, 1, 2 };
        _ = cat_order;
        var literal_modes: []u8 = &.{};
        var npostfix: u32 = 0;
        var ndirect: u32 = 0;
        var ntrees_l: u32 = 1;
        var ntrees_d: u32 = 1;
        var cmap_l: []u8 = &.{};
        var cmap_d: []u8 = &.{};
        var lit_trees: []Huffman = &.{};
        var ins_trees: []Huffman = &.{};
        var dist_trees: []Huffman = &.{};
        const dist_alphabet_size = blk: {
            var bs: [3]BlockState = undefined;
            for (0..3) |ci| {
                const nt = try readNTypesL(&dec.br);
                bs[ci] = .{ .num_types = nt };
                if (nt >= 2) {
                    bs[ci].type_tree = try readHuffmanCode(arena, &dec.br, @intCast(nt + 2));
                    bs[ci].count_tree = try readHuffmanCode(arena, &dec.br, 26);
                    bs[ci].count = try readBlockCount(&dec.br, &bs[ci].count_tree);
                }
            }
            cats = bs;
            literal_modes = try arena.alloc(u8, cats[0].num_types);
            var npost: u32 = 0;
            var nd: u32 = 0;
            _ = &npost;
            _ = &nd;
            break :blk true;
        };
        _ = dist_alphabet_size;
        npostfix = try dec.br.readBits(2);
        ndirect = (try dec.br.readBits(4)) << @intCast(npostfix);
        for (0..cats[0].num_types) |i| {
            literal_modes[i] = @intCast(try dec.br.readBits(2));
        }
        ntrees_l = try readNTypesL(&dec.br);
        if (ntrees_l >= 2) {
            cmap_l = try readContextMap(arena, &dec.br, @intCast(64 * cats[0].num_types), ntrees_l);
        } else {
            cmap_l = try arena.alloc(u8, @intCast(64 * cats[0].num_types));
            @memset(cmap_l, 0);
        }
        ntrees_d = try readNTypesL(&dec.br);
        if (ntrees_d >= 2) {
            cmap_d = try readContextMap(arena, &dec.br, @intCast(4 * cats[2].num_types), ntrees_d);
        } else {
            cmap_d = try arena.alloc(u8, @intCast(4 * cats[2].num_types));
            @memset(cmap_d, 0);
        }
        lit_trees = try arena.alloc(Huffman, ntrees_l);
        for (0..ntrees_l) |i| lit_trees[i] = try readHuffmanCode(arena, &dec.br, 256);
        ins_trees = try arena.alloc(Huffman, cats[1].num_types);
        for (0..cats[1].num_types) |i| ins_trees[i] = try readHuffmanCode(arena, &dec.br, 704);
        const dist_alphabet: usize = 16 + ndirect + (@as(usize, 48) << @intCast(npostfix));
        dist_trees = try arena.alloc(Huffman, ntrees_d);
        for (0..ntrees_d) |i| dist_trees[i] = try readHuffmanCode(arena, &dec.br, dist_alphabet);
        var produced: usize = 0;
        while (produced < mlen) {
            try cats[1].maybeSwitch(&dec.br);
            cats[1].count -= 1;
            const cmd_sym = try ins_trees[cats[1].cur_type].decode(&dec.br);
            if (cmd_sym > 703) return error.InvalidBrotli;
            const cell = cmd_cells[cmd_sym >> 6];
            const ins_code = cell.ins + ((cmd_sym >> 3) & 7);
            const copy_code = cell.copy + (cmd_sym & 7);
            const ilen: usize = insert_offset[ins_code] + (if (insert_extra[ins_code] > 0) try dec.br.readBits(insert_extra[ins_code]) else 0);
            const clen: usize = copy_offset[copy_code] + (if (copy_extra[copy_code] > 0) try dec.br.readBits(copy_extra[copy_code]) else 0);
            var ii: usize = 0;
            while (ii < ilen) : (ii += 1) {
                try cats[0].maybeSwitch(&dec.br);
                cats[0].count -= 1;
                const cid = dec.contextId(literal_modes[cats[0].cur_type]);
                const tidx = cmap_l[@as(usize, cats[0].cur_type) * 64 + cid];
                const lit = try lit_trees[tidx].decode(&dec.br);
                try dec.appendByte(@intCast(lit));
                produced += 1;
            }
            if (produced >= mlen) break;
            var dist: u64 = 0;
            var is_dict = false;
            if (cell.dist0) {
                dist = dec.last_dists[0];
            } else {
                try cats[2].maybeSwitch(&dec.br);
                cats[2].count -= 1;
                const dcid: usize = if (clen == 2) 0 else if (clen == 3) 1 else if (clen == 4) 2 else 3;
                const dtidx = cmap_d[@as(usize, cats[2].cur_type) * 4 + dcid];
                const dcode = try dist_trees[dtidx].decode(&dec.br);
                if (dcode < 16) {
                    const base: i64 = switch (dcode) {
                        0 => @intCast(dec.last_dists[0]),
                        1 => @intCast(dec.last_dists[1]),
                        2 => @intCast(dec.last_dists[2]),
                        3 => @intCast(dec.last_dists[3]),
                        4 => @as(i64, @intCast(dec.last_dists[0])) - 1,
                        5 => @as(i64, @intCast(dec.last_dists[0])) + 1,
                        6 => @as(i64, @intCast(dec.last_dists[0])) - 2,
                        7 => @as(i64, @intCast(dec.last_dists[0])) + 2,
                        8 => @as(i64, @intCast(dec.last_dists[0])) - 3,
                        9 => @as(i64, @intCast(dec.last_dists[0])) + 3,
                        10 => @as(i64, @intCast(dec.last_dists[1])) - 1,
                        11 => @as(i64, @intCast(dec.last_dists[1])) + 1,
                        12 => @as(i64, @intCast(dec.last_dists[1])) - 2,
                        13 => @as(i64, @intCast(dec.last_dists[1])) + 2,
                        14 => @as(i64, @intCast(dec.last_dists[1])) - 3,
                        else => @as(i64, @intCast(dec.last_dists[1])) + 3,
                    };
                    if (base <= 0) return error.InvalidBrotli;
                    dist = @intCast(base);
                } else if (dcode < 16 + ndirect) {
                    dist = @as(u64, dcode - 15);
                } else {
                    const ndistbits: u32 = 1 + ((dcode - ndirect - 16) >> @intCast(npostfix + 1));
                    const dextra = try dec.br.readBits(@intCast(ndistbits));
                    const hcode = (dcode - ndirect - 16) >> @intCast(npostfix);
                    const lcode = (dcode - ndirect - 16) & ((@as(u32, 1) << @intCast(npostfix)) - 1);
                    const offset: u64 = (@as(u64, 2 + (hcode & 1)) << @intCast(ndistbits)) - 4;
                    dist = (((offset + dextra) << @intCast(npostfix)) + lcode + ndirect + 1);
                }
                const max_allowed = @min(dec.window, dec.out.items.len);
                if (dist > max_allowed) {
                    is_dict = true;
                } else if (dcode != 0) {
                    dec.last_dists[3] = dec.last_dists[2];
                    dec.last_dists[2] = dec.last_dists[1];
                    dec.last_dists[1] = dec.last_dists[0];
                    dec.last_dists[0] = @intCast(dist);
                }
            }
            if (is_dict) {
                const max_allowed = @min(dec.window, dec.out.items.len);
                const word = try dec.dictWord(clen, dist, max_allowed);
                try dec.appendSlice(word);
                produced += word.len;
            } else {
                if (dist == 0) return error.InvalidBrotli;
                if (produced + clen > mlen) return error.InvalidBrotli;
                var ci: usize = 0;
                while (ci < clen) : (ci += 1) {
                    const src_idx = dec.out.items.len - @as(usize, @intCast(dist));
                    try dec.appendByte(dec.out.items[src_idx]);
                }
                produced += clen;
            }
        }
        if (is_last) break;
    }
    return dec.out.toOwnedSlice(alloc) catch return error.OutOfMemory;
}

test "lut crc" {
    try std.testing.expectEqual(@as(u32, 0x8e91efb7), std.hash.Crc32.hash(&lut0));
    try std.testing.expectEqual(@as(u32, 0xd01a32f4), std.hash.Crc32.hash(&lut1));
    try std.testing.expectEqual(@as(u32, 0x0dd7a0d6), std.hash.Crc32.hash(&lut2));
    try std.testing.expectEqual(@as(u32, 0x5136cb04), std.hash.Crc32.hash(dictmod.dict_data));
}
test "brotli vectors" {
    const vectors = @import("brotli_vectors.zig").vectors;
    for (vectors) |vec| {
        const out = try decompress(std.testing.allocator, vec.compressed);
        defer std.testing.allocator.free(out);
        try std.testing.expectEqualSlices(u8, vec.expected, out);
    }
}

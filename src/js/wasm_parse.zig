const std = @import("std");
const builtin = @import("builtin");
const root = @import("wasm.zig");
const Error = root.Error;
const ValType = root.ValType;
const FuncType = root.FuncType;
const FieldType = root.FieldType;
const TypeDef = root.TypeDef;
const Limits = root.Limits;
const Memory = root.Memory;
const Table = root.Table;
const GlobalCell = root.GlobalCell;
const ImportValues = root.ImportValues;
const FuncInst = root.FuncInst;
const WasmFunc = root.WasmFunc;
const HostFunc = root.HostFunc;
const Module = root.Module;
const Instr = root.Instr;
const Imm = root.Imm;
const MemArg = root.MemArg;
const MemLane = root.MemLane;
const BrCastImm = root.BrCastImm;
const CallIndirect = root.CallIndirect;
const BlockSig = root.BlockSig;
const ImportKind = root.ImportKind;
const TableType = root.TableType;
const GlobalType = root.GlobalType;
const Import = root.Import;
const Export = root.Export;
const GlobalDef = root.GlobalDef;
const ElemItem = root.ElemItem;
const ElemSegRaw = root.ElemSegRaw;
const DataSegRaw = root.DataSegRaw;
const CodeFunc = root.CodeFunc;
const DataSeg = root.DataSeg;
const ElemSeg = root.ElemSeg;
const Instance = root.Instance;
const WVal = root.WVal;
const HeapObj = root.HeapObj;
const BT_I32 = root.BT_I32;
const BT_I64 = root.BT_I64;
const BT_F32 = root.BT_F32;
const BT_F64 = root.BT_F64;
const BT_V128 = root.BT_V128;
const BT_REF = root.BT_REF;
const TT_2I32 = root.TT_2I32;
const TT_2I64 = root.TT_2I64;
const TT_2F32 = root.TT_2F32;
const TT_2F64 = root.TT_2F64;
const TT_I32I64 = root.TT_I32I64;
const TT_I32F32 = root.TT_I32F32;
const TT_I32F64 = root.TT_I32F64;
const Reader = struct {
    data: []const u8,
    pos: usize = 0,
    fn remaining(self: *Reader) usize {
        return self.data.len - self.pos;
    }
    fn byte(self: *Reader) Error!u8 {
        if (self.pos >= self.data.len) return error.InvalidWasm;
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }
    fn bytes(self: *Reader, n: usize) Error![]const u8 {
        if (self.pos + n > self.data.len) return error.InvalidWasm;
        defer self.pos += n;
        return self.data[self.pos .. self.pos + n];
    }
    fn uleb(self: *Reader) Error!u64 {
        var result: u64 = 0;
        var shift: u6 = 0;
        while (true) {
            const b = try self.byte();
            if (shift < 64) result |= @as(u64, b & 0x7F) << shift;
            if (b & 0x80 == 0) break;
            shift += 7;
            if (shift >= 70) return error.InvalidWasm;
        }
        return result;
    }
    fn sleb(self: *Reader) Error!i64 {
        var result: i64 = 0;
        var shift: u6 = 0;
        var b: u8 = 0;
        while (true) {
            b = try self.byte();
            if (shift < 64) result |= @as(i64, @intCast(@as(u64, b & 0x7F) << shift));
            shift += 7;
            if (b & 0x80 == 0) break;
            if (shift >= 70) return error.InvalidWasm;
        }
        if (shift < 64 and (b & 0x40) != 0) result |= -@as(i64, 1) << shift;
        return result;
    }
    fn name(self: *Reader) Error![]const u8 {
        const len: usize = @intCast(try self.uleb());
        return self.bytes(len);
    }
};

fn parseValType(r: *Reader) Error!ValType {
    return switch (try r.byte()) {
        0x7F => .i32,
        0x7E => .i64,
        0x7D => .f32,
        0x7C => .f64,
        0x7B => .v128,
        0x70 => .funcref,
        0x6F => .externref,
        0x71, 0x73, 0x72 => .ref_null,
        0x6E, 0x6D, 0x6C, 0x6B, 0x6A, 0x69 => .ref,
        0x63 => blk: {
            const ht = try r.sleb();
            break :blk if (ht == -16) .funcref else .ref_null;
        },
        0x64 => blk: {
            _ = try r.sleb();
            break :blk .ref;
        },
        else => return error.InvalidWasm,
    };
}
fn parseLimits(r: *Reader) Error!Limits {
    const flags = try r.uleb();
    if (flags & 0x4 != 0) return error.InvalidWasm;
    const has_max = flags & 0x1 != 0;
    const shared = flags & 0x2 != 0;
    if (shared and !has_max) return error.InvalidWasm;
    const min: u32 = @intCast(try r.uleb());
    var max: ?u32 = null;
    if (has_max) max = @intCast(try r.uleb());
    return .{ .min = min, .max = max, .shared = shared };
}
fn parseBlockSig(r: *Reader, types: []const TypeDef) Error!BlockSig {
    const bt = try r.sleb();
    if (bt >= 0) {
        const idx: usize = @intCast(bt);
        if (idx >= types.len) return error.InvalidWasm;
        const td = types[idx];
        if (td.kind != .func) return error.InvalidWasm;
        return .{ .params = td.kind.func.params.len, .results = td.kind.func.results.len, .params_t = td.kind.func.params, .results_t = td.kind.func.results };
    }
    if (bt == -29 or bt == -28) {
        _ = try r.sleb();
        return .{ .params = 0, .results = 1, .results_t = &BT_REF };
    }
    if (bt == -64) return .{};
    const rt: []const ValType = switch (bt) {
        -1 => &BT_I32,
        -2 => &BT_I64,
        -3 => &BT_F32,
        -4 => &BT_F64,
        -5 => &BT_V128,
        else => &BT_REF,
    };
    return .{ .params = 0, .results = 1, .results_t = rt };
}
fn parseMemArg(r: *Reader) Error!MemArg {
    var al = try r.uleb();
    var mem_idx: u32 = 0;
    if (al & 0x40 != 0) {
        al &= ~@as(u64, 0x40);
        mem_idx = @intCast(try r.uleb());
    }
    const off = try r.uleb();
    return .{ .align_ = @intCast(al), .offset = off, .mem_idx = mem_idx };
}
const SeqResult = struct { instrs: []Instr, terminator: enum { end, else_ } };
fn parseSeq(alloc: std.mem.Allocator, r: *Reader, types: []const TypeDef) Error!SeqResult {
    var out: std.ArrayList(Instr) = .empty;
    errdefer out.deinit(alloc);
    while (true) {
        const op_byte = try r.byte();
        switch (op_byte) {
            0x0B => return .{ .instrs = try out.toOwnedSlice(alloc), .terminator = .end },
            0x05 => return .{ .instrs = try out.toOwnedSlice(alloc), .terminator = .else_ },
            0x02, 0x03, 0x04 => {
                const sig = try parseBlockSig(r, types);
                const first = try parseSeq(alloc, r, types);
                var else_body: []Instr = &.{};
                if (op_byte == 0x04 and first.terminator == .else_) {
                    const second = try parseSeq(alloc, r, types);
                    if (second.terminator != .end) return error.InvalidWasm;
                    else_body = second.instrs;
                } else if (first.terminator != .end) return error.InvalidWasm;
                try out.append(alloc, .{ .op = op_byte, .imm = .{ .block = sig }, .body = first.instrs, .else_body = else_body });
            },
            0x00, 0x01, 0x0F, 0x1A, 0x1B, 0x45, 0xD1, 0xD3, 0xD4 => {
                try out.append(alloc, .{ .op = op_byte });
            },
            0x0C, 0x0D, 0x10, 0x12, 0x14, 0x15, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0xD2, 0xD5, 0xD6 => {
                const v: u32 = @intCast(try r.uleb());
                try out.append(alloc, .{ .op = op_byte, .imm = .{ .u32v = v } });
            },
            0x0E => {
                const n: usize = @intCast(try r.uleb());
                var labels = try alloc.alloc(u32, n + 1);
                for (0..n + 1) |i| labels[i] = @intCast(try r.uleb());
                try out.append(alloc, .{ .op = op_byte, .imm = .{ .br_table = labels } });
            },
            0x11, 0x13 => {
                const t: u32 = @intCast(try r.uleb());
                const tb: u32 = @intCast(try r.uleb());
                try out.append(alloc, .{ .op = op_byte, .imm = .{ .call_indirect = .{ .type_idx = t, .table_idx = tb } } });
            },
            0x1C => {
                const n = try r.uleb();
                if (n != 1) return error.InvalidWasm;
                _ = try parseValType(r);
                try out.append(alloc, .{ .op = op_byte });
            },
            0x28...0x3E => {
                var al = try r.uleb();
                var mem_idx: u32 = 0;
                if (al & 0x40 != 0) {
                    al &= ~@as(u64, 0x40);
                    mem_idx = @intCast(try r.uleb());
                }
                const off = try r.uleb();
                try out.append(alloc, .{ .op = op_byte, .imm = .{ .memarg = .{ .align_ = @intCast(al), .offset = off, .mem_idx = mem_idx } } });
            },
            0x3F, 0x40 => {
                _ = try r.byte();
                try out.append(alloc, .{ .op = op_byte, .imm = .{ .u32v = 0 } });
            },
            0x41 => {
                try out.append(alloc, .{ .op = op_byte, .imm = .{ .i32v = @intCast(try r.sleb()) } });
            },
            0x42 => {
                try out.append(alloc, .{ .op = op_byte, .imm = .{ .i64v = try r.sleb() } });
            },
            0x43 => {
                const bs = try r.bytes(4);
                const v: f32 = @bitCast(std.mem.readInt(u32, bs[0..4], .little));
                try out.append(alloc, .{ .op = op_byte, .imm = .{ .f32v = v } });
            },
            0x44 => {
                const bs = try r.bytes(8);
                const v: f64 = @bitCast(std.mem.readInt(u64, bs[0..8], .little));
                try out.append(alloc, .{ .op = op_byte, .imm = .{ .f64v = v } });
            },
            0x46...0xC4 => {
                try out.append(alloc, .{ .op = op_byte });
            },
            0xD0 => {
                const ht = try r.sleb();
                try out.append(alloc, .{ .op = op_byte, .imm = .{ .heap_type = @intCast(ht) } });
            },
            0xFD => {
                const sub: u32 = @intCast(try r.uleb());
                if (sub > 255) return error.InvalidWasm;
                const op: u16 = 0x200 + @as(u16, @intCast(sub));
                switch (sub) {
                    0...11, 92, 93 => try out.append(alloc, .{ .op = op, .imm = .{ .memarg = try parseMemArg(r) } }),
                    12, 13 => {
                        const bs = try r.bytes(16);
                        var b: [16]u8 = undefined;
                        @memcpy(&b, bs);
                        try out.append(alloc, .{ .op = op, .imm = .{ .bytes16 = b } });
                    },
                    21...34 => try out.append(alloc, .{ .op = op, .imm = .{ .u32v = try r.byte() } }),
                    84...91 => {
                        const ma = try parseMemArg(r);
                        const lane = try r.byte();
                        try out.append(alloc, .{ .op = op, .imm = .{ .mem_lane = .{ .memarg = ma, .lane = lane } } });
                    },
                    else => try out.append(alloc, .{ .op = op }),
                }
            },
            0xFE => {
                const sub: u32 = @intCast(try r.uleb());
                if (sub > 0xFF) return error.InvalidWasm;
                const op: u16 = 0x300 + @as(u16, @intCast(sub));
                if (sub == 3) {
                    _ = try r.byte();
                    try out.append(alloc, .{ .op = op });
                } else {
                    try out.append(alloc, .{ .op = op, .imm = .{ .memarg = try parseMemArg(r) } });
                }
            },
            0xFB => {
                const sub: u32 = @intCast(try r.uleb());
                if (sub > 30) return error.InvalidWasm;
                const op: u16 = 0x400 + @as(u16, @intCast(sub));
                switch (sub) {
                    0, 1, 6, 7, 11, 12, 13, 14, 16 => try out.append(alloc, .{ .op = op, .imm = .{ .u32v = @intCast(try r.uleb()) } }),
                    2, 3, 4, 5, 8, 9, 10, 17, 18, 19 => {
                        const t1: u32 = @intCast(try r.uleb());
                        const t2: u32 = @intCast(try r.uleb());
                        try out.append(alloc, .{ .op = op, .imm = .{ .pair = .{ t1, t2 } } });
                    },
                    20, 21, 22, 23 => try out.append(alloc, .{ .op = op, .imm = .{ .heap_type = @intCast(try r.sleb()) } }),
                    24, 25 => {
                        const flags = try r.byte();
                        const label: u32 = @intCast(try r.uleb());
                        const h1: i32 = @intCast(try r.sleb());
                        const h2: i32 = @intCast(try r.sleb());
                        try out.append(alloc, .{ .op = op, .imm = .{ .br_cast = .{ .flags = flags, .label = label, .ht1 = h1, .ht2 = h2 } } });
                    },
                    else => try out.append(alloc, .{ .op = op }),
                }
            },
            0xFC => {
                const sub: u16 = @intCast(try r.uleb());
                const op: u16 = 0x100 + sub;
                switch (sub) {
                    0...7 => try out.append(alloc, .{ .op = op }),
                    8 => {
                        const d: u32 = @intCast(try r.uleb());
                        const m: u32 = @intCast(try r.uleb());
                        _ = m;
                        try out.append(alloc, .{ .op = op, .imm = .{ .u32v = d } });
                    },
                    9 => {
                        const d: u32 = @intCast(try r.uleb());
                        try out.append(alloc, .{ .op = op, .imm = .{ .u32v = d } });
                    },
                    10, 11 => try out.append(alloc, .{ .op = op, .imm = .{ .u32v = @intCast(try r.uleb()) } }),
                    12 => {
                        const eidx: u32 = @intCast(try r.uleb());
                        const tidx: u32 = @intCast(try r.uleb());
                        try out.append(alloc, .{ .op = op, .imm = .{ .pair = .{ eidx, tidx } } });
                    },
                    13 => {
                        const eidx: u32 = @intCast(try r.uleb());
                        try out.append(alloc, .{ .op = op, .imm = .{ .u32v = eidx } });
                    },
                    14 => {
                        const dst: u32 = @intCast(try r.uleb());
                        _ = try r.uleb();
                        try out.append(alloc, .{ .op = op, .imm = .{ .u32v = dst } });
                    },
                    15, 16, 17 => {
                        const t: u32 = @intCast(try r.uleb());
                        try out.append(alloc, .{ .op = op, .imm = .{ .u32v = t } });
                    },
                    else => return error.InvalidWasm,
                }
            },
            else => return error.InvalidWasm,
        }
    }
}

fn parseFuncType(alloc: std.mem.Allocator, r: *Reader) Error!FuncType {
    if (try r.byte() != 0x60) return error.InvalidWasm;
    const np: usize = @intCast(try r.uleb());
    const params = try alloc.alloc(ValType, np);
    for (params) |*p| p.* = try parseValType(r);
    const nr: usize = @intCast(try r.uleb());
    const results = try alloc.alloc(ValType, nr);
    for (results) |*p| p.* = try parseValType(r);
    return .{ .params = params, .results = results };
}

fn parseFieldType(alloc: std.mem.Allocator, r: *Reader) Error!FieldType {
    _ = alloc;
    if (r.pos >= r.data.len) return error.InvalidWasm;
    const b = r.data[r.pos];
    var ft: FieldType = undefined;
    if (b == 0x78) {
        r.pos += 1;
        ft = .{ .ty = .i32, .mutable = false, .packed_sz = 1 };
    } else if (b == 0x77) {
        r.pos += 1;
        ft = .{ .ty = .i32, .mutable = false, .packed_sz = 2 };
    } else {
        ft = .{ .ty = try parseValType(r), .mutable = false };
    }
    ft.mutable = (try r.byte()) != 0;
    return ft;
}
fn parseComptype(alloc: std.mem.Allocator, r: *Reader) Error!TypeDef.Kind {
    return switch (try r.byte()) {
        0x60 => blk: {
            const np: usize = @intCast(try r.uleb());
            const params = try alloc.alloc(ValType, np);
            for (params) |*p2| p2.* = try parseValType(r);
            const nr: usize = @intCast(try r.uleb());
            const results = try alloc.alloc(ValType, nr);
            for (results) |*p2| p2.* = try parseValType(r);
            break :blk .{ .func = .{ .params = params, .results = results } };
        },
        0x5F => blk: {
            const nf: usize = @intCast(try r.uleb());
            const fields = try alloc.alloc(FieldType, nf);
            for (fields) |*f2| f2.* = try parseFieldType(alloc, r);
            break :blk .{ .struct_ = fields };
        },
        0x5E => .{ .array = try parseFieldType(alloc, r) },
        else => return error.InvalidWasm,
    };
}
fn parseSubtype(alloc: std.mem.Allocator, r: *Reader, types: *std.ArrayList(TypeDef)) Error!void {
    var supers: []u32 = &.{};
    var is_final = true;
    if (r.pos >= r.data.len) return error.InvalidWasm;
    const b = r.data[r.pos];
    if (b == 0x50 or b == 0x4F) {
        r.pos += 1;
        is_final = b == 0x4F;
        const n: usize = @intCast(try r.uleb());
        supers = try alloc.alloc(u32, n);
        for (supers) |*s| s.* = @intCast(try r.uleb());
    }
    const kind = try parseComptype(alloc, r);
    try types.append(alloc, .{ .kind = kind, .supers = supers, .final = is_final });
}
fn valTypeSubtype(sub: ValType, sup: ValType) bool {
    if (sub == sup) return true;
    if (sup == .ref_null and sub == .ref) return true;
    return false;
}
fn fieldCompat(sub: FieldType, sup: FieldType) bool {
    if (sub.packed_sz != sup.packed_sz) return false;
    if (sup.mutable) return sub.mutable and sub.ty == sup.ty;
    return !sub.mutable and valTypeSubtype(sub.ty, sup.ty);
}
fn validateSubtypes(types: []const TypeDef) Error!void {
    for (types, 0..) |td, i| {
        if (td.supers.len > 1) return error.InvalidWasm;
        if (td.supers.len == 0) continue;
        const s = td.supers[0];
        if (s >= types.len or s == i) return error.InvalidWasm;
        var chain: u32 = s;
        var steps: usize = 0;
        while (true) {
            if (steps > types.len) return error.InvalidWasm;
            steps += 1;
            const nx = types[chain].supers;
            if (nx.len == 0) break;
            if (nx[0] >= types.len) return error.InvalidWasm;
            chain = nx[0];
        }
        const sup = types[s];
        if (sup.final) return error.InvalidWasm;
        switch (td.kind) {
            .struct_ => |sf| {
                const pf = switch (sup.kind) {
                    .struct_ => |x| x,
                    else => return error.InvalidWasm,
                };
                if (sf.len < pf.len) return error.InvalidWasm;
                for (pf, 0..) |pf2, fi| {
                    if (!fieldCompat(sf[fi], pf2)) return error.InvalidWasm;
                }
            },
            .array => |ae| {
                const pe = switch (sup.kind) {
                    .array => |x| x,
                    else => return error.InvalidWasm,
                };
                if (!fieldCompat(ae, pe)) return error.InvalidWasm;
            },
            .func => |ff| {
                const pf = switch (sup.kind) {
                    .func => |x| x,
                    else => return error.InvalidWasm,
                };
                if (ff.params.len != pf.params.len or ff.results.len != pf.results.len) return error.InvalidWasm;
                for (ff.params, pf.params) |sp2, pp| {
                    if (!valTypeSubtype(pp, sp2)) return error.InvalidWasm;
                }
                for (ff.results, pf.results) |sr, pr| {
                    if (!valTypeSubtype(sr, pr)) return error.InvalidWasm;
                }
            },
        }
    }
}
fn parseTypeEntry(alloc: std.mem.Allocator, r: *Reader, types: *std.ArrayList(TypeDef)) Error!void {
    if (r.pos >= r.data.len) return error.InvalidWasm;
    if (r.data[r.pos] == 0x4E) {
        r.pos += 1;
        const n: usize = @intCast(try r.uleb());
        for (0..n) |_| try parseSubtype(alloc, r, types);
    } else {
        try parseSubtype(alloc, r, types);
    }
}
pub fn parseModule(alloc: std.mem.Allocator, bytesIn: []const u8) Error!*Module {
    var r = Reader{ .data = bytesIn };
    if (r.remaining() < 8) return error.InvalidWasm;
    const magic = try r.bytes(4);
    if (!std.mem.eql(u8, magic, "\x00asm")) return error.InvalidWasm;
    const ver = try r.bytes(4);
    if (!std.mem.eql(u8, ver, "\x01\x00\x00\x00")) return error.InvalidWasm;
    const m = try alloc.create(Module);
    m.* = .{
        .alloc = alloc,
        .types = &.{},
        .imports = &.{},
        .func_type_idxs = &.{},
        .tables = &.{},
        .memories = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .elems = &.{},
        .codes = &.{},
        .datas = &.{},
        .import_counts = .{},
    };
    var types: std.ArrayList(TypeDef) = .empty;
    var imports: std.ArrayList(Import) = .empty;
    var func_type_idxs: std.ArrayList(u32) = .empty;
    var tables: std.ArrayList(TableType) = .empty;
    var memories: std.ArrayList(Limits) = .empty;
    var globals: std.ArrayList(GlobalDef) = .empty;
    var exports: std.ArrayList(Export) = .empty;
    var elems: std.ArrayList(ElemSegRaw) = .empty;
    var codes: std.ArrayList(CodeFunc) = .empty;
    var datas: std.ArrayList(DataSegRaw) = .empty;
    defer types.deinit(alloc);
    defer imports.deinit(alloc);
    defer func_type_idxs.deinit(alloc);
    defer tables.deinit(alloc);
    defer memories.deinit(alloc);
    defer globals.deinit(alloc);
    defer exports.deinit(alloc);
    defer elems.deinit(alloc);
    defer codes.deinit(alloc);
    defer datas.deinit(alloc);
    while (r.remaining() > 0) {
        const id = try r.byte();
        const size: usize = @intCast(try r.uleb());
        if (size > r.remaining()) return error.InvalidWasm;
        const sec_end = r.pos + size;
        switch (id) {
            0 => {
                _ = try r.bytes(size);
            },
            1 => {
                const n: usize = @intCast(try r.uleb());
                for (0..n) |_| try parseTypeEntry(alloc, &r, &types);
                try validateSubtypes(types.items);
            },
            2 => {
                const n: usize = @intCast(try r.uleb());
                for (0..n) |_| {
                    const mod_name = try r.name();
                    const nm = try r.name();
                    const kind_byte = try r.byte();
                    var imp = Import{ .module = mod_name, .name = nm, .kind = .func };
                    switch (kind_byte) {
                        0 => {
                            imp.kind = .func;
                            imp.type_idx = @intCast(try r.uleb());
                            m.import_counts.funcs += 1;
                        },
                        1 => {
                            imp.kind = .table;
                            imp.table_type = .{ .elem = try parseValType(&r), .limits = try parseLimits(&r) };
                            m.import_counts.tables += 1;
                        },
                        2 => {
                            imp.kind = .memory;
                            imp.limits = try parseLimits(&r);
                            m.import_counts.memories += 1;
                        },
                        3 => {
                            imp.kind = .global;
                            const gt = try parseValType(&r);
                            const mut = try r.byte();
                            imp.global_type = .{ .ty = gt, .mutable = mut != 0 };
                            m.import_counts.globals += 1;
                        },
                        else => return error.InvalidWasm,
                    }
                    try imports.append(alloc, imp);
                }
            },
            3 => {
                const n: usize = @intCast(try r.uleb());
                for (0..n) |_| try func_type_idxs.append(alloc, @intCast(try r.uleb()));
            },
            4 => {
                const n: usize = @intCast(try r.uleb());
                for (0..n) |_| {
                    const et = try parseValType(&r);
                    const lim = try parseLimits(&r);
                    try tables.append(alloc, .{ .elem = et, .limits = lim });
                }
            },
            5 => {
                const n: usize = @intCast(try r.uleb());
                for (0..n) |_| try memories.append(alloc, try parseLimits(&r));
            },
            6 => {
                const n: usize = @intCast(try r.uleb());
                for (0..n) |_| {
                    const gt = try parseValType(&r);
                    const mut = try r.byte();
                    const seq = try parseSeq(alloc, &r, types.items);
                    if (seq.terminator != .end) return error.InvalidWasm;
                    try globals.append(alloc, .{ .ty = gt, .mutable = mut != 0, .init = seq.instrs });
                }
            },
            7 => {
                const n: usize = @intCast(try r.uleb());
                for (0..n) |_| {
                    const nm = try r.name();
                    const kind_byte = try r.byte();
                    const kind: ImportKind = switch (kind_byte) {
                        0 => .func,
                        1 => .table,
                        2 => .memory,
                        3 => .global,
                        else => return error.InvalidWasm,
                    };
                    const idx: u32 = @intCast(try r.uleb());
                    try exports.append(alloc, .{ .name = nm, .kind = kind, .index = idx });
                }
            },
            8 => {
                m.start = @intCast(try r.uleb());
            },
            9 => {
                const n: usize = @intCast(try r.uleb());
                for (0..n) |_| {
                    const flags: u32 = @intCast(try r.uleb());
                    var seg = ElemSegRaw{ .kind = flags };
                    switch (flags) {
                        0, 4 => {
                            seg.table_idx = 0;
                            seg.offset = (try parseSeq(alloc, &r, types.items)).instrs;
                        },
                        1, 3 => {
                            const ek = try r.byte();
                            if (ek != 0) return error.InvalidWasm;
                        },
                        2, 6 => {
                            seg.table_idx = @intCast(try r.uleb());
                            seg.offset = (try parseSeq(alloc, &r, types.items)).instrs;
                        },
                        5, 7 => {},
                        else => return error.InvalidWasm,
                    }
                    if (flags == 5 or flags == 6 or flags == 7) seg.elem_type = try parseValType(&r);
                    const cnt: usize = @intCast(try r.uleb());
                    var items = try alloc.alloc(ElemItem, cnt);
                    for (0..cnt) |ii| {
                        if (flags <= 3) {
                            items[ii] = .{ .func_idx = @intCast(try r.uleb()) };
                        } else {
                            const seq = try parseSeq(alloc, &r, types.items);
                            if (seq.terminator != .end) return error.InvalidWasm;
                            items[ii] = .{ .expr = seq.instrs };
                        }
                    }
                    seg.items = items;
                    try elems.append(alloc, seg);
                }
            },
            10 => {
                const n: usize = @intCast(try r.uleb());
                for (0..n) |_| {
                    const body_size: usize = @intCast(try r.uleb());
                    const body_end = r.pos + body_size;
                    if (body_end > r.data.len) return error.InvalidWasm;
                    const nlocals: usize = @intCast(try r.uleb());
                    var locals: std.ArrayList(ValType) = .empty;
                    defer locals.deinit(alloc);
                    for (0..nlocals) |_| {
                        const cnt: usize = @intCast(try r.uleb());
                        const vt = try parseValType(&r);
                        for (0..cnt) |_| try locals.append(alloc, vt);
                    }
                    const seq = try parseSeq(alloc, &r, types.items);
                    if (seq.terminator != .end) return error.InvalidWasm;
                    if (r.pos != body_end) return error.InvalidWasm;
                    try codes.append(alloc, .{ .locals = try locals.toOwnedSlice(alloc), .body = seq.instrs });
                }
            },
            11 => {
                const n: usize = @intCast(try r.uleb());
                for (0..n) |_| {
                    const flags: u32 = @intCast(try r.uleb());
                    var seg = DataSegRaw{};
                    switch (flags) {
                        0 => {
                            seg.mem_idx = 0;
                            seg.offset = (try parseSeq(alloc, &r, types.items)).instrs;
                        },
                        1 => {},
                        2 => {
                            seg.mem_idx = @intCast(try r.uleb());
                            seg.offset = (try parseSeq(alloc, &r, types.items)).instrs;
                        },
                        else => return error.InvalidWasm,
                    }
                    const len: usize = @intCast(try r.uleb());
                    seg.bytes = try r.bytes(len);
                    try datas.append(alloc, seg);
                }
            },
            12 => {
                _ = try r.uleb();
            },
            else => return error.InvalidWasm,
        }
        if (r.pos != sec_end) return error.InvalidWasm;
    }
    m.types = try types.toOwnedSlice(alloc);
    m.imports = try imports.toOwnedSlice(alloc);
    m.func_type_idxs = try func_type_idxs.toOwnedSlice(alloc);
    m.tables = try tables.toOwnedSlice(alloc);
    m.memories = try memories.toOwnedSlice(alloc);
    m.globals = try globals.toOwnedSlice(alloc);
    m.exports = try exports.toOwnedSlice(alloc);
    m.elems = try elems.toOwnedSlice(alloc);
    m.codes = try codes.toOwnedSlice(alloc);
    m.datas = try datas.toOwnedSlice(alloc);
    if (m.codes.len != m.func_type_idxs.len) return error.InvalidWasm;
    return m;
}


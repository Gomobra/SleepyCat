const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{ InvalidWasm, Trap, OutOfMemory };

pub const ValType = enum { i32, i64, f32, f64, funcref, externref, v128, ref, ref_null };

pub const FuncType = struct { params: []ValType, results: []ValType };
pub const FieldType = struct { ty: ValType, mutable: bool, packed_sz: usize = 0 };
pub const TypeDef = struct {
    kind: Kind,
    supers: []u32 = &.{},
    final: bool = true,
    pub const Kind = union(enum) { func: FuncType, struct_: []FieldType, array: FieldType };
};
pub const HeapObj = struct { type_idx: u32, is_array: bool, fields: []WVal, marked: bool = false };
pub const JitCtx = struct {
    locals: [*]i64,
    stack: [*]i64,
    mem_data: [*]u8,
    mem_len: u64,
    sp: u64,
    call_args: [*]i64,
    call_results: [*]i64,
    call_fn: *const fn (*JitCtx, *Instance, u32) callconv(.c) i64,
    inst: *Instance,
    expect_type: u32,
    alloc: std.mem.Allocator,
};
pub const JitFn = *const fn (*JitCtx) callconv(.c) i64;
fn jitSupported() bool {
    return (builtin.cpu.arch == .x86_64 and (builtin.os.tag == .windows or builtin.os.tag == .linux)) or (builtin.cpu.arch == .aarch64 and builtin.os.tag == .linux);
}

pub const WVal = struct {
    kind: ValType = .i32,
    i: i64 = 0,
    f: f64 = 0,
    v: [16]u8 = @splat(0),
    func_inst: ?*Instance = null,
    func_idx: u32 = 0,
    is_null_ref: bool = true,
    heap: ?*HeapObj = null,

    pub fn i32v(v: i32) WVal {
        return .{ .kind = .i32, .i = v };
    }
    pub fn i64v(v: i64) WVal {
        return .{ .kind = .i64, .i = v };
    }
    pub fn f32v(v: f32) WVal {
        return .{ .kind = .f32, .f = v };
    }
    pub fn f64v(v: f64) WVal {
        return .{ .kind = .f64, .f = v };
    }
    pub fn nullRef() WVal {
        return .{ .kind = .funcref, .is_null_ref = true };
    }
    pub fn funcrefVal(inst: *Instance, idx: u32) WVal {
        return .{ .kind = .funcref, .func_inst = inst, .func_idx = idx, .is_null_ref = false };
    }
    pub fn v128v(bytes: [16]u8) WVal {
        return .{ .kind = .v128, .v = bytes, .i = @bitCast(std.mem.readInt(u64, bytes[0..8], .little)) };
    }
    pub fn v128FromU128(x: u128) WVal {
        var b: [16]u8 = undefined;
        std.mem.writeInt(u128, &b, x, .little);
        return v128v(b);
    }
    pub fn toU128(self: WVal) u128 {
        return std.mem.readInt(u128, &self.v, .little);
    }
    pub fn toI32(self: WVal) i32 {
        return @truncate(self.i);
    }
    pub fn toU32(self: WVal) u32 {
        return @bitCast(self.toI32());
    }
    pub fn toI64(self: WVal) i64 {
        return self.i;
    }
    pub fn toU64(self: WVal) u64 {
        return @bitCast(self.i);
    }
    pub fn toF32(self: WVal) f32 {
        return @floatCast(self.f);
    }
    pub fn zero(kind: ValType) WVal {
        return switch (kind) {
            .i32, .i64 => .{ .kind = kind },
            .f32, .f64 => .{ .kind = kind },
            .funcref, .externref, .ref, .ref_null => .{ .kind = kind, .is_null_ref = true },
            .v128 => .{ .kind = .v128 },
        };
    }
};

pub const Limits = struct { min: u32, max: ?u32, shared: bool = false };

pub const Memory = struct {
    data: []u8,
    max_pages: ?u32,
    shared: bool = false,
    waiters: std.atomic.Value(u32) = .init(0),
    pub fn pages(self: *Memory) u32 {
        return @intCast(self.data.len / 65536);
    }
    pub fn grow(self: *Memory, alloc: std.mem.Allocator, delta: u32) i32 {
        const old = self.pages();
        const new_pages = old + delta;
        if (self.max_pages) |mp| {
            if (new_pages > mp) return -1;
        }
        if (new_pages > 65536) return -1;
        const new_len = @as(usize, new_pages) * 65536;
        if (new_len == self.data.len) return @intCast(old);
        const nd = alloc.alloc(u8, new_len) catch return -1;
        @memset(nd, 0);
        @memcpy(nd[0..self.data.len], self.data);
        alloc.free(self.data);
        self.data = nd;
        return @intCast(old);
    }
};

pub const Table = struct {
    elems: std.ArrayList(WVal),
    elem_type: ValType,
    max: ?u32,
};

pub const GlobalCell = struct {
    val: WVal,
    mutable: bool,
};

/// HostCall(ctx, args, out) -> number of results written into out.
pub const HostCall = *const fn (*anyopaque, []const WVal, []WVal) anyerror!usize;

pub const HostFunc = struct { ty: FuncType, ctx: *anyopaque, call: HostCall };
pub const WasmFunc = struct { ty: FuncType, locals: []ValType, body: []Instr, instance: *Instance };
pub const FuncInst = union(enum) { wasm: WasmFunc, host: HostFunc };

pub const ImportValues = struct {
    funcs: []const FuncInst = &.{},
    memories: []*Memory = &.{},
    globals: []*GlobalCell = &.{},
    tables: []*Table = &.{},
};

pub const Instance = struct {
    alloc: std.mem.Allocator,
    module: *Module,
    funcs: []FuncInst,
    memories: []*Memory,
    globals: []*GlobalCell,
    tables: []*Table,
    datas: []DataSeg,
    elems: []ElemSeg,
    call_depth: u32 = 0,
    trap_msg: []const u8 = "",
    jit_fns: []?JitFn = &.{},
    jit_tried: []bool = &.{},
    jit_counts: []u32 = &.{},
    jit_stack: []u32 = &.{},
    jit_callbuf: []u32 = &.{},
    trap_code: u32 = 0,
    jit_depth: u32 = 0,
    jit_enabled: bool = true,
    heap_objs: std.ArrayList(*HeapObj) = .empty,
    frames: std.ArrayList(*Frame) = .empty,
    extra_roots: std.ArrayList(*HeapObj) = .empty,
    frames_tracked: bool = true,
};

pub const DataSeg = struct { bytes: []const u8, dropped: bool = false };
pub const ElemSeg = struct { items: []WVal, dropped: bool = false };

const ImportKind = enum { func, table, memory, global };
const TableType = struct { elem: ValType, limits: Limits };
const GlobalType = struct { ty: ValType, mutable: bool };
const Import = struct {
    module: []const u8,
    name: []const u8,
    kind: ImportKind,
    type_idx: u32 = 0,
    table_type: TableType = .{ .elem = .funcref, .limits = .{ .min = 0, .max = null } },
    limits: Limits = .{ .min = 0, .max = null },
    global_type: GlobalType = .{ .ty = .i32, .mutable = false },
};
const Export = struct { name: []const u8, kind: ImportKind, index: u32 };
const GlobalDef = struct { ty: ValType, mutable: bool, init: []Instr };
const ElemItem = union(enum) { func_idx: u32, expr: []Instr };
const ElemSegRaw = struct {
    kind: u32,
    table_idx: u32 = 0,
    offset: ?[]Instr = null,
    items: []ElemItem = &.{},
    elem_type: ValType = .funcref,
};
const DataSegRaw = struct {
    mem_idx: u32 = 0,
    offset: ?[]Instr = null,
    bytes: []const u8 = &.{},
};
const CodeFunc = struct { locals: []ValType, body: []Instr };

pub const Module = struct {
    alloc: std.mem.Allocator,
    types: []TypeDef,
    imports: []Import,
    func_type_idxs: []u32,
    tables: []TableType,
    memories: []Limits,
    globals: []GlobalDef,
    exports: []Export,
    start: ?u32,
    elems: []ElemSegRaw,
    codes: []CodeFunc,
    datas: []DataSegRaw,
    import_counts: struct { funcs: usize = 0, tables: usize = 0, memories: usize = 0, globals: usize = 0 },
};

const MemArg = struct { align_: u32, offset: u64, mem_idx: u32 = 0 };
const MemLane = struct { memarg: MemArg, lane: u32 };
const BrCastImm = struct { flags: u8, label: u32, ht1: i32, ht2: i32 };
const CallIndirect = struct { type_idx: u32, table_idx: u32 };
const Imm = union(enum) {
    none,
    u32v: u32,
    i32v: i32,
    i64v: i64,
    f32v: f32,
    f64v: f64,
    memarg: MemArg,
    mem_lane: MemLane,
    br_cast: BrCastImm,
    bytes16: [16]u8,
    call_indirect: CallIndirect,
    pair: [2]u32,
    br_table: []u32,
    block: BlockSig,
    heap_type: i32,
};
const BlockSig = struct { params: usize = 0, results: usize = 0, params_t: []const ValType = &.{}, results_t: []const ValType = &.{} };
const BT_I32 = [_]ValType{.i32};
const BT_I64 = [_]ValType{.i64};
const BT_F32 = [_]ValType{.f32};
const BT_F64 = [_]ValType{.f64};
const BT_V128 = [_]ValType{.v128};
const BT_REF = [_]ValType{.ref_null};
const TT_2I32 = [_]ValType{ .i32, .i32 };
const TT_2I64 = [_]ValType{ .i64, .i64 };
const TT_2F32 = [_]ValType{ .f32, .f32 };
const TT_2F64 = [_]ValType{ .f64, .f64 };
const TT_I32I64 = [_]ValType{ .i32, .i64 };
const TT_I32F32 = [_]ValType{ .i32, .f32 };
const TT_I32F64 = [_]ValType{ .i32, .f64 };
pub const Instr = struct {
    op: u16,
    imm: Imm = .none,
    body: []Instr = &.{},
    else_body: []Instr = &.{},
};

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

fn trap(inst: *Instance, msg: []const u8) Error {
    inst.trap_msg = msg;
    return error.Trap;
}
const TailCall = struct { inst: *Instance, func_idx: u32, args: []WVal };
const Flow = union(enum) { normal, br: u32, return_, tail_call: TailCall };
const BlockCtx = struct { entry_len: usize, params: usize, results: usize, is_loop: bool };
const Frame = struct {
    inst: *Instance,
    locals: []WVal,
    stack: std.ArrayList(WVal),
    blocks: std.ArrayList(BlockCtx),
    result_arity: usize,
    br_pending: ?u32 = null,
};

fn push(f: *Frame, v: WVal) Error!void {
    try f.stack.append(f.inst.alloc, v);
}
fn pop(f: *Frame) Error!WVal {
    if (f.stack.items.len == 0) return trap(f.inst, "stack underflow");
    return f.stack.orderedRemove(f.stack.items.len - 1);
}
fn popI32(f: *Frame) Error!i32 {
    return (try pop(f)).toI32();
}
fn popU32(f: *Frame) Error!u32 {
    return (try pop(f)).toU32();
}
fn popI64(f: *Frame) Error!i64 {
    return (try pop(f)).toI64();
}
fn popF64(f: *Frame) Error!f64 {
    return (try pop(f)).f;
}
fn popF32(f: *Frame) Error!f32 {
    return @floatCast((try pop(f)).f);
}
fn truncateKeep(f: *Frame, keep: usize, base: usize) Error!void {
    if (keep > f.stack.items.len or base > f.stack.items.len) return trap(f.inst, "stack underflow");
    const top = f.stack.items[f.stack.items.len - keep ..];
    var preserved: [16]WVal = undefined;
    if (keep > 16) return trap(f.inst, "too many values");
    @memcpy(preserved[0..keep], top);
    f.stack.items.len = base;
    if (keep > 0) {
        for (preserved[0..keep]) |v| try push(f, v);
    }
}
fn doBr(f: *Frame, depth: u32) Flow {
    const idx = f.blocks.items.len - 1 - depth;
    const target = f.blocks.items[idx];
    const arity = if (target.is_loop) target.params else target.results;
    _ = truncateKeep(f, arity, target.entry_len) catch {};
    return .{ .br = depth };
}
fn execSeq(f: *Frame, seq: []const Instr) Error!Flow {
    for (seq) |instr| {
        const flow = try execInstr(f, instr);
        if (flow != .normal) return flow;
    }
    return .normal;
}
fn execBlock(f: *Frame, instr: Instr, is_loop: bool, else_body: []const Instr) Error!Flow {
    const sig = instr.imm.block;
    const entry_len = f.stack.items.len - sig.params;
    try f.blocks.append(f.inst.alloc, .{ .entry_len = entry_len, .params = sig.params, .results = sig.results, .is_loop = is_loop });
    defer _ = f.blocks.pop();
    while (true) {
        const flow = try execSeq(f, instr.body);
        switch (flow) {
            .normal => {
                try truncateKeep(f, sig.results, entry_len);
                return .normal;
            },
            .br => |d| {
                if (d == 0) {
                    if (is_loop) continue;
                    return .normal;
                }
                return .{ .br = d - 1 };
            },
            .return_ => return .return_,
            .tail_call => |tc| return .{ .tail_call = tc },
        }
    }
    _ = else_body;
}
fn execIf(f: *Frame, instr: Instr) Error!Flow {
    const cond = try popI32(f);
    const sig = instr.imm.block;
    const entry_len = f.stack.items.len - sig.params;
    try f.blocks.append(f.inst.alloc, .{ .entry_len = entry_len, .params = sig.params, .results = sig.results, .is_loop = false });
    defer _ = f.blocks.pop();
    const flow = try execSeq(f, if (cond != 0) instr.body else instr.else_body);
    switch (flow) {
        .normal => {
            try truncateKeep(f, sig.results, entry_len);
            return .normal;
        },
        .br => |d| {
            if (d == 0) return .normal;
            return .{ .br = d - 1 };
        },
        .return_ => return .return_,
        .tail_call => |tc| return .{ .tail_call = tc },
    }
}
fn memAt(f: *Frame, idx: u32) Error!*Memory {
    if (idx >= f.inst.memories.len) return trap(f.inst, "unknown memory");
    return f.inst.memories[idx];
}
fn loadBytes(f: *Frame, memarg: MemArg, addr: u64, size: usize) Error![]u8 {
    const mem = try memAt(f, memarg.mem_idx);
    const end = addr + @as(u64, @intCast(memarg.offset)) + size;
    if (end > mem.data.len or end < addr) return trap(f.inst, "out of bounds memory access");
    return mem.data[@intCast(addr + memarg.offset) .. @intCast(end)];
}
fn refTarget(f: *Frame, inst: *Instance, type_idx: u32) Error!struct { target_inst: *Instance, func_idx: u32, nargs: usize } {
    if (type_idx >= inst.module.types.len) return trap(inst, "unknown type");
    const td = inst.module.types[type_idx];
    if (td.kind != .func) return trap(inst, "unknown type");
    const expected = td.kind.func;
    const rv = try pop(f);
    if (rv.is_null_ref or rv.func_inst == null) return trap(inst, "null function reference");
    const target_inst = rv.func_inst.?;
    if (rv.func_idx >= target_inst.funcs.len) return trap(inst, "undefined element");
    const actual = funcTypeOf(target_inst, rv.func_idx) catch return trap(inst, "undefined element");
    if (!funcTypeEql(expected, actual)) return trap(inst, "call_ref type mismatch");
    return .{ .target_inst = target_inst, .func_idx = rv.func_idx, .nargs = expected.params.len };
}
fn execInstr(f: *Frame, instr: Instr) Error!Flow {
    const inst = f.inst;
    switch (instr.op) {
        0x00 => return trap(inst, "unreachable"),
        0x01 => return .normal,
        0x02 => return execBlock(f, instr, false, &.{}),
        0x03 => return execBlock(f, instr, true, &.{}),
        0x04 => return execIf(f, instr),
        0x0C => {
            if (instr.imm.u32v >= f.blocks.items.len) return trap(inst, "invalid branch depth");
            return doBr(f, instr.imm.u32v);
        },
        0x0D => {
            if (instr.imm.u32v >= f.blocks.items.len) return trap(inst, "invalid branch depth");
            if (try popI32(f) != 0) return doBr(f, instr.imm.u32v);
            return .normal;
        },
        0x0E => {
            const labels = instr.imm.br_table;
            const i = try popU32(f);
            const depth = if (i < labels.len - 1) labels[i] else labels[labels.len - 1];
            return doBr(f, depth);
        },
        0x0F => {
            try truncateKeep(f, f.result_arity, 0);
            return .return_;
        },
        0x10 => {
            const idx = instr.imm.u32v;
            const ty = funcTypeOf(inst, idx) catch return trap(inst, "unknown function");
            const args = try popArgs(f, ty.params.len);
            const results = try callFunc(inst.alloc, inst, idx, args);
            for (results) |r| try push(f, r);
            return .normal;
        },
        0x11 => {
            const ci = instr.imm.call_indirect;
            const tidx = try popU32(f);
            if (ci.table_idx >= inst.tables.len) return trap(inst, "unknown table");
            const table = inst.tables[ci.table_idx];
            if (tidx >= table.elems.items.len) return trap(inst, "undefined element");
            const elem = table.elems.items[tidx];
            if (elem.is_null_ref or elem.func_inst == null) return trap(inst, "uninitialized element");
            const target_inst = elem.func_inst.?;
            if (elem.func_idx >= target_inst.funcs.len) return trap(inst, "undefined element");
            if (ci.type_idx >= inst.module.types.len) return trap(inst, "unknown type");
            const td = inst.module.types[ci.type_idx];
            if (td.kind != .func) return trap(inst, "unknown type");
            const expected = td.kind.func;
            const actual = funcTypeOf(target_inst, elem.func_idx) catch return trap(inst, "undefined element");
            if (!funcTypeEql(expected, actual)) return trap(inst, "call_indirect type mismatch");
            const args = try popArgs(f, expected.params.len);
            const results = try callFunc(inst.alloc, target_inst, elem.func_idx, args);
            for (results) |r| try push(f, r);
            return .normal;
        },
        0x12 => {
            const idx = instr.imm.u32v;
            const ty = funcTypeOf(inst, idx) catch return trap(inst, "unknown function");
            const targs = try popArgs(f, ty.params.len);
            return .{ .tail_call = .{ .inst = inst, .func_idx = idx, .args = targs } };
        },
        0x13 => {
            const ci = instr.imm.call_indirect;
            const tidx = try popU32(f);
            if (ci.table_idx >= inst.tables.len) return trap(inst, "unknown table");
            const table = inst.tables[ci.table_idx];
            if (tidx >= table.elems.items.len) return trap(inst, "undefined element");
            const elem = table.elems.items[tidx];
            if (elem.is_null_ref or elem.func_inst == null) return trap(inst, "uninitialized element");
            const target_inst = elem.func_inst.?;
            if (elem.func_idx >= target_inst.funcs.len) return trap(inst, "undefined element");
            if (ci.type_idx >= inst.module.types.len) return trap(inst, "unknown type");
            const td = inst.module.types[ci.type_idx];
            if (td.kind != .func) return trap(inst, "unknown type");
            const expected = td.kind.func;
            const actual = funcTypeOf(target_inst, elem.func_idx) catch return trap(inst, "undefined element");
            if (!funcTypeEql(expected, actual)) return trap(inst, "call_indirect type mismatch");
            const targs = try popArgs(f, expected.params.len);
            return .{ .tail_call = .{ .inst = target_inst, .func_idx = elem.func_idx, .args = targs } };
        },
        0x14 => {
            const rt = try refTarget(f, inst, instr.imm.u32v);
            const rargs = try popArgs(f, rt.nargs);
            const results = try callFunc(inst.alloc, rt.target_inst, rt.func_idx, rargs);
            for (results) |r| try push(f, r);
            return .normal;
        },
        0x15 => {
            const rt = try refTarget(f, inst, instr.imm.u32v);
            const rargs = try popArgs(f, rt.nargs);
            return .{ .tail_call = .{ .inst = rt.target_inst, .func_idx = rt.func_idx, .args = rargs } };
        },
        0x1A => {
            _ = try pop(f);
            return .normal;
        },
        0x1B, 0x1C => {
            const c = try popI32(f);
            const b = try pop(f);
            const a = try pop(f);
            try push(f, if (c != 0) a else b);
            return .normal;
        },
        0x20 => {
            const i = instr.imm.u32v;
            try push(f, if (i < f.locals.len) f.locals[i] else WVal.zero(.i32));
            return .normal;
        },
        0x21 => {
            const v = try pop(f);
            if (instr.imm.u32v < f.locals.len) f.locals[instr.imm.u32v] = v;
            return .normal;
        },
        0x22 => {
            const v = try pop(f);
            if (instr.imm.u32v < f.locals.len) f.locals[instr.imm.u32v] = v;
            try push(f, v);
            return .normal;
        },
        0x23 => {
            const i = instr.imm.u32v;
            if (i >= inst.globals.len) return trap(inst, "unknown global");
            try push(f, inst.globals[i].val);
            return .normal;
        },
        0x24 => {
            const i = instr.imm.u32v;
            if (i >= inst.globals.len) return trap(inst, "unknown global");
            inst.globals[i].val = try pop(f);
            return .normal;
        },
        0x25 => {
            const t = try tableAt(inst, instr.imm.u32v) orelse return trap(inst, "unknown table");
            const i = try popU32(f);
            if (i >= t.elems.items.len) return trap(inst, "undefined element");
            try push(f, t.elems.items[i]);
            return .normal;
        },
        0x26 => {
            const t = try tableAt(inst, instr.imm.u32v) orelse return trap(inst, "unknown table");
            const v = try pop(f);
            const i = try popU32(f);
            if (i >= t.elems.items.len) return trap(inst, "undefined element");
            t.elems.items[i] = v;
            return .normal;
        },
        0x28...0x35 => {
            const addr = try popAddr(f);
            const bs = try loadBytes(f, instr.imm.memarg, addr, loadSize(instr.op));
            const v = readLoad(instr.op, bs);
            try push(f, v);
            return .normal;
        },
        0x36...0x3E => {
            const val = try pop(f);
            const addr = try popAddr(f);
            try storeBytes(f, instr.imm.memarg, addr, instr.op, val);
            return .normal;
        },
        0x3F => {
            const mem = try memAt(f, instr.imm.u32v);
            try push(f, WVal.i32v(@intCast(mem.pages())));
            return .normal;
        },
        0x40 => {
            const mem = try memAt(f, instr.imm.u32v);
            const delta = try popU32(f);
            const old = mem.grow(inst.alloc, delta);
            try push(f, WVal.i32v(old));
            return .normal;
        },
        0x41 => {
            try push(f, WVal.i32v(instr.imm.i32v));
            return .normal;
        },
        0x42 => {
            try push(f, WVal.i64v(instr.imm.i64v));
            return .normal;
        },
        0x43 => {
            try push(f, WVal.f32v(instr.imm.f32v));
            return .normal;
        },
        0x44 => {
            try push(f, WVal.f64v(instr.imm.f64v));
            return .normal;
        },
        0x45...0x66 => {
            try execCompare(f, instr.op);
            return .normal;
        },
        0x67...0xC4 => {
            try execNumeric(f, instr.op);
            return .normal;
        },
        0xD0 => {
            try push(f, WVal.nullRef());
            return .normal;
        },
        0xD1 => {
            const v = try pop(f);
            try push(f, WVal.i32v(if (v.is_null_ref) 1 else 0));
            return .normal;
        },
        0xD2 => {
            try push(f, WVal.funcrefVal(inst, instr.imm.u32v));
            return .normal;
        },
        0xD3 => {
            const b = try pop(f);
            const a = try pop(f);
            const eq = refEq(a, b);
            try push(f, WVal.i32v(if (eq) 1 else 0));
            return .normal;
        },
        0xD4 => {
            const a = try pop(f);
            if (a.is_null_ref) return trap(inst, "null reference");
            try push(f, a);
            return .normal;
        },
        0xD5 => {
            if (instr.imm.u32v >= f.blocks.items.len) return trap(inst, "invalid branch depth");
            const a = try pop(f);
            if (a.is_null_ref) return doBr(f, instr.imm.u32v);
            try push(f, a);
            return .normal;
        },
        0xD6 => {
            if (instr.imm.u32v >= f.blocks.items.len) return trap(inst, "invalid branch depth");
            const a = try pop(f);
            if (!a.is_null_ref) {
                try push(f, a);
                return doBr(f, instr.imm.u32v);
            }
            return .normal;
        },
        0x100...0x107 => {
            try execSaturatingTrunc(f, instr.op - 0x100);
            return .normal;
        },
        0x108 => {
            const d = instr.imm.u32v;
            if (d >= inst.datas.len) return trap(inst, "unknown data segment");
            const n = try popU32(f);
            const s = try popU32(f);
            const dst = try popU32(f);
            const mem = inst.memories[0];
            const seg = inst.datas[d];
            if (seg.dropped or @as(u64, dst) + n > mem.data.len or @as(u64, s) + n > seg.bytes.len) return trap(inst, "out of bounds memory access");
            @memcpy(mem.data[dst .. dst + n], seg.bytes[s .. s + n]);
            return .normal;
        },
        0x109 => {
            const d = instr.imm.u32v;
            if (d >= inst.datas.len) return trap(inst, "unknown data segment");
            inst.datas[d].dropped = true;
            return .normal;
        },
        0x10A => {
            const src_mem = inst.memories[0];
            const n = try popU32(f);
            const s = try popU32(f);
            const dst = try popU32(f);
            if (@as(u64, dst) + n > src_mem.data.len or @as(u64, s) + n > src_mem.data.len) return trap(inst, "out of bounds memory access");
            std.mem.copyForwards(u8, src_mem.data[dst .. dst + n], src_mem.data[s .. s + n]);
            return .normal;
        },
        0x10B => {
            const mem = try memAt(f, instr.imm.u32v);
            const n = try popU32(f);
            const v = try popU32(f);
            const dst = try popU32(f);
            if (@as(u64, dst) + n > mem.data.len) return trap(inst, "out of bounds memory access");
            @memset(mem.data[dst .. dst + n], @intCast(v & 0xFF));
            return .normal;
        },
        0x10C => {
            const eidx = instr.imm.pair[0];
            const tidx = instr.imm.pair[1];
            const t = try tableAt(inst, tidx) orelse return trap(inst, "unknown table");
            if (eidx >= inst.elems.len) return trap(inst, "unknown elem segment");
            const n = try popU32(f);
            const s = try popU32(f);
            const dst = try popU32(f);
            const seg = inst.elems[eidx];
            if (seg.dropped or @as(u64, dst) + n > t.elems.items.len or @as(u64, s) + n > seg.items.len) return trap(inst, "undefined element");
            for (0..n) |i| t.elems.items[dst + i] = seg.items[s + i];
            return .normal;
        },
        0x10D => {
            const eidx = instr.imm.u32v;
            if (eidx >= inst.elems.len) return trap(inst, "unknown elem segment");
            inst.elems[eidx].dropped = true;
            for (inst.elems[eidx].items) |*it| it.* = WVal.nullRef();
            return .normal;
        },
        0x10E => {
            const dst_t = try tableAt(inst, instr.imm.u32v) orelse return trap(inst, "unknown table");
            const n = try popU32(f);
            const s = try popU32(f);
            const dst = try popU32(f);
            if (@as(u64, dst) + n > dst_t.elems.items.len or @as(u64, s) + n > dst_t.elems.items.len) return trap(inst, "undefined element");
            const tmp = try inst.alloc.alloc(WVal, n);
            defer inst.alloc.free(tmp);
            @memcpy(tmp, dst_t.elems.items[s .. s + n]);
            @memcpy(dst_t.elems.items[dst .. dst + n], tmp);
            return .normal;
        },
        0x10F => {
            const t = try tableAt(inst, instr.imm.u32v) orelse return trap(inst, "unknown table");
            const delta = try popU32(f);
            const initv = try pop(f);
            const old: u32 = @intCast(t.elems.items.len);
            if (t.max) |mx| {
                if (old + delta > mx) {
                    try push(f, WVal.i32v(-1));
                    return .normal;
                }
            }
            var i: u32 = 0;
            while (i < delta) : (i += 1) t.elems.append(inst.alloc, initv) catch return trap(inst, "OOM");
            try push(f, WVal.i32v(@intCast(old)));
            return .normal;
        },
        0x110 => {
            const t = try tableAt(inst, instr.imm.u32v) orelse return trap(inst, "unknown table");
            try push(f, WVal.i32v(@intCast(t.elems.items.len)));
            return .normal;
        },
        0x111 => {
            const t = try tableAt(inst, instr.imm.u32v) orelse return trap(inst, "unknown table");
            const n = try popU32(f);
            const v = try pop(f);
            const dst = try popU32(f);
            if (@as(u64, dst) + n > t.elems.items.len) return trap(inst, "undefined element");
            for (0..n) |i| t.elems.items[dst + i] = v;
            return .normal;
        },
        0x200...0x2FF => {
            try execSimd(f, instr);
            return .normal;
        },
        0x300...0x3FF => {
            try execAtomic(f, instr);
            return .normal;
        },
        0x400...0x4FF => {
            try execGc(f, instr);
            if (f.br_pending) |d| {
                f.br_pending = null;
                return doBr(f, d);
            }
            return .normal;
        },
        else => return trap(inst, "unsupported opcode"),
    }
}
fn tableAt(inst: *Instance, idx: u32) Error!?*Table {
    if (idx >= inst.tables.len) return null;
    return inst.tables[idx];
}
fn popAddr(f: *Frame) Error!u64 {
    const v = try pop(f);
    return @as(u64, v.toU32());
}
fn popArgs(f: *Frame, n: usize) Error![]WVal {
    if (f.stack.items.len < n) return trap(f.inst, "stack underflow");
    const args = try f.inst.alloc.alloc(WVal, n);
    const base = f.stack.items.len - n;
    @memcpy(args, f.stack.items[base..]);
    f.stack.items.len = base;
    return args;
}
fn funcTypeOf(inst: *Instance, idx: u32) Error!FuncType {
    if (idx >= inst.funcs.len) return error.Trap;
    return switch (inst.funcs[idx]) {
        .wasm => |w| w.ty,
        .host => |h| h.ty,
    };
}
fn funcTypeEql(a: FuncType, b: FuncType) bool {
    if (a.params.len != b.params.len or a.results.len != b.results.len) return false;
    for (a.params, b.params) |x, y| {
        if (x != y) return false;
    }
    for (a.results, b.results) |x, y| {
        if (x != y) return false;
    }
    return true;
}
fn loadSize(op: u16) usize {
    return switch (op) {
        0x28, 0x2A, 0x34, 0x35 => 4,
        0x29, 0x2B => 8,
        0x2C, 0x2D, 0x30, 0x31 => 1,
        0x2E, 0x2F, 0x32, 0x33 => 2,
        else => 0,
    };
}
fn readLoad(op: u16, bs: []const u8) WVal {
    return switch (op) {
        0x28 => WVal.i32v(@bitCast(std.mem.readInt(u32, bs[0..4], .little))),
        0x29 => WVal.i64v(@bitCast(std.mem.readInt(u64, bs[0..8], .little))),
        0x2A => WVal.f32v(@bitCast(std.mem.readInt(u32, bs[0..4], .little))),
        0x2B => WVal.f64v(@bitCast(std.mem.readInt(u64, bs[0..8], .little))),
        0x2C => WVal.i32v(@as(i32, @intCast(@as(i8, @bitCast(bs[0]))))),
        0x2D => WVal.i32v(bs[0]),
        0x2E => WVal.i32v(@as(i32, @intCast(@as(i16, @bitCast(std.mem.readInt(u16, bs[0..2], .little)))))),
        0x2F => WVal.i32v(std.mem.readInt(u16, bs[0..2], .little)),
        0x30 => WVal.i64v(@as(i64, @intCast(@as(i8, @bitCast(bs[0]))))),
        0x31 => WVal.i64v(bs[0]),
        0x32 => WVal.i64v(@as(i64, @intCast(@as(i16, @bitCast(std.mem.readInt(u16, bs[0..2], .little)))))),
        0x33 => WVal.i64v(std.mem.readInt(u16, bs[0..2], .little)),
        0x34 => WVal.i64v(@as(i64, @intCast(@as(i32, @bitCast(std.mem.readInt(u32, bs[0..4], .little)))))),
        0x35 => WVal.i64v(std.mem.readInt(u32, bs[0..4], .little)),
        else => unreachable,
    };
}
fn storeBytes(f: *Frame, memarg: MemArg, addr: u64, op: u16, val: WVal) Error!void {
    const size: usize = switch (op) {
        0x36, 0x38, 0x3E => 4,
        0x37, 0x39 => 8,
        0x3A, 0x3C => 1,
        0x3B, 0x3D => 2,
        else => unreachable,
    };
    const bs = try loadBytes(f, memarg, addr, size);
    switch (op) {
        0x36 => std.mem.writeInt(u32, bs[0..4], val.toU32(), .little),
        0x37 => std.mem.writeInt(u64, bs[0..8], val.toU64(), .little),
        0x38 => std.mem.writeInt(u32, bs[0..4], @bitCast(val.toF32()), .little),
        0x39 => std.mem.writeInt(u64, bs[0..8], @bitCast(val.f), .little),
        0x3A => bs[0] = @intCast(val.i & 0xFF),
        0x3B => std.mem.writeInt(u16, bs[0..2], @intCast(val.i & 0xFFFF), .little),
        0x3C => bs[0] = @intCast(val.i & 0xFF),
        0x3D => std.mem.writeInt(u16, bs[0..2], @intCast(val.i & 0xFFFF), .little),
        0x3E => std.mem.writeInt(u32, bs[0..4], @intCast(val.i & 0xFFFFFFFF), .little),
        else => unreachable,
    }
}
fn cmpResult(b: bool) WVal {
    return WVal.i32v(if (b) 1 else 0);
}
fn execCompare(f: *Frame, op: u16) Error!void {
    if (op == 0x45) {
        const a = try pop(f);
        try push(f, cmpResult(a.toI32() == 0));
        return;
    }
    if (op == 0x50) {
        const a = try pop(f);
        try push(f, cmpResult(a.toI64() == 0));
        return;
    }
    if (op <= 0x4F) {
        const b = try popI32(f);
        const a = try popI32(f);
        const r = switch (op) {
            0x46 => a == b,
            0x47 => a != b,
            0x48 => a < b,
            0x49 => @as(u32, @bitCast(a)) < @as(u32, @bitCast(b)),
            0x4A => a > b,
            0x4B => @as(u32, @bitCast(a)) > @as(u32, @bitCast(b)),
            0x4C => a <= b,
            0x4D => @as(u32, @bitCast(a)) <= @as(u32, @bitCast(b)),
            0x4E => a >= b,
            0x4F => @as(u32, @bitCast(a)) >= @as(u32, @bitCast(b)),
            else => unreachable,
        };
        try push(f, cmpResult(r));
        return;
    }
    if (op <= 0x5A) {
        const b = try popI64(f);
        const a = try popI64(f);
        const r = switch (op) {
            0x51 => a == b,
            0x52 => a != b,
            0x53 => a < b,
            0x54 => @as(u64, @bitCast(a)) < @as(u64, @bitCast(b)),
            0x55 => a > b,
            0x56 => @as(u64, @bitCast(a)) > @as(u64, @bitCast(b)),
            0x57 => a <= b,
            0x58 => @as(u64, @bitCast(a)) <= @as(u64, @bitCast(b)),
            0x59 => a >= b,
            0x5A => @as(u64, @bitCast(a)) >= @as(u64, @bitCast(b)),
            else => unreachable,
        };
        try push(f, cmpResult(r));
        return;
    }
    if (op <= 0x60) {
        const b = try popF32(f);
        const a = try popF32(f);
        const r = switch (op) {
            0x5B => a == b,
            0x5C => a != b,
            0x5D => a < b,
            0x5E => a > b,
            0x5F => a <= b,
            0x60 => a >= b,
            else => unreachable,
        };
        try push(f, cmpResult(r));
        return;
    }
    const b = try popF64(f);
    const a = try popF64(f);
    const r = switch (op) {
        0x61 => a == b,
        0x62 => a != b,
        0x63 => a < b,
        0x64 => a > b,
        0x65 => a <= b,
        0x66 => a >= b,
        else => unreachable,
    };
    try push(f, cmpResult(r));
}
fn nearest(x: f64) f64 {
    if (std.math.isNan(x) or std.math.isInf(x)) return x;
    const y = @floor(x);
    const diff = x - y;
    if (diff > 0.5) return y + 1;
    if (diff == 0.5) {
        const yi: i64 = @intFromFloat(y);
        if (@mod(yi, 2) != 0) return y + 1;
    }
    return y;
}
fn fmin(a: f64, b: f64) f64 {
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(f64);
    if (a == b) {
        if (a == 0) return if (std.math.signbit(a) or std.math.signbit(b)) -@as(f64, 0) else @as(f64, 0);
        return a;
    }
    return @min(a, b);
}
fn fmax(a: f64, b: f64) f64 {
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(f64);
    if (a == b) {
        if (a == 0) return if (std.math.signbit(a) and std.math.signbit(b)) -@as(f64, 0) else @as(f64, 0);
        return a;
    }
    return @max(a, b);
}
fn truncI32S(inst: *Instance, x: f64) Error!i32 {
    if (std.math.isNan(x)) return trap(inst, "invalid conversion to integer");
    const t = @trunc(x);
    if (t < -2147483648.0 or t >= 2147483648.0) return trap(inst, "integer overflow");
    return @intFromFloat(t);
}
fn truncU32(inst: *Instance, x: f64) Error!u32 {
    if (std.math.isNan(x)) return trap(inst, "invalid conversion to integer");
    const t = @trunc(x);
    if (t < 0 or t >= 4294967296.0) return trap(inst, "integer overflow");
    return @intFromFloat(t);
}
fn truncI64S(inst: *Instance, x: f64) Error!i64 {
    if (std.math.isNan(x)) return trap(inst, "invalid conversion to integer");
    const t = @trunc(x);
    if (t < -9223372036854775808.0 or t >= 9223372036854775808.0) return trap(inst, "integer overflow");
    return @intFromFloat(t);
}
fn truncU64(inst: *Instance, x: f64) Error!u64 {
    if (std.math.isNan(x)) return trap(inst, "invalid conversion to integer");
    const t = @trunc(x);
    if (t < 0 or t >= 18446744073709551616.0) return trap(inst, "integer overflow");
    return @intFromFloat(t);
}
fn execSaturatingTrunc(f: *Frame, sub: u16) Error!void {
    const src64 = sub == 2 or sub == 3 or sub == 6 or sub == 7;
    const x: f64 = if (src64) try popF64(f) else @floatCast(try popF32(f));
    if (std.math.isNan(x)) {
        try push(f, WVal.zero(if (sub >= 4) .i64 else .i32));
        return;
    }
    const t = @trunc(x);
    switch (sub & 3) {
        0 => {
            const clamped = std.math.clamp(t, -2147483648.0, 2147483647.0);
            try push(f, WVal.i32v(@intFromFloat(clamped)));
        },
        1 => {
            const clamped = std.math.clamp(t, 0, 4294967295.0);
            try push(f, WVal.i32v(@bitCast(@as(u32, @intFromFloat(clamped)))));
        },
        2 => {
            const clamped = std.math.clamp(t, -9223372036854775808.0, 9223372036854774784.0);
            try push(f, WVal.i64v(@intFromFloat(clamped)));
        },
        else => {
            if (t >= 18446744073709551616.0) {
                try push(f, WVal.i64v(-1));
            } else if (t <= 0) {
                try push(f, WVal.i64v(0));
            } else {
                try push(f, WVal.i64v(@bitCast(@as(u64, @intFromFloat(t)))));
            }
        },
    }
}
fn execNumeric(f: *Frame, op: u16) Error!void {
    const inst = f.inst;
    switch (op) {
        0x67 => {
            const a = try popU32(f);
            try push(f, WVal.i32v(@bitCast(@as(u32, if (a == 0) 32 else @clz(a)))));
        },
        0x68 => {
            const a = try popU32(f);
            try push(f, WVal.i32v(@bitCast(@as(u32, if (a == 0) 32 else @ctz(a)))));
        },
        0x69 => {
            const a = try popU32(f);
            try push(f, WVal.i32v(@bitCast(@as(u32, @popCount(a)))));
        },
        0x6A...0x78 => {
            const b = try popU32(f);
            const a = try popU32(f);
            const r: u32 = switch (op) {
                0x6A => a +% b,
                0x6B => a -% b,
                0x6C => a *% b,
                0x6D => blk: {
                    const as: i32 = @bitCast(a);
                    const bs: i32 = @bitCast(b);
                    if (bs == 0) return trap(inst, "integer divide by zero");
                    if (as == std.math.minInt(i32) and bs == -1) return trap(inst, "integer overflow");
                    break :blk @bitCast(@divTrunc(as, bs));
                },
                0x6E => blk: {
                    if (b == 0) return trap(inst, "integer divide by zero");
                    break :blk @divTrunc(a, b);
                },
                0x6F => blk: {
                    const as: i32 = @bitCast(a);
                    const bs: i32 = @bitCast(b);
                    if (bs == 0) return trap(inst, "integer divide by zero");
                    if (as == std.math.minInt(i32) and bs == -1) break :blk 0;
                    break :blk @bitCast(@rem(as, bs));
                },
                0x70 => blk: {
                    if (b == 0) return trap(inst, "integer divide by zero");
                    break :blk @rem(a, b);
                },
                0x71 => a & b,
                0x72 => a | b,
                0x73 => a ^ b,
                0x74 => a << @intCast(b & 31),
                0x75 => @bitCast(@as(i32, @bitCast(a)) >> @intCast(b & 31)),
                0x76 => a >> @intCast(b & 31),
                0x77 => std.math.rotl(u32, a, @as(u7, @intCast(b & 31))),
                0x78 => std.math.rotr(u32, a, @as(u7, @intCast(b & 31))),
                else => unreachable,
            };
            try push(f, WVal.i32v(@bitCast(r)));
        },
        0x79 => {
            const a = try popU64(f);
            try push(f, WVal.i64v(@bitCast(@as(u64, if (a == 0) 64 else @clz(a)))));
        },
        0x7A => {
            const a = try popU64(f);
            try push(f, WVal.i64v(@bitCast(@as(u64, if (a == 0) 64 else @ctz(a)))));
        },
        0x7B => {
            const a = try popU64(f);
            try push(f, WVal.i64v(@bitCast(@as(u64, @popCount(a)))));
        },
        0x7C...0x8A => {
            const b = try popU64(f);
            const a = try popU64(f);
            const r: u64 = switch (op) {
                0x7C => a +% b,
                0x7D => a -% b,
                0x7E => a *% b,
                0x7F => blk: {
                    const as: i64 = @bitCast(a);
                    const bs: i64 = @bitCast(b);
                    if (bs == 0) return trap(inst, "integer divide by zero");
                    if (as == std.math.minInt(i64) and bs == -1) return trap(inst, "integer overflow");
                    break :blk @bitCast(@divTrunc(as, bs));
                },
                0x80 => blk: {
                    if (b == 0) return trap(inst, "integer divide by zero");
                    break :blk @divTrunc(a, b);
                },
                0x81 => blk: {
                    const as: i64 = @bitCast(a);
                    const bs: i64 = @bitCast(b);
                    if (bs == 0) return trap(inst, "integer divide by zero");
                    if (as == std.math.minInt(i64) and bs == -1) break :blk 0;
                    break :blk @bitCast(@rem(as, bs));
                },
                0x82 => blk: {
                    if (b == 0) return trap(inst, "integer divide by zero");
                    break :blk @rem(a, b);
                },
                0x83 => a & b,
                0x84 => a | b,
                0x85 => a ^ b,
                0x86 => a << @intCast(b & 63),
                0x87 => @bitCast(@as(i64, @bitCast(a)) >> @intCast(b & 63)),
                0x88 => a >> @intCast(b & 63),
                0x89 => std.math.rotl(u64, a, @as(u7, @intCast(b & 63))),
                0x8A => std.math.rotr(u64, a, @as(u7, @intCast(b & 63))),
                else => unreachable,
            };
            try push(f, WVal.i64v(@bitCast(r)));
        },
        0x8B...0x98, 0x99...0xA6 => {
            const is64 = op >= 0x99;
            const sub: u16 = if (is64) op - 0x99 else op - 0x8B;
            if (sub <= 6) {
                var a: f64 = if (is64) try popF64(f) else try popF32(f);
                const r: f64 = switch (sub) {
                    0 => @abs(a),
                    1 => -a,
                    2 => @ceil(a),
                    3 => @floor(a),
                    4 => @trunc(a),
                    5 => nearest(a),
                    else => @sqrt(a),
                };
                _ = &a;
                if (is64) try push(f, WVal.f64v(r)) else try push(f, WVal.f32v(@floatCast(r)));
                return;
            }
            const b: f64 = if (is64) try popF64(f) else try popF32(f);
            const a: f64 = if (is64) try popF64(f) else try popF32(f);
            const r: f64 = switch (sub) {
                7 => a + b,
                8 => a - b,
                9 => a * b,
                10 => a / b,
                11 => fmin(a, b),
                12 => fmax(a, b),
                13 => std.math.copysign(a, b),
                else => unreachable,
            };
            if (is64) try push(f, WVal.f64v(r)) else try push(f, WVal.f32v(@floatCast(r)));
        },
        0xA7 => {
            const a = try popI64(f);
            try push(f, WVal.i32v(@truncate(a)));
        },
        0xA8 => try push(f, WVal.i32v(try truncI32S(inst, @floatCast(try popF32(f))))),
        0xA9 => try push(f, WVal.i32v(@bitCast(try truncU32(inst, @floatCast(try popF32(f)))))),
        0xAA => try push(f, WVal.i32v(try truncI32S(inst, try popF64(f)))),
        0xAB => try push(f, WVal.i32v(@bitCast(try truncU32(inst, try popF64(f))))),
        0xAC => {
            const a = try popI32(f);
            try push(f, WVal.i64v(a));
        },
        0xAD => {
            const a = try popU32(f);
            try push(f, WVal.i64v(a));
        },
        0xAE => try push(f, WVal.i64v(try truncI64S(inst, @floatCast(try popF32(f))))),
        0xAF => try push(f, WVal.i64v(@bitCast(try truncU64(inst, @floatCast(try popF32(f)))))),
        0xB0 => try push(f, WVal.i64v(try truncI64S(inst, try popF64(f)))),
        0xB1 => try push(f, WVal.i64v(@bitCast(try truncU64(inst, try popF64(f))))),
        0xB2 => try push(f, WVal.f32v(@floatFromInt(try popI32(f)))),
        0xB3 => try push(f, WVal.f32v(@floatFromInt(try popU32(f)))),
        0xB4 => try push(f, WVal.f32v(@floatFromInt(try popI64(f)))),
        0xB5 => try push(f, WVal.f32v(@floatFromInt(try popU64(f)))),
        0xB6 => try push(f, WVal.f32v(@floatCast(try popF64(f)))),
        0xB7 => try push(f, WVal.f64v(@floatFromInt(try popI32(f)))),
        0xB8 => try push(f, WVal.f64v(@floatFromInt(try popU32(f)))),
        0xB9 => try push(f, WVal.f64v(@floatFromInt(try popI64(f)))),
        0xBA => try push(f, WVal.f64v(@floatFromInt(try popU64(f)))),
        0xBB => try push(f, WVal.f64v(@floatCast(try popF32(f)))),
        0xBC => {
            const a = try popF32(f);
            try push(f, WVal.i32v(@bitCast(@as(u32, @bitCast(a)))));
        },
        0xBD => {
            const a = try popF64(f);
            try push(f, WVal.i64v(@bitCast(@as(u64, @bitCast(a)))));
        },
        0xBE => {
            const a = try popU32(f);
            try push(f, WVal.f32v(@bitCast(a)));
        },
        0xBF => {
            const a = try popU64(f);
            try push(f, WVal.f64v(@bitCast(a)));
        },
        0xC0 => {
            const a = try popI32(f);
            const low: u8 = @truncate(@as(u32, @bitCast(a)));
            try push(f, WVal.i32v(@as(i32, @as(i8, @bitCast(low)))));
        },
        0xC1 => {
            const a = try popI32(f);
            const low: u16 = @truncate(@as(u32, @bitCast(a)));
            try push(f, WVal.i32v(@as(i32, @as(i16, @bitCast(low)))));
        },
        0xC2 => {
            const a = try popI64(f);
            const low: u8 = @truncate(@as(u64, @bitCast(a)));
            try push(f, WVal.i64v(@as(i64, @as(i8, @bitCast(low)))));
        },
        0xC3 => {
            const a = try popI64(f);
            const low: u16 = @truncate(@as(u64, @bitCast(a)));
            try push(f, WVal.i64v(@as(i64, @as(i16, @bitCast(low)))));
        },
        0xC4 => {
            const a = try popI64(f);
            const low: u32 = @truncate(@as(u64, @bitCast(a)));
            try push(f, WVal.i64v(@as(i64, @as(i32, @bitCast(low)))));
        },
        else => return trap(inst, "unsupported opcode"),
    }
}
fn memReadU(bs: []const u8) u64 {
    var buf: [8]u8 = @splat(0);
    @memcpy(buf[0..bs.len], bs);
    return std.mem.readInt(u64, &buf, .little);
}
fn memWriteU(bs: []u8, v: u64) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, v, .little);
    @memcpy(bs, buf[0..bs.len]);
}
fn atomicBytes(f: *Frame, ma: MemArg, addr: u64, size: usize) Error![]u8 {
    if ((addr + ma.offset) % size != 0) return trap(f.inst, "unaligned atomic operation");
    return loadBytes(f, ma, addr, size);
}
fn nowMonoNs() i64 {
    if (comptime builtin.os.tag == .windows) return @intCast(std.time.nanoTimestamp());
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts) != 0) return 0;
    const sec = if (comptime @hasField(@TypeOf(ts), "tv_sec")) ts.tv_sec else ts.sec;
    const nsec = if (comptime @hasField(@TypeOf(ts), "tv_nsec")) ts.tv_nsec else ts.nsec;
    return @as(i64, sec) * 1_000_000_000 + @as(i64, nsec);
}
fn atomicLoadWord(p32: *u32, is64: bool) u64 {
    if (is64) {
        const p64: *u64 = @alignCast(@ptrCast(p32));
        return @atomicLoad(u64, p64, .seq_cst);
    }
    return @atomicLoad(u32, p32, .seq_cst);
}
extern "kernel32" fn WakeByAddressSingle(address: *const anyopaque) callconv(.winapi) void;
extern "kernel32" fn WakeByAddressAll(address: *const anyopaque) callconv(.winapi) void;
extern "kernel32" fn WaitOnAddress(address: *const anyopaque, compare_address: *const anyopaque, address_size: usize, dw_milliseconds: u32) callconv(.winapi) i32;
fn atomicNotifyAt(mem: *Memory, p32: *u32, count: i32) i32 {
    if (count == 0) return 0;
    if (builtin.os.tag == .linux) {
        const val: u32 = if (count < 0) std.math.maxInt(u32) else @intCast(count);
        const r = std.os.linux.futex(p32, .{ .cmd = .WAKE, .private = true }, val, .{ .timeout = null }, null, 0);
        const sr: isize = @bitCast(r);
        if (sr <= 0) return 0;
        return @intCast(@min(@as(u64, @intCast(sr)), @as(u64, std.math.maxInt(i32))));
    } else if (builtin.os.tag == .windows) {
        const n = mem.waiters.load(.seq_cst);
        if (count < 0) {
            WakeByAddressAll(p32);
            return @intCast(n);
        }
        var i: i32 = 0;
        while (i < count) : (i += 1) WakeByAddressSingle(p32);
        return @intCast(@min(@as(u32, @intCast(count)), n));
    }
    return 0;
}
fn atomicWait(f: *Frame, instr: Instr, addr: u64, expected: u64, timeout_ns: i64, is64: bool) Error!i32 {
    const ma = instr.imm.memarg;
    const mem = try memAt(f, ma.mem_idx);
    if (!mem.shared) return trap(f.inst, "atomic wait on unshared memory");
    const sz: usize = if (is64) 8 else 4;
    const bs = try atomicBytes(f, ma, addr, sz);
    const p32: *u32 = @alignCast(@ptrCast(bs.ptr));
    if (atomicLoadWord(p32, is64) != expected) return 2;
    if (timeout_ns == 0) return 1;
    const deadline: i64 = if (timeout_ns < 0) std.math.maxInt(i64) else nowMonoNs() +% timeout_ns;
    var exp32v: u32 = @truncate(expected);
    var exp64v: u64 = expected;
    _ = mem.waiters.fetchAdd(1, .seq_cst);
    defer _ = mem.waiters.fetchSub(1, .seq_cst);
    while (true) {
        const now = nowMonoNs();
        if (now >= deadline) return 1;
        const remaining: u64 = @intCast(deadline - now);
        if (builtin.os.tag == .linux) {
            const ts = std.os.linux.timespec{ .sec = @intCast(remaining / 1_000_000_000), .nsec = @intCast(remaining % 1_000_000_000) };
            const r = std.os.linux.futex(p32, .{ .cmd = .WAIT, .private = true }, exp32v, .{ .timeout = &ts }, null, 0);
            const sr: isize = @bitCast(r);
            if (sr == 0) return 0;
            const eno: isize = -sr;
            if (eno == @intFromEnum(std.posix.E.INTR)) continue;
            if (eno == @intFromEnum(std.posix.E.TIMEDOUT)) return 1;
            if (atomicLoadWord(p32, is64) != expected) return 0;
            continue;
        } else if (builtin.os.tag == .windows) {
            const ms: u32 = if (deadline == std.math.maxInt(i64)) 0xFFFFFFFF else @intCast(@min((remaining + 999_999) / 1_000_000, @as(u64, 0xFFFFFFFE)));
            const pcmp: *const anyopaque = if (is64) @ptrCast(&exp64v) else @ptrCast(&exp32v);
            if (WaitOnAddress(p32, pcmp, sz, ms) != 0) return 0;
            if (atomicLoadWord(p32, is64) != expected) return 0;
            continue;
        } else {
            std.Thread.sleep(@min(remaining, 1_000_000));
            if (atomicLoadWord(p32, is64) != expected) return 0;
        }
    }
}
fn execAtomic(f: *Frame, instr: Instr) Error!void {
    const inst = f.inst;
    const sub: u32 = instr.op - 0x300;
    switch (sub) {
        3 => return,
        0 => {
            const count = try popI32(f);
            const addr = try popAddr(f);
            const mem = try memAt(f, instr.imm.memarg.mem_idx);
            if (!mem.shared) return trap(inst, "atomic notify on unshared memory");
            const bs = try atomicBytes(f, instr.imm.memarg, addr, 4);
            const p32: *u32 = @alignCast(@ptrCast(bs.ptr));
            try push(f, WVal.i32v(atomicNotifyAt(mem, p32, count)));
        },
        1, 2 => {
            const timeout_ns = try popI64(f);
            const expected = try pop(f);
            const addr = try popAddr(f);
            const exp: u64 = if (sub == 1) expected.toU32() else expected.toU64();
            try push(f, WVal.i32v(try atomicWait(f, instr, addr, exp, timeout_ns, sub == 2)));
        },
        0x10...0x16 => {
            const sz: usize = switch (sub) {
                0x10 => 4,
                0x11 => 8,
                0x12 => 1,
                0x13 => 2,
                0x14 => 1,
                0x15 => 2,
                else => 4,
            };
            const addr = try popAddr(f);
            const bs = try atomicBytes(f, instr.imm.memarg, addr, sz);
            const v = memReadU(bs);
            if (sub == 0x10 or sub == 0x12 or sub == 0x13) {
                try push(f, WVal.i32v(@bitCast(@as(u32, @intCast(v)))));
            } else {
                try push(f, WVal.i64v(@bitCast(v)));
            }
        },
        0x17...0x1D => {
            const sz: usize = switch (sub) {
                0x17 => 4,
                0x18 => 8,
                0x19 => 1,
                0x1A => 2,
                0x1B => 1,
                0x1C => 2,
                else => 4,
            };
            const val = try pop(f);
            const addr = try popAddr(f);
            const bs = try atomicBytes(f, instr.imm.memarg, addr, sz);
            memWriteU(bs, val.toU64());
        },
        0x1E...0x4E => {
            const szs = [_]usize{ 4, 8, 1, 2, 1, 2, 4 };
            var group: u32 = 0;
            var idx: usize = 0;
            if (sub >= 0x48) {
                idx = @intCast(sub - 0x48);
            } else {
                group = (sub - 0x1E) / 7;
                idx = @intCast((sub - 0x1E) % 7);
            }
            const sz = szs[idx];
            const mask: u64 = if (sz == 8) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(sz * 8))) - 1;
            const is64 = idx == 1 or idx >= 4;
            if (sub >= 0x48) {
                const repl = try popU64(f) & mask;
                const exp = try popU64(f) & mask;
                const addr = try popAddr(f);
                const bs = try atomicBytes(f, instr.imm.memarg, addr, sz);
                const old = memReadU(bs);
                if (old == exp) memWriteU(bs, repl);
                if (is64) {
                    try push(f, WVal.i64v(@bitCast(old)));
                } else {
                    try push(f, WVal.i32v(@bitCast(@as(u32, @intCast(old)))));
                }
            } else {
                const operand = try popU64(f) & mask;
                const addr = try popAddr(f);
                const bs = try atomicBytes(f, instr.imm.memarg, addr, sz);
                const old = memReadU(bs);
                const nv: u64 = switch (group) {
                    0 => (old + operand) & mask,
                    1 => (old -% operand) & mask,
                    2 => old & operand,
                    3 => old | operand,
                    4 => old ^ operand,
                    else => operand,
                };
                memWriteU(bs, nv);
                if (is64) {
                    try push(f, WVal.i64v(@bitCast(old)));
                } else {
                    try push(f, WVal.i32v(@bitCast(@as(u32, @intCast(old)))));
                }
            }
        },
        else => return trap(inst, "unsupported atomic opcode"),
    }
}
fn structFieldsOf(inst: *Instance, type_idx: u32) Error![]FieldType {
    if (type_idx >= inst.module.types.len) return trap(inst, "unknown type");
    const td = inst.module.types[type_idx];
    if (td.kind != .struct_) return trap(inst, "type mismatch");
    return td.kind.struct_;
}
fn arrayElemOf(inst: *Instance, type_idx: u32) Error!FieldType {
    if (type_idx >= inst.module.types.len) return trap(inst, "unknown type");
    const td = inst.module.types[type_idx];
    if (td.kind != .array) return trap(inst, "type mismatch");
    return td.kind.array;
}
fn heapObjOf(f: *Frame, v: WVal) Error!*HeapObj {
    if (v.heap == null) return trap(f.inst, "null reference");
    return v.heap.?;
}
fn zeroFieldVal(ft: FieldType) WVal {
    if (ft.packed_sz > 0) return WVal.i32v(0);
    return WVal.zero(ft.ty);
}
fn maskFieldVal(ft: FieldType, v: WVal) WVal {
    if (ft.packed_sz == 0) return v;
    const m: u64 = if (ft.packed_sz == 1) 0xFF else 0xFFFF;
    return WVal.i64v(@intCast(v.toU64() & m));
}
fn readFieldVal(ft: FieldType, v: WVal, signed: bool) WVal {
    if (ft.packed_sz == 0) return v;
    if (ft.packed_sz == 1) {
        const b: u8 = @intCast(v.toU64() & 0xFF);
        if (signed) return WVal.i32v(@as(i32, @as(i8, @bitCast(b))));
        return WVal.i32v(b);
    }
    const b16: u16 = @intCast(v.toU64() & 0xFFFF);
    if (signed) return WVal.i32v(@as(i32, @as(i16, @bitCast(b16))));
    return WVal.i32v(b16);
}
fn isI31Val(v: WVal) bool {
    return v.kind == .ref and v.heap == null and v.func_inst == null and !v.is_null_ref;
}
fn refEq(a: WVal, b: WVal) bool {
    if (a.is_null_ref or b.is_null_ref) return a.is_null_ref and b.is_null_ref;
    if (a.heap != null or b.heap != null) return a.heap == b.heap;
    if (isI31Val(a) or isI31Val(b)) return isI31Val(a) and isI31Val(b) and a.i == b.i;
    if (a.func_inst != null or b.func_inst != null) return a.func_inst == b.func_inst and a.func_idx == b.func_idx;
    return a.kind == b.kind and a.i == b.i;
}
fn isSubtypeOf(inst: *Instance, sub: u32, sup: u32, depth: usize) bool {
    if (sub == sup) return true;
    if (depth > 64 or sub >= inst.module.types.len) return false;
    for (inst.module.types[sub].supers) |s| {
        if (isSubtypeOf(inst, s, sup, depth + 1)) return true;
    }
    return false;
}
fn matchHeapType(inst: *Instance, v: WVal, ht: i32) bool {
    if (ht >= 0) return v.heap != null and isSubtypeOf(inst, v.heap.?.type_idx, @as(u32, @intCast(ht)), 0);
    return switch (ht) {
        -16 => v.func_inst != null,
        -17 => v.kind == .externref and !v.is_null_ref,
        -18, -19 => v.heap != null or isI31Val(v),
        -20 => isI31Val(v),
        -21 => v.heap != null and !v.heap.?.is_array,
        -22 => v.heap != null and v.heap.?.is_array,
        else => v.is_null_ref,
    };
}
fn newHeapObj(inst: *Instance, type_idx: u32, is_array: bool, fields: []WVal) Error!*HeapObj {
    if (inst.heap_objs.items.len >= 4096 and inst.jit_depth == 0) collectGarbage(inst);
    const obj = try inst.alloc.create(HeapObj);
    obj.* = .{ .type_idx = type_idx, .is_array = is_array, .fields = fields };
    try inst.heap_objs.append(inst.alloc, obj);
    return obj;
}
pub fn rootHeapObj(inst: *Instance, obj: *HeapObj) void {
    inst.extra_roots.append(inst.alloc, obj) catch {};
}
pub fn collectGarbage(inst: *Instance) void {
    if (!inst.frames_tracked) return;
    var work: std.ArrayList(*HeapObj) = .empty;
    defer work.deinit(inst.alloc);
    const seedVal = struct {
        fn f(w: *std.ArrayList(*HeapObj), a: std.mem.Allocator, v: WVal) void {
            if (v.heap) |o| {
                if (!o.marked) {
                    o.marked = true;
                    w.append(a, o) catch {};
                }
            }
        }
    }.f;
    for (inst.extra_roots.items) |o| {
        if (!o.marked) {
            o.marked = true;
            work.append(inst.alloc, o) catch {};
        }
    }
    for (inst.frames.items) |fr| {
        for (fr.locals) |v| seedVal(&work, inst.alloc, v);
        for (fr.stack.items) |v| seedVal(&work, inst.alloc, v);
    }
    for (inst.globals) |g| seedVal(&work, inst.alloc, g.val);
    for (inst.tables) |t| {
        for (t.elems.items) |v| seedVal(&work, inst.alloc, v);
    }
    for (inst.elems) |s| {
        if (!s.dropped) {
            for (s.items) |v| seedVal(&work, inst.alloc, v);
        }
    }
    while (work.pop()) |o| {
        for (o.fields) |v| seedVal(&work, inst.alloc, v);
    }
    var i: usize = 0;
    while (i < inst.heap_objs.items.len) {
        const o = inst.heap_objs.items[i];
        if (!o.marked) {
            inst.alloc.free(o.fields);
            inst.alloc.destroy(o);
            _ = inst.heap_objs.swapRemove(i);
        } else {
            o.marked = false;
            i += 1;
        }
    }
}
fn registerFrame(inst: *Instance, f: *Frame) void {
    inst.frames.append(inst.alloc, f) catch {
        inst.frames_tracked = false;
    };
}
fn unregisterFrame(inst: *Instance, f: *Frame) void {
    var i = inst.frames.items.len;
    while (i > 0) {
        i -= 1;
        if (inst.frames.items[i] == f) {
            _ = inst.frames.orderedRemove(i);
            return;
        }
    }
}
fn pushHeapRef(f: *Frame, obj: *HeapObj) Error!void {
    try push(f, .{ .kind = .ref, .heap = obj, .is_null_ref = false });
}
fn elemStorageSize(ft: FieldType) usize {
    if (ft.packed_sz > 0) return ft.packed_sz;
    return switch (ft.ty) {
        .i32, .f32 => 4,
        .i64, .f64 => 8,
        .v128 => 16,
        else => 0,
    };
}
fn decodeStoredElem(ft: FieldType, bs: []const u8) WVal {
    return switch (ft.ty) {
        .i32 => WVal.i32v(@bitCast(@as(u32, @intCast(memReadU(bs))))),
        .i64 => WVal.i64v(@bitCast(memReadU(bs))),
        .f32 => WVal.f32v(@bitCast(@as(u32, @intCast(memReadU(bs))))),
        .f64 => WVal.f64v(@bitCast(memReadU(bs))),
        .v128 => blk: {
            var b: [16]u8 = @splat(0);
            @memcpy(b[0..bs.len], bs);
            break :blk WVal.v128v(b);
        },
        else => WVal.i32v(0),
    };
}
fn execGc(f: *Frame, instr: Instr) Error!void {
    const inst = f.inst;
    const sub: u32 = instr.op - 0x400;
    switch (sub) {
        0 => {
            const type_idx = instr.imm.u32v;
            const fields = try structFieldsOf(inst, type_idx);
            const vals = try popArgs(f, fields.len);
            for (fields, vals) |ft, *val| val.* = maskFieldVal(ft, val.*);
            const obj = try newHeapObj(inst, type_idx, false, vals);
            try pushHeapRef(f, obj);
        },
        1 => {
            const type_idx = instr.imm.u32v;
            const fields = try structFieldsOf(inst, type_idx);
            const vals = try inst.alloc.alloc(WVal, fields.len);
            for (fields, vals) |ft, *val| val.* = zeroFieldVal(ft);
            const obj = try newHeapObj(inst, type_idx, false, vals);
            try pushHeapRef(f, obj);
        },
        2, 3, 4 => {
            const type_idx = instr.imm.pair[0];
            const field_idx = instr.imm.pair[1];
            const rv = try pop(f);
            const obj = try heapObjOf(f, rv);
            if (obj.is_array) return trap(inst, "cast failure");
            const fields = try structFieldsOf(inst, type_idx);
            if (field_idx >= obj.fields.len) return trap(inst, "invalid field index");
            try push(f, readFieldVal(fields[field_idx], obj.fields[field_idx], sub == 3));
        },
        5 => {
            const type_idx = instr.imm.pair[0];
            const field_idx = instr.imm.pair[1];
            const val = try pop(f);
            const rv = try pop(f);
            const obj = try heapObjOf(f, rv);
            if (obj.is_array) return trap(inst, "cast failure");
            const fields = try structFieldsOf(inst, type_idx);
            if (field_idx >= obj.fields.len) return trap(inst, "invalid field index");
            obj.fields[field_idx] = maskFieldVal(fields[field_idx], val);
        },
        6 => {
            const type_idx = instr.imm.u32v;
            const eft = try arrayElemOf(inst, type_idx);
            const len = try popU32(f);
            const init = try pop(f);
            const vals = try inst.alloc.alloc(WVal, len);
            for (vals) |*val| val.* = maskFieldVal(eft, init);
            const obj = try newHeapObj(inst, type_idx, true, vals);
            try pushHeapRef(f, obj);
        },
        7 => {
            const type_idx = instr.imm.u32v;
            const eft = try arrayElemOf(inst, type_idx);
            const len = try popU32(f);
            const vals = try inst.alloc.alloc(WVal, len);
            for (vals) |*val| val.* = zeroFieldVal(eft);
            const obj = try newHeapObj(inst, type_idx, true, vals);
            try pushHeapRef(f, obj);
        },
        8 => {
            const type_idx = instr.imm.pair[0];
            const count = instr.imm.pair[1];
            const eft = try arrayElemOf(inst, type_idx);
            const vals = try popArgs(f, count);
            for (vals) |*val| val.* = maskFieldVal(eft, val.*);
            const obj = try newHeapObj(inst, type_idx, true, vals);
            try pushHeapRef(f, obj);
        },
        11, 12, 13 => {
            const type_idx = instr.imm.u32v;
            const eft = try arrayElemOf(inst, type_idx);
            const idx = try popU32(f);
            const rv = try pop(f);
            const obj = try heapObjOf(f, rv);
            if (!obj.is_array) return trap(inst, "cast failure");
            if (idx >= obj.fields.len) return trap(inst, "out of bounds array access");
            try push(f, readFieldVal(eft, obj.fields[idx], sub == 12));
        },
        14 => {
            const type_idx = instr.imm.u32v;
            const eft = try arrayElemOf(inst, type_idx);
            const val = try pop(f);
            const idx = try popU32(f);
            const rv = try pop(f);
            const obj = try heapObjOf(f, rv);
            if (!obj.is_array) return trap(inst, "cast failure");
            if (idx >= obj.fields.len) return trap(inst, "out of bounds array access");
            obj.fields[idx] = maskFieldVal(eft, val);
        },
        15 => {
            const rv = try pop(f);
            const obj = try heapObjOf(f, rv);
            if (!obj.is_array) return trap(inst, "cast failure");
            try push(f, WVal.i32v(@intCast(obj.fields.len)));
        },
        16 => {
            const eft = try arrayElemOf(inst, instr.imm.u32v);
            const count = try popU32(f);
            const val = try pop(f);
            const off = try popU32(f);
            const rv = try pop(f);
            const obj = try heapObjOf(f, rv);
            if (!obj.is_array) return trap(inst, "cast failure");
            if (@as(u64, off) + count > obj.fields.len) return trap(inst, "out of bounds array access");
            for (obj.fields[off..][0..count]) |*e| e.* = maskFieldVal(eft, val);
        },
        17 => {
            const count = try popU32(f);
            const soff = try popU32(f);
            const srv = try pop(f);
            const doff = try popU32(f);
            const drv = try pop(f);
            const sobj = try heapObjOf(f, srv);
            const dobj = try heapObjOf(f, drv);
            if (!sobj.is_array or !dobj.is_array) return trap(inst, "cast failure");
            if (@as(u64, soff) + count > sobj.fields.len or @as(u64, doff) + count > dobj.fields.len) return trap(inst, "out of bounds array access");
            const tmp = try inst.alloc.alloc(WVal, count);
            @memcpy(tmp, sobj.fields[soff..][0..count]);
            @memcpy(dobj.fields[doff..][0..count], tmp);
        },
        20, 21 => {
            const rv = try pop(f);
            const res = if (rv.is_null_ref) sub == 21 else matchHeapType(inst, rv, instr.imm.heap_type);
            try push(f, WVal.i32v(if (res) 1 else 0));
        },
        22, 23 => {
            const rv = try pop(f);
            if (rv.is_null_ref) {
                if (sub == 23) {
                    try push(f, rv);
                    return;
                }
                return trap(inst, "cast failure");
            }
            if (!matchHeapType(inst, rv, instr.imm.heap_type)) return trap(inst, "cast failure");
            try push(f, rv);
        },
        26, 27 => {
            const rv = try pop(f);
            try push(f, rv);
        },
        28 => {
            const v = try popI32(f);
            const u: u64 = @as(u32, @bitCast(v));
            try push(f, .{ .kind = .ref, .i = @as(i64, @intCast(u & 0x7FFFFFFF)), .is_null_ref = false });
        },
        29, 30 => {
            const rv = try pop(f);
            if (!isI31Val(rv)) return trap(inst, "cast failure");
            if (sub == 29) {
                const x: i64 = rv.i & 0x7FFFFFFF;
                try push(f, WVal.i32v(@intCast((x << 33) >> 33)));
            } else {
                try push(f, WVal.i32v(@intCast(rv.i & 0x7FFFFFFF)));
            }
        },
        9 => {
            const type_idx = instr.imm.pair[0];
            const data_idx = instr.imm.pair[1];
            const eft = try arrayElemOf(inst, type_idx);
            const sz = elemStorageSize(eft);
            if (sz == 0) return trap(inst, "type mismatch");
            const len = try popU32(f);
            const off = try popU32(f);
            if (data_idx >= inst.datas.len) return trap(inst, "unknown data segment");
            const seg = inst.datas[data_idx];
            if (seg.dropped or @as(u64, off) + @as(u64, len) * sz > seg.bytes.len) return trap(inst, "out of bounds array access");
            const vals = try inst.alloc.alloc(WVal, len);
            for (vals, 0..) |*val, i| {
                const s: usize = off + i * sz;
                val.* = maskFieldVal(eft, decodeStoredElem(eft, seg.bytes[s..][0..sz]));
            }
            const obj = try newHeapObj(inst, type_idx, true, vals);
            try pushHeapRef(f, obj);
        },
        10 => {
            const type_idx = instr.imm.pair[0];
            const elem_idx = instr.imm.pair[1];
            const eft = try arrayElemOf(inst, type_idx);
            const len = try popU32(f);
            const off = try popU32(f);
            if (elem_idx >= inst.elems.len) return trap(inst, "unknown elem segment");
            const seg = inst.elems[elem_idx];
            if (seg.dropped or @as(u64, off) + len > seg.items.len) return trap(inst, "out of bounds array access");
            const vals = try inst.alloc.alloc(WVal, len);
            for (vals, 0..) |*val, i| val.* = maskFieldVal(eft, seg.items[off + i]);
            const obj = try newHeapObj(inst, type_idx, true, vals);
            try pushHeapRef(f, obj);
        },
        18 => {
            const type_idx = instr.imm.pair[0];
            const data_idx = instr.imm.pair[1];
            const eft = try arrayElemOf(inst, type_idx);
            const sz = elemStorageSize(eft);
            if (sz == 0) return trap(inst, "type mismatch");
            const count = try popU32(f);
            const soff = try popU32(f);
            const doff = try popU32(f);
            const rv = try pop(f);
            const obj = try heapObjOf(f, rv);
            if (!obj.is_array) return trap(inst, "cast failure");
            if (data_idx >= inst.datas.len) return trap(inst, "unknown data segment");
            const seg = inst.datas[data_idx];
            if (seg.dropped or @as(u64, doff) + count > obj.fields.len or @as(u64, soff) + @as(u64, count) * sz > seg.bytes.len) return trap(inst, "out of bounds array access");
            for (0..count) |i| {
                const s: usize = soff + i * sz;
                obj.fields[doff + i] = maskFieldVal(eft, decodeStoredElem(eft, seg.bytes[s..][0..sz]));
            }
        },
        19 => {
            const type_idx = instr.imm.pair[0];
            const elem_idx = instr.imm.pair[1];
            const eft = try arrayElemOf(inst, type_idx);
            const count = try popU32(f);
            const soff = try popU32(f);
            const doff = try popU32(f);
            const rv = try pop(f);
            const obj = try heapObjOf(f, rv);
            if (!obj.is_array) return trap(inst, "cast failure");
            if (elem_idx >= inst.elems.len) return trap(inst, "unknown elem segment");
            const seg = inst.elems[elem_idx];
            if (seg.dropped or @as(u64, doff) + count > obj.fields.len or @as(u64, soff) + count > seg.items.len) return trap(inst, "out of bounds array access");
            for (0..count) |i| obj.fields[doff + i] = maskFieldVal(eft, seg.items[soff + i]);
        },
        24, 25 => {
            const bc = instr.imm.br_cast;
            if (bc.label >= f.blocks.items.len) return trap(inst, "invalid branch depth");
            const rv = try pop(f);
            const matched = if (rv.is_null_ref) (bc.flags & 2) != 0 else matchHeapType(inst, rv, bc.ht2);
            const branch = if (sub == 24) matched else !matched;
            try push(f, rv);
            if (branch) f.br_pending = bc.label;
        },
        else => return trap(inst, "unsupported GC opcode"),
    }
}
fn laneU(b: *const [16]u8, sz: usize, idx: usize) u64 {
    var buf: [8]u8 = @splat(0);
    @memcpy(buf[0..sz], b[idx * sz ..][0..sz]);
    return std.mem.readInt(u64, &buf, .little);
}
fn laneI(b: *const [16]u8, sz: usize, idx: usize) i64 {
    const u = laneU(b, sz, idx);
    return switch (sz) {
        1 => @as(i64, @as(i8, @bitCast(@as(u8, @intCast(u))))),
        2 => @as(i64, @as(i16, @bitCast(@as(u16, @intCast(u))))),
        4 => @as(i64, @as(i32, @bitCast(@as(u32, @intCast(u))))),
        else => @bitCast(u),
    };
}
fn setLaneU(b: *[16]u8, sz: usize, idx: usize, val: u64) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, val, .little);
    @memcpy(b[idx * sz ..][0..sz], buf[0..sz]);
}
fn laneF32(b: *const [16]u8, idx: usize) f32 {
    return @bitCast(@as(u32, @intCast(laneU(b, 4, idx))));
}
fn laneF64(b: *const [16]u8, idx: usize) f64 {
    return @bitCast(laneU(b, 8, idx));
}
fn setLaneF32(b: *[16]u8, idx: usize, x: f32) void {
    setLaneU(b, 4, idx, @as(u64, @as(u32, @bitCast(x))));
}
fn setLaneF64(b: *[16]u8, idx: usize, x: f64) void {
    setLaneU(b, 8, idx, @bitCast(@as(u64, @bitCast(x))));
}
fn popVec(f: *Frame) Error![16]u8 {
    return (try pop(f)).v;
}
fn pushVec(f: *Frame, b: [16]u8) Error!void {
    try push(f, WVal.v128v(b));
}
const IntBin = enum { add, sub, mul, min_s, min_u, max_s, max_u, add_sat_s, add_sat_u, sub_sat_s, sub_sat_u, avgr_u };
const IntCmp = enum { eq, ne, lt_s, lt_u, gt_s, gt_u, le_s, le_u, ge_s, ge_u };
const FloatBin = enum { add, sub, mul, div, min, max, pmin, pmax };
const FloatCmp = enum { eq, ne, lt, gt, le, ge };
fn clampLaneI(x: i128, bits: u7) i128 {
    const lo: i128 = -(@as(i128, 1) << (bits - 1));
    const hi: i128 = (@as(i128, 1) << (bits - 1)) - 1;
    return std.math.clamp(x, lo, hi);
}
fn clampLaneU(x: i128, bits: u7) i128 {
    const hi: i128 = (@as(i128, 1) << bits) - 1;
    return std.math.clamp(x, 0, hi);
}
fn intBinary(f: *Frame, sz: usize, kind: IntBin) Error!void {
    const b = try popVec(f);
    const a = try popVec(f);
    var out: [16]u8 = @splat(0);
    const bits: u7 = @intCast(sz * 8);
    for (0..16 / sz) |i| {
        const au = laneU(&a, sz, i);
        const bu = laneU(&b, sz, i);
        const ai = laneI(&a, sz, i);
        const bi = laneI(&b, sz, i);
        const r: i128 = switch (kind) {
            .add => @as(i128, ai) + bi,
            .sub => @as(i128, ai) - bi,
            .mul => @as(i128, ai) * bi,
            .min_s => @as(i128, @min(ai, bi)),
            .min_u => @as(i128, @min(au, bu)),
            .max_s => @as(i128, @max(ai, bi)),
            .max_u => @as(i128, @max(au, bu)),
            .add_sat_s => clampLaneI(@as(i128, ai) + bi, bits),
            .sub_sat_s => clampLaneI(@as(i128, ai) - bi, bits),
            .add_sat_u => clampLaneU(@as(i128, au) + @as(i128, bu), bits),
            .sub_sat_u => clampLaneU(@as(i128, au) - @as(i128, bu), bits),
            .avgr_u => (@as(i128, au) + @as(i128, bu) + 1) >> 1,
        };
        setLaneU(&out, sz, i, @bitCast(@as(i64, @truncate(r))));
    }
    try pushVec(f, out);
}
fn intCompare(f: *Frame, sz: usize, kind: IntCmp) Error!void {
    const b = try popVec(f);
    const a = try popVec(f);
    var out: [16]u8 = @splat(0);
    for (0..16 / sz) |i| {
        const au = laneU(&a, sz, i);
        const bu = laneU(&b, sz, i);
        const ai = laneI(&a, sz, i);
        const bi = laneI(&b, sz, i);
        const r = switch (kind) {
            .eq => au == bu,
            .ne => au != bu,
            .lt_s => ai < bi,
            .lt_u => au < bu,
            .gt_s => ai > bi,
            .gt_u => au > bu,
            .le_s => ai <= bi,
            .le_u => au <= bu,
            .ge_s => ai >= bi,
            .ge_u => au >= bu,
        };
        if (r) setLaneU(&out, sz, i, std.math.maxInt(u64));
    }
    try pushVec(f, out);
}
fn intUnary(f: *Frame, sz: usize, kind: enum { abs, neg, popcnt }) Error!void {
    const a = try popVec(f);
    var out: [16]u8 = @splat(0);
    for (0..16 / sz) |i| {
        const r: i128 = switch (kind) {
            .abs => blk: {
                const x: i128 = laneI(&a, sz, i);
                break :blk if (x < 0) -x else x;
            },
            .neg => -@as(i128, laneI(&a, sz, i)),
            .popcnt => @popCount(laneU(&a, sz, i)),
        };
        setLaneU(&out, sz, i, @bitCast(@as(i64, @truncate(r))));
    }
    try pushVec(f, out);
}
fn intShift(f: *Frame, sz: usize, kind: enum { shl, shr_s, shr_u }) Error!void {
    const s = try popI32(f);
    const a = try popVec(f);
    const sh: u6 = @intCast(@as(u32, @bitCast(s)) & @as(u32, @intCast(sz * 8 - 1)));
    var out: [16]u8 = @splat(0);
    for (0..16 / sz) |i| {
        const au = laneU(&a, sz, i);
        const r: u64 = switch (kind) {
            .shl => au << sh,
            .shr_u => au >> sh,
            .shr_s => @bitCast(@as(i64, @bitCast(au)) >> sh),
        };
        setLaneU(&out, sz, i, r);
    }
    try pushVec(f, out);
}
fn intAllTrue(f: *Frame, sz: usize) Error!void {
    const a = try popVec(f);
    var all = true;
    for (0..16 / sz) |i| {
        if (laneU(&a, sz, i) == 0) all = false;
    }
    try push(f, WVal.i32v(if (all) 1 else 0));
}
fn intBitmask(f: *Frame, sz: usize) Error!void {
    const a = try popVec(f);
    const top: u6 = @intCast(sz * 8 - 1);
    var m: u32 = 0;
    for (0..16 / sz) |i| {
        if (((laneU(&a, sz, i) >> top) & 1) != 0) m |= @as(u32, 1) << @intCast(i);
    }
    try push(f, WVal.i32v(@bitCast(m)));
}
fn execNarrow(f: *Frame, dst_sz: usize, signed: bool) Error!void {
    const b = try popVec(f);
    const a = try popVec(f);
    const src_sz = dst_sz * 2;
    const half = 16 / dst_sz / 2;
    const bits: u7 = @intCast(dst_sz * 8);
    var out: [16]u8 = @splat(0);
    for (0..16 / dst_sz) |i| {
        const src: *const [16]u8 = if (i < half) &a else &b;
        const si = i % half;
        const r: i128 = if (signed) clampLaneI(laneI(src, src_sz, si), bits) else clampLaneU(laneU(src, src_sz, si), bits);
        setLaneU(&out, dst_sz, i, @bitCast(@as(i64, @truncate(r))));
    }
    try pushVec(f, out);
}
fn execExtend(f: *Frame, src_sz: usize, high: bool, signed: bool) Error!void {
    const a = try popVec(f);
    const dst_sz = src_sz * 2;
    const lanes = 16 / src_sz;
    const start: usize = if (high) lanes / 2 else 0;
    var out: [16]u8 = @splat(0);
    for (0..16 / dst_sz) |i| {
        const v: i128 = if (signed) laneI(&a, src_sz, start + i) else laneU(&a, src_sz, start + i);
        setLaneU(&out, dst_sz, i, @bitCast(@as(i64, @truncate(v))));
    }
    try pushVec(f, out);
}
fn execExtmul(f: *Frame, src_sz: usize, high: bool, signed: bool) Error!void {
    const b = try popVec(f);
    const a = try popVec(f);
    const dst_sz = src_sz * 2;
    const lanes = 16 / src_sz;
    const start: usize = if (high) lanes / 2 else 0;
    var out: [16]u8 = @splat(0);
    for (0..16 / dst_sz) |i| {
        const av: i128 = if (signed) laneI(&a, src_sz, start + i) else laneU(&a, src_sz, start + i);
        const bv: i128 = if (signed) laneI(&b, src_sz, start + i) else laneU(&b, src_sz, start + i);
        setLaneU(&out, dst_sz, i, @bitCast(@as(i64, @truncate(av * bv))));
    }
    try pushVec(f, out);
}
fn execExtaddPairwise(f: *Frame, src_sz: usize, signed: bool) Error!void {
    const a = try popVec(f);
    const dst_sz = src_sz * 2;
    var out: [16]u8 = @splat(0);
    for (0..16 / dst_sz) |i| {
        const x: i128 = if (signed) laneI(&a, src_sz, 2 * i) else laneU(&a, src_sz, 2 * i);
        const y: i128 = if (signed) laneI(&a, src_sz, 2 * i + 1) else laneU(&a, src_sz, 2 * i + 1);
        setLaneU(&out, dst_sz, i, @bitCast(@as(i64, @truncate(x + y))));
    }
    try pushVec(f, out);
}
fn floatUnary(f: *Frame, is64: bool, kind: enum { abs, neg, ceil, floor, trunc, nearest, sqrt }) Error!void {
    const a = try popVec(f);
    var out: [16]u8 = @splat(0);
    if (is64) {
        for (0..2) |i| {
            const x = laneF64(&a, i);
            const r: f64 = switch (kind) {
                .abs => @bitCast(laneU(&a, 8, i) & 0x7FFF_FFFF_FFFF_FFFF),
                .neg => @bitCast(laneU(&a, 8, i) ^ @as(u64, 0x8000_0000_0000_0000)),
                .ceil => @ceil(x),
                .floor => @floor(x),
                .trunc => @trunc(x),
                .nearest => nearest(x),
                .sqrt => @sqrt(x),
            };
            setLaneF64(&out, i, r);
        }
    } else {
        for (0..4) |i| {
            const x = laneF32(&a, i);
            const r: f32 = switch (kind) {
                .abs => @bitCast(@as(u32, @intCast(laneU(&a, 4, i))) & 0x7FFF_FFFF),
                .neg => @bitCast(@as(u32, @intCast(laneU(&a, 4, i))) ^ @as(u32, 0x8000_0000)),
                .ceil => @ceil(x),
                .floor => @floor(x),
                .trunc => @trunc(x),
                .nearest => @floatCast(nearest(@as(f64, x))),
                .sqrt => @sqrt(x),
            };
            setLaneF32(&out, i, r);
        }
    }
    try pushVec(f, out);
}
fn floatBinary(f: *Frame, is64: bool, kind: FloatBin) Error!void {
    const b = try popVec(f);
    const a = try popVec(f);
    var out: [16]u8 = @splat(0);
    if (is64) {
        for (0..2) |i| {
            const x = laneF64(&a, i);
            const y = laneF64(&b, i);
            const r: f64 = switch (kind) {
                .add => x + y,
                .sub => x - y,
                .mul => x * y,
                .div => x / y,
                .min => fmin(x, y),
                .max => fmax(x, y),
                .pmin => if (y < x) y else x,
                .pmax => if (x < y) y else x,
            };
            setLaneF64(&out, i, r);
        }
    } else {
        for (0..4) |i| {
            const x = laneF32(&a, i);
            const y = laneF32(&b, i);
            const r: f32 = switch (kind) {
                .add => x + y,
                .sub => x - y,
                .mul => x * y,
                .div => x / y,
                .min => @floatCast(fmin(@as(f64, x), @as(f64, y))),
                .max => @floatCast(fmax(@as(f64, x), @as(f64, y))),
                .pmin => if (y < x) y else x,
                .pmax => if (x < y) y else x,
            };
            setLaneF32(&out, i, r);
        }
    }
    try pushVec(f, out);
}
fn floatCompare(f: *Frame, is64: bool, kind: FloatCmp) Error!void {
    const b = try popVec(f);
    const a = try popVec(f);
    var out: [16]u8 = @splat(0);
    if (is64) {
        for (0..2) |i| {
            const x = laneF64(&a, i);
            const y = laneF64(&b, i);
            const r = switch (kind) {
                .eq => x == y,
                .ne => x != y,
                .lt => x < y,
                .gt => x > y,
                .le => x <= y,
                .ge => x >= y,
            };
            if (r) setLaneU(&out, 8, i, std.math.maxInt(u64));
        }
    } else {
        for (0..4) |i| {
            const x = laneF32(&a, i);
            const y = laneF32(&b, i);
            const r = switch (kind) {
                .eq => x == y,
                .ne => x != y,
                .lt => x < y,
                .gt => x > y,
                .le => x <= y,
                .ge => x >= y,
            };
            if (r) setLaneU(&out, 4, i, std.math.maxInt(u64));
        }
    }
    try pushVec(f, out);
}
fn truncSatI32(x: f64) u32 {
    if (std.math.isNan(x)) return 0;
    const t = std.math.clamp(@trunc(x), -2147483648.0, 2147483647.0);
    return @bitCast(@as(i32, @intFromFloat(t)));
}
fn truncSatU32(x: f64) u32 {
    if (std.math.isNan(x)) return 0;
    const t = std.math.clamp(@trunc(x), 0, 4294967295.0);
    return @intFromFloat(t);
}
fn cmpKind(idx: u32) IntCmp {
    return switch (idx) {
        0 => .eq,
        1 => .ne,
        2 => .lt_s,
        3 => .lt_u,
        4 => .gt_s,
        5 => .gt_u,
        6 => .le_s,
        7 => .le_u,
        8 => .ge_s,
        else => .ge_u,
    };
}
fn i64CmpKind(idx: u32) IntCmp {
    return switch (idx) {
        0 => .eq,
        1 => .ne,
        2 => .lt_s,
        3 => .gt_s,
        4 => .le_s,
        else => .ge_s,
    };
}
fn floatCmpKind(idx: u32) FloatCmp {
    return switch (idx) {
        0 => .eq,
        1 => .ne,
        2 => .lt,
        3 => .gt,
        4 => .le,
        else => .ge,
    };
}
fn laneMemSize(sub: u32) usize {
    return switch (sub) {
        85, 89 => 2,
        86, 90 => 4,
        87, 91 => 8,
        else => 1,
    };
}
fn execSimd(f: *Frame, instr: Instr) Error!void {
    const inst = f.inst;
    const sub: u32 = instr.op - 0x200;
    switch (sub) {
        0 => {
            const addr = try popAddr(f);
            const bs = try loadBytes(f, instr.imm.memarg, addr, 16);
            var out: [16]u8 = undefined;
            @memcpy(&out, bs);
            try pushVec(f, out);
        },
        1, 2 => {
            const addr = try popAddr(f);
            const bs = try loadBytes(f, instr.imm.memarg, addr, 8);
            var src: [16]u8 = @splat(0);
            @memcpy(src[0..8], bs);
            var out: [16]u8 = @splat(0);
            for (0..8) |i| {
                const r: i128 = if (sub == 1) laneI(&src, 1, i) else laneU(&src, 1, i);
                setLaneU(&out, 2, i, @bitCast(@as(i64, @truncate(r))));
            }
            try pushVec(f, out);
        },
        3, 4 => {
            const addr = try popAddr(f);
            const bs = try loadBytes(f, instr.imm.memarg, addr, 8);
            var src: [16]u8 = @splat(0);
            @memcpy(src[0..8], bs);
            var out: [16]u8 = @splat(0);
            for (0..4) |i| {
                const r: i128 = if (sub == 3) laneI(&src, 2, i) else laneU(&src, 2, i);
                setLaneU(&out, 4, i, @bitCast(@as(i64, @truncate(r))));
            }
            try pushVec(f, out);
        },
        5, 6 => {
            const addr = try popAddr(f);
            const bs = try loadBytes(f, instr.imm.memarg, addr, 8);
            var src: [16]u8 = @splat(0);
            @memcpy(src[0..8], bs);
            var out: [16]u8 = @splat(0);
            for (0..2) |i| {
                const r: i128 = if (sub == 5) laneI(&src, 4, i) else laneU(&src, 4, i);
                setLaneU(&out, 8, i, @bitCast(@as(i64, @truncate(r))));
            }
            try pushVec(f, out);
        },
        7, 8, 9, 10 => {
            const sz: usize = @as(usize, 1) << @intCast(sub - 7);
            const addr = try popAddr(f);
            const bs = try loadBytes(f, instr.imm.memarg, addr, sz);
            var src: [16]u8 = @splat(0);
            @memcpy(src[0..sz], bs);
            const v = laneU(&src, sz, 0);
            var out: [16]u8 = @splat(0);
            for (0..16 / sz) |i| setLaneU(&out, sz, i, v);
            try pushVec(f, out);
        },
        11 => {
            const vec = try popVec(f);
            const addr = try popAddr(f);
            const bs = try loadBytes(f, instr.imm.memarg, addr, 16);
            @memcpy(bs, &vec);
        },
        12 => try pushVec(f, instr.imm.bytes16),
        13 => {
            const b = try popVec(f);
            const a = try popVec(f);
            var out: [16]u8 = undefined;
            for (0..16) |i| {
                const idx = instr.imm.bytes16[i];
                if (idx >= 32) return trap(inst, "invalid lane index");
                out[i] = if (idx < 16) a[idx] else b[idx - 16];
            }
            try pushVec(f, out);
        },
        14 => {
            const idxv = try popVec(f);
            const a = try popVec(f);
            var out: [16]u8 = @splat(0);
            for (0..16) |i| {
                if (idxv[i] < 16) out[i] = a[idxv[i]];
            }
            try pushVec(f, out);
        },
        15, 16, 17 => {
            const sz: usize = @as(usize, 1) << @intCast(sub - 15);
            const v = try popU32(f);
            var out: [16]u8 = @splat(0);
            for (0..16 / sz) |i| setLaneU(&out, sz, i, v);
            try pushVec(f, out);
        },
        18 => {
            const v = try popU64(f);
            var out: [16]u8 = @splat(0);
            for (0..2) |i| setLaneU(&out, 8, i, v);
            try pushVec(f, out);
        },
        19 => {
            const x = try popF32(f);
            var out: [16]u8 = @splat(0);
            for (0..4) |i| setLaneF32(&out, i, x);
            try pushVec(f, out);
        },
        20 => {
            const x = try popF64(f);
            var out: [16]u8 = @splat(0);
            for (0..2) |i| setLaneF64(&out, i, x);
            try pushVec(f, out);
        },
        21, 22, 24, 25, 27, 29, 31, 33 => {
            const lane = instr.imm.u32v;
            const a = try popVec(f);
            const sz: usize = switch (sub) {
                21, 22 => 1,
                24, 25 => 2,
                27, 31 => 4,
                else => 8,
            };
            if (lane >= 16 / sz) return trap(inst, "invalid lane index");
            switch (sub) {
                21 => try push(f, WVal.i32v(@intCast(laneI(&a, 1, lane)))),
                22 => try push(f, WVal.i32v(@intCast(laneU(&a, 1, lane)))),
                24 => try push(f, WVal.i32v(@intCast(laneI(&a, 2, lane)))),
                25 => try push(f, WVal.i32v(@intCast(laneU(&a, 2, lane)))),
                27 => try push(f, WVal.i32v(@bitCast(@as(u32, @intCast(laneU(&a, 4, lane)))))),
                29 => try push(f, WVal.i64v(@bitCast(laneU(&a, 8, lane)))),
                31 => try push(f, WVal.f32v(laneF32(&a, lane))),
                else => try push(f, WVal.f64v(laneF64(&a, lane))),
            }
        },
        23, 26, 28, 30, 32, 34 => {
            const lane = instr.imm.u32v;
            const scalar_val = try pop(f);
            var a = try popVec(f);
            const sz: usize = switch (sub) {
                23 => 1,
                26 => 2,
                28, 32 => 4,
                else => 8,
            };
            if (lane >= 16 / sz) return trap(inst, "invalid lane index");
            switch (sub) {
                23, 26, 28 => setLaneU(&a, sz, lane, scalar_val.toU32()),
                30 => setLaneU(&a, 8, lane, scalar_val.toU64()),
                32 => setLaneF32(&a, lane, scalar_val.toF32()),
                else => setLaneF64(&a, lane, scalar_val.f),
            }
            try pushVec(f, a);
        },
        35...44 => try intCompare(f, 1, cmpKind(sub - 35)),
        45...54 => try intCompare(f, 2, cmpKind(sub - 45)),
        55...64 => try intCompare(f, 4, cmpKind(sub - 55)),
        65...70 => try floatCompare(f, false, floatCmpKind(sub - 65)),
        71...76 => try floatCompare(f, true, floatCmpKind(sub - 71)),
        77 => {
            var a = try popVec(f);
            for (&a) |*x| x.* = ~x.*;
            try pushVec(f, a);
        },
        78 => {
            const b = try popVec(f);
            const a = try popVec(f);
            var out: [16]u8 = undefined;
            for (0..16) |i| out[i] = a[i] & b[i];
            try pushVec(f, out);
        },
        79 => {
            const b = try popVec(f);
            const a = try popVec(f);
            var out: [16]u8 = undefined;
            for (0..16) |i| out[i] = a[i] & ~b[i];
            try pushVec(f, out);
        },
        80 => {
            const b = try popVec(f);
            const a = try popVec(f);
            var out: [16]u8 = undefined;
            for (0..16) |i| out[i] = a[i] | b[i];
            try pushVec(f, out);
        },
        81 => {
            const b = try popVec(f);
            const a = try popVec(f);
            var out: [16]u8 = undefined;
            for (0..16) |i| out[i] = a[i] ^ b[i];
            try pushVec(f, out);
        },
        82 => {
            const c = try popVec(f);
            const b = try popVec(f);
            const a = try popVec(f);
            var out: [16]u8 = undefined;
            for (0..16) |i| out[i] = (a[i] & c[i]) | (b[i] & ~c[i]);
            try pushVec(f, out);
        },
        83 => {
            const a = try popVec(f);
            var any = false;
            for (a) |x| {
                if (x != 0) any = true;
            }
            try push(f, WVal.i32v(if (any) 1 else 0));
        },
        84...87 => {
            const ml = instr.imm.mem_lane;
            const sz = laneMemSize(sub);
            if (ml.lane >= 16 / sz) return trap(inst, "invalid lane index");
            var vec = try popVec(f);
            const addr = try popAddr(f);
            const bs = try loadBytes(f, ml.memarg, addr, sz);
            var src: [16]u8 = @splat(0);
            @memcpy(src[0..sz], bs);
            setLaneU(&vec, sz, ml.lane, laneU(&src, sz, 0));
            try pushVec(f, vec);
        },
        88...91 => {
            const ml = instr.imm.mem_lane;
            const sz = laneMemSize(sub);
            if (ml.lane >= 16 / sz) return trap(inst, "invalid lane index");
            const vec = try popVec(f);
            const addr = try popAddr(f);
            const bs = try loadBytes(f, ml.memarg, addr, sz);
            @memcpy(bs, vec[ml.lane * sz ..][0..sz]);
        },
        92, 93 => {
            const n: usize = if (sub == 92) 4 else 8;
            const addr = try popAddr(f);
            const bs = try loadBytes(f, instr.imm.memarg, addr, n);
            var out: [16]u8 = @splat(0);
            @memcpy(out[0..n], bs);
            try pushVec(f, out);
        },
        94 => {
            const a = try popVec(f);
            var out: [16]u8 = @splat(0);
            for (0..2) |i| setLaneF32(&out, i, @floatCast(laneF64(&a, i)));
            try pushVec(f, out);
        },
        95 => {
            const a = try popVec(f);
            var out: [16]u8 = @splat(0);
            for (0..2) |i| setLaneF64(&out, i, @as(f64, laneF32(&a, i)));
            try pushVec(f, out);
        },
        96 => try intUnary(f, 1, .abs),
        97 => try intUnary(f, 1, .neg),
        98 => try intUnary(f, 1, .popcnt),
        99 => try intAllTrue(f, 1),
        100 => try intBitmask(f, 1),
        101 => try execNarrow(f, 1, true),
        102 => try execNarrow(f, 1, false),
        103 => try floatUnary(f, false, .ceil),
        104 => try floatUnary(f, false, .floor),
        105 => try floatUnary(f, false, .trunc),
        106 => try floatUnary(f, false, .nearest),
        107 => try intShift(f, 1, .shl),
        108 => try intShift(f, 1, .shr_s),
        109 => try intShift(f, 1, .shr_u),
        110 => try intBinary(f, 1, .add),
        111 => try intBinary(f, 1, .add_sat_s),
        112 => try intBinary(f, 1, .add_sat_u),
        113 => try intBinary(f, 1, .sub),
        114 => try intBinary(f, 1, .sub_sat_s),
        115 => try intBinary(f, 1, .sub_sat_u),
        116 => try floatUnary(f, true, .ceil),
        117 => try floatUnary(f, true, .floor),
        118 => try intBinary(f, 1, .min_s),
        119 => try intBinary(f, 1, .min_u),
        120 => try intBinary(f, 1, .max_s),
        121 => try intBinary(f, 1, .max_u),
        122 => try floatUnary(f, true, .trunc),
        123 => try intBinary(f, 1, .avgr_u),
        124 => try execExtaddPairwise(f, 1, true),
        125 => try execExtaddPairwise(f, 1, false),
        126 => try execExtaddPairwise(f, 2, true),
        127 => try execExtaddPairwise(f, 2, false),
        128 => try intUnary(f, 2, .abs),
        129 => try intUnary(f, 2, .neg),
        130 => {
            const b = try popVec(f);
            const a = try popVec(f);
            var out: [16]u8 = @splat(0);
            for (0..8) |i| {
                const prod: i128 = @as(i128, laneI(&a, 2, i)) * laneI(&b, 2, i);
                const q = clampLaneI((prod + (1 << 14)) >> 15, 15 + 1);
                setLaneU(&out, 2, i, @bitCast(@as(i64, @truncate(q))));
            }
            try pushVec(f, out);
        },
        131 => try intAllTrue(f, 2),
        132 => try intBitmask(f, 2),
        133 => try execNarrow(f, 2, true),
        134 => try execNarrow(f, 2, false),
        135 => try execExtend(f, 1, false, true),
        136 => try execExtend(f, 1, true, true),
        137 => try execExtend(f, 1, false, false),
        138 => try execExtend(f, 1, true, false),
        139 => try intShift(f, 2, .shl),
        140 => try intShift(f, 2, .shr_s),
        141 => try intShift(f, 2, .shr_u),
        142 => try intBinary(f, 2, .add),
        143 => try intBinary(f, 2, .add_sat_s),
        144 => try intBinary(f, 2, .add_sat_u),
        145 => try intBinary(f, 2, .sub),
        146 => try intBinary(f, 2, .sub_sat_s),
        147 => try intBinary(f, 2, .sub_sat_u),
        148 => try floatUnary(f, true, .nearest),
        149 => try intBinary(f, 2, .mul),
        150 => try intBinary(f, 2, .min_s),
        151 => try intBinary(f, 2, .min_u),
        152 => try intBinary(f, 2, .max_s),
        153 => try intBinary(f, 2, .max_u),
        155 => try intBinary(f, 2, .avgr_u),
        156 => try execExtmul(f, 1, false, true),
        157 => try execExtmul(f, 1, true, true),
        158 => try execExtmul(f, 1, false, false),
        159 => try execExtmul(f, 1, true, false),
        160 => try intUnary(f, 4, .abs),
        161 => try intUnary(f, 4, .neg),
        163 => try intAllTrue(f, 4),
        164 => try intBitmask(f, 4),
        167 => try execExtend(f, 2, false, true),
        168 => try execExtend(f, 2, true, true),
        169 => try execExtend(f, 2, false, false),
        170 => try execExtend(f, 2, true, false),
        171 => try intShift(f, 4, .shl),
        172 => try intShift(f, 4, .shr_s),
        173 => try intShift(f, 4, .shr_u),
        174 => try intBinary(f, 4, .add),
        177 => try intBinary(f, 4, .sub),
        181 => try intBinary(f, 4, .mul),
        182 => try intBinary(f, 4, .min_s),
        183 => try intBinary(f, 4, .min_u),
        184 => try intBinary(f, 4, .max_s),
        185 => try intBinary(f, 4, .max_u),
        186 => {
            const b = try popVec(f);
            const a = try popVec(f);
            var out: [16]u8 = @splat(0);
            for (0..4) |i| {
                const r: i128 = @as(i128, laneI(&a, 2, 2 * i)) * laneI(&b, 2, 2 * i) + @as(i128, laneI(&a, 2, 2 * i + 1)) * laneI(&b, 2, 2 * i + 1);
                setLaneU(&out, 4, i, @bitCast(@as(i64, @truncate(r))));
            }
            try pushVec(f, out);
        },
        188 => try execExtmul(f, 2, false, true),
        189 => try execExtmul(f, 2, true, true),
        190 => try execExtmul(f, 2, false, false),
        191 => try execExtmul(f, 2, true, false),
        192 => try intUnary(f, 8, .abs),
        193 => try intUnary(f, 8, .neg),
        195 => try intAllTrue(f, 8),
        196 => try intBitmask(f, 8),
        199 => try execExtend(f, 4, false, true),
        200 => try execExtend(f, 4, true, true),
        201 => try execExtend(f, 4, false, false),
        202 => try execExtend(f, 4, true, false),
        203 => try intShift(f, 8, .shl),
        204 => try intShift(f, 8, .shr_s),
        205 => try intShift(f, 8, .shr_u),
        206 => try intBinary(f, 8, .add),
        209 => try intBinary(f, 8, .sub),
        213 => try intBinary(f, 8, .mul),
        214...219 => try intCompare(f, 8, i64CmpKind(sub - 214)),
        220 => try execExtmul(f, 4, false, true),
        221 => try execExtmul(f, 4, true, true),
        222 => try execExtmul(f, 4, false, false),
        223 => try execExtmul(f, 4, true, false),
        224 => try floatUnary(f, false, .abs),
        225 => try floatUnary(f, false, .neg),
        227 => try floatUnary(f, false, .sqrt),
        228 => try floatBinary(f, false, .add),
        229 => try floatBinary(f, false, .sub),
        230 => try floatBinary(f, false, .mul),
        231 => try floatBinary(f, false, .div),
        232 => try floatBinary(f, false, .min),
        233 => try floatBinary(f, false, .max),
        234 => try floatBinary(f, false, .pmin),
        235 => try floatBinary(f, false, .pmax),
        236 => try floatUnary(f, true, .abs),
        237 => try floatUnary(f, true, .neg),
        239 => try floatUnary(f, true, .sqrt),
        240 => try floatBinary(f, true, .add),
        241 => try floatBinary(f, true, .sub),
        242 => try floatBinary(f, true, .mul),
        243 => try floatBinary(f, true, .div),
        244 => try floatBinary(f, true, .min),
        245 => try floatBinary(f, true, .max),
        246 => try floatBinary(f, true, .pmin),
        247 => try floatBinary(f, true, .pmax),
        248, 249 => {
            const a = try popVec(f);
            var out: [16]u8 = @splat(0);
            for (0..4) |i| {
                const x = laneF32(&a, i);
                setLaneU(&out, 4, i, if (sub == 248) truncSatI32(@as(f64, x)) else truncSatU32(@as(f64, x)));
            }
            try pushVec(f, out);
        },
        250, 251 => {
            const a = try popVec(f);
            var out: [16]u8 = @splat(0);
            for (0..4) |i| {
                if (sub == 250) setLaneF32(&out, i, @as(f32, @floatFromInt(@as(i32, @bitCast(@as(u32, @intCast(laneU(&a, 4, i)))))))) else setLaneF32(&out, i, @as(f32, @floatFromInt(@as(u32, @intCast(laneU(&a, 4, i))))));
            }
            try pushVec(f, out);
        },
        252, 253 => {
            const a = try popVec(f);
            var out: [16]u8 = @splat(0);
            for (0..2) |i| {
                const x = laneF64(&a, i);
                setLaneU(&out, 4, i, if (sub == 252) truncSatI32(x) else truncSatU32(x));
            }
            try pushVec(f, out);
        },
        254, 255 => {
            const a = try popVec(f);
            var out: [16]u8 = @splat(0);
            for (0..2) |i| {
                if (sub == 254) setLaneF64(&out, i, @as(f64, @floatFromInt(@as(i32, @bitCast(@as(u32, @intCast(laneU(&a, 4, i)))))))) else setLaneF64(&out, i, @as(f64, @floatFromInt(@as(u32, @intCast(laneU(&a, 4, i))))));
            }
            try pushVec(f, out);
        },
        else => return trap(inst, "unsupported SIMD opcode"),
    }
}
extern "kernel32" fn VirtualAlloc(ptr: ?[*]u8, size: usize, alloc_type: u32, protect: u32) callconv(.winapi) ?[*]u8;
const JitLabel = struct { patches: std.ArrayList(usize), pos: ?usize = null };
const GenBlock = struct { start_h: usize, start_v: usize, params_slots: usize, results_slots: usize, params_t: []const ValType, results_t: []const ValType, is_loop: bool, start_label: usize, end_label: usize };
fn slotCount(t: ValType) usize {
    return if (t == .v128) 2 else 1;
}
fn slotsOf(types: []const ValType) usize {
    var n: usize = 0;
    for (types) |t| n += slotCount(t);
    return n;
}
const BinKind = enum { add, sub, mul, div_s, div_u, rem_s, rem_u, and_, or_, xor_, shl, shr_s, shr_u, rotl, rotr };
const Gen = struct {
    alloc: std.mem.Allocator,
    inst: *Instance,
    code: std.ArrayList(u8) = .empty,
    labels: std.ArrayList(JitLabel) = .empty,
    blocks: std.ArrayList(GenBlock) = .empty,
    cur_h: usize = 0,
    max_h: usize = 0,
    failed: bool = false,
    trap_oob: usize = 0,
    trap_div0: usize = 0,
    trap_ovf: usize = 0,
    trap_conv: usize = 0,
    epilogue: usize = 0,
    ok_label: usize = 0,
    max_nargs: usize = 0,
    max_nres: usize = 0,
    local_types: []ValType = &.{},
    local_offs: []i32 = &.{},
    vstack: std.ArrayList(ValType) = .empty,
    func_results: []const ValType = &.{},

    fn e8(self: *Gen, b: u8) Error!void {
        try self.code.append(self.alloc, b);
    }
    fn e32(self: *Gen, v: i32) Error!void {
        var t: [4]u8 = undefined;
        std.mem.writeInt(i32, &t, v, .little);
        try self.code.appendSlice(self.alloc, &t);
    }
    fn e64(self: *Gen, v: u64) Error!void {
        var t: [8]u8 = undefined;
        std.mem.writeInt(u64, &t, v, .little);
        try self.code.appendSlice(self.alloc, &t);
    }
    fn newLabel(self: *Gen) Error!usize {
        try self.labels.append(self.alloc, .{ .patches = .empty });
        return self.labels.items.len - 1;
    }
    fn bind(self: *Gen, id: usize) Error!void {
        const pos: i64 = @intCast(self.code.items.len);
        self.labels.items[id].pos = self.code.items.len;
        for (self.labels.items[id].patches.items) |pp| {
            const disp: i32 = @intCast(pos - (@as(i64, @intCast(pp)) + 4));
            std.mem.writeInt(i32, self.code.items[pp..][0..4], disp, .little);
        }
    }
    fn patchOrQueue(self: *Gen, id: usize, pp: usize) Error!void {
        if (self.labels.items[id].pos) |target| {
            const disp: i32 = @intCast(@as(i64, @intCast(target)) - (@as(i64, @intCast(pp)) + 4));
            std.mem.writeInt(i32, self.code.items[pp..][0..4], disp, .little);
        } else {
            try self.labels.items[id].patches.append(self.alloc, pp);
        }
    }
    fn jmpLabel(self: *Gen, id: usize) Error!void {
        try self.e8(0xE9);
        const pp = self.code.items.len;
        try self.e32(0);
        try self.patchOrQueue(id, pp);
    }
    fn jccLabel(self: *Gen, cc: u8, id: usize) Error!void {
        try self.e8(0x0F);
        try self.e8(cc);
        const pp = self.code.items.len;
        try self.e32(0);
        try self.patchOrQueue(id, pp);
    }
    fn loadSlot(self: *Gen, reg: u8, disp: i32) Error!void {
        try self.e8(0x4A);
        try self.e8(0x8B);
        try self.e8(0x80 | (reg << 3) | 0x04);
        try self.e8(0xEB);
        try self.e32(disp);
    }
    fn storeSlot(self: *Gen, reg: u8, disp: i32) Error!void {
        try self.e8(0x4A);
        try self.e8(0x89);
        try self.e8(0x80 | (reg << 3) | 0x04);
        try self.e8(0xEB);
        try self.e32(disp);
    }
    fn popTo(self: *Gen, reg: u8) Error!void {
        try self.e8(0x49);
        try self.e8(0xFF);
        try self.e8(0xCD);
        try self.loadSlot(reg, 0);
        self.cur_h -= 1;
    }
    fn pushFrom(self: *Gen, reg: u8) Error!void {
        try self.storeSlot(reg, 0);
        try self.e8(0x49);
        try self.e8(0xFF);
        try self.e8(0xC5);
        self.cur_h += 1;
        if (self.cur_h > self.max_h) self.max_h = self.cur_h;
    }
    fn rex(self: *Gen, is64: bool) Error!void {
        if (is64) try self.e8(0x48);
    }
    fn emitBr(self: *Gen, depth: u32) Error!void {
        const t = self.blocks.items[self.blocks.items.len - 1 - depth];
        const k = if (t.is_loop) t.params_slots else t.results_slots;
        if (k > self.cur_h) {
            self.failed = true;
            return;
        }
        const dest_h = if (t.is_loop) t.start_h else t.start_h - t.params_slots;
        for (0..k) |i| {
            try self.loadSlot(0, @intCast((@as(i64, @intCast(i)) - @as(i64, @intCast(k))) * 8));
            try self.storeSlot(0, @intCast((dest_h + i) * 8));
        }
        try self.e8(0x49);
        try self.e8(0xC7);
        try self.e8(0xC5);
        try self.e32(@intCast(dest_h + k));
        self.cur_h = dest_h + k;
        if (t.is_loop) {
            try self.vstackSet(t.start_v, t.params_t);
        } else {
            try self.vstackSet(t.start_v - t.params_t.len + t.results_t.len, t.results_t);
        }
        try self.jmpLabel(if (t.is_loop) t.start_label else t.end_label);
    }
    fn vstackSet(self: *Gen, target_len: usize, top_types: []const ValType) Error!void {
        if (target_len < top_types.len) {
            self.failed = true;
            return;
        }
        while (self.vstack.items.len < target_len) try self.vstack.append(self.alloc, .i32);
        self.vstack.items.len = target_len;
        for (top_types, 0..) |t, i| self.vstack.items[target_len - top_types.len + i] = t;
    }
    fn vpop(self: *Gen) Error!ValType {
        if (self.vstack.items.len == 0) {
            self.failed = true;
            return .i32;
        }
        return self.vstack.pop().?;
    }
    fn applySig(self: *Gen, ins: Instr) Error!void {
        var pops: []const ValType = &.{};
        var pushes: []const ValType = &.{};
        switch (ins.op) {
            0x41 => pushes = &BT_I32,
            0x42 => pushes = &BT_I64,
            0x43 => pushes = &BT_F32,
            0x44 => pushes = &BT_F64,
            0x45 => {
                pops = &BT_I32;
                pushes = &BT_I32;
            },
            0x46...0x4F => {
                pops = &TT_2I32;
                pushes = &BT_I32;
            },
            0x50 => {
                pops = &BT_I64;
                pushes = &BT_I32;
            },
            0x51...0x5A => {
                pops = &TT_2I64;
                pushes = &BT_I32;
            },
            0x5B...0x60 => {
                pops = &TT_2F32;
                pushes = &BT_I32;
            },
            0x61...0x66 => {
                pops = &TT_2F64;
                pushes = &BT_I32;
            },
            0x67...0x69 => {
                pops = &BT_I32;
                pushes = &BT_I32;
            },
            0x6A...0x78 => {
                pops = &TT_2I32;
                pushes = &BT_I32;
            },
            0x79...0x7B => {
                pops = &BT_I64;
                pushes = &BT_I64;
            },
            0x7C...0x8A => {
                pops = &TT_2I64;
                pushes = &BT_I64;
            },
            0x8B...0x91 => {
                pops = &BT_F32;
                pushes = &BT_F32;
            },
            0x92...0x98 => {
                pops = &TT_2F32;
                pushes = &BT_F32;
            },
            0x99...0x9F => {
                pops = &BT_F64;
                pushes = &BT_F64;
            },
            0xA0...0xA6 => {
                pops = &TT_2F64;
                pushes = &BT_F64;
            },
            0xA7 => {
                pops = &BT_I64;
                pushes = &BT_I32;
            },
            0xA8, 0xA9 => {
                pops = &BT_F32;
                pushes = &BT_I32;
            },
            0xAA, 0xAB => {
                pops = &BT_F64;
                pushes = &BT_I32;
            },
            0xAC, 0xAD => {
                pops = &BT_I32;
                pushes = &BT_I64;
            },
            0xAE, 0xAF => {
                pops = &BT_F32;
                pushes = &BT_I64;
            },
            0xB0, 0xB1 => {
                pops = &BT_F64;
                pushes = &BT_I64;
            },
            0xB2, 0xB3 => {
                pops = &BT_I32;
                pushes = &BT_F32;
            },
            0xB4, 0xB5 => {
                pops = &BT_I64;
                pushes = &BT_F32;
            },
            0xB6 => {
                pops = &BT_F64;
                pushes = &BT_F32;
            },
            0xB7, 0xB8 => {
                pops = &BT_I32;
                pushes = &BT_F64;
            },
            0xB9, 0xBA => {
                pops = &BT_I64;
                pushes = &BT_F64;
            },
            0xBB => {
                pops = &BT_F32;
                pushes = &BT_F64;
            },
            0xBC => {
                pops = &BT_F32;
                pushes = &BT_I32;
            },
            0xBD => {
                pops = &BT_F64;
                pushes = &BT_I64;
            },
            0xBE => {
                pops = &BT_I32;
                pushes = &BT_F32;
            },
            0xBF => {
                pops = &BT_I64;
                pushes = &BT_F64;
            },
            0xC0, 0xC1 => {
                pops = &BT_I32;
                pushes = &BT_I32;
            },
            0xC2, 0xC3, 0xC4 => {
                pops = &BT_I64;
                pushes = &BT_I64;
            },
            0x28, 0x2C, 0x2D, 0x2E, 0x2F => {
                pops = &BT_I32;
                pushes = &BT_I32;
            },
            0x29, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35 => {
                pops = &BT_I32;
                pushes = &BT_I64;
            },
            0x2A => {
                pops = &BT_I32;
                pushes = &BT_F32;
            },
            0x2B => {
                pops = &BT_I32;
                pushes = &BT_F64;
            },
            0x36, 0x3A, 0x3B => pops = &TT_2I32,
            0x37, 0x3C, 0x3D, 0x3E => pops = &TT_I32I64,
            0x38 => pops = &TT_I32F32,
            0x39 => pops = &TT_I32F64,
            else => {},
        }
        for (pops) |_| _ = try self.vpop();
        for (pushes) |t| try self.vstack.append(self.alloc, t);
    }
    fn binop(self: *Gen, is64: bool, kind: BinKind) Error!void {
        try self.popTo(1);
        try self.popTo(0);
        switch (kind) {
            .add => {
                try self.rex(is64);
                try self.e8(0x01);
                try self.e8(0xC8);
            },
            .sub => {
                try self.rex(is64);
                try self.e8(0x29);
                try self.e8(0xC8);
            },
            .mul => {
                try self.rex(is64);
                try self.e8(0x0F);
                try self.e8(0xAF);
                try self.e8(0xC1);
            },
            .and_ => {
                try self.rex(is64);
                try self.e8(0x21);
                try self.e8(0xC8);
            },
            .or_ => {
                try self.rex(is64);
                try self.e8(0x09);
                try self.e8(0xC8);
            },
            .xor_ => {
                try self.rex(is64);
                try self.e8(0x31);
                try self.e8(0xC8);
            },
            .shl => {
                try self.rex(is64);
                try self.e8(0xD3);
                try self.e8(0xE0);
            },
            .shr_u => {
                try self.rex(is64);
                try self.e8(0xD3);
                try self.e8(0xE8);
            },
            .shr_s => {
                try self.rex(is64);
                try self.e8(0xD3);
                try self.e8(0xF8);
            },
            .rotl => {
                try self.rex(is64);
                try self.e8(0xD3);
                try self.e8(0xC0);
            },
            .rotr => {
                try self.rex(is64);
                try self.e8(0xD3);
                try self.e8(0xC8);
            },
            .div_s, .div_u, .rem_s, .rem_u => try self.divopRest(is64, kind),
        }
        try self.pushFrom(0);
    }
    fn divopRest(self: *Gen, is64: bool, kind: BinKind) Error!void {
        try self.rex(is64);
        try self.e8(0x85);
        try self.e8(0xC1);
        try self.jccLabel(0x84, self.trap_div0);
        if (kind == .div_s or kind == .rem_s) {
            const ok = try self.newLabel();
            if (is64) {
                try self.e8(0x49);
                try self.e8(0xBF);
                try self.e64(0x8000000000000000);
                try self.e8(0x4C);
                try self.e8(0x39);
                try self.e8(0xF8);
            } else {
                try self.e8(0x3D);
                try self.e32(-2147483648);
            }
            try self.jccLabel(0x85, ok);
            try self.rex(is64);
            try self.e8(0x83);
            try self.e8(0xF9);
            try self.e8(0xFF);
            if (kind == .div_s) try self.jccLabel(0x84, self.trap_ovf);
            try self.bind(ok);
            try self.rex(is64);
            try self.e8(0x99);
            try self.e8(0xF7);
            try self.e8(0xF9);
        } else {
            try self.rex(is64);
            try self.e8(0x31);
            try self.e8(0xD2);
            try self.rex(is64);
            try self.e8(0xF7);
            try self.e8(0xF1);
        }
        if (kind == .rem_s or kind == .rem_u) {
            try self.rex(is64);
            try self.e8(0x89);
            try self.e8(0xD0);
        }
    }
    fn cmpop(self: *Gen, is64: bool, cc: u8) Error!void {
        try self.popTo(1);
        try self.popTo(0);
        try self.rex(is64);
        try self.e8(0x39);
        try self.e8(0xC8);
        try self.e8(0x0F);
        try self.e8(cc);
        try self.e8(0xC0);
        try self.rex(is64);
        try self.e8(0x0F);
        try self.e8(0xB6);
        try self.e8(0xC0);
        try self.pushFrom(0);
    }
    fn unaryop(self: *Gen, is64: bool, kind: enum { clz, ctz, popcnt }) Error!void {
        try self.popTo(0);
        if (kind != .popcnt) {
            try self.rex(is64);
            try self.e8(0x85);
            try self.e8(0xC0);
            const lok = try self.newLabel();
            const lend = try self.newLabel();
            try self.jccLabel(0x85, lok);
            const width: i32 = if (is64) 64 else 32;
            if (is64) {
                try self.e8(0x48);
                try self.e8(0xC7);
                try self.e8(0xC0);
                try self.e32(width);
            } else {
                try self.e8(0xB8);
                try self.e32(width);
            }
            try self.jmpLabel(lend);
            try self.bind(lok);
            try self.e8(0xF3);
            try self.rex(is64);
            try self.e8(0x0F);
            try self.e8(if (kind == .clz) 0xBD else 0xBC);
            try self.e8(0xC0);
            try self.bind(lend);
        } else {
            try self.e8(0xF3);
            try self.rex(is64);
            try self.e8(0x0F);
            try self.e8(0xB8);
            try self.e8(0xC0);
        }
        try self.pushFrom(0);
    }
    fn genLoad(self: *Gen, ins: Instr, sz: usize, signed: bool, is64: bool) Error!void {
        const ma = ins.imm.memarg;
        if (ma.mem_idx != 0 or ma.offset > 0x7FFFFFFF) {
            self.failed = true;
            return;
        }
        try self.popTo(0);
        if (ma.offset != 0) {
            try self.e8(0x48);
            try self.e8(0x05);
            try self.e32(@intCast(ma.offset));
        }
        try self.e8(0x4C);
        try self.e8(0x39);
        try self.e8(0xF8);
        try self.jccLabel(0x83, self.trap_oob);
        switch (sz) {
            8 => {
                try self.e8(0x49);
                try self.e8(0x8B);
                try self.e8(0x04);
                try self.e8(0x06);
            },
            4 => {
                try self.e8(0x41);
                try self.e8(0x8B);
                try self.e8(0x04);
                try self.e8(0x06);
            },
            1 => {
                try self.e8(if (is64) 0x49 else 0x41);
                try self.e8(0x0F);
                try self.e8(if (signed) 0xBE else 0xB6);
                try self.e8(0x04);
                try self.e8(0x06);
            },
            2 => {
                try self.e8(if (is64) 0x49 else 0x41);
                try self.e8(0x0F);
                try self.e8(if (signed) 0xBF else 0xB7);
                try self.e8(0x04);
                try self.e8(0x06);
            },
            else => self.failed = true,
        }
        try self.pushFrom(0);
    }
    fn genStore(self: *Gen, ins: Instr, sz: usize, is64: bool) Error!void {
        const ma = ins.imm.memarg;
        if (ma.mem_idx != 0 or ma.offset > 0x7FFFFFFF) {
            self.failed = true;
            return;
        }
        try self.popTo(1);
        try self.popTo(0);
        if (ma.offset != 0) {
            try self.e8(0x48);
            try self.e8(0x05);
            try self.e32(@intCast(ma.offset));
        }
        try self.e8(0x4C);
        try self.e8(0x39);
        try self.e8(0xF8);
        try self.jccLabel(0x83, self.trap_oob);
        switch (sz) {
            8 => {
                try self.e8(0x49);
                try self.e8(0x89);
                try self.e8(0x0C);
                try self.e8(0x06);
            },
            4 => {
                try self.e8(0x41);
                try self.e8(0x89);
                try self.e8(0x0C);
                try self.e8(0x06);
            },
            2 => {
                try self.e8(0x66);
                try self.e8(0x41);
                try self.e8(0x89);
                try self.e8(0x0C);
                try self.e8(0x06);
            },
            1 => {
                try self.e8(0x41);
                try self.e8(0x88);
                try self.e8(0x0C);
                try self.e8(0x06);
            },
            else => self.failed = true,
        }
        _ = is64;
    }
    fn pushManual(self: *Gen, reg: u8) Error!void {
        try self.storeSlot(reg, 0);
        try self.e8(0x49);
        try self.e8(0xFF);
        try self.e8(0xC5);
        self.cur_h += 1;
        if (self.cur_h > self.max_h) self.max_h = self.cur_h;
    }
    fn movqToXmm0(self: *Gen) Error!void {
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x6E);
        try self.e8(0xC0);
    }
    fn movqToXmm1(self: *Gen) Error!void {
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x6E);
        try self.e8(0xC9);
    }
    fn movqFromXmm0(self: *Gen) Error!void {
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x7E);
        try self.e8(0xC0);
    }
    fn movqFromXmm1(self: *Gen) Error!void {
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x7E);
        try self.e8(0xC9);
    }
    fn ssePrefix(self: *Gen, is64: bool) Error!void {
        try self.e8(if (is64) 0xF2 else 0xF3);
    }
    fn floatBinop(self: *Gen, is64: bool, kind: enum { add, sub, mul, div }) Error!void {
        try self.popTo(1);
        try self.popTo(0);
        try self.movqToXmm0();
        try self.movqToXmm1();
        try self.ssePrefix(is64);
        try self.e8(0x0F);
        try self.e8(switch (kind) {
            .add => 0x58,
            .sub => 0x5C,
            .mul => 0x59,
            .div => 0x5E,
        });
        try self.e8(0xC1);
        try self.movqFromXmm0();
        try self.pushFrom(0);
    }
    fn floatMinMax(self: *Gen, is64: bool, is_min: bool) Error!void {
        try self.popTo(1);
        try self.popTo(0);
        try self.movqToXmm0();
        try self.movqToXmm1();
        if (is64) try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x2F);
        try self.e8(0xC1);
        const nanL = try self.newLabel();
        const normL = try self.newLabel();
        const endL = try self.newLabel();
        try self.jccLabel(0x8A, nanL);
        try self.jccLabel(0x85, normL);
        try self.movqFromXmm0();
        try self.movqFromXmm1();
        if (is_min) {
            try self.e8(0x48);
            try self.e8(0x09);
            try self.e8(0xC8);
        } else {
            try self.e8(0x48);
            try self.e8(0x21);
            try self.e8(0xC8);
        }
        try self.jmpLabel(endL);
        try self.bind(normL);
        try self.ssePrefix(is64);
        try self.e8(0x0F);
        try self.e8(if (is_min) 0x5D else 0x5F);
        try self.e8(0xC1);
        try self.movqFromXmm0();
        try self.jmpLabel(endL);
        try self.bind(nanL);
        if (is64) {
            try self.e8(0x48);
            try self.e8(0xB8);
            try self.e64(0x7FF8000000000000);
        } else {
            try self.e8(0xB8);
            try self.e32(@bitCast(@as(u32, 0x7FC00000)));
        }
        try self.bind(endL);
        try self.pushManual(0);
    }
    fn floatCmp(self: *Gen, is64: bool, idx: u32) Error!void {
        try self.popTo(1);
        try self.popTo(0);
        try self.movqToXmm0();
        try self.movqToXmm1();
        if (is64) try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x2F);
        try self.e8(0xC1);
        const nanL = try self.newLabel();
        const endL = try self.newLabel();
        try self.jccLabel(0x8A, nanL);
        const ccs = [_]u8{ 0x94, 0x95, 0x92, 0x97, 0x96, 0x93 };
        try self.e8(0x0F);
        try self.e8(ccs[idx]);
        try self.e8(0xC0);
        try self.rex(is64);
        try self.e8(0x0F);
        try self.e8(0xB6);
        try self.e8(0xC0);
        try self.jmpLabel(endL);
        try self.bind(nanL);
        try self.e8(0xB8);
        try self.e32(if (idx == 1) 1 else 0);
        try self.bind(endL);
        try self.pushManual(0);
    }
    fn floatCopysign(self: *Gen, is64: bool) Error!void {
        try self.popTo(1);
        try self.popTo(0);
        if (is64) {
            try self.e8(0x49);
            try self.e8(0xBF);
            try self.e64(0x7FFFFFFFFFFFFFFF);
            try self.e8(0x4C);
            try self.e8(0x21);
            try self.e8(0xF8);
            try self.e8(0x49);
            try self.e8(0xBF);
            try self.e64(0x8000000000000000);
            try self.e8(0x4C);
            try self.e8(0x21);
            try self.e8(0xF9);
            try self.e8(0x48);
            try self.e8(0x09);
            try self.e8(0xC8);
        } else {
            try self.e8(0x25);
            try self.e32(0x7FFFFFFF);
            try self.e8(0x81);
            try self.e8(0xE1);
            try self.e32(@as(i32, @bitCast(@as(u32, 0x80000000))));
            try self.e8(0x09);
            try self.e8(0xC8);
        }
        try self.pushFrom(0);
    }
    fn floatUnary(self: *Gen, is64: bool, kind: enum { abs, neg, ceil, floor, trunc, nearest, sqrt }) Error!void {
        try self.popTo(0);
        switch (kind) {
            .abs => {
                if (is64) {
                    try self.e8(0x49);
                    try self.e8(0xBF);
                    try self.e64(0x7FFFFFFFFFFFFFFF);
                    try self.e8(0x4C);
                    try self.e8(0x21);
                    try self.e8(0xF8);
                } else {
                    try self.e8(0x25);
                    try self.e32(0x7FFFFFFF);
                }
            },
            .neg => {
                if (is64) {
                    try self.e8(0x49);
                    try self.e8(0xBF);
                    try self.e64(0x8000000000000000);
                    try self.e8(0x4C);
                    try self.e8(0x31);
                    try self.e8(0xF8);
                } else {
                    try self.e8(0x35);
                    try self.e32(@as(i32, @bitCast(@as(u32, 0x80000000))));
                }
            },
            .sqrt, .ceil, .floor, .trunc, .nearest => {
                try self.movqToXmm0();
                if (kind == .sqrt) {
                    try self.ssePrefix(is64);
                    try self.e8(0x0F);
                    try self.e8(0x51);
                    try self.e8(0xC0);
                } else {
                    try self.e8(0x66);
                    try self.e8(0x0F);
                    try self.e8(0x3A);
                    try self.e8(if (is64) 0x0B else 0x0A);
                    try self.e8(0xC0);
                    try self.e8(switch (kind) {
                        .ceil => 2,
                        .floor => 1,
                        .trunc => 3,
                        else => 0,
                    });
                }
                try self.movqFromXmm0();
            },
        }
        try self.pushFrom(0);
    }
    fn floatConvert(self: *Gen, promote: bool) Error!void {
        try self.popTo(0);
        try self.movqToXmm0();
        try self.e8(if (promote) 0xF3 else 0xF2);
        try self.e8(0x0F);
        try self.e8(0x5A);
        try self.e8(0xC0);
        try self.movqFromXmm0();
        try self.pushFrom(0);
    }
    fn numericType(t: ValType) bool {
        return t == .i32 or t == .i64 or t == .f32 or t == .f64 or t == .v128;
    }
    fn callHelper(self: *Gen, direct_idx: ?u32, expect_type: u32, nargs: usize, index_on_top: bool) Error!void {
        if (nargs > self.max_nargs) self.max_nargs = nargs;
        const base_disp: i64 = if (index_on_top) -1 else 0;
        if (nargs > 0) {
            try self.e8(0x49);
            try self.e8(0x8B);
            try self.e8(0x8C);
            try self.e8(0x24);
            try self.e32(@intCast(@offsetOf(JitCtx, "call_args")));
            for (0..nargs) |i| {
                try self.loadSlot(0, @intCast((@as(i64, @intCast(i)) - @as(i64, @intCast(nargs)) + base_disp) * 8));
                try self.e8(0x48);
                try self.e8(0x89);
                try self.e8(0x81);
                try self.e32(@intCast(i * 8));
            }
        }
        if (index_on_top) try self.popTo(0);
        try self.e8(0x49);
        try self.e8(0xC7);
        try self.e8(0xC5);
        try self.e32(@intCast(self.cur_h - nargs));
        self.cur_h -= nargs;
        try self.e8(0x41);
        try self.e8(0xC7);
        try self.e8(0x84);
        try self.e8(0x24);
        try self.e32(@intCast(@offsetOf(JitCtx, "expect_type")));
        try self.e32(@bitCast(expect_type));
        try self.e8(0x49);
        try self.e8(0x8B);
        try self.e8(0x94);
        try self.e8(0x24);
        try self.e32(@intCast(@offsetOf(JitCtx, "inst")));
        if (direct_idx) |di| {
            try self.e8(0x49);
            try self.e8(0xC7);
            try self.e8(0xC0);
            try self.e32(@intCast(di));
        } else {
            try self.e8(0x49);
            try self.e8(0x89);
            try self.e8(0xC0);
        }
        try self.e8(0x4C);
        try self.e8(0x89);
        try self.e8(0xE1);
        try self.e8(0x50);
        try self.e8(0x41);
        try self.e8(0xFF);
        try self.e8(0x94);
        try self.e8(0x24);
        try self.e32(@intCast(@offsetOf(JitCtx, "call_fn")));
        try self.e8(0x59);
        try self.e8(0x85);
        try self.e8(0xC0);
        try self.jccLabel(0x85, self.epilogue);
    }
    fn emitCall(self: *Gen, direct_idx: ?u32, expect_type: u32, nargs: usize, nres: usize, index_on_top: bool) Error!void {
        if (nres > self.max_nres) self.max_nres = nres;
        try self.callHelper(direct_idx, expect_type, nargs, index_on_top);
        if (nres > 0) {
            try self.e8(0x49);
            try self.e8(0x8B);
            try self.e8(0x8C);
            try self.e8(0x24);
            try self.e32(@intCast(@offsetOf(JitCtx, "call_results")));
            for (0..nres) |i| {
                try self.e8(0x48);
                try self.e8(0x8B);
                try self.e8(0x81);
                try self.e32(@intCast(i * 8));
                try self.pushFrom(0);
            }
        }
    }
    fn emitTailCall(self: *Gen, direct_idx: ?u32, expect_type: u32, nargs: usize, nres: usize, index_on_top: bool) Error!void {
        if (nres > self.max_nres) self.max_nres = nres;
        try self.callHelper(direct_idx, expect_type, nargs, index_on_top);
        try self.e8(0x49);
        try self.e8(0xC7);
        try self.e8(0xC5);
        try self.e32(0);
        if (nres > 0) {
            try self.e8(0x49);
            try self.e8(0x8B);
            try self.e8(0x8C);
            try self.e8(0x24);
            try self.e32(@intCast(@offsetOf(JitCtx, "call_results")));
            for (0..nres) |i| {
                try self.e8(0x48);
                try self.e8(0x8B);
                try self.e8(0x81);
                try self.e32(@intCast(i * 8));
                try self.storeSlot(0, @intCast(i * 8));
            }
        }
        try self.e8(0x49);
        try self.e8(0xC7);
        try self.e8(0xC5);
        try self.e32(@intCast(nres));
        try self.jmpLabel(self.ok_label);
    }
    fn loadConstXmm1f(self: *Gen, bits: u64) Error!void {
        try self.e8(0x48);
        try self.e8(0xB9);
        try self.e64(bits);
        try self.movqToXmm1();
    }
    fn floatTrunc(self: *Gen, src64: bool, dst64: bool, unsigned: bool) Error!void {
        try self.popTo(0);
        try self.movqToXmm0();
        if (!src64) {
            try self.e8(0xF3);
            try self.e8(0x0F);
            try self.e8(0x5A);
            try self.e8(0xC0);
        }
        const lo: f64 = if (!dst64 and !unsigned) -2147483649.0 else if (!unsigned) -9223372036854775809.0 else -1.0;
        const hi: f64 = if (!dst64 and !unsigned) 2147483648.0 else if (!dst64) 4294967296.0 else if (!unsigned) 9223372036854775808.0 else 18446744073709551616.0;
        const ok1 = try self.newLabel();
        const ok2 = try self.newLabel();
        try self.loadConstXmm1f(@bitCast(lo));
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x2F);
        try self.e8(0xC1);
        try self.jccLabel(0x87, ok1);
        try self.jmpLabel(self.trap_conv);
        try self.bind(ok1);
        try self.loadConstXmm1f(@bitCast(hi));
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x2F);
        try self.e8(0xC1);
        try self.jccLabel(0x82, ok2);
        try self.jmpLabel(self.trap_conv);
        try self.bind(ok2);
        if (!unsigned) {
            try self.e8(0xF2);
            try self.rex(dst64);
            try self.e8(0x0F);
            try self.e8(0x2C);
            try self.e8(0xC0);
        } else if (!dst64) {
            try self.e8(0xF2);
            try self.e8(0x48);
            try self.e8(0x0F);
            try self.e8(0x2C);
            try self.e8(0xC0);
        } else {
            const small = try self.newLabel();
            const done = try self.newLabel();
            try self.loadConstXmm1f(@bitCast(@as(f64, 9223372036854775808.0)));
            try self.e8(0x66);
            try self.e8(0x0F);
            try self.e8(0x2F);
            try self.e8(0xC1);
            try self.jccLabel(0x82, small);
            try self.e8(0xF2);
            try self.e8(0x0F);
            try self.e8(0x5C);
            try self.e8(0xC1);
            try self.e8(0xF2);
            try self.e8(0x48);
            try self.e8(0x0F);
            try self.e8(0x2C);
            try self.e8(0xC0);
            try self.e8(0x48);
            try self.e8(0xB9);
            try self.e64(0x8000000000000000);
            try self.e8(0x48);
            try self.e8(0x09);
            try self.e8(0xC8);
            try self.jmpLabel(done);
            try self.bind(small);
            try self.e8(0xF2);
            try self.e8(0x48);
            try self.e8(0x0F);
            try self.e8(0x2C);
            try self.e8(0xC0);
            try self.bind(done);
        }
        try self.pushFrom(0);
    }
    fn intToFloat(self: *Gen, src64: bool, unsigned: bool, dst64: bool) Error!void {
        try self.popTo(0);
        if (!src64) {
            if (unsigned) {
                try self.e8(0x89);
                try self.e8(0xC0);
            } else {
                try self.e8(0x48);
                try self.e8(0x63);
                try self.e8(0xC0);
            }
        }
        if (!unsigned or !src64) {
            try self.ssePrefix(dst64);
            try self.e8(0x48);
            try self.e8(0x0F);
            try self.e8(0x2A);
            try self.e8(0xC0);
        } else {
            const small = try self.newLabel();
            const done = try self.newLabel();
            try self.e8(0x48);
            try self.e8(0x85);
            try self.e8(0xC0);
            try self.jccLabel(0x88, small);
            try self.e8(0x48);
            try self.e8(0xD1);
            try self.e8(0xE8);
            try self.movqToXmm0();
            try self.ssePrefix(dst64);
            try self.e8(0x0F);
            try self.e8(0x2A);
            try self.e8(0xC0);
            try self.ssePrefix(dst64);
            try self.e8(0x0F);
            try self.e8(0x58);
            try self.e8(0xC0);
            try self.jmpLabel(done);
            try self.bind(small);
            try self.ssePrefix(dst64);
            try self.e8(0x48);
            try self.e8(0x0F);
            try self.e8(0x2A);
            try self.e8(0xC0);
            try self.bind(done);
        }
        try self.movqFromXmm0();
        try self.pushFrom(0);
    }
    fn popV128Xmm0(self: *Gen) Error!void {
        try self.popTo(0);
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x6E);
        try self.e8(0xC8);
        try self.popTo(0);
        try self.movqToXmm0();
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x6C);
        try self.e8(0xC1);
    }
    fn pushV128Xmm0(self: *Gen) Error!void {
        try self.movqFromXmm0();
        try self.pushFrom(0);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x70);
        try self.e8(0xC8);
        try self.e8(0xEE);
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x7E);
        try self.e8(0xC8);
        try self.pushFrom(0);
    }
    fn simdIntBinop(self: *Gen, kind: enum { add, sub, mul, eq, ne, lt_s, gt_s, le_s, ge_s, and_, or_, xor_, andnot, add64, sub64, eq64, ne64, lt64, gt64, le64, ge64 }) Error!void {
        try self.popV128Xmm0();
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x28);
        try self.e8(0xD0);
        try self.popV128Xmm0();
        switch (kind) {
            .add => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0xFE);
                try self.e8(0xC2);
            },
            .sub => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0xFA);
                try self.e8(0xC2);
            },
            .mul => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0x38);
                try self.e8(0x41);
                try self.e8(0xC2);
            },
            .eq => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0x76);
                try self.e8(0xC2);
            },
            .gt_s => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0x66);
                try self.e8(0xC2);
            },
            .lt_s => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0x66);
                try self.e8(0xD0);
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0x28);
                try self.e8(0xC2);
            },
            .and_ => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0xDB);
                try self.e8(0xC2);
            },
            .or_ => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0xEB);
                try self.e8(0xC2);
            },
            .xor_ => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0xEF);
                try self.e8(0xC2);
            },
            .andnot => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0xDF);
                try self.e8(0xD0);
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0x28);
                try self.e8(0xC2);
            },
            .add64 => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0xD4);
                try self.e8(0xC2);
            },
            .sub64 => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0xFB);
                try self.e8(0xC2);
            },
            .eq64 => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0x76);
                try self.e8(0xC2);
            },
            .gt64 => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0x38);
                try self.e8(0x37);
                try self.e8(0xC2);
            },
            .lt64 => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0x38);
                try self.e8(0x37);
                try self.e8(0xD0);
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0x28);
                try self.e8(0xC2);
            },
            .ne64, .le64, .ge64 => {
                if (kind == .ne64) {
                    try self.e8(0x66);
                    try self.e8(0x0F);
                    try self.e8(0x76);
                    try self.e8(0xC2);
                } else if (kind == .le64) {
                    try self.e8(0x66);
                    try self.e8(0x0F);
                    try self.e8(0x38);
                    try self.e8(0x37);
                    try self.e8(0xC2);
                } else {
                    try self.e8(0x66);
                    try self.e8(0x0F);
                    try self.e8(0x38);
                    try self.e8(0x37);
                    try self.e8(0xD0);
                    try self.e8(0x66);
                    try self.e8(0x0F);
                    try self.e8(0x28);
                    try self.e8(0xC2);
                }
                try self.e8(0x48);
                try self.e8(0xB8);
                try self.e64(0xFFFFFFFFFFFFFFFF);
                try self.e8(0x66);
                try self.e8(0x48);
                try self.e8(0x0F);
                try self.e8(0x6E);
                try self.e8(0xC8);
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0x6C);
                try self.e8(0xC9);
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0xEF);
                try self.e8(0xC1);
            },
            .ne, .le_s, .ge_s => {
                if (kind == .ne) {
                    try self.e8(0x66);
                    try self.e8(0x0F);
                    try self.e8(0x76);
                    try self.e8(0xC2);
                } else if (kind == .le_s) {
                    try self.e8(0x66);
                    try self.e8(0x0F);
                    try self.e8(0x66);
                    try self.e8(0xC2);
                } else {
                    try self.e8(0x66);
                    try self.e8(0x0F);
                    try self.e8(0x66);
                    try self.e8(0xD0);
                    try self.e8(0x66);
                    try self.e8(0x0F);
                    try self.e8(0x28);
                    try self.e8(0xC2);
                }
                try self.e8(0x48);
                try self.e8(0xB8);
                try self.e64(0xFFFFFFFFFFFFFFFF);
                try self.e8(0x66);
                try self.e8(0x48);
                try self.e8(0x0F);
                try self.e8(0x6E);
                try self.e8(0xC8);
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0x6C);
                try self.e8(0xC9);
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0xEF);
                try self.e8(0xC1);
            },
        }
        try self.pushV128Xmm0();
    }
    fn simdFloatBinop(self: *Gen, is64pd: bool, kind: enum { add, sub, mul, div, eq, ne, lt, gt, le, ge }) Error!void {
        try self.popV128Xmm0();
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x28);
        try self.e8(0xD0);
        try self.popV128Xmm0();
        switch (kind) {
            .add, .sub, .mul, .div => {
                if (is64pd) try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(switch (kind) {
                    .add => 0x58,
                    .sub => 0x5C,
                    .mul => 0x59,
                    else => 0x5E,
                });
                try self.e8(0xC2);
            },
            else => {
                if (is64pd) try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0xC2);
                try self.e8(0xC2);
                try self.e8(switch (kind) {
                    .eq => 0,
                    .ne => 4,
                    .lt => 1,
                    .gt => 6,
                    .le => 2,
                    else => 5,
                });
            },
        }
        try self.pushV128Xmm0();
    }
    fn splatV128(self: *Gen, sub: u32) Error!void {
        try self.popTo(0);
        switch (sub) {
            15 => {
                try self.e8(0x25);
                try self.e32(0xFF);
                try self.e8(0x48);
                try self.e8(0xB9);
                try self.e64(0x0101010101010101);
            },
            16 => {
                try self.e8(0x25);
                try self.e32(0xFFFF);
                try self.e8(0x48);
                try self.e8(0xB9);
                try self.e64(0x0001000100010001);
            },
            17, 19 => {
                try self.e8(0x89);
                try self.e8(0xC0);
                try self.e8(0x48);
                try self.e8(0xB9);
                try self.e64(0x0000000100000001);
            },
            else => {},
        }
        if (sub >= 15 and sub <= 17) {
            try self.e8(0x48);
            try self.e8(0x0F);
            try self.e8(0xAF);
            try self.e8(0xC1);
        }
        try self.pushFrom(0);
        try self.pushFrom(0);
    }
    fn extractLane(self: *Gen, sub: u32, lane: u32) Error!void {
        try self.popV128Xmm0();
        switch (sub) {
            21, 22 => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0x3A);
                try self.e8(0x14);
                try self.e8(0xC0);
                try self.e8(@intCast(lane));
                if (sub == 21) {
                    try self.e8(0x0F);
                    try self.e8(0xBE);
                    try self.e8(0xC0);
                }
            },
            24, 25 => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0xC5);
                try self.e8(0xC0);
                try self.e8(@intCast(lane));
                if (sub == 24) {
                    try self.e8(0x0F);
                    try self.e8(0xBF);
                    try self.e8(0xC0);
                }
            },
            27, 31 => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0x3A);
                try self.e8(0x16);
                try self.e8(0xC0);
                try self.e8(@intCast(lane));
            },
            else => {
                try self.e8(0x66);
                try self.e8(0x48);
                try self.e8(0x0F);
                try self.e8(0x3A);
                try self.e8(0x16);
                try self.e8(0xC0);
                try self.e8(@intCast(lane));
            },
        }
        try self.pushFrom(0);
    }
    fn replaceLane(self: *Gen, sub: u32, lane: u32) Error!void {
        try self.popTo(1);
        try self.popV128Xmm0();
        switch (sub) {
            23 => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0x3A);
                try self.e8(0x20);
                try self.e8(0xC1);
                try self.e8(@intCast(lane));
            },
            26 => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0xC4);
                try self.e8(0xC1);
                try self.e8(@intCast(lane));
            },
            28, 32 => {
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0x3A);
                try self.e8(0x22);
                try self.e8(0xC1);
                try self.e8(@intCast(lane));
            },
            else => {
                try self.e8(0x66);
                try self.e8(0x48);
                try self.e8(0x0F);
                try self.e8(0x3A);
                try self.e8(0x22);
                try self.e8(0xC1);
                try self.e8(@intCast(lane));
            },
        }
        try self.pushV128Xmm0();
    }
    fn genLoadV128(self: *Gen, ins: Instr) Error!void {
        const ma = ins.imm.memarg;
        if (ma.mem_idx != 0 or ma.offset > 0x7FFFFFFF) {
            self.failed = true;
            return;
        }
        try self.popTo(0);
        if (ma.offset != 0) {
            try self.e8(0x48);
            try self.e8(0x05);
            try self.e32(@intCast(ma.offset));
        }
        try self.e8(0x48);
        try self.e8(0x89);
        try self.e8(0xC1);
        try self.e8(0x48);
        try self.e8(0x83);
        try self.e8(0xC1);
        try self.e8(0x10);
        try self.e8(0x4C);
        try self.e8(0x39);
        try self.e8(0xF9);
        try self.jccLabel(0x83, self.trap_oob);
        try self.e8(0x66);
        try self.e8(0x49);
        try self.e8(0x0F);
        try self.e8(0x6E);
        try self.e8(0x04);
        try self.e8(0x06);
        try self.e8(0x41);
        try self.e8(0x0F);
        try self.e8(0x16);
        try self.e8(0x44);
        try self.e8(0x06);
        try self.e8(0x08);
        try self.pushV128Xmm0();
    }
    fn genStoreV128(self: *Gen, ins: Instr) Error!void {
        const ma = ins.imm.memarg;
        if (ma.mem_idx != 0 or ma.offset > 0x7FFFFFFF) {
            self.failed = true;
            return;
        }
        try self.popTo(1);
        try self.popTo(0);
        try self.movqToXmm0();
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x6E);
        try self.e8(0xC8);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x6C);
        try self.e8(0xC1);
        try self.popTo(0);
        if (ma.offset != 0) {
            try self.e8(0x48);
            try self.e8(0x05);
            try self.e32(@intCast(ma.offset));
        }
        try self.e8(0x48);
        try self.e8(0x89);
        try self.e8(0xC1);
        try self.e8(0x48);
        try self.e8(0x83);
        try self.e8(0xC1);
        try self.e8(0x10);
        try self.e8(0x4C);
        try self.e8(0x39);
        try self.e8(0xF9);
        try self.jccLabel(0x83, self.trap_oob);
        try self.e8(0x66);
        try self.e8(0x49);
        try self.e8(0x0F);
        try self.e8(0xD6);
        try self.e8(0x04);
        try self.e8(0x06);
        try self.e8(0x41);
        try self.e8(0x0F);
        try self.e8(0x17);
        try self.e8(0x44);
        try self.e8(0x06);
        try self.e8(0x08);
    }
    fn simdNot(self: *Gen) Error!void {
        try self.popV128Xmm0();
        try self.e8(0x48);
        try self.e8(0xB8);
        try self.e64(0xFFFFFFFFFFFFFFFF);
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x6E);
        try self.e8(0xC8);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x6C);
        try self.e8(0xC9);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0xEF);
        try self.e8(0xC1);
        try self.pushV128Xmm0();
    }
    fn simdBitselect(self: *Gen) Error!void {
        try self.popV128Xmm0();
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x28);
        try self.e8(0xD8);
        try self.popV128Xmm0();
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x28);
        try self.e8(0xD0);
        try self.popV128Xmm0();
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0xDB);
        try self.e8(0xC3);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0xDF);
        try self.e8(0xD3);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0xEB);
        try self.e8(0xC2);
        try self.pushV128Xmm0();
    }
    fn simdAnyTrue(self: *Gen) Error!void {
        try self.popV128Xmm0();
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x38);
        try self.e8(0x17);
        try self.e8(0xC0);
        try self.e8(0x0F);
        try self.e8(0x95);
        try self.e8(0xC0);
        try self.e8(0x0F);
        try self.e8(0xB6);
        try self.e8(0xC0);
        try self.pushFrom(0);
    }
    fn simdBitmask(self: *Gen) Error!void {
        try self.popV128Xmm0();
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0xD7);
        try self.e8(0xC0);
        try self.pushFrom(0);
    }
    fn simdAllTrue(self: *Gen, mask: i32) Error!void {
        try self.popV128Xmm0();
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0xD7);
        try self.e8(0xC0);
        try self.e8(0x3D);
        try self.e32(mask);
        try self.e8(0x0F);
        try self.e8(0x94);
        try self.e8(0xC0);
        try self.e8(0x0F);
        try self.e8(0xB6);
        try self.e8(0xC0);
        try self.pushFrom(0);
    }
    fn loadMaskXmm(self: *Gen, dest: u8, bytes16: [16]u8) Error!void {
        try self.e8(0x48);
        try self.e8(0xB9);
        try self.e64(std.mem.readInt(u64, bytes16[0..8], .little));
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x6E);
        try self.e8(0xC0 | (dest << 3) | 0x01);
        try self.e8(0x48);
        try self.e8(0xB9);
        try self.e64(std.mem.readInt(u64, bytes16[8..16], .little));
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x6E);
        try self.e8(0xC0 | (3 << 3) | 0x01);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x6C);
        try self.e8(0xC0 | (dest << 3) | 0x03);
    }
    fn simdShuffle(self: *Gen, lanes: [16]u8) Error!void {
        var ma: [16]u8 = undefined;
        var mb: [16]u8 = undefined;
        for (lanes, 0..) |idx, i| {
            if (idx < 16) {
                ma[i] = idx;
                mb[i] = 0x80;
            } else {
                ma[i] = 0x80;
                mb[i] = idx - 16;
            }
        }
        try self.popV128Xmm0();
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x28);
        try self.e8(0xD0);
        try self.popV128Xmm0();
        try self.loadMaskXmm(1, ma);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x38);
        try self.e8(0x00);
        try self.e8(0xC1);
        try self.loadMaskXmm(1, mb);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x38);
        try self.e8(0x00);
        try self.e8(0xD1);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0xEB);
        try self.e8(0xC2);
        try self.pushV128Xmm0();
    }
    fn simdSwizzle(self: *Gen) Error!void {
        try self.popV128Xmm0();
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x28);
        try self.e8(0xD0);
        try self.popV128Xmm0();
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x38);
        try self.e8(0x00);
        try self.e8(0xC2);
        try self.pushV128Xmm0();
    }
    fn simdShift(self: *Gen, sz: usize, kind: enum { shl, shr_s, shr_u }) Error!void {
        try self.popTo(1);
        if (sz == 8 and kind == .shr_s) {
            try self.popV128Xmm0();
            try self.movqFromXmm0();
            try self.e8(0x48);
            try self.e8(0xD3);
            try self.e8(0xF8);
            try self.e8(0x66);
            try self.e8(0x48);
            try self.e8(0x0F);
            try self.e8(0x6E);
            try self.e8(0xD0);
            try self.e8(0x66);
            try self.e8(0x0F);
            try self.e8(0x70);
            try self.e8(0xC0);
            try self.e8(0xEE);
            try self.movqFromXmm0();
            try self.e8(0x48);
            try self.e8(0xD3);
            try self.e8(0xF8);
            try self.e8(0x66);
            try self.e8(0x48);
            try self.e8(0x0F);
            try self.e8(0x6E);
            try self.e8(0xC8);
            try self.e8(0x66);
            try self.e8(0x0F);
            try self.e8(0x6C);
            try self.e8(0xD1);
            try self.e8(0x66);
            try self.e8(0x0F);
            try self.e8(0x28);
            try self.e8(0xC2);
            try self.pushV128Xmm0();
            return;
        }
        if (sz == 1) {
            try self.popV128Xmm0();
            try self.e8(0x66);
            try self.e8(0x0F);
            try self.e8(0x28);
            try self.e8(0xD8);
            try self.e8(0x66);
            try self.e8(0x0F);
            try self.e8(0xEF);
            try self.e8(0xD2);
            try self.e8(0x66);
            try self.e8(0x0F);
            try self.e8(0x60);
            try self.e8(0xC2);
            try self.e8(0x66);
            try self.e8(0x0F);
            try self.e8(0x68);
            try self.e8(0xDA);
            try self.e8(0x66);
            try self.e8(0x48);
            try self.e8(0x0F);
            try self.e8(0x6E);
            try self.e8(0xC9);
            const sop: u8 = switch (kind) {
                .shl => 0xF1,
                .shr_u => 0xD1,
                .shr_s => 0xE1,
            };
            try self.e8(0x66);
            try self.e8(0x0F);
            try self.e8(sop);
            try self.e8(0xC1);
            try self.e8(0x66);
            try self.e8(0x0F);
            try self.e8(sop);
            try self.e8(0xD9);
            if (kind == .shl) {
                try self.e8(0x48);
                try self.e8(0xB8);
                try self.e64(0x00FF00FF00FF00FF);
                try self.e8(0x66);
                try self.e8(0x48);
                try self.e8(0x0F);
                try self.e8(0x6E);
                try self.e8(0xD0);
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0x6C);
                try self.e8(0xD2);
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0xDB);
                try self.e8(0xC2);
                try self.e8(0x66);
                try self.e8(0x0F);
                try self.e8(0xDB);
                try self.e8(0xDA);
            }
            try self.e8(0x66);
            try self.e8(0x0F);
            try self.e8(if (kind == .shr_s) 0x63 else 0x67);
            try self.e8(0xC3);
            try self.pushV128Xmm0();
            return;
        }
        try self.popV128Xmm0();
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x6E);
        try self.e8(0xC9);
        const sop: u8 = switch (sz) {
            2 => switch (kind) {
                .shl => 0xF1,
                .shr_u => 0xD1,
                .shr_s => 0xE1,
            },
            4 => switch (kind) {
                .shl => 0xF2,
                .shr_u => 0xD2,
                .shr_s => 0xE2,
            },
            else => switch (kind) {
                .shl => 0xF3,
                .shr_u => 0xD3,
                .shr_s => 0xF3,
            },
        };
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(sop);
        try self.e8(0xC1);
        try self.pushV128Xmm0();
    }
    fn simdNarrow(self: *Gen, signed: bool, is_dw: bool) Error!void {
        try self.popV128Xmm0();
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x28);
        try self.e8(0xD0);
        try self.popV128Xmm0();
        if (is_dw) {
            try self.e8(0x66);
            try self.e8(0x0F);
            if (signed) {
                try self.e8(0x6B);
            } else {
                try self.e8(0x38);
                try self.e8(0x2B);
            }
            try self.e8(0xC2);
        } else {
            try self.e8(0x66);
            try self.e8(0x0F);
            try self.e8(if (signed) 0x63 else 0x67);
            try self.e8(0xC2);
        }
        try self.pushV128Xmm0();
    }
    fn simdExtend(self: *Gen, src_sz: usize, high: bool, signed: bool) Error!void {
        try self.popV128Xmm0();
        const unpack_op: u8 = switch (src_sz) {
            1 => if (high) 0x68 else 0x60,
            2 => if (high) 0x69 else 0x61,
            else => if (high) 0x6A else 0x62,
        };
        if (!signed) {
            try self.e8(0x66);
            try self.e8(0x0F);
            try self.e8(0xEF);
            try self.e8(0xDB);
            try self.e8(0x66);
            try self.e8(0x0F);
            try self.e8(unpack_op);
            try self.e8(0xC3);
            try self.pushV128Xmm0();
            return;
        }
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x28);
        try self.e8(0xC8);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0xEF);
        try self.e8(0xD2);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(switch (src_sz) {
            1 => 0x64,
            2 => 0x65,
            else => 0x66,
        });
        try self.e8(0xD1);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0xEF);
        try self.e8(0xDB);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(unpack_op);
        try self.e8(0xC3);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(unpack_op);
        try self.e8(0xD3);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(switch (src_sz) {
            1 => 0x71,
            2 => 0x72,
            else => 0x73,
        });
        try self.e8(0xF2);
        try self.e8(@intCast(src_sz * 8));
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0xEB);
        try self.e8(0xC2);
        try self.pushV128Xmm0();
    }
    fn walkSeq(self: *Gen, seq: []const Instr) Error!void {
        for (seq) |ins| {
            if (self.failed) return;
            try self.walkInstr(ins);
        }
    }
    fn localDisp(self: *Gen, idx: u32) Error!i32 {
        if (idx >= self.local_offs.len) {
            self.failed = true;
            return 0;
        }
        return self.local_offs[idx] * 8;
    }
    fn walkInstr(self: *Gen, ins: Instr) Error!void {
        const cmpccs = [_]u8{ 0x94, 0x95, 0x9C, 0x92, 0x9F, 0x97, 0x9E, 0x96, 0x9D, 0x93 };
        const binkinds = [_]BinKind{ .add, .sub, .mul, .div_s, .div_u, .rem_s, .rem_u, .and_, .or_, .xor_, .shl, .shr_s, .shr_u, .rotl, .rotr };
        switch (ins.op) {
            0x02, 0x03, 0x04, 0x0C, 0x0D, 0x0F, 0x10, 0x11, 0x12, 0x13, 0x1A, 0x1B, 0x1C, 0x20, 0x21, 0x22, 0x200...0x2FF => {},
            else => try self.applySig(ins),
        }
        if (self.failed) return;
        switch (ins.op) {
            0x00 => try self.jmpLabel(self.trap_oob),
            0x02, 0x03 => {
                const is_loop = ins.op == 0x03;
                const sig = ins.imm.block;
                const pslots = slotsOf(sig.params_t);
                const rslots = slotsOf(sig.results_t);
                if (pslots > self.cur_h or sig.params > self.vstack.items.len) {
                    self.failed = true;
                    return;
                }
                const start_label = try self.newLabel();
                const end_label = try self.newLabel();
                if (is_loop) try self.bind(start_label);
                try self.blocks.append(self.alloc, .{ .start_h = self.cur_h, .start_v = self.vstack.items.len, .params_slots = pslots, .results_slots = rslots, .params_t = sig.params_t, .results_t = sig.results_t, .is_loop = is_loop, .start_label = start_label, .end_label = end_label });
                try self.walkSeq(ins.body);
                const bc = self.blocks.pop().?;
                try self.bind(end_label);
                self.cur_h = bc.start_h - bc.params_slots + bc.results_slots;
                try self.vstackSet(bc.start_v - sig.params + sig.results, sig.results_t);
            },
            0x04 => {
                const sig = ins.imm.block;
                const pslots = slotsOf(sig.params_t);
                const rslots = slotsOf(sig.results_t);
                if (pslots > self.cur_h or sig.params > self.vstack.items.len) {
                    self.failed = true;
                    return;
                }
                const else_label = try self.newLabel();
                const end_label = try self.newLabel();
                try self.popTo(0);
                _ = try self.vpop();
                try self.e8(0x48);
                try self.e8(0x85);
                try self.e8(0xC0);
                try self.jccLabel(0x84, else_label);
                const entry_h = self.cur_h;
                const entry_v = self.vstack.items.len;
                const saved_v = try self.alloc.dupe(ValType, self.vstack.items);
                try self.blocks.append(self.alloc, .{ .start_h = entry_h, .start_v = entry_v, .params_slots = pslots, .results_slots = rslots, .params_t = sig.params_t, .results_t = sig.results_t, .is_loop = false, .start_label = else_label, .end_label = end_label });
                try self.walkSeq(ins.body);
                _ = self.blocks.pop();
                try self.jmpLabel(end_label);
                try self.bind(else_label);
                self.cur_h = entry_h;
                self.vstack.items.len = 0;
                try self.vstack.appendSlice(self.alloc, saved_v);
                try self.blocks.append(self.alloc, .{ .start_h = entry_h, .start_v = entry_v, .params_slots = pslots, .results_slots = rslots, .params_t = sig.params_t, .results_t = sig.results_t, .is_loop = false, .start_label = else_label, .end_label = end_label });
                try self.walkSeq(ins.else_body);
                _ = self.blocks.pop();
                try self.bind(end_label);
                self.cur_h = entry_h - pslots + rslots;
                try self.vstackSet(entry_v - sig.params + sig.results, sig.results_t);
            },
            0x0C => {
                if (ins.imm.u32v >= self.blocks.items.len) {
                    self.failed = true;
                    return;
                }
                try self.emitBr(ins.imm.u32v);
            },
            0x0D => {
                if (ins.imm.u32v >= self.blocks.items.len) {
                    self.failed = true;
                    return;
                }
                try self.popTo(0);
                _ = try self.vpop();
                try self.e8(0x48);
                try self.e8(0x85);
                try self.e8(0xC0);
                const skip = try self.newLabel();
                try self.jccLabel(0x84, skip);
                const saved_h = self.cur_h;
                const saved_v = try self.alloc.dupe(ValType, self.vstack.items);
                try self.emitBr(ins.imm.u32v);
                try self.bind(skip);
                self.cur_h = saved_h;
                self.vstack.items.len = 0;
                try self.vstack.appendSlice(self.alloc, saved_v);
            },
            0x0F => {
                try self.vstackSet(self.func_results.len, self.func_results);
                try self.jmpLabel(self.ok_label);
            },
            0x1A => {
                const t = try self.vpop();
                const n = slotCount(t);
                for (0..n) |_| {
                    try self.e8(0x49);
                    try self.e8(0xFF);
                    try self.e8(0xCD);
                }
                self.cur_h -= n;
            },
            0x1B, 0x1C => {
                _ = try self.vpop();
                const tb = try self.vpop();
                const ta = try self.vpop();
                try self.vstack.append(self.alloc, ta);
                _ = tb;
                try self.popTo(1);
                if (ta == .v128) {
                    try self.popV128Xmm0();
                    try self.e8(0x66);
                    try self.e8(0x0F);
                    try self.e8(0x28);
                    try self.e8(0xD0);
                    try self.popV128Xmm0();
                    try self.e8(0x48);
                    try self.e8(0x85);
                    try self.e8(0xC1);
                    const done = try self.newLabel();
                    try self.jccLabel(0x85, done);
                    try self.e8(0x66);
                    try self.e8(0x0F);
                    try self.e8(0x28);
                    try self.e8(0xC2);
                    try self.bind(done);
                    try self.pushV128Xmm0();
                } else {
                    try self.popTo(2);
                    try self.popTo(0);
                    try self.e8(0x48);
                    try self.e8(0x85);
                    try self.e8(0xC1);
                    const done = try self.newLabel();
                    try self.jccLabel(0x85, done);
                    try self.e8(0x48);
                    try self.e8(0x89);
                    try self.e8(0xD0);
                    try self.bind(done);
                    try self.pushFrom(0);
                }
            },
            0x20 => {
                const idx = ins.imm.u32v;
                if (idx >= self.local_types.len) {
                    self.failed = true;
                    return;
                }
                const disp = try self.localDisp(idx);
                const lt = self.local_types[idx];
                try self.vstack.append(self.alloc, lt);
                if (lt == .v128) {
                    try self.e8(0x48);
                    try self.e8(0x8B);
                    try self.e8(0x85);
                    try self.e32(disp);
                    try self.pushFrom(0);
                    try self.e8(0x48);
                    try self.e8(0x8B);
                    try self.e8(0x85);
                    try self.e32(disp + 8);
                    try self.pushFrom(0);
                } else {
                    try self.e8(0x48);
                    try self.e8(0x8B);
                    try self.e8(0x85);
                    try self.e32(disp);
                    try self.pushFrom(0);
                }
            },
            0x21 => {
                const idx = ins.imm.u32v;
                if (idx >= self.local_types.len) {
                    self.failed = true;
                    return;
                }
                const disp = try self.localDisp(idx);
                _ = try self.vpop();
                if (self.local_types[idx] == .v128) {
                    try self.popTo(1);
                    try self.e8(0x48);
                    try self.e8(0x89);
                    try self.e8(0x8D);
                    try self.e32(disp + 8);
                    try self.popTo(0);
                    try self.e8(0x48);
                    try self.e8(0x89);
                    try self.e8(0x85);
                    try self.e32(disp);
                } else {
                    try self.popTo(0);
                    try self.e8(0x48);
                    try self.e8(0x89);
                    try self.e8(0x85);
                    try self.e32(disp);
                }
            },
            0x22 => {
                const idx = ins.imm.u32v;
                if (idx >= self.local_types.len) {
                    self.failed = true;
                    return;
                }
                const disp = try self.localDisp(idx);
                if (self.local_types[idx] == .v128) {
                    try self.loadSlot(0, -8);
                    try self.e8(0x48);
                    try self.e8(0x89);
                    try self.e8(0x85);
                    try self.e32(disp + 8);
                    try self.loadSlot(0, -16);
                    try self.e8(0x48);
                    try self.e8(0x89);
                    try self.e8(0x85);
                    try self.e32(disp);
                } else {
                    try self.loadSlot(0, -8);
                    try self.e8(0x48);
                    try self.e8(0x89);
                    try self.e8(0x85);
                    try self.e32(disp);
                }
            },
            0x28 => try self.genLoad(ins, 4, false, false),
            0x29 => try self.genLoad(ins, 8, false, true),
            0x2C => try self.genLoad(ins, 1, true, false),
            0x2D => try self.genLoad(ins, 1, false, false),
            0x2E => try self.genLoad(ins, 2, true, false),
            0x2F => try self.genLoad(ins, 2, false, false),
            0x30 => try self.genLoad(ins, 1, true, true),
            0x31 => try self.genLoad(ins, 1, false, true),
            0x32 => try self.genLoad(ins, 2, true, true),
            0x33 => try self.genLoad(ins, 2, false, true),
            0x34 => try self.genLoad(ins, 4, true, true),
            0x35 => try self.genLoad(ins, 4, false, true),
            0x36 => try self.genStore(ins, 4, false),
            0x37 => try self.genStore(ins, 8, true),
            0x3A => try self.genStore(ins, 1, false),
            0x3B => try self.genStore(ins, 2, false),
            0x3C => try self.genStore(ins, 1, true),
            0x3D => try self.genStore(ins, 2, true),
            0x3E => try self.genStore(ins, 4, true),
            0x41 => {
                try self.e8(0xB8);
                try self.e32(ins.imm.i32v);
                try self.pushFrom(0);
            },
            0x42 => {
                try self.e8(0x48);
                try self.e8(0xB8);
                try self.e64(@bitCast(ins.imm.i64v));
                try self.pushFrom(0);
            },
            0x45 => {
                try self.popTo(0);
                try self.e8(0x85);
                try self.e8(0xC0);
                try self.e8(0x0F);
                try self.e8(0x94);
                try self.e8(0xC0);
                try self.e8(0x0F);
                try self.e8(0xB6);
                try self.e8(0xC0);
                try self.pushFrom(0);
            },
            0x46...0x4F => try self.cmpop(false, cmpccs[ins.op - 0x46]),
            0x50 => {
                try self.popTo(0);
                try self.e8(0x48);
                try self.e8(0x85);
                try self.e8(0xC0);
                try self.e8(0x0F);
                try self.e8(0x94);
                try self.e8(0xC0);
                try self.e8(0x48);
                try self.e8(0x0F);
                try self.e8(0xB6);
                try self.e8(0xC0);
                try self.pushFrom(0);
            },
            0x51...0x5A => try self.cmpop(true, cmpccs[ins.op - 0x51]),
            0x67 => try self.unaryop(false, .clz),
            0x68 => try self.unaryop(false, .ctz),
            0x69 => try self.unaryop(false, .popcnt),
            0x6A...0x78 => try self.binop(false, binkinds[ins.op - 0x6A]),
            0x79 => try self.unaryop(true, .clz),
            0x7A => try self.unaryop(true, .ctz),
            0x7B => try self.unaryop(true, .popcnt),
            0x7C...0x8A => try self.binop(true, binkinds[ins.op - 0x7C]),
            0x2A => try self.genLoad(ins, 4, false, false),
            0x2B => try self.genLoad(ins, 8, false, true),
            0x38 => try self.genStore(ins, 4, false),
            0x39 => try self.genStore(ins, 8, true),
            0x43 => {
                try self.e8(0xB8);
                try self.e32(@bitCast(@as(u32, @bitCast(ins.imm.f32v))));
                try self.pushFrom(0);
            },
            0x44 => {
                try self.e8(0x48);
                try self.e8(0xB8);
                try self.e64(@bitCast(ins.imm.f64v));
                try self.pushFrom(0);
            },
            0x5B...0x60 => try self.floatCmp(false, ins.op - 0x5B),
            0x61...0x66 => try self.floatCmp(true, ins.op - 0x61),
            0x8B => try self.floatUnary(false, .abs),
            0x8C => try self.floatUnary(false, .neg),
            0x8D => try self.floatUnary(false, .ceil),
            0x8E => try self.floatUnary(false, .floor),
            0x8F => try self.floatUnary(false, .trunc),
            0x90 => try self.floatUnary(false, .nearest),
            0x91 => try self.floatUnary(false, .sqrt),
            0x92 => try self.floatBinop(false, .add),
            0x93 => try self.floatBinop(false, .sub),
            0x94 => try self.floatBinop(false, .mul),
            0x95 => try self.floatBinop(false, .div),
            0x96 => try self.floatMinMax(false, true),
            0x97 => try self.floatMinMax(false, false),
            0x98 => try self.floatCopysign(false),
            0x99 => try self.floatUnary(true, .abs),
            0x9A => try self.floatUnary(true, .neg),
            0x9B => try self.floatUnary(true, .ceil),
            0x9C => try self.floatUnary(true, .floor),
            0x9D => try self.floatUnary(true, .trunc),
            0x9E => try self.floatUnary(true, .nearest),
            0x9F => try self.floatUnary(true, .sqrt),
            0xA0 => try self.floatBinop(true, .add),
            0xA1 => try self.floatBinop(true, .sub),
            0xA2 => try self.floatBinop(true, .mul),
            0xA3 => try self.floatBinop(true, .div),
            0xA4 => try self.floatMinMax(true, true),
            0xA5 => try self.floatMinMax(true, false),
            0xA6 => try self.floatCopysign(true),
            0xB6 => try self.floatConvert(false),
            0xBB => try self.floatConvert(true),
            0x10, 0x12 => {
                const ty = funcTypeOf(self.inst, ins.imm.u32v) catch {
                    self.failed = true;
                    return;
                };
                for (ty.params) |t| if (!numericType(t)) {
                    self.failed = true;
                    return;
                };
                for (ty.results) |t| if (!numericType(t)) {
                    self.failed = true;
                    return;
                };
                for (ty.params) |_| _ = try self.vpop();
                for (ty.results) |rt| try self.vstack.append(self.alloc, rt);
                if (ins.op == 0x10) {
                    try self.emitCall(ins.imm.u32v, std.math.maxInt(u32), slotsOf(ty.params), slotsOf(ty.results), false);
                } else {
                    self.failed = true;
                }
            },
            0x11, 0x13 => {
                const ci = ins.imm.call_indirect;
                if (ci.type_idx >= self.inst.module.types.len) {
                    self.failed = true;
                    return;
                }
                const td = self.inst.module.types[ci.type_idx];
                if (td.kind != .func) {
                    self.failed = true;
                    return;
                }
                const ft = td.kind.func;
                for (ft.params) |t| if (!numericType(t)) {
                    self.failed = true;
                    return;
                };
                for (ft.results) |t| if (!numericType(t)) {
                    self.failed = true;
                    return;
                };
                for (ft.params) |_| _ = try self.vpop();
                for (ft.results) |rt| try self.vstack.append(self.alloc, rt);
                if (ins.op == 0x11) {
                    try self.emitCall(null, ci.type_idx, slotsOf(ft.params), slotsOf(ft.results), true);
                } else {
                    self.failed = true;
                }
            },
            0xA7, 0xAD => {
                try self.popTo(0);
                try self.e8(0x89);
                try self.e8(0xC0);
                try self.pushFrom(0);
            },
            0xAC => {
                try self.popTo(0);
                try self.e8(0x48);
                try self.e8(0x63);
                try self.e8(0xC0);
                try self.pushFrom(0);
            },
            0xA8 => try self.floatTrunc(false, false, false),
            0xA9 => try self.floatTrunc(false, false, true),
            0xAA => try self.floatTrunc(true, false, false),
            0xAB => try self.floatTrunc(true, false, true),
            0xAE => try self.floatTrunc(false, true, false),
            0xAF => try self.floatTrunc(false, true, true),
            0xB0 => try self.floatTrunc(true, true, false),
            0xB1 => try self.floatTrunc(true, true, true),
            0xB2 => try self.intToFloat(false, false, false),
            0xB3 => try self.intToFloat(false, true, false),
            0xB4 => try self.intToFloat(true, false, false),
            0xB5 => try self.intToFloat(true, true, false),
            0xB7 => try self.intToFloat(false, false, true),
            0xB8 => try self.intToFloat(false, true, true),
            0xB9 => try self.intToFloat(true, false, true),
            0xBA => try self.intToFloat(true, true, true),
            0xBC, 0xBD, 0xBE, 0xBF => {
                try self.popTo(0);
                try self.pushFrom(0);
            },
            0xC0 => {
                try self.popTo(0);
                try self.e8(0x0F);
                try self.e8(0xBE);
                try self.e8(0xC0);
                try self.pushFrom(0);
            },
            0xC1 => {
                try self.popTo(0);
                try self.e8(0x0F);
                try self.e8(0xBF);
                try self.e8(0xC0);
                try self.pushFrom(0);
            },
            0xC2 => {
                try self.popTo(0);
                try self.e8(0x48);
                try self.e8(0x0F);
                try self.e8(0xBE);
                try self.e8(0xC0);
                try self.pushFrom(0);
            },
            0xC3 => {
                try self.popTo(0);
                try self.e8(0x48);
                try self.e8(0x0F);
                try self.e8(0xBF);
                try self.e8(0xC0);
                try self.pushFrom(0);
            },
            0xC4 => {
                try self.popTo(0);
                try self.e8(0x48);
                try self.e8(0x63);
                try self.e8(0xC0);
                try self.pushFrom(0);
            },
            0x200 => {
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.genLoadV128(ins);
            },
            0x20B => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.genStoreV128(ins);
            },
            0x20C => {
                try self.vstack.append(self.alloc, .v128);
                try self.e8(0x48);
                try self.e8(0xB8);
                try self.e64(std.mem.readInt(u64, ins.imm.bytes16[0..8], .little));
                try self.pushFrom(0);
                try self.e8(0x48);
                try self.e8(0xB8);
                try self.e64(std.mem.readInt(u64, ins.imm.bytes16[8..16], .little));
                try self.pushFrom(0);
            },
            0x20F => {
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.splatV128(15);
            },
            0x210 => {
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.splatV128(16);
            },
            0x211 => {
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.splatV128(17);
            },
            0x212 => {
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.splatV128(18);
            },
            0x213 => {
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.splatV128(19);
            },
            0x214 => {
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.splatV128(20);
            },
            0x215, 0x216, 0x218, 0x219, 0x21B, 0x21D, 0x21F, 0x221 => {
                _ = try self.vpop();
                const rt: ValType = switch (ins.op) {
                    0x21D => .i64,
                    0x21F => .f32,
                    0x221 => .f64,
                    else => .i32,
                };
                try self.vstack.append(self.alloc, rt);
                try self.extractLane(ins.op - 0x200, ins.imm.u32v);
            },
            0x217, 0x21A, 0x21C, 0x21E, 0x220, 0x222 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.replaceLane(ins.op - 0x200, ins.imm.u32v);
            },
            0x237 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.eq);
            },
            0x238 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.ne);
            },
            0x239 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.lt_s);
            },
            0x23B => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.gt_s);
            },
            0x23D => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.le_s);
            },
            0x23F => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.ge_s);
            },
            0x2AE => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.add);
            },
            0x2B1 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.sub);
            },
            0x2B5 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.mul);
            },
            0x241...0x246 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdFloatBinop(false, switch (ins.op - 0x241) {
                    0 => .eq,
                    1 => .ne,
                    2 => .lt,
                    3 => .gt,
                    4 => .le,
                    else => .ge,
                });
            },
            0x2E4 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdFloatBinop(false, .add);
            },
            0x2E5 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdFloatBinop(false, .sub);
            },
            0x2E6 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdFloatBinop(false, .mul);
            },
            0x2E7 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdFloatBinop(false, .div);
            },
            0x20D => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdShuffle(ins.imm.bytes16);
            },
            0x20E => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdSwizzle();
            },
            0x24D => {
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdNot();
            },
            0x24E => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.and_);
            },
            0x24F => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.andnot);
            },
            0x250 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.or_);
            },
            0x251 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.xor_);
            },
            0x252 => {
                _ = try self.vpop();
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBitselect();
            },
            0x253 => {
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .i32);
                try self.simdAnyTrue();
            },
            0x263, 0x283, 0x2A3, 0x2C3 => {
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .i32);
                try self.simdAllTrue(switch (ins.op) {
                    0x263 => 0xFFFF,
                    0x283 => 0xFF,
                    0x2A3 => 0xF,
                    else => 0x3,
                });
            },
            0x264, 0x284, 0x2A4, 0x2C4 => {
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .i32);
                try self.simdBitmask();
            },
            0x265, 0x266, 0x285, 0x286 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdNarrow(ins.op == 0x265 or ins.op == 0x285, ins.op >= 0x285);
            },
            0x287, 0x288, 0x289, 0x28A, 0x2A7, 0x2A8, 0x2A9, 0x2AA, 0x2C7, 0x2C8, 0x2C9, 0x2CA => {
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                const src_sz: usize = if (ins.op < 0x290) 1 else if (ins.op < 0x2B0) 2 else 4;
                const high = (ins.op % 4) == 0 or (ins.op % 4) == 2;
                try self.simdExtend(src_sz, high, (ins.op % 4) == 3 or (ins.op % 4) == 0);
            },
            0x26B, 0x28B, 0x2AB, 0x2CB => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                const sz: usize = switch (ins.op) {
                    0x26B => 1,
                    0x28B => 2,
                    0x2AB => 4,
                    else => 8,
                };
                try self.simdShift(sz, .shl);
            },
            0x26C, 0x28C, 0x2AC, 0x2CC => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                const sz: usize = switch (ins.op) {
                    0x26C => 1,
                    0x28C => 2,
                    0x2AC => 4,
                    else => 8,
                };
                try self.simdShift(sz, .shr_s);
            },
            0x26D, 0x28D, 0x2AD, 0x2CD => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                const sz: usize = switch (ins.op) {
                    0x26D => 1,
                    0x28D => 2,
                    0x2AD => 4,
                    else => 8,
                };
                try self.simdShift(sz, .shr_u);
            },
            0x2CE => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.add64);
            },
            0x2D1 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.sub64);
            },
            0x2D6 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.eq64);
            },
            0x2D7 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.ne64);
            },
            0x2D8 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.lt64);
            },
            0x2D9 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.gt64);
            },
            0x2DA => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.le64);
            },
            0x2DB => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdIntBinop(.ge64);
            },
            0x247...0x24C => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdFloatBinop(true, switch (ins.op - 0x247) {
                    0 => .eq,
                    1 => .ne,
                    2 => .lt,
                    3 => .gt,
                    4 => .le,
                    else => .ge,
                });
            },
            0x2F0 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdFloatBinop(true, .add);
            },
            0x2F1 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdFloatBinop(true, .sub);
            },
            0x2F2 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdFloatBinop(true, .mul);
            },
            0x2F3 => {
                _ = try self.vpop();
                _ = try self.vpop();
                try self.vstack.append(self.alloc, .v128);
                try self.simdFloatBinop(true, .div);
            },
            else => self.failed = true,
        }
    }
    fn emitPrologue(self: *Gen) Error!void {
        try self.e8(0x53);
        try self.e8(0x55);
        try self.e8(0x41);
        try self.e8(0x54);
        try self.e8(0x41);
        try self.e8(0x55);
        try self.e8(0x41);
        try self.e8(0x56);
        try self.e8(0x41);
        try self.e8(0x57);
        if (builtin.os.tag == .windows) {
            try self.e8(0x4C);
            try self.e8(0x8B);
            try self.e8(0xE1);
        } else {
            try self.e8(0x4C);
            try self.e8(0x8B);
            try self.e8(0xE7);
        }
        try self.e8(0x49);
        try self.e8(0x8B);
        try self.e8(0x9C);
        try self.e8(0x24);
        try self.e32(@intCast(@offsetOf(JitCtx, "stack")));
        try self.e8(0x49);
        try self.e8(0x8B);
        try self.e8(0xAC);
        try self.e8(0x24);
        try self.e32(@intCast(@offsetOf(JitCtx, "locals")));
        try self.e8(0x4D);
        try self.e8(0x8B);
        try self.e8(0xB4);
        try self.e8(0x24);
        try self.e32(@intCast(@offsetOf(JitCtx, "mem_data")));
        try self.e8(0x4D);
        try self.e8(0x8B);
        try self.e8(0xBC);
        try self.e8(0x24);
        try self.e32(@intCast(@offsetOf(JitCtx, "mem_len")));
        try self.e8(0x49);
        try self.e8(0xC7);
        try self.e8(0xC5);
        try self.e32(0);
    }
    fn emitEpilogue(self: *Gen) Error!void {
        try self.e8(0x4D);
        try self.e8(0x89);
        try self.e8(0xAC);
        try self.e8(0x24);
        try self.e32(@intCast(@offsetOf(JitCtx, "sp")));
        try self.e8(0x41);
        try self.e8(0x5F);
        try self.e8(0x41);
        try self.e8(0x5E);
        try self.e8(0x41);
        try self.e8(0x5D);
        try self.e8(0x41);
        try self.e8(0x5C);
        try self.e8(0x5D);
        try self.e8(0x5B);
        try self.e8(0xC3);
    }
};
const JitCompiled = struct { bytes: []u8, max_h: usize, callbuf: usize };
fn compileJitInner(alloc: std.mem.Allocator, inst: *Instance, w: WasmFunc) !?JitCompiled {
    for (w.ty.params) |t| {
        if (t != .i32 and t != .i64 and t != .f32 and t != .f64 and t != .v128) return null;
    }
    for (w.ty.results) |t| {
        if (t != .i32 and t != .i64 and t != .f32 and t != .f64 and t != .v128) return null;
    }
    for (w.locals) |t| {
        if (t != .i32 and t != .i64 and t != .f32 and t != .f64 and t != .v128) return null;
    }
    const all_locs = try alloc.alloc(ValType, w.ty.params.len + w.locals.len);
    @memcpy(all_locs[0..w.ty.params.len], w.ty.params);
    if (w.locals.len > 0) @memcpy(all_locs[w.ty.params.len..], w.locals);
    const offs = try alloc.alloc(i32, all_locs.len);
    var run_off: i32 = 0;
    for (all_locs, 0..) |t, i| {
        offs[i] = run_off;
        run_off += @intCast(slotCount(t));
    }
    var g = Gen{ .alloc = alloc, .inst = inst, .local_types = all_locs, .local_offs = offs, .func_results = w.ty.results };
    g.trap_oob = try g.newLabel();
    g.trap_div0 = try g.newLabel();
    g.trap_ovf = try g.newLabel();
    g.trap_conv = try g.newLabel();
    g.epilogue = try g.newLabel();
    g.ok_label = try g.newLabel();
    try g.emitPrologue();
    try g.walkSeq(w.body);
    if (g.failed) return null;
    try g.jmpLabel(g.ok_label);
    try g.bind(g.trap_oob);
    try g.e8(0xB8);
    try g.e32(1);
    try g.jmpLabel(g.epilogue);
    try g.bind(g.trap_div0);
    try g.e8(0xB8);
    try g.e32(2);
    try g.jmpLabel(g.epilogue);
    try g.bind(g.trap_ovf);
    try g.e8(0xB8);
    try g.e32(3);
    try g.jmpLabel(g.epilogue);
    try g.bind(g.trap_conv);
    try g.e8(0xB8);
    try g.e32(4);
    try g.jmpLabel(g.epilogue);
    try g.bind(g.ok_label);
    try g.e8(0x31);
    try g.e8(0xC0);
    try g.jmpLabel(g.epilogue);
    try g.bind(g.epilogue);
    try g.emitEpilogue();
    return .{ .bytes = try g.code.toOwnedSlice(alloc), .max_h = g.max_h, .callbuf = @max(g.max_nargs, g.max_nres) };
}
fn allocExec(bytes: []const u8) ?JitFn {
    const len: usize = (bytes.len + 4095) & ~@as(usize, 4095);
    const ptr: [*]u8 = if (builtin.os.tag == .windows) blk: {
        const p = VirtualAlloc(null, len, 0x1000 | 0x2000, 0x40) orelse return null;
        break :blk p;
    } else if (builtin.os.tag == .linux) blk: {
        const prot: std.posix.PROT = @bitCast(@as(u32, 1 | 2 | 4));
        const flags: std.posix.MAP = @bitCast(@as(u32, 0x02 | 0x20));
        const m = std.posix.mmap(null, len, prot, flags, -1, 0) catch return null;
        break :blk m.ptr;
    } else return null;
    @memcpy(ptr[0..bytes.len], bytes);
    const f: JitFn = @ptrCast(@alignCast(ptr));
    return f;
}
fn compileJit(alloc: std.mem.Allocator, inst: *Instance, idx: u32, w: WasmFunc) ?JitFn {
    if (!jitSupported()) return null;
    if (comptime builtin.cpu.arch == .aarch64) {
        const compiled64 = compileA64Inner(alloc, inst, w) catch return null;
        if (compiled64 == null) return null;
        const c64 = compiled64.?;
        inst.jit_stack[idx] = @intCast(c64.max_h);
        inst.jit_callbuf[idx] = @intCast(c64.callbuf);
        return allocExec(c64.bytes);
    }
    const compiled = compileJitInner(alloc, inst, w) catch return null;
    if (compiled == null) return null;
    const c = compiled.?;
    inst.jit_stack[idx] = @intCast(c.max_h);
    inst.jit_callbuf[idx] = @intCast(c.callbuf);
    return allocExec(c.bytes);
}
fn jitCallHelper(ctx: *JitCtx, inst: *Instance, idx: u32) callconv(.c) i64 {
    const alloc = ctx.alloc;
    if (inst.call_depth + inst.jit_depth > 10000) {
        inst.trap_code = 5;
        inst.trap_msg = "call stack exhausted";
        return 5;
    }
    const ty = funcType(inst, idx) orelse {
        inst.trap_code = 6;
        inst.trap_msg = "unknown function";
        return 6;
    };
    if (ctx.expect_type != std.math.maxInt(u32)) {
        if (ctx.expect_type >= inst.module.types.len) {
            inst.trap_code = 6;
            inst.trap_msg = "unknown type";
            return 6;
        }
        const td = inst.module.types[ctx.expect_type];
        if (td.kind != .func or !funcTypeEql(td.kind.func, ty)) {
            inst.trap_code = 6;
            inst.trap_msg = "call_indirect type mismatch";
            return 6;
        }
    }
    const wargs = alloc.alloc(WVal, ty.params.len) catch return 6;
    defer alloc.free(wargs);
    {
        var off: usize = 0;
        for (ty.params, 0..) |pt, i| {
            const slot = ctx.call_args[off];
            wargs[i] = switch (pt) {
                .i32 => WVal.i32v(@bitCast(@as(u32, @intCast(slot & 0xFFFFFFFF)))),
                .i64 => WVal.i64v(@bitCast(slot)),
                .f32 => WVal.f32v(@bitCast(@as(u32, @intCast(slot & 0xFFFFFFFF)))),
                .f64 => WVal.f64v(@bitCast(slot)),
                .v128 => blk: {
                    var b: [16]u8 = undefined;
                    std.mem.writeInt(u64, b[0..8], @bitCast(slot), .little);
                    std.mem.writeInt(u64, b[8..16], @bitCast(ctx.call_args[off + 1]), .little);
                    break :blk WVal.v128v(b);
                },
                else => WVal.zero(pt),
            };
            off += slotCount(pt);
        }
    }
    const results = callFunc(alloc, inst, idx, wargs) catch {
        if (inst.trap_code == 0) inst.trap_code = 6;
        return @intCast(inst.trap_code);
    };
    defer alloc.free(results);
    {
        var off: usize = 0;
        for (ty.results, 0..) |rt, i| {
            switch (rt) {
                .i32 => ctx.call_results[off] = @as(i64, results[i].toI32()),
                .i64 => ctx.call_results[off] = results[i].i,
                .f32 => ctx.call_results[off] = @bitCast(@as(u64, @as(u32, @bitCast(results[i].toF32())))),
                .f64 => ctx.call_results[off] = @bitCast(results[i].f),
                .v128 => {
                    ctx.call_results[off] = @bitCast(std.mem.readInt(u64, results[i].v[0..8], .little));
                    ctx.call_results[off + 1] = @bitCast(std.mem.readInt(u64, results[i].v[8..16], .little));
                },
                else => ctx.call_results[off] = 0,
            }
            off += slotCount(rt);
        }
    }
    return 0;
}
fn runJit(alloc: std.mem.Allocator, inst: *Instance, w: WasmFunc, jf: JitFn, idx: u32, args: []const WVal) Error![]WVal {
    inst.jit_depth += 1;
    defer inst.jit_depth -= 1;
    const nlocals = slotsOf(w.ty.params) + slotsOf(w.locals);
    const locals = try alloc.alloc(i64, nlocals);
    defer alloc.free(locals);
    @memset(locals, 0);
    {
        var off: usize = 0;
        for (w.ty.params, 0..) |pt, i| {
            if (i < args.len) {
                switch (pt) {
                    .i32 => locals[off] = @as(i64, args[i].toI32()),
                    .i64 => locals[off] = args[i].i,
                    .f32 => locals[off] = @bitCast(@as(u64, @as(u32, @bitCast(args[i].toF32())))),
                    .f64 => locals[off] = @bitCast(args[i].f),
                    .v128 => {
                        locals[off] = @bitCast(std.mem.readInt(u64, args[i].v[0..8], .little));
                        locals[off + 1] = @bitCast(std.mem.readInt(u64, args[i].v[8..16], .little));
                    },
                    else => locals[off] = 0,
                }
            }
            off += slotCount(pt);
        }
    }
    const need: usize = @max(@as(usize, inst.jit_stack[idx]), w.ty.results.len) + 1;
    const stack = try alloc.alloc(i64, need);
    defer alloc.free(stack);
    @memset(stack, 0);
    const mem_data: [*]u8 = if (inst.memories.len > 0) inst.memories[0].data.ptr else @ptrCast(locals.ptr);
    const mem_len: u64 = if (inst.memories.len > 0) @intCast(inst.memories[0].data.len) else 0;
    const cb: usize = @max(1, inst.jit_callbuf[idx]);
    const call_args = try alloc.alloc(i64, cb);
    defer alloc.free(call_args);
    @memset(call_args, 0);
    const call_results = try alloc.alloc(i64, cb);
    defer alloc.free(call_results);
    @memset(call_results, 0);
    var ctx = JitCtx{ .locals = locals.ptr, .stack = stack.ptr, .mem_data = mem_data, .mem_len = mem_len, .sp = 0, .call_args = call_args.ptr, .call_results = call_results.ptr, .call_fn = &jitCallHelper, .inst = inst, .expect_type = 0, .alloc = alloc };
    const code = jf(&ctx);
    if (code == 1) {
        inst.trap_code = 1;
        return trap(inst, "out of bounds memory access");
    }
    if (code == 2) {
        inst.trap_code = 2;
        return trap(inst, "integer divide by zero");
    }
    if (code == 3) {
        inst.trap_code = 3;
        return trap(inst, "integer overflow");
    }
    if (code == 4) {
        inst.trap_code = 4;
        return trap(inst, "invalid conversion to integer");
    }
    if (code == 5) {
        inst.trap_code = 5;
        return trap(inst, "call stack exhausted");
    }
    if (code == 6) {
        inst.trap_code = 6;
        return trap(inst, inst.trap_msg);
    }
    if (code != 0) return trap(inst, "wasm trap");
    const arity = w.ty.results.len;
    const results = try alloc.alloc(WVal, arity);
    {
        var pos: usize = ctx.sp - slotsOf(w.ty.results);
        for (w.ty.results, 0..) |rt, i| {
            results[i] = switch (rt) {
                .i32 => WVal.i32v(@bitCast(@as(u32, @intCast(ctx.stack[pos] & 0xFFFFFFFF)))),
                .i64 => WVal.i64v(@bitCast(ctx.stack[pos])),
                .f32 => WVal.f32v(@bitCast(@as(u32, @intCast(ctx.stack[pos] & 0xFFFFFFFF)))),
                .f64 => WVal.f64v(@bitCast(ctx.stack[pos])),
                .v128 => blk: {
                    var b: [16]u8 = undefined;
                    std.mem.writeInt(u64, b[0..8], @bitCast(ctx.stack[pos]), .little);
                    std.mem.writeInt(u64, b[8..16], @bitCast(ctx.stack[pos + 1]), .little);
                    break :blk WVal.v128v(b);
                },
                else => WVal.zero(rt),
            };
            pos += slotCount(rt);
        }
    }
    return results;
}
const A64Block = struct { start_h: usize, start_v: usize, params_slots: usize, results_slots: usize, params_t: []const ValType, results_t: []const ValType, is_loop: bool, start_label: usize, end_label: usize };
const A64Gen = struct {
    alloc: std.mem.Allocator,
    inst: *Instance,
    code: std.ArrayList(u8) = .empty,
    labels: std.ArrayList(JitLabel) = .empty,
    blocks: std.ArrayList(A64Block) = .empty,
    cur_h: usize = 0,
    max_h: usize = 0,
    failed: bool = false,
    trap_oob: usize = 0,
    trap_div0: usize = 0,
    trap_ovf: usize = 0,
    trap_conv: usize = 0,
    epilogue: usize = 0,
    max_nargs: usize = 0,
    max_nres: usize = 0,
    local_types: []ValType = &.{},
    local_offs: []i32 = &.{},
    vstack: std.ArrayList(ValType) = .empty,
    func_results: []const ValType = &.{},

    fn e32(self: *A64Gen, w: u32) Error!void {
        var t: [4]u8 = undefined;
        std.mem.writeInt(u32, &t, w, .little);
        try self.code.appendSlice(self.alloc, &t);
    }
    fn newLabel(self: *A64Gen) Error!usize {
        try self.labels.append(self.alloc, .{ .patches = .empty });
        return self.labels.items.len - 1;
    }
    fn patchWord(self: *A64Gen, is26: bool, id: usize, pp: usize) Error!void {
        if (self.labels.items[id].pos) |target| {
            try self.writePatch(is26, pp, target);
        } else {
            try self.labels.items[id].patches.append(self.alloc, pp);
        }
    }
    fn writePatch(self: *A64Gen, is26: bool, pp: usize, target: usize) Error!void {
        const cur = std.mem.readInt(u32, self.code.items[pp..][0..4], .little);
        const disp64: i64 = @divTrunc(@as(i64, @intCast(target)) - (@as(i64, @intCast(pp)) + 4), 4);
        if (is26) {
            if (disp64 < -(1 << 25) or disp64 >= (1 << 25)) {
                self.failed = true;
                return;
            }
            const masked: u32 = @bitCast(@as(i32, @intCast(disp64)));
            std.mem.writeInt(u32, self.code.items[pp..][0..4], (cur & 0xFC000000) | (masked & 0x03FFFFFF), .little);
        } else {
            if (disp64 < -(1 << 18) or disp64 >= (1 << 18)) {
                self.failed = true;
                return;
            }
            const masked: u32 = @bitCast(@as(i32, @intCast(disp64)));
            std.mem.writeInt(u32, self.code.items[pp..][0..4], (cur & 0xFFF0001F) | ((masked & 0x7FFFF) << 5), .little);
        }
    }
    fn bind(self: *A64Gen, id: usize) Error!void {
        const target = self.code.items.len;
        self.labels.items[id].pos = target;
        const patches = self.labels.items[id].patches.items;
        for (patches) |pp| {
            const cur = std.mem.readInt(u32, self.code.items[pp..][0..4], .little);
            try self.writePatch((cur & 0xFC000000) == 0x14000000, pp, target);
        }
    }
    fn jmpLabel(self: *A64Gen, id: usize) Error!void {
        const pp = self.code.items.len;
        try self.e32(0x14000000);
        try self.patchWord(true, id, pp);
    }
    fn bcondLabel(self: *A64Gen, cond: u32, id: usize) Error!void {
        const pp = self.code.items.len;
        try self.e32(0x54000000 | cond);
        try self.patchWord(false, id, pp);
    }
    fn cbLabel(self: *A64Gen, nonzero: bool, reg: u32, id: usize) Error!void {
        const pp = self.code.items.len;
        try self.e32((if (nonzero) @as(u32, 0xB5000000) else @as(u32, 0xB4000000)) | reg);
        try self.patchWord(false, id, pp);
    }
    fn wAddReg(sf: bool, rd: u32, rn: u32, rm: u32) u32 {
        return (if (sf) @as(u32, 0x8B000000) else @as(u32, 0x0B000000)) | (rm << 16) | (rn << 5) | rd;
    }
    fn wSubReg(sf: bool, rd: u32, rn: u32, rm: u32) u32 {
        return (if (sf) @as(u32, 0xCB000000) else @as(u32, 0x4B000000)) | (rm << 16) | (rn << 5) | rd;
    }
    fn wMul(sf: bool, rd: u32, rn: u32, rm: u32) u32 {
        return (if (sf) @as(u32, 0x9B000000) else @as(u32, 0x1B000000)) | (rm << 16) | (31 << 10) | (rn << 5) | rd;
    }
    fn wMsub(sf: bool, rd: u32, rn: u32, rm: u32, ra: u32) u32 {
        return (if (sf) @as(u32, 0x9B000000) else @as(u32, 0x1B000000)) | (1 << 15) | (rm << 16) | (ra << 10) | (rn << 5) | rd;
    }
    fn wDiv(sf: bool, signed: bool, rd: u32, rn: u32, rm: u32) u32 {
        return (if (sf) @as(u32, 0x9AC00000) else @as(u32, 0x1AC00000)) | (if (signed) @as(u32, 0xC00) else @as(u32, 0x800)) | (rm << 16) | (rn << 5) | rd;
    }
    fn wShiftVar(sf: bool, opc: u32, rd: u32, rn: u32, rm: u32) u32 {
        return (if (sf) @as(u32, 0x9AC00000) else @as(u32, 0x1AC00000)) | (opc << 10) | (rm << 16) | (rn << 5) | rd;
    }
    fn wCmpReg(sf: bool, rn: u32, rm: u32) u32 {
        return (if (sf) @as(u32, 0xEB000000) else @as(u32, 0x6B000000)) | (rm << 16) | (rn << 5) | 31;
    }
    fn movImm64(self: *A64Gen, rd: u32, v: u64) Error!void {
        try self.e32(0xD2800000 | (@as(u32, @intCast(v & 0xFFFF)) << 5) | rd);
        if ((v >> 16) & 0xFFFF != 0) try self.e32(0xF2A00000 | (@as(u32, @intCast((v >> 16) & 0xFFFF)) << 5) | rd);
        if ((v >> 32) & 0xFFFF != 0) try self.e32(0xF2C00000 | (@as(u32, @intCast((v >> 32) & 0xFFFF)) << 5) | rd);
        if ((v >> 48) & 0xFFFF != 0) try self.e32(0xF2E00000 | (@as(u32, @intCast((v >> 48) & 0xFFFF)) << 5) | rd);
    }
    fn movImm32(self: *A64Gen, rd: u32, v: u32) Error!void {
        try self.e32(0x52800000 | ((v & 0xFFFF) << 5) | rd);
        if ((v >> 16) & 0xFFFF != 0) try self.e32(0x72A00000 | (((v >> 16) & 0xFFFF) << 5) | rd);
    }
    fn addImm(self: *A64Gen, rd: u32, rn: u32, imm: u32) Error!void {
        if (imm <= 4095) {
            try self.e32(0x91000000 | (imm << 10) | (rn << 5) | rd);
        } else {
            try self.movImm64(27, imm);
            try self.e32(wAddReg(true, rd, rn, 27));
        }
    }
    fn subImm(self: *A64Gen, rd: u32, rn: u32, imm: u32) Error!void {
        if (imm <= 4095) {
            try self.e32(0xD1000000 | (imm << 10) | (rn << 5) | rd);
        } else {
            try self.movImm64(27, imm);
            try self.e32(wSubReg(true, rd, rn, 27));
        }
    }
    fn cmpImm(self: *A64Gen, rn: u32, imm: u32) Error!void {
        if (imm <= 4095) {
            try self.e32(0xF1000000 | (imm << 10) | (rn << 5) | 31);
        } else {
            try self.movImm64(27, imm);
            try self.e32(wCmpReg(true, rn, 27));
        }
    }
    fn addrSlot(self: *A64Gen, disp: i32) Error!void {
        try self.e32(0x8B000000 | (22 << 16) | (3 << 10) | (19 << 5) | 24);
        if (disp > 0) {
            try self.addImm(24, 24, @intCast(disp));
        } else if (disp < 0) {
            try self.subImm(24, 24, @intCast(-@as(i64, disp)));
        }
    }
    fn loadSlot(self: *A64Gen, reg: u32, disp: i32) Error!void {
        try self.addrSlot(disp);
        try self.e32(0xF9400000 | (24 << 5) | reg);
    }
    fn storeSlot(self: *A64Gen, reg: u32, disp: i32) Error!void {
        try self.addrSlot(disp);
        try self.e32(0xF9000000 | (24 << 5) | reg);
    }
    fn popTo(self: *A64Gen, reg: u32) Error!void {
        try self.subImm(22, 22, 1);
        try self.loadSlot(reg, 0);
        self.cur_h -= 1;
    }
    fn pushFrom(self: *A64Gen, reg: u32) Error!void {
        try self.storeSlot(reg, 0);
        try self.addImm(22, 22, 1);
        self.cur_h += 1;
        if (self.cur_h > self.max_h) self.max_h = self.cur_h;
    }
    fn loadLocal(self: *A64Gen, reg: u32, slot: u32) Error!void {
        const off: u32 = slot * 8;
        if (off <= 32760) {
            try self.e32(0xF9400000 | ((off / 8) << 10) | (20 << 5) | reg);
        } else {
            try self.movImm64(24, off);
            try self.e32(wAddReg(true, 24, 20, 24));
            try self.e32(0xF9400000 | (24 << 5) | reg);
        }
    }
    fn storeLocal(self: *A64Gen, reg: u32, slot: u32) Error!void {
        const off: u32 = slot * 8;
        if (off <= 32760) {
            try self.e32(0xF9000000 | ((off / 8) << 10) | (20 << 5) | reg);
        } else {
            try self.movImm64(24, off);
            try self.e32(wAddReg(true, 24, 20, 24));
            try self.e32(0xF9000000 | (24 << 5) | reg);
        }
    }
    fn emitBr(self: *A64Gen, depth: u32) Error!void {
        const t = self.blocks.items[self.blocks.items.len - 1 - depth];
        const k = if (t.is_loop) t.params_slots else t.results_slots;
        if (k > self.cur_h) {
            self.failed = true;
            return;
        }
        const dest_h = if (t.is_loop) t.start_h else t.start_h - t.params_slots;
        for (0..k) |i| {
            try self.loadSlot(23, @intCast((@as(i64, @intCast(i)) - @as(i64, @intCast(k))) * 8));
            try self.storeSlot(23, @intCast((dest_h + i) * 8));
        }
        try self.movImm64(22, @intCast(dest_h + k));
        self.cur_h = dest_h + k;
        if (t.is_loop) {
            try self.vstackSetA(t.start_v, t.params_t);
        } else {
            try self.vstackSetA(t.start_v - t.params_t.len + t.results_t.len, t.results_t);
        }
        try self.jmpLabel(if (t.is_loop) t.start_label else t.end_label);
    }
    fn vstackSetA(self: *A64Gen, target_len: usize, top_types: []const ValType) Error!void {
        if (target_len < top_types.len) {
            self.failed = true;
            return;
        }
        while (self.vstack.items.len < target_len) try self.vstack.append(self.alloc, .i32);
        self.vstack.items.len = target_len;
        for (top_types, 0..) |t, i| self.vstack.items[target_len - top_types.len + i] = t;
    }
    fn vpopA(self: *A64Gen) Error!ValType {
        if (self.vstack.items.len == 0) {
            self.failed = true;
            return .i32;
        }
        return self.vstack.pop().?;
    }
    fn applySigA(self: *A64Gen, ins: Instr) Error!void {
        var pops: []const ValType = &.{};
        var pushes: []const ValType = &.{};
        switch (ins.op) {
            0x41 => pushes = &BT_I32,
            0x42 => pushes = &BT_I64,
            0x43 => pushes = &BT_F32,
            0x44 => pushes = &BT_F64,
            0x45 => {
                pops = &BT_I32;
                pushes = &BT_I32;
            },
            0x46...0x4F => {
                pops = &TT_2I32;
                pushes = &BT_I32;
            },
            0x50 => {
                pops = &BT_I64;
                pushes = &BT_I32;
            },
            0x51...0x5A => {
                pops = &TT_2I64;
                pushes = &BT_I32;
            },
            0x5B...0x60 => {
                pops = &TT_2F32;
                pushes = &BT_I32;
            },
            0x61...0x66 => {
                pops = &TT_2F64;
                pushes = &BT_I32;
            },
            0x67...0x69 => {
                pops = &BT_I32;
                pushes = &BT_I32;
            },
            0x6A...0x78 => {
                pops = &TT_2I32;
                pushes = &BT_I32;
            },
            0x79...0x7B => {
                pops = &BT_I64;
                pushes = &BT_I64;
            },
            0x7C...0x8A => {
                pops = &TT_2I64;
                pushes = &BT_I64;
            },
            0x8B...0x91 => {
                pops = &BT_F32;
                pushes = &BT_F32;
            },
            0x92...0x98 => {
                pops = &TT_2F32;
                pushes = &BT_F32;
            },
            0x99...0x9F => {
                pops = &BT_F64;
                pushes = &BT_F64;
            },
            0xA0...0xA6 => {
                pops = &TT_2F64;
                pushes = &BT_F64;
            },
            0xA7 => {
                pops = &BT_I64;
                pushes = &BT_I32;
            },
            0xA8, 0xA9 => {
                pops = &BT_F32;
                pushes = &BT_I32;
            },
            0xAA, 0xAB => {
                pops = &BT_F64;
                pushes = &BT_I32;
            },
            0xAC, 0xAD => {
                pops = &BT_I32;
                pushes = &BT_I64;
            },
            0xAE, 0xAF => {
                pops = &BT_F32;
                pushes = &BT_I64;
            },
            0xB0, 0xB1 => {
                pops = &BT_F64;
                pushes = &BT_I64;
            },
            0xB2, 0xB3 => {
                pops = &BT_I32;
                pushes = &BT_F32;
            },
            0xB4, 0xB5 => {
                pops = &BT_I64;
                pushes = &BT_F32;
            },
            0xB6 => {
                pops = &BT_F64;
                pushes = &BT_F32;
            },
            0xB7, 0xB8 => {
                pops = &BT_I32;
                pushes = &BT_F64;
            },
            0xB9, 0xBA => {
                pops = &BT_I64;
                pushes = &BT_F64;
            },
            0xBB => {
                pops = &BT_F32;
                pushes = &BT_F64;
            },
            0xBC => {
                pops = &BT_F32;
                pushes = &BT_I32;
            },
            0xBD => {
                pops = &BT_F64;
                pushes = &BT_I64;
            },
            0xBE => {
                pops = &BT_I32;
                pushes = &BT_F32;
            },
            0xBF => {
                pops = &BT_I64;
                pushes = &BT_F64;
            },
            0xC0, 0xC1 => {
                pops = &BT_I32;
                pushes = &BT_I32;
            },
            0xC2, 0xC3, 0xC4 => {
                pops = &BT_I64;
                pushes = &BT_I64;
            },
            0x28, 0x2C, 0x2D, 0x2E, 0x2F => {
                pops = &BT_I32;
                pushes = &BT_I32;
            },
            0x29, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35 => {
                pops = &BT_I32;
                pushes = &BT_I64;
            },
            0x2A => {
                pops = &BT_I32;
                pushes = &BT_F32;
            },
            0x2B => {
                pops = &BT_I32;
                pushes = &BT_F64;
            },
            0x36, 0x3A, 0x3B => pops = &TT_2I32,
            0x37, 0x3C, 0x3D, 0x3E => pops = &TT_I32I64,
            0x38 => pops = &TT_I32F32,
            0x39 => pops = &TT_I32F64,
            else => {},
        }
        for (pops) |_| _ = try self.vpopA();
        for (pushes) |t| try self.vstack.append(self.alloc, t);
    }
    fn popV128IntoA(self: *A64Gen, vreg: u32) Error!void {
        try self.addrSlot(-16);
        try self.e32(0x3DC00000 | (24 << 5) | vreg);
        try self.subImm(22, 22, 2);
        self.cur_h -= 2;
    }
    fn pushV128FromA(self: *A64Gen, vreg: u32) Error!void {
        try self.addrSlot(0);
        try self.e32(0x3D800000 | (24 << 5) | vreg);
        try self.addImm(22, 22, 2);
        self.cur_h += 2;
        if (self.cur_h > self.max_h) self.max_h = self.cur_h;
    }
    fn simdBinopA(self: *A64Gen, base: u32, swap: bool, invert: bool) Error!void {
        try self.popV128IntoA(0);
        try self.e32(0x4EA01C00 | (0 << 16) | (0 << 5) | 1);
        try self.popV128IntoA(0);
        if (swap) {
            try self.e32(base | (0 << 16) | (1 << 5) | 0);
        } else {
            try self.e32(base | (1 << 16) | (0 << 5) | 0);
        }
        if (invert) {
            try self.movImm64(23, 0xFFFFFFFFFFFFFFFF);
            try self.e32(0x4E080C00 | (23 << 5) | 1);
            try self.e32(0x6E201C00 | (1 << 16) | (0 << 5) | 0);
        }
        try self.pushV128FromA(0);
    }
    fn divOp(self: *A64Gen, sf: bool, signed: bool, is_rem: bool) Error!void {
        try self.popTo(24);
        try self.popTo(23);
        try self.cbLabel(false, 24, self.trap_div0);
        var doneL: usize = 0;
        if (signed) {
            const okL = try self.newLabel();
            if (sf) {
                try self.movImm64(27, 0x8000000000000000);
            } else {
                try self.movImm32(27, 0x80000000);
            }
            try self.e32(wCmpReg(sf, 23, 27));
            try self.bcondLabel(1, okL);
            if (sf) {
                try self.e32(0x92800000 | 27);
            } else {
                try self.e32(0x52800000 | (1 << 5) | 27);
                try self.e32(wSubReg(false, 27, 31, 27));
            }
            try self.e32(wCmpReg(sf, 24, 27));
            try self.bcondLabel(1, okL);
            if (is_rem) {
                doneL = try self.newLabel();
                try self.e32(0xAA000000 | (31 << 16) | (31 << 5) | 23);
                try self.movImm64(27, 0);
                try self.jmpLabel(doneL);
            } else {
                try self.jmpLabel(self.trap_ovf);
            }
            try self.bind(okL);
        }
        if (is_rem) {
            try self.e32(0xAA000000 | (23 << 16) | (31 << 5) | 27);
            try self.e32(wDiv(sf, signed, 23, 23, 24));
            try self.e32(wMsub(sf, 23, 27, 24, 23));
        } else {
            try self.e32(wDiv(sf, signed, 23, 23, 24));
        }
        if (doneL != 0) try self.bind(doneL);
        try self.pushFrom(23);
    }
    fn emitCallA64(self: *A64Gen, direct_idx: ?u32, expect_type: u32, nargs: usize, nres: usize, index_on_top: bool) Error!void {
        if (nargs > self.max_nargs) self.max_nargs = nargs;
        if (nres > self.max_nres) self.max_nres = nres;
        if (nargs > 512 or nres > 512) {
            self.failed = true;
            return;
        }
        const base_disp: i64 = if (index_on_top) -1 else 0;
        if (nargs > 0) {
            try self.e32(0xF9400000 | ((@offsetOf(JitCtx, "call_args") / 8) << 10) | (21 << 5) | 24);
            for (0..nargs) |i| {
                try self.loadSlot(23, @intCast((@as(i64, @intCast(i)) - @as(i64, @intCast(nargs)) + base_disp) * 8));
                try self.e32(0xF9000000 | (@as(u32, @intCast(i)) << 10) | (24 << 5) | 23);
            }
        }
        if (index_on_top) try self.popTo(23);
        try self.subImm(22, 22, @intCast(nargs));
        self.cur_h -= nargs;
        try self.movImm64(24, expect_type);
        try self.e32(0xF9000000 | ((@offsetOf(JitCtx, "expect_type") / 8) << 10) | (21 << 5) | 24);
        try self.e32(0xF9400000 | ((@offsetOf(JitCtx, "inst") / 8) << 10) | (21 << 5) | 1);
        if (direct_idx) |di| {
            try self.movImm64(2, di);
        } else {
            try self.e32(0xAA000000 | (23 << 16) | (31 << 5) | 2);
        }
        try self.e32(0xAA000000 | (21 << 16) | (31 << 5) | 0);
        try self.subImm(31, 31, 8);
        try self.e32(0xF9400000 | ((@offsetOf(JitCtx, "call_fn") / 8) << 10) | (21 << 5) | 27);
        try self.e32(0xD63F0000 | (27 << 5));
        try self.addImm(31, 31, 8);
        const okL = try self.newLabel();
        try self.cbLabel(false, 0, okL);
        try self.jmpLabel(self.epilogue);
        try self.bind(okL);
        if (nres > 0) {
            try self.e32(0xF9400000 | ((@offsetOf(JitCtx, "call_results") / 8) << 10) | (21 << 5) | 24);
            for (0..nres) |i| {
                try self.e32(0xF9400000 | (@as(u32, @intCast(i)) << 10) | (24 << 5) | 23);
                try self.pushFrom(23);
            }
        }
    }
    fn pushManualA(self: *A64Gen, reg: u32) Error!void {
        try self.storeSlot(reg, 0);
        try self.addImm(22, 22, 1);
        self.cur_h += 1;
        if (self.cur_h > self.max_h) self.max_h = self.cur_h;
    }
    fn fmovToS0(self: *A64Gen, rn: u32) Error!void {
        try self.e32(0x1E270000 | (rn << 5) | 0);
    }
    fn fmovToD0(self: *A64Gen, rn: u32) Error!void {
        try self.e32(0x9E670000 | (rn << 5) | 0);
    }
    fn fmovFromS0(self: *A64Gen, rd: u32) Error!void {
        try self.e32(0x1E260000 | rd);
    }
    fn fmovFromD0(self: *A64Gen, rd: u32) Error!void {
        try self.e32(0x9E660000 | rd);
    }
    fn floatBinopA(self: *A64Gen, is64d: bool, kind: enum { add, sub, mul, div }) Error!void {
        try self.popTo(24);
        try self.popTo(23);
        if (is64d) {
            try self.fmovToD0(23);
            try self.e32(0x9E670000 | (24 << 5) | 1);
        } else {
            try self.fmovToS0(23);
            try self.e32(0x1E270000 | (24 << 5) | 1);
        }
        const base: u32 = switch (kind) {
            .add => if (is64d) @as(u32, 0x1E602800) else @as(u32, 0x1E202800),
            .sub => if (is64d) @as(u32, 0x1E603800) else @as(u32, 0x1E203800),
            .mul => if (is64d) @as(u32, 0x1E600800) else @as(u32, 0x1E200800),
            .div => if (is64d) @as(u32, 0x1E601800) else @as(u32, 0x1E201800),
        };
        try self.e32(base | (1 << 16));
        if (is64d) {
            try self.fmovFromD0(23);
        } else {
            try self.fmovFromS0(23);
        }
        try self.pushFrom(23);
    }
    fn floatMinMaxA(self: *A64Gen, is64d: bool, is_min: bool) Error!void {
        try self.popTo(24);
        try self.popTo(23);
        if (is64d) {
            try self.fmovToD0(23);
            try self.e32(0x9E670000 | (24 << 5) | 1);
        } else {
            try self.fmovToS0(23);
            try self.e32(0x1E270000 | (24 << 5) | 1);
        }
        try self.e32((if (is64d) @as(u32, 0x1E602000) else @as(u32, 0x1E202000)) | (1 << 16));
        const nanL = try self.newLabel();
        const normL = try self.newLabel();
        const endL = try self.newLabel();
        try self.bcondLabel(6, nanL);
        try self.bcondLabel(1, normL);
        if (is64d) {
            try self.fmovFromD0(23);
            try self.e32(0x9E660000 | (1 << 5) | 24);
        } else {
            try self.fmovFromS0(23);
            try self.e32(0x1E260000 | (1 << 5) | 24);
        }
        try self.e32((if (is_min) @as(u32, 0xAA000000) else @as(u32, 0x8A000000)) | (24 << 16) | (23 << 5) | 23);
        try self.jmpLabel(endL);
        try self.bind(normL);
        try self.e32((if (is64d) (if (is_min) @as(u32, 0x1E605800) else @as(u32, 0x1E604800)) else (if (is_min) @as(u32, 0x1E205800) else @as(u32, 0x1E204800))) | (1 << 16));
        if (is64d) {
            try self.fmovFromD0(23);
        } else {
            try self.fmovFromS0(23);
        }
        try self.jmpLabel(endL);
        try self.bind(nanL);
        try self.movImm64(23, if (is64d) 0x7FF8000000000000 else 0x7FC00000);
        try self.bind(endL);
        try self.pushManualA(23);
    }
    fn floatCmpA(self: *A64Gen, is64d: bool, idx: u32) Error!void {
        try self.popTo(24);
        try self.popTo(23);
        if (is64d) {
            try self.fmovToD0(23);
            try self.e32(0x9E670000 | (24 << 5) | 1);
        } else {
            try self.fmovToS0(23);
            try self.e32(0x1E270000 | (24 << 5) | 1);
        }
        try self.e32((if (is64d) @as(u32, 0x1E602000) else @as(u32, 0x1E202000)) | (1 << 16));
        const nanL = try self.newLabel();
        const endL = try self.newLabel();
        try self.bcondLabel(6, nanL);
        const invs = [_]u32{ 1, 0, 10, 9, 12, 11 };
        try self.e32(0x9A800400 | (31 << 16) | (invs[idx] << 12) | (31 << 5) | 23);
        try self.jmpLabel(endL);
        try self.bind(nanL);
        try self.movImm64(23, if (idx == 1) 1 else 0);
        try self.bind(endL);
        try self.pushManualA(23);
    }
    fn floatUnaryA(self: *A64Gen, is64d: bool, kind: enum { abs, neg, sqrt, ceil, floor, trunc, nearest }) Error!void {
        if (kind == .abs or kind == .neg) {
            try self.popTo(23);
            if (is64d) {
                try self.movImm64(24, if (kind == .abs) 0x7FFFFFFFFFFFFFFF else 0x8000000000000000);
                try self.e32((if (kind == .abs) @as(u32, 0x8A000000) else @as(u32, 0xCA000000)) | (24 << 16) | (23 << 5) | 23);
            } else {
                try self.movImm32(24, if (kind == .abs) 0x7FFFFFFF else 0x80000000);
                try self.e32((if (kind == .abs) @as(u32, 0x0A000000) else @as(u32, 0x4A000000)) | (24 << 16) | (23 << 5) | 23);
            }
            try self.pushFrom(23);
            return;
        }
        try self.popTo(23);
        if (is64d) {
            try self.fmovToD0(23);
        } else {
            try self.fmovToS0(23);
        }
        const op9: u32 = switch (kind) {
            .sqrt => 28,
            .ceil => 76,
            .floor => 84,
            .trunc => 92,
            .nearest => 68,
            else => 0,
        };
        try self.e32((if (is64d) @as(u32, 0x1E600000) else @as(u32, 0x1E200000)) | (op9 << 12));
        if (is64d) {
            try self.fmovFromD0(23);
        } else {
            try self.fmovFromS0(23);
        }
        try self.pushFrom(23);
    }
    fn floatCopysignA(self: *A64Gen, is64d: bool) Error!void {
        try self.popTo(24);
        try self.popTo(23);
        if (is64d) {
            try self.movImm64(27, 0x7FFFFFFFFFFFFFFF);
            try self.e32(0x8A000000 | (27 << 16) | (23 << 5) | 23);
            try self.movImm64(27, 0x8000000000000000);
            try self.e32(0x8A000000 | (27 << 16) | (24 << 5) | 24);
        } else {
            try self.movImm32(27, 0x7FFFFFFF);
            try self.e32(0x0A000000 | (27 << 16) | (23 << 5) | 23);
            try self.movImm32(27, 0x80000000);
            try self.e32(0x0A000000 | (27 << 16) | (24 << 5) | 24);
        }
        try self.e32((if (is64d) @as(u32, 0xAA000000) else @as(u32, 0x2A000000)) | (24 << 16) | (23 << 5) | 23);
        try self.pushFrom(23);
    }
    fn floatTruncA(self: *A64Gen, src64: bool, dst64: bool, unsigned: bool) Error!void {
        try self.popTo(23);
        if (src64) {
            try self.fmovToD0(23);
        } else {
            try self.fmovToS0(23);
            try self.e32(0x1E20C000);
        }
        const lo: f64 = if (!dst64 and !unsigned) -2147483649.0 else if (!unsigned) -9223372036854775809.0 else -1.0;
        const hi: f64 = if (!dst64 and !unsigned) 2147483648.0 else if (!dst64) 4294967296.0 else if (!unsigned) 9223372036854775808.0 else 18446744073709551616.0;
        const ok1 = try self.newLabel();
        const ok2 = try self.newLabel();
        try self.movImm64(24, @bitCast(lo));
        try self.e32(0x9E670000 | (24 << 5) | 1);
        try self.e32(0x1E602000 | (1 << 16));
        try self.bcondLabel(8, ok1);
        try self.jmpLabel(self.trap_conv);
        try self.bind(ok1);
        try self.movImm64(24, @bitCast(hi));
        try self.e32(0x9E670000 | (24 << 5) | 1);
        try self.e32(0x1E602000 | (1 << 16));
        try self.bcondLabel(3, ok2);
        try self.jmpLabel(self.trap_conv);
        try self.bind(ok2);
        if (!unsigned) {
            try self.e32((if (dst64) @as(u32, 0x9E780000) else @as(u32, 0x1E780000)) | 23);
        } else if (!dst64) {
            try self.e32(0x9E790000 | 23);
        } else {
            const small = try self.newLabel();
            const done = try self.newLabel();
            try self.movImm64(24, @bitCast(@as(f64, 9223372036854775808.0)));
            try self.e32(0x9E670000 | (24 << 5) | 1);
            try self.e32(0x1E602000 | (1 << 16));
            try self.bcondLabel(3, small);
            try self.e32(0x1E603800 | (1 << 16));
            try self.e32(0x9E790000 | 23);
            try self.movImm64(24, 0x8000000000000000);
            try self.e32(0xAA000000 | (24 << 16) | (23 << 5) | 23);
            try self.jmpLabel(done);
            try self.bind(small);
            try self.e32(0x9E790000 | 23);
            try self.bind(done);
        }
        try self.pushFrom(23);
    }
    fn intToFloatA(self: *A64Gen, src64: bool, unsigned: bool, dst64: bool) Error!void {
        try self.popTo(23);
        if (unsigned and src64) {
            const bigL = try self.newLabel();
            const doneL = try self.newLabel();
            try self.cmpImm(23, 0);
            try self.bcondLabel(4, bigL);
            try self.e32((if (dst64) @as(u32, 0x9E620000) else @as(u32, 0x9E220000)) | (23 << 5) | 0);
            try self.jmpLabel(doneL);
            try self.bind(bigL);
            try self.e32(0xD3400000 | (1 << 16) | (63 << 10) | (23 << 5) | 23);
            try self.e32((if (dst64) @as(u32, 0x9E620000) else @as(u32, 0x9E220000)) | (23 << 5) | 0);
            try self.e32((if (dst64) @as(u32, 0x1E602800) else @as(u32, 0x1E202800)) | (0 << 16) | (0 << 5) | 0);
            try self.bind(doneL);
        } else {
            const base: u32 = if (!unsigned) (if (dst64) (if (src64) @as(u32, 0x9E620000) else @as(u32, 0x1E620000)) else (if (src64) @as(u32, 0x9E220000) else @as(u32, 0x1E220000))) else (if (dst64) (if (src64) @as(u32, 0x9E630000) else @as(u32, 0x1E630000)) else (if (src64) @as(u32, 0x9E230000) else @as(u32, 0x1E230000)));
            try self.e32(base | (23 << 5) | 0);
        }
        if (dst64) {
            try self.fmovFromD0(23);
        } else {
            try self.fmovFromS0(23);
        }
        try self.pushFrom(23);
    }
    fn simdSplatA(self: *A64Gen, sub: u32) Error!void {
        try self.popTo(23);
        switch (sub) {
            15 => {
                try self.movImm32(24, 0xFF);
                try self.e32(0x0A000000 | (24 << 16) | (23 << 5) | 23);
                try self.movImm64(24, 0x0101010101010101);
                try self.e32(wMul(true, 23, 23, 24));
            },
            16 => {
                try self.movImm32(24, 0xFFFF);
                try self.e32(0x0A000000 | (24 << 16) | (23 << 5) | 23);
                try self.movImm64(24, 0x0001000100010001);
                try self.e32(wMul(true, 23, 23, 24));
            },
            17, 19 => {
                try self.e32(0x2A000000 | (23 << 16) | (31 << 5) | 23);
                try self.movImm64(24, 0x0000000100000001);
                try self.e32(wMul(true, 23, 23, 24));
            },
            else => {},
        }
        try self.pushFrom(23);
        try self.pushFrom(23);
    }
    fn simdExtractA(self: *A64Gen, sub: u32, lane: u32) Error!void {
        const sz: usize = switch (sub) {
            21, 22 => 1,
            24, 25 => 2,
            29, 33 => 8,
            else => 4,
        };
        const sign = sub == 21 or sub == 24 or sub == 29;
        try self.addrSlot(@intCast(-16 + @as(i64, @intCast(lane * sz))));
        const base: u32 = switch (sz) {
            8 => 0xF9400000,
            4 => if (sign) @as(u32, 0xB9800000) else @as(u32, 0xB9400000),
            2 => if (sign) @as(u32, 0x79800000) else @as(u32, 0x79400000),
            else => if (sign) @as(u32, 0x39800000) else @as(u32, 0x39400000),
        };
        try self.e32(base | (24 << 5) | 23);
        try self.subImm(22, 22, 2);
        self.cur_h -= 2;
        try self.pushFrom(23);
    }
    fn simdReplaceA(self: *A64Gen, sub: u32, lane: u32) Error!void {
        try self.popTo(23);
        const sz: usize = switch (sub) {
            23 => 1,
            26 => 2,
            30, 34 => 8,
            else => 4,
        };
        try self.addrSlot(@intCast(-16 + @as(i64, @intCast(lane * sz))));
        const base: u32 = switch (sz) {
            8 => 0xF9000000,
            4 => 0xB9000000,
            2 => 0x79000000,
            else => 0x39000000,
        };
        try self.e32(base | (24 << 5) | 23);
    }
    fn genLoadV128A(self: *A64Gen, ins: Instr) Error!void {
        const ma = ins.imm.memarg;
        if (ma.mem_idx != 0 or ma.offset > 0x7FFFFFFF) {
            self.failed = true;
            return;
        }
        try self.popTo(23);
        if (ma.offset != 0) try self.addImm(23, 23, @intCast(ma.offset));
        try self.addImm(24, 23, 16);
        try self.e32(wCmpReg(true, 24, 26));
        try self.bcondLabel(2, self.trap_oob);
        try self.e32(wAddReg(true, 23, 25, 23));
        try self.e32(0x3DC00000 | (23 << 5) | 0);
        try self.pushV128FromA(0);
    }
    fn genStoreV128A(self: *A64Gen, ins: Instr) Error!void {
        const ma = ins.imm.memarg;
        if (ma.mem_idx != 0 or ma.offset > 0x7FFFFFFF) {
            self.failed = true;
            return;
        }
        try self.popV128IntoA(0);
        try self.popTo(23);
        if (ma.offset != 0) try self.addImm(23, 23, @intCast(ma.offset));
        try self.addImm(24, 23, 16);
        try self.e32(wCmpReg(true, 24, 26));
        try self.bcondLabel(2, self.trap_oob);
        try self.e32(wAddReg(true, 23, 25, 23));
        try self.e32(0x3D800000 | (23 << 5) | 0);
    }
    fn simdShuffleA(self: *A64Gen) Error!void {
        try self.popV128IntoA(2);
        try self.popV128IntoA(1);
        try self.popV128IntoA(0);
        try self.e32(0x4E022000);
        try self.pushV128FromA(0);
    }
    fn simdSwizzleA(self: *A64Gen) Error!void {
        try self.popV128IntoA(2);
        try self.popV128IntoA(0);
        try self.e32(0x4E020000);
        try self.pushV128FromA(0);
    }
    fn simdNotA(self: *A64Gen) Error!void {
        try self.popV128IntoA(0);
        try self.movImm64(23, 0xFFFFFFFFFFFFFFFF);
        try self.e32(0x4E080C00 | (23 << 5) | 1);
        try self.e32(0x6E201C00 | (1 << 16) | (0 << 5) | 0);
        try self.pushV128FromA(0);
    }
    fn simdBitselectA(self: *A64Gen) Error!void {
        try self.popV128IntoA(2);
        try self.popV128IntoA(1);
        try self.popV128IntoA(0);
        try self.e32(0x4E201C00 | (2 << 16) | (0 << 5) | 0);
        try self.e32(0x4E601C00 | (2 << 16) | (1 << 5) | 1);
        try self.e32(0x4EA01C00 | (1 << 16) | (0 << 5) | 0);
        try self.pushV128FromA(0);
    }
    fn simdAnyTrueA(self: *A64Gen) Error!void {
        try self.popV128IntoA(0);
        try self.e32(0x4E083C00 | 23);
        try self.e32(0x4E183C00 | (24 << 5) | 24);
        try self.e32(0xAA000000 | (24 << 16) | (23 << 5) | 23);
        try self.cmpImm(23, 0);
        try self.e32(0x9A800400 | (31 << 16) | (31 << 5) | 23);
        try self.pushFrom(23);
    }
    fn simdBitmaskCoreA(self: *A64Gen, sz: usize) Error!void {
        try self.movImm64(27, 0);
        const lanes = 16 / sz;
        for (0..lanes) |lane| {
            try self.addrSlot(@intCast(-16 + @as(i64, @intCast(lane * sz))));
            const lbase: u32 = switch (sz) {
                1 => 0x39400000,
                2 => 0x79400000,
                4 => 0xB9400000,
                else => 0xF9400000,
            };
            try self.e32(lbase | (24 << 5) | 24);
            const top: u32 = @intCast(sz * 8 - 1);
            if (sz == 8) {
                try self.e32(0xD3400000 | (top << 16) | (top << 10) | (24 << 5) | 24);
            } else {
                try self.e32(0x53000000 | (top << 16) | (top << 10) | (24 << 5) | 24);
            }
            if (lane > 0) {
                const sh: u32 = @intCast(lane);
                try self.e32(0xD3400000 | ((64 - sh) << 16) | ((63 - sh) << 10) | (24 << 5) | 24);
            }
            try self.e32(0xAA000000 | (24 << 16) | (27 << 5) | 27);
        }
        try self.subImm(22, 22, 2);
        self.cur_h -= 2;
    }
    fn simdAllTrueA(self: *A64Gen, sz: usize) Error!void {
        try self.simdBitmaskCoreA(sz);
        try self.movImm64(24, @intCast((@as(u64, 1) << @intCast(16 / sz)) - 1));
        try self.e32(wCmpReg(true, 27, 24));
        try self.e32(0x9A800400 | (31 << 16) | (31 << 5) | 27);
        try self.pushFrom(27);
    }
    fn simdShiftA(self: *A64Gen, sz: usize, kind: enum { shl, shr_s, shr_u }) Error!void {
        try self.popTo(23);
        try self.movImm64(24, @intCast(sz * 8 - 1));
        try self.e32(0x8A000000 | (24 << 16) | (23 << 5) | 23);
        if (kind != .shl) {
            if (sz == 8) {
                try self.e32(0xCB000000 | (23 << 16) | (31 << 5) | 23);
            } else {
                try self.e32(0x4B000000 | (23 << 16) | (31 << 5) | 23);
            }
        }
        try self.popV128IntoA(0);
        const dupbase: u32 = switch (sz) {
            1 => 0x4E010C00,
            2 => 0x4E020C00,
            4 => 0x4E040C00,
            else => 0x4E080C00,
        };
        try self.e32(dupbase | (23 << 5) | 1);
        const base: u32 = switch (sz) {
            1 => if (kind == .shr_u) @as(u32, 0x6E204400) else @as(u32, 0x4E204400),
            2 => if (kind == .shr_u) @as(u32, 0x6E604400) else @as(u32, 0x4E604400),
            4 => if (kind == .shr_u) @as(u32, 0x6EA04400) else @as(u32, 0x4EA04400),
            else => if (kind == .shr_u) @as(u32, 0x6EE04400) else @as(u32, 0x4EE04400),
        };
        try self.e32(base | (1 << 16) | (0 << 5) | 0);
        try self.pushV128FromA(0);
    }
    fn simdNarrowA(self: *A64Gen, signed: bool, is_dw: bool) Error!void {
        try self.popV128IntoA(1);
        try self.popV128IntoA(0);
        const b1: u32 = if (is_dw) (if (signed) @as(u32, 0x0E614800) else @as(u32, 0x2E614800)) else (if (signed) @as(u32, 0x0E214800) else @as(u32, 0x2E214800));
        const b2: u32 = if (is_dw) (if (signed) @as(u32, 0x4E614800) else @as(u32, 0x6E614800)) else (if (signed) @as(u32, 0x4E214800) else @as(u32, 0x6E214800));
        try self.e32(b1 | (0 << 5) | 2);
        try self.e32(b2 | (1 << 5) | 2);
        try self.pushV128FromA(2);
    }
    fn simdExtendA(self: *A64Gen, src_sz: usize, high: bool, signed: bool) Error!void {
        try self.popV128IntoA(0);
        const w: u32 = switch (src_sz) {
            1 => if (signed) (if (high) @as(u32, 0x4F08A400) else @as(u32, 0x0F08A400)) else (if (high) @as(u32, 0x6F08A400) else @as(u32, 0x2F08A400)),
            2 => if (signed) (if (high) @as(u32, 0x4F10A400) else @as(u32, 0x0F10A400)) else (if (high) @as(u32, 0x6F10A400) else @as(u32, 0x2F10A400)),
            else => if (signed) (if (high) @as(u32, 0x4F20A400) else @as(u32, 0x0F20A400)) else (if (high) @as(u32, 0x6F20A400) else @as(u32, 0x2F20A400)),
        };
        try self.e32(w);
        try self.pushV128FromA(0);
    }
    fn simdConvertA(self: *A64Gen, mode: u8) Error!void {
        const lanes: usize = if (mode <= 3) 4 else 2;
        for (0..lanes) |lane| {
            const src_off: i64 = if (mode == 4 or mode == 5 or mode == 8) @intCast(lane * 8) else @intCast(lane * 4);
            try self.addrSlot(@intCast(-16 + src_off));
            const loadw: u32 = switch (mode) {
                0, 1 => 0xBD400300,
                4, 5, 8 => 0xFD400300,
                else => 0xB9400000 | (24 << 5) | 23,
            };
            try self.e32(loadw);
            const convw: u32 = switch (mode) {
                0 => 0x1E380000 | 23,
                1 => 0x1E390000 | 23,
                2 => 0x1E220000 | (23 << 5),
                3 => 0x1E230000 | (23 << 5),
                4 => 0x1E780000 | 23,
                5 => 0x1E790000 | 23,
                6 => 0x1E620000 | (23 << 5),
                7 => 0x1E630000 | (23 << 5),
                8 => 0x1E624000,
                else => 0x1E22C000,
            };
            try self.e32(convw);
            const dst_off: i64 = if (mode == 6 or mode == 7 or mode == 9) @intCast(lane * 8) else @intCast(lane * 4);
            try self.addrSlot(@intCast(-16 + dst_off));
            const storew: u32 = switch (mode) {
                0, 1, 4, 5 => 0xB9000000 | (24 << 5) | 23,
                2, 3, 8 => 0xBD000000 | (24 << 5),
                else => 0xFD000000 | (24 << 5),
            };
            try self.e32(storew);
        }
        if (mode == 4 or mode == 5 or mode == 8) {
            try self.addrSlot(-8);
            try self.e32(0xB9000000 | (24 << 5) | 31);
            try self.addrSlot(-4);
            try self.e32(0xB9000000 | (24 << 5) | 31);
        }
    }
    fn walkSeq(self: *A64Gen, seq: []const Instr) Error!void {
        for (seq) |ins| {
            if (self.failed) return;
            try self.walkInstr(ins);
        }
    }
    fn walkInstr(self: *A64Gen, ins: Instr) Error!void {
        const cmpccs = [_]u32{ 0, 1, 10, 2, 13, 9, 12, 8, 11, 3 };
        switch (ins.op) {
            0x02, 0x03, 0x04, 0x0C, 0x0D, 0x0F, 0x10, 0x11, 0x12, 0x13, 0x1A, 0x1B, 0x1C, 0x20, 0x21, 0x22, 0x200...0x2FF => {},
            else => try self.applySigA(ins),
        }
        if (self.failed) return;
        switch (ins.op) {
            0x00 => try self.jmpLabel(self.trap_oob),
            0x02, 0x03 => {
                const is_loop = ins.op == 0x03;
                const sig = ins.imm.block;
                const pslots = slotsOf(sig.params_t);
                const rslots = slotsOf(sig.results_t);
                if (pslots > self.cur_h or sig.params > self.vstack.items.len) {
                    self.failed = true;
                    return;
                }
                const start_label = try self.newLabel();
                const end_label = try self.newLabel();
                if (is_loop) try self.bind(start_label);
                try self.blocks.append(self.alloc, .{ .start_h = self.cur_h, .start_v = self.vstack.items.len, .params_slots = pslots, .results_slots = rslots, .params_t = sig.params_t, .results_t = sig.results_t, .is_loop = is_loop, .start_label = start_label, .end_label = end_label });
                try self.walkSeq(ins.body);
                const bc = self.blocks.pop().?;
                try self.bind(end_label);
                self.cur_h = bc.start_h - bc.params_slots + bc.results_slots;
                try self.vstackSetA(bc.start_v - sig.params + sig.results, sig.results_t);
            },
            0x04 => {
                const sig = ins.imm.block;
                const pslots = slotsOf(sig.params_t);
                const rslots = slotsOf(sig.results_t);
                if (pslots > self.cur_h or sig.params > self.vstack.items.len) {
                    self.failed = true;
                    return;
                }
                const else_label = try self.newLabel();
                const end_label = try self.newLabel();
                try self.popTo(23);
                _ = try self.vpopA();
                try self.cmpImm(23, 0);
                try self.bcondLabel(0, else_label);
                const entry_h = self.cur_h;
                const entry_v = self.vstack.items.len;
                const saved_v = try self.alloc.dupe(ValType, self.vstack.items);
                try self.blocks.append(self.alloc, .{ .start_h = entry_h, .start_v = entry_v, .params_slots = pslots, .results_slots = rslots, .params_t = sig.params_t, .results_t = sig.results_t, .is_loop = false, .start_label = else_label, .end_label = end_label });
                try self.walkSeq(ins.body);
                _ = self.blocks.pop();
                try self.jmpLabel(end_label);
                try self.bind(else_label);
                self.cur_h = entry_h;
                self.vstack.items.len = 0;
                try self.vstack.appendSlice(self.alloc, saved_v);
                try self.blocks.append(self.alloc, .{ .start_h = entry_h, .start_v = entry_v, .params_slots = pslots, .results_slots = rslots, .params_t = sig.params_t, .results_t = sig.results_t, .is_loop = false, .start_label = else_label, .end_label = end_label });
                try self.walkSeq(ins.else_body);
                _ = self.blocks.pop();
                try self.bind(end_label);
                self.cur_h = entry_h - pslots + rslots;
                try self.vstackSetA(entry_v - sig.params + sig.results, sig.results_t);
            },
            0x0C => {
                if (ins.imm.u32v >= self.blocks.items.len) {
                    self.failed = true;
                    return;
                }
                try self.emitBr(ins.imm.u32v);
            },
            0x0D => {
                if (ins.imm.u32v >= self.blocks.items.len) {
                    self.failed = true;
                    return;
                }
                try self.popTo(23);
                _ = try self.vpopA();
                const skip = try self.newLabel();
                try self.cbLabel(false, 23, skip);
                const saved_h = self.cur_h;
                const saved_v = try self.alloc.dupe(ValType, self.vstack.items);
                try self.emitBr(ins.imm.u32v);
                try self.bind(skip);
                self.cur_h = saved_h;
                self.vstack.items.len = 0;
                try self.vstack.appendSlice(self.alloc, saved_v);
            },
            0x0F => {
                try self.vstackSetA(self.func_results.len, self.func_results);
                try self.jmpLabel(self.epilogue);
            },
            0x1A => {
                const t = try self.vpopA();
                const n = slotCount(t);
                try self.subImm(22, 22, @intCast(n));
                self.cur_h -= n;
            },
            0x1B, 0x1C => {
                _ = try self.vpopA();
                const tb = try self.vpopA();
                const ta = try self.vpopA();
                try self.vstack.append(self.alloc, ta);
                _ = tb;
                try self.popTo(24);
                if (ta == .v128) {
                    try self.popV128IntoA(1);
                    try self.popV128IntoA(0);
                    try self.cmpImm(24, 0);
                    const doneL = try self.newLabel();
                    try self.bcondLabel(1, doneL);
                    try self.e32(0x4EA01C00 | (1 << 16) | (1 << 5) | 0);
                    try self.bind(doneL);
                    try self.pushV128FromA(0);
                } else {
                    try self.popTo(23);
                    try self.popTo(27);
                    try self.cmpImm(24, 0);
                    try self.e32(0x9A800000 | (23 << 16) | (1 << 12) | (27 << 5) | 23);
                    try self.pushFrom(23);
                }
            },
            0x20 => {
                const idx = ins.imm.u32v;
                if (idx >= self.local_types.len) {
                    self.failed = true;
                    return;
                }
                const lt = self.local_types[idx];
                try self.vstack.append(self.alloc, lt);
                const slot: u32 = @intCast(self.local_offs[idx]);
                if (lt == .v128) {
                    try self.loadLocal(23, slot);
                    try self.pushFrom(23);
                    try self.loadLocal(23, slot + 1);
                    try self.pushFrom(23);
                } else {
                    try self.loadLocal(23, slot);
                    try self.pushFrom(23);
                }
            },
            0x21 => {
                const idx = ins.imm.u32v;
                if (idx >= self.local_types.len) {
                    self.failed = true;
                    return;
                }
                const slot: u32 = @intCast(self.local_offs[idx]);
                _ = try self.vpopA();
                if (self.local_types[idx] == .v128) {
                    try self.popTo(24);
                    try self.storeLocal(24, slot + 1);
                    try self.popTo(23);
                    try self.storeLocal(23, slot);
                } else {
                    try self.popTo(23);
                    try self.storeLocal(23, slot);
                }
            },
            0x22 => {
                const idx = ins.imm.u32v;
                if (idx >= self.local_types.len) {
                    self.failed = true;
                    return;
                }
                const slot: u32 = @intCast(self.local_offs[idx]);
                if (self.local_types[idx] == .v128) {
                    try self.loadSlot(23, -8);
                    try self.storeLocal(23, slot + 1);
                    try self.loadSlot(23, -16);
                    try self.storeLocal(23, slot);
                } else {
                    try self.loadSlot(23, -8);
                    try self.storeLocal(23, slot);
                }
            },
            0x28, 0x29, 0x2C, 0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35 => {
                const sz: usize = switch (ins.op) {
                    0x28 => 4,
                    0x29 => 8,
                    0x2C, 0x2D, 0x30, 0x31 => 1,
                    0x2E, 0x2F, 0x32, 0x33 => 2,
                    else => 4,
                };
                const sign = ins.op == 0x2C or ins.op == 0x2E or ins.op == 0x30 or ins.op == 0x32 or ins.op == 0x34;
                try self.genLoadA(ins, sz, sign);
            },
            0x36, 0x37, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E => {
                const sz: usize = switch (ins.op) {
                    0x36 => 4,
                    0x37 => 8,
                    0x3A, 0x3C => 1,
                    else => 2,
                };
                try self.genStoreA(ins, sz);
            },
            0x41 => {
                try self.movImm32(23, @bitCast(ins.imm.i32v));
                try self.pushFrom(23);
            },
            0x42 => {
                try self.movImm64(23, @bitCast(ins.imm.i64v));
                try self.pushFrom(23);
            },
            0x45 => {
                try self.popTo(23);
                try self.cmpImm(23, 0);
                try self.e32(0x9A800400 | (31 << 16) | (1 << 12) | (31 << 5) | 23);
                try self.pushFrom(23);
            },
            0x46...0x4F => {
                try self.popTo(24);
                try self.popTo(23);
                try self.e32(wCmpReg(false, 23, 24));
                try self.e32(0x9A800400 | (31 << 16) | (cmpccs[ins.op - 0x46] << 12) | (31 << 5) | 23);
                try self.pushFrom(23);
            },
            0x50 => {
                try self.popTo(23);
                try self.cmpImm(23, 0);
                try self.e32(0x9A800400 | (31 << 16) | (1 << 12) | (31 << 5) | 23);
                try self.pushFrom(23);
            },
            0x51...0x5A => {
                try self.popTo(24);
                try self.popTo(23);
                try self.e32(wCmpReg(true, 23, 24));
                try self.e32(0x9A800400 | (31 << 16) | (cmpccs[ins.op - 0x51] << 12) | (31 << 5) | 23);
                try self.pushFrom(23);
            },
            0x67, 0x79 => {
                try self.popTo(23);
                try self.e32((if (ins.op == 0x79) @as(u32, 0xDAC01000) else @as(u32, 0x5AC01000)) | (23 << 5) | 23);
                try self.pushFrom(23);
            },
            0x68, 0x7A => {
                try self.popTo(23);
                try self.e32((if (ins.op == 0x7A) @as(u32, 0xDAC00000) else @as(u32, 0x5AC00000)) | (23 << 5) | 23);
                try self.e32((if (ins.op == 0x7A) @as(u32, 0xDAC01000) else @as(u32, 0x5AC01000)) | (23 << 5) | 23);
                try self.pushFrom(23);
            },
            0x6A...0x78 => {
                const kind = ins.op - 0x6A;
                try self.binopA(false, kind);
            },
            0x7C...0x8A => {
                const kind = ins.op - 0x7C;
                try self.binopA(true, kind);
            },
            0xA7, 0xAD => {
                try self.popTo(23);
                try self.e32(0x2A000000 | (23 << 16) | (31 << 5) | 23);
                try self.pushFrom(23);
            },
            0xAC => {
                try self.popTo(23);
                try self.e32(0x93400000 | (31 << 10) | (23 << 5) | 23);
                try self.pushFrom(23);
            },
            0xC0 => {
                try self.popTo(23);
                try self.e32(0x13000000 | (7 << 10) | (23 << 5) | 23);
                try self.pushFrom(23);
            },
            0xC1 => {
                try self.popTo(23);
                try self.e32(0x13000000 | (15 << 10) | (23 << 5) | 23);
                try self.pushFrom(23);
            },
            0xC2 => {
                try self.popTo(23);
                try self.e32(0x93400000 | (7 << 10) | (23 << 5) | 23);
                try self.pushFrom(23);
            },
            0xC3 => {
                try self.popTo(23);
                try self.e32(0x93400000 | (15 << 10) | (23 << 5) | 23);
                try self.pushFrom(23);
            },
            0xC4 => {
                try self.popTo(23);
                try self.e32(0x93400000 | (31 << 10) | (23 << 5) | 23);
                try self.pushFrom(23);
            },
            0x10 => {
                const ty = funcTypeOf(self.inst, ins.imm.u32v) catch {
                    self.failed = true;
                    return;
                };
                for (ty.params) |t| if (t != .i32 and t != .i64 and t != .f32 and t != .f64 and t != .v128) {
                    self.failed = true;
                    return;
                };
                for (ty.results) |t| if (t != .i32 and t != .i64 and t != .f32 and t != .f64 and t != .v128) {
                    self.failed = true;
                    return;
                };
                for (ty.params) |_| _ = try self.vpopA();
                for (ty.results) |rt| try self.vstack.append(self.alloc, rt);
                try self.emitCallA64(ins.imm.u32v, std.math.maxInt(u32), slotsOf(ty.params), slotsOf(ty.results), false);
            },
            0x11 => {
                const ci = ins.imm.call_indirect;
                if (ci.type_idx >= self.inst.module.types.len) {
                    self.failed = true;
                    return;
                }
                const td = self.inst.module.types[ci.type_idx];
                if (td.kind != .func) {
                    self.failed = true;
                    return;
                }
                const ft = td.kind.func;
                for (ft.params) |t| if (t != .i32 and t != .i64 and t != .f32 and t != .f64 and t != .v128) {
                    self.failed = true;
                    return;
                };
                for (ft.results) |t| if (t != .i32 and t != .i64 and t != .f32 and t != .f64 and t != .v128) {
                    self.failed = true;
                    return;
                };
                for (ft.params) |_| _ = try self.vpopA();
                for (ft.results) |rt| try self.vstack.append(self.alloc, rt);
                try self.emitCallA64(null, ci.type_idx, slotsOf(ft.params), slotsOf(ft.results), true);
            },
            0x2A => try self.genLoadA(ins, 4, false),
            0x2B => try self.genLoadA(ins, 8, false),
            0x38 => try self.genStoreA(ins, 4),
            0x39 => try self.genStoreA(ins, 8),
            0x43 => {
                try self.movImm32(23, @bitCast(@as(u32, @bitCast(ins.imm.f32v))));
                try self.pushFrom(23);
            },
            0x44 => {
                try self.movImm64(23, @bitCast(ins.imm.f64v));
                try self.pushFrom(23);
            },
            0x5B...0x60 => try self.floatCmpA(false, ins.op - 0x5B),
            0x61...0x66 => try self.floatCmpA(true, ins.op - 0x61),
            0x8B => try self.floatUnaryA(false, .abs),
            0x8C => try self.floatUnaryA(false, .neg),
            0x8D => try self.floatUnaryA(false, .ceil),
            0x8E => try self.floatUnaryA(false, .floor),
            0x8F => try self.floatUnaryA(false, .trunc),
            0x90 => try self.floatUnaryA(false, .nearest),
            0x91 => try self.floatUnaryA(false, .sqrt),
            0x92 => try self.floatBinopA(false, .add),
            0x93 => try self.floatBinopA(false, .sub),
            0x94 => try self.floatBinopA(false, .mul),
            0x95 => try self.floatBinopA(false, .div),
            0x96 => try self.floatMinMaxA(false, true),
            0x97 => try self.floatMinMaxA(false, false),
            0x98 => try self.floatCopysignA(false),
            0x99 => try self.floatUnaryA(true, .abs),
            0x9A => try self.floatUnaryA(true, .neg),
            0x9B => try self.floatUnaryA(true, .ceil),
            0x9C => try self.floatUnaryA(true, .floor),
            0x9D => try self.floatUnaryA(true, .trunc),
            0x9E => try self.floatUnaryA(true, .nearest),
            0x9F => try self.floatUnaryA(true, .sqrt),
            0xA0 => try self.floatBinopA(true, .add),
            0xA1 => try self.floatBinopA(true, .sub),
            0xA2 => try self.floatBinopA(true, .mul),
            0xA3 => try self.floatBinopA(true, .div),
            0xA4 => try self.floatMinMaxA(true, true),
            0xA5 => try self.floatMinMaxA(true, false),
            0xA6 => try self.floatCopysignA(true),
            0xA8 => try self.floatTruncA(false, false, false),
            0xA9 => try self.floatTruncA(false, false, true),
            0xAA => try self.floatTruncA(true, false, false),
            0xAB => try self.floatTruncA(true, false, true),
            0xAE => try self.floatTruncA(false, true, false),
            0xAF => try self.floatTruncA(false, true, true),
            0xB0 => try self.floatTruncA(true, true, false),
            0xB1 => try self.floatTruncA(true, true, true),
            0xB2 => try self.intToFloatA(false, false, false),
            0xB3 => try self.intToFloatA(false, true, false),
            0xB4 => try self.intToFloatA(true, false, false),
            0xB5 => try self.intToFloatA(true, true, false),
            0xB6 => {
                try self.popTo(23);
                try self.fmovToD0(23);
                try self.e32(0x1E604000);
                try self.fmovFromS0(23);
                try self.pushFrom(23);
            },
            0xB7 => try self.intToFloatA(false, false, true),
            0xB8 => try self.intToFloatA(false, true, true),
            0xB9 => try self.intToFloatA(true, false, true),
            0xBA => try self.intToFloatA(true, true, true),
            0xBB => {
                try self.popTo(23);
                try self.fmovToS0(23);
                try self.e32(0x1E20C000);
                try self.fmovFromD0(23);
                try self.pushFrom(23);
            },
            0xBC => {
                try self.popTo(23);
                try self.e32(0x2A000000 | (23 << 16) | (31 << 5) | 23);
                try self.pushFrom(23);
            },
            0xBD => {
                try self.popTo(23);
                try self.pushFrom(23);
            },
            0xBE => {
                try self.popTo(23);
                try self.pushFrom(23);
            },
            0xBF => {
                try self.popTo(23);
                try self.pushFrom(23);
            },
            0x200 => {
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.genLoadV128A(ins);
            },
            0x20B => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.genStoreV128A(ins);
            },
            0x20C => {
                try self.vstack.append(self.alloc, .v128);
                try self.movImm64(23, std.mem.readInt(u64, ins.imm.bytes16[0..8], .little));
                try self.pushFrom(23);
                try self.movImm64(23, std.mem.readInt(u64, ins.imm.bytes16[8..16], .little));
                try self.pushFrom(23);
            },
            0x20F, 0x210, 0x211, 0x212, 0x213, 0x214 => {
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdSplatA(ins.op - 0x200);
            },
            0x215, 0x216, 0x218, 0x219, 0x21B, 0x21D, 0x21F, 0x221 => {
                _ = try self.vpopA();
                const rt: ValType = switch (ins.op) {
                    0x21D => .i64,
                    0x21F => .f32,
                    0x221 => .f64,
                    else => .i32,
                };
                try self.vstack.append(self.alloc, rt);
                try self.simdExtractA(ins.op - 0x200, ins.imm.u32v);
            },
            0x217, 0x21A, 0x21C, 0x21E, 0x220, 0x222 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdReplaceA(ins.op - 0x200, ins.imm.u32v);
            },
            0x237, 0x238, 0x239, 0x23B, 0x23D, 0x23F, 0x2AE, 0x2B1, 0x2B5 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                switch (ins.op) {
                    0x237 => try self.simdBinopA(0x6EA08C00, false, false),
                    0x238 => try self.simdBinopA(0x6EA08C00, false, true),
                    0x239 => try self.simdBinopA(0x4EA03400, true, false),
                    0x23B => try self.simdBinopA(0x4EA03400, false, false),
                    0x23D => try self.simdBinopA(0x4EA03400, false, true),
                    0x23F => try self.simdBinopA(0x4EA03400, true, true),
                    0x2AE => try self.simdBinopA(0x4EA08400, false, false),
                    0x2B1 => try self.simdBinopA(0x6EA08400, false, false),
                    else => try self.simdBinopA(0x4EA09C00, false, false),
                }
            },
            0x241...0x246 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                switch (ins.op - 0x241) {
                    0 => try self.simdBinopA(0x4E20E400, false, false),
                    1 => try self.simdBinopA(0x4E20E400, false, true),
                    2 => try self.simdBinopA(0x6EA0E400, true, false),
                    3 => try self.simdBinopA(0x6EA0E400, false, false),
                    4 => try self.simdBinopA(0x6EA0E400, false, true),
                    else => try self.simdBinopA(0x6EA0E400, true, true),
                }
            },
            0x2E4 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x4E20D400, false, false);
            },
            0x2E5 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x4EA0D400, false, false);
            },
            0x2E6 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x6E20DC00, false, false);
            },
            0x2E7 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x6E20FC00, false, false);
            },
            0x247...0x24C => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                switch (ins.op - 0x247) {
                    0 => try self.simdBinopA(0x4E60E400, false, false),
                    1 => try self.simdBinopA(0x4E60E400, false, true),
                    2 => try self.simdBinopA(0x6EE0E400, true, false),
                    3 => try self.simdBinopA(0x6EE0E400, false, false),
                    4 => try self.simdBinopA(0x6EE0E400, false, true),
                    else => try self.simdBinopA(0x6EE0E400, true, true),
                }
            },
            0x2F0 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x4E60D400, false, false);
            },
            0x2F1 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x4EE0D400, false, false);
            },
            0x2F2 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x6E60DC00, false, false);
            },
            0x2F3 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x6E60FC00, false, false);
            },
            0x20D => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.popV128IntoA(1);
                try self.popV128IntoA(0);
                try self.movImm64(23, std.mem.readInt(u64, ins.imm.bytes16[0..8], .little));
                try self.pushFrom(23);
                try self.movImm64(23, std.mem.readInt(u64, ins.imm.bytes16[8..16], .little));
                try self.pushFrom(23);
                try self.popV128IntoA(2);
                try self.e32(0x4E022000);
                try self.pushV128FromA(0);
            },
            0x20E => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdSwizzleA();
            },
            0x24D => {
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdNotA();
            },
            0x24E => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x4E211C00, false, false);
            },
            0x24F => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x4E611C00, false, false);
            },
            0x250 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x4EA11C00, false, false);
            },
            0x251 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x6E211C00, false, false);
            },
            0x252 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBitselectA();
            },
            0x253 => {
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .i32);
                try self.simdAnyTrueA();
            },
            0x263, 0x283, 0x2A3, 0x2C3 => {
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .i32);
                const sz: usize = switch (ins.op) {
                    0x263 => 1,
                    0x283 => 2,
                    0x2A3 => 4,
                    else => 8,
                };
                try self.simdAllTrueA(sz);
            },
            0x264, 0x284, 0x2A4, 0x2C4 => {
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .i32);
                const sz: usize = switch (ins.op) {
                    0x264 => 1,
                    0x284 => 2,
                    0x2A4 => 4,
                    else => 8,
                };
                try self.simdBitmaskCoreA(sz);
                try self.pushFrom(27);
            },
            0x265, 0x266, 0x285, 0x286 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdNarrowA(ins.op == 0x265 or ins.op == 0x285, ins.op >= 0x285);
            },
            0x287...0x28A, 0x2A7...0x2AA, 0x2C7...0x2CA => {
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                const src_sz: usize = if (ins.op < 0x290) 1 else if (ins.op < 0x2B0) 2 else 4;
                const high = (ins.op % 4) == 0 or (ins.op % 4) == 2;
                try self.simdExtendA(src_sz, high, (ins.op % 4) == 3 or (ins.op % 4) == 0);
            },
            0x26B, 0x28B, 0x2AB, 0x2CB => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                const sz: usize = switch (ins.op) {
                    0x26B => 1,
                    0x28B => 2,
                    0x2AB => 4,
                    else => 8,
                };
                try self.simdShiftA(sz, .shl);
            },
            0x26C, 0x28C, 0x2AC, 0x2CC => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                const sz: usize = switch (ins.op) {
                    0x26C => 1,
                    0x28C => 2,
                    0x2AC => 4,
                    else => 8,
                };
                try self.simdShiftA(sz, .shr_s);
            },
            0x26D, 0x28D, 0x2AD, 0x2CD => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                const sz: usize = switch (ins.op) {
                    0x26D => 1,
                    0x28D => 2,
                    0x2AD => 4,
                    else => 8,
                };
                try self.simdShiftA(sz, .shr_u);
            },
            0x2CE => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x4EE08400, false, false);
            },
            0x2D1 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x6EE08400, false, false);
            },
            0x2D6 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x6EE08C00, false, false);
            },
            0x2D7 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x6EE08C00, false, true);
            },
            0x2D8 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x4EE03400, true, false);
            },
            0x2D9 => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x4EE03400, false, false);
            },
            0x2DA => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x4EE03400, false, true);
            },
            0x2DB => {
                _ = try self.vpopA();
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdBinopA(0x4EE03400, true, true);
            },
            0x25E => {
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdConvertA(8);
            },
            0x25F => {
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdConvertA(9);
            },
            0x2F8 => {
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdConvertA(0);
            },
            0x2F9 => {
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdConvertA(1);
            },
            0x2FA => {
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdConvertA(2);
            },
            0x2FB => {
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdConvertA(3);
            },
            0x2FC => {
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdConvertA(4);
            },
            0x2FD => {
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdConvertA(5);
            },
            0x2FE => {
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdConvertA(6);
            },
            0x2FF => {
                _ = try self.vpopA();
                try self.vstack.append(self.alloc, .v128);
                try self.simdConvertA(7);
            },
            else => self.failed = true,
        }
    }
    fn binopA(self: *A64Gen, sf: bool, kind: u16) Error!void {
        if (kind >= 3 and kind <= 6) {
            try self.divOp(sf, kind == 3 or kind == 5, kind == 5 or kind == 6);
            return;
        }
        try self.popTo(24);
        try self.popTo(23);
        switch (kind) {
            0 => try self.e32(wAddReg(sf, 23, 23, 24)),
            1 => try self.e32(wSubReg(sf, 23, 23, 24)),
            2 => try self.e32(wMul(sf, 23, 23, 24)),
            7 => try self.e32((if (sf) @as(u32, 0x8A000000) else @as(u32, 0x0A000000)) | (24 << 16) | (23 << 5) | 23),
            8 => try self.e32((if (sf) @as(u32, 0xAA000000) else @as(u32, 0x2A000000)) | (24 << 16) | (23 << 5) | 23),
            9 => try self.e32((if (sf) @as(u32, 0xCA000000) else @as(u32, 0x4A000000)) | (24 << 16) | (23 << 5) | 23),
            10 => try self.e32(wShiftVar(sf, 8, 23, 23, 24)),
            11 => try self.e32(wShiftVar(sf, 10, 23, 23, 24)),
            12 => try self.e32(wShiftVar(sf, 9, 23, 23, 24)),
            else => self.failed = true,
        }
        try self.pushFrom(23);
    }
    fn genLoadA(self: *A64Gen, ins: Instr, sz: usize, sign: bool) Error!void {
        const ma = ins.imm.memarg;
        if (ma.mem_idx != 0 or ma.offset > 0x7FFFFFFF) {
            self.failed = true;
            return;
        }
        try self.popTo(23);
        if (ma.offset != 0) try self.addImm(23, 23, @intCast(ma.offset));
        try self.addImm(24, 23, @intCast(sz));
        try self.e32(wCmpReg(true, 24, 26));
        try self.bcondLabel(2, self.trap_oob);
        try self.e32(wAddReg(true, 23, 25, 23));
        const base: u32 = switch (sz) {
            8 => 0xF9400000,
            4 => if (sign) @as(u32, 0xB9800000) else @as(u32, 0xB9400000),
            2 => if (sign) @as(u32, 0x79800000) else @as(u32, 0x79400000),
            else => if (sign) @as(u32, 0x39800000) else @as(u32, 0x39400000),
        };
        try self.e32(base | (23 << 5) | 23);
        try self.pushFrom(23);
    }
    fn genStoreA(self: *A64Gen, ins: Instr, sz: usize) Error!void {
        const ma = ins.imm.memarg;
        if (ma.mem_idx != 0 or ma.offset > 0x7FFFFFFF) {
            self.failed = true;
            return;
        }
        try self.popTo(24);
        try self.popTo(23);
        if (ma.offset != 0) try self.addImm(23, 23, @intCast(ma.offset));
        try self.addImm(27, 23, @intCast(sz));
        try self.e32(wCmpReg(true, 27, 26));
        try self.bcondLabel(2, self.trap_oob);
        try self.e32(wAddReg(true, 23, 25, 23));
        const base: u32 = switch (sz) {
            8 => 0xF9000000,
            4 => 0xB9000000,
            2 => 0x79000000,
            else => 0x39000000,
        };
        try self.e32(base | (23 << 5) | 24);
    }
    fn emitPrologue(self: *A64Gen) Error!void {
        try self.subImm(31, 31, 80);
        const save_regs = [_]u32{ 29, 30, 19, 20, 21, 22, 23, 24, 25, 26 };
        for (save_regs, 0..) |r, i| {
            try self.e32(0xF9000000 | (@as(u32, @intCast(i)) << 10) | (31 << 5) | r);
        }
        try self.e32(0xAA000000 | (31 << 5) | 21);
        try self.e32(0xF9400000 | ((@offsetOf(JitCtx, "stack") / 8) << 10) | (21 << 5) | 19);
        try self.e32(0xF9400000 | ((@offsetOf(JitCtx, "locals") / 8) << 10) | (21 << 5) | 20);
        try self.e32(0xF9400000 | ((@offsetOf(JitCtx, "mem_data") / 8) << 10) | (21 << 5) | 25);
        try self.e32(0xF9400000 | ((@offsetOf(JitCtx, "mem_len") / 8) << 10) | (21 << 5) | 26);
        try self.e32(0xAA000000 | (31 << 16) | (31 << 5) | 22);
        try self.e32(0xAA000000 | (31 << 16) | (31 << 5) | 0);
    }
    fn emitEpilogue(self: *A64Gen) Error!void {
        try self.e32(0xF9000000 | ((@offsetOf(JitCtx, "sp") / 8) << 10) | (21 << 5) | 22);
        const save_regs = [_]u32{ 29, 30, 19, 20, 21, 22, 23, 24, 25, 26 };
        for (save_regs, 0..) |r, i| {
            try self.e32(0xF9400000 | (@as(u32, @intCast(i)) << 10) | (31 << 5) | r);
        }
        try self.addImm(31, 31, 80);
        try self.e32(0xD65F03C0);
    }
};
const JitCompiledA64 = struct { bytes: []u8, max_h: usize, callbuf: usize };
fn compileA64Inner(alloc: std.mem.Allocator, inst: *Instance, w: WasmFunc) !?JitCompiledA64 {
    for (w.ty.params) |t| {
        if (t != .i32 and t != .i64 and t != .f32 and t != .f64 and t != .v128) return null;
    }
    for (w.ty.results) |t| {
        if (t != .i32 and t != .i64 and t != .f32 and t != .f64 and t != .v128) return null;
    }
    for (w.locals) |t| {
        if (t != .i32 and t != .i64 and t != .f32 and t != .f64 and t != .v128) return null;
    }
    const all_locs = try alloc.alloc(ValType, w.ty.params.len + w.locals.len);
    @memcpy(all_locs[0..w.ty.params.len], w.ty.params);
    if (w.locals.len > 0) @memcpy(all_locs[w.ty.params.len..], w.locals);
    const offs = try alloc.alloc(i32, all_locs.len);
    var run_off: i32 = 0;
    for (all_locs, 0..) |t, i| {
        offs[i] = run_off;
        run_off += @intCast(slotCount(t));
    }
    var g = A64Gen{ .alloc = alloc, .inst = inst, .local_types = all_locs, .local_offs = offs, .func_results = w.ty.results };
    g.trap_oob = try g.newLabel();
    g.trap_div0 = try g.newLabel();
    g.trap_ovf = try g.newLabel();
    g.trap_conv = try g.newLabel();
    g.epilogue = try g.newLabel();
    try g.emitPrologue();
    try g.walkSeq(w.body);
    if (g.failed) return null;
    try g.jmpLabel(g.epilogue);
    try g.bind(g.trap_oob);
    try g.e32(0xD2800000 | (1 << 5) | 0);
    try g.jmpLabel(g.epilogue);
    try g.bind(g.trap_div0);
    try g.e32(0xD2800000 | (2 << 5) | 0);
    try g.jmpLabel(g.epilogue);
    try g.bind(g.trap_ovf);
    try g.e32(0xD2800000 | (3 << 5) | 0);
    try g.jmpLabel(g.epilogue);
    try g.bind(g.trap_conv);
    try g.e32(0xD2800000 | (4 << 5) | 0);
    try g.jmpLabel(g.epilogue);
    try g.bind(g.epilogue);
    try g.emitEpilogue();
    return .{ .bytes = try g.code.toOwnedSlice(alloc), .max_h = g.max_h, .callbuf = @max(g.max_nargs, g.max_nres) };
}
fn popU64(f: *Frame) Error!u64 {
    return (try pop(f)).toU64();
}
fn evalConstExpr(inst: *Instance, expr: []const Instr) Error!WVal {
    var frame = Frame{ .inst = inst, .locals = &.{}, .stack = .empty, .blocks = .empty, .result_arity = 1 };
    registerFrame(inst, &frame);
    defer unregisterFrame(inst, &frame);
    defer frame.stack.deinit(inst.alloc);
    defer frame.blocks.deinit(inst.alloc);
    _ = try execSeq(&frame, expr);
    if (frame.stack.items.len == 0) return trap(inst, "empty const expr");
    return frame.stack.items[frame.stack.items.len - 1];
}
pub fn instantiate(alloc: std.mem.Allocator, module: *Module, imports: ImportValues) Error!*Instance {
    if (imports.funcs.len != module.import_counts.funcs or imports.memories.len != module.import_counts.memories or imports.globals.len != module.import_counts.globals or imports.tables.len != module.import_counts.tables) return error.InvalidWasm;
    const inst = try alloc.create(Instance);
    const total_funcs = module.import_counts.funcs + module.func_type_idxs.len;
    const funcs = try alloc.alloc(FuncInst, total_funcs);
    for (imports.funcs, 0..) |hf, i| funcs[i] = hf;
    for (module.func_type_idxs, 0..) |tidx, i| {
        if (tidx >= module.types.len) return error.InvalidWasm;
        const td = module.types[tidx];
        if (td.kind != .func) return error.InvalidWasm;
        funcs[module.import_counts.funcs + i] = .{ .wasm = .{ .ty = td.kind.func, .locals = module.codes[i].locals, .body = module.codes[i].body, .instance = inst } };
    }
    const memories = try alloc.alloc(*Memory, module.import_counts.memories + module.memories.len);
    for (imports.memories, 0..) |mem, i| memories[i] = mem;
    for (module.memories, 0..) |lim, i| {
        const mem = try alloc.create(Memory);
        mem.* = .{ .data = try alloc.alloc(u8, @as(usize, lim.min) * 65536), .max_pages = lim.max, .shared = lim.shared };
        @memset(mem.data, 0);
        memories[module.import_counts.memories + i] = mem;
    }
    const tables = try alloc.alloc(*Table, module.import_counts.tables + module.tables.len);
    for (imports.tables, 0..) |t, i| tables[i] = t;
    for (module.tables, 0..) |tt, i| {
        const t = try alloc.create(Table);
        t.* = .{ .elems = .empty, .elem_type = tt.elem, .max = tt.limits.max };
        for (0..tt.limits.min) |_| try t.elems.append(alloc, WVal.nullRef());
        tables[module.import_counts.tables + i] = t;
    }
    const globals = try alloc.alloc(*GlobalCell, module.import_counts.globals + module.globals.len);
    for (imports.globals, 0..) |g, i| globals[i] = g;
    for (module.globals, 0..) |gd, i| {
        const cell = try alloc.create(GlobalCell);
        cell.* = .{ .val = WVal.zero(gd.ty), .mutable = gd.mutable };
        globals[module.import_counts.globals + i] = cell;
    }
    inst.* = .{
        .alloc = alloc,
        .module = module,
        .funcs = funcs,
        .memories = memories,
        .globals = globals,
        .tables = tables,
        .datas = &.{},
        .elems = &.{},
    };
    inst.jit_fns = try alloc.alloc(?JitFn, total_funcs);
    for (inst.jit_fns) |*f2| f2.* = null;
    inst.jit_tried = try alloc.alloc(bool, total_funcs);
    @memset(inst.jit_tried, false);
    inst.jit_counts = try alloc.alloc(u32, total_funcs);
    @memset(inst.jit_counts, 0);
    inst.jit_stack = try alloc.alloc(u32, total_funcs);
    @memset(inst.jit_stack, 0);
    inst.jit_callbuf = try alloc.alloc(u32, total_funcs);
    @memset(inst.jit_callbuf, 0);
    for (module.globals, 0..) |gd, i| {
        const cell = globals[module.import_counts.globals + i];
        cell.val = try evalConstExpr(inst, gd.init);
    }
    const elem_segs = try alloc.alloc(ElemSeg, module.elems.len);
    for (module.elems, 0..) |raw, i| {
        var items = try alloc.alloc(WVal, raw.items.len);
        for (raw.items, 0..) |item, j| {
            items[j] = switch (item) {
                .func_idx => |fi| WVal.funcrefVal(inst, fi),
                .expr => |ex| try evalConstExpr(inst, ex),
            };
        }
        elem_segs[i] = .{ .items = items, .dropped = raw.kind == 3 or raw.kind == 7 };
        if (raw.kind == 0 or raw.kind == 2 or raw.kind == 4 or raw.kind == 6) {
            const offv = try evalConstExpr(inst, raw.offset.?);
            const off: u32 = @bitCast(offv.toI32());
            const t = tables[raw.table_idx];
            if (@as(u64, off) + items.len > t.elems.items.len) return trap(inst, "out of bounds table access");
            for (items, 0..) |it, j| t.elems.items[off + j] = it;
            elem_segs[i].dropped = true;
            for (elem_segs[i].items) |*it| it.* = WVal.nullRef();
        }
    }
    inst.elems = elem_segs;
    const data_segs = try alloc.alloc(DataSeg, module.datas.len);
    for (module.datas, 0..) |raw, i| {
        data_segs[i] = .{ .bytes = raw.bytes, .dropped = false };
        if (raw.offset) |off_expr| {
            const offv = try evalConstExpr(inst, off_expr);
            const off: u32 = @bitCast(offv.toI32());
            const mem = memories[raw.mem_idx];
            if (@as(u64, off) + raw.bytes.len > mem.data.len) return trap(inst, "out of bounds memory access");
            @memcpy(mem.data[off .. off + raw.bytes.len], raw.bytes);
            data_segs[i].dropped = true;
        }
    }
    inst.datas = data_segs;
    if (module.start) |sidx| {
        _ = try callFunc(alloc, inst, sidx, &.{});
    }
    return inst;
}
pub fn callFunc(alloc: std.mem.Allocator, inst: *Instance, func_idx: u32, args: []const WVal) Error![]WVal {
    inst.trap_code = 0;
    var cur_inst = inst;
    var cur_idx = func_idx;
    var cur_args: []const WVal = args;
    while (true) {
        if (cur_idx >= cur_inst.funcs.len) return trap(cur_inst, "unknown function");
        switch (cur_inst.funcs[cur_idx]) {
            .host => |h| {
                var out = try alloc.alloc(WVal, h.ty.results.len);
                for (h.ty.results, 0..) |rt, i| out[i] = WVal.zero(rt);
                const n = h.call(h.ctx, cur_args, out) catch return trap(cur_inst, "host function trapped");
                if (n != h.ty.results.len) return trap(cur_inst, "host function trapped");
                return out;
            },
            .wasm => |w| {
                cur_inst.call_depth += 1;
                if (cur_inst.call_depth > 10000) {
                    cur_inst.call_depth -= 1;
                    return trap(cur_inst, "call stack exhausted");
                }
                if (jitSupported() and cur_inst.jit_enabled and cur_idx < cur_inst.jit_fns.len) {
                    if (cur_inst.jit_fns[cur_idx]) |jf| {
                        cur_inst.call_depth -= 1;
                        return runJit(alloc, cur_inst, w, jf, cur_idx, cur_args);
                    }
                    cur_inst.jit_counts[cur_idx] += 1;
                    if (cur_inst.jit_counts[cur_idx] >= 8 and !cur_inst.jit_tried[cur_idx]) {
                        cur_inst.jit_tried[cur_idx] = true;
                        if (compileJit(alloc, cur_inst, cur_idx, w)) |jf| {
                            cur_inst.jit_fns[cur_idx] = jf;
                            cur_inst.call_depth -= 1;
                            return runJit(alloc, cur_inst, w, jf, cur_idx, cur_args);
                        }
                    }
                }
                const locals = try alloc.alloc(WVal, w.ty.params.len + w.locals.len);
                for (cur_args, 0..) |a2, i| {
                    if (i < locals.len) locals[i] = a2;
                }
                for (w.locals, 0..) |lt, i| locals[w.ty.params.len + i] = WVal.zero(lt);
                var frame = Frame{ .inst = cur_inst, .locals = locals, .stack = .empty, .blocks = .empty, .result_arity = w.ty.results.len };
                registerFrame(cur_inst, &frame);
                const flow = execSeq(&frame, w.body) catch |e| {
                    unregisterFrame(cur_inst, &frame);
                    frame.stack.deinit(alloc);
                    frame.blocks.deinit(alloc);
                    alloc.free(locals);
                    cur_inst.call_depth -= 1;
                    return e;
                };
                if (flow == .tail_call) {
                    const tc = flow.tail_call;
                    unregisterFrame(cur_inst, &frame);
                    frame.stack.deinit(alloc);
                    frame.blocks.deinit(alloc);
                    alloc.free(locals);
                    cur_inst.call_depth -= 1;
                    cur_inst = tc.inst;
                    cur_idx = tc.func_idx;
                    cur_args = tc.args;
                    continue;
                }
                const arity = w.ty.results.len;
                if (frame.stack.items.len < arity) {
                    unregisterFrame(cur_inst, &frame);
                    frame.stack.deinit(alloc);
                    frame.blocks.deinit(alloc);
                    alloc.free(locals);
                    cur_inst.call_depth -= 1;
                    return trap(cur_inst, "stack underflow");
                }
                const results = try alloc.alloc(WVal, arity);
                @memcpy(results, frame.stack.items[frame.stack.items.len - arity ..]);
                unregisterFrame(cur_inst, &frame);
                frame.stack.deinit(alloc);
                frame.blocks.deinit(alloc);
                alloc.free(locals);
                cur_inst.call_depth -= 1;
                return results;
            },
        }
    }
}
pub fn funcType(inst: *Instance, idx: u32) ?FuncType {
    if (idx >= inst.funcs.len) return null;
    return switch (inst.funcs[idx]) {
        .wasm => |w| w.ty,
        .host => |h| h.ty,
    };
}

fn tUleb(out: *std.ArrayList(u8), alloc: std.mem.Allocator, v: u64) !void {
    var val = v;
    while (true) {
        var b: u8 = @intCast(val & 0x7F);
        val >>= 7;
        if (val != 0) b |= 0x80;
        try out.append(alloc, b);
        if (val == 0) break;
    }
}
fn tSection(alloc: std.mem.Allocator, out: *std.ArrayList(u8), id: u8, payload: []const u8) !void {
    try out.append(alloc, id);
    try tUleb(out, alloc, payload.len);
    try out.appendSlice(alloc, payload);
}
fn benchNowNs() i64 {
    if (builtin.os.tag == .windows) {
        const FileTime = extern struct { lo: u32, hi: u32 };
        const win = struct {
            extern "kernel32" fn GetSystemTimeAsFileTime(*FileTime) void;
        };
        var ft: FileTime = undefined;
        win.GetSystemTimeAsFileTime(&ft);
        const val: i64 = (@as(i64, ft.hi) << 32) | ft.lo;
        return (val - 116444736000000000) * 100;
    }
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts) != 0) return 0;
    const sec = if (comptime @hasField(@TypeOf(ts), "tv_sec")) ts.tv_sec else ts.sec;
    const nsec = if (comptime @hasField(@TypeOf(ts), "tv_nsec")) ts.tv_nsec else ts.nsec;
    return @as(i64, sec) * 1_000_000_000 + @as(i64, nsec);
}
fn tSimdOp(out: *std.ArrayList(u8), alloc: std.mem.Allocator, sub: u32) !void {
    try out.append(alloc, 0xFD);
    try tUleb(out, alloc, sub);
}
fn tCodeFunc(code: *std.ArrayList(u8), alloc: std.mem.Allocator, body: []const u8) !void {
    try tUleb(code, alloc, body.len);
    try code.appendSlice(alloc, body);
}
fn tI32Lanes(vals: [4]i32) [16]u8 {
    var b: [16]u8 = undefined;
    for (vals, 0..) |v, i| std.mem.writeInt(i32, b[i * 4 ..][0..4], v, .little);
    return b;
}
fn tF32Lanes(vals: [4]f32) [16]u8 {
    var b: [16]u8 = undefined;
    for (vals, 0..) |v, i| std.mem.writeInt(u32, b[i * 4 ..][0..4], @bitCast(v), .little);
    return b;
}
fn tF64Lanes(vals: [2]f64) [16]u8 {
    var b: [16]u8 = undefined;
    for (vals, 0..) |v, i| std.mem.writeInt(u64, b[i * 8 ..][0..8], @bitCast(v), .little);
    return b;
}
fn tI64Lanes(vals: [2]i64) [16]u8 {
    var b: [16]u8 = undefined;
    for (vals, 0..) |v, i| std.mem.writeInt(i64, b[i * 8 ..][0..8], v, .little);
    return b;
}
fn tI16Lanes(vals: [8]i16) [16]u8 {
    var b: [16]u8 = undefined;
    for (vals, 0..) |v, i| std.mem.writeInt(i16, b[i * 2 ..][0..2], v, .little);
    return b;
}
fn tModule(alloc: std.mem.Allocator) !std.ArrayList(u8) {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "\x00asm\x01\x00\x00\x00");
    return out;
}
test "wasm add module" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{ 1, 0x60, 2, 0x7F, 0x7F, 1, 0x7F });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 1, 0 });
    var ex: std.ArrayList(u8) = .empty;
    defer ex.deinit(a);
    try ex.appendSlice(a, &.{ 1, 3, 'a', 'd', 'd', 0, 0 });
    try tSection(a, &bytes, 7, ex.items);
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.appendSlice(a, &.{ 1, 7, 0, 0x20, 0, 0x20, 1, 0x6A, 0x0B });
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    const res = try callFunc(a, inst, 0, &.{ WVal.i32v(20), WVal.i32v(22) });
    try std.testing.expectEqual(@as(i32, 42), res[0].toI32());
}
test "wasm loop sum and memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{ 3, 0x60, 1, 0x7F, 1, 0x7F, 0x60, 0, 1, 0x7F, 0x60, 1, 0x7F, 0 });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 4, 0, 1, 2, 0 });
    try tSection(a, &bytes, 5, &.{ 1, 0, 1 });
    var ex: std.ArrayList(u8) = .empty;
    defer ex.deinit(a);
    try ex.appendSlice(a, &.{ 5, 3, 's', 'u', 'm', 0, 0, 4, 'l', 'o', 'a', 'd', 0, 1, 5, 's', 't', 'o', 'r', 'e', 0, 2, 6, 'l', 'o', 'a', 'd', 'A', 't', 0, 3, 6, 'm', 'e', 'm', 'o', 'r', 'y', 2, 0 });
    try tSection(a, &bytes, 7, ex.items);
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    const sum_body = [_]u8{ 0x01, 0x01, 0x7F, 0x20, 0, 0x21, 1, 0x41, 0, 0x21, 0, 0x02, 0x7F, 0x03, 0x40, 0x20, 0, 0x20, 1, 0x45, 0x0D, 1, 0x21, 0, 0x20, 0, 0x20, 1, 0x6A, 0x21, 0, 0x20, 1, 0x41, 1, 0x6B, 0x21, 1, 0x0C, 0, 0x0B, 0x0B, 0x0B };
    try code.append(a, 4);
    try tUleb(&code, a, sum_body.len);
    try code.appendSlice(a, &sum_body);
    const load_body = [_]u8{ 0, 0x41, 0, 0x28, 2, 0, 0x0B };
    try tUleb(&code, a, load_body.len);
    try code.appendSlice(a, &load_body);
    const store_body = [_]u8{ 0, 0x41, 0, 0x20, 0, 0x36, 2, 0, 0x0B };
    try tUleb(&code, a, store_body.len);
    try code.appendSlice(a, &store_body);
    const loadat_body = [_]u8{ 0, 0x20, 0, 0x28, 2, 0, 0x0B };
    try tUleb(&code, a, loadat_body.len);
    try code.appendSlice(a, &loadat_body);
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    const sum = try callFunc(a, inst, 0, &.{WVal.i32v(5)});
    try std.testing.expectEqual(@as(i32, 15), sum[0].toI32());
    _ = try callFunc(a, inst, 2, &.{WVal.i32v(0x11223344)});
    const loaded = try callFunc(a, inst, 1, &.{});
    try std.testing.expectEqual(@as(i32, 0x11223344), loaded[0].toI32());
    try std.testing.expectError(error.Trap, callFunc(a, inst, 3, &.{WVal.i32v(70000)}));
}
const Counter = struct {
    calls: i32 = 0,
    fn call(ctx_ptr: *anyopaque, args: []const WVal, out: []WVal) anyerror!usize {
        const c: *Counter = @ptrCast(@alignCast(ctx_ptr));
        c.calls += 1;
        out[0] = WVal.i32v(args[0].toI32() + 1);
        return 1;
    }
};
test "wasm host import" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{ 1, 0x60, 1, 0x7F, 1, 0x7F });
    try tSection(a, &bytes, 1, p.items);
    var imp: std.ArrayList(u8) = .empty;
    defer imp.deinit(a);
    try imp.appendSlice(a, &.{ 1, 3, 'e', 'n', 'v', 3, 'i', 'n', 'c', 0, 0 });
    try tSection(a, &bytes, 2, imp.items);
    try tSection(a, &bytes, 3, &.{ 1, 0 });
    var ex: std.ArrayList(u8) = .empty;
    defer ex.deinit(a);
    try ex.appendSlice(a, &.{ 1, 1, 'f', 0, 1 });
    try tSection(a, &bytes, 7, ex.items);
    try tSection(a, &bytes, 10, &.{ 1, 6, 0, 0x20, 0, 0x10, 0, 0x0B });
    const mod = try parseModule(a, bytes.items);
    var counter = Counter{};
    const ty = mod.types[0].kind.func;
    const host_fn = FuncInst{ .host = .{ .ty = ty, .ctx = &counter, .call = Counter.call } };
    var imports2 = ImportValues{};
    const fslice = try a.alloc(FuncInst, 1);
    fslice[0] = host_fn;
    imports2.funcs = fslice;
    const inst2 = try instantiate(a, mod, imports2);
    const res = try callFunc(a, inst2, 1, &.{WVal.i32v(41)});
    try std.testing.expectEqual(@as(i32, 42), res[0].toI32());
    try std.testing.expectEqual(@as(i32, 1), counter.calls);
}
test "wasm simd arithmetic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        5,
        0x60, 2, 0x7B, 0x7B, 1, 0x7B,
        0x60, 1, 0x7F, 1, 0x7B,
        0x60, 1, 0x7B, 1, 0x7F,
        0x60, 1, 0x7F, 1, 0x7F,
        0x60, 1, 0x7D, 1, 0x7D,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 9, 0, 1, 2, 0, 3, 0, 0, 4, 0 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 9);
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x20, 0, 0x20, 1 });
        try tSimdOp(&b, a, 174);
        try b.append(a, 0x0B);
        try tCodeFunc(&code, a, b.items);
    }
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x20, 0 });
        try tSimdOp(&b, a, 17);
        try b.append(a, 0x0B);
        try tCodeFunc(&code, a, b.items);
    }
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x20, 0 });
        try tSimdOp(&b, a, 27);
        try b.append(a, 2);
        try b.append(a, 0x0B);
        try tCodeFunc(&code, a, b.items);
    }
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x20, 0, 0x20, 1 });
        try tSimdOp(&b, a, 228);
        try b.append(a, 0x0B);
        try tCodeFunc(&code, a, b.items);
    }
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x20, 0 });
        try tSimdOp(&b, a, 17);
        try b.appendSlice(a, &.{ 0x41, 3 });
        try tSimdOp(&b, a, 17);
        try tSimdOp(&b, a, 174);
        try tSimdOp(&b, a, 27);
        try b.appendSlice(a, &.{ 1, 0x0B });
        try tCodeFunc(&code, a, b.items);
    }
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        var av: [16]u8 = undefined;
        var bv: [16]u8 = undefined;
        for (0..16) |i| {
            av[i] = @intCast(i);
            bv[i] = @intCast(100 + i);
        }
        try b.appendSlice(a, &.{ 0, 0xFD, 12 });
        try b.appendSlice(a, &av);
        try b.appendSlice(a, &.{ 0xFD, 12 });
        try b.appendSlice(a, &bv);
        try b.appendSlice(a, &.{ 0xFD, 13, 16, 17, 2, 19, 4, 21, 6, 23, 24, 9, 26, 11, 28, 13, 30, 31, 0x0B });
        try tCodeFunc(&code, a, b.items);
    }
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x20, 0, 0x20, 1 });
        try tSimdOp(&b, a, 101);
        try b.append(a, 0x0B);
        try tCodeFunc(&code, a, b.items);
    }
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x20, 0 });
        try tSimdOp(&b, a, 19);
        try b.appendSlice(a, &.{ 0x43, 0, 0, 0x10, 0x40 });
        try tSimdOp(&b, a, 19);
        try tSimdOp(&b, a, 228);
        try tSimdOp(&b, a, 31);
        try b.appendSlice(a, &.{ 0, 0x0B });
        try tCodeFunc(&code, a, b.items);
    }
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x20, 0, 0x20, 1 });
        try tSimdOp(&b, a, 55);
        try b.append(a, 0x0B);
        try tCodeFunc(&code, a, b.items);
    }
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    const zero = WVal.v128v(@splat(0));
    const r0 = try callFunc(a, inst, 0, &.{ WVal.v128v(tI32Lanes(.{ 1, 2, 3, 4 })), WVal.v128v(tI32Lanes(.{ 10, 20, 30, 40 })) });
    try std.testing.expectEqualSlices(u8, &tI32Lanes(.{ 11, 22, 33, 44 }), &r0[0].v);
    const r1 = try callFunc(a, inst, 1, &.{WVal.i32v(7)});
    try std.testing.expectEqualSlices(u8, &tI32Lanes(.{ 7, 7, 7, 7 }), &r1[0].v);
    const r2 = try callFunc(a, inst, 2, &.{WVal.v128v(tI32Lanes(.{ 5, 6, 7, 8 }))});
    try std.testing.expectEqual(@as(i32, 7), r2[0].toI32());
    const r3 = try callFunc(a, inst, 3, &.{ WVal.v128v(tF32Lanes(.{ 1.5, 2.5, 3.5, 4.5 })), WVal.v128v(tF32Lanes(.{ 0.5, 0.5, 0.5, 0.5 })) });
    try std.testing.expectEqualSlices(u8, &tF32Lanes(.{ 2.0, 3.0, 4.0, 5.0 }), &r3[0].v);
    const r4 = try callFunc(a, inst, 4, &.{WVal.i32v(39)});
    try std.testing.expectEqual(@as(i32, 42), r4[0].toI32());
    const r5 = try callFunc(a, inst, 5, &.{ zero, zero });
    try std.testing.expectEqualSlices(u8, &.{ 100, 101, 2, 103, 4, 105, 6, 107, 108, 9, 110, 11, 112, 13, 114, 115 }, &r5[0].v);
    var na: [16]u8 = @splat(0);
    const nvals: [8]i16 = .{ 200, -200, 10, -10, 127, 128, -129, 0 };
    for (nvals, 0..) |v, i| std.mem.writeInt(i16, na[i * 2 ..][0..2], v, .little);
    var nb: [16]u8 = @splat(0);
    for (0..8) |i| std.mem.writeInt(i16, nb[i * 2 ..][0..2], 1000, .little);
    const r6 = try callFunc(a, inst, 6, &.{ WVal.v128v(na), WVal.v128v(nb) });
    try std.testing.expectEqualSlices(u8, &.{ 127, 128, 10, 246, 127, 127, 128, 0, 127, 127, 127, 127, 127, 127, 127, 127 }, &r6[0].v);
    const r7 = try callFunc(a, inst, 7, &.{WVal.f32v(1.5)});
    try std.testing.expectEqual(@as(f32, 3.75), r7[0].toF32());
    const r8 = try callFunc(a, inst, 8, &.{ WVal.v128v(tI32Lanes(.{ 1, 2, 3, 4 })), WVal.v128v(tI32Lanes(.{ 1, 9, 3, 9 })) });
    try std.testing.expectEqualSlices(u8, &tI32Lanes(.{ -1, 0, -1, 0 }), &r8[0].v);
}
test "wasm simd memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        6,
        0x60, 0, 1, 0x7B,
        0x60, 1, 0x7B, 0,
        0x60, 1, 0x7F, 1, 0x7B,
        0x60, 1, 0x7F, 1, 0x7F,
        0x60, 2, 0x7F, 0x7B, 1, 0x7B,
        0x60, 2, 0x7F, 0x7B, 0,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 8, 0, 1, 2, 3, 2, 0, 4, 5 });
    try tSection(a, &bytes, 5, &.{ 1, 0, 1 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 8);
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x41, 0 });
        try tSimdOp(&b, a, 0);
        try b.appendSlice(a, &.{ 0, 0, 0x0B });
        try tCodeFunc(&code, a, b.items);
    }
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x41, 0, 0x20, 0 });
        try tSimdOp(&b, a, 11);
        try b.appendSlice(a, &.{ 0, 0, 0x0B });
        try tCodeFunc(&code, a, b.items);
    }
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x20, 0 });
        try tSimdOp(&b, a, 7);
        try b.appendSlice(a, &.{ 0, 0, 0x0B });
        try tCodeFunc(&code, a, b.items);
    }
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x20, 0, 0x2D, 0, 0, 0x0B });
        try tCodeFunc(&code, a, b.items);
    }
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x20, 0 });
        try tSimdOp(&b, a, 92);
        try b.appendSlice(a, &.{ 0, 0, 0x0B });
        try tCodeFunc(&code, a, b.items);
    }
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x41, 0xFA, 0xFF, 0x03 });
        try tSimdOp(&b, a, 0);
        try b.appendSlice(a, &.{ 0, 0, 0x0B });
        try tCodeFunc(&code, a, b.items);
    }
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x20, 0, 0x20, 1 });
        try tSimdOp(&b, a, 84);
        try b.appendSlice(a, &.{ 0, 0, 3, 0x0B });
        try tCodeFunc(&code, a, b.items);
    }
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x20, 0, 0x20, 1 });
        try tSimdOp(&b, a, 88);
        try b.appendSlice(a, &.{ 0, 0, 5, 0x0B });
        try tCodeFunc(&code, a, b.items);
    }
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    var vec: [16]u8 = undefined;
    for (0..16) |i| vec[i] = @intCast(i);
    _ = try callFunc(a, inst, 1, &.{WVal.v128v(vec)});
    const loaded = try callFunc(a, inst, 0, &.{});
    try std.testing.expectEqualSlices(u8, &vec, &loaded[0].v);
    const splat = try callFunc(a, inst, 2, &.{WVal.i32v(1)});
    try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(1)), &splat[0].v);
    const probe1 = try callFunc(a, inst, 3, &.{WVal.i32v(1)});
    try std.testing.expectEqual(@as(i32, 1), probe1[0].toI32());
    const lz = try callFunc(a, inst, 4, &.{WVal.i32v(1)});
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, &lz[0].v);
    try std.testing.expectError(error.Trap, callFunc(a, inst, 5, &.{WVal.i32v(0)}));
    _ = &inst;
    const ll = try callFunc(a, inst, 6, &.{ WVal.i32v(2), WVal.v128v(@splat(0)) });
    try std.testing.expectEqual(@as(u8, 2), ll[0].v[3]);
    _ = try callFunc(a, inst, 7, &.{ WVal.i32v(8), WVal.v128v(@splat(0xAB)) });
    const probe8 = try callFunc(a, inst, 3, &.{WVal.i32v(8)});
    try std.testing.expectEqual(@as(i32, 0xAB), probe8[0].toI32());
}
test "wasm tail call recursion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{ 1, 0x60, 2, 0x7F, 0x7F, 1, 0x7F });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 1, 0 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 1);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(a);
    try b.appendSlice(a, &.{
        0,
        0x20, 0,
        0x45,
        0x04, 0x7F,
        0x20, 1,
        0x05,
        0x20, 0, 0x41, 1, 0x6B,
        0x20, 1, 0x41, 1, 0x6A,
        0x12, 0,
        0x0B,
        0x0B,
    });
    try tCodeFunc(&code, a, b.items);
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    const deep = try callFunc(a, inst, 0, &.{ WVal.i32v(200000), WVal.i32v(0) });
    try std.testing.expectEqual(@as(i32, 200000), deep[0].toI32());
    const base = try callFunc(a, inst, 0, &.{ WVal.i32v(0), WVal.i32v(7) });
    try std.testing.expectEqual(@as(i32, 7), base[0].toI32());
}
test "wasm tail call indirect and host" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{ 1, 0x60, 1, 0x7F, 1, 0x7F });
    try tSection(a, &bytes, 1, p.items);
    var imp: std.ArrayList(u8) = .empty;
    defer imp.deinit(a);
    try imp.appendSlice(a, &.{ 1, 3, 'e', 'n', 'v', 1, 'h', 0, 0 });
    try tSection(a, &bytes, 2, imp.items);
    try tSection(a, &bytes, 3, &.{ 3, 0, 0, 0 });
    try tSection(a, &bytes, 4, &.{ 1, 0x70, 0, 1 });
    var el: std.ArrayList(u8) = .empty;
    defer el.deinit(a);
    try el.appendSlice(a, &.{ 1, 0, 0x41, 0, 0x0B, 1, 2 });
    try tSection(a, &bytes, 9, el.items);
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 3);
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x20, 0, 0x12, 0, 0x0B });
        try tCodeFunc(&code, a, b.items);
    }
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x20, 0, 0x41, 1, 0x6A, 0x0B });
        try tCodeFunc(&code, a, b.items);
    }
    {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(a);
        try b.appendSlice(a, &.{ 0, 0x20, 0, 0x41, 0, 0x13, 0, 0, 0x0B });
        try tCodeFunc(&code, a, b.items);
    }
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    var counter = Counter{};
    const host_fn = FuncInst{ .host = .{ .ty = mod.types[0].kind.func, .ctx = &counter, .call = Counter.call } };
    var imports2 = ImportValues{};
    const fslice = try a.alloc(FuncInst, 1);
    fslice[0] = host_fn;
    imports2.funcs = fslice;
    const inst = try instantiate(a, mod, imports2);
    const via_host = try callFunc(a, inst, 1, &.{WVal.i32v(41)});
    try std.testing.expectEqual(@as(i32, 42), via_host[0].toI32());
    try std.testing.expectEqual(@as(i32, 1), counter.calls);
    const via_indirect = try callFunc(a, inst, 3, &.{WVal.i32v(41)});
    try std.testing.expectEqual(@as(i32, 42), via_indirect[0].toI32());
}
test "wasm call_ref and return_call_ref" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        3,
        0x60, 1, 0x7F, 1, 0x7F,
        0x60, 2, 0x7F, 0x63, 0x00, 1, 0x7F,
        0x60, 1, 0x64, 0x00, 0,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 6, 0, 1, 0, 0, 0, 2 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 6);
    const bodies = [_][]const u8{
        &.{ 0, 0x20, 0, 0x41, 1, 0x6A, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0x14, 0x00, 0x0B },
        &.{ 0, 0x41, 41, 0xD2, 0x00, 0x14, 0x00, 0x0B },
        &.{ 0, 0x20, 0, 0xD2, 0x00, 0x15, 0x00, 0x0B },
        &.{ 0, 0x41, 1, 0xD0, 0x70, 0x14, 0x00, 0x0B },
        &.{ 0, 0x0B },
    };
    for (bodies) |bd| try tCodeFunc(&code, a, bd);
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    const via_param = try callFunc(a, inst, 1, &.{ WVal.i32v(41), WVal.funcrefVal(inst, 0) });
    try std.testing.expectEqual(@as(i32, 42), via_param[0].toI32());
    const via_reffunc = try callFunc(a, inst, 2, &.{WVal.i32v(0)});
    try std.testing.expectEqual(@as(i32, 42), via_reffunc[0].toI32());
    const via_tail = try callFunc(a, inst, 3, &.{WVal.i32v(41)});
    try std.testing.expectEqual(@as(i32, 42), via_tail[0].toI32());
    try std.testing.expectError(error.Trap, callFunc(a, inst, 4, &.{WVal.i32v(0)}));
    const empty = try callFunc(a, inst, 5, &.{WVal.funcrefVal(inst, 0)});
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}
test "wasm threads atomics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        5,
        0x60, 1, 0x7F, 1, 0x7F,
        0x60, 2, 0x7F, 0x7F, 0,
        0x60, 2, 0x7F, 0x7F, 1, 0x7F,
        0x60, 3, 0x7F, 0x7F, 0x7F, 1, 0x7F,
        0x60, 1, 0x7F, 1, 0x7E,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 9, 0, 1, 2, 3, 0, 0, 4, 0, 0 });
    try tSection(a, &bytes, 5, &.{ 1, 3, 1, 1 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 9);
    const bodies = [_][]const u8{
        &.{ 0, 0x20, 0, 0xFE, 0x10, 0, 0, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFE, 0x17, 0, 0, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFE, 0x1E, 0, 0, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0x20, 2, 0xFE, 0x48, 0, 0, 0x0B },
        &.{ 0, 0x20, 0, 0x41, 0, 0x42, 0, 0xFE, 0x01, 0, 0, 0x0B },
        &.{ 0, 0x20, 0, 0x41, 1, 0xFE, 0x00, 0, 0, 0x0B },
        &.{ 0, 0x20, 0, 0xFE, 0x14, 0, 0, 0x0B },
        &.{ 0, 0x20, 0, 0xFE, 0x03, 0, 0x41, 1, 0x6A, 0x0B },
        &.{ 0, 0x41, 2, 0xFE, 0x10, 0, 0, 0x0B },
    };
    for (bodies) |bd| try tCodeFunc(&code, a, bd);
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    try std.testing.expect(inst.memories[0].shared);
    _ = try callFunc(a, inst, 1, &.{ WVal.i32v(0), WVal.i32v(40) });
    const loaded = try callFunc(a, inst, 0, &.{WVal.i32v(0)});
    try std.testing.expectEqual(@as(i32, 40), loaded[0].toI32());
    const old_add = try callFunc(a, inst, 2, &.{ WVal.i32v(0), WVal.i32v(2) });
    try std.testing.expectEqual(@as(i32, 40), old_add[0].toI32());
    const cx_ok = try callFunc(a, inst, 3, &.{ WVal.i32v(0), WVal.i32v(42), WVal.i32v(100) });
    try std.testing.expectEqual(@as(i32, 42), cx_ok[0].toI32());
    const cx_bad = try callFunc(a, inst, 3, &.{ WVal.i32v(0), WVal.i32v(42), WVal.i32v(7) });
    try std.testing.expectEqual(@as(i32, 100), cx_bad[0].toI32());
    const byte0 = try callFunc(a, inst, 6, &.{WVal.i32v(0)});
    try std.testing.expectEqual(@as(i64, 100), byte0[0].toI64());
    const wait_mismatch = try callFunc(a, inst, 4, &.{WVal.i32v(0)});
    try std.testing.expectEqual(@as(i32, 2), wait_mismatch[0].toI32());
    _ = try callFunc(a, inst, 1, &.{ WVal.i32v(4), WVal.i32v(0) });
    const wait_timeout = try callFunc(a, inst, 4, &.{WVal.i32v(4)});
    try std.testing.expectEqual(@as(i32, 1), wait_timeout[0].toI32());
    const notified = try callFunc(a, inst, 5, &.{WVal.i32v(4)});
    try std.testing.expectEqual(@as(i32, 0), notified[0].toI32());
    const fenced = try callFunc(a, inst, 7, &.{WVal.i32v(41)});
    try std.testing.expectEqual(@as(i32, 42), fenced[0].toI32());
    try std.testing.expectError(error.Trap, callFunc(a, inst, 8, &.{WVal.i32v(0)}));
    var bad = try tModule(a);
    try tSection(a, &bad, 5, &.{ 1, 2, 1 });
    try std.testing.expectError(error.InvalidWasm, parseModule(a, bad.items));
}
test "wasm atomic wait blocks until notify" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        2,
        0x60, 1, 0x7F, 1, 0x7F,
        0x60, 0, 1, 0x7F,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 2, 0, 1 });
    try tSection(a, &bytes, 5, &.{ 1, 3, 1, 1 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 2);
    try tCodeFunc(&code, a, &.{ 0, 0x20, 0, 0x41, 0, 0x42, 0x7F, 0xFE, 0x01, 0, 0, 0x0B });
    try tCodeFunc(&code, a, &.{ 0, 0x41, 0, 0x41, 1, 0xFE, 0x00, 0, 0, 0x0B });
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    const mem = inst.memories[0];
    const Ctx = struct {
        mem: *Memory,
        woken: i32 = -1,
        fn run(self: *@This()) void {
            std.Thread.sleep(30_000_000);
            const p32: *u32 = @alignCast(@ptrCast(self.mem.data.ptr));
            @atomicStore(u32, p32, 1, .seq_cst);
            self.woken = atomicNotifyAt(self.mem, p32, 1);
        }
    };
    var ctx = Ctx{ .mem = mem };
    const th = try std.Thread.spawn(.{ .allocator = a }, Ctx.run, .{&ctx});
    const r = try callFunc(a, inst, 0, &.{WVal.i32v(0)});
    th.join();
    try std.testing.expectEqual(@as(i32, 0), r[0].toI32());
    try std.testing.expectEqual(@as(i32, 1), ctx.woken);
    const r2 = try callFunc(a, inst, 0, &.{WVal.i32v(0)});
    try std.testing.expectEqual(@as(i32, 2), r2[0].toI32());
}
test "wasm gc struct and array" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        4,
        0x5F, 3, 0x7F, 1, 0x78, 1, 0x7E, 0,
        0x5E, 0x7F, 1,
        0x60, 1, 0x7F, 1, 0x7F,
        0x60, 0, 1, 0x7F,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 8, 2, 2, 3, 2, 2, 2, 2, 2 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 8);
    const bodies = [_][]const u8{
        &.{ 1, 1, 0x63, 0x00, 0x20, 0, 0x41, 0x7F, 0x42, 0xE3, 0x00, 0xFB, 0x00, 0x00, 0x22, 1, 0xFB, 0x03, 0x00, 0x01, 0x20, 1, 0xFB, 0x02, 0x00, 0x00, 0x6A, 0x0B },
        &.{ 1, 1, 0x63, 0x00, 0x41, 0x0A, 0x41, 0x07, 0x42, 0x05, 0xFB, 0x00, 0x00, 0x22, 1, 0x20, 1, 0x41, 0xE3, 0x00, 0xFB, 0x05, 0x00, 0x01, 0xFB, 0x04, 0x00, 0x01, 0x20, 1, 0xFB, 0x02, 0x00, 0x00, 0x6A, 0x0B },
        &.{ 1, 1, 0x63, 0x01, 0x41, 0x09, 0x41, 0x03, 0xFB, 0x06, 0x01, 0x21, 0, 0x20, 0, 0x41, 0x01, 0x41, 0x2A, 0xFB, 0x0E, 0x01, 0x20, 0, 0xFB, 0x0F, 0x20, 0, 0x41, 0x01, 0xFB, 0x0B, 0x01, 0x6A, 0x0B },
        &.{ 0, 0x41, 0x02, 0xFB, 0x07, 0x01, 0x41, 0x00, 0xFB, 0x0B, 0x01, 0x0B },
        &.{ 0, 0xFB, 0x01, 0x00, 0xFB, 0x14, 0x00, 0x41, 0x05, 0xFB, 0x1C, 0xFB, 0x1D, 0x6A, 0x0B },
        &.{ 0, 0x41, 0x00, 0xFB, 0x07, 0x01, 0xFB, 0x16, 0x00, 0x0B },
        &.{ 0, 0xD0, 0x00, 0xFB, 0x02, 0x00, 0x00, 0x0B },
        &.{ 0, 0x20, 0, 0xFB, 0x1C, 0xFB, 0x1D, 0x0B },
    };
    for (bodies) |bd| try tCodeFunc(&code, a, bd);
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    const r0 = try callFunc(a, inst, 0, &.{WVal.i32v(43)});
    try std.testing.expectEqual(@as(i32, 42), r0[0].toI32());
    const r1 = try callFunc(a, inst, 1, &.{WVal.i32v(0)});
    try std.testing.expectEqual(@as(i32, 109), r1[0].toI32());
    const r2 = try callFunc(a, inst, 2, &.{});
    try std.testing.expectEqual(@as(i32, 45), r2[0].toI32());
    const r3 = try callFunc(a, inst, 3, &.{WVal.i32v(0)});
    try std.testing.expectEqual(@as(i32, 0), r3[0].toI32());
    const r4 = try callFunc(a, inst, 4, &.{WVal.i32v(0)});
    try std.testing.expectEqual(@as(i32, 6), r4[0].toI32());
    try std.testing.expectError(error.Trap, callFunc(a, inst, 5, &.{WVal.i32v(0)}));
    try std.testing.expectError(error.Trap, callFunc(a, inst, 6, &.{WVal.i32v(0)}));
    const r7 = try callFunc(a, inst, 7, &.{WVal.i32v(-5)});
    try std.testing.expectEqual(@as(i32, -5), r7[0].toI32());
}
test "wasm gc subtype br_on_cast array data elem" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        6,
        0x50, 0, 0x5F, 1, 0x7F, 1,
        0x50, 1, 0x00, 0x5F, 2, 0x7F, 1, 0x7F, 1,
        0x60, 1, 0x7F, 1, 0x7F,
        0x60, 0, 1, 0x7F,
        0x5E, 0x7F, 1,
        0x5E, 0x70, 1,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 6, 2, 2, 3, 2, 2, 2 });
    try tSection(a, &bytes, 9, &.{ 1, 5, 0x70, 2, 0xD2, 5, 0x0B, 0xD2, 5, 0x0B });
    try tSection(a, &bytes, 11, &.{ 1, 1, 12, 5, 0, 0, 0, 6, 0, 0, 0, 7, 0, 0, 0 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 6);
    const bodies = [_][]const u8{
        &.{ 0, 0x02, 0x7F, 0x41, 0x07, 0x41, 0x08, 0xFB, 0x00, 0x01, 0xFB, 0x18, 0x00, 0x00, 0x00, 0x01, 0x1A, 0x41, 0x00, 0x0C, 0x00, 0x0B, 0xFB, 0x02, 0x01, 0x01, 0x0B },
        &.{ 0, 0x02, 0x7F, 0x41, 0x09, 0xFB, 0x00, 0x00, 0xFB, 0x19, 0x00, 0x00, 0x00, 0x01, 0x1A, 0x41, 0x00, 0x0C, 0x00, 0x0B, 0xFB, 0x02, 0x00, 0x00, 0x0B },
        &.{ 1, 1, 0x63, 0x04, 0x41, 0x00, 0x41, 0x02, 0xFB, 0x09, 0x04, 0x00, 0x22, 0, 0x20, 0, 0x41, 0x01, 0x41, 0x08, 0x41, 0x01, 0xFB, 0x12, 0x04, 0x00, 0x41, 0x01, 0xFB, 0x0B, 0x04, 0x0B },
        &.{ 1, 1, 0x63, 0x05, 0x20, 0, 0x41, 0x00, 0x41, 0x01, 0xFB, 0x0A, 0x05, 0x00, 0x41, 0x00, 0xFB, 0x0B, 0x05, 0x14, 0x02, 0x0B },
        &.{ 1, 1, 0x63, 0x05, 0x20, 0, 0x41, 0x01, 0xFB, 0x07, 0x05, 0x22, 1, 0x20, 1, 0x41, 0x00, 0x41, 0x01, 0x41, 0x01, 0xFB, 0x13, 0x05, 0x00, 0x41, 0x00, 0xFB, 0x0B, 0x05, 0x14, 0x02, 0x0B },
        &.{ 0, 0x20, 0, 0x41, 0x01, 0x6A, 0x0B },
    };
    for (bodies) |bd| try tCodeFunc(&code, a, bd);
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    try std.testing.expectEqualSlices(u32, &.{0}, mod.types[1].supers);
    const inst = try instantiate(a, mod, .{});
    const ra = try callFunc(a, inst, 0, &.{WVal.i32v(0)});
    try std.testing.expectEqual(@as(i32, 8), ra[0].toI32());
    const rb = try callFunc(a, inst, 1, &.{WVal.i32v(0)});
    try std.testing.expectEqual(@as(i32, 9), rb[0].toI32());
    const rc = try callFunc(a, inst, 2, &.{});
    try std.testing.expectEqual(@as(i32, 7), rc[0].toI32());
    const rd = try callFunc(a, inst, 3, &.{WVal.i32v(41)});
    try std.testing.expectEqual(@as(i32, 42), rd[0].toI32());
    const re = try callFunc(a, inst, 4, &.{WVal.i32v(41)});
    try std.testing.expectEqual(@as(i32, 42), re[0].toI32());
}
test "wasm gc rec group" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        2,
        0x4E, 2,
        0x5F, 1, 0x63, 0x01, 0x01,
        0x5F, 1, 0x7F, 0x01,
        0x60, 0, 1, 0x7F,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 2, 2, 2 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 2);
    const bodies = [_][]const u8{
        &.{ 1, 1, 0x63, 0x00, 0xFB, 0x01, 0x00, 0x22, 0, 0xFB, 0x01, 0x01, 0xFB, 0x05, 0x00, 0x00, 0x20, 0, 0xFB, 0x02, 0x00, 0x00, 0xFB, 0x15, 0x01, 0x0B },
        &.{ 0, 0xFB, 0x01, 0x00, 0xFB, 0x02, 0x00, 0x00, 0xD1, 0x0B },
    };
    for (bodies) |bd| try tCodeFunc(&code, a, bd);
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    try std.testing.expectEqual(@as(usize, 3), mod.types.len);
    const inst = try instantiate(a, mod, .{});
    const ra = try callFunc(a, inst, 0, &.{});
    try std.testing.expectEqual(@as(i32, 1), ra[0].toI32());
    const rb = try callFunc(a, inst, 1, &.{});
    try std.testing.expectEqual(@as(i32, 1), rb[0].toI32());
}
test "wasm jit numeric" {
    if (!jitSupported()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        2,
        0x60, 1, 0x7F, 1, 0x7F,
        0x60, 2, 0x7F, 0x7F, 1, 0x7F,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 3, 0, 0, 1 });
    try tSection(a, &bytes, 5, &.{ 1, 0, 1 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 3);
    const bodies = [_][]const u8{
        &.{ 1, 1, 0x7F, 0x02, 0x40, 0x03, 0x40, 0x20, 0, 0x45, 0x0D, 0x01, 0x20, 1, 0x20, 0, 0x6A, 0x21, 1, 0x20, 0, 0x41, 0x01, 0x6B, 0x21, 0, 0x0C, 0x00, 0x0B, 0x0B, 0x20, 1, 0x0B },
        &.{ 0, 0x20, 0, 0x41, 0x08, 0x6A, 0x28, 0x00, 0x00, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0x6D, 0x0B },
    };
    for (bodies) |bd| try tCodeFunc(&code, a, bd);
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    std.mem.writeInt(i32, inst.memories[0].data[8..][0..4], 12345, .little);
    const sum = try callFunc(a, inst, 0, &.{WVal.i32v(100000)});
    try std.testing.expectEqual(@as(i32, 705082704), sum[0].toI32());
    for (0..10) |_| {
        _ = try callFunc(a, inst, 0, &.{WVal.i32v(100)});
    }
    for (0..20) |_| {
        const r = try callFunc(a, inst, 0, &.{WVal.i32v(100)});
        try std.testing.expectEqual(@as(i32, 5050), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[0] != null);
    inst.jit_enabled = false;
    const t0 = benchNowNs();
    var interp_acc: i32 = 0;
    for (0..30) |_| {
        const r = try callFunc(a, inst, 0, &.{WVal.i32v(50000)});
        interp_acc = r[0].toI32();
    }
    const interp_ns = benchNowNs() - t0;
    inst.jit_enabled = true;
    const t1 = benchNowNs();
    var jit_acc: i32 = 0;
    for (0..30) |_| {
        const r = try callFunc(a, inst, 0, &.{WVal.i32v(50000)});
        jit_acc = r[0].toI32();
    }
    const jit_ns = benchNowNs() - t1;
    try std.testing.expectEqual(interp_acc, jit_acc);
    std.debug.print("jit bench sum50k x30: interp {d:.2}ms jit {d:.2}ms speedup x{d:.2}\n", .{ @as(f64, @floatFromInt(interp_ns)) / 1e6, @as(f64, @floatFromInt(jit_ns)) / 1e6, @as(f64, @floatFromInt(interp_ns)) / @as(f64, @floatFromInt(@max(@as(i64, 1), jit_ns))) });
    for (0..20) |_| {
        const r = try callFunc(a, inst, 1, &.{WVal.i32v(0)});
        try std.testing.expectEqual(@as(i32, 12345), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[1] != null);
    for (0..12) |_| {
        const r = try callFunc(a, inst, 2, &.{ WVal.i32v(100), WVal.i32v(7) });
        try std.testing.expectEqual(@as(i32, 14), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[2] != null);
    const neg = try callFunc(a, inst, 2, &.{ WVal.i32v(-100), WVal.i32v(7) });
    try std.testing.expectEqual(@as(i32, -14), neg[0].toI32());
    try std.testing.expectError(error.Trap, callFunc(a, inst, 2, &.{ WVal.i32v(1), WVal.i32v(0) }));
    try std.testing.expectError(error.Trap, callFunc(a, inst, 2, &.{ WVal.i32v(-2147483648), WVal.i32v(-1) }));
}
test "wasm jit float" {
    if (!jitSupported()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        5,
        0x60, 1, 0x7C, 1, 0x7C,
        0x60, 2, 0x7C, 0x7C, 1, 0x7C,
        0x60, 2, 0x7D, 0x7D, 1, 0x7D,
        0x60, 2, 0x7C, 0x7C, 1, 0x7F,
        0x60, 1, 0x7D, 1, 0x7D,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 6, 1, 2, 0, 3, 4, 0 });
    try tSection(a, &bytes, 5, &.{ 1, 0, 1 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 6);
    const bodies = [_][]const u8{
        &.{ 0, 0x20, 0, 0x20, 0, 0xA2, 0x20, 1, 0xA0, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0x96, 0x0B },
        &.{ 0, 0x20, 0, 0x9F, 0x9B, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0x63, 0x0B },
        &.{ 0, 0x20, 0, 0x8B, 0x43, 0x00, 0x00, 0x20, 0xC0, 0x98, 0x0B },
        &.{ 0, 0x41, 0x00, 0x20, 0, 0x39, 0x00, 0x00, 0x41, 0x00, 0x2B, 0x00, 0x00, 0x0B },
    };
    for (bodies) |bd| try tCodeFunc(&code, a, bd);
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    for (0..10) |_| {
        const r = try callFunc(a, inst, 0, &.{ WVal.f64v(3), WVal.f64v(2) });
        try std.testing.expectEqual(@as(f64, 11), r[0].f);
    }
    try std.testing.expect(inst.jit_fns[0] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 1, &.{ WVal.f32v(1.5), WVal.f32v(2.5) });
        try std.testing.expectEqual(@as(f32, 1.5), r[0].toF32());
    }
    try std.testing.expect(inst.jit_fns[1] != null);
    const mz1 = try callFunc(a, inst, 1, &.{ WVal.f32v(-@as(f32, 0)), WVal.f32v(0) });
    try std.testing.expect(mz1[0].toF32() == 0 and std.math.signbit(mz1[0].toF32()));
    const mz2 = try callFunc(a, inst, 1, &.{ WVal.f32v(0), WVal.f32v(-@as(f32, 0)) });
    try std.testing.expect(mz2[0].toF32() == 0 and std.math.signbit(mz2[0].toF32()));
    const mn = try callFunc(a, inst, 1, &.{ WVal.f32v(std.math.nan(f32)), WVal.f32v(1) });
    try std.testing.expect(std.math.isNan(mn[0].toF32()));
    for (0..10) |_| {
        const r = try callFunc(a, inst, 2, &.{WVal.f64v(2.25)});
        try std.testing.expectEqual(@as(f64, 2), r[0].f);
    }
    try std.testing.expect(inst.jit_fns[2] != null);
    const nn = try callFunc(a, inst, 2, &.{WVal.f64v(std.math.nan(f64))});
    try std.testing.expect(std.math.isNan(nn[0].f));
    for (0..10) |_| {
        const r = try callFunc(a, inst, 3, &.{ WVal.f64v(1), WVal.f64v(2) });
        try std.testing.expectEqual(@as(i32, 1), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[3] != null);
    const c1 = try callFunc(a, inst, 3, &.{ WVal.f64v(2), WVal.f64v(1) });
    try std.testing.expectEqual(@as(i32, 0), c1[0].toI32());
    const c2 = try callFunc(a, inst, 3, &.{ WVal.f64v(std.math.nan(f64)), WVal.f64v(1) });
    try std.testing.expectEqual(@as(i32, 0), c2[0].toI32());
    const c3 = try callFunc(a, inst, 3, &.{ WVal.f64v(1), WVal.f64v(std.math.nan(f64)) });
    try std.testing.expectEqual(@as(i32, 0), c3[0].toI32());
    for (0..10) |_| {
        const r = try callFunc(a, inst, 4, &.{WVal.f32v(-3.5)});
        try std.testing.expectEqual(@as(f32, -3.5), r[0].toF32());
    }
    try std.testing.expect(inst.jit_fns[4] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 5, &.{WVal.f64v(42.5)});
        try std.testing.expectEqual(@as(f64, 42.5), r[0].f);
    }
    try std.testing.expect(inst.jit_fns[5] != null);
}
test "wasm jit calls and conversions" {
    if (!jitSupported()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        3,
        0x60, 1, 0x7F, 1, 0x7F,
        0x60, 1, 0x7F, 1, 0x7C,
        0x60, 1, 0x7C, 1, 0x7F,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 7, 0, 0, 0, 1, 2, 0, 0 });
    try tSection(a, &bytes, 4, &.{ 1, 0x70, 0, 1 });
    try tSection(a, &bytes, 9, &.{ 1, 0, 0x41, 0x00, 0x0B, 1, 0 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 7);
    const bodies = [_][]const u8{
        &.{ 0, 0x20, 0, 0x41, 0x02, 0x6C, 0x41, 0x01, 0x6A, 0x0B },
        &.{ 0, 0x20, 0, 0x10, 0x00, 0x41, 0x0A, 0x6A, 0x0B },
        &.{ 0, 0x20, 0, 0x41, 0x02, 0x48, 0x04, 0x7F, 0x20, 0, 0x05, 0x20, 0, 0x41, 0x01, 0x6B, 0x10, 0x02, 0x20, 0, 0x41, 0x02, 0x6B, 0x10, 0x02, 0x6A, 0x0B, 0x0B },
        &.{ 0, 0x20, 0, 0xB7, 0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x40, 0xA2, 0x0B },
        &.{ 0, 0x20, 0, 0xAA, 0x0B },
        &.{ 0, 0x20, 0, 0x41, 0x00, 0x11, 0x00, 0x00, 0x41, 0x01, 0x6A, 0x0B },
        &.{ 0, 0x20, 0, 0x12, 0x00, 0x0B },
    };
    for (bodies) |bd| try tCodeFunc(&code, a, bd);
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    for (0..10) |_| {
        const r = try callFunc(a, inst, 0, &.{WVal.i32v(21)});
        try std.testing.expectEqual(@as(i32, 43), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[0] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 1, &.{WVal.i32v(41)});
        try std.testing.expectEqual(@as(i32, 93), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[1] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 2, &.{WVal.i32v(10)});
        try std.testing.expectEqual(@as(i32, 55), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[2] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 3, &.{WVal.i32v(4)});
        try std.testing.expectEqual(@as(f64, 10), r[0].f);
    }
    try std.testing.expect(inst.jit_fns[3] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 4, &.{WVal.f64v(3.7)});
        try std.testing.expectEqual(@as(i32, 3), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[4] != null);
    const neg = try callFunc(a, inst, 4, &.{WVal.f64v(-3.7)});
    try std.testing.expectEqual(@as(i32, -3), neg[0].toI32());
    try std.testing.expectError(error.Trap, callFunc(a, inst, 4, &.{WVal.f64v(1e10)}));
    try std.testing.expectError(error.Trap, callFunc(a, inst, 4, &.{WVal.f64v(std.math.nan(f64))}));
    for (0..10) |_| {
        const r = try callFunc(a, inst, 5, &.{WVal.i32v(41)});
        try std.testing.expectEqual(@as(i32, 84), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[5] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 6, &.{WVal.i32v(41)});
        try std.testing.expectEqual(@as(i32, 83), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[6] == null);
}
test "wasm jit simd" {
    if (!jitSupported()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        5,
        0x60, 1, 0x7F, 1, 0x7F,
        0x60, 2, 0x7B, 0x7B, 1, 0x7B,
        0x60, 1, 0x7F, 1, 0x7B,
        0x60, 1, 0x7B, 1, 0x7F,
        0x60, 2, 0x7B, 0x7F, 1, 0x7B,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 6, 1, 1, 0, 4, 1, 0 });
    try tSection(a, &bytes, 5, &.{ 1, 0, 1 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 6);
    const bodies = [_][]const u8{
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0xAE, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0x37, 0x0B },
        &.{ 0, 0x20, 0, 0xFD, 0x11, 0xFD, 0x1B, 0x02, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0x1C, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0xE4, 0x01, 0x0B },
        &.{ 1, 1, 0x7B, 0x41, 0x00, 0xFD, 0x00, 0x00, 0x00, 0x21, 0x01, 0x41, 0x00, 0x20, 0x01, 0xFD, 0x0B, 0x00, 0x00, 0x20, 0x01, 0xFD, 0x1B, 0x00, 0x0B },
    };
    for (bodies) |bd| try tCodeFunc(&code, a, bd);
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    const mem = inst.memories[0];
    for ([_]i32{ 10, 20, 30, 40 }, 0..) |v, i| std.mem.writeInt(i32, mem.data[i * 4 ..][0..4], v, .little);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 0, &.{ WVal.v128v(tI32Lanes(.{ 1, 2, 3, 4 })), WVal.v128v(tI32Lanes(.{ 10, 20, 30, 40 })) });
        try std.testing.expectEqualSlices(u8, &tI32Lanes(.{ 11, 22, 33, 44 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[0] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 1, &.{ WVal.v128v(tI32Lanes(.{ 1, 2, 3, 4 })), WVal.v128v(tI32Lanes(.{ 1, 9, 3, 9 })) });
        try std.testing.expectEqualSlices(u8, &tI32Lanes(.{ -1, 0, -1, 0 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[1] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 2, &.{WVal.i32v(7)});
        try std.testing.expectEqual(@as(i32, 7), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[2] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 3, &.{ WVal.v128v(tI32Lanes(.{ 1, 2, 3, 4 })), WVal.i32v(99) });
        try std.testing.expectEqualSlices(u8, &tI32Lanes(.{ 1, 99, 3, 4 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[3] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 4, &.{ WVal.v128v(tF32Lanes(.{ 1.5, 2.5, 3.5, 4.5 })), WVal.v128v(tF32Lanes(.{ 0.5, 0.5, 0.5, 0.5 })) });
        try std.testing.expectEqualSlices(u8, &tF32Lanes(.{ 2, 3, 4, 5 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[4] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 5, &.{WVal.i32v(0)});
        try std.testing.expectEqual(@as(i32, 10), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[5] != null);
}
test "wasm jit simd2" {
    if (!jitSupported()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        5,
        0x60, 1, 0x7F, 1, 0x7F,
        0x60, 2, 0x7B, 0x7B, 1, 0x7B,
        0x60, 1, 0x7B, 1, 0x7B,
        0x60, 1, 0x7B, 1, 0x7F,
        0x60, 2, 0x7B, 0x7F, 1, 0x7B,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 9, 1, 1, 1, 4, 1, 2, 1, 4, 4 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 9);
    const bodies = [_][]const u8{
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0x0D, 16, 17, 2, 3, 20, 21, 6, 7, 8, 25, 10, 11, 28, 29, 14, 31, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0x0E, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0xCE, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0x8B, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0x65, 0x0B },
        &.{ 0, 0x20, 0, 0xFD, 0x88, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0xF0, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0x6B, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0xCC, 0x01, 0x0B },
    };
    for (bodies) |bd| try tCodeFunc(&code, a, bd);
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    var ab: [16]u8 = undefined;
    var bb: [16]u8 = undefined;
    for (0..16) |i| {
        ab[i] = @intCast(i + 1);
        bb[i] = @intCast(101 + i);
    }
    for (0..10) |_| {
        const r = try callFunc(a, inst, 0, &.{ WVal.v128v(ab), WVal.v128v(bb) });
        try std.testing.expectEqualSlices(u8, &.{ 101, 102, 3, 4, 105, 106, 7, 8, 9, 110, 11, 12, 113, 114, 15, 116 }, &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[0] != null);
    const idxv = [_]u8{ 0, 15, 1, 14, 255, 2, 13, 3, 12, 4, 11, 5, 10, 6, 9, 7 };
    for (0..10) |_| {
        const r = try callFunc(a, inst, 1, &.{ WVal.v128v(ab), WVal.v128v(idxv) });
        try std.testing.expectEqualSlices(u8, &.{ 1, 16, 2, 15, 0, 3, 14, 4, 13, 5, 12, 6, 11, 7, 10, 8 }, &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[1] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 2, &.{ WVal.v128v(tI64Lanes(.{ 5, -7 })), WVal.v128v(tI64Lanes(.{ 100, 7 })) });
        try std.testing.expectEqualSlices(u8, &tI64Lanes(.{ 105, 0 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[2] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 3, &.{ WVal.v128v(tI16Lanes(.{ 1, 2, 3, 4, 5, 6, 7, 8 })), WVal.i32v(2) });
        try std.testing.expectEqualSlices(u8, &tI16Lanes(.{ 4, 8, 12, 16, 20, 24, 28, 32 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[3] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 4, &.{ WVal.v128v(tI16Lanes(.{ 200, -200, 10, -10, 127, 128, -129, 0 })), WVal.v128v(tI16Lanes(.{ 1000, 1000, 1000, 1000, 1000, 1000, 1000, 1000 })) });
        try std.testing.expectEqualSlices(u8, &.{ 127, 128, 10, 246, 127, 127, 128, 0, 127, 127, 127, 127, 127, 127, 127, 127 }, &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[4] != null);
    const ext_in = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 0xFE, 0xFF, 0x80, 1, 2, 3, 4, 5 };
    for (0..10) |_| {
        const r = try callFunc(a, inst, 5, &.{WVal.v128v(ext_in)});
        try std.testing.expectEqualSlices(u8, &tI16Lanes(.{ -2, -1, -128, 1, 2, 3, 4, 5 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[5] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 6, &.{ WVal.v128v(tF64Lanes(.{ 1.5, -2.5 })), WVal.v128v(tF64Lanes(.{ 0.5, 2.5 })) });
        try std.testing.expectEqualSlices(u8, &tF64Lanes(.{ 2, 0 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[6] != null);
    const b8in = [_]u8{ 16, 32, 64, 128, 1, 2, 3, 4, 255, 0, 127, 1, 2, 3, 4, 5 };
    for (0..10) |_| {
        const r = try callFunc(a, inst, 7, &.{ WVal.v128v(b8in), WVal.i32v(1) });
        try std.testing.expectEqualSlices(u8, &.{ 32, 64, 128, 0, 2, 4, 6, 8, 254, 0, 254, 2, 4, 6, 8, 10 }, &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[7] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 8, &.{ WVal.v128v(tI64Lanes(.{ -16, 100 })), WVal.i32v(2) });
        try std.testing.expectEqualSlices(u8, &tI64Lanes(.{ -4, 25 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[8] != null);
}
test "wasm jit aarch64 numeric" {
    if (builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        2,
        0x60, 1, 0x7F, 1, 0x7F,
        0x60, 2, 0x7F, 0x7F, 1, 0x7F,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 3, 0, 1, 0 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 3);
    const bodies = [_][]const u8{
        &.{ 1, 1, 0x7F, 0x02, 0x40, 0x03, 0x40, 0x20, 0, 0x45, 0x0D, 0x01, 0x20, 1, 0x20, 0, 0x6A, 0x21, 1, 0x20, 0, 0x41, 0x01, 0x6B, 0x21, 0, 0x0C, 0x00, 0x0B, 0x0B, 0x20, 1, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0x6D, 0x0B },
        &.{ 0, 0x20, 0, 0x10, 0x00, 0x41, 0x0A, 0x6A, 0x0B },
    };
    for (bodies) |bd| try tCodeFunc(&code, a, bd);
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    for (0..20) |_| {
        const r = try callFunc(a, inst, 0, &.{WVal.i32v(100)});
        try std.testing.expectEqual(@as(i32, 5050), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[0] != null);
    for (0..12) |_| {
        const r = try callFunc(a, inst, 1, &.{ WVal.i32v(100), WVal.i32v(7) });
        try std.testing.expectEqual(@as(i32, 14), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[1] != null);
    try std.testing.expectError(error.Trap, callFunc(a, inst, 1, &.{ WVal.i32v(1), WVal.i32v(0) }));
    for (0..12) |_| {
        const r = try callFunc(a, inst, 2, &.{WVal.i32v(100)});
        try std.testing.expectEqual(@as(i32, 5060), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[2] != null);
}
test "wasm jit aarch64 float" {
    if (builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        7,
        0x60, 1, 0x7C, 1, 0x7C,
        0x60, 2, 0x7C, 0x7C, 1, 0x7C,
        0x60, 2, 0x7D, 0x7D, 1, 0x7D,
        0x60, 2, 0x7C, 0x7C, 1, 0x7F,
        0x60, 1, 0x7D, 1, 0x7D,
        0x60, 1, 0x7C, 1, 0x7F,
        0x60, 1, 0x7F, 1, 0x7C,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 7, 1, 2, 0, 3, 4, 5, 6 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 7);
    const bodies = [_][]const u8{
        &.{ 0, 0x20, 0, 0x20, 0, 0xA2, 0x20, 1, 0xA0, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0x96, 0x0B },
        &.{ 0, 0x20, 0, 0x9F, 0x9B, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0x63, 0x0B },
        &.{ 0, 0x20, 0, 0x8B, 0x43, 0x00, 0x00, 0x20, 0xC0, 0x98, 0x0B },
        &.{ 0, 0x20, 0, 0xAA, 0x0B },
        &.{ 0, 0x20, 0, 0xB7, 0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x40, 0xA2, 0x0B },
    };
    for (bodies) |bd| try tCodeFunc(&code, a, bd);
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    for (0..10) |_| {
        const r = try callFunc(a, inst, 0, &.{ WVal.f64v(3), WVal.f64v(2) });
        try std.testing.expectEqual(@as(f64, 11), r[0].f);
    }
    try std.testing.expect(inst.jit_fns[0] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 1, &.{ WVal.f32v(1.5), WVal.f32v(2.5) });
        try std.testing.expectEqual(@as(f32, 1.5), r[0].toF32());
    }
    try std.testing.expect(inst.jit_fns[1] != null);
    const mz = try callFunc(a, inst, 1, &.{ WVal.f32v(-@as(f32, 0)), WVal.f32v(0) });
    try std.testing.expect(mz[0].toF32() == 0 and std.math.signbit(mz[0].toF32()));
    const mn = try callFunc(a, inst, 1, &.{ WVal.f32v(std.math.nan(f32)), WVal.f32v(1) });
    try std.testing.expect(std.math.isNan(mn[0].toF32()));
    for (0..10) |_| {
        const r = try callFunc(a, inst, 2, &.{WVal.f64v(2.25)});
        try std.testing.expectEqual(@as(f64, 2), r[0].f);
    }
    try std.testing.expect(inst.jit_fns[2] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 3, &.{ WVal.f64v(1), WVal.f64v(2) });
        try std.testing.expectEqual(@as(i32, 1), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[3] != null);
    const cnan = try callFunc(a, inst, 3, &.{ WVal.f64v(std.math.nan(f64)), WVal.f64v(1) });
    try std.testing.expectEqual(@as(i32, 0), cnan[0].toI32());
    for (0..10) |_| {
        const r = try callFunc(a, inst, 4, &.{WVal.f32v(-3.5)});
        try std.testing.expectEqual(@as(f32, -3.5), r[0].toF32());
    }
    try std.testing.expect(inst.jit_fns[4] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 5, &.{WVal.f64v(3.7)});
        try std.testing.expectEqual(@as(i32, 3), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[5] != null);
    try std.testing.expectError(error.Trap, callFunc(a, inst, 5, &.{WVal.f64v(1e10)}));
    try std.testing.expectError(error.Trap, callFunc(a, inst, 5, &.{WVal.f64v(std.math.nan(f64))}));
    for (0..10) |_| {
        const r = try callFunc(a, inst, 6, &.{WVal.i32v(4)});
        try std.testing.expectEqual(@as(f64, 10), r[0].f);
    }
    try std.testing.expect(inst.jit_fns[6] != null);
}
test "wasm jit aarch64 simd" {
    if (builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        5,
        0x60, 1, 0x7F, 1, 0x7F,
        0x60, 2, 0x7B, 0x7B, 1, 0x7B,
        0x60, 1, 0x7F, 1, 0x7B,
        0x60, 1, 0x7B, 1, 0x7F,
        0x60, 2, 0x7B, 0x7F, 1, 0x7B,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 6, 1, 1, 0, 4, 1, 0 });
    try tSection(a, &bytes, 5, &.{ 1, 0, 1 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 6);
    const bodies = [_][]const u8{
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0xAE, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0x37, 0x0B },
        &.{ 0, 0x20, 0, 0xFD, 0x11, 0xFD, 0x1B, 0x02, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0x1C, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0xE4, 0x01, 0x0B },
        &.{ 1, 1, 0x7B, 0x41, 0x00, 0xFD, 0x00, 0x00, 0x00, 0x21, 0x01, 0x41, 0x00, 0x20, 0x01, 0xFD, 0x0B, 0x00, 0x00, 0x20, 0x01, 0xFD, 0x1B, 0x00, 0x0B },
    };
    for (bodies) |bd| try tCodeFunc(&code, a, bd);
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    const mem = inst.memories[0];
    for ([_]i32{ 10, 20, 30, 40 }, 0..) |v, i| std.mem.writeInt(i32, mem.data[i * 4 ..][0..4], v, .little);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 0, &.{ WVal.v128v(tI32Lanes(.{ 1, 2, 3, 4 })), WVal.v128v(tI32Lanes(.{ 10, 20, 30, 40 })) });
        try std.testing.expectEqualSlices(u8, &tI32Lanes(.{ 11, 22, 33, 44 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[0] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 1, &.{ WVal.v128v(tI32Lanes(.{ 1, 2, 3, 4 })), WVal.v128v(tI32Lanes(.{ 1, 9, 3, 9 })) });
        try std.testing.expectEqualSlices(u8, &tI32Lanes(.{ -1, 0, -1, 0 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[1] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 2, &.{WVal.i32v(7)});
        try std.testing.expectEqual(@as(i32, 7), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[2] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 3, &.{ WVal.v128v(tI32Lanes(.{ 1, 2, 3, 4 })), WVal.i32v(99) });
        try std.testing.expectEqualSlices(u8, &tI32Lanes(.{ 1, 99, 3, 4 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[3] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 4, &.{ WVal.v128v(tF32Lanes(.{ 1.5, 2.5, 3.5, 4.5 })), WVal.v128v(tF32Lanes(.{ 0.5, 0.5, 0.5, 0.5 })) });
        try std.testing.expectEqualSlices(u8, &tF32Lanes(.{ 2, 3, 4, 5 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[4] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 5, &.{WVal.i32v(0)});
        try std.testing.expectEqual(@as(i32, 10), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[5] != null);
}
test "wasm jit aarch64 simd2" {
    if (builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        5,
        0x60, 1, 0x7B, 1, 0x7F,
        0x60, 2, 0x7B, 0x7B, 1, 0x7B,
        0x60, 3, 0x7B, 0x7B, 0x7B, 1, 0x7B,
        0x60, 2, 0x7B, 0x7F, 1, 0x7B,
        0x60, 1, 0x7B, 1, 0x7B,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 16, 0, 0, 0, 0, 1, 1, 1, 1, 1, 2, 3, 3, 3, 3, 4, 4 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 16);
    const bodies = [_][]const u8{
        &.{ 0, 0x20, 0, 0xFD, 0xA4, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0xFD, 0x53, 0x0B },
        &.{ 0, 0x20, 0, 0xFD, 0x64, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0x0D, 31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0x0E, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0x20, 2, 0xFD, 0x52, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0x4F, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0x6B, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0x6C, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0xAD, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0xCC, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0xCE, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0xFD, 0x87, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0x8A, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0x65, 0x0B },
        &.{ 0, 0x20, 0, 0xFD, 0xA3, 0x01, 0x0B },
    };
    for (bodies) |bd| try tCodeFunc(&code, a, bd);
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    for (0..10) |_| {
        const r = try callFunc(a, inst, 0, &.{WVal.v128v(tI32Lanes(.{ @bitCast(@as(u32, 0x80000000)), -1, 0, 5 }))});
        try std.testing.expectEqual(@as(i32, 3), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[0] != null);
    for (0..10) |_| {
        const r0 = try callFunc(a, inst, 1, &.{WVal.v128v(tI32Lanes(.{ 0, 0, 0, 0 }))});
        try std.testing.expectEqual(@as(i32, 0), r0[0].toI32());
        const r1 = try callFunc(a, inst, 1, &.{WVal.v128v(tI32Lanes(.{ 0, 0, 1, 0 }))});
        try std.testing.expectEqual(@as(i32, 1), r1[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[1] != null);
    for (0..10) |_| {
        var bb: [16]u8 = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        bb[0] = 0x80;
        bb[2] = 0xFF;
        bb[4] = 0x80;
        const r = try callFunc(a, inst, 2, &.{WVal.v128v(bb)});
        try std.testing.expectEqual(@as(i32, 21), r[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[2] != null);
    for (0..10) |_| {
        var aa: [16]u8 = undefined;
        var bb: [16]u8 = undefined;
        for (0..16) |i| {
            aa[i] = @intCast(i + 1);
            bb[i] = @intCast(101 + i);
        }
        const r = try callFunc(a, inst, 3, &.{ WVal.v128v(aa), WVal.v128v(bb) });
        var exp: [16]u8 = undefined;
        for (0..16) |i| exp[i] = bb[15 - i];
        try std.testing.expectEqualSlices(u8, &exp, &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[3] != null);
    for (0..10) |_| {
        var aa: [16]u8 = undefined;
        var bb: [16]u8 = undefined;
        for (0..16) |i| {
            aa[i] = @intCast(i + 1);
            bb[i] = @intCast(15 - i);
        }
        const r = try callFunc(a, inst, 4, &.{ WVal.v128v(aa), WVal.v128v(bb) });
        var exp: [16]u8 = undefined;
        for (0..16) |i| exp[i] = @intCast(16 - i);
        try std.testing.expectEqualSlices(u8, &exp, &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[4] != null);
    for (0..10) |_| {
        var va: [16]u8 = undefined;
        var vb: [16]u8 = undefined;
        var vc: [16]u8 = undefined;
        for (0..16) |i| {
            va[i] = 0xFF;
            vb[i] = 0x11;
            vc[i] = if (i % 2 == 0) 0xFF else 0x00;
        }
        const r = try callFunc(a, inst, 5, &.{ WVal.v128v(va), WVal.v128v(vb), WVal.v128v(vc) });
        var exp: [16]u8 = undefined;
        for (0..16) |i| exp[i] = if (i % 2 == 0) 0xFF else 0x11;
        try std.testing.expectEqualSlices(u8, &exp, &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[5] != null);
    for (0..10) |_| {
        var va: [16]u8 = undefined;
        var vb: [16]u8 = undefined;
        for (0..16) |i| {
            va[i] = 0xFF;
            vb[i] = if (i % 2 == 0) 0xFF else 0x0F;
        }
        const r = try callFunc(a, inst, 6, &.{ WVal.v128v(va), WVal.v128v(vb) });
        var exp: [16]u8 = undefined;
        for (0..16) |i| exp[i] = if (i % 2 == 0) 0x00 else 0xF0;
        try std.testing.expectEqualSlices(u8, &exp, &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[6] != null);
    for (0..10) |_| {
        var va: [16]u8 = undefined;
        for (0..16) |i| va[i] = @intCast(i + 1);
        const r = try callFunc(a, inst, 7, &.{ WVal.v128v(va), WVal.i32v(9) });
        var exp: [16]u8 = undefined;
        for (0..16) |i| exp[i] = @intCast((@as(u32, @intCast(i + 1)) << 1) & 0xFF);
        try std.testing.expectEqualSlices(u8, &exp, &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[7] != null);
    for (0..10) |_| {
        const va = [_]u8{ 0x80, 0x7F, 0xFF, 0x40, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        const r = try callFunc(a, inst, 8, &.{ WVal.v128v(va), WVal.i32v(9) });
        try std.testing.expectEqualSlices(u8, &[_]u8{ 0xC0, 0x3F, 0xFF, 0x20, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[8] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 9, &.{ WVal.v128v(tI32Lanes(.{ @bitCast(@as(u32, 0x80000000)), -1, 0x1000, 7 })), WVal.i32v(36) });
        try std.testing.expectEqualSlices(u8, &tI32Lanes(.{ 0x08000000, 0x0FFFFFFF, 0x100, 0 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[9] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 10, &.{ WVal.v128v(tI64Lanes(.{ -16, 100 })), WVal.i32v(65) });
        try std.testing.expectEqualSlices(u8, &tI64Lanes(.{ -8, 50 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[10] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 11, &.{ WVal.v128v(tI64Lanes(.{ 5, -3 })), WVal.v128v(tI64Lanes(.{ 7, 3 })) });
        try std.testing.expectEqualSlices(u8, &tI64Lanes(.{ 12, 0 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[11] != null);
    for (0..10) |_| {
        const va = [_]u8{ 0x80, 0xFF, 0x7F, 0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        const r = try callFunc(a, inst, 12, &.{WVal.v128v(va)});
        try std.testing.expectEqualSlices(u8, &tI16Lanes(.{ -128, -1, 127, 1, 0, 0, 0, 0 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[12] != null);
    for (0..10) |_| {
        var va: [16]u8 = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        va[8] = 0x80;
        va[9] = 0xFF;
        va[10] = 0x01;
        const r = try callFunc(a, inst, 13, &.{WVal.v128v(va)});
        try std.testing.expectEqualSlices(u8, &tI16Lanes(.{ 128, 255, 1, 0, 0, 0, 0, 0 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[13] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 14, &.{ WVal.v128v(tI16Lanes(.{ 200, -200, 100, 0, -1, 1, 0, 0 })), WVal.v128v(tI32Lanes(.{ 0, 0, 0, 0 })) });
        try std.testing.expectEqualSlices(u8, &[_]u8{ 127, 0x80, 100, 0, 0xFF, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[14] != null);
    for (0..10) |_| {
        const r1 = try callFunc(a, inst, 15, &.{WVal.v128v(tI16Lanes(.{ 5, 5, 5, 5, 5, 5, 5, 5 }))});
        try std.testing.expectEqual(@as(i32, 1), r1[0].toI32());
        const r0 = try callFunc(a, inst, 15, &.{WVal.v128v(tI16Lanes(.{ 5, 5, 0, 5, 5, 5, 5, 5 }))});
        try std.testing.expectEqual(@as(i32, 0), r0[0].toI32());
    }
    try std.testing.expect(inst.jit_fns[15] != null);
}
test "wasm jit aarch64 simd3" {
    if (builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        2,
        0x60, 2, 0x7B, 0x7B, 1, 0x7B,
        0x60, 1, 0x7B, 1, 0x7B,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 14, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 14);
    const bodies = [_][]const u8{
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0xD6, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0xD8, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0xDB, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0x20, 1, 0xFD, 0xD7, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0xFD, 0xF8, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0xFD, 0xF9, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0xFD, 0xFA, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0xFD, 0xFB, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0xFD, 0xFC, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0xFD, 0xFD, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0xFD, 0xFE, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0xFD, 0xFF, 0x01, 0x0B },
        &.{ 0, 0x20, 0, 0xFD, 0x5E, 0x0B },
        &.{ 0, 0x20, 0, 0xFD, 0x5F, 0x0B },
    };
    for (bodies) |bd| try tCodeFunc(&code, a, bd);
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    for (0..10) |_| {
        const r = try callFunc(a, inst, 0, &.{ WVal.v128v(tI64Lanes(.{ 5, -3 })), WVal.v128v(tI64Lanes(.{ 5, 3 })) });
        try std.testing.expectEqualSlices(u8, &tI64Lanes(.{ -1, 0 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[0] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 1, &.{ WVal.v128v(tI64Lanes(.{ -1, 5 })), WVal.v128v(tI64Lanes(.{ 0, 5 })) });
        try std.testing.expectEqualSlices(u8, &tI64Lanes(.{ -1, 0 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[1] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 2, &.{ WVal.v128v(tI64Lanes(.{ -1, 5 })), WVal.v128v(tI64Lanes(.{ 0, 5 })) });
        try std.testing.expectEqualSlices(u8, &tI64Lanes(.{ 0, -1 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[2] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 3, &.{ WVal.v128v(tI64Lanes(.{ 5, -3 })), WVal.v128v(tI64Lanes(.{ 5, 3 })) });
        try std.testing.expectEqualSlices(u8, &tI64Lanes(.{ 0, -1 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[3] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 4, &.{WVal.v128v(tF32Lanes(.{ 1.9, -1.9, 3e9, -3e9 }))});
        try std.testing.expectEqualSlices(u8, &tI32Lanes(.{ 1, -1, 2147483647, @bitCast(@as(u32, 0x80000000)) }), &r[0].v);
        const rn = try callFunc(a, inst, 4, &.{WVal.v128v(tF32Lanes(.{ std.math.nan(f32), 0, 0, 0 }))});
        try std.testing.expectEqualSlices(u8, &tI32Lanes(.{ 0, 0, 0, 0 }), &rn[0].v);
    }
    try std.testing.expect(inst.jit_fns[4] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 5, &.{WVal.v128v(tF32Lanes(.{ -1.5, 2.9, 5e9, std.math.nan(f32) }))});
        try std.testing.expectEqualSlices(u8, &tI32Lanes(.{ 0, 2, -1, 0 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[5] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 6, &.{WVal.v128v(tI32Lanes(.{ 3, -2, 1000000, 0 }))});
        try std.testing.expectEqualSlices(u8, &tF32Lanes(.{ 3, -2, 1000000, 0 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[6] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 7, &.{WVal.v128v(tI32Lanes(.{ 3, @bitCast(@as(u32, 0xFFFFFFFF)), 0, 7 }))});
        try std.testing.expectEqualSlices(u8, &tF32Lanes(.{ 3, 4294967296.0, 0, 7 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[7] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 8, &.{WVal.v128v(tF64Lanes(.{ 1.9, -2.9 }))});
        try std.testing.expectEqualSlices(u8, &tI32Lanes(.{ 1, -2, 0, 0 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[8] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 9, &.{WVal.v128v(tF64Lanes(.{ -1.5, 3e9 }))});
        try std.testing.expectEqualSlices(u8, &tI32Lanes(.{ 0, @bitCast(@as(u32, 3000000000)), 0, 0 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[9] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 10, &.{WVal.v128v(tI32Lanes(.{ 5, -7, 999, 999 }))});
        try std.testing.expectEqualSlices(u8, &tF64Lanes(.{ 5, -7 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[10] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 11, &.{WVal.v128v(tI32Lanes(.{ @bitCast(@as(u32, 0xFFFFFFFF)), 3, 0, 0 }))});
        try std.testing.expectEqualSlices(u8, &tF64Lanes(.{ 4294967295.0, 3 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[11] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 12, &.{WVal.v128v(tF64Lanes(.{ 1.5, -2.25 }))});
        try std.testing.expectEqualSlices(u8, &tF32Lanes(.{ 1.5, -2.25, 0, 0 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[12] != null);
    for (0..10) |_| {
        const r = try callFunc(a, inst, 13, &.{WVal.v128v(tF32Lanes(.{ 1.5, -2.25, 9, 9 }))});
        try std.testing.expectEqualSlices(u8, &tF64Lanes(.{ 1.5, -2.25 }), &r[0].v);
    }
    try std.testing.expect(inst.jit_fns[13] != null);
}
test "wasm gc subtype validation rejects invalid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad_final = [_]u8{ 2, 0x5F, 1, 0x7F, 1, 0x50, 1, 0x00, 0x5F, 2, 0x7F, 1, 0x7F, 1 };
    var b1 = try tModule(a);
    try tSection(a, &b1, 1, &bad_final);
    try std.testing.expectError(error.InvalidWasm, parseModule(a, b1.items));
    const bad_fewer = [_]u8{ 2, 0x50, 0, 0x5F, 2, 0x7F, 1, 0x7F, 1, 0x50, 1, 0x00, 0x5F, 1, 0x7F, 1 };
    var b2 = try tModule(a);
    try tSection(a, &b2, 1, &bad_fewer);
    try std.testing.expectError(error.InvalidWasm, parseModule(a, b2.items));
    const bad_type = [_]u8{ 2, 0x50, 0, 0x5F, 1, 0x7F, 0, 0x50, 1, 0x00, 0x5F, 1, 0x7E, 0 };
    var b3 = try tModule(a);
    try tSection(a, &b3, 1, &bad_type);
    try std.testing.expectError(error.InvalidWasm, parseModule(a, b3.items));
    const bad_mut = [_]u8{ 2, 0x50, 0, 0x5F, 1, 0x7F, 1, 0x50, 1, 0x00, 0x5F, 1, 0x7F, 0 };
    var b4 = try tModule(a);
    try tSection(a, &b4, 1, &bad_mut);
    try std.testing.expectError(error.InvalidWasm, parseModule(a, b4.items));
    const good = [_]u8{ 2, 0x50, 0, 0x5F, 1, 0x7F, 0, 0x50, 1, 0x00, 0x5F, 2, 0x7F, 0, 0x7E, 0 };
    var b5 = try tModule(a);
    try tSection(a, &b5, 1, &good);
    const m5 = try parseModule(a, b5.items);
    try std.testing.expectEqual(@as(usize, 2), m5.types.len);
    try std.testing.expect(!m5.types[0].final);
    try std.testing.expect(m5.types[1].final);
}
test "wasm gc collector sweeps unreachable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = try tModule(a);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(a);
    try p.appendSlice(a, &.{
        3,
        0x5F, 1, 0x7F, 1,
        0x60, 1, 0x7F, 0,
        0x60, 0, 1, 0x7F,
    });
    try tSection(a, &bytes, 1, p.items);
    try tSection(a, &bytes, 3, &.{ 2, 1, 2 });
    try tSection(a, &bytes, 6, &.{ 1, 0x63, 0x00, 1, 0xD0, 0x00, 0x0B });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 2);
    try tCodeFunc(&code, a, &.{ 1, 1, 0x63, 0x00, 0x02, 0x40, 0x03, 0x40, 0x20, 0, 0x45, 0x0D, 1, 0x41, 0x07, 0xFB, 0x00, 0x22, 1, 0x1A, 0x20, 0, 0x41, 0x01, 0x6B, 0x21, 0, 0x0C, 0, 0x0B, 0x0B, 0x41, 0xE8, 0x07, 0xFB, 0x00, 0x24, 0, 0x0B });
    try tCodeFunc(&code, a, &.{ 0, 0x23, 0, 0xFB, 0x02, 0, 0, 0x0B });
    try tSection(a, &bytes, 10, code.items);
    const mod = try parseModule(a, bytes.items);
    const inst = try instantiate(a, mod, .{});
    _ = try callFunc(a, inst, 0, &.{WVal.i32v(6000)});
    collectGarbage(inst);
    try std.testing.expectEqual(@as(usize, 1), inst.heap_objs.items.len);
    const r = try callFunc(a, inst, 1, &.{});
    try std.testing.expectEqual(@as(i32, 1000), r[0].toI32());
}

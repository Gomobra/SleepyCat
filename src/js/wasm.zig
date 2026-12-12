const std = @import("std");

pub const Error = error{ InvalidWasm, Trap, OutOfMemory };

pub const ValType = enum { i32, i64, f32, f64, funcref, externref, v128 };

pub const FuncType = struct { params: []ValType, results: []ValType };

pub const WVal = struct {
    kind: ValType = .i32,
    i: i64 = 0,
    f: f64 = 0,
    func_inst: ?*Instance = null,
    func_idx: u32 = 0,
    is_null_ref: bool = true,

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
            .funcref, .externref => .{ .kind = kind, .is_null_ref = true },
            .v128 => .{ .kind = .v128 },
        };
    }
};

pub const Limits = struct { min: u32, max: ?u32 };

pub const Memory = struct {
    data: []u8,
    max_pages: ?u32,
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
    types: []FuncType,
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
const CallIndirect = struct { type_idx: u32, table_idx: u32 };
const Imm = union(enum) {
    none,
    u32v: u32,
    i32v: i32,
    i64v: i64,
    f32v: f32,
    f64v: f64,
    memarg: MemArg,
    call_indirect: CallIndirect,
    pair: [2]u32,
    br_table: []u32,
    block: BlockSig,
    heap_type: i32,
};
const BlockSig = struct { params: usize = 0, results: usize = 0 };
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
        else => return error.InvalidWasm,
    };
}
fn parseLimits(r: *Reader) Error!Limits {
    const flags = try r.uleb();
    const min: u32 = @intCast(try r.uleb());
    var max: ?u32 = null;
    if (flags == 1 or flags == 3) max = @intCast(try r.uleb());
    return .{ .min = min, .max = max };
}
fn parseBlockSig(r: *Reader, types: []const FuncType) Error!BlockSig {
    const bt = try r.sleb();
    if (bt >= 0) {
        const idx: usize = @intCast(bt);
        if (idx >= types.len) return error.InvalidWasm;
        return .{ .params = types[idx].params.len, .results = types[idx].results.len };
    }
    if (bt == -64) return .{};
    return .{ .params = 0, .results = 1 };
}
const SeqResult = struct { instrs: []Instr, terminator: enum { end, else_ } };
fn parseSeq(alloc: std.mem.Allocator, r: *Reader, types: []const FuncType) Error!SeqResult {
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
            0x00, 0x01, 0x0F, 0x1A, 0x1B, 0x45, 0xD1 => {
                try out.append(alloc, .{ .op = op_byte });
            },
            0x0C, 0x0D, 0x10, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0xD2 => {
                const v: u32 = @intCast(try r.uleb());
                try out.append(alloc, .{ .op = op_byte, .imm = .{ .u32v = v } });
            },
            0x0E => {
                const n: usize = @intCast(try r.uleb());
                var labels = try alloc.alloc(u32, n + 1);
                for (0..n + 1) |i| labels[i] = @intCast(try r.uleb());
                try out.append(alloc, .{ .op = op_byte, .imm = .{ .br_table = labels } });
            },
            0x11 => {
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
            0xFB => return error.InvalidWasm,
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
    var types: std.ArrayList(FuncType) = .empty;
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
                for (0..n) |_| try types.append(alloc, try parseFuncType(alloc, &r));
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
const Flow = union(enum) { normal, br: u32, return_ };
const BlockCtx = struct { entry_len: usize, params: usize, results: usize, is_loop: bool };
const Frame = struct {
    inst: *Instance,
    locals: []WVal,
    stack: std.ArrayList(WVal),
    blocks: std.ArrayList(BlockCtx),
    result_arity: usize,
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
            const expected = inst.module.types[ci.type_idx];
            const actual = funcTypeOf(target_inst, elem.func_idx) catch return trap(inst, "undefined element");
            if (!funcTypeEql(expected, actual)) return trap(inst, "call_indirect type mismatch");
            const args = try popArgs(f, expected.params.len);
            const results = try callFunc(inst.alloc, target_inst, elem.func_idx, args);
            for (results) |r| try push(f, r);
            return .normal;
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
fn popU64(f: *Frame) Error!u64 {
    return (try pop(f)).toU64();
}
fn evalConstExpr(inst: *Instance, expr: []const Instr) Error!WVal {
    var frame = Frame{ .inst = inst, .locals = &.{}, .stack = .empty, .blocks = .empty, .result_arity = 1 };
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
        funcs[module.import_counts.funcs + i] = .{ .wasm = .{ .ty = module.types[tidx], .locals = module.codes[i].locals, .body = module.codes[i].body, .instance = inst } };
    }
    const memories = try alloc.alloc(*Memory, module.import_counts.memories + module.memories.len);
    for (imports.memories, 0..) |mem, i| memories[i] = mem;
    for (module.memories, 0..) |lim, i| {
        const mem = try alloc.create(Memory);
        mem.* = .{ .data = try alloc.alloc(u8, @as(usize, lim.min) * 65536), .max_pages = lim.max };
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
    if (func_idx >= inst.funcs.len) return trap(inst, "unknown function");
    const fi = inst.funcs[func_idx];
    switch (fi) {
        .host => |h| {
            var out = try alloc.alloc(WVal, h.ty.results.len);
            for (h.ty.results, 0..) |rt, i| out[i] = WVal.zero(rt);
            const n = h.call(h.ctx, args, out) catch return trap(inst, "host function trapped");
            if (n != h.ty.results.len) return trap(inst, "host function trapped");
            return out;
        },
        .wasm => |w| {
            inst.call_depth += 1;
            defer inst.call_depth -= 1;
            if (inst.call_depth > 10000) return trap(inst, "call stack exhausted");
            const locals = try alloc.alloc(WVal, w.ty.params.len + w.locals.len);
            defer alloc.free(locals);
            for (args, 0..) |a, i| {
                if (i < locals.len) locals[i] = a;
            }
            for (w.locals, 0..) |lt, i| locals[w.ty.params.len + i] = WVal.zero(lt);
            var frame = Frame{ .inst = inst, .locals = locals, .stack = .empty, .blocks = .empty, .result_arity = w.ty.results.len };
            defer frame.stack.deinit(alloc);
            defer frame.blocks.deinit(alloc);
            _ = try execSeq(&frame, w.body);
            const arity = w.ty.results.len;
            if (frame.stack.items.len < arity) return trap(inst, "stack underflow");
            const results = try alloc.alloc(WVal, arity);
            @memcpy(results, frame.stack.items[frame.stack.items.len - arity ..]);
            return results;
        },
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
    const ty = mod.types[0];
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

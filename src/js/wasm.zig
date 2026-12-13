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
    notify_gen: std.atomic.Value(u64) = .init(0),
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

pub const ImportKind = enum { func, table, memory, global };
pub const TableType = struct { elem: ValType, limits: Limits };
pub const GlobalType = struct { ty: ValType, mutable: bool };
pub const Import = struct {
    module: []const u8,
    name: []const u8,
    kind: ImportKind,
    type_idx: u32 = 0,
    table_type: TableType = .{ .elem = .funcref, .limits = .{ .min = 0, .max = null } },
    limits: Limits = .{ .min = 0, .max = null },
    global_type: GlobalType = .{ .ty = .i32, .mutable = false },
};
pub const Export = struct { name: []const u8, kind: ImportKind, index: u32 };
pub const GlobalDef = struct { ty: ValType, mutable: bool, init: []Instr };
pub const ElemItem = union(enum) { func_idx: u32, expr: []Instr };
pub const ElemSegRaw = struct {
    kind: u32,
    table_idx: u32 = 0,
    offset: ?[]Instr = null,
    items: []ElemItem = &.{},
    elem_type: ValType = .funcref,
};
pub const DataSegRaw = struct {
    mem_idx: u32 = 0,
    offset: ?[]Instr = null,
    bytes: []const u8 = &.{},
};
pub const CodeFunc = struct { locals: []ValType, body: []Instr };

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

pub const MemArg = struct { align_: u32, offset: u64, mem_idx: u32 = 0 };
pub const MemLane = struct { memarg: MemArg, lane: u32 };
pub const BrCastImm = struct { flags: u8, label: u32, ht1: i32, ht2: i32 };
pub const CallIndirect = struct { type_idx: u32, table_idx: u32 };
pub const Imm = union(enum) {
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
pub const BlockSig = struct { params: usize = 0, results: usize = 0, params_t: []const ValType = &.{}, results_t: []const ValType = &.{} };
pub const BT_I32 = [_]ValType{.i32};
pub const BT_I64 = [_]ValType{.i64};
pub const BT_F32 = [_]ValType{.f32};
pub const BT_F64 = [_]ValType{.f64};
pub const BT_V128 = [_]ValType{.v128};
pub const BT_REF = [_]ValType{.ref_null};
pub const TT_2I32 = [_]ValType{ .i32, .i32 };
pub const TT_2I64 = [_]ValType{ .i64, .i64 };
pub const TT_2F32 = [_]ValType{ .f32, .f32 };
pub const TT_2F64 = [_]ValType{ .f64, .f64 };
pub const TT_I32I64 = [_]ValType{ .i32, .i64 };
pub const TT_I32F32 = [_]ValType{ .i32, .f32 };
pub const TT_I32F64 = [_]ValType{ .i32, .f64 };
pub const Instr = struct {
    op: u16,
    imm: Imm = .none,
    body: []Instr = &.{},
    else_body: []Instr = &.{},
};

pub const parseModule = @import("wasm_parse.zig").parseModule;
const Frame = @import("wasm_interp.zig").Frame;
const trap = @import("wasm_interp.zig").trap;
const pop = @import("wasm_interp.zig").pop;
const funcTypeEql = @import("wasm_interp.zig").funcTypeEql;
const atomicNotifyAt = @import("wasm_interp.zig").atomicNotifyAt;
const collectGarbage = @import("wasm_interp.zig").collectGarbage;
pub const funcTypeOf = @import("wasm_interp.zig").funcTypeOf;
const execSeq = @import("wasm_interp.zig").execSeq;
const registerFrame = @import("wasm_interp.zig").registerFrame;
const unregisterFrame = @import("wasm_interp.zig").unregisterFrame;
pub fn slotCount(t: ValType) usize {
    return if (t == .v128) 2 else 1;
}
pub fn slotsOf(types: []const ValType) usize {
    var n: usize = 0;
    for (types) |t| n += slotCount(t);
    return n;
}
const Gen = @import("wasm_jit_x86.zig").Gen;
const JitCompiled = @import("wasm_jit_x86.zig").JitCompiled;
extern "kernel32" fn VirtualAlloc(ptr: ?[*]u8, size: usize, alloc_type: u32, protect: u32) callconv(.winapi) ?[*]u8;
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
const A64Gen = @import("wasm_jit_a64.zig").A64Gen;
const JitCompiledA64 = @import("wasm_jit_a64.zig").JitCompiledA64;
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
pub fn popU64(f: *Frame) Error!u64 {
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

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
const popU64 = root.popU64;
const callFunc = root.callFunc;
pub fn trap(inst: *Instance, msg: []const u8) Error {
    inst.trap_msg = msg;
    return error.Trap;
}
const TailCall = struct { inst: *Instance, func_idx: u32, args: []WVal };
const Flow = union(enum) { normal, br: u32, return_, tail_call: TailCall };
const BlockCtx = struct { entry_len: usize, params: usize, results: usize, is_loop: bool };
pub const Frame = struct {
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
pub fn pop(f: *Frame) Error!WVal {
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
pub fn execSeq(f: *Frame, seq: []const Instr) Error!Flow {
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
pub fn funcTypeOf(inst: *Instance, idx: u32) Error!FuncType {
    if (idx >= inst.funcs.len) return error.Trap;
    return switch (inst.funcs[idx]) {
        .wasm => |w| w.ty,
        .host => |h| h.ty,
    };
}
pub fn funcTypeEql(a: FuncType, b: FuncType) bool {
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
pub fn atomicNotifyAt(mem: *Memory, p32: *u32, count: i32) i32 {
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
pub fn registerFrame(inst: *Instance, f: *Frame) void {
    inst.frames.append(inst.alloc, f) catch {
        inst.frames_tracked = false;
    };
}
pub fn unregisterFrame(inst: *Instance, f: *Frame) void {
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

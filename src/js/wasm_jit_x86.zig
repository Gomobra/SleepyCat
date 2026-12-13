const std = @import("std");
const builtin = @import("builtin");
const root = @import("wasm.zig");
const ValType = root.ValType;
const WVal = root.WVal;
const Instance = root.Instance;
const Instr = root.Instr;
const WasmFunc = root.WasmFunc;
const JitCtx = root.JitCtx;
const FuncType = root.FuncType;
const Memory = root.Memory;
const funcTypeOf = root.funcTypeOf;
const slotsOf = root.slotsOf;
const slotCount = root.slotCount;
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
const Error = root.Error;
extern "kernel32" fn VirtualAlloc(ptr: ?[*]u8, size: usize, alloc_type: u32, protect: u32) callconv(.winapi) ?[*]u8;
pub const JitLabel = struct { patches: std.ArrayList(usize), pos: ?usize = null };
const GenBlock = struct { start_h: usize, start_v: usize, params_slots: usize, results_slots: usize, params_t: []const ValType, results_t: []const ValType, is_loop: bool, start_label: usize, end_label: usize };
const BinKind = enum { add, sub, mul, div_s, div_u, rem_s, rem_u, and_, or_, xor_, shl, shr_s, shr_u, rotl, rotr };
pub const Gen = struct {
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

    pub fn e8(self: *Gen, b: u8) Error!void {
        try self.code.append(self.alloc, b);
    }
    pub fn e32(self: *Gen, v: i32) Error!void {
        var t: [4]u8 = undefined;
        std.mem.writeInt(i32, &t, v, .little);
        try self.code.appendSlice(self.alloc, &t);
    }
    fn e64(self: *Gen, v: u64) Error!void {
        var t: [8]u8 = undefined;
        std.mem.writeInt(u64, &t, v, .little);
        try self.code.appendSlice(self.alloc, &t);
    }
    pub fn newLabel(self: *Gen) Error!usize {
        try self.labels.append(self.alloc, .{ .patches = .empty });
        return self.labels.items.len - 1;
    }
    pub fn bind(self: *Gen, id: usize) Error!void {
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
    pub fn jmpLabel(self: *Gen, id: usize) Error!void {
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
    pub fn walkSeq(self: *Gen, seq: []const Instr) Error!void {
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
    pub fn emitPrologue(self: *Gen) Error!void {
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
    pub fn emitEpilogue(self: *Gen) Error!void {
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
pub const JitCompiled = struct { bytes: []u8, max_h: usize, callbuf: usize };

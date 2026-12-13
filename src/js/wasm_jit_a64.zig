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
const JitLabel = @import("wasm_jit_x86.zig").JitLabel;
const A64Block = struct { start_h: usize, start_v: usize, params_slots: usize, results_slots: usize, params_t: []const ValType, results_t: []const ValType, is_loop: bool, start_label: usize, end_label: usize };
pub const A64Gen = struct {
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

    pub fn e32(self: *A64Gen, w: u32) Error!void {
        var t: [4]u8 = undefined;
        std.mem.writeInt(u32, &t, w, .little);
        try self.code.appendSlice(self.alloc, &t);
    }
    pub fn newLabel(self: *A64Gen) Error!usize {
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
    pub fn bind(self: *A64Gen, id: usize) Error!void {
        const target = self.code.items.len;
        self.labels.items[id].pos = target;
        const patches = self.labels.items[id].patches.items;
        for (patches) |pp| {
            const cur = std.mem.readInt(u32, self.code.items[pp..][0..4], .little);
            try self.writePatch((cur & 0xFC000000) == 0x14000000, pp, target);
        }
    }
    pub fn jmpLabel(self: *A64Gen, id: usize) Error!void {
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
    pub fn walkSeq(self: *A64Gen, seq: []const Instr) Error!void {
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
    pub fn emitPrologue(self: *A64Gen) Error!void {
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
    pub fn emitEpilogue(self: *A64Gen) Error!void {
        try self.e32(0xF9000000 | ((@offsetOf(JitCtx, "sp") / 8) << 10) | (21 << 5) | 22);
        const save_regs = [_]u32{ 29, 30, 19, 20, 21, 22, 23, 24, 25, 26 };
        for (save_regs, 0..) |r, i| {
            try self.e32(0xF9400000 | (@as(u32, @intCast(i)) << 10) | (31 << 5) | r);
        }
        try self.addImm(31, 31, 80);
        try self.e32(0xD65F03C0);
    }
};
pub const JitCompiledA64 = struct { bytes: []u8, max_h: usize, callbuf: usize };

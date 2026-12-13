const std = @import("std");
const builtin = @import("builtin");
const root = @import("engine.zig");
const Expr = root.Expr;
const Stmt = root.Stmt;
const JsJitCtx = root.JsJitCtx;
const JsLoop = root.JsLoop;
const JsJitLabel = root.JsJitLabel;
const Error = root.Error;
const JsPatchA = struct { pp: usize, cond: u8 };
const JsJitLabelA = struct { patches: std.ArrayList(JsPatchA) = .empty, pos: ?usize = null };
pub const JsGenA = struct {
    alloc: std.mem.Allocator,
    code: std.ArrayList(u8) = .empty,
    labels: std.ArrayList(JsJitLabelA) = .empty,
    loops: std.ArrayList(JsLoop) = .empty,
    names: []const []const u8 = &.{},
    cur_h: usize = 0,
    max_h: usize = 0,
    failed: bool = false,
    epilogue: usize = 0,

    pub fn e32(self: *JsGenA, w: u32) Error!void {
        var t: [4]u8 = undefined;
        std.mem.writeInt(u32, &t, w, .little);
        try self.code.appendSlice(self.alloc, &t);
    }
    pub fn newLabel(self: *JsGenA) Error!usize {
        try self.labels.append(self.alloc, .{});
        return self.labels.items.len - 1;
    }
    fn writePatchA(self: *JsGenA, pp: usize, cond: u8, target: usize) void {
        const disp: i64 = @as(i64, @intCast(target)) - @as(i64, @intCast(pp));
        const q: i64 = @divFloor(disp, 4);
        var w: u32 = undefined;
        if (cond == 255) {
            w = 0x14000000 | @as(u32, @intCast(@mod(q, 67108864)));
        } else {
            w = 0x54000000 | (@as(u32, @intCast(@mod(q, 524288))) << 5) | cond;
        }
        var t: [4]u8 = undefined;
        std.mem.writeInt(u32, &t, w, .little);
        @memcpy(self.code.items[pp..][0..4], &t);
    }
    pub fn bind(self: *JsGenA, id: usize) Error!void {
        const pos = self.code.items.len;
        self.labels.items[id].pos = pos;
        for (self.labels.items[id].patches.items) |pt| self.writePatchA(pt.pp, pt.cond, pos);
    }
    fn patchOrQueue(self: *JsGenA, id: usize, pp: usize, cond: u8) Error!void {
        if (self.labels.items[id].pos) |target| {
            self.writePatchA(pp, cond, target);
        } else {
            try self.labels.items[id].patches.append(self.alloc, .{ .pp = pp, .cond = cond });
        }
    }
    pub fn jmpLabel(self: *JsGenA, id: usize) Error!void {
        const pp = self.code.items.len;
        try self.e32(0x14000000);
        try self.patchOrQueue(id, pp, 255);
    }
    fn jccLabel(self: *JsGenA, cc: u8, id: usize) Error!void {
        const pp = self.code.items.len;
        try self.e32(0x54000000 | @as(u32, cc));
        try self.patchOrQueue(id, pp, cc);
    }
    pub fn movImm64(self: *JsGenA, rd: u32, v: u64) Error!void {
        try self.e32(0xD2800000 | (@as(u32, @intCast(v & 0xFFFF)) << 5) | rd);
        if ((v >> 16) & 0xFFFF != 0) try self.e32(0xF2A00000 | (@as(u32, @intCast((v >> 16) & 0xFFFF)) << 5) | rd);
        if ((v >> 32) & 0xFFFF != 0) try self.e32(0xF2C00000 | (@as(u32, @intCast((v >> 32) & 0xFFFF)) << 5) | rd);
        if ((v >> 48) & 0xFFFF != 0) try self.e32(0xF2E00000 | (@as(u32, @intCast((v >> 48) & 0xFFFF)) << 5) | rd);
    }
    fn movImm32(self: *JsGenA, rd: u32, v: u32) Error!void {
        try self.e32(0x52800000 | ((v & 0xFFFF) << 5) | rd);
        if ((v >> 16) & 0xFFFF != 0) try self.e32(0x72A00000 | (((v >> 16) & 0xFFFF) << 5) | rd);
    }
    fn loadSlot(self: *JsGenA, reg: u32, disp: i32) Error!void {
        if (disp == 0) {
            try self.e32(0xF9400000 | (20 << 5) | reg);
        } else {
            try self.e32(0xD1000000 | (@as(u32, @intCast(-disp)) << 10) | (20 << 5) | 27);
            try self.e32(0xF9400000 | (27 << 5) | reg);
        }
    }
    fn storeSlot(self: *JsGenA, reg: u32) Error!void {
        try self.e32(0xF9000000 | (20 << 5) | reg);
    }
    pub fn popTo(self: *JsGenA, reg: u32) Error!void {
        try self.e32(0xD1000000 | (8 << 10) | (20 << 5) | 20);
        try self.loadSlot(reg, 0);
        self.cur_h -= 1;
    }
    fn pushFrom(self: *JsGenA, reg: u32) Error!void {
        try self.storeSlot(reg);
        try self.e32(0x91000000 | (8 << 10) | (20 << 5) | 20);
        self.cur_h += 1;
        if (self.cur_h > self.max_h) self.max_h = self.cur_h;
    }
    fn dropTop(self: *JsGenA) Error!void {
        try self.e32(0xD1000000 | (8 << 10) | (20 << 5) | 20);
        self.cur_h -= 1;
    }
    fn pushConstBits(self: *JsGenA, bits: u64) Error!void {
        try self.movImm64(23, bits);
        try self.pushFrom(23);
    }
    fn slotOf(self: *JsGenA, name: []const u8) ?usize {
        for (self.names, 0..) |n, i| {
            if (std.mem.eql(u8, n, name)) return i;
        }
        return null;
    }
    fn loadLocal(self: *JsGenA, idx: usize) Error!void {
        const off: u32 = @intCast(idx * 8);
        if (off <= 32760) {
            try self.e32(0xF9400000 | ((off / 8) << 10) | (21 << 5) | 23);
        } else {
            try self.movImm64(27, off);
            try self.e32(0x8B000000 | (27 << 16) | (21 << 5) | 24);
            try self.e32(0xF9400000 | (24 << 5) | 23);
        }
        try self.pushFrom(23);
    }
    fn storeLocalFromReg(self: *JsGenA, idx: usize, reg: u32) Error!void {
        const off: u32 = @intCast(idx * 8);
        if (off <= 32760) {
            try self.e32(0xF9000000 | ((off / 8) << 10) | (21 << 5) | reg);
        } else {
            try self.movImm64(27, off);
            try self.e32(0x8B000000 | (27 << 16) | (21 << 5) | 24);
            try self.e32(0xF9000000 | (24 << 5) | reg);
        }
    }
    fn storeLocalFromTop(self: *JsGenA, idx: usize) Error!void {
        try self.loadSlot(23, -8);
        try self.storeLocalFromReg(idx, 23);
    }
    fn fmovD0X23(self: *JsGenA) Error!void {
        try self.e32(0x9E670000 | (23 << 5) | 0);
    }
    fn jumpIfFalsy(self: *JsGenA, label: usize) Error!void {
        try self.popTo(23);
        try self.fmovD0X23();
        try self.e32(0x1E602008);
        try self.jccLabel(0, label);
        try self.jccLabel(6, label);
    }
    fn jumpIfTruthy(self: *JsGenA, label: usize) Error!void {
        try self.popTo(23);
        try self.fmovD0X23();
        try self.e32(0x1E602008);
        try self.jccLabel(1, label);
    }
    fn emitCallFmod(self: *JsGenA) Error!void {
        try self.e32(0xF9400000 | (2 << 10) | (19 << 5) | 24);
        try self.e32(0xD63F0000 | (24 << 5));
    }
    fn emitFloatBinop(self: *JsGenA, kind: enum { add, sub, mul, div, mod }) Error!void {
        try self.popTo(24);
        try self.popTo(23);
        try self.fmovD0X23();
        try self.e32(0x9E670000 | (24 << 5) | 1);
        switch (kind) {
            .add => try self.e32(0x1E602800 | (1 << 16)),
            .sub => try self.e32(0x1E603800 | (1 << 16)),
            .mul => try self.e32(0x1E600800 | (1 << 16)),
            .div => try self.e32(0x1E601800 | (1 << 16)),
            .mod => try self.emitCallFmod(),
        }
        try self.e32(0x9E660000 | 23);
        try self.pushFrom(23);
    }
    fn emitCmp(self: *JsGenA, op: []const u8) Error!void {
        try self.popTo(24);
        try self.popTo(23);
        try self.fmovD0X23();
        try self.e32(0x9E670000 | (24 << 5) | 1);
        try self.e32(0x1E602000 | (1 << 16));
        const nanL = try self.newLabel();
        const endL = try self.newLabel();
        try self.jccLabel(6, nanL);
        try self.movImm32(24, 1);
        const cc: u32 = if (std.mem.eql(u8, op, "==") or std.mem.eql(u8, op, "===")) 0 else if (std.mem.eql(u8, op, "!=") or std.mem.eql(u8, op, "!==")) 1 else if (std.mem.eql(u8, op, "<")) 11 else if (std.mem.eql(u8, op, ">")) 12 else if (std.mem.eql(u8, op, "<=")) 13 else 10;
        try self.e32(0x1A800000 | (31 << 16) | (cc << 12) | (24 << 5) | 23);
        try self.jmpLabel(endL);
        try self.bind(nanL);
        try self.movImm32(23, if (std.mem.eql(u8, op, "!=") or std.mem.eql(u8, op, "!==")) 1 else 0);
        try self.bind(endL);
        try self.e32(0x1E620000 | (23 << 5) | 0);
        try self.e32(0x9E660000 | 23);
        try self.pushFrom(23);
    }
    fn emitToInt32Top(self: *JsGenA) Error!void {
        try self.popTo(23);
        try self.fmovD0X23();
        try self.movImm64(24, @bitCast(@as(f64, 4294967296.0)));
        try self.e32(0x9E670000 | (24 << 5) | 1);
        try self.emitCallFmod();
        try self.e32(0x1E780000 | 23);
        try self.pushFrom(23);
    }
    fn emitBitwiseBinop(self: *JsGenA, kind: enum { and_, or_, xor_, shl, shr_s, shr_u }) Error!void {
        try self.emitToInt32Top();
        try self.popTo(24);
        try self.emitToInt32Top();
        try self.popTo(23);
        switch (kind) {
            .and_ => try self.e32(0x0A000000 | (24 << 16) | (23 << 5) | 23),
            .or_ => try self.e32(0x2A000000 | (24 << 16) | (23 << 5) | 23),
            .xor_ => try self.e32(0x4A000000 | (24 << 16) | (23 << 5) | 23),
            .shl => try self.e32(0x1AC02000 | (24 << 16) | (23 << 5) | 23),
            .shr_s => try self.e32(0x1AC02800 | (24 << 16) | (23 << 5) | 23),
            .shr_u => try self.e32(0x1AC02400 | (24 << 16) | (23 << 5) | 23),
        }
        try self.pushFrom(23);
    }
    pub fn retTop(self: *JsGenA) Error!void {
        try self.popTo(23);
        try self.fmovD0X23();
        try self.jmpLabel(self.epilogue);
    }
    pub fn genExpr(self: *JsGenA, e: *Expr) Error!void {
        if (self.failed) return;
        switch (e.*) {
            .num => |v| try self.pushConstBits(@bitCast(v)),
            .boolv => |b| try self.pushConstBits(@bitCast(@as(f64, if (b) 1 else 0))),
            .undef => try self.pushConstBits(0x7FF8000000000000),
            .nullv => {
                try self.movImm64(23, 0);
                try self.pushFrom(23);
            },
            .ident => |name| {
                const idx = self.slotOf(name) orelse {
                    self.failed = true;
                    return;
                };
                try self.loadLocal(idx);
            },
            .unary => |u| {
                if (std.mem.eql(u8, u.op, "-")) {
                    try self.genExpr(u.operand);
                    try self.popTo(23);
                    try self.movImm64(24, 0x8000000000000000);
                    try self.e32(0xCA000000 | (24 << 16) | (23 << 5) | 23);
                    try self.pushFrom(23);
                } else if (std.mem.eql(u8, u.op, "+")) {
                    try self.genExpr(u.operand);
                } else if (std.mem.eql(u8, u.op, "!")) {
                    try self.genExpr(u.operand);
                    try self.popTo(23);
                    try self.fmovD0X23();
                    try self.e32(0x1E602008);
                    const l1 = try self.newLabel();
                    const l2 = try self.newLabel();
                    try self.jccLabel(0, l1);
                    try self.jccLabel(6, l1);
                    try self.movImm64(23, 0);
                    try self.jmpLabel(l2);
                    try self.bind(l1);
                    try self.movImm64(23, 1);
                    try self.bind(l2);
                    try self.e32(0x1E620000 | (23 << 5) | 0);
                    try self.e32(0x9E660000 | 23);
                    try self.pushFrom(23);
                } else if (std.mem.eql(u8, u.op, "~")) {
                    try self.genExpr(u.operand);
                    try self.emitToInt32Top();
                    try self.popTo(23);
                    try self.e32(0x2A200000 | (23 << 16) | (31 << 5) | 23);
                    try self.pushFrom(23);
                } else {
                    self.failed = true;
                }
            },
            .update => |u| {
                if (u.target.* != .ident) {
                    self.failed = true;
                    return;
                }
                const idx = self.slotOf(u.target.ident) orelse {
                    self.failed = true;
                    return;
                };
                const is_inc = std.mem.eql(u8, u.op, "++");
                if (!is_inc and !std.mem.eql(u8, u.op, "--")) {
                    self.failed = true;
                    return;
                }
                try self.loadLocal(idx);
                if (u.prefix) {
                    try self.pushConstBits(@bitCast(@as(f64, 1)));
                    try self.emitFloatBinop(if (is_inc) .add else .sub);
                    try self.loadSlot(23, -8);
                    try self.pushFrom(23);
                    try self.storeLocalFromTop(idx);
                } else {
                    try self.loadSlot(23, -8);
                    try self.pushFrom(23);
                    try self.pushConstBits(@bitCast(@as(f64, 1)));
                    try self.emitFloatBinop(if (is_inc) .add else .sub);
                    try self.storeLocalFromTop(idx);
                }
            },
            .binary => |b| {
                if (std.mem.eql(u8, b.op, "&&")) {
                    try self.genExpr(b.l);
                    const endL = try self.newLabel();
                    try self.loadSlot(23, -8);
                    try self.fmovD0X23();
                    try self.e32(0x1E602008);
                    try self.jccLabel(0, endL);
                    try self.jccLabel(6, endL);
                    try self.dropTop();
                    try self.genExpr(b.r);
                    try self.bind(endL);
                } else if (std.mem.eql(u8, b.op, "||")) {
                    try self.genExpr(b.l);
                    const doR = try self.newLabel();
                    const endL = try self.newLabel();
                    try self.loadSlot(23, -8);
                    try self.fmovD0X23();
                    try self.e32(0x1E602008);
                    try self.jccLabel(0, doR);
                    try self.jccLabel(6, doR);
                    try self.jmpLabel(endL);
                    try self.bind(doR);
                    try self.dropTop();
                    try self.genExpr(b.r);
                    try self.bind(endL);
                } else if (std.mem.eql(u8, b.op, "+")) {
                    try self.genExpr(b.l);
                    try self.genExpr(b.r);
                    try self.emitFloatBinop(.add);
                } else if (std.mem.eql(u8, b.op, "-")) {
                    try self.genExpr(b.l);
                    try self.genExpr(b.r);
                    try self.emitFloatBinop(.sub);
                } else if (std.mem.eql(u8, b.op, "*")) {
                    try self.genExpr(b.l);
                    try self.genExpr(b.r);
                    try self.emitFloatBinop(.mul);
                } else if (std.mem.eql(u8, b.op, "/")) {
                    try self.genExpr(b.l);
                    try self.genExpr(b.r);
                    try self.emitFloatBinop(.div);
                } else if (std.mem.eql(u8, b.op, "%")) {
                    try self.genExpr(b.l);
                    try self.genExpr(b.r);
                    try self.emitFloatBinop(.mod);
                } else if (std.mem.eql(u8, b.op, "==") or std.mem.eql(u8, b.op, "===") or std.mem.eql(u8, b.op, "!=") or std.mem.eql(u8, b.op, "!==") or std.mem.eql(u8, b.op, "<") or std.mem.eql(u8, b.op, "<=") or std.mem.eql(u8, b.op, ">") or std.mem.eql(u8, b.op, ">=")) {
                    try self.genExpr(b.l);
                    try self.genExpr(b.r);
                    try self.emitCmp(b.op);
                } else if (std.mem.eql(u8, b.op, "&")) {
                    try self.genExpr(b.l);
                    try self.genExpr(b.r);
                    try self.emitBitwiseBinop(.and_);
                } else if (std.mem.eql(u8, b.op, "|")) {
                    try self.genExpr(b.l);
                    try self.genExpr(b.r);
                    try self.emitBitwiseBinop(.or_);
                } else if (std.mem.eql(u8, b.op, "^")) {
                    try self.genExpr(b.l);
                    try self.genExpr(b.r);
                    try self.emitBitwiseBinop(.xor_);
                } else if (std.mem.eql(u8, b.op, "<<")) {
                    try self.genExpr(b.l);
                    try self.genExpr(b.r);
                    try self.emitBitwiseBinop(.shl);
                } else if (std.mem.eql(u8, b.op, ">>")) {
                    try self.genExpr(b.l);
                    try self.genExpr(b.r);
                    try self.emitBitwiseBinop(.shr_s);
                } else if (std.mem.eql(u8, b.op, ">>>")) {
                    try self.genExpr(b.l);
                    try self.genExpr(b.r);
                    try self.emitBitwiseBinop(.shr_u);
                } else {
                    self.failed = true;
                }
            },
            .assign => |a| {
                if (a.target.* != .ident) {
                    self.failed = true;
                    return;
                }
                const idx = self.slotOf(a.target.ident) orelse {
                    self.failed = true;
                    return;
                };
                if (std.mem.eql(u8, a.op, "=")) {
                    try self.genExpr(a.value);
                    try self.storeLocalFromTop(idx);
                } else {
                    try self.loadLocal(idx);
                    try self.genExpr(a.value);
                    if (std.mem.eql(u8, a.op, "+=")) {
                        try self.emitFloatBinop(.add);
                    } else if (std.mem.eql(u8, a.op, "-=")) {
                        try self.emitFloatBinop(.sub);
                    } else if (std.mem.eql(u8, a.op, "*=")) {
                        try self.emitFloatBinop(.mul);
                    } else if (std.mem.eql(u8, a.op, "/=")) {
                        try self.emitFloatBinop(.div);
                    } else if (std.mem.eql(u8, a.op, "%=")) {
                        try self.emitFloatBinop(.mod);
                    } else if (std.mem.eql(u8, a.op, "&=")) {
                        try self.emitBitwiseBinop(.and_);
                    } else if (std.mem.eql(u8, a.op, "|=")) {
                        try self.emitBitwiseBinop(.or_);
                    } else if (std.mem.eql(u8, a.op, "^=")) {
                        try self.emitBitwiseBinop(.xor_);
                    } else if (std.mem.eql(u8, a.op, "<<=")) {
                        try self.emitBitwiseBinop(.shl);
                    } else if (std.mem.eql(u8, a.op, ">>=")) {
                        try self.emitBitwiseBinop(.shr_s);
                    } else if (std.mem.eql(u8, a.op, ">>>=")) {
                        try self.emitBitwiseBinop(.shr_u);
                    } else {
                        self.failed = true;
                        return;
                    }
                    try self.loadSlot(23, -8);
                    try self.pushFrom(23);
                    try self.storeLocalFromTop(idx);
                }
            },
            .cond => |c| {
                try self.genExpr(c.c);
                const elseL = try self.newLabel();
                const endL = try self.newLabel();
                try self.jumpIfFalsy(elseL);
                try self.genExpr(c.t);
                try self.jmpLabel(endL);
                try self.bind(elseL);
                try self.genExpr(c.f);
                try self.bind(endL);
            },
            .seq => |items| {
                for (items, 0..) |it, i| {
                    try self.genExpr(it);
                    if (i + 1 < items.len) try self.dropTop();
                }
                if (items.len == 0) {
                    try self.movImm64(23, 0);
                    try self.pushFrom(23);
                }
            },
            else => self.failed = true,
        }
    }
    pub fn genStmt(self: *JsGenA, s: *Stmt) Error!void {
        if (self.failed) return;
        switch (s.*) {
            .empty => {},
            .block => |b| {
                for (b) |c| try self.genStmt(c);
            },
            .var_decl => |vd| {
                for (vd.items) |it| {
                    if (it.pattern != null) {
                        self.failed = true;
                        return;
                    }
                    const idx = self.slotOf(it.name) orelse {
                        self.failed = true;
                        return;
                    };
                    if (it.init) |init| {
                        try self.genExpr(init);
                        try self.popTo(23);
                        try self.storeLocalFromReg(idx, 23);
                    }
                }
            },
            .expr => |e| {
                try self.genExpr(e);
                try self.dropTop();
            },
            .if_ => |v| {
                const elseL = try self.newLabel();
                const endL = try self.newLabel();
                try self.genExpr(v.cond);
                try self.jumpIfFalsy(elseL);
                try self.genStmt(v.then_);
                try self.jmpLabel(endL);
                try self.bind(elseL);
                if (v.else_) |els| try self.genStmt(els);
                try self.bind(endL);
            },
            .while_ => |v| {
                const condL = try self.newLabel();
                const endL = try self.newLabel();
                try self.bind(condL);
                try self.genExpr(v.cond);
                try self.jumpIfFalsy(endL);
                try self.loops.append(self.alloc, .{ .break_label = endL, .continue_label = condL });
                try self.genStmt(v.body);
                _ = self.loops.pop();
                try self.jmpLabel(condL);
                try self.bind(endL);
            },
            .do_while => |v| {
                const bodyL = try self.newLabel();
                const condL = try self.newLabel();
                const endL = try self.newLabel();
                try self.bind(bodyL);
                try self.loops.append(self.alloc, .{ .break_label = endL, .continue_label = condL });
                try self.genStmt(v.body);
                _ = self.loops.pop();
                try self.bind(condL);
                try self.genExpr(v.cond);
                try self.jumpIfTruthy(bodyL);
                try self.bind(endL);
            },
            .for_ => |v| {
                if (v.init) |init| try self.genStmt(init);
                const condL = try self.newLabel();
                const updL = try self.newLabel();
                const endL = try self.newLabel();
                try self.bind(condL);
                if (v.cond) |c| {
                    try self.genExpr(c);
                    try self.jumpIfFalsy(endL);
                }
                try self.loops.append(self.alloc, .{ .break_label = endL, .continue_label = updL });
                try self.genStmt(v.body);
                _ = self.loops.pop();
                try self.bind(updL);
                if (v.update) |u| {
                    try self.genExpr(u);
                    try self.dropTop();
                }
                try self.jmpLabel(condL);
                try self.bind(endL);
            },
            .return_ => |e| {
                if (e) |ex| {
                    try self.genExpr(ex);
                } else {
                    try self.movImm64(23, 0);
                    try self.pushFrom(23);
                }
                try self.retTop();
            },
            .break_ => |label| {
                if (label.len > 0 or self.loops.items.len == 0) {
                    self.failed = true;
                    return;
                }
                try self.jmpLabel(self.loops.items[self.loops.items.len - 1].break_label);
            },
            .continue_ => |label| {
                if (label.len > 0 or self.loops.items.len == 0) {
                    self.failed = true;
                    return;
                }
                try self.jmpLabel(self.loops.items[self.loops.items.len - 1].continue_label);
            },
            else => self.failed = true,
        }
    }
    pub fn emitPrologue(self: *JsGenA) Error!void {
        try self.e32(0xD1000000 | (40 << 10) | (31 << 5) | 31);
        try self.e32(0xF9000000 | (19 << 5) | 19);
        try self.e32(0xF9000000 | (1 << 10) | (31 << 5) | 20);
        try self.e32(0xF9000000 | (2 << 10) | (31 << 5) | 21);
        try self.e32(0xAA000000 | (0 << 16) | (31 << 5) | 19);
        try self.e32(0xF9400000 | (1 << 10) | (19 << 5) | 20);
        try self.e32(0xF9400000 | (19 << 5) | 21);
    }
    pub fn emitEpilogue(self: *JsGenA) Error!void {
        try self.e32(0xF9400000 | (2 << 10) | (31 << 5) | 21);
        try self.e32(0xF9400000 | (1 << 10) | (31 << 5) | 20);
        try self.e32(0xF9400000 | (19 << 5) | 19);
        try self.e32(0x91000000 | (40 << 10) | (31 << 5) | 31);
        try self.e32(0xD65F03C0);
    }
};

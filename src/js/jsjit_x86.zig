const std = @import("std");
const builtin = @import("builtin");
const root = @import("engine.zig");
const Expr = root.Expr;
const Stmt = root.Stmt;
const JsJitCtx = root.JsJitCtx;
const JsLoop = root.JsLoop;
const JsJitLabel = root.JsJitLabel;
const Error = root.Error;
pub const JsGen = struct {
    alloc: std.mem.Allocator,
    code: std.ArrayList(u8) = .empty,
    labels: std.ArrayList(JsJitLabel) = .empty,
    loops: std.ArrayList(JsLoop) = .empty,
    names: []const []const u8 = &.{},
    cur_h: usize = 0,
    max_h: usize = 0,
    failed: bool = false,
    epilogue: usize = 0,

    pub fn e8(self: *JsGen, b: u8) Error!void {
        try self.code.append(self.alloc, b);
    }
    pub fn e32(self: *JsGen, v: i32) Error!void {
        var t: [4]u8 = undefined;
        std.mem.writeInt(i32, &t, v, .little);
        try self.code.appendSlice(self.alloc, &t);
    }
    fn e64(self: *JsGen, v: u64) Error!void {
        var t: [8]u8 = undefined;
        std.mem.writeInt(u64, &t, v, .little);
        try self.code.appendSlice(self.alloc, &t);
    }
    pub fn newLabel(self: *JsGen) Error!usize {
        try self.labels.append(self.alloc, .{ .patches = .empty });
        return self.labels.items.len - 1;
    }
    pub fn bind(self: *JsGen, id: usize) Error!void {
        const pos: i64 = @intCast(self.code.items.len);
        self.labels.items[id].pos = self.code.items.len;
        for (self.labels.items[id].patches.items) |pp| {
            const disp: i32 = @intCast(pos - (@as(i64, @intCast(pp)) + 4));
            std.mem.writeInt(i32, self.code.items[pp..][0..4], disp, .little);
        }
    }
    fn patchOrQueue(self: *JsGen, id: usize, pp: usize) Error!void {
        if (self.labels.items[id].pos) |target| {
            const disp: i32 = @intCast(@as(i64, @intCast(target)) - (@as(i64, @intCast(pp)) + 4));
            std.mem.writeInt(i32, self.code.items[pp..][0..4], disp, .little);
        } else {
            try self.labels.items[id].patches.append(self.alloc, pp);
        }
    }
    pub fn jmpLabel(self: *JsGen, id: usize) Error!void {
        try self.e8(0xE9);
        const pp = self.code.items.len;
        try self.e32(0);
        try self.patchOrQueue(id, pp);
    }
    fn jccLabel(self: *JsGen, cc: u8, id: usize) Error!void {
        try self.e8(0x0F);
        try self.e8(cc);
        const pp = self.code.items.len;
        try self.e32(0);
        try self.patchOrQueue(id, pp);
    }
    fn loadSlot(self: *JsGen, reg: u8, disp: i32) Error!void {
        try self.e8(0x4A);
        try self.e8(0x8B);
        try self.e8(0x80 | (reg << 3) | 0x04);
        try self.e8(0xEB);
        try self.e32(disp);
    }
    fn storeSlot(self: *JsGen, reg: u8, disp: i32) Error!void {
        try self.e8(0x4A);
        try self.e8(0x89);
        try self.e8(0x80 | (reg << 3) | 0x04);
        try self.e8(0xEB);
        try self.e32(disp);
    }
    pub fn popTo(self: *JsGen, reg: u8) Error!void {
        try self.e8(0x49);
        try self.e8(0xFF);
        try self.e8(0xCD);
        try self.loadSlot(reg, 0);
        self.cur_h -= 1;
    }
    fn pushFrom(self: *JsGen, reg: u8) Error!void {
        try self.storeSlot(reg, 0);
        try self.e8(0x49);
        try self.e8(0xFF);
        try self.e8(0xC5);
        self.cur_h += 1;
        if (self.cur_h > self.max_h) self.max_h = self.cur_h;
    }
    fn dropTop(self: *JsGen) Error!void {
        try self.e8(0x49);
        try self.e8(0xFF);
        try self.e8(0xCD);
        self.cur_h -= 1;
    }
    fn pushConstBits(self: *JsGen, bits: u64) Error!void {
        try self.e8(0x48);
        try self.e8(0xB8);
        try self.e64(bits);
        try self.pushFrom(0);
    }
    fn slotOf(self: *JsGen, name: []const u8) ?usize {
        for (self.names, 0..) |n, i| {
            if (std.mem.eql(u8, n, name)) return i;
        }
        return null;
    }
    fn loadLocal(self: *JsGen, idx: usize) Error!void {
        try self.e8(0x48);
        try self.e8(0x8B);
        try self.e8(0x85);
        try self.e32(@intCast(idx * 8));
        try self.pushFrom(0);
    }
    fn storeLocalFromTop(self: *JsGen, idx: usize) Error!void {
        try self.loadSlot(0, -8);
        try self.e8(0x48);
        try self.e8(0x89);
        try self.e8(0x85);
        try self.e32(@intCast(idx * 8));
    }
    fn jumpIfFalsy(self: *JsGen, label: usize) Error!void {
        try self.popTo(0);
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x6E);
        try self.e8(0xC0);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0xEF);
        try self.e8(0xC9);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x2F);
        try self.e8(0xC1);
        try self.jccLabel(0x8A, label);
        try self.jccLabel(0x84, label);
    }
    fn jumpIfTruthy(self: *JsGen, label: usize) Error!void {
        try self.popTo(0);
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x6E);
        try self.e8(0xC0);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0xEF);
        try self.e8(0xC9);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x2F);
        try self.e8(0xC1);
        try self.jccLabel(0x87, label);
    }
    fn emitCallFmod(self: *JsGen) Error!void {
        try self.e8(0x50);
        try self.e8(0x41);
        try self.e8(0xFF);
        try self.e8(0x94);
        try self.e8(0x24);
        try self.e32(@intCast(@offsetOf(JsJitCtx, "fmod_fn")));
        try self.e8(0x59);
    }
    fn emitFloatBinop(self: *JsGen, kind: enum { add, sub, mul, div, mod }) Error!void {
        try self.popTo(1);
        try self.popTo(0);
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x6E);
        try self.e8(0xC0);
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x6E);
        try self.e8(0xC9);
        switch (kind) {
            .add, .sub, .mul, .div => {
                try self.e8(0xF2);
                try self.e8(0x0F);
                try self.e8(switch (kind) {
                    .add => 0x58,
                    .sub => 0x5C,
                    .mul => 0x59,
                    else => 0x5E,
                });
                try self.e8(0xC1);
            },
            .mod => try self.emitCallFmod(),
        }
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x7E);
        try self.e8(0xC0);
        try self.pushFrom(0);
    }
    fn emitCmp(self: *JsGen, op: []const u8) Error!void {
        try self.popTo(1);
        try self.popTo(0);
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x6E);
        try self.e8(0xC0);
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x6E);
        try self.e8(0xC9);
        try self.e8(0x66);
        try self.e8(0x0F);
        try self.e8(0x2F);
        try self.e8(0xC1);
        const nanL = try self.newLabel();
        const endL = try self.newLabel();
        try self.jccLabel(0x8A, nanL);
        try self.e8(0x0F);
        try self.e8(if (std.mem.eql(u8, op, "==") or std.mem.eql(u8, op, "===")) 0x94 else if (std.mem.eql(u8, op, "!=") or std.mem.eql(u8, op, "!==")) 0x95 else if (std.mem.eql(u8, op, "<")) 0x92 else if (std.mem.eql(u8, op, ">")) 0x97 else if (std.mem.eql(u8, op, "<=")) 0x96 else 0x93);
        try self.e8(0xC0);
        try self.e8(0x0F);
        try self.e8(0xB6);
        try self.e8(0xC0);
        try self.jmpLabel(endL);
        try self.bind(nanL);
        try self.e8(0xB8);
        try self.e32(if (std.mem.eql(u8, op, "!=") or std.mem.eql(u8, op, "!==")) 1 else 0);
        try self.bind(endL);
        try self.e8(0xF2);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x2A);
        try self.e8(0xC0);
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x7E);
        try self.e8(0xC0);
        try self.pushFrom(0);
    }
    fn emitToInt32Top(self: *JsGen) Error!void {
        try self.popTo(0);
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x6E);
        try self.e8(0xC0);
        try self.e8(0x48);
        try self.e8(0xB8);
        try self.e64(@bitCast(@as(f64, 4294967296.0)));
        try self.e8(0x66);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x6E);
        try self.e8(0xC9);
        try self.emitCallFmod();
        try self.e8(0xF2);
        try self.e8(0x48);
        try self.e8(0x0F);
        try self.e8(0x2C);
        try self.e8(0xC0);
        try self.e8(0x89);
        try self.e8(0xC0);
        try self.pushFrom(0);
    }
    fn emitBitwiseBinop(self: *JsGen, kind: enum { and_, or_, xor_, shl, shr_s, shr_u }) Error!void {
        try self.emitToInt32Top();
        try self.popTo(1);
        try self.emitToInt32Top();
        try self.popTo(0);
        switch (kind) {
            .and_ => {
                try self.e8(0x21);
                try self.e8(0xC8);
            },
            .or_ => {
                try self.e8(0x09);
                try self.e8(0xC8);
            },
            .xor_ => {
                try self.e8(0x31);
                try self.e8(0xC8);
            },
            .shl => {
                try self.e8(0xD3);
                try self.e8(0xE0);
            },
            .shr_s => {
                try self.e8(0xD3);
                try self.e8(0xF8);
            },
            .shr_u => {
                try self.e8(0xD3);
                try self.e8(0xE8);
            },
        }
        try self.pushFrom(0);
    }
    pub fn genExpr(self: *JsGen, e: *Expr) Error!void {
        if (self.failed) return;
        switch (e.*) {
            .num => |v| try self.pushConstBits(@bitCast(v)),
            .boolv => |b| try self.pushConstBits(@bitCast(@as(f64, if (b) 1 else 0))),
            .undef => try self.pushConstBits(0x7FF8000000000000),
            .nullv => {
                try self.e8(0x31);
                try self.e8(0xC0);
                try self.pushFrom(0);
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
                    try self.popTo(0);
                    try self.e8(0x48);
                    try self.e8(0xB9);
                    try self.e64(0x8000000000000000);
                    try self.e8(0x48);
                    try self.e8(0x31);
                    try self.e8(0xC1);
                    try self.pushFrom(0);
                } else if (std.mem.eql(u8, u.op, "+")) {
                    try self.genExpr(u.operand);
                } else if (std.mem.eql(u8, u.op, "!")) {
                    try self.genExpr(u.operand);
                    try self.popTo(0);
                    try self.e8(0x66);
                    try self.e8(0x48);
                    try self.e8(0x0F);
                    try self.e8(0x6E);
                    try self.e8(0xC0);
                    try self.e8(0x66);
                    try self.e8(0x0F);
                    try self.e8(0xEF);
                    try self.e8(0xC9);
                    try self.e8(0x66);
                    try self.e8(0x0F);
                    try self.e8(0x2F);
                    try self.e8(0xC1);
                    const l1 = try self.newLabel();
                    const l2 = try self.newLabel();
                    try self.jccLabel(0x8A, l1);
                    try self.jccLabel(0x84, l1);
                    try self.e8(0x31);
                    try self.e8(0xC0);
                    try self.jmpLabel(l2);
                    try self.bind(l1);
                    try self.e8(0xB8);
                    try self.e32(1);
                    try self.bind(l2);
                    try self.e8(0xF2);
                    try self.e8(0x48);
                    try self.e8(0x0F);
                    try self.e8(0x2A);
                    try self.e8(0xC0);
                    try self.e8(0x66);
                    try self.e8(0x48);
                    try self.e8(0x0F);
                    try self.e8(0x7E);
                    try self.e8(0xC0);
                    try self.pushFrom(0);
                } else if (std.mem.eql(u8, u.op, "~")) {
                    try self.genExpr(u.operand);
                    try self.emitToInt32Top();
                    try self.popTo(0);
                    try self.e8(0xF7);
                    try self.e8(0xD0);
                    try self.pushFrom(0);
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
                    try self.loadSlot(0, -8);
                    try self.pushFrom(0);
                    try self.storeLocalFromTop(idx);
                } else {
                    try self.loadSlot(0, -8);
                    try self.pushFrom(0);
                    try self.pushConstBits(@bitCast(@as(f64, 1)));
                    try self.emitFloatBinop(if (is_inc) .add else .sub);
                    try self.storeLocalFromTop(idx);
                }
            },
            .binary => |b| {
                if (std.mem.eql(u8, b.op, "&&")) {
                    try self.genExpr(b.l);
                    const endL = try self.newLabel();
                    try self.loadSlot(0, -8);
                    try self.e8(0x66);
                    try self.e8(0x48);
                    try self.e8(0x0F);
                    try self.e8(0x6E);
                    try self.e8(0xC0);
                    try self.e8(0x66);
                    try self.e8(0x0F);
                    try self.e8(0xEF);
                    try self.e8(0xC9);
                    try self.e8(0x66);
                    try self.e8(0x0F);
                    try self.e8(0x2F);
                    try self.e8(0xC1);
                    try self.jccLabel(0x8A, endL);
                    try self.jccLabel(0x84, endL);
                    try self.dropTop();
                    try self.genExpr(b.r);
                    try self.bind(endL);
                } else if (std.mem.eql(u8, b.op, "||")) {
                    try self.genExpr(b.l);
                    const doR = try self.newLabel();
                    const endL = try self.newLabel();
                    try self.loadSlot(0, -8);
                    try self.e8(0x66);
                    try self.e8(0x48);
                    try self.e8(0x0F);
                    try self.e8(0x6E);
                    try self.e8(0xC0);
                    try self.e8(0x66);
                    try self.e8(0x0F);
                    try self.e8(0xEF);
                    try self.e8(0xC9);
                    try self.e8(0x66);
                    try self.e8(0x0F);
                    try self.e8(0x2F);
                    try self.e8(0xC1);
                    try self.jccLabel(0x8A, doR);
                    try self.jccLabel(0x84, doR);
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
                    try self.loadSlot(0, -8);
                    try self.pushFrom(0);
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
                    try self.e8(0x31);
                    try self.e8(0xC0);
                    try self.pushFrom(0);
                }
            },
            else => self.failed = true,
        }
    }
    pub fn genStmt(self: *JsGen, s: *Stmt) Error!void {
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
                        try self.popTo(0);
                        try self.e8(0x48);
                        try self.e8(0x89);
                        try self.e8(0x85);
                        try self.e32(@intCast(idx * 8));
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
                    try self.e8(0x31);
                    try self.e8(0xC0);
                    try self.pushFrom(0);
                }
                try self.popTo(0);
                try self.e8(0x66);
                try self.e8(0x48);
                try self.e8(0x0F);
                try self.e8(0x7E);
                try self.e8(0xC0);
                try self.jmpLabel(self.epilogue);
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
    pub fn emitPrologue(self: *JsGen) Error!void {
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
        try self.e32(@intCast(@offsetOf(JsJitCtx, "stack")));
        try self.e8(0x49);
        try self.e8(0x8B);
        try self.e8(0xAC);
        try self.e8(0x24);
        try self.e32(@intCast(@offsetOf(JsJitCtx, "locals")));
        try self.e8(0x49);
        try self.e8(0xC7);
        try self.e8(0xC5);
        try self.e32(0);
    }
    pub fn emitEpilogue(self: *JsGen) Error!void {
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

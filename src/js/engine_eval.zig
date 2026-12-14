const std = @import("std");
const builtin = @import("builtin");
const regex = @import("regex.zig");
const eng = @import("engine.zig");
const Error = eng.Error;
const Value = eng.Value;
const Object = eng.Object;
const Engine = eng.Engine;
const Env = eng.Env;
const Func = eng.Func;
const Expr = eng.Expr;
const Stmt = eng.Stmt;
const FuncLit = eng.FuncLit;
const ClassLit = eng.ClassLit;
const ArgItem = eng.ArgItem;
const ArrItem = eng.ArrItem;
const ObjEntry = eng.ObjEntry;
const Lexer = eng.Lexer;
const Parser = eng.Parser;
const Program = eng.Program;
const envSetVar = eng.envSetVar;
const envGet = eng.envGet;
const makeRegexpValue = eng.makeRegexpValue;
const toPropertyKey = eng.toPropertyKey;
const toPrimitive = eng.toPrimitive;
const Control = eng.Control;
const envSetVarDecl = eng.envSetVarDecl;
const getProperty = eng.getProperty;
const hoistInto = eng.hoistInto;
const setProperty = eng.setProperty;
const callValue = eng.callValue;
const ownKeys = eng.ownKeys;
const lookupThis = eng.lookupThis;
const toStringE = eng.toStringE;
const newEnv = eng.newEnv;
const makeJsFunction = eng.makeJsFunction;
const defineAccessor = eng.defineAccessor;
const toNumber = eng.toNumber;
const makeClass = eng.makeClass;
const envResolvable = eng.envResolvable;
const toInt32 = eng.toInt32;
const truthy = eng.truthy;
const runClassCtor = eng.runClassCtor;
const toUint32Num = eng.toUint32Num;
const iterateValuesAwait = eng.iterateValuesAwait;
const constructValue = eng.constructValue;
const strictEq = eng.strictEq;
const deleteProperty = eng.deleteProperty;
const looseEq = eng.looseEq;
const genYieldValue = eng.genYieldValue;
const hasProperty = eng.hasProperty;
pub const Ref = union(enum) {
    ident: []const u8,
    member: struct { base: Value, key: []const u8 },
};
fn evalRef(e: *Engine, target: *Expr, env: *Env) Error!Ref {
    return switch (target.*) {
        .ident => |n| .{ .ident = n },
        .member => |m| blk: {
            const base = try evalExpr(e, m.obj, env);
            break :blk .{ .member = .{ .base = base, .key = m.name } };
        },
        .index => |m| blk: {
            const base = try evalExpr(e, m.obj, env);
            const kv = try evalExpr(e, m.key, env);
            break :blk .{ .member = .{ .base = base, .key = try toPropertyKey(e, kv) } };
        },
        else => return e.typeError("Invalid assignment target"),
    };
}
fn refGet(e: *Engine, r: Ref, env: *Env) Error!Value {
    return switch (r) {
        .ident => |n| envGet(e, env, n) catch |err| {
            if (err == error.Throw) {
                try e.global.props.put(n, .undefined);
                return .undefined;
            }
            return err;
        },
        .member => |m| getProperty(e, m.base, m.key),
    };
}
fn refSet(e: *Engine, r: Ref, env: *Env, v: Value) Error!void {
    switch (r) {
        .ident => |n| try envSetVar(e, env, n, v),
        .member => |m| try setProperty(e, m.base, m.key, v),
    }
}
pub fn iterateValues(e: *Engine, v: Value) Error![]const Value {
    var out: std.ArrayList(Value) = .empty;
    defer out.deinit(e.alloc);
    if (v == .str) {
        var idx: usize = 0;
        while (idx < v.str.len) {
            const len = std.unicode.utf8ByteSequenceLength(v.str[idx]) catch @as(usize, 1);
            try out.append(e.alloc, .{ .str = v.str[idx .. idx + len] });
            idx += len;
        }
        return out.toOwnedSlice(e.alloc);
    }
    if (v != .obj) return e.typeError("value is not iterable");
    const obj = v.obj;
    if (obj.items) |items| {
        for (items.items) |it| try out.append(e.alloc, it);
        return out.toOwnedSlice(e.alloc);
    }
    const iter_fn = getProperty(e, v, "Symbol(Symbol.iterator)") catch .undefined;
    if (iter_fn == .obj and iter_fn.obj.func != null) {
        const iter = try callValue(e, iter_fn, v, &.{});
        while (true) {
            const nxt = try getProperty(e, iter, "next");
            if (!(nxt == .obj and nxt.obj.func != null)) break;
            const step = try callValue(e, nxt, iter, &.{});
            if (try getProperty(e, step, "done") == .bool and (try getProperty(e, step, "done")).bool) break;
            try out.append(e.alloc, try getProperty(e, step, "value"));
        }
        return out.toOwnedSlice(e.alloc);
    }
    const len_val = try getProperty(e, v, "length");
    if (len_val == .num) {
        var i: usize = 0;
        const n: usize = @intFromFloat(@max(0, len_val.num));
        while (i < n) : (i += 1) {
            const key = try std.fmt.allocPrint(e.alloc, "{d}", .{i});
            try out.append(e.alloc, try getProperty(e, v, key));
        }
        return out.toOwnedSlice(e.alloc);
    }
    return e.typeError("value is not iterable");
}
pub fn assignPattern(e: *Engine, pat: *Expr, value_in: Value, env: *Env, declare: bool) Error!void {
    switch (pat.*) {
        .ident => |n| {
            if (declare) try env.vars.put(n, value_in) else try envSetVar(e, env, n, value_in);
        },
        .member, .index => {
            const r = try evalRef(e, pat, env);
            try refSet(e, r, env, value_in);
        },
        .object => |entries| {
            if (value_in == .undefined or value_in == .null) return e.typeError("Cannot destructure null or undefined");
            var used_rest = false;
            _ = &used_rest;
            for (entries) |en| {
                if (en.spread) {
                    const rest_obj = try e.newObj(e.obj_proto);
                    const keys = try ownKeys(e, value_in);
                    for (keys) |k| {
                        var taken = false;
                        for (entries) |en2| {
                            if (en2.key) |kk| if (std.mem.eql(u8, kk, k)) {
                                taken = true;
                            };
                        }
                        if (!taken) try setProperty(e, .{ .obj = rest_obj }, k, try getProperty(e, value_in, k));
                    }
                    if (en.value) |v| try assignPattern(e, v, .{ .obj = rest_obj }, env, declare);
                    continue;
                }
                var key_str: []const u8 = en.key orelse "";
                if (en.key_expr) |ke| {
                    const kv = try evalExpr(e, ke, env);
                    key_str = try toPropertyKey(e, kv);
                }
                if (en.shorthand and en.key == null and en.key_expr == null) continue;
                if (key_str.len == 0 and en.shorthand) key_str = en.key orelse continue;
                var val = try getProperty(e, value_in, key_str);
                if (val == .undefined) {
                    if (en.default) |d| val = try evalExpr(e, d, env);
                    if (en.value) |vv| {
                        if (vv.* == .assign and vv.assign.op.len == 1) val = try evalExpr(e, vv.assign.value, env);
                    }
                }
                if (en.value) |tgt| {
                    if (tgt.* == .assign and std.mem.eql(u8, tgt.assign.op, "=")) {
                        if (val == .undefined) val = try evalExpr(e, tgt.assign.value, env);
                        try assignPattern(e, tgt.assign.target, val, env, declare);
                    } else try assignPattern(e, tgt, val, env, declare);
                } else if (en.shorthand) {
                    if (declare) try env.vars.put(key_str, val) else try envSetVar(e, env, key_str, val);
                }
            }
        },
        .array => |items| {
            const vals = try iterateValues(e, value_in);
            var idx: usize = 0;
            for (items) |it| {
                if (it.hole) {
                    idx += 1;
                    continue;
                }
                const ex = it.expr orelse continue;
                if (it.spread) {
                    var rest: std.ArrayList(Value) = .empty;
                    defer rest.deinit(e.alloc);
                    while (idx < vals.len) : (idx += 1) try rest.append(e.alloc, vals[idx]);
                    const rest_arr = try e.makeArray(rest.items);
                    try assignPattern(e, ex, .{ .obj = rest_arr }, env, declare);
                    break;
                }
                var val: Value = if (idx < vals.len) vals[idx] else .undefined;
                idx += 1;
                if (ex.* == .assign and std.mem.eql(u8, ex.assign.op, "=")) {
                    if (val == .undefined) val = try evalExpr(e, ex.assign.value, env);
                    try assignPattern(e, ex.assign.target, val, env, declare);
                } else try assignPattern(e, ex, val, env, declare);
            }
        },
        .assign => |a| {
            var val = value_in;
            if (val == .undefined and std.mem.eql(u8, a.op, "=")) val = try evalExpr(e, a.value, env);
            try assignPattern(e, a.target, val, env, declare);
        },
        else => {},
    }
}
fn evalArgs(e: *Engine, arg_items: []const ArgItem, env: *Env) Error![]Value {
    var out: std.ArrayList(Value) = .empty;
    defer out.deinit(e.alloc);
    for (arg_items) |ai| {
        const v = try evalExpr(e, ai.expr, env);
        if (ai.spread) {
            const vals = try iterateValues(e, v);
            for (vals) |x| try out.append(e.alloc, x);
        } else try out.append(e.alloc, v);
    }
    return out.toOwnedSlice(e.alloc);
}
fn superProtoOf(e: *Engine, env: *Env) Error!?*Object {
    const ctor_val = envGet(e, env, "__ctor") catch return null;
    if (ctor_val != .obj) return null;
    const info = ctor_val.obj.class_info orelse return null;
    const parent = info.parent orelse return null;
    const pv = try getProperty(e, .{ .obj = parent }, "prototype");
    if (pv == .obj) return pv.obj;
    return null;
}
const ChainSeg = union(enum) {
    member: struct { name: []const u8, optional: bool },
    index: struct { key: *Expr, optional: bool },
    call: struct { args: []const ArgItem, optional: bool },
};
fn chainHasOptional(node: *Expr) bool {
    var cur = node;
    while (true) {
        switch (cur.*) {
            .member => |m| {
                if (m.optional) return true;
                cur = m.obj;
            },
            .index => |m| {
                if (m.optional) return true;
                cur = m.obj;
            },
            .call => |c| {
                if (c.optional) return true;
                cur = c.callee;
            },
            else => return false,
        }
    }
}
fn isNullish(v: Value) bool {
    return v == .undefined or v == .null;
}
fn evalChain(e: *Engine, node: *Expr, env: *Env) Error!Value {
    var segs: std.ArrayList(ChainSeg) = .empty;
    defer segs.deinit(e.alloc);
    var cur = node;
    var root: *Expr = node;
    while (true) {
        switch (cur.*) {
            .member => |m| {
                try segs.append(e.alloc, .{ .member = .{ .name = m.name, .optional = m.optional } });
                cur = m.obj;
                root = cur;
            },
            .index => |m| {
                try segs.append(e.alloc, .{ .index = .{ .key = m.key, .optional = m.optional } });
                cur = m.obj;
                root = cur;
            },
            .call => |c| {
                try segs.append(e.alloc, .{ .call = .{ .args = c.args, .optional = c.optional } });
                cur = c.callee;
                root = cur;
            },
            else => break,
        }
    }
    std.mem.reverse(ChainSeg, segs.items);
    var val = try evalExpr(e, root, env);
    var this_val: Value = .undefined;
    for (segs.items) |seg| {
        switch (seg) {
            .member => |m| {
                if (m.optional and isNullish(val)) return .undefined;
                this_val = val;
                val = try getProperty(e, val, m.name);
            },
            .index => |ix| {
                if (ix.optional and isNullish(val)) return .undefined;
                const kv = try evalExpr(e, ix.key, env);
                this_val = val;
                val = try getProperty(e, val, try toPropertyKey(e, kv));
            },
            .call => |c| {
                if (c.optional and isNullish(val)) return .undefined;
                const args = try evalArgs(e, c.args, env);
                val = try callValue(e, val, this_val, args);
                this_val = .undefined;
            },
        }
    }
    return val;
}
pub fn evalExpr(e: *Engine, ex: *Expr, env: *Env) Error!Value {
    switch (ex.*) {
        .undef => return .undefined,
        .nullv => return .null,
        .boolv => |b| return .{ .bool = b },
        .num => |n| return .{ .num = n },
        .str => |s| return .{ .str = s },
        .regex => |r| return makeRegexpValue(e, r.pattern, r.flags),
        .ident => |n| return envGet(e, env, n),
        .thisv => return lookupThis(env),
        .super_tok => return e.typeError("super must be used in a method"),
        .array => |items| {
            var out: std.ArrayList(Value) = .empty;
            defer out.deinit(e.alloc);
            for (items) |it| {
                if (it.hole) {
                    try out.append(e.alloc, .undefined);
                    continue;
                }
                const inner = it.expr orelse continue;
                const v = try evalExpr(e, inner, env);
                if (it.spread) {
                    const vals = try iterateValues(e, v);
                    for (vals) |x| try out.append(e.alloc, x);
                } else try out.append(e.alloc, v);
            }
            return .{ .obj = try e.makeArray(out.items) };
        },
        .object => |entries| {
            const obj = try e.newObj(e.obj_proto);
            for (entries) |en| {
                if (en.spread) {
                    const sv = try evalExpr(e, en.value.?, env);
                    if (sv == .obj) {
                        const keys = try ownKeys(e, sv);
                        for (keys) |k| try setProperty(e, .{ .obj = obj }, k, try getProperty(e, sv, k));
                    }
                    continue;
                }
                var key_str: []const u8 = en.key orelse "";
                if (en.key_expr) |ke| {
                    const kv = try evalExpr(e, ke, env);
                    key_str = try toPropertyKey(e, kv);
                }
                if (en.kind == .method) {
                    const fl: FuncLit = .{ .params = en.params, .body = en.body, .name = key_str };
                    const fv = try makeJsFunction(e, &fl, env);
                    if (fv == .obj) fv.obj.func.?.constructible = true;
                    try setProperty(e, .{ .obj = obj }, key_str, fv);
                    continue;
                }
                if (en.kind == .get or en.kind == .set) {
                    const fl: FuncLit = .{ .params = en.params, .body = en.body, .name = key_str };
                    const fv = try makeJsFunction(e, &fl, env);
                    try defineAccessor(e, obj, key_str, if (en.kind == .get) fv else null, if (en.kind == .set) fv else null);
                    continue;
                }
                var val: Value = .undefined;
                if (en.value) |v| {
                    val = try evalExpr(e, v, env);
                } else if (en.shorthand) {
                    val = envGet(e, env, key_str) catch |err| blk: {
                        if (err == error.Throw and en.default != null) {
                            e.throw_value = .undefined;
                            break :blk try evalExpr(e, en.default.?, env);
                        }
                        return err;
                    };
                    if (val == .undefined and en.default != null and !envResolvable(e, env, key_str)) {
                        val = try evalExpr(e, en.default.?, env);
                    }
                }
                try setProperty(e, .{ .obj = obj }, key_str, val);
            }
            return .{ .obj = obj };
        },
        .func => |fl| {
            const flcopy = fl;
            return makeJsFunction(e, &flcopy, env);
        },
        .class => |cl| {
            const clcopy = cl;
            return makeClass(e, &clcopy, env);
        },
        .member => |m| {
            if (chainHasOptional(ex)) return evalChain(e, ex, env);
            if (m.obj.* == .super_tok) {
                const sp = try superProtoOf(e, env) orelse return e.typeError("super not available");
                return getProperty(e, .{ .obj = sp }, m.name);
            }
            const base = try evalExpr(e, m.obj, env);
            if (m.optional and (base == .undefined or base == .null)) return .undefined;
            return getProperty(e, base, m.name);
        },
        .index => |m| {
            if (chainHasOptional(ex)) return evalChain(e, ex, env);
            if (m.obj.* == .super_tok) {
                const sp = try superProtoOf(e, env) orelse return e.typeError("super not available");
                const kv = try evalExpr(e, m.key, env);
                return getProperty(e, .{ .obj = sp }, try toPropertyKey(e, kv));
            }
            const base = try evalExpr(e, m.obj, env);
            if (m.optional and (base == .undefined or base == .null)) return .undefined;
            const kv = try evalExpr(e, m.key, env);
            return getProperty(e, base, try toPropertyKey(e, kv));
        },
        .super_call => |arg_items| {
            const args = try evalArgs(e, arg_items, env);
            const ctor_val = try envGet(e, env, "__ctor");
            if (ctor_val != .obj) return e.typeError("super not available");
            const info = ctor_val.obj.class_info orelse return e.typeError("super not available");
            const parent = info.parent orelse return e.typeError("super not available");
            const this_val = lookupThis(env);
            if (this_val == .obj) {
                if (parent.class_info) |pinfo| {
                    _ = try runClassCtor(e, parent, pinfo, this_val.obj, args);
                } else {
                    _ = try callValue(e, .{ .obj = parent }, this_val, args);
                }
                return this_val;
            }
            if (parent.class_info) |pinfo| {
                const o = try runClassCtor(e, parent, pinfo, null, args);
                return .{ .obj = o };
            }
            return callValue(e, .{ .obj = parent }, this_val, args);
        },
        .call => |c| {
            if (chainHasOptional(ex)) return evalChain(e, ex, env);
            var this_val: Value = .undefined;
            var callee_val: Value = undefined;
            if (c.callee.* == .super_tok) {
                const sargs = try evalArgs(e, c.args, env);
                const ctor_val = try envGet(e, env, "__ctor");
                if (ctor_val != .obj) return e.typeError("super not available");
                const info = ctor_val.obj.class_info orelse return e.typeError("super not available");
                const parent = info.parent orelse return e.typeError("super not available");
                const this_val2 = lookupThis(env);
                if (this_val2 == .obj) {
                    if (parent.class_info) |pinfo| {
                        _ = try runClassCtor(e, parent, pinfo, this_val2.obj, sargs);
                    } else {
                        _ = try callValue(e, .{ .obj = parent }, this_val2, sargs);
                    }
                    return this_val2;
                }
                if (parent.class_info) |pinfo| {
                    const o = try runClassCtor(e, parent, pinfo, null, sargs);
                    return .{ .obj = o };
                }
                return callValue(e, .{ .obj = parent }, this_val2, sargs);
            }
            if (c.callee.* == .member) {
                const m = c.callee.member;
                if (m.obj.* == .super_tok) {
                    const sp = try superProtoOf(e, env) orelse return e.typeError("super not available");
                    this_val = lookupThis(env);
                    callee_val = try getProperty(e, .{ .obj = sp }, m.name);
                } else {
                    const base = try evalExpr(e, m.obj, env);
                    if (m.optional and (base == .undefined or base == .null)) return .undefined;
                    this_val = base;
                    callee_val = try getProperty(e, base, m.name);
                }
            } else if (c.callee.* == .index) {
                const m = c.callee.index;
                if (m.obj.* == .super_tok) {
                    const sp = try superProtoOf(e, env) orelse return e.typeError("super not available");
                    const kv = try evalExpr(e, m.key, env);
                    this_val = lookupThis(env);
                    callee_val = try getProperty(e, .{ .obj = sp }, try toPropertyKey(e, kv));
                } else {
                    const base = try evalExpr(e, m.obj, env);
                    if (m.optional and (base == .undefined or base == .null)) return .undefined;
                    const kv = try evalExpr(e, m.key, env);
                    this_val = base;
                    callee_val = try getProperty(e, base, try toPropertyKey(e, kv));
                }
            } else {
                callee_val = try evalExpr(e, c.callee, env);
            }
            if (c.optional and (callee_val == .undefined or callee_val == .null)) return .undefined;
            const args = try evalArgs(e, c.args, env);
            return callValue(e, callee_val, this_val, args);
        },
        .new_ => |n| {
            const callee_val = try evalExpr(e, n.callee, env);
            const args = try evalArgs(e, n.args, env);
            return constructValue(e, callee_val, args);
        },
        .unary => |u| {
            if (std.mem.eql(u8, u.op, "typeof")) {
                if (u.operand.* == .ident and !envResolvable(e, env, u.operand.ident)) return .{ .str = "undefined" };
                const v = try evalExpr(e, u.operand, env);
                return .{ .str = typeOfName(v) };
            }
            if (std.mem.eql(u8, u.op, "delete")) {
                if (u.operand.* == .member) {
                    const base = try evalExpr(e, u.operand.member.obj, env);
                    if (base == .undefined or base == .null) return .{ .bool = true };
                    return .{ .bool = try deleteProperty(e, base, u.operand.member.name) };
                }
                if (u.operand.* == .index) {
                    const base = try evalExpr(e, u.operand.index.obj, env);
                    const kv = try evalExpr(e, u.operand.index.key, env);
                    return .{ .bool = try deleteProperty(e, base, try toPropertyKey(e, kv)) };
                }
                _ = try evalExpr(e, u.operand, env);
                return .{ .bool = true };
            }
            const v = try evalExpr(e, u.operand, env);
            if (std.mem.eql(u8, u.op, "!")) return .{ .bool = !truthy(v) };
            if (std.mem.eql(u8, u.op, "-")) return .{ .num = -(try toNumber(e, v)) };
            if (std.mem.eql(u8, u.op, "+")) return .{ .num = try toNumber(e, v) };
            if (std.mem.eql(u8, u.op, "~")) return .{ .num = @floatFromInt(~(try toInt32(e, v))) };
            if (std.mem.eql(u8, u.op, "void")) return .undefined;
            return v;
        },
        .update => |u| {
            const r = try evalRef(e, u.target, env);
            const cur = try refGet(e, r, env);
            const old_num = try toNumber(e, cur);
            const delta: f64 = if (std.mem.eql(u8, u.op, "++")) 1 else -1;
            const nv = old_num + delta;
            try refSet(e, r, env, .{ .num = nv });
            return .{ .num = if (u.prefix) nv else old_num };
        },
        .binary => |b| {
            if (std.mem.eql(u8, b.op, "&&")) {
                const l = try evalExpr(e, b.l, env);
                if (!truthy(l)) return l;
                return evalExpr(e, b.r, env);
            }
            if (std.mem.eql(u8, b.op, "||")) {
                const l = try evalExpr(e, b.l, env);
                if (truthy(l)) return l;
                return evalExpr(e, b.r, env);
            }
            if (std.mem.eql(u8, b.op, "??")) {
                const l = try evalExpr(e, b.l, env);
                if (l != .undefined and l != .null) return l;
                return evalExpr(e, b.r, env);
            }
            const l = try evalExpr(e, b.l, env);
            const r = try evalExpr(e, b.r, env);
            return evalBinaryOp(e, b.op, l, r);
        },
        .assign => |a| {
            if (a.target.* == .object or a.target.* == .array) {
                const rhs = try evalExpr(e, a.value, env);
                if (std.mem.eql(u8, a.op, "=")) {
                    try assignPattern(e, a.target, rhs, env, false);
                    return rhs;
                }
                return e.typeError("Invalid assignment target");
            }
            const r = try evalRef(e, a.target, env);
            if (std.mem.eql(u8, a.op, "&&=")) {
                const cur = try refGet(e, r, env);
                if (!truthy(cur)) return cur;
                const rhs = try evalExpr(e, a.value, env);
                try refSet(e, r, env, rhs);
                return rhs;
            }
            if (std.mem.eql(u8, a.op, "||=")) {
                const cur = try refGet(e, r, env);
                if (truthy(cur)) return cur;
                const rhs = try evalExpr(e, a.value, env);
                try refSet(e, r, env, rhs);
                return rhs;
            }
            if (std.mem.eql(u8, a.op, "??=")) {
                const cur0 = try refGet(e, r, env);
                if (cur0 != .undefined and cur0 != .null) return cur0;
                const rhs = try evalExpr(e, a.value, env);
                try refSet(e, r, env, rhs);
                return rhs;
            }
            const rhs = try evalExpr(e, a.value, env);
            if (std.mem.eql(u8, a.op, "=")) {
                try refSet(e, r, env, rhs);
                return rhs;
            }
            const cur = try refGet(e, r, env);
            const base_op = a.op[0 .. a.op.len - 1];
            const nv = try evalBinaryOp(e, base_op, cur, rhs);
            try refSet(e, r, env, nv);
            return nv;
        },
        .cond => |c| {
            const cv = try evalExpr(e, c.c, env);
            if (truthy(cv)) return evalExpr(e, c.t, env);
            return evalExpr(e, c.f, env);
        },
        .template => |t| {
            var out: std.Io.Writer.Allocating = .init(e.alloc);
            const w = &out.writer;
            for (t.parts, 0..) |part, i| {
                try w.writeAll(part);
                if (i < t.exprs.len) {
                    const v = try evalExpr(e, t.exprs[i], env);
                    try w.writeAll(try toStringE(e, v));
                }
            }
            return .{ .str = try out.toOwnedSlice() };
        },
        .tagged => |t| {
            const tag_val = try evalExpr(e, t.tag, env);
            var part_vals: std.ArrayList(Value) = .empty;
            defer part_vals.deinit(e.alloc);
            for (t.parts) |p| try part_vals.append(e.alloc, .{ .str = p });
            const strings_arr = try e.makeArray(part_vals.items);
            const raw = try e.makeArray(part_vals.items);
            try strings_arr.props.put("raw", .{ .obj = raw });
            var args: std.ArrayList(Value) = .empty;
            defer args.deinit(e.alloc);
            try args.append(e.alloc, .{ .obj = strings_arr });
            for (t.exprs) |exx| try args.append(e.alloc, try evalExpr(e, exx, env));
            return callValue(e, tag_val, .undefined, args.items);
        },
        .seq => |items| {
            var last: Value = .undefined;
            for (items) |it| last = try evalExpr(e, it, env);
            return last;
        },
        .await_ => |operand| {
            const v = try evalExpr(e, operand, env);
            e.flushMicrotasks();
            if (v == .obj and std.mem.eql(u8, v.obj.kind_tag, "Promise")) {
                if (v.obj.promise_state == .fulfilled) return v.obj.promise_value;
                if (v.obj.promise_state == .rejected) {
                    e.throw_value = v.obj.promise_value;
                    return error.Throw;
                }
            }
            return v;
        },
        .yield_ => |operand| {
            var yv: Value = .undefined;
            if (operand) |o| yv = try evalExpr(e, o, env);
            return genYieldValue(e, yv);
        },
        .yield_star => |operand| {
            const dv = try evalExpr(e, operand, env);
            const vals = if (e.gen_replay) |gr| (if (gr.gen.gen_is_async) try iterateValuesAwait(e, dv) else try iterateValues(e, dv)) else try iterateValues(e, dv);
            for (vals) |x| _ = try genYieldValue(e, x);
            return .undefined;
        },
    }
}
fn typeOfName(v: Value) []const u8 {
    return switch (v) {
        .undefined => "undefined",
        .null => "object",
        .bool => "boolean",
        .num => "number",
        .str => "string",
        .obj => if (v.obj.func != null) "function" else "object",
    };
}
fn evalBinaryOp(e: *Engine, op: []const u8, l: Value, r: Value) Error!Value {
    if (std.mem.eql(u8, op, "+")) {
        const lp = try toPrimitive(e, l, false);
        const rp = try toPrimitive(e, r, false);
        if (lp == .str or rp == .str) {
            const ls = try toStringE(e, lp);
            const rs = try toStringE(e, rp);
            return .{ .str = try std.mem.concat(e.alloc, u8, &.{ ls, rs }) };
        }
        return .{ .num = (try toNumber(e, lp)) + (try toNumber(e, rp)) };
    }
    if (std.mem.eql(u8, op, "-")) return .{ .num = (try toNumber(e, l)) - (try toNumber(e, r)) };
    if (std.mem.eql(u8, op, "*")) return .{ .num = (try toNumber(e, l)) * (try toNumber(e, r)) };
    if (std.mem.eql(u8, op, "/")) return .{ .num = (try toNumber(e, l)) / (try toNumber(e, r)) };
    if (std.mem.eql(u8, op, "%")) {
        const a = try toNumber(e, l);
        const b = try toNumber(e, r);
        return .{ .num = @rem(a, b) };
    }
    if (std.mem.eql(u8, op, "**")) return .{ .num = std.math.pow(f64, try toNumber(e, l), try toNumber(e, r)) };
    if (std.mem.eql(u8, op, "<<")) {
        const a = try toInt32(e, l);
        const sh: u5 = @intCast(toUint32Num(try toNumber(e, r)) & 31);
        return .{ .num = @floatFromInt(a << sh) };
    }
    if (std.mem.eql(u8, op, ">>")) {
        const a = try toInt32(e, l);
        const sh: u5 = @intCast(toUint32Num(try toNumber(e, r)) & 31);
        return .{ .num = @floatFromInt(a >> sh) };
    }
    if (std.mem.eql(u8, op, ">>>")) {
        const a = try toInt32(e, l);
        const sh: u5 = @intCast(toUint32Num(try toNumber(e, r)) & 31);
        return .{ .num = @floatFromInt(@as(u32, @bitCast(a)) >> sh) };
    }
    if (std.mem.eql(u8, op, "&")) return .{ .num = @floatFromInt((try toInt32(e, l)) & (try toInt32(e, r))) };
    if (std.mem.eql(u8, op, "|")) return .{ .num = @floatFromInt((try toInt32(e, l)) | (try toInt32(e, r))) };
    if (std.mem.eql(u8, op, "^")) return .{ .num = @floatFromInt((try toInt32(e, l)) ^ (try toInt32(e, r))) };
    if (std.mem.eql(u8, op, "===")) return .{ .bool = strictEq(l, r) };
    if (std.mem.eql(u8, op, "!==")) return .{ .bool = !strictEq(l, r) };
    if (std.mem.eql(u8, op, "==")) return .{ .bool = try looseEq(e, l, r) };
    if (std.mem.eql(u8, op, "!=")) return .{ .bool = !(try looseEq(e, l, r)) };
    if (std.mem.eql(u8, op, "<") or std.mem.eql(u8, op, ">") or std.mem.eql(u8, op, "<=") or std.mem.eql(u8, op, ">=")) {
        const lp = try toPrimitive(e, l, false);
        const rp = try toPrimitive(e, r, false);
        if (lp == .str and rp == .str) {
            const cmp = std.mem.order(u8, lp.str, rp.str);
            if (std.mem.eql(u8, op, "<")) return .{ .bool = cmp == .lt };
            if (std.mem.eql(u8, op, ">")) return .{ .bool = cmp == .gt };
            if (std.mem.eql(u8, op, "<=")) return .{ .bool = cmp != .gt };
            return .{ .bool = cmp != .lt };
        }
        const a = try toNumber(e, lp);
        const b = try toNumber(e, rp);
        if (std.mem.eql(u8, op, "<")) return .{ .bool = a < b };
        if (std.mem.eql(u8, op, ">")) return .{ .bool = a > b };
        if (std.mem.eql(u8, op, "<=")) return .{ .bool = a <= b };
        return .{ .bool = a >= b };
    }
    if (std.mem.eql(u8, op, "in")) {
        if (r != .obj and r != .str) return e.typeError("Cannot use 'in' operator");
        const key = try toPropertyKey(e, l);
        return .{ .bool = try hasProperty(e, r, key) };
    }
    if (std.mem.eql(u8, op, "instanceof")) {
        if (r != .obj) return e.typeError("Right-hand side of instanceof is not callable");
        const proto_val = try getProperty(e, r, "prototype");
        if (proto_val != .obj) return e.typeError("prototype is not an object");
        if (l != .obj) return .{ .bool = false };
        var cur = l.obj.proto;
        while (cur) |o| {
            if (o == proto_val.obj) return .{ .bool = true };
            cur = o.proto;
        }
        return .{ .bool = false };
    }
    return e.typeError("Unknown operator");
}
const ExecRes = struct { ctrl: Control = .{}, value: Value = .undefined };
pub fn execStmts(e: *Engine, stmts: []const *Stmt, env: *Env, last: ?*Value) Error!Control {
    var lastv: Value = .undefined;
    for (stmts) |s| {
        const r = try execStmt(e, s, env);
        if (r.ctrl.kind != .normal) {
            if (last) |lp| lp.* = r.ctrl.value;
            return r.ctrl;
        }
        lastv = r.value;
    }
    if (last) |lp| lp.* = lastv;
    return .{};
}
fn execBlockScoped(e: *Engine, stmts: []const *Stmt, env: *Env, last: ?*Value) Error!Control {
    const child = try newEnv(e, env, lookupThis(env));
    return execStmts(e, stmts, child, last);
}
fn execStmt(e: *Engine, s: *Stmt, env: *Env) Error!ExecRes {
    switch (s.*) {
        .empty => return .{},
        .block => |b| {
            var last: Value = .undefined;
            const ctrl = try execBlockScoped(e, b, env, &last);
            return .{ .ctrl = ctrl, .value = last };
        },
        .var_decl => |vd| {
            var last: Value = .undefined;
            for (vd.items) |it| {
                var v: Value = .undefined;
                if (it.init) |ie| v = try evalExpr(e, ie, env);
                last = v;
                if (it.pattern) |pat| {
                    try assignPatternScoped(e, pat, v, env, vd.kind);
                } else if (it.name.len > 0) {
                    try envSetVarDecl(e, env, vd.kind, it.name, v);
                }
            }
            return .{ .value = last };
        },
        .func_decl => |fl| {
            const flc = fl;
            const fv = try makeJsFunction(e, &flc, env);
            if (fl.name.len > 0) try env.vars.put(fl.name, fv);
            return .{ .value = fv };
        },
        .class_decl => |cl| {
            const clc = cl;
            const cv = try makeClass(e, &clc, env);
            if (cl.name.len > 0) try env.vars.put(cl.name, cv);
            return .{ .value = cv };
        },
        .expr => |ex| {
            const v = try evalExpr(e, ex, env);
            return .{ .value = v };
        },
        .if_ => |v| {
            const c = try evalExpr(e, v.cond, env);
            if (truthy(c)) return execStmt(e, v.then_, env);
            if (v.else_) |el| return execStmt(e, el, env);
            return .{};
        },
        .while_ => |v| {
            while (true) {
                const c = try evalExpr(e, v.cond, env);
                if (!truthy(c)) break;
                const r = try execStmt(e, v.body, env);
                if (r.ctrl.kind == .break_) {
                    if (r.ctrl.label.len == 0) break;
                    return r;
                }
                if (r.ctrl.kind == .continue_ and r.ctrl.label.len == 0) continue;
                if (r.ctrl.kind != .normal) return r;
            }
            return .{};
        },
        .do_while => |v| {
            while (true) {
                const r = try execStmt(e, v.body, env);
                if (r.ctrl.kind == .break_ and r.ctrl.label.len == 0) break;
                if (r.ctrl.kind == .continue_ and r.ctrl.label.len != 0) return r;
                if (r.ctrl.kind == .return_) return r;
                const c = try evalExpr(e, v.cond, env);
                if (!truthy(c)) break;
            }
            return .{};
        },
        .for_ => |v| {
            const loop_env = try newEnv(e, env, lookupThis(env));
            if (v.init) |ini| _ = try execStmt(e, ini, loop_env);
            while (true) {
                if (v.cond) |cond| {
                    const c = try evalExpr(e, cond, loop_env);
                    if (!truthy(c)) break;
                }
                const r = try execStmt(e, v.body, loop_env);
                if (r.ctrl.kind == .break_) {
                    if (r.ctrl.label.len == 0) break;
                    return r;
                }
                if (r.ctrl.kind == .return_) return r;
                if (r.ctrl.kind == .continue_ and r.ctrl.label.len != 0) return r;
                if (v.update) |u| _ = try evalExpr(e, u, loop_env);
            }
            return .{};
        },
        .for_inof => |v| {
            const over = try evalExpr(e, v.over, env);
            var values: std.ArrayList(Value) = .empty;
            defer values.deinit(e.alloc);
            if (v.is_of) {
                const vals = if (v.is_await) try iterateValuesAwait(e, over) else try iterateValues(e, over);
                for (vals) |x| try values.append(e.alloc, x);
            } else {
                if (over == .obj) {
                    var cur: ?*Object = over.obj;
                    var seen_keys: std.ArrayList([]const u8) = .empty;
                    defer seen_keys.deinit(e.alloc);
                    while (cur) |o| {
                        var it = o.props.keyIterator();
                        while (it.next()) |k| {
                            var key = k.*;
                            if (std.mem.startsWith(u8, key, "get:") or std.mem.startsWith(u8, key, "set:")) key = key[4..];
                            var dup = false;
                            for (seen_keys.items) |sk| if (std.mem.eql(u8, sk, key)) {
                                dup = true;
                            };
                            if (!dup) {
                                try seen_keys.append(e.alloc, key);
                                try values.append(e.alloc, .{ .str = key });
                            }
                        }
                        if (o.items) |items| {
                            for (items.items, 0..) |_, idx| {
                                const ks = try std.fmt.allocPrint(e.alloc, "{d}", .{idx});
                                try values.append(e.alloc, .{ .str = ks });
                            }
                        }
                        cur = o.proto;
                    }
                } else if (over == .str) {
                    const vals = try iterateValues(e, over);
                    for (vals, 0..) |_, idx| try values.append(e.alloc, .{ .num = @floatFromInt(idx) });
                }
            }
            for (values.items) |item| {
                const iter_env = try newEnv(e, env, lookupThis(env));
                if (v.decl) {
                    if (v.target.* == .ident) try iter_env.vars.put(v.target.ident, item) else try assignPattern(e, v.target, item, iter_env, true);
                } else {
                    const r = try evalRef(e, v.target, iter_env);
                    try refSet(e, r, iter_env, item);
                }
                const r = try execStmt(e, v.body, iter_env);
                if (r.ctrl.kind == .break_) {
                    if (r.ctrl.label.len == 0) break;
                    return r;
                }
                if (r.ctrl.kind == .return_) return r;
                if (r.ctrl.kind == .continue_ and r.ctrl.label.len != 0) return r;
            }
            return .{};
        },
        .return_ => |v| {
            var val: Value = .undefined;
            if (v) |ex| val = try evalExpr(e, ex, env);
            return .{ .ctrl = .{ .kind = .return_, .value = val } };
        },
        .break_ => |label| return .{ .ctrl = .{ .kind = .break_, .label = label } },
        .continue_ => |label| return .{ .ctrl = .{ .kind = .continue_, .label = label } },
        .throw_ => |ex| {
            e.throw_value = try evalExpr(e, ex, env);
            return error.Throw;
        },
        .try_ => |v| {
            var result: ExecRes = .{};
            var pending = false;
            var thrown: Value = .undefined;
            result = execStmt(e, v.body, env) catch |err| blk: {
                if (err == error.Throw) {
                    pending = true;
                    thrown = e.throw_value;
                    break :blk ExecRes{};
                }
                return err;
            };
            if (pending and v.catch_body != null) {
                const cenv = try newEnv(e, env, lookupThis(env));
                if (v.catch_param) |cp| try assignPattern(e, cp, thrown, cenv, true);
                pending = false;
                result = execStmt(e, v.catch_body.?, cenv) catch |err| blk: {
                    if (err == error.Throw) {
                        pending = true;
                        thrown = e.throw_value;
                        break :blk ExecRes{};
                    }
                    return err;
                };
            }
            if (v.finally_body) |fb| {
                const save_pending = pending;
                const save_thrown = thrown;
                const save_result = result;
                pending = false;
                const fr = try execStmt(e, fb, env);
                if (fr.ctrl.kind != .normal) return fr;
                pending = save_pending;
                thrown = save_thrown;
                result = save_result;
            }
            if (pending) {
                e.throw_value = thrown;
                return error.Throw;
            }
            return result;
        },
        .switch_ => |v| {
            const disc = try evalExpr(e, v.disc, env);
            const senv = try newEnv(e, env, lookupThis(env));
            var start_idx: ?usize = null;
            var default_idx: ?usize = null;
            for (v.cases, 0..) |c, idx| {
                if (c.test_expr) |te| {
                    const tv = try evalExpr(e, te, senv);
                    if (strictEq(disc, tv)) {
                        start_idx = idx;
                        break;
                    }
                } else default_idx = idx;
            }
            if (start_idx == null) start_idx = default_idx;
            const si = start_idx orelse return .{};
            var idx = si;
            while (idx < v.cases.len) : (idx += 1) {
                const r = try execStmts(e, v.cases[idx].body, senv, null);
                if (r.kind == .break_) {
                    if (r.label.len == 0) return .{};
                    return .{ .ctrl = r };
                }
                if (r.kind != .normal) return .{ .ctrl = r };
            }
            return .{};
        },
        .labeled => |v| {
            const r = try execStmt(e, v.body, env);
            if ((r.ctrl.kind == .break_ or r.ctrl.kind == .continue_) and std.mem.eql(u8, r.ctrl.label, v.label)) {
                return .{ .value = r.value };
            }
            return r;
        },
    }
}
fn assignPatternScoped(e: *Engine, pat: *Expr, v: Value, env: *Env, kind: []const u8) Error!void {
    if (std.mem.eql(u8, kind, "var")) {
        try assignPattern(e, pat, v, env, true);
        return;
    }
    try assignPattern(e, pat, v, env, true);
}
pub fn evalScript(e: *Engine, src: []const u8) Error!Value {
    return evalScriptEnv(e, src, e.global_env);
}
pub fn evalScriptEnv(e: *Engine, src: []const u8, env: *Env) Error!Value {
    var lexer: Lexer = .{ .alloc = e.alloc, .src = src };
    lexer.run() catch |err| {
        if (err == error.OutOfMemory) return err;
        return e.syntaxError("Unexpected token");
    };
    var parser: Parser = .{ .alloc = e.alloc, .toks = lexer.tokens.items };
    const prog = parser.parseProgram() catch return e.syntaxError("Unexpected token");
    hoistInto(e, prog.stmts, env) catch {};
    var last: Value = .undefined;
    _ = execStmts(e, prog.stmts, env, &last) catch |err| {
        if (err == error.Throw) return err;
        return err;
    };
    e.flushMicrotasks();
    return last;
}
const chunk_marker_b = 0;


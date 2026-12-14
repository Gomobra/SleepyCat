const std = @import("std");
const builtin = @import("builtin");
const regex = @import("regex.zig");

pub const Error = error{ Throw, Syntax, OutOfMemory, StackOverflow, InvalidRegex, WriteFailed, YieldSuspend } || std.mem.Allocator.Error;
pub fn randU64(e: *Engine) u64 {
    var x = e.rng_state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    e.rng_state = x;
    return x *% 0x2545F4914F6CDD1D;
}
pub fn nowNs() i64 {
    if (comptime builtin.os.tag == .windows) {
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
pub const Value = union(enum) {
    undefined,
    null,
    bool: bool,
    num: f64,
    str: []const u8,
    obj: *Object,
};
pub const NativeFn = *const fn (*Engine, *Object, Value, []const Value) Error!Value;
pub const Host = struct {
    ptr: *anyopaque,
    vt: *const VTable,
};
pub const VTable = struct {
    get: *const fn (*anyopaque, *Engine, []const u8) ?Value,
    set: *const fn (*anyopaque, *Engine, []const u8, Value) bool,
    call: *const fn (*anyopaque, *Engine, *Object, []const u8, []const Value) ?Value,
};
pub const ProxyInfo = struct { target: Value, handler: *Object };
pub const Param = struct { name: []const u8 = "", pattern: ?*Expr = null, default: ?*Expr = null, rest: bool = false };
pub const Func = struct {
    params: []Param = &.{},
    body: []const *Stmt = &.{},
    body_expr: ?*Expr = null,
    env: ?*Env = null,
    native: ?NativeFn = null,
    name: []const u8 = "",
    arrow: bool = false,
    constructible: bool = true,
    async_flag: bool = false,
    generator: bool = false,
    bound_target: ?Value = null,
    bound_this: Value = .undefined,
    bound_args: []Value = &.{},
    owner_ctor: ?*Object = null,
    jit_fn: ?JsJitFn = null,
    jit_tried: bool = false,
    jit_calls: u32 = 0,
    jit_nlocals: u32 = 0,
    jit_stacksz: u32 = 0,
};
pub const JsJitCtx = struct { locals: [*]i64, stack: [*]i64, fmod_fn: *const fn (f64, f64) callconv(.c) f64 };
pub const JsJitFn = *const fn (*JsJitCtx) callconv(.c) f64;
fn jsJitSupported() bool {
    return (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64) and (builtin.os.tag == .windows or builtin.os.tag == .linux) and std.c.getenv("SLEEPYCAT_NO_JS_JIT") == null;
}
fn jsFmod(a: f64, b: f64) callconv(.c) f64 {
    return a - @trunc(a / b) * b;
}
pub const ClassField = struct { name: []const u8, init: ?*Expr, is_static: bool = false, key_expr: ?*Expr = null };
pub const ClassInfo = struct {
    parent: ?*Object = null,
    fields: []const ClassField = &.{},
    ctor: ?*Object = null,
    construct_method: ?*Func = null,
    fields_done_key: []const u8 = "",
};
pub const Object = struct {
    props: std.StringHashMap(Value),
    proto: ?*Object = null,
    items: ?*std.ArrayList(Value) = null,
    list: ?*std.ArrayList(Value) = null,
    func: ?*Func = null,
    host: ?Host = null,
    proxy: ?*ProxyInfo = null,
    class_info: ?*ClassInfo = null,
    text: []const u8 = "",
    num_val: f64 = 0,
    kind_tag: []const u8 = "",
    promise_state: PromiseState = .pending,
    promise_value: Value = .undefined,
    gen_func: ?Value = null,
    gen_this: Value = .undefined,
    gen_args: []const Value = &.{},
    gen_sent: std.ArrayList(Value) = .empty,
    gen_yield_count: usize = 0,
    gen_done: bool = false,
    gen_return: Value = .undefined,
    gen_is_async: bool = false,
};
pub const GenReplay = struct {
    target: usize,
    counter: usize = 0,
    yielded: Value = .undefined,
    gen: *Object,
};
pub const Env = struct {
    vars: std.StringHashMap(Value),
    parent: ?*Env = null,
    this: Value = .undefined,
    is_var_boundary: bool = false,
    is_function: bool = false,
};
pub const Microtask = struct { callable: Value, this: Value, arg: Value };
pub const TimerHook = *const fn (*anyopaque, *Engine, Value, f64, bool) u32;
pub const ClearTimerHook = *const fn (*anyopaque, u32) void;
pub const FetchHook = *const fn (*anyopaque, *Engine, []const Value) Error!Value;
pub const LogHook = *const fn (*anyopaque, []const u8) void;
pub const BindingHook = *const fn (*anyopaque, *Engine, []const Value) void;

pub const PromiseState = enum { pending, fulfilled, rejected };
pub const Engine = struct {
    alloc: std.mem.Allocator,
    global: *Object,
    global_env: *Env,
    microtasks: std.ArrayList(Microtask) = .empty,
    throw_value: Value = .undefined,
    timer_hook: ?TimerHook = null,
    timer_ctx: ?*anyopaque = null,
    clear_timer_hook: ?ClearTimerHook = null,
    fetch_hook: ?FetchHook = null,
    fetch_ctx: ?*anyopaque = null,
    log_hook: ?LogHook = null,
    log_ctx: ?*anyopaque = null,
    binding_hook: ?BindingHook = null,
    binding_ctx: ?*anyopaque = null,
    gen_replay: ?*GenReplay = null,
    call_stack_names: std.ArrayList([]const u8) = .empty,
    track_stack: bool = false,
    jit_enabled: bool = true,
    depth: usize = 0,
    start_ns: i64 = 0,
    rng_state: u64 = 0x9E3779B97F4A7C15,
    symbol_counter: usize = 0,
    obj_proto: *Object,
    func_proto: *Object,
    array_proto: *Object,
    string_proto: *Object,
    number_proto: *Object,
    bool_proto: *Object,
    error_proto: *Object,
    promise_proto: *Object,
    date_proto: *Object,
    regexp_proto: *Object,
    map_proto: *Object,
    set_proto: *Object,

    pub fn create(alloc: std.mem.Allocator) Error!*Engine {
        const e = try alloc.create(Engine);
        e.track_stack = std.c.getenv("SLEEPYCAT_JS_DEBUG") != null;
        const g = try alloc.create(Object);
        const genv = try alloc.create(Env);
        e.* = .{
            .alloc = alloc,
            .global = g,
            .global_env = genv,
            .start_ns = nowNs(),
            .rng_state = @as(u64, @bitCast(nowNs())) | 1,
            .obj_proto = undefined,
            .func_proto = undefined,
            .array_proto = undefined,
            .string_proto = undefined,
            .number_proto = undefined,
            .bool_proto = undefined,
            .error_proto = undefined,
            .promise_proto = undefined,
            .date_proto = undefined,
            .regexp_proto = undefined,
            .map_proto = undefined,
            .set_proto = undefined,
        };
        g.* = .{ .props = std.StringHashMap(Value).init(alloc) };
        genv.* = .{ .vars = std.StringHashMap(Value).init(alloc), .this = .{ .obj = g }, .is_var_boundary = true };
        try e.installPrototypes();
        try e.installBuiltins();
        return e;
    }
    pub fn newObj(self: *Engine, proto: ?*Object) Error!*Object {
        const o = try self.alloc.create(Object);
        o.* = .{ .props = std.StringHashMap(Value).init(self.alloc), .proto = proto };
        return o;
    }
    pub fn makeObject(self: *Engine, proto: ?*Object) Error!*Object {
        return self.newObj(proto);
    }
    pub fn makeArray(self: *Engine, items_in: []const Value) Error!*Object {
        const o = try self.newObj(self.array_proto);
        const list = try self.alloc.create(std.ArrayList(Value));
        list.* = .empty;
        for (items_in) |v| try list.append(self.alloc, v);
        o.items = list;
        return o;
    }
    pub fn emptyArray(self: *Engine) Error!*Object {
        return self.makeArray(&.{});
    }
    fn makeFuncObj(self: *Engine, f: *Func) Error!*Object {
        const o = try self.newObj(self.func_proto);
        o.func = f;
        try o.props.put("name", .{ .str = f.name });
        try o.props.put("length", .{ .num = @floatFromInt(f.params.len) });
        if (f.constructible and f.native == null) {
            const p = try self.newObj(self.obj_proto);
            try p.props.put("constructor", .{ .obj = o });
            try o.props.put("prototype", .{ .obj = p });
        } else if (f.constructible and f.native != null) {
            const p = try self.newObj(self.obj_proto);
            try p.props.put("constructor", .{ .obj = o });
            try o.props.put("prototype", .{ .obj = p });
        }
        return o;
    }
    pub fn makeNative(self: *Engine, name: []const u8, arity: usize, native: NativeFn) Error!*Object {
        const f = try self.alloc.create(Func);
        const params = try self.alloc.alloc(Param, arity);
        for (params) |*p| p.* = .{};
        f.* = .{ .native = native, .name = name, .params = params, .constructible = false };
        const o = try self.makeFuncObj(f);
        return o;
    }
    pub fn makeNativeCtor(self: *Engine, name: []const u8, arity: usize, native: NativeFn) Error!*Object {
        const o = try self.makeNative(name, arity, native);
        o.func.?.constructible = true;
        if (!o.props.contains("prototype")) {
            const p = try self.newObj(self.obj_proto);
            try p.props.put("constructor", .{ .obj = o });
            try o.props.put("prototype", .{ .obj = p });
        }
        return o;
    }
    pub fn throwErr(self: *Engine, name: []const u8, msg: []const u8) Error {
        const o = self.newObj(self.error_proto) catch null;
        if (o) |obj| {
            obj.props.put("name", .{ .str = name }) catch {};
            obj.props.put("message", .{ .str = msg }) catch {};
            self.throw_value = .{ .obj = obj };
        } else {
            self.throw_value = .{ .str = msg };
        }
        return error.Throw;
    }
    pub fn typeError(self: *Engine, msg: []const u8) Error {
        if (std.c.getenv("SLEEPYCAT_JS_DEBUG")) |_| {
            std.debug.print("TypeError {s} stack:", .{msg});
            for (self.call_stack_names.items) |n| std.debug.print(" {s} <", .{if (n.len > 0) n else "?"});
            std.debug.print("\n", .{});
        }
        return self.throwErr("TypeError", msg);
    }
    pub fn refError(self: *Engine, msg: []const u8) Error {
        return self.throwErr("ReferenceError", msg);
    }
    pub fn rangeError(self: *Engine, msg: []const u8) Error {
        return self.throwErr("RangeError", msg);
    }
    pub fn syntaxError(self: *Engine, msg: []const u8) Error {
        return self.throwErr("SyntaxError", msg);
    }
    pub fn def(self: *Engine, obj: *Object, name: []const u8, v: Value) Error!void {
        _ = self;
        try obj.props.put(name, v);
    }
    pub fn defNative(self: *Engine, obj: *Object, name: []const u8, arity: usize, native: NativeFn) Error!void {
        const f = try self.makeNative(name, arity, native);
        try obj.props.put(name, .{ .obj = f });
    }
    pub fn defNativeCtorOn(self: *Engine, obj: *Object, name: []const u8, arity: usize, native: NativeFn) Error!void {
        const f = try self.makeNativeCtor(name, arity, native);
        try obj.props.put(name, .{ .obj = f });
    }

    pub fn log(self: *Engine, msg: []const u8) void {
        if (self.log_hook) |h| {
            h(self.log_ctx.?, msg);
        } else {
            std.debug.print("{s}\n", .{msg});
        }
    }
    pub fn nowMs(self: *Engine) f64 {
        const now = nowNs();
        return @floatFromInt(@divTrunc(now - self.start_ns, 1_000_000));
    }
    pub fn enqueueMicro(self: *Engine, callable: Value, this: Value, arg: Value) Error!void {
        try self.microtasks.append(self.alloc, .{ .callable = callable, .this = this, .arg = arg });
    }
    pub fn flushMicrotasks(self: *Engine) void {
        var idx: usize = 0;
        while (idx < self.microtasks.items.len) {
            const mt = self.microtasks.items[idx];
            idx += 1;
            _ = callValue(self, mt.callable, mt.this, &.{mt.arg}) catch {};
        }
        self.microtasks.clearRetainingCapacity();
    }
    fn installPrototypes(self: *Engine) Error!void {
        try installPrototypesFree(self);
    }
    fn installBuiltins(self: *Engine) Error!void {
        try installBuiltinsFree(self);
    }
};

pub const Lexer = @import("engine_parse.zig").Lexer;
pub const Parser = @import("engine_parse.zig").Parser;
pub const Expr = @import("engine_parse.zig").Expr;
pub const Stmt = @import("engine_parse.zig").Stmt;
pub const Program = @import("engine_parse.zig").Program;
pub const ArrItem = @import("engine_parse.zig").ArrItem;
pub const ObjEntry = @import("engine_parse.zig").ObjEntry;
pub const ArgItem = @import("engine_parse.zig").ArgItem;
pub const FuncLit = @import("engine_parse.zig").FuncLit;
pub const ClassMethod = @import("engine_parse.zig").ClassMethod;
pub const ClassLit = @import("engine_parse.zig").ClassLit;
pub const SwitchCase = @import("engine_parse.zig").SwitchCase;
pub const VarDeclItem = @import("engine_parse.zig").VarDeclItem;
pub const Control = struct { kind: enum { normal, break_, continue_, return_ } = .normal, value: Value = .undefined, label: []const u8 = "" };

pub fn newEnv(e: *Engine, parent: ?*Env, this: Value) Error!*Env {
    const env = try e.alloc.create(Env);
    env.* = .{ .vars = std.StringHashMap(Value).init(e.alloc), .parent = parent, .this = this };
    return env;
}
fn envLookupThis(env: *Env) Value {
    var cur: ?*Env = env;
    while (cur) |c| {
        if (c.is_function or c.parent == null) return c.this;
        cur = c.parent;
    }
    return .undefined;
}
pub fn envGet(e: *Engine, env: *Env, name: []const u8) Error!Value {
    var cur: ?*Env = env;
    while (cur) |c| {
        if (c.vars.get(name)) |v| return v;
        cur = c.parent;
    }
    if (e.global.props.get(name)) |v| return v;
    return e.refError(try std.fmt.allocPrint(e.alloc, "{s} is not defined", .{name}));
}
pub fn envResolvable(e: *Engine, env: *Env, name: []const u8) bool {
    var cur: ?*Env = env;
    while (cur) |c| {
        if (c.vars.contains(name)) return true;
        cur = c.parent;
    }
    return e.global.props.contains(name);
}
fn envDeclare(env: *Env, name: []const u8, v: Value) Error!void {
    try env.vars.put(name, v);
}
pub fn envSetVar(e: *Engine, env: *Env, name: []const u8, v: Value) Error!void {
    var cur: ?*Env = env;
    while (cur) |c| {
        if (c.vars.contains(name)) {
            try c.vars.put(name, v);
            return;
        }
        cur = c.parent;
    }
    try e.global.props.put(name, v);
}
pub fn envSetVarDecl(e: *Engine, env: *Env, kind: []const u8, name: []const u8, v: Value) Error!void {
    if (std.mem.eql(u8, kind, "var")) {
        var cur: ?*Env = env;
        while (cur) |c| {
            if (c.is_var_boundary) {
                try c.vars.put(name, v);
                if (c.parent == null) try e.global.props.put(name, v);
                return;
            }
            cur = c.parent;
        }
        try e.global.props.put(name, v);
        return;
    }
    try env.vars.put(name, v);
}

pub fn truthy(v: Value) bool {
    return switch (v) {
        .undefined, .null => false,
        .bool => |b| b,
        .num => |n| n != 0 and !std.math.isNan(n),
        .str => |s| s.len > 0,
        .obj => true,
    };
}
pub fn numToString(e: *Engine, n: f64) Error![]const u8 {
    if (std.math.isNan(n)) return "NaN";
    if (std.math.isInf(n)) return if (n > 0) "Infinity" else "-Infinity";
    if (n == 0) return "0";
    if (n == @floor(n) and @abs(n) < 9.223372036854776e18) {
        return std.fmt.allocPrint(e.alloc, "{d}", .{@as(i64, @intFromFloat(n))});
    }
    var buf: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{n}) catch return "0";
    return try e.alloc.dupe(u8, s);
}
pub fn parseNumString(s_in: []const u8) f64 {
    const s = std.mem.trim(u8, s_in, " \t\n\r\x0b\x0c\u{a0}");
    if (s.len == 0) return 0;
    if (std.mem.eql(u8, s, "Infinity") or std.mem.eql(u8, s, "+Infinity")) return std.math.inf(f64);
    if (std.mem.eql(u8, s, "-Infinity")) return -std.math.inf(f64);
    var body = s;
    var neg = false;
    if (body.len > 0 and (body[0] == '+' or body[0] == '-')) {
        neg = body[0] == '-';
        body = body[1..];
    }
    if (body.len > 2 and body[0] == '0' and (body[1] == 'x' or body[1] == 'X')) {
        const v = std.fmt.parseInt(u64, body[2..], 16) catch return std.math.nan(f64);
        const f: f64 = @floatFromInt(v);
        return if (neg) -f else f;
    }
    if (body.len > 2 and body[0] == '0' and (body[1] == 'b' or body[1] == 'B')) {
        const v = std.fmt.parseInt(u64, body[2..], 2) catch return std.math.nan(f64);
        const f: f64 = @floatFromInt(v);
        return if (neg) -f else f;
    }
    if (body.len > 2 and body[0] == '0' and (body[1] == 'o' or body[1] == 'O')) {
        const v = std.fmt.parseInt(u64, body[2..], 8) catch return std.math.nan(f64);
        const f: f64 = @floatFromInt(v);
        return if (neg) -f else f;
    }
    for (body) |c| {
        if (!(std.ascii.isDigit(c) or c == '.' or c == 'e' or c == 'E' or c == '+' or c == '-')) return std.math.nan(f64);
    }
    return std.fmt.parseFloat(f64, s) catch std.math.nan(f64);
}
pub fn toNumber(e: *Engine, v: Value) Error!f64 {
    return switch (v) {
        .undefined => std.math.nan(f64),
        .null => 0,
        .bool => |b| if (b) 1 else 0,
        .num => |n| n,
        .str => |s| parseNumString(s),
        .obj => blk: {
            const p = try toPrimitive(e, v, false);
            break :blk try toNumber(e, p);
        },
    };
}
pub fn toPrimitive(e: *Engine, v: Value, string_hint: bool) Error!Value {
    if (v != .obj) return v;
    const order = [_][]const u8{ "valueOf", "toString" };
    const rev = [_][]const u8{ "toString", "valueOf" };
    const seq = if (string_hint) rev else order;
    for (seq) |name| {
        const m = getProperty(e, v, name) catch continue;
        if (m == .obj and m.obj.func != null) {
            const r = try callValue(e, m, v, &.{});
            if (r != .obj) return r;
        }
    }
    return .{ .str = "[object Object]" };
}
pub fn toStringE(e: *Engine, v: Value) Error![]const u8 {
    return switch (v) {
        .undefined => "undefined",
        .null => "null",
        .bool => |b| if (b) "true" else "false",
        .num => |n| try numToString(e, n),
        .str => |s| s,
        .obj => blk: {
            const p = try toPrimitive(e, v, true);
            if (p == .obj) break :blk "[object Object]";
            break :blk try toStringE(e, p);
        },
    };
}
pub fn toInt32(e: *Engine, v: Value) Error!i32 {
    const n = try toNumber(e, v);
    return toInt32Num(n);
}
pub fn toInt32Num(n: f64) i32 {
    if (std.math.isNan(n) or std.math.isInf(n) or n == 0) return 0;
    const m = @mod(@floor(n), 4294967296.0);
    if (m >= 2147483648.0) return @intFromFloat(m - 4294967296.0);
    return @intFromFloat(m);
}
pub fn toUint32Num(n: f64) u32 {
    if (std.math.isNan(n) or std.math.isInf(n) or n == 0) return 0;
    const m = @mod(@floor(n), 4294967296.0);
    return @intFromFloat(m);
}
pub fn strictEq(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .undefined, .null => true,
        .bool => |x| x == b.bool,
        .num => |x| x == b.num,
        .str => |x| std.mem.eql(u8, x, b.str),
        .obj => |x| x == b.obj,
    };
}
pub fn sameValueZero(a: Value, b: Value) bool {
    if (a == .num and b == .num and std.math.isNan(a.num) and std.math.isNan(b.num)) return true;
    return strictEq(a, b);
}
pub fn looseEq(e: *Engine, a: Value, b: Value) Error!bool {
    if (strictEq(a, b)) return true;
    if ((a == .null and b == .undefined) or (a == .undefined and b == .null)) return true;
    if (a == .num and b == .str) return a.num == (try toNumber(e, b));
    if (a == .str and b == .num) return (try toNumber(e, a)) == b.num;
    if (a == .bool) return try looseEq(e, .{ .num = try toNumber(e, a) }, b);
    if (b == .bool) return try looseEq(e, a, .{ .num = try toNumber(e, b) });
    if (a == .obj and (b == .num or b == .str)) {
        const p = try toPrimitive(e, a, false);
        return try looseEq(e, p, b);
    }
    if (b == .obj and (a == .num or a == .str)) {
        const p = try toPrimitive(e, b, false);
        return try looseEq(e, a, p);
    }
    return false;
}
pub fn toPropertyKey(e: *Engine, v: Value) Error![]const u8 {
    if (v == .str) return v.str;
    if (v == .obj and v.obj.text.len > 0) return v.obj.text;
    return toStringE(e, v);
}
pub fn isArrayIndex(key: []const u8) ?usize {
    if (key.len == 0 or key.len > 10) return null;
    if (key.len > 1 and key[0] == '0') return null;
    for (key) |c| if (!std.ascii.isDigit(c)) return null;
    const v = std.fmt.parseInt(usize, key, 10) catch return null;
    if (v >= 4294967295) return null;
    return v;
}
pub fn defineAccessor(e: *Engine, obj: *Object, key: []const u8, getter: ?Value, setter: ?Value) Error!void {
    if (getter) |g| try obj.props.put(try std.fmt.allocPrint(e.alloc, "get:{s}", .{key}), g);
    if (setter) |s| try obj.props.put(try std.fmt.allocPrint(e.alloc, "set:{s}", .{key}), s);
}
pub fn findAccessor(e: *Engine, start: *Object, key: []const u8, is_get: bool) Error!?Value {
    const prefix = if (is_get) "get:" else "set:";
    const full = try std.fmt.allocPrint(e.alloc, "{s}{s}", .{ prefix, key });
    var cur: ?*Object = start;
    while (cur) |o| {
        if (o.props.get(full)) |v| return v;
        cur = o.proto;
    }
    return null;
}
pub fn getProperty(e: *Engine, v: Value, key_in: []const u8) Error!Value {
    if (v == .undefined or v == .null) {
        return e.typeError(try std.fmt.allocPrint(e.alloc, "Cannot read properties of {s} (reading '{s}')", .{ if (v == .null) "null" else "undefined", key_in }));
    }
    switch (v) {
        .str => |s| {
            if (std.mem.eql(u8, key_in, "length")) {
                var cnt: usize = 0;
                var idx: usize = 0;
                while (idx < s.len) {
                    const len = std.unicode.utf8ByteSequenceLength(s[idx]) catch @as(usize, 1);
                    idx += @max(1, len);
                    cnt += 1;
                }
                return .{ .num = @floatFromInt(cnt) };
            }
            if (isArrayIndex(key_in)) |ix| {
                var cnt: usize = 0;
                var idx: usize = 0;
                while (idx < s.len) {
                    const len = std.unicode.utf8ByteSequenceLength(s[idx]) catch @as(usize, 1);
                    if (cnt == ix) return .{ .str = s[idx .. idx + len] };
                    idx += @max(1, len);
                    cnt += 1;
                }
                return .undefined;
            }
            return getProperty(e, .{ .obj = e.string_proto }, key_in);
        },
        .num => return getProperty(e, .{ .obj = e.number_proto }, key_in),
        .bool => return getProperty(e, .{ .obj = e.bool_proto }, key_in),
        else => {},
    }
    const obj = v.obj;
    if (obj.proxy) |px| {
        const trap = try getProperty(e, .{ .obj = px.handler }, "get");
        if (trap == .obj and trap.obj.func != null) {
            return callValue(e, trap, .{ .obj = px.handler }, &.{ px.target, .{ .str = key_in }, v });
        }
        return getProperty(e, px.target, key_in);
    }
    if (obj.host) |h| {
        if (h.vt.get(h.ptr, e, key_in)) |hv| return hv;
    }
    if (std.mem.eql(u8, key_in, "size") and (std.mem.eql(u8, obj.kind_tag, "Map") or std.mem.eql(u8, obj.kind_tag, "Set"))) {
        if (obj.list) |l| {
            const n = if (std.mem.eql(u8, obj.kind_tag, "Map")) l.items.len / 2 else l.items.len;
            return .{ .num = @floatFromInt(n) };
        }
    }
    if (obj.items) |items| {
        if (std.mem.eql(u8, key_in, "length")) return .{ .num = @floatFromInt(items.items.len) };
        if (isArrayIndex(key_in)) |ix| {
            if (ix < items.items.len) return items.items[ix];
            if (obj.props.get(key_in)) |pv| return pv;
            return .undefined;
        }
    }
    if (obj.text.len > 0 and std.mem.eql(u8, obj.kind_tag, "String")) {
        if (std.mem.eql(u8, key_in, "length")) return .{ .num = @floatFromInt(obj.text.len) };
    }
    if (try findAccessor(e, obj, key_in, true)) |getter| {
        if (getter == .obj and getter.obj.func != null) return callValue(e, getter, v, &.{});
        return getter;
    }
    var cur: ?*Object = obj;
    while (cur) |o| {
        if (o.props.get(key_in)) |pv| return pv;
        cur = o.proto;
    }
    return .undefined;
}
pub fn setProperty(e: *Engine, v: Value, key_in: []const u8, new_val: Value) Error!void {
    if (v == .undefined or v == .null) return e.typeError("Cannot set properties of null or undefined");
    if (v != .obj and v != .str) return;
    if (v == .str) return;
    const obj = v.obj;
    if (obj.proxy) |px| {
        const trap = getProperty(e, .{ .obj = px.handler }, "set") catch .undefined;
        if (trap == .obj and trap.obj.func != null) {
            _ = try callValue(e, trap, .{ .obj = px.handler }, &.{ px.target, .{ .str = key_in }, new_val, v });
            return;
        }
        try setProperty(e, px.target, key_in, new_val);
        return;
    }
    if (obj.host) |h| {
        if (h.vt.set(h.ptr, e, key_in, new_val)) return;
    }
    if (try findAccessor(e, obj, key_in, false)) |setter| {
        if (setter == .obj and setter.obj.func != null) {
            _ = try callValue(e, setter, v, &.{new_val});
            return;
        }
    }
    if (obj.items) |items| {
        if (std.mem.eql(u8, key_in, "length")) {
            const n = try toNumber(e, new_val);
            if (n < 0 or @floor(n) != n) return e.rangeError("Invalid array length");
            const want: usize = @intFromFloat(n);
            while (items.items.len > want) _ = items.pop();
            while (items.items.len < want) try items.append(e.alloc, .undefined);
            return;
        }
        if (isArrayIndex(key_in)) |ix| {
            while (items.items.len <= ix) try items.append(e.alloc, .undefined);
            items.items[ix] = new_val;
            return;
        }
    }
    try obj.props.put(key_in, new_val);
}
pub fn hasProperty(e: *Engine, v: Value, key: []const u8) Error!bool {
    if (v == .obj) {
        const obj = v.obj;
        if (obj.host) |h| if (h.vt.get(h.ptr, e, key) != null) return true;
        if (obj.items != null and isArrayIndex(key) != null) return true;
        var cur: ?*Object = obj;
        while (cur) |o| {
            if (o.props.contains(key)) return true;
            cur = o.proto;
        }
        return false;
    }
    if (v == .str) {
        if (std.mem.eql(u8, key, "length")) return true;
        const gv = try getProperty(e, v, key);
        return gv != .undefined;
    }
    return false;
}
pub fn deleteProperty(e: *Engine, v: Value, key: []const u8) Error!bool {
    _ = e;
    if (v == .obj) {
        if (v.obj.items) |items| {
            if (isArrayIndex(key)) |ix| {
                if (ix < items.items.len) items.items[ix] = .undefined;
                return true;
            }
        }
        return v.obj.props.remove(key);
    }
    return true;
}
pub fn ownKeys(e: *Engine, v: Value) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(e.alloc);
    if (v != .obj) return out.toOwnedSlice(e.alloc);
    const obj = v.obj;
    if (obj.items) |items| {
        for (items.items, 0..) |_, i| try out.append(e.alloc, try std.fmt.allocPrint(e.alloc, "{d}", .{i}));
    }
    var it = obj.props.keyIterator();
    while (it.next()) |k| {
        var key = k.*;
        if (std.mem.startsWith(u8, key, "get:") or std.mem.startsWith(u8, key, "set:")) key = key[4..];
        if (obj.items != null and isArrayIndex(key) != null) continue;
        var dup = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, key)) dup = true;
        }
        if (!dup) try out.append(e.alloc, key);
    }
    return out.toOwnedSlice(e.alloc);
}
pub fn lookupThis(env: *Env) Value {
    return envLookupThis(env);
}
pub fn makeJsFunction(e: *Engine, fl: *const FuncLit, env: *Env) Error!Value {
    const f = try e.alloc.create(Func);
    f.* = .{
        .params = fl.params,
        .body = fl.body,
        .body_expr = fl.body_expr,
        .env = env,
        .name = fl.name,
        .arrow = fl.arrow,
        .async_flag = fl.async_flag,
        .generator = fl.generator,
        .constructible = !fl.arrow,
    };
    const o = try e.makeFuncObj(f);
    return .{ .obj = o };
}
fn executeAst(e: *Engine, f: *Func, this_in: Value, args: []const Value) Error!Value {
    const parent_env = f.env orelse e.global_env;
    var this_val = this_in;
    if (!f.arrow and (this_val == .undefined or this_val == .null)) this_val = .{ .obj = e.global };
    if (f.arrow) this_val = envLookupThis(parent_env);
    const env = try newEnv(e, parent_env, this_val);
    env.is_var_boundary = true;
    env.is_function = true;
    if (f.owner_ctor) |oc| try env.vars.put("__ctor", .{ .obj = oc });
    for (f.params, 0..) |*p, i| {
        if (p.rest) {
            var rest_items: std.ArrayList(Value) = .empty;
            defer rest_items.deinit(e.alloc);
            var j = i;
            while (j < args.len) : (j += 1) try rest_items.append(e.alloc, args[j]);
            const rest_arr = try e.makeArray(rest_items.items);
            if (p.pattern) |pat| {
                try assignPattern(e, pat, .{ .obj = rest_arr }, env, true);
            } else if (p.name.len > 0) {
                try env.vars.put(p.name, .{ .obj = rest_arr });
            }
            break;
        }
        var val: Value = if (i < args.len) args[i] else .undefined;
        if (val == .undefined) {
            if (p.default) |d| val = try evalExpr(e, d, env);
        }
        if (p.pattern) |pat| {
            try assignPattern(e, pat, val, env, true);
        } else if (p.name.len > 0) {
            try env.vars.put(p.name, val);
        }
    }
    var arr_items: std.ArrayList(Value) = .empty;
    defer arr_items.deinit(e.alloc);
    for (args) |a| try arr_items.append(e.alloc, a);
    const arg_arr = try e.makeArray(arr_items.items);
    try env.vars.put("arguments", .{ .obj = arg_arr });
    e.depth += 1;
    defer e.depth -= 1;
    if (e.track_stack) e.call_stack_names.append(e.alloc, f.name) catch {};
    defer {
        if (e.track_stack) _ = e.call_stack_names.pop();
    }
    if (e.depth > 5000) return e.rangeError("Maximum call stack size exceeded");
    if (f.body_expr) |ex| return try evalExpr(e, ex, env);
    hoistInto(e, f.body, env) catch {};
    var last: Value = .undefined;
    const ctrl = try execStmts(e, f.body, env, &last);
    if (ctrl.kind == .return_) return ctrl.value;
    return .undefined;
}
pub fn hoistInto(e: *Engine, stmts: []const *Stmt, env: *Env) Error!void {
    for (stmts) |s| try hoistStmt(e, s, env);
}
fn hoistStmt(e: *Engine, s: *Stmt, env: *Env) Error!void {
    switch (s.*) {
        .var_decl => |vd| {
            if (std.mem.eql(u8, vd.kind, "var")) {
                for (vd.items) |it| {
                    if (it.pattern) |pat| try hoistPattern(pat, env, e);
                    if (it.name.len > 0 and !env.vars.contains(it.name)) {
                        try env.vars.put(it.name, .undefined);
                        if (env == e.global_env and !e.global.props.contains(it.name)) try e.global.props.put(it.name, .undefined);
                    }
                }
            }
        },
        .func_decl => |fl| {
            if (fl.name.len > 0) {
                const fnval = try makeJsFunction(e, &fl, env);
                try env.vars.put(fl.name, fnval);
            }
        },
        .block => |b| try hoistInto(e, b, env),
        .if_ => |v| {
            try hoistStmt(e, v.then_, env);
            if (v.else_) |el| try hoistStmt(e, el, env);
        },
        .while_ => |v| try hoistStmt(e, v.body, env),
        .do_while => |v| try hoistStmt(e, v.body, env),
        .for_ => |v| {
            if (v.init) |ini| try hoistStmt(e, ini, env);
            try hoistStmt(e, v.body, env);
        },
        .for_inof => |v| try hoistStmt(e, v.body, env),
        .labeled => |v| try hoistStmt(e, v.body, env),
        .try_ => |v| {
            try hoistStmt(e, v.body, env);
            if (v.catch_body) |cb| try hoistStmt(e, cb, env);
            if (v.finally_body) |fb| try hoistStmt(e, fb, env);
        },
        .switch_ => |v| for (v.cases) |c| try hoistInto(e, c.body, env),
        else => {},
    }
}
fn hoistPattern(pat: *Expr, env: *Env, e: *Engine) Error!void {
    switch (pat.*) {
        .ident => |n| if (!env.vars.contains(n)) try env.vars.put(n, .undefined),
        .object => |entries| for (entries) |en| {
            if (en.value) |v| try hoistPattern(v, env, e);
            if (en.shorthand) {
                if (en.key) |k| if (!env.vars.contains(k)) try env.vars.put(k, .undefined);
            }
        },
        .array => |items| for (items) |it| if (it.expr) |ex| try hoistPattern(ex, env, e),
        else => {},
    }
}
extern "kernel32" fn VirtualAlloc(ptr: ?[*]u8, size: usize, alloc_type: u32, protect: u32) callconv(.winapi) ?[*]u8;
pub const JsJitLabel = struct { patches: std.ArrayList(usize), pos: ?usize = null };
pub const JsLoop = struct { break_label: usize, continue_label: usize };
const JsGen = @import("jsjit_x86.zig").JsGen;
const JsGenA = @import("jsjit_a64.zig").JsGenA;
fn collectJsStmt(alloc: std.mem.Allocator, names: *std.ArrayList([]const u8), s: *Stmt, top: bool) ?void {
    switch (s.*) {
        .block => |b| {
            for (b) |c| collectJsStmt(alloc, names, c, false) orelse return null;
        },
        .var_decl => |vd| {
            if (!top and !std.mem.eql(u8, vd.kind, "var")) return null;
            for (vd.items) |it| {
                if (it.pattern != null or it.name.len == 0) return null;
                for (names.items) |n| {
                    if (std.mem.eql(u8, n, it.name)) return null;
                }
                names.append(alloc, it.name) catch return null;
            }
        },
        .if_ => |v| {
            collectJsStmt(alloc, names, v.then_, false) orelse return null;
            if (v.else_) |e| collectJsStmt(alloc, names, e, false) orelse return null;
        },
        .while_ => |v| collectJsStmt(alloc, names, v.body, false) orelse return null,
        .do_while => |v| collectJsStmt(alloc, names, v.body, false) orelse return null,
        .for_ => |v| {
            if (v.init) |init| collectJsStmt(alloc, names, init, false) orelse return null;
            collectJsStmt(alloc, names, v.body, false) orelse return null;
        },
        .func_decl, .class_decl, .try_, .switch_, .for_inof, .labeled, .throw_ => return null,
        else => {},
    }
    return {};
}
fn allocExecJs(bytes: []const u8) ?JsJitFn {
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
    const f: JsJitFn = @ptrCast(@alignCast(ptr));
    return f;
}
fn compileJsJit(e: *Engine, f: *Func) ?JsJitFn {
    if (!jsJitSupported() or !e.jit_enabled) return null;
    if (f.async_flag or f.generator or f.native != null or f.bound_target != null) return null;
    var names: std.ArrayList([]const u8) = .empty;
    for (f.params) |pm| {
        if (pm.pattern != null or pm.default != null or pm.rest or pm.name.len == 0) return null;
        for (names.items) |n| {
            if (std.mem.eql(u8, n, pm.name)) return null;
        }
        names.append(e.alloc, pm.name) catch return null;
    }
    if (f.body_expr == null) {
        if (f.body.len == 0) return null;
        if (f.body[f.body.len - 1].* != .return_) return null;
        for (f.body) |s| {
            collectJsStmt(e.alloc, &names, s, true) orelse return null;
        }
    }
    var max_h: usize = 0;
    const bytes: []u8 = blk: {
        if (builtin.cpu.arch == .aarch64) {
            var g = JsGenA{ .alloc = e.alloc, .names = names.items };
            g.epilogue = g.newLabel() catch return null;
            g.emitPrologue() catch return null;
            if (f.body_expr) |ex| {
                g.genExpr(ex) catch return null;
                g.retTop() catch return null;
            } else {
                for (f.body) |s| g.genStmt(s) catch return null;
                if (g.failed) return null;
                g.movImm64(23, 0) catch return null;
                g.e32(0x9E670000 | (23 << 5) | 0) catch return null;
                g.jmpLabel(g.epilogue) catch return null;
            }
            if (g.failed) return null;
            g.bind(g.epilogue) catch return null;
            g.emitEpilogue() catch return null;
            max_h = g.max_h;
            break :blk g.code.toOwnedSlice(e.alloc) catch return null;
        }
        var g = JsGen{ .alloc = e.alloc, .names = names.items };
        g.epilogue = g.newLabel() catch return null;
        g.emitPrologue() catch return null;
        if (f.body_expr) |ex| {
            g.genExpr(ex) catch return null;
            g.popTo(0) catch return null;
            g.e8(0x66) catch return null;
            g.e8(0x48) catch return null;
            g.e8(0x0F) catch return null;
            g.e8(0x7E) catch return null;
            g.e8(0xC0) catch return null;
            g.jmpLabel(g.epilogue) catch return null;
        } else {
            for (f.body) |s| g.genStmt(s) catch return null;
            if (g.failed) return null;
            g.e8(0x66) catch return null;
            g.e8(0x0F) catch return null;
            g.e8(0x57) catch return null;
            g.e8(0xC0) catch return null;
            g.jmpLabel(g.epilogue) catch return null;
        }
        if (g.failed) return null;
        g.bind(g.epilogue) catch return null;
        g.emitEpilogue() catch return null;
        max_h = g.max_h;
        break :blk g.code.toOwnedSlice(e.alloc) catch return null;
    };
    f.jit_nlocals = @intCast(names.items.len);
    f.jit_stacksz = @intCast(max_h + 8);
    return allocExecJs(bytes);
}
fn tryRunJsJit(e: *Engine, f: *Func, args: []const Value) ?Value {
    if (f.jit_fn) |jf| {
        if (args.len < f.params.len) return null;
        for (f.params, 0..) |_, i| {
            if (args[i] != .num) return null;
        }
        const locals = e.alloc.alloc(i64, f.jit_nlocals) catch return null;
        defer e.alloc.free(locals);
        for (locals) |*l| l.* = @bitCast(@as(u64, 0x7FF8000000000000));
        for (f.params, 0..) |_, i| locals[i] = @bitCast(args[i].num);
        const stack = e.alloc.alloc(i64, f.jit_stacksz) catch return null;
        defer e.alloc.free(stack);
        @memset(stack, 0);
        var ctx = JsJitCtx{ .locals = locals.ptr, .stack = stack.ptr, .fmod_fn = &jsFmod };
        return .{ .num = jf(&ctx) };
    }
    if (!jsJitSupported() or !e.jit_enabled) return null;
    f.jit_calls += 1;
    if (f.jit_calls >= 16 and !f.jit_tried) {
        f.jit_tried = true;
        if (compileJsJit(e, f)) |jf| {
            f.jit_fn = jf;
            return tryRunJsJit(e, f, args);
        }
    }
    return null;
}
test "js jit numeric equivalence" {
    if (!jsJitSupported()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = try Engine.create(a);
    _ = try e.evalScript("function sum(n){ var s=0; var i=0; while(i<n){ s+=i; i++; } return s; }");
    const r0 = try e.evalScript("sum(100)");
    try std.testing.expectEqual(@as(f64, 4950), r0.num);
    for (0..30) |_| {
        const r = try e.evalScript("sum(1000)");
        try std.testing.expectEqual(@as(f64, 499500), r.num);
    }
    const sf = e.global.props.get("sum").?.obj.func.?;
    try std.testing.expect(sf.jit_fn != null);
    e.jit_enabled = false;
    const t0 = nowNs();
    const ri = try e.evalScript("var t1=0; for(var k=0;k<200;k++) t1+=sum(50000); t1");
    const interp_ns = nowNs() - t0;
    e.jit_enabled = true;
    const t1n = nowNs();
    const rj = try e.evalScript("var t2=0; for(var k=0;k<200;k++) t2+=sum(50000); t2");
    const jit_ns = nowNs() - t1n;
    try std.testing.expectEqual(ri.num, rj.num);
    std.debug.print("js jit bench sum50kx200: interp {d:.2}ms jit {d:.2}ms speedup x{d:.2}\n", .{ @as(f64, @floatFromInt(interp_ns)) / 1e6, @as(f64, @floatFromInt(jit_ns)) / 1e6, @as(f64, @floatFromInt(interp_ns)) / @as(f64, @floatFromInt(@max(@as(i64, 1), jit_ns))) });
    _ = try e.evalScript("function f2(x){ return x%3 + (x<10 ? 100 : 200); }");
    for (0..25) |_| {
        const r = try e.evalScript("f2(10)");
        try std.testing.expectEqual(@as(f64, 201), r.num);
    }
    const f2v = e.global.props.get("f2").?.obj.func.?;
    try std.testing.expect(f2v.jit_fn != null);
    const r5 = try e.evalScript("f2(5)");
    try std.testing.expectEqual(@as(f64, 102), r5.num);
    _ = try e.evalScript("function f3(x){ let y=x*2; y++; ++y; return y; }");
    for (0..25) |_| {
        const r = try e.evalScript("f3(10)");
        try std.testing.expectEqual(@as(f64, 23), r.num);
    }
    _ = try e.evalScript("function neg(x){ return -x + ~x; }");
    for (0..25) |_| {
        const r = try e.evalScript("neg(5)");
        try std.testing.expectEqual(@as(f64, -11), r.num);
    }
    const rs = try e.evalScript("typeof sum(100)");
    try std.testing.expectEqualSlices(u8, "number", rs.str);
}
pub fn callValue(e: *Engine, callee: Value, this_in: Value, args_in: []const Value) Error!Value {
    if (callee != .obj) {
        if (std.c.getenv("SLEEPYCAT_JS_DEBUG")) |_| {
            std.debug.print("callValue non-obj callee tag={s} stack:", .{@tagName(callee)});
            for (e.call_stack_names.items) |n| std.debug.print(" {s} <", .{if (n.len > 0) n else "?"});
            std.debug.print("\n", .{});
        }
        return e.typeError("value is not a function");
    }
    const obj = callee.obj;
    if (obj.proxy) |px| {
        const trap = try getProperty(e, .{ .obj = px.handler }, "apply");
        if (trap == .obj and trap.obj.func != null) {
            const arr = try e.makeArray(args_in);
            return callValue(e, trap, .{ .obj = px.handler }, &.{ px.target, this_in, .{ .obj = arr } });
        }
    }
    const f = obj.func orelse {
        if (std.c.getenv("SLEEPYCAT_JS_DEBUG")) |_| std.debug.print("callValue obj-not-func kind_tag={s} text={s}\n", .{ obj.kind_tag, obj.text });
        return e.typeError("value is not a function");
    };
    if (f.bound_target) |bt| {
        var merged: std.ArrayList(Value) = .empty;
        defer merged.deinit(e.alloc);
        for (f.bound_args) |a| try merged.append(e.alloc, a);
        for (args_in) |a| try merged.append(e.alloc, a);
        return callValue(e, bt, f.bound_this, merged.items);
    }
    if (f.native) |native| return native(e, obj, this_in, args_in);
    if (f.generator) return createGenerator(e, callee, this_in, args_in);
    if (f.async_flag) {
        const p = try makePromiseObject(e);
        const res = executeAst(e, f, this_in, args_in) catch |err| {
            if (err == error.Throw) {
                rejectPromise(e, p, e.throw_value);
                return .{ .obj = p };
            }
            return err;
        };
        resolvePromise(e, p, res);
        return .{ .obj = p };
    }
    if (tryRunJsJit(e, f, args_in)) |res| return res;
    return executeAst(e, f, this_in, args_in);
}
fn callAstDirect(e: *Engine, f: *Func, this_in: Value, args: []const Value) Error!Value {
    return executeAst(e, f, this_in, args);
}
fn iterResult(e: *Engine, value: Value, done: bool) Error!Value {
    const o = try e.newObj(e.obj_proto);
    try o.props.put("value", value);
    try o.props.put("done", .{ .bool = done });
    return .{ .obj = o };
}
fn genStep(e: *Engine, gen: *Object, sent: Value) Error!Value {
    if (gen.gen_done) return iterResult(e, gen.gen_return, true);
    const fv = gen.gen_func orelse return iterResult(e, .undefined, true);
    if (fv != .obj or fv.obj.func == null) return iterResult(e, .undefined, true);
    const f = fv.obj.func.?;
    if (gen.gen_yield_count > 0) {
        const idx = gen.gen_yield_count - 1;
        while (gen.gen_sent.items.len <= idx) try gen.gen_sent.append(e.alloc, .undefined);
        gen.gen_sent.items[idx] = sent;
    }
    var gr = GenReplay{ .target = gen.gen_yield_count, .gen = gen };
    const prev = e.gen_replay;
    e.gen_replay = &gr;
    const res = executeAst(e, f, gen.gen_this, gen.gen_args);
    e.gen_replay = prev;
    if (res) |ret| {
        gen.gen_done = true;
        gen.gen_return = ret;
        return iterResult(e, ret, true);
    } else |err| {
        if (err == error.YieldSuspend) {
            gen.gen_yield_count += 1;
            return iterResult(e, gr.yielded, false);
        }
        gen.gen_done = true;
        return err;
    }
}
fn genNextNative(e: *Engine, _: *Object, this_in: Value, args: []const Value) Error!Value {
    if (this_in != .obj) return e.typeError("generator next on non-generator");
    const gen = this_in.obj;
    const sent: Value = if (args.len > 0) args[0] else .undefined;
    if (gen.gen_is_async) {
        const p = try makePromiseObject(e);
        if (genStep(e, gen, sent)) |r| {
            resolvePromise(e, p, r);
        } else |err| {
            if (err == error.Throw) {
                rejectPromise(e, p, e.throw_value);
                return .{ .obj = p };
            }
            return err;
        }
        return .{ .obj = p };
    }
    return genStep(e, gen, sent);
}
fn genReturnNative(e: *Engine, _: *Object, this_in: Value, args: []const Value) Error!Value {
    if (this_in != .obj) return e.typeError("generator return on non-generator");
    const gen = this_in.obj;
    gen.gen_done = true;
    const v: Value = if (args.len > 0) args[0] else .undefined;
    gen.gen_return = v;
    const r = try iterResult(e, v, true);
    if (gen.gen_is_async) {
        const p = try makePromiseObject(e);
        resolvePromise(e, p, r);
        return .{ .obj = p };
    }
    return r;
}
fn genThrowNative(e: *Engine, _: *Object, this_in: Value, args: []const Value) Error!Value {
    if (this_in != .obj) return e.typeError("generator throw on non-generator");
    const gen = this_in.obj;
    gen.gen_done = true;
    const v: Value = if (args.len > 0) args[0] else .undefined;
    if (gen.gen_is_async) {
        const p = try makePromiseObject(e);
        rejectPromise(e, p, v);
        return .{ .obj = p };
    }
    e.throw_value = v;
    return error.Throw;
}
fn genSelfNative(_: *Engine, _: *Object, this_in: Value, _: []const Value) Error!Value {
    return this_in;
}
fn createGenerator(e: *Engine, callee: Value, this_in: Value, args_in: []const Value) Error!Value {
    const f = callee.obj.func.?;
    const o = try e.newObj(e.obj_proto);
    o.kind_tag = if (f.async_flag) "AsyncGenerator" else "Generator";
    o.gen_func = callee;
    o.gen_this = this_in;
    o.gen_args = try e.alloc.dupe(Value, args_in);
    o.gen_is_async = f.async_flag;
    try o.props.put("next", .{ .obj = try e.makeNative("next", 1, genNextNative) });
    try o.props.put("return", .{ .obj = try e.makeNative("return", 1, genReturnNative) });
    try o.props.put("throw", .{ .obj = try e.makeNative("throw", 1, genThrowNative) });
    if (f.async_flag) {
        try o.props.put("Symbol(Symbol.asyncIterator)", .{ .obj = try e.makeNative("Symbol(Symbol.asyncIterator)", 0, genSelfNative) });
    } else {
        try o.props.put("Symbol(Symbol.iterator)", .{ .obj = try e.makeNative("Symbol(Symbol.iterator)", 0, genSelfNative) });
    }
    return .{ .obj = o };
}
fn awaitSync(e: *Engine, v_in: Value) Error!Value {
    var v = v_in;
    if (v == .obj and std.mem.eql(u8, v.obj.kind_tag, "Promise")) {
        e.flushMicrotasks();
        if (v.obj.promise_state == .fulfilled) v = v.obj.promise_value;
        if (v.obj.promise_state == .rejected) {
            e.throw_value = v.obj.promise_value;
            return error.Throw;
        }
    }
    return v;
}
pub fn genYieldValue(e: *Engine, v: Value) Error!Value {
    if (e.gen_replay) |gr| {
        const idx = gr.counter;
        gr.counter += 1;
        if (idx < gr.target) {
            if (idx < gr.gen.gen_sent.items.len) return gr.gen.gen_sent.items[idx];
            return .undefined;
        }
        gr.yielded = v;
        return error.YieldSuspend;
    }
    return v;
}
pub fn iterateValuesAwait(e: *Engine, v: Value) Error![]const Value {
    if (v == .obj and v.obj.items == null) {
        const iter_fn = getProperty(e, v, "Symbol(Symbol.asyncIterator)") catch .undefined;
        if (iter_fn == .obj and iter_fn.obj.func != null) {
            var out: std.ArrayList(Value) = .empty;
            defer out.deinit(e.alloc);
            const iter = try callValue(e, iter_fn, v, &.{});
            while (true) {
                const nxt = try getProperty(e, iter, "next");
                if (!(nxt == .obj and nxt.obj.func != null)) break;
                const step_raw = try callValue(e, nxt, iter, &.{});
                const step = try awaitSync(e, step_raw);
                if (try getProperty(e, step, "done") == .bool and (try getProperty(e, step, "done")).bool) break;
                try out.append(e.alloc, try awaitSync(e, try getProperty(e, step, "value")));
            }
            return out.toOwnedSlice(e.alloc);
        }
    }
    const vals = try iterateValues(e, v);
    var out: std.ArrayList(Value) = .empty;
    defer out.deinit(e.alloc);
    for (vals) |x| try out.append(e.alloc, try awaitSync(e, x));
    return out.toOwnedSlice(e.alloc);
}
pub fn constructValue(e: *Engine, callee: Value, args: []const Value) Error!Value {
    if (callee != .obj) return e.typeError("value is not a constructor");
    const obj = callee.obj;
    const f = obj.func orelse return e.typeError("value is not a constructor");
    if (f.bound_target) |bt| {
        var merged: std.ArrayList(Value) = .empty;
        defer merged.deinit(e.alloc);
        for (f.bound_args) |a| try merged.append(e.alloc, a);
        for (args) |a| try merged.append(e.alloc, a);
        return constructValue(e, bt, merged.items);
    }
    if (!f.constructible) return e.typeError("is not a constructor");
    if (obj.class_info) |info| {
        const this_obj = try runClassCtor(e, obj, info, null, args);
        return .{ .obj = this_obj };
    }
    const proto_val = obj.props.get("prototype") orelse Value{ .obj = e.obj_proto };
    const proto_obj: ?*Object = if (proto_val == .obj) proto_val.obj else e.obj_proto;
    const this_obj = try e.newObj(proto_obj);
    if (f.native) |native| {
        const r = try native(e, obj, .{ .obj = this_obj }, args);
        if (r == .obj) return r;
        return .{ .obj = this_obj };
    }
    const r = try callAstDirect(e, f, .{ .obj = this_obj }, args);
    if (r == .obj) return r;
    return .{ .obj = this_obj };
}
fn initClassFields(e: *Engine, ctor: *Object, info: *ClassInfo, this_obj: *Object) Error!void {
    if (this_obj.props.contains(info.fields_done_key)) return;
    try this_obj.props.put(info.fields_done_key, .{ .bool = true });
    const fenv = if (ctor.func) |cf| (cf.env orelse e.global_env) else e.global_env;
    const env = try newEnv(e, fenv, .{ .obj = this_obj });
    for (info.fields) |fld| {
        if (fld.is_static) continue;
        var val: Value = .undefined;
        if (fld.init) |ie| val = try evalExpr(e, ie, env);
        try setProperty(e, .{ .obj = this_obj }, fld.name, val);
    }
}
pub fn runClassCtor(e: *Engine, ctor: *Object, info: *ClassInfo, this_in: ?*Object, args: []const Value) Error!*Object {
    const this_obj = this_in orelse blk: {
        const pv = ctor.props.get("prototype") orelse Value{ .obj = e.obj_proto };
        const po: ?*Object = if (pv == .obj) pv.obj else e.obj_proto;
        break :blk try e.newObj(po);
    };
    if (info.parent) |parent| {
        const done_key = try std.fmt.allocPrint(e.alloc, "__super_{s}", .{info.fields_done_key});
        if (!this_obj.props.contains(done_key)) {
            try this_obj.props.put(done_key, .{ .bool = true });
            if (parent.class_info) |pinfo| {
                _ = try runClassCtor(e, parent, pinfo, this_obj, args);
            } else {
                _ = try callValue(e, .{ .obj = parent }, .{ .obj = this_obj }, args);
            }
        }
        try initClassFields(e, ctor, info, this_obj);
    } else {
        try initClassFields(e, ctor, info, this_obj);
    }
    if (info.construct_method) |cm| {
        const r = try executeAst(e, cm, .{ .obj = this_obj }, args);
        if (r == .obj) return r.obj;
        return this_obj;
    }
    return this_obj;
}
pub fn makeClass(e: *Engine, lit: *const ClassLit, env: *Env) Error!Value {
    var parent_obj: ?*Object = null;
    if (lit.extends) |ex| {
        const pv = try evalExpr(e, ex, env);
        if (pv == .null) {
            parent_obj = null;
        } else if (pv == .obj) {
            parent_obj = pv.obj;
        } else return e.typeError("Class extends value is not a constructor");
    }
    const info = try e.alloc.create(ClassInfo);
    info.* = .{ .parent = parent_obj, .fields = lit.fields, .fields_done_key = try std.fmt.allocPrint(e.alloc, "__fields_{x}", .{e.symbol_counter}) };
    e.symbol_counter += 1;
    {
        var has_computed = false;
        for (lit.fields) |fld| {
            if (fld.key_expr != null) has_computed = true;
        }
        if (has_computed) {
            const copy = try e.alloc.dupe(ClassField, lit.fields);
            for (copy) |*fld| {
                if (fld.key_expr) |ke| fld.name = try toPropertyKey(e, try evalExpr(e, ke, env));
            }
            info.fields = copy;
        }
    }
    var ctor_func: *Func = undefined;
    var construct_method: ?ClassMethod = null;
    for (lit.methods) |m| {
        if (m.kind == .construct) {
            construct_method = m;
            break;
        }
    }
    if (construct_method) |cm| {
        const f = try e.alloc.create(Func);
        f.* = .{ .params = cm.func.params, .body = cm.func.body, .body_expr = cm.func.body_expr, .env = env, .name = lit.name, .constructible = true };
        ctor_func = f;
    } else {
        const f = try e.alloc.create(Func);
        f.* = .{ .env = env, .name = lit.name, .constructible = true };
        ctor_func = f;
    }
    const ctor = try e.makeFuncObj(ctor_func);
    ctor_func.owner_ctor = ctor;
    if (construct_method) |cm| {
        const mf = try e.alloc.create(Func);
        mf.* = .{ .params = cm.func.params, .body = cm.func.body, .body_expr = cm.func.body_expr, .env = env, .name = cm.name, .owner_ctor = ctor, .async_flag = cm.func.async_flag, .generator = cm.func.generator };
        info.construct_method = mf;
    }
    info.ctor = ctor;
    ctor.class_info = info;
    var proto_proto: ?*Object = e.obj_proto;
    if (parent_obj) |p| {
        if (p.props.get("prototype")) |pp| if (pp == .obj) {
            proto_proto = pp.obj;
        };
        ctor.proto = p;
    }
    const proto = try e.newObj(proto_proto);
    try proto.props.put("constructor", .{ .obj = ctor });
    try ctor.props.put("prototype", .{ .obj = proto });
    for (lit.methods) |m| {
        if (m.kind == .construct) continue;
        const mname = if (m.key_expr) |ke| try toPropertyKey(e, try evalExpr(e, ke, env)) else m.name;
        const f = try e.alloc.create(Func);
        f.* = .{ .params = m.func.params, .body = m.func.body, .body_expr = m.func.body_expr, .env = env, .name = mname, .constructible = false, .owner_ctor = ctor, .async_flag = m.func.async_flag, .generator = m.func.generator };
        const mv = Value{ .obj = try e.makeFuncObj(f) };
        const target = if (m.is_static) ctor else proto;
        switch (m.kind) {
            .method => try target.props.put(mname, mv),
            .get => try defineAccessor(e, target, mname, mv, null),
            .set => try defineAccessor(e, target, mname, null, mv),
            .construct => {},
        }
    }
    for (lit.fields) |fld| {
        if (fld.is_static) {
            const fname = if (fld.key_expr) |ke| try toPropertyKey(e, try evalExpr(e, ke, env)) else fld.name;
            var val: Value = .undefined;
            if (fld.init) |ie| {
                const env2 = try newEnv(e, env, .{ .obj = ctor });
                val = try evalExpr(e, ie, env2);
            }
            if (fname.len > 0) try ctor.props.put(fname, val);
        } else if (fld.init) |ie| {
            const env2 = try newEnv(e, env, .{ .obj = ctor });
            const v = try evalExpr(e, ie, env2);
            _ = v;
        }
    }
    if (lit.name.len > 0) {
        const inner = try newEnv(e, env, envLookupThis(env));
        try inner.vars.put(lit.name, .{ .obj = ctor });
    }
    return .{ .obj = ctor };
}
pub fn makePromiseObject(e: *Engine) Error!*Object {
    const o = try e.newObj(e.promise_proto);
    o.kind_tag = "Promise";
    const l = try e.alloc.create(std.ArrayList(Value));
    l.* = .empty;
    o.list = l;
    return o;
}
fn settlePromise(e: *Engine, p: *Object, state: PromiseState, val: Value) void {
    if (p.promise_state != .pending) return;
    p.promise_state = state;
    p.promise_value = val;
    if (p.list) |l| {
        for (l.items) |rv| {
            if (rv != .obj or rv.obj.items == null) continue;
            const items = rv.obj.items.?.items;
            if (items.len < 3) continue;
            const on_ful = items[0];
            const on_rej = items[1];
            const derived = items[2];
            const handler = if (state == .fulfilled) on_ful else on_rej;
            if (handler == .obj and handler.obj.func != null and derived == .obj) {
                const wrapper = makeReactionWrapper(e, handler, derived.obj) catch continue;
                e.enqueueMicro(wrapper, .undefined, val) catch {};
            }
        }
        l.clearRetainingCapacity();
    }
}
pub fn resolvePromise(e: *Engine, p: *Object, val: Value) void {
    if (val == .obj and val.obj.kind_tag.len > 0 and std.mem.eql(u8, val.obj.kind_tag, "Promise") and val.obj != p) {
        if (val.obj.promise_state == .fulfilled) {
            settlePromise(e, p, .fulfilled, val.obj.promise_value);
            return;
        }
        if (val.obj.promise_state == .rejected) {
            settlePromise(e, p, .rejected, val.obj.promise_value);
            return;
        }
        const pair = e.makeArray(&.{ .undefined, .undefined, .{ .obj = p } }) catch return;
        const res_fn = makeLaterFn(e, p, true) catch return;
        const rej_fn = makeLaterFn(e, p, false) catch return;
        pair.items.?.items[0] = res_fn;
        pair.items.?.items[1] = rej_fn;
        if (val.obj.list) |l| l.append(e.alloc, .{ .obj = pair }) catch {};
        return;
    }
    settlePromise(e, p, .fulfilled, val);
}
pub fn makeLaterFn(e: *Engine, target: *Object, is_resolve: bool) Error!Value {
    const o = try e.makeNative("__later", 1, laterNative);
    try o.props.put("__cap", .{ .obj = target });
    try o.props.put("__resolve", .{ .bool = is_resolve });
    return .{ .obj = o };
}
fn laterNative(e: *Engine, func: *Object, _: Value, args: []const Value) Error!Value {
    const cap = func.props.get("__cap") orelse return .undefined;
    const is_res = func.props.get("__resolve") orelse Value{ .bool = true };
    if (cap != .obj) return .undefined;
    const v = if (args.len > 0) args[0] else Value.undefined;
    if (is_res.bool) resolvePromise(e, cap.obj, v) else settlePromise(e, cap.obj, .rejected, v);
    return .undefined;
}
pub fn rejectPromise(e: *Engine, p: *Object, val: Value) void {
    settlePromise(e, p, .rejected, val);
}
pub fn thenPromise(e: *Engine, p: *Object, on_ful: Value, on_rej: Value) Error!Value {
    const derived = try makePromiseObject(e);
    const pair = try e.makeArray(&.{ on_ful, on_rej, .{ .obj = derived } });
    if (p.promise_state == .pending) {
        if (p.list) |l| try l.append(e.alloc, .{ .obj = pair });
    } else {
        const handler = if (p.promise_state == .fulfilled) on_ful else on_rej;
        if (handler == .obj and handler.obj.func != null) {
            try e.microtasks.append(e.alloc, .{ .callable = try makeReactionWrapper(e, handler, derived), .this = .undefined, .arg = p.promise_value });
        } else if (p.promise_state == .fulfilled) {
            settlePromise(e, derived, .fulfilled, p.promise_value);
        } else {
            settlePromise(e, derived, .rejected, p.promise_value);
        }
    }
    return .{ .obj = derived };
}
const chunk_marker_a = 0;

const Ref = @import("engine_eval.zig").Ref;
const assignPattern = @import("engine_eval.zig").assignPattern;
const execStmts = @import("engine_eval.zig").execStmts;
pub const evalExpr = @import("engine_eval.zig").evalExpr;
pub const evalScript = @import("engine_eval.zig").evalScript;
pub const evalScriptEnv = @import("engine_eval.zig").evalScriptEnv;
pub const iterateValues = @import("engine_eval.zig").iterateValues;
const installPrototypesFree = @import("engine_builtins.zig").installPrototypesFree;
const installBuiltinsFree = @import("engine_builtins.zig").installBuiltinsFree;
pub const materializeArrayLike_pub = @import("engine_builtins.zig").materializeArrayLike_pub;
const makeReactionWrapper = @import("engine_builtins.zig").makeReactionWrapper;
pub const makeRegexpValue = @import("engine_builtins.zig").makeRegexpValue;
test "arithmetic coercion equality" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = try Engine.create(a);
    try std.testing.expectEqual(@as(f64, 7), (try evalScript(e, "1+2*3")).num);
    try std.testing.expectEqualStrings("a1", (try evalScript(e, "'a'+1")).str);
    try std.testing.expect((try evalScript(e, "null==undefined")).bool);
    try std.testing.expect((try evalScript(e, "'5'==5")).bool);
    try std.testing.expect((try evalScript(e, "typeof 1")).str.len > 0);
}

test "closures loops classes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = try Engine.create(a);
    try std.testing.expectEqual(@as(f64, 3), (try evalScript(e, "function counter(){let n=0;return ()=>++n} const c=counter(); c(); c(); c();")).num);
    try std.testing.expectEqual(@as(f64, 10), (try evalScript(e, "let s=0; for(let i=0;i<5;i++) s+=i; s")).num);
    const cls = try evalScript(e, "class A { constructor(x){this.x=x} get dbl(){return this.x*2} inc(){return this.x+1} } class B extends A { constructor(x){ super(x); } add(y){return this.x+y} } const b=new B(20); b.dbl + b.inc() + b.add(1)");
    try std.testing.expectEqual(@as(f64, 82), cls.num);
}

test "arrays strings regex template destructure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = try Engine.create(a);
    try std.testing.expectEqualStrings("2-3-4", (try evalScript(e, "[1,2,3].map(x=>x+1).join('-')")).str);
    try std.testing.expectEqualStrings("axbxc", (try evalScript(e, "'a1b2c'.replace(/\\d/g,'x')")).str);
    try std.testing.expectEqualStrings("hi 5!", (try evalScript(e, "const n=5; `hi ${n}!`")).str);
    try std.testing.expectEqual(@as(f64, 11), (try evalScript(e, "const [x,y=9]=[7]; const {p,q:qq=3}={p:1}; x+qq+p")).num);
    try std.testing.expect((try evalScript(e, "/^(a+)(b*)$/.test('aabbb')")).bool);
    try std.testing.expectEqualStrings("foobar", (try evalScript(e, "'foo bar'.replace(' ','')")).str);
}

test "promise try json date map set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = try Engine.create(a);
    _ = try evalScript(e, "globalThis.__r = 0; Promise.resolve(20).then(v=>{ globalThis.__r = v+1; }).then(()=>{ globalThis.__r += 1; });");
    try std.testing.expectEqual(@as(f64, 22), (try evalScript(e, "globalThis.__r")).num);
    try std.testing.expectEqual(@as(f64, 5), (try evalScript(e, "try { throw 5; } catch(err) { err }")).num);
    try std.testing.expectEqualStrings("{\"a\":1}", (try evalScript(e, "JSON.stringify({a:1})")).str);
    try std.testing.expectEqual(@as(f64, 1), (try evalScript(e, "JSON.parse('{\"a\":1}').a")).num);
    try std.testing.expectEqual(@as(f64, 2024), (try evalScript(e, "new Date(Date.UTC(2024,0,15)).getUTCFullYear()")).num);
    try std.testing.expectEqual(@as(f64, 2), (try evalScript(e, "const m=new Map(); m.set('a',1); m.set('b',2); m.set('a',3); m.size")).num);
    try std.testing.expectEqual(@as(f64, 2), (try evalScript(e, "const s=new Set([1,1,2]); s.size")).num);
    _ = try evalScript(e, "async function f(){ return 40+2 } globalThis.__out=0; f().then(v=>{ globalThis.__out=v; });");
    try std.testing.expectEqual(@as(f64, 42), (try evalScript(e, "globalThis.__out")).num);
}







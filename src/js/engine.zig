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
        genv.* = .{ .vars = std.StringHashMap(Value).init(alloc), .this = .{ .obj = g } };
        try e.installPrototypes();
        try e.installBuiltins();
        return e;
    }
    fn newObj(self: *Engine, proto: ?*Object) Error!*Object {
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
    fn def(self: *Engine, obj: *Object, name: []const u8, v: Value) Error!void {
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

const TokenKind = enum { eof, ident, num, str, regex, template_no_sub, template_head, template_mid, template_tail, punct };
const Token = struct { kind: TokenKind, text: []const u8 = "", num: f64 = 0, flags: []const u8 = "", newline_before: bool = false };
const TemplateCtx = struct { brace_depth: usize = 0 };

const Lexer = struct {
    alloc: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,
    tokens: std.ArrayList(Token) = .empty,
    templates: std.ArrayList(TemplateCtx) = .empty,
    last_kind: ?TokenKind = null,
    last_text: []const u8 = "",
    pending_newline: bool = false,

    fn regexAllowed(self: *Lexer) bool {
        const lk = self.last_kind orelse return true;
        return switch (lk) {
            .eof, .num, .str, .regex, .template_no_sub, .template_tail => false,
            .template_head, .template_mid => true,
            .ident => blk: {
                const kw = std.StaticStringMap(void).initComptime(.{
                    .{ "return", {} }, .{ "typeof", {} }, .{ "case", {} }, .{ "delete", {} },
                    .{ "void", {} }, .{ "in", {} }, .{ "instanceof", {} }, .{ "new", {} },
                    .{ "throw", {} }, .{ "else", {} }, .{ "do", {} }, .{ "yield", {} }, .{ "await", {} },
                });
                break :blk kw.has(self.last_text);
            },
            .punct => !std.mem.eql(u8, self.last_text, ")") and !std.mem.eql(u8, self.last_text, "]") and
                !std.mem.eql(u8, self.last_text, "}") and !std.mem.eql(u8, self.last_text, "++") and
                !std.mem.eql(u8, self.last_text, "--"),
        };
    }
    fn push(self: *Lexer, tok: Token) !void {
        var t = tok;
        t.newline_before = self.pending_newline;
        self.pending_newline = false;
        try self.tokens.append(self.alloc, t);
        self.last_kind = t.kind;
        self.last_text = t.text;
    }
    fn scanTemplateChunk(self: *Lexer, head: bool) !Token {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        const w = &out.writer;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == '`') {
                self.pos += 1;
                if (head) {
                    return .{ .kind = .template_no_sub, .text = try out.toOwnedSlice() };
                }
                return .{ .kind = .template_tail, .text = try out.toOwnedSlice() };
            }
            if (c == '$' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '{') {
                self.pos += 2;
                try self.templates.append(self.alloc, .{});
                return .{ .kind = if (head) .template_head else .template_mid, .text = try out.toOwnedSlice() };
            }
            if (c == '\\' and self.pos + 1 < self.src.len) {
                self.pos += 1;
                try self.readEscape(w);
                continue;
            }
            try w.writeByte(c);
            self.pos += 1;
        }
        return .{ .kind = .template_no_sub, .text = try out.toOwnedSlice() };
    }
    fn readHex(self: *Lexer, n: usize) !u32 {
        if (self.pos + n > self.src.len) self.pos = self.src.len;
        const end = @min(self.src.len, self.pos + n);
        const v = std.fmt.parseInt(u32, self.src[self.pos..end], 16) catch 0;
        self.pos = end;
        return v;
    }
    fn readEscape(self: *Lexer, w: *std.Io.Writer) !void {
        if (self.pos >= self.src.len) return;
        const c = self.src[self.pos];
        self.pos += 1;
        switch (c) {
            'n' => try w.writeByte('\n'),
            't' => try w.writeByte('\t'),
            'r' => try w.writeByte('\r'),
            'b' => try w.writeByte(8),
            'f' => try w.writeByte(0x0c),
            'v' => try w.writeByte(0x0b),
            '0' => try w.writeByte(0),
            'x' => {
                const v = try self.readHex(2);
                try w.print("{u}", .{@as(u21, @intCast(v))});
            },
            'u' => {
                var v: u32 = 0;
                if (self.pos < self.src.len and self.src[self.pos] == '{') {
                    self.pos += 1;
                    const s = self.pos;
                    while (self.pos < self.src.len and self.src[self.pos] != '}') self.pos += 1;
                    v = std.fmt.parseInt(u32, self.src[s..self.pos], 16) catch 0xFFFD;
                    if (self.pos < self.src.len) self.pos += 1;
                } else v = try self.readHex(4);
                if (v >= 0xD800 and v <= 0xDBFF and self.pos + 1 < self.src.len and
                    self.src[self.pos] == '\\' and self.src[self.pos + 1] == 'u')
                {
                    const save = self.pos;
                    self.pos += 2;
                    const lo = try self.readHex(4);
                    if (lo >= 0xDC00 and lo <= 0xDFFF) {
                        v = 0x10000 + (((v - 0xD800) << 10) | (lo - 0xDC00));
                    } else self.pos = save;
                }
                try w.print("{u}", .{@as(u21, @intCast(v))});
            },
            '\n' => {},
            '\r' => {
                if (self.pos < self.src.len and self.src[self.pos] == '\n') self.pos += 1;
            },
            else => try w.writeByte(c),
        }
    }
    fn run(self: *Lexer) Error!void {
        if (std.mem.startsWith(u8, self.src, "#!")) {
            while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
        }
        const puncts = [_][]const u8{
            ">>>=", "===", "!==", "...", "<<=", ">>=", "**=", "&&=", "||=", "??=", ">>>",
            "=>",   "++",  "--",  "&&",  "||",  "??",  "?.",  "<=",  ">=",  "==",  "!=",
            "+=",   "-=",  "*=",  "/=",  "%=",  "&=",  "|=",  "^=",  "<<",  ">>",  "**",
        };
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == 0x0b or c == 0x0c) {
                self.pos += 1;
                continue;
            }
            if (c == '\n' or c == '\r') {
                if (c == '\r' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '\n') self.pos += 1;
                self.pos += 1;
                self.pending_newline = true;
                continue;
            }
            if (c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '/') {
                while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
                continue;
            }
            if (c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '*') {
                self.pos += 2;
                while (self.pos + 1 < self.src.len and !(self.src[self.pos] == '*' and self.src[self.pos + 1] == '/')) {
                    if (self.src[self.pos] == '\n') self.pending_newline = true;
                    self.pos += 1;
                }
                self.pos = @min(self.src.len, self.pos + 2);
                continue;
            }
            if (std.mem.startsWith(u8, self.src[self.pos..], "<!--")) {
                while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
                continue;
            }
            if (c == '}' and self.templates.items.len > 0 and
                self.templates.items[self.templates.items.len - 1].brace_depth == 0)
            {
                self.pos += 1;
                _ = self.templates.pop();
                try self.push(try self.scanTemplateChunk(false));
                continue;
            }
            if (c == '{' and self.templates.items.len > 0) {
                self.templates.items[self.templates.items.len - 1].brace_depth += 1;
            }
            if (c == '}' and self.templates.items.len > 0 and
                self.templates.items[self.templates.items.len - 1].brace_depth > 0)
            {
                self.templates.items[self.templates.items.len - 1].brace_depth -= 1;
            }
            if (c == '"' or c == '\'') {
                const q = c;
                self.pos += 1;
                var out: std.Io.Writer.Allocating = .init(self.alloc);
                const w = &out.writer;
                while (self.pos < self.src.len) {
                    const ch = self.src[self.pos];
                    if (ch == q) {
                        self.pos += 1;
                        break;
                    }
                    if (ch == '\\') {
                        self.pos += 1;
                        try self.readEscape(w);
                        continue;
                    }
                    if (ch == '\n') break;
                    try w.writeByte(ch);
                    self.pos += 1;
                }
                try self.push(.{ .kind = .str, .text = try out.toOwnedSlice() });
                continue;
            }
            if (c == '`') {
                self.pos += 1;
                try self.push(try self.scanTemplateChunk(true));
                continue;
            }
            if (c == '/' and self.regexAllowed()) {
                self.pos += 1;
                const start = self.pos;
                var in_class = false;
                while (self.pos < self.src.len) {
                    const ch = self.src[self.pos];
                    if (ch == '\\') {
                        self.pos = @min(self.src.len, self.pos + 2);
                        continue;
                    }
                    if (ch == '[') in_class = true;
                    if (ch == ']') in_class = false;
                    if (ch == '/' and !in_class) break;
                    if (ch == '\n') break;
                    self.pos += 1;
                }
                const pattern = self.src[start..self.pos];
                if (self.pos < self.src.len and self.src[self.pos] == '/') self.pos += 1;
                const fs = self.pos;
                while (self.pos < self.src.len and std.ascii.isAlphabetic(self.src[self.pos])) self.pos += 1;
                try self.push(.{ .kind = .regex, .text = pattern, .flags = self.src[fs..self.pos] });
                continue;
            }
            if (std.ascii.isDigit(c) or (c == '.' and self.pos + 1 < self.src.len and std.ascii.isDigit(self.src[self.pos + 1]))) {
                const start = self.pos;
                if (c == '0' and self.pos + 1 < self.src.len and (self.src[self.pos + 1] == 'x' or self.src[self.pos + 1] == 'X' or
                    self.src[self.pos + 1] == 'b' or self.src[self.pos + 1] == 'B' or self.src[self.pos + 1] == 'o' or self.src[self.pos + 1] == 'O'))
                {
                    self.pos += 2;
                    while (self.pos < self.src.len and (std.ascii.isAlphanumeric(self.src[self.pos]) or self.src[self.pos] == '_')) self.pos += 1;
                } else {
                    while (self.pos < self.src.len and (std.ascii.isDigit(self.src[self.pos]) or self.src[self.pos] == '_' or
                        self.src[self.pos] == '.'))
                    {
                        if (self.src[self.pos] == '.' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '.') break;
                        self.pos += 1;
                    }
                    if (self.pos < self.src.len and (self.src[self.pos] == 'e' or self.src[self.pos] == 'E')) {
                        self.pos += 1;
                        if (self.pos < self.src.len and (self.src[self.pos] == '+' or self.src[self.pos] == '-')) self.pos += 1;
                        while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) self.pos += 1;
                    }
                }
                var raw = self.src[start..self.pos];
                if (raw.len > 0 and raw[raw.len - 1] == 'n') raw = raw[0 .. raw.len - 1];
                var clean_buf: std.ArrayList(u8) = .empty;
                defer clean_buf.deinit(self.alloc);
                for (raw) |ch| if (ch != '_') try clean_buf.append(self.alloc, ch);
                const clean = try clean_buf.toOwnedSlice(self.alloc);
                const v = parseNumberLiteral(clean);
                try self.push(.{ .kind = .num, .text = raw, .num = v });
                continue;
            }
            if (std.ascii.isAlphabetic(c) or c == '_' or c == '$' or c >= 0x80 or
                (c == '#' and self.pos + 1 < self.src.len and (std.ascii.isAlphabetic(self.src[self.pos + 1]) or self.src[self.pos + 1] == '_')))
            {
                const start = self.pos;
                if (c == '#') self.pos += 1;
                while (self.pos < self.src.len) {
                    const ch = self.src[self.pos];
                    if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '$' or ch >= 0x80) {
                        self.pos += 1;
                    } else break;
                }
                try self.push(.{ .kind = .ident, .text = self.src[start..self.pos] });
                continue;
            }
            var matched = false;
            for (puncts) |p| {
                if (std.mem.startsWith(u8, self.src[self.pos..], p)) {
                    if (std.mem.eql(u8, p, "?.") and self.pos + 2 < self.src.len and std.ascii.isDigit(self.src[self.pos + 2])) continue;
                    try self.push(.{ .kind = .punct, .text = p });
                    self.pos += p.len;
                    matched = true;
                    break;
                }
            }
            if (matched) continue;
            try self.push(.{ .kind = .punct, .text = self.src[self.pos .. self.pos + 1] });
            self.pos += 1;
        }
        try self.push(.{ .kind = .eof });
    }
};

fn parseNumberLiteral(s: []const u8) f64 {
    if (s.len > 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) {
        const v = std.fmt.parseInt(u64, s[2..], 16) catch return 0;
        return @floatFromInt(v);
    }
    if (s.len > 2 and s[0] == '0' and (s[1] == 'b' or s[1] == 'B')) {
        const v = std.fmt.parseInt(u64, s[2..], 2) catch return 0;
        return @floatFromInt(v);
    }
    if (s.len > 2 and s[0] == '0' and (s[1] == 'o' or s[1] == 'O')) {
        const v = std.fmt.parseInt(u64, s[2..], 8) catch return 0;
        return @floatFromInt(v);
    }
    return std.fmt.parseFloat(f64, s) catch 0;
}

pub const Expr = union(enum) {
    undef,
    nullv,
    boolv: bool,
    num: f64,
    str: []const u8,
    regex: struct { pattern: []const u8, flags: []const u8 },
    ident: []const u8,
    thisv,
    super_tok,
    array: []const ArrItem,
    object: []const ObjEntry,
    func: FuncLit,
    class: ClassLit,
    member: struct { obj: *Expr, name: []const u8, optional: bool = false },
    index: struct { obj: *Expr, key: *Expr, optional: bool = false },
    call: struct { callee: *Expr, args: []const ArgItem, optional: bool = false },
    super_call: []const ArgItem,
    new_: struct { callee: *Expr, args: []const ArgItem },
    unary: struct { op: []const u8, operand: *Expr },
    update: struct { op: []const u8, target: *Expr, prefix: bool },
    binary: struct { op: []const u8, l: *Expr, r: *Expr },
    assign: struct { op: []const u8, target: *Expr, value: *Expr },
    cond: struct { c: *Expr, t: *Expr, f: *Expr },
    template: struct { parts: []const []const u8, exprs: []const *Expr },
    tagged: struct { tag: *Expr, parts: []const []const u8, exprs: []const *Expr },
    seq: []const *Expr,
    await_: *Expr,
    yield_: ?*Expr,
    yield_star: *Expr,
};
pub const ArrItem = struct { expr: ?*Expr = null, spread: bool = false, hole: bool = false };
pub const ObjEntry = struct {
    pub const Kind = enum { init, method, get, set };
    key: ?[]const u8 = null,
    key_expr: ?*Expr = null,
    value: ?*Expr = null,
    default: ?*Expr = null,
    kind: Kind = .init,
    spread: bool = false,
    params: []Param = &.{},
    body: []const *Stmt = &.{},
    shorthand: bool = false,
};
pub const ArgItem = struct { expr: *Expr, spread: bool = false };
pub const FuncLit = struct {
    params: []Param = &.{},
    body: []const *Stmt = &.{},
    body_expr: ?*Expr = null,
    name: []const u8 = "",
    arrow: bool = false,
    async_flag: bool = false,
    generator: bool = false,
};
pub const ClassMethod = struct {
    name: []const u8,
    func: FuncLit,
    kind: Kind = .method,
    is_static: bool = false,
    key_expr: ?*Expr = null,
    pub const Kind = enum { method, get, set, construct };
};
pub const ClassLit = struct {
    name: []const u8 = "",
    extends: ?*Expr = null,
    methods: []const ClassMethod = &.{},
    fields: []const ClassField = &.{},
};
pub const SwitchCase = struct { test_expr: ?*Expr, body: []const *Stmt };
pub const VarDeclItem = struct { pattern: ?*Expr, name: []const u8, init: ?*Expr };
pub const Stmt = union(enum) {
    empty,
    block: []const *Stmt,
    var_decl: struct { kind: []const u8, items: []const VarDeclItem },
    func_decl: FuncLit,
    class_decl: ClassLit,
    expr: *Expr,
    if_: struct { cond: *Expr, then_: *Stmt, else_: ?*Stmt },
    while_: struct { cond: *Expr, body: *Stmt },
    do_while: struct { cond: *Expr, body: *Stmt },
    for_: struct { init: ?*Stmt, cond: ?*Expr, update: ?*Expr, body: *Stmt },
    for_inof: struct { decl: bool, target: *Expr, over: *Expr, body: *Stmt, is_of: bool, is_await: bool = false },
    return_: ?*Expr,
    break_: []const u8,
    continue_: []const u8,
    throw_: *Expr,
    try_: struct { body: *Stmt, catch_param: ?*Expr, catch_body: ?*Stmt, finally_body: ?*Stmt },
    switch_: struct { disc: *Expr, cases: []const SwitchCase },
    labeled: struct { label: []const u8, body: *Stmt },
};
pub const Program = struct { stmts: []const *Stmt };

const Parser = struct {
    alloc: std.mem.Allocator,
    toks: []Token,
    pos: usize = 0,
    fn cur(self: *Parser) Token {
        return self.toks[self.pos];
    }
    fn peekAt(self: *Parser, n: usize) Token {
        const idx = @min(self.toks.len - 1, self.pos + n);
        return self.toks[idx];
    }
    fn at(self: *Parser, text: []const u8) bool {
        const t = self.cur();
        return (t.kind == .punct or t.kind == .ident) and std.mem.eql(u8, t.text, text);
    }
    fn atKind(self: *Parser, k: TokenKind) bool {
        return self.cur().kind == k;
    }
    fn eat(self: *Parser, text: []const u8) bool {
        if (self.at(text)) {
            self.pos += 1;
            return true;
        }
        return false;
    }
    fn expect(self: *Parser, text: []const u8) Error!void {
        if (!self.eat(text)) return error.Syntax;
    }
    fn newExpr(self: *Parser, e: Expr) Error!*Expr {
        const p = try self.alloc.create(Expr);
        p.* = e;
        return p;
    }
    fn newStmt(self: *Parser, s: Stmt) Error!*Stmt {
        const p = try self.alloc.create(Stmt);
        p.* = s;
        return p;
    }
    fn parseProgram(self: *Parser) Error!Program {
        var list: std.ArrayList(*Stmt) = .empty;
        defer list.deinit(self.alloc);
        while (!self.atKind(.eof)) {
            const s = try self.parseStatement();
            try list.append(self.alloc, s);
        }
        return .{ .stmts = try list.toOwnedSlice(self.alloc) };
    }
    fn eatSemi(self: *Parser) void {
        if (self.at(";")) {
            self.pos += 1;
            return;
        }
    }
    fn parseBlock(self: *Parser) Error![]const *Stmt {
        try self.expect("{");
        var list: std.ArrayList(*Stmt) = .empty;
        defer list.deinit(self.alloc);
        while (!self.at("}") and !self.atKind(.eof)) {
            try list.append(self.alloc, try self.parseStatement());
        }
        try self.expect("}");
        return list.toOwnedSlice(self.alloc);
    }
    fn parseParams(self: *Parser) Error![]Param {
        try self.expect("(");
        var list: std.ArrayList(Param) = .empty;
        defer list.deinit(self.alloc);
        if (self.eat(")")) return list.toOwnedSlice(self.alloc);
        while (true) {
            if (self.eat("...")) {
                if (self.at("{") or self.at("[")) {
                    const pat = try self.parsePattern();
                    try list.append(self.alloc, .{ .pattern = pat, .rest = true });
                } else {
                    if (!self.atKind(.ident)) return error.Syntax;
                    try list.append(self.alloc, .{ .name = self.cur().text, .rest = true });
                    self.pos += 1;
                }
                break;
            }
            if (self.at("{") or self.at("[")) {
                const pat = try self.parsePattern();
                var def: ?*Expr = null;
                if (self.eat("=")) def = try self.parseAssign();
                try list.append(self.alloc, .{ .pattern = pat, .default = def });
            } else {
                if (!self.atKind(.ident)) return error.Syntax;
                const name = self.cur().text;
                self.pos += 1;
                var def: ?*Expr = null;
                if (self.eat("=")) def = try self.parseAssign();
                try list.append(self.alloc, .{ .name = name, .default = def });
            }
            if (self.eat(",")) continue;
            break;
        }
        try self.expect(")");
        return list.toOwnedSlice(self.alloc);
    }
    fn parsePattern(self: *Parser) Error!*Expr {
        if (self.at("{")) return self.parseObjectLiteral(true);
        if (self.at("[")) return self.parseArrayLiteral(true);
        return error.Syntax;
    }
    fn parseVarDecls(self: *Parser, kind: []const u8) Error![]const VarDeclItem {
        var list: std.ArrayList(VarDeclItem) = .empty;
        defer list.deinit(self.alloc);
        while (true) {
            var item: VarDeclItem = .{ .pattern = null, .name = "", .init = null };
            if (self.at("{") or self.at("[")) {
                item.pattern = try self.parsePattern();
            } else {
                if (!self.atKind(.ident)) return error.Syntax;
                item.name = self.cur().text;
                self.pos += 1;
            }
            if (self.eat("=")) item.init = try self.parseAssign();
            try list.append(self.alloc, item);
            _ = kind;
            if (self.eat(",")) continue;
            break;
        }
        return list.toOwnedSlice(self.alloc);
    }
    fn parseFunctionRest(self: *Parser, name: []const u8, arrow_allowed: bool) Error!FuncLit {
        _ = arrow_allowed;
        const params = try self.parseParams();
        if (self.eat("=>")) {
            if (self.at("{")) {
                const body = try self.parseBlock();
                return .{ .params = params, .body = body, .name = name, .arrow = true };
            }
            const ex = try self.parseAssign();
            return .{ .params = params, .body_expr = ex, .name = name, .arrow = true };
        }
        const body = try self.parseBlock();
        return .{ .params = params, .body = body, .name = name };
    }
    fn looksLikeArrow(self: *Parser, start: usize) bool {
        var depth: usize = 0;
        var i = start;
        if (self.toks[i].kind == .ident) {
            i += 1;
            return i < self.toks.len and self.toks[i].kind == .punct and std.mem.eql(u8, self.toks[i].text, "=>");
        }
        if (self.toks[i].kind != .punct or !std.mem.eql(u8, self.toks[i].text, "(")) return false;
        while (i < self.toks.len) {
            const t = self.toks[i];
            if (t.kind == .eof) return false;
            if (t.kind == .punct and std.mem.eql(u8, t.text, "(")) depth += 1;
            if (t.kind == .punct and std.mem.eql(u8, t.text, ")")) {
                depth -= 1;
                if (depth == 0) {
                    i += 1;
                    break;
                }
            }
            i += 1;
        }
        return i < self.toks.len and self.toks[i].kind == .punct and std.mem.eql(u8, self.toks[i].text, "=>");
    }
    fn parseStatement(self: *Parser) Error!*Stmt {
        if (self.eat(";")) return self.newStmt(.empty);
        if (self.at("{")) {
            const body = try self.parseBlock();
            return self.newStmt(.{ .block = body });
        }
        if (self.at("var") or self.at("let") or self.at("const")) {
            const kind = self.cur().text;
            self.pos += 1;
            const items = try self.parseVarDecls(kind);
            self.eatSemi();
            return self.newStmt(.{ .var_decl = .{ .kind = kind, .items = items } });
        }
        if (self.at("function") or
            (self.at("async") and self.peekAt(1).kind == .ident and std.mem.eql(u8, self.peekAt(1).text, "function")))
        {
            var is_async = false;
            if (self.eat("async")) is_async = true;
            try self.expect("function");
            const is_gen_decl = self.eat("*");
            var name: []const u8 = "";
            if (self.atKind(.ident)) {
                name = self.cur().text;
                self.pos += 1;
            }
            var fl = try self.parseFunctionRest(name, false);
            fl.async_flag = is_async;
            fl.generator = is_gen_decl;
            self.eatSemi();
            return self.newStmt(.{ .func_decl = fl });
        }
        if (self.at("class")) {
            const cl = try self.parseClass();
            self.eatSemi();
            return self.newStmt(.{ .class_decl = cl });
        }
        if (self.at("if")) {
            self.pos += 1;
            try self.expect("(");
            const cond = try self.parseExpression();
            try self.expect(")");
            const then_ = try self.parseStatement();
            var els: ?*Stmt = null;
            if (self.eat("else")) els = try self.parseStatement();
            return self.newStmt(.{ .if_ = .{ .cond = cond, .then_ = then_, .else_ = els } });
        }
        if (self.at("while")) {
            self.pos += 1;
            try self.expect("(");
            const cond = try self.parseExpression();
            try self.expect(")");
            const body = try self.parseStatement();
            return self.newStmt(.{ .while_ = .{ .cond = cond, .body = body } });
        }
        if (self.at("do")) {
            self.pos += 1;
            const body = try self.parseStatement();
            try self.expect("while");
            try self.expect("(");
            const cond = try self.parseExpression();
            try self.expect(")");
            self.eatSemi();
            return self.newStmt(.{ .do_while = .{ .cond = cond, .body = body } });
        }
        if (self.at("for")) {
            self.pos += 1;
            const is_await_for = self.eat("await");
            try self.expect("(");
            var init_stmt: ?*Stmt = null;
            var decl_kind: []const u8 = "var";
            if (self.at(";")) {
                self.pos += 1;
            } else if (self.at("var") or self.at("let") or self.at("const")) {
                decl_kind = self.cur().text;
                self.pos += 1;
                const items = try self.parseVarDecls(decl_kind);
                if (self.at("in") or self.at("of")) {
                    const is_of = self.at("of");
                    self.pos += 1;
                    const over = try self.parseAssign();
                    try self.expect(")");
                    const body = try self.parseStatement();
                    const target = try patternOfItems(self, items);
                    return self.newStmt(.{ .for_inof = .{ .decl = true, .target = target, .over = over, .body = body, .is_of = is_of, .is_await = is_await_for } });
                }
                try self.expect(";");
                init_stmt = try self.newStmt(.{ .var_decl = .{ .kind = decl_kind, .items = items } });
            } else {
                const e0 = try self.parseExpression();
                if (self.at("in") or self.at("of")) {
                    const is_of = self.at("of");
                    self.pos += 1;
                    const over = try self.parseAssign();
                    try self.expect(")");
                    const body = try self.parseStatement();
                    return self.newStmt(.{ .for_inof = .{ .decl = false, .target = e0, .over = over, .body = body, .is_of = is_of, .is_await = is_await_for } });
                }
                try self.expect(";");
                init_stmt = try self.newStmt(.{ .expr = e0 });
            }
            var cond: ?*Expr = null;
            if (!self.at(";")) cond = try self.parseExpression();
            try self.expect(";");
            var upd: ?*Expr = null;
            if (!self.at(")")) upd = try self.parseExpression();
            try self.expect(")");
            const body = try self.parseStatement();
            return self.newStmt(.{ .for_ = .{ .init = init_stmt, .cond = cond, .update = upd, .body = body } });
        }
        if (self.at("return")) {
            self.pos += 1;
            if (self.at(";") or self.at("}") or self.atKind(.eof) or self.cur().newline_before) {
                self.eatSemi();
                return self.newStmt(.{ .return_ = null });
            }
            const v = try self.parseExpression();
            self.eatSemi();
            return self.newStmt(.{ .return_ = v });
        }
        if (self.at("break") or self.at("continue")) {
            const is_break = self.at("break");
            self.pos += 1;
            var label: []const u8 = "";
            if (self.atKind(.ident) and !self.cur().newline_before and !self.at(";")) {
                label = self.cur().text;
                self.pos += 1;
            }
            self.eatSemi();
            if (is_break) return self.newStmt(.{ .break_ = label });
            return self.newStmt(.{ .continue_ = label });
        }
        if (self.at("throw")) {
            self.pos += 1;
            const v = try self.parseAssign();
            self.eatSemi();
            return self.newStmt(.{ .throw_ = v });
        }
        if (self.at("try")) {
            self.pos += 1;
            if (!self.at("{")) return error.Syntax;
            const blk = try self.parseBlock();
            const body = try self.newStmt(.{ .block = blk });
            var catch_param: ?*Expr = null;
            var catch_body: ?*Stmt = null;
            var fin: ?*Stmt = null;
            if (self.eat("catch")) {
                if (self.eat("(")) {
                    if (self.at("{") or self.at("[")) catch_param = try self.parsePattern() else {
                        if (!self.atKind(.ident)) return error.Syntax;
                        catch_param = try self.newExpr(.{ .ident = self.cur().text });
                        self.pos += 1;
                    }
                    try self.expect(")");
                }
                if (!self.at("{")) return error.Syntax;
                catch_body = try self.newStmt(.{ .block = try self.parseBlock() });
            }
            if (self.eat("finally")) {
                if (!self.at("{")) return error.Syntax;
                fin = try self.newStmt(.{ .block = try self.parseBlock() });
            }
            return self.newStmt(.{ .try_ = .{ .body = body, .catch_param = catch_param, .catch_body = catch_body, .finally_body = fin } });
        }
        if (self.at("switch")) {
            self.pos += 1;
            try self.expect("(");
            const disc = try self.parseExpression();
            try self.expect(")");
            try self.expect("{");
            var cases: std.ArrayList(SwitchCase) = .empty;
            defer cases.deinit(self.alloc);
            while (!self.at("}") and !self.atKind(.eof)) {
                var test_expr: ?*Expr = null;
                if (self.eat("case")) test_expr = try self.parseExpression() else if (self.eat("default")) {} else return error.Syntax;
                try self.expect(":");
                var body: std.ArrayList(*Stmt) = .empty;
                defer body.deinit(self.alloc);
                while (!self.at("case") and !self.at("default") and !self.at("}") and !self.atKind(.eof)) {
                    try body.append(self.alloc, try self.parseStatement());
                }
                try cases.append(self.alloc, .{ .test_expr = test_expr, .body = try body.toOwnedSlice(self.alloc) });
            }
            try self.expect("}");
            return self.newStmt(.{ .switch_ = .{ .disc = disc, .cases = try cases.toOwnedSlice(self.alloc) } });
        }
        if (self.atKind(.ident) and self.peekAt(1).kind == .punct and std.mem.eql(u8, self.peekAt(1).text, ":") and
            !std.mem.eql(u8, self.cur().text, "case") and !std.mem.eql(u8, self.cur().text, "default"))
        {
            const label = self.cur().text;
            self.pos += 2;
            const body = try self.parseStatement();
            return self.newStmt(.{ .labeled = .{ .label = label, .body = body } });
        }
        const e = try self.parseExpression();
        self.eatSemi();
        return self.newStmt(.{ .expr = e });
    }
    fn patternOfItems(self: *Parser, items: []const VarDeclItem) Error!*Expr {
        if (items.len != 1) return error.Syntax;
        const it = items[0];
        if (it.pattern) |p| return p;
        return self.newExpr(.{ .ident = it.name });
    }
    fn parseClass(self: *Parser) Error!ClassLit {
        try self.expect("class");
        var name: []const u8 = "";
        if (self.atKind(.ident) and !self.at("extends")) {
            name = self.cur().text;
            self.pos += 1;
        }
        var extends: ?*Expr = null;
        if (self.eat("extends")) extends = try self.parseAssign();
        try self.expect("{");
        var methods: std.ArrayList(ClassMethod) = .empty;
        defer methods.deinit(self.alloc);
        var fields: std.ArrayList(ClassField) = .empty;
        defer fields.deinit(self.alloc);
        while (!self.at("}") and !self.atKind(.eof)) {
            if (self.eat(";")) continue;
            var is_static = false;
            var is_async = false;
            var is_gen = false;
            if (self.at("static")) {
                const nxt = self.peekAt(1);
                if (nxt.kind == .eof or (nxt.kind == .punct and (std.mem.eql(u8, nxt.text, "(") or std.mem.eql(u8, nxt.text, "=") or std.mem.eql(u8, nxt.text, ";")))) {
                } else if (std.mem.eql(u8, nxt.text, "{")) {
                    self.pos += 1;
                    _ = try self.parseBlock();
                    continue;
                } else {
                    is_static = true;
                    self.pos += 1;
                }
            }
            if (self.at("async")) {
                const nxt = self.peekAt(1);
                if (!std.mem.eql(u8, nxt.text, "(") and !std.mem.eql(u8, nxt.text, "=") and !std.mem.eql(u8, nxt.text, ";") and !std.mem.eql(u8, nxt.text, ",") and !std.mem.eql(u8, nxt.text, "}")) {
                    is_async = true;
                    self.pos += 1;
                }
            }
            if (self.eat("*")) is_gen = true;
            var kind: ClassMethod.Kind = .method;
            if ((self.at("get") or self.at("set")) and (self.peekAt(1).kind == .ident or std.mem.eql(u8, self.peekAt(1).text, "[") or std.mem.eql(u8, self.peekAt(1).text, "#"))) {
                kind = if (self.at("get")) .get else .set;
                self.pos += 1;
            }
            var key_expr: ?*Expr = null;
            var mname: []const u8 = "";
            if (self.eat("#")) {}
            if (std.mem.eql(u8, self.cur().text, "[")) {
                self.pos += 1;
                key_expr = try self.parseExpression();
                try self.expect("]");
            } else if (!self.atKind(.ident) and !self.atKind(.str) and !self.atKind(.num)) {
                return error.Syntax;
            } else {
                mname = self.cur().text;
                self.pos += 1;
            }
            if (self.at("=")) {
                self.pos += 1;
                const init = try self.parseAssign();
                try fields.append(self.alloc, .{ .name = mname, .init = init, .is_static = is_static, .key_expr = key_expr });
                self.eatSemi();
                continue;
            }
            if (self.at(";")) {
                self.pos += 1;
                try fields.append(self.alloc, .{ .name = mname, .init = null, .is_static = is_static, .key_expr = key_expr });
                continue;
            }
            if (!self.at("(") and !self.cur().newline_before) {
                try fields.append(self.alloc, .{ .name = mname, .init = null, .is_static = is_static, .key_expr = key_expr });
                continue;
            }
            const params = try self.parseParams();
            const body = try self.parseBlock();
            const mkind: ClassMethod.Kind = if (std.mem.eql(u8, mname, "constructor") and kind == .method) .construct else kind;
            try methods.append(self.alloc, .{
                .name = mname,
                .key_expr = key_expr,
                .func = .{ .params = params, .body = body, .name = mname, .async_flag = is_async, .generator = is_gen },
                .kind = mkind,
                .is_static = is_static,
            });
        }
        try self.expect("}");
        return .{ .name = name, .extends = extends, .methods = try methods.toOwnedSlice(self.alloc), .fields = try fields.toOwnedSlice(self.alloc) };
    }
    fn parseExpression(self: *Parser) Error!*Expr {
        var first = try self.parseAssign();
        if (!self.at(",")) return first;
        var list: std.ArrayList(*Expr) = .empty;
        defer list.deinit(self.alloc);
        try list.append(self.alloc, first);
        while (self.eat(",")) try list.append(self.alloc, try self.parseAssign());
        first = try self.newExpr(.{ .seq = try list.toOwnedSlice(self.alloc) });
        return first;
    }
    fn isAssignOp(t: Token) bool {
        if (t.kind != .punct) return false;
        const ops = [_][]const u8{ "=", "+=", "-=", "*=", "/=", "%=", "**=", "<<=", ">>=", ">>>=", "&=", "|=", "^=", "&&=", "||=", "??=" };
        for (ops) |o| if (std.mem.eql(u8, t.text, o)) return true;
        return false;
    }
    fn parseAssign(self: *Parser) Error!*Expr {
        if (self.at("yield")) {
            self.pos += 1;
            if (self.eat("*")) {
                const operand = try self.parseAssign();
                return self.newExpr(.{ .yield_star = operand });
            }
            var v: ?*Expr = null;
            if (!self.at(";") and !self.at(",") and !self.at(")") and !self.at("]") and !self.at("}") and !self.atKind(.eof)) {
                v = try self.parseAssign();
            }
            return self.newExpr(.{ .yield_ = v });
        }
        if (self.at("async") and (self.peekAt(1).kind == .ident or std.mem.eql(u8, self.peekAt(1).text, "("))) {
            const save = self.pos;
            self.pos += 1;
            if (self.looksLikeArrow(self.pos)) {
                const fl = try self.parseArrowRest(true);
                return self.newExpr(.{ .func = fl });
            }
            self.pos = save;
        }
        if (self.looksLikeArrow(self.pos)) {
            const fl = try self.parseArrowRest(false);
            return self.newExpr(.{ .func = fl });
        }
        const lhs = try self.parseConditional();
        if (isAssignOp(self.cur())) {
            const op = self.cur().text;
            self.pos += 1;
            const rhs = try self.parseAssign();
            return self.newExpr(.{ .assign = .{ .op = op, .target = lhs, .value = rhs } });
        }
        return lhs;
    }
    fn parseArrowRest(self: *Parser, is_async: bool) Error!FuncLit {
        if (self.atKind(.ident) and self.peekAt(1).kind == .punct and std.mem.eql(u8, self.peekAt(1).text, "=>")) {
            const pname = self.cur().text;
            self.pos += 1;
            try self.expect("=>");
            const params = try self.alloc.alloc(Param, 1);
            params[0] = .{ .name = pname };
            if (self.at("{")) {
                return .{ .params = params, .body = try self.parseBlock(), .arrow = true, .async_flag = is_async };
            }
            return .{ .params = params, .body_expr = try self.parseAssign(), .arrow = true, .async_flag = is_async };
        }
        const params = try self.parseParams();
        try self.expect("=>");
        if (self.at("{")) {
            return .{ .params = params, .body = try self.parseBlock(), .arrow = true, .async_flag = is_async };
        }
        return .{ .params = params, .body_expr = try self.parseAssign(), .arrow = true, .async_flag = is_async };
    }
    fn parseConditional(self: *Parser) Error!*Expr {
        const c = try self.parseBinary(0);
        if (self.eat("?")) {
            if (self.eat("?")) return error.Syntax;
            const t = try self.parseAssign();
            try self.expect(":");
            const f = try self.parseAssign();
            return self.newExpr(.{ .cond = .{ .c = c, .t = t, .f = f } });
        }
        _ = self.eat("?.");
        return c;
    }
    fn binPrec(op: []const u8) i32 {
        const table = std.StaticStringMap(i32).initComptime(.{
            .{ "??", 3 }, .{ "||", 4 }, .{ "&&", 5 }, .{ "|", 6 }, .{ "^", 7 },
            .{ "&", 8 }, .{ "==", 9 }, .{ "!=", 9 }, .{ "===", 9 }, .{ "!==", 9 },
            .{ "<", 10 }, .{ ">", 10 }, .{ "<=", 10 }, .{ ">=", 10 }, .{ "in", 10 }, .{ "instanceof", 10 },
            .{ "<<", 11 }, .{ ">>", 11 }, .{ ">>>", 11 },
            .{ "+", 12 }, .{ "-", 12 },
            .{ "*", 13 }, .{ "/", 13 }, .{ "%", 13 },
            .{ "**", 14 },
        });
        return table.get(op) orelse -1;
    }
    fn parseBinary(self: *Parser, min_prec: i32) Error!*Expr {
        var lhs = try self.parseUnary();
        while (true) {
            const t = self.cur();
            var op: []const u8 = "";
            if (t.kind == .punct) op = t.text else if (t.kind == .ident) op = t.text else break;
            const prec = binPrec(op);
            if (prec < 0 or prec <= min_prec) {
                if (std.mem.eql(u8, op, "**") and prec == min_prec) {} else if (prec <= min_prec) break;
            }
            if (prec <= min_prec and !std.mem.eql(u8, op, "**")) break;
            self.pos += 1;
            const rhs = if (std.mem.eql(u8, op, "**")) try self.parseBinary(prec - 1) else try self.parseBinary(prec);
            lhs = try self.newExpr(.{ .binary = .{ .op = op, .l = lhs, .r = rhs } });
        }
        return lhs;
    }
    fn parseUnary(self: *Parser) Error!*Expr {
        if (self.at("await")) {
            self.pos += 1;
            const operand = try self.parseUnary();
            return self.newExpr(.{ .await_ = operand });
        }
        if (self.at("++") or self.at("--")) {
            const op = self.cur().text;
            self.pos += 1;
            const target = try self.parseUnary();
            return self.newExpr(.{ .update = .{ .op = op, .target = target, .prefix = true } });
        }
        if (self.at("+") or self.at("-") or self.at("!") or self.at("~") or self.at("typeof") or
            self.at("void") or self.at("delete"))
        {
            const op = self.cur().text;
            self.pos += 1;
            const operand = try self.parseUnary();
            return self.newExpr(.{ .unary = .{ .op = op, .operand = operand } });
        }
        if (self.at("new")) {
            self.pos += 1;
            if (self.at(".") and self.peekAt(1).kind == .ident and std.mem.eql(u8, self.peekAt(1).text, "target")) {
                self.pos += 2;
                return self.newExpr(.undef);
            }
            const callee = try self.parseCallMemberNoCall();
            var args: []const ArgItem = &.{};
            if (self.at("(")) args = try self.parseArgs();
            const ne = try self.newExpr(.{ .new_ = .{ .callee = callee, .args = args } });
            return self.parseChain(ne);
        }
        return self.parsePostfix();
    }
    fn parsePostfix(self: *Parser) Error!*Expr {
        var e = try self.parseCallMember();
        if ((self.at("++") or self.at("--")) and !self.cur().newline_before) {
            const op = self.cur().text;
            self.pos += 1;
            e = try self.newExpr(.{ .update = .{ .op = op, .target = e, .prefix = false } });
        }
        return e;
    }
    fn parseArgs(self: *Parser) Error![]const ArgItem {
        try self.expect("(");
        var list: std.ArrayList(ArgItem) = .empty;
        defer list.deinit(self.alloc);
        if (self.eat(")")) return list.toOwnedSlice(self.alloc);
        while (true) {
            const spread = self.eat("...");
            const ex = try self.parseAssign();
            try list.append(self.alloc, .{ .expr = ex, .spread = spread });
            if (self.eat(",")) {
                if (self.at(")")) break;
                continue;
            }
            break;
        }
        try self.expect(")");
        return list.toOwnedSlice(self.alloc);
    }
    fn parseCallMemberNoCall(self: *Parser) Error!*Expr {
        var e = try self.parsePrimary();
        while (true) {
            if (self.eat(".")) {
                if (!self.atKind(.ident) and !self.atKind(.str)) return error.Syntax;
                const name = self.cur().text;
                self.pos += 1;
                e = try self.newExpr(.{ .member = .{ .obj = e, .name = name } });
                continue;
            }
            if (self.eat("[")) {
                const key = try self.parseExpression();
                try self.expect("]");
                e = try self.newExpr(.{ .index = .{ .obj = e, .key = key } });
                continue;
            }
            if (self.atKind(.template_no_sub) or self.atKind(.template_head)) {
                const t = try self.parseTemplate(e);
                e = t;
                continue;
            }
            break;
        }
        return e;
    }
    fn parseCallMember(self: *Parser) Error!*Expr {
        const first = try self.parsePrimary();
        return self.parseChain(first);
    }
    fn parseChain(self: *Parser, e_in: *Expr) Error!*Expr {
        var e = e_in;
        while (true) {
            if (self.eat(".")) {
                if (!self.atKind(.ident) and !self.atKind(.str)) return error.Syntax;
                const name = self.cur().text;
                self.pos += 1;
                e = try self.newExpr(.{ .member = .{ .obj = e, .name = name } });
                continue;
            }
            if (self.eat("?.")) {
                if (self.eat("(")) {
                    const args = try self.parseArgsRestAfterOpen();
                    e = try self.newExpr(.{ .call = .{ .callee = e, .args = args, .optional = true } });
                    continue;
                }
                if (self.eat("[")) {
                    const key = try self.parseExpression();
                    try self.expect("]");
                    e = try self.newExpr(.{ .index = .{ .obj = e, .key = key, .optional = true } });
                    continue;
                }
                if (!self.atKind(.ident)) return error.Syntax;
                const name = self.cur().text;
                self.pos += 1;
                e = try self.newExpr(.{ .member = .{ .obj = e, .name = name, .optional = true } });
                continue;
            }
            if (self.eat("[")) {
                const key = try self.parseExpression();
                try self.expect("]");
                e = try self.newExpr(.{ .index = .{ .obj = e, .key = key } });
                continue;
            }
            if (self.at("(")) {
                const args = try self.parseArgs();
                e = try self.newExpr(.{ .call = .{ .callee = e, .args = args } });
                continue;
            }
            if (self.atKind(.template_no_sub) or self.atKind(.template_head)) {
                e = try self.parseTemplate(e);
                continue;
            }
            break;
        }
        return e;
    }
    fn parseArgsRestAfterOpen(self: *Parser) Error![]const ArgItem {
        var list: std.ArrayList(ArgItem) = .empty;
        defer list.deinit(self.alloc);
        if (self.eat(")")) return list.toOwnedSlice(self.alloc);
        while (true) {
            const spread = self.eat("...");
            const ex = try self.parseAssign();
            try list.append(self.alloc, .{ .expr = ex, .spread = spread });
            if (self.eat(",")) continue;
            break;
        }
        try self.expect(")");
        return list.toOwnedSlice(self.alloc);
    }
    fn parseTemplate(self: *Parser, tag: ?*Expr) Error!*Expr {
        var parts: std.ArrayList([]const u8) = .empty;
        defer parts.deinit(self.alloc);
        var exprs: std.ArrayList(*Expr) = .empty;
        defer exprs.deinit(self.alloc);
        const t = self.cur();
        self.pos += 1;
        try parts.append(self.alloc, t.text);
        if (t.kind == .template_no_sub) {
            if (tag) |tg| return self.newExpr(.{ .tagged = .{ .tag = tg, .parts = try parts.toOwnedSlice(self.alloc), .exprs = &.{ } } });
            return self.newExpr(.{ .template = .{ .parts = try parts.toOwnedSlice(self.alloc), .exprs = &.{} } });
        }
        while (true) {
            const ex = try self.parseExpression();
            try exprs.append(self.alloc, ex);
            const nt = self.cur();
            if (nt.kind == .template_mid) {
                self.pos += 1;
                try parts.append(self.alloc, nt.text);
                continue;
            }
            if (nt.kind == .template_tail) {
                self.pos += 1;
                try parts.append(self.alloc, nt.text);
                break;
            }
            if (nt.kind == .template_no_sub) {
                self.pos += 1;
                try parts.append(self.alloc, nt.text);
                break;
            }
            return error.Syntax;
        }
        if (tag) |tg| return self.newExpr(.{ .tagged = .{ .tag = tg, .parts = try parts.toOwnedSlice(self.alloc), .exprs = try exprs.toOwnedSlice(self.alloc) } });
        return self.newExpr(.{ .template = .{ .parts = try parts.toOwnedSlice(self.alloc), .exprs = try exprs.toOwnedSlice(self.alloc) } });
    }
    fn parseObjectLiteral(self: *Parser, is_pattern: bool) Error!*Expr {
        try self.expect("{");
        var entries: std.ArrayList(ObjEntry) = .empty;
        defer entries.deinit(self.alloc);
        if (self.eat("}")) return self.newExpr(.{ .object = try entries.toOwnedSlice(self.alloc) });
        while (true) {
            if (self.eat("...")) {
                const v = try self.parseAssign();
                try entries.append(self.alloc, .{ .value = v, .spread = true });
            } else {
                var kind: ObjEntry.Kind = .init;
                if (self.at("get") and (self.peekAt(1).kind == .ident or self.peekAt(1).kind == .str or self.peekAt(1).kind == .num or
                    (self.peekAt(1).kind == .punct and std.mem.eql(u8, self.peekAt(1).text, "["))))
                {
                    kind = .get;
                    self.pos += 1;
                } else if (self.at("set") and (self.peekAt(1).kind == .ident or self.peekAt(1).kind == .str or self.peekAt(1).kind == .num or
                    (self.peekAt(1).kind == .punct and std.mem.eql(u8, self.peekAt(1).text, "["))))
                {
                    kind = .set;
                    self.pos += 1;
                }
                var entry: ObjEntry = .{ .kind = kind };
                if (self.eat("[")) {
                    entry.key_expr = try self.parseAssign();
                    try self.expect("]");
                } else if (self.atKind(.ident) or self.atKind(.str) or self.atKind(.num)) {
                    entry.key = self.cur().text;
                    if (self.cur().kind == .num) {
                        entry.key = try std.fmt.allocPrint(self.alloc, "{d}", .{self.cur().num});
                    }
                    self.pos += 1;
                } else if (self.at("*")) {
                    self.pos += 1;
                    if (!self.atKind(.ident)) return error.Syntax;
                    entry.key = self.cur().text;
                    self.pos += 1;
                    kind = .method;
                    entry.kind = .method;
                } else return error.Syntax;
                if (self.at("(")) {
                    const params = try self.parseParams();
                    const body = try self.parseBlock();
                    entry.params = params;
                    entry.body = body;
                    entry.kind = .method;
                } else if (self.eat(":")) {
                    entry.value = try self.parseAssign();
                } else if (self.eat("=")) {
                    entry.shorthand = true;
                    entry.default = try self.parseAssign();
                } else {
                    entry.shorthand = true;
                }
                _ = is_pattern;
                try entries.append(self.alloc, entry);
            }
            if (self.eat(",")) {
                if (self.at("}")) break;
                continue;
            }
            break;
        }
        try self.expect("}");
        return self.newExpr(.{ .object = try entries.toOwnedSlice(self.alloc) });
    }
    fn parseArrayLiteral(self: *Parser, is_pattern: bool) Error!*Expr {
        try self.expect("[");
        var items: std.ArrayList(ArrItem) = .empty;
        defer items.deinit(self.alloc);
        if (self.eat("]")) return self.newExpr(.{ .array = try items.toOwnedSlice(self.alloc) });
        while (true) {
            if (self.eat(",")) {
                try items.append(self.alloc, .{ .hole = true });
                if (self.at("]")) break;
                continue;
            }
            const spread = self.eat("...");
            const ex = if (is_pattern and (self.at("{") or self.at("["))) try self.parsePattern() else try self.parseAssign();
            try items.append(self.alloc, .{ .expr = ex, .spread = spread });
            if (self.eat(",")) {
                if (self.at("]")) break;
                continue;
            }
            break;
        }
        try self.expect("]");
        return self.newExpr(.{ .array = try items.toOwnedSlice(self.alloc) });
    }
    fn parsePrimary(self: *Parser) Error!*Expr {
        const t = self.cur();
        switch (t.kind) {
            .num => {
                self.pos += 1;
                return self.newExpr(.{ .num = t.num });
            },
            .str => {
                self.pos += 1;
                return self.newExpr(.{ .str = t.text });
            },
            .regex => {
                self.pos += 1;
                return self.newExpr(.{ .regex = .{ .pattern = t.text, .flags = t.flags } });
            },
            .template_no_sub, .template_head => return self.parseTemplate(null),
            .ident => {
                if (std.mem.eql(u8, t.text, "undefined")) {
                    self.pos += 1;
                    return self.newExpr(.undef);
                }
                if (std.mem.eql(u8, t.text, "null")) {
                    self.pos += 1;
                    return self.newExpr(.nullv);
                }
                if (std.mem.eql(u8, t.text, "true")) {
                    self.pos += 1;
                    return self.newExpr(.{ .boolv = true });
                }
                if (std.mem.eql(u8, t.text, "false")) {
                    self.pos += 1;
                    return self.newExpr(.{ .boolv = false });
                }
                if (std.mem.eql(u8, t.text, "this")) {
                    self.pos += 1;
                    return self.newExpr(.thisv);
                }
                if (std.mem.eql(u8, t.text, "super")) {
                    self.pos += 1;
                    return self.newExpr(.super_tok);
                }
                if (std.mem.eql(u8, t.text, "function")) {
                    self.pos += 1;
                    const is_gen = self.eat("*");
                    var name: []const u8 = "";
                    if (self.atKind(.ident)) {
                        name = self.cur().text;
                        self.pos += 1;
                    }
                    var fl = try self.parseFunctionRest(name, false);
                    fl.arrow = false;
                    fl.generator = is_gen;
                    return self.newExpr(.{ .func = fl });
                }
                if (std.mem.eql(u8, t.text, "async") and self.peekAt(1).kind == .ident and
                    std.mem.eql(u8, self.peekAt(1).text, "function"))
                {
                    self.pos += 1;
                    try self.expect("function");
                    const is_gen = self.eat("*");
                    var name: []const u8 = "";
                    if (self.atKind(.ident)) {
                        name = self.cur().text;
                        self.pos += 1;
                    }
                    var fl = try self.parseFunctionRest(name, false);
                    fl.async_flag = true;
                    fl.generator = is_gen;
                    fl.arrow = false;
                    return self.newExpr(.{ .func = fl });
                }
                if (std.mem.eql(u8, t.text, "class")) {
                    const cl = try self.parseClass();
                    return self.newExpr(.{ .class = cl });
                }
                if (std.mem.eql(u8, t.text, "new")) return error.Syntax;
                self.pos += 1;
                return self.newExpr(.{ .ident = t.text });
            },
            .punct => {
                if (std.mem.eql(u8, t.text, "(")) {
                    self.pos += 1;
                    const e = try self.parseExpression();
                    try self.expect(")");
                    return e;
                }
                if (std.mem.eql(u8, t.text, "[")) return self.parseArrayLiteral(false);
                if (std.mem.eql(u8, t.text, "{")) return self.parseObjectLiteral(false);
                if (std.mem.eql(u8, t.text, "/")) return error.Syntax;
                return error.Syntax;
            },
            .eof => return error.Syntax,
            .template_mid, .template_tail => return error.Syntax,
        }
    }
};

fn patternOfExpr(e: *Expr) !bool {
    _ = e;
    return true;
}

const Control = struct { kind: enum { normal, break_, continue_, return_ } = .normal, value: Value = .undefined, label: []const u8 = "" };

fn newEnv(e: *Engine, parent: ?*Env, this: Value) Error!*Env {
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
fn envGet(e: *Engine, env: *Env, name: []const u8) Error!Value {
    var cur: ?*Env = env;
    while (cur) |c| {
        if (c.vars.get(name)) |v| return v;
        cur = c.parent;
    }
    if (e.global.props.get(name)) |v| return v;
    return e.refError(try std.fmt.allocPrint(e.alloc, "{s} is not defined", .{name}));
}
fn envResolvable(e: *Engine, env: *Env, name: []const u8) bool {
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
fn envSetVar(e: *Engine, env: *Env, name: []const u8, v: Value) Error!void {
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
fn envSetVarDecl(e: *Engine, env: *Env, kind: []const u8, name: []const u8, v: Value) Error!void {
    if (std.mem.eql(u8, kind, "var")) {
        var cur: ?*Env = env;
        while (cur) |c| {
            if (c.is_var_boundary) {
                try c.vars.put(name, v);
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
fn parseNumString(s_in: []const u8) f64 {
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
fn toInt32Num(n: f64) i32 {
    if (std.math.isNan(n) or std.math.isInf(n) or n == 0) return 0;
    const m = @mod(@floor(n), 4294967296.0);
    if (m >= 2147483648.0) return @intFromFloat(m - 4294967296.0);
    return @intFromFloat(m);
}
fn toUint32Num(n: f64) u32 {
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
fn sameValueZero(a: Value, b: Value) bool {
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
fn toPropertyKey(e: *Engine, v: Value) Error![]const u8 {
    if (v == .str) return v.str;
    if (v == .obj and v.obj.text.len > 0) return v.obj.text;
    return toStringE(e, v);
}
fn isArrayIndex(key: []const u8) ?usize {
    if (key.len == 0 or key.len > 10) return null;
    if (key.len > 1 and key[0] == '0') return null;
    for (key) |c| if (!std.ascii.isDigit(c)) return null;
    const v = std.fmt.parseInt(usize, key, 10) catch return null;
    if (v >= 4294967295) return null;
    return v;
}
fn defineAccessor(e: *Engine, obj: *Object, key: []const u8, getter: ?Value, setter: ?Value) Error!void {
    if (getter) |g| try obj.props.put(try std.fmt.allocPrint(e.alloc, "get:{s}", .{key}), g);
    if (setter) |s| try obj.props.put(try std.fmt.allocPrint(e.alloc, "set:{s}", .{key}), s);
}
fn findAccessor(e: *Engine, start: *Object, key: []const u8, is_get: bool) Error!?Value {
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
fn lookupThis(env: *Env) Value {
    return envLookupThis(env);
}
fn makeJsFunction(e: *Engine, fl: *const FuncLit, env: *Env) Error!Value {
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
fn hoistInto(e: *Engine, stmts: []const *Stmt, env: *Env) Error!void {
    for (stmts) |s| try hoistStmt(e, s, env);
}
fn hoistStmt(e: *Engine, s: *Stmt, env: *Env) Error!void {
    switch (s.*) {
        .var_decl => |vd| {
            if (std.mem.eql(u8, vd.kind, "var")) {
                for (vd.items) |it| {
                    if (it.pattern) |pat| try hoistPattern(pat, env, e);
                    if (it.name.len > 0 and !env.vars.contains(it.name)) try env.vars.put(it.name, .undefined);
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
const JsJitLabel = struct { patches: std.ArrayList(usize), pos: ?usize = null };
const JsLoop = struct { break_label: usize, continue_label: usize };
const JsGen = struct {
    alloc: std.mem.Allocator,
    code: std.ArrayList(u8) = .empty,
    labels: std.ArrayList(JsJitLabel) = .empty,
    loops: std.ArrayList(JsLoop) = .empty,
    names: []const []const u8 = &.{},
    cur_h: usize = 0,
    max_h: usize = 0,
    failed: bool = false,
    epilogue: usize = 0,

    fn e8(self: *JsGen, b: u8) Error!void {
        try self.code.append(self.alloc, b);
    }
    fn e32(self: *JsGen, v: i32) Error!void {
        var t: [4]u8 = undefined;
        std.mem.writeInt(i32, &t, v, .little);
        try self.code.appendSlice(self.alloc, &t);
    }
    fn e64(self: *JsGen, v: u64) Error!void {
        var t: [8]u8 = undefined;
        std.mem.writeInt(u64, &t, v, .little);
        try self.code.appendSlice(self.alloc, &t);
    }
    fn newLabel(self: *JsGen) Error!usize {
        try self.labels.append(self.alloc, .{ .patches = .empty });
        return self.labels.items.len - 1;
    }
    fn bind(self: *JsGen, id: usize) Error!void {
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
    fn jmpLabel(self: *JsGen, id: usize) Error!void {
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
    fn popTo(self: *JsGen, reg: u8) Error!void {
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
    fn genExpr(self: *JsGen, e: *Expr) Error!void {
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
    fn genStmt(self: *JsGen, s: *Stmt) Error!void {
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
    fn emitPrologue(self: *JsGen) Error!void {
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
    fn emitEpilogue(self: *JsGen) Error!void {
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
const JsPatchA = struct { pp: usize, cond: u8 };
const JsJitLabelA = struct { patches: std.ArrayList(JsPatchA) = .empty, pos: ?usize = null };
const JsGenA = struct {
    alloc: std.mem.Allocator,
    code: std.ArrayList(u8) = .empty,
    labels: std.ArrayList(JsJitLabelA) = .empty,
    loops: std.ArrayList(JsLoop) = .empty,
    names: []const []const u8 = &.{},
    cur_h: usize = 0,
    max_h: usize = 0,
    failed: bool = false,
    epilogue: usize = 0,

    fn e32(self: *JsGenA, w: u32) Error!void {
        var t: [4]u8 = undefined;
        std.mem.writeInt(u32, &t, w, .little);
        try self.code.appendSlice(self.alloc, &t);
    }
    fn newLabel(self: *JsGenA) Error!usize {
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
    fn bind(self: *JsGenA, id: usize) Error!void {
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
    fn jmpLabel(self: *JsGenA, id: usize) Error!void {
        const pp = self.code.items.len;
        try self.e32(0x14000000);
        try self.patchOrQueue(id, pp, 255);
    }
    fn jccLabel(self: *JsGenA, cc: u8, id: usize) Error!void {
        const pp = self.code.items.len;
        try self.e32(0x54000000 | @as(u32, cc));
        try self.patchOrQueue(id, pp, cc);
    }
    fn movImm64(self: *JsGenA, rd: u32, v: u64) Error!void {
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
    fn popTo(self: *JsGenA, reg: u32) Error!void {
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
    fn retTop(self: *JsGenA) Error!void {
        try self.popTo(23);
        try self.fmovD0X23();
        try self.jmpLabel(self.epilogue);
    }
    fn genExpr(self: *JsGenA, e: *Expr) Error!void {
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
    fn genStmt(self: *JsGenA, s: *Stmt) Error!void {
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
    fn emitPrologue(self: *JsGenA) Error!void {
        try self.e32(0xD1000000 | (40 << 10) | (31 << 5) | 31);
        try self.e32(0xF9000000 | (19 << 5) | 19);
        try self.e32(0xF9000000 | (1 << 10) | (31 << 5) | 20);
        try self.e32(0xF9000000 | (2 << 10) | (31 << 5) | 21);
        try self.e32(0xAA000000 | (0 << 16) | (31 << 5) | 19);
        try self.e32(0xF9400000 | (1 << 10) | (19 << 5) | 20);
        try self.e32(0xF9400000 | (19 << 5) | 21);
    }
    fn emitEpilogue(self: *JsGenA) Error!void {
        try self.e32(0xF9400000 | (2 << 10) | (31 << 5) | 21);
        try self.e32(0xF9400000 | (1 << 10) | (31 << 5) | 20);
        try self.e32(0xF9400000 | (19 << 5) | 19);
        try self.e32(0x91000000 | (40 << 10) | (31 << 5) | 31);
        try self.e32(0xD65F03C0);
    }
};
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
fn genYieldValue(e: *Engine, v: Value) Error!Value {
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
fn runClassCtor(e: *Engine, ctor: *Object, info: *ClassInfo, this_in: ?*Object, args: []const Value) Error!*Object {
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
fn makeClass(e: *Engine, lit: *const ClassLit, env: *Env) Error!Value {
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
fn makePromiseObject(e: *Engine) Error!*Object {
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
fn resolvePromise(e: *Engine, p: *Object, val: Value) void {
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
fn makeLaterFn(e: *Engine, target: *Object, is_resolve: bool) Error!Value {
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
fn rejectPromise(e: *Engine, p: *Object, val: Value) void {
    settlePromise(e, p, .rejected, val);
}
fn thenPromise(e: *Engine, p: *Object, on_ful: Value, on_rej: Value) Error!Value {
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

const Ref = union(enum) {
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
fn assignPattern(e: *Engine, pat: *Expr, value_in: Value, env: *Env, declare: bool) Error!void {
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
fn execStmts(e: *Engine, stmts: []const *Stmt, env: *Env, last: ?*Value) Error!Control {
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

fn makeReactionWrapper(e: *Engine, user: Value, derived: *Object) Error!Value {
    const o = try e.makeNative("__reaction", 1, reactionNative);
    try o.props.put("__user", user);
    try o.props.put("__derived", .{ .obj = derived });
    return .{ .obj = o };
}
fn reactionNative(e: *Engine, func: *Object, _: Value, args: []const Value) Error!Value {
    const user = func.props.get("__user") orelse return .undefined;
    const derived = func.props.get("__derived") orelse return .undefined;
    if (derived != .obj) return .undefined;
    const arg = if (args.len > 0) args[0] else Value.undefined;
    const r = callValue(e, user, .undefined, &.{arg}) catch |err| {
        if (err == error.Throw) {
            rejectPromise(e, derived.obj, e.throw_value);
            return .undefined;
        }
        return err;
    };
    resolvePromise(e, derived.obj, r);
    return .undefined;
}
pub fn makeRegexpValue(e: *Engine, pattern: []const u8, flags: []const u8) Error!Value {
    const o = try e.newObj(e.regexp_proto);
    o.kind_tag = "RegExp";
    o.text = pattern;
    try o.props.put("source", .{ .str = pattern });
    try o.props.put("flags", .{ .str = flags });
    try o.props.put("global", .{ .bool = std.mem.indexOfScalar(u8, flags, 'g') != null });
    try o.props.put("ignoreCase", .{ .bool = std.mem.indexOfScalar(u8, flags, 'i') != null });
    try o.props.put("multiline", .{ .bool = std.mem.indexOfScalar(u8, flags, 'm') != null });
    try o.props.put("dotAll", .{ .bool = std.mem.indexOfScalar(u8, flags, 's') != null });
    try o.props.put("sticky", .{ .bool = std.mem.indexOfScalar(u8, flags, 'y') != null });
    try o.props.put("unicode", .{ .bool = std.mem.indexOfScalar(u8, flags, 'u') != null });
    try o.props.put("lastIndex", .{ .num = 0 });
    return .{ .obj = o };
}
fn strValues(e: *Engine, slices: []const []const u8) Error![]const Value {
    var out: std.ArrayList(Value) = .empty;
    defer out.deinit(e.alloc);
    for (slices) |s| try out.append(e.alloc, .{ .str = s });
    return out.toOwnedSlice(e.alloc);
}
fn installPrototypesFree(e: *Engine) Error!void {
    e.obj_proto = try e.newObj(null);
    e.func_proto = try e.newObj(e.obj_proto);
    e.array_proto = try e.newObj(e.obj_proto);
    e.string_proto = try e.newObj(e.obj_proto);
    e.number_proto = try e.newObj(e.obj_proto);
    e.bool_proto = try e.newObj(e.obj_proto);
    e.error_proto = try e.newObj(e.obj_proto);
    e.promise_proto = try e.newObj(e.obj_proto);
    e.date_proto = try e.newObj(e.obj_proto);
    e.regexp_proto = try e.newObj(e.obj_proto);
    e.map_proto = try e.newObj(e.obj_proto);
    e.set_proto = try e.newObj(e.obj_proto);
    try e.defNative(e.obj_proto, "toString", 0, objProtoMethod);
    try e.defNative(e.obj_proto, "valueOf", 0, objProtoMethod);
    try e.defNative(e.obj_proto, "hasOwnProperty", 1, objProtoMethod);
    try e.defNative(e.obj_proto, "isPrototypeOf", 1, objProtoMethod);
    try e.defNative(e.obj_proto, "propertyIsEnumerable", 1, objProtoMethod);
    try e.defNative(e.func_proto, "call", 1, funcProtoMethod);
    try e.defNative(e.func_proto, "apply", 2, funcProtoMethod);
    try e.defNative(e.func_proto, "bind", 1, funcProtoMethod);
    try e.defNative(e.func_proto, "toString", 0, funcToStringNative);
    const arr_methods = [_][]const u8{
        "push", "pop", "shift", "unshift", "splice", "slice", "concat", "indexOf", "lastIndexOf",
        "includes", "join", "map", "filter", "forEach", "reduce", "reduceRight", "find", "findIndex",
        "some", "every", "flat", "flatMap", "fill", "reverse", "sort", "keys", "values", "entries", "at", "toString",
    };
    for (arr_methods) |m| try e.defNative(e.array_proto, m, 2, arrayMethod);
    try e.array_proto.props.put("Symbol(Symbol.iterator)", .{ .obj = try e.makeNative("Symbol(Symbol.iterator)", 0, iterableIterator) });
    const str_methods = [_][]const u8{
        "charAt", "charCodeAt", "codePointAt", "slice", "substring", "substr", "indexOf", "lastIndexOf",
        "includes", "startsWith", "endsWith", "repeat", "padStart", "padEnd", "trim", "trimStart", "trimEnd",
        "split", "replace", "replaceAll", "match", "matchAll", "search", "localeCompare",
        "toLowerCase", "toUpperCase", "toLocaleLowerCase", "toLocaleUpperCase", "normalize", "at", "concat",
    };
    for (str_methods) |m| try e.defNative(e.string_proto, m, 2, stringMethod);
    try e.string_proto.props.put("Symbol(Symbol.iterator)", .{ .obj = try e.makeNative("Symbol(Symbol.iterator)", 0, iterableIterator) });
    try e.defNative(e.number_proto, "toString", 1, numberMethod);
    try e.defNative(e.number_proto, "valueOf", 0, numberMethod);
    try e.defNative(e.number_proto, "toFixed", 1, numberMethod);
    try e.defNative(e.number_proto, "toPrecision", 1, numberMethod);
    try e.defNative(e.number_proto, "toExponential", 1, numberMethod);
    try e.defNative(e.bool_proto, "toString", 0, boolMethod);
    try e.defNative(e.bool_proto, "valueOf", 0, boolMethod);
    try e.defNative(e.error_proto, "toString", 0, errorToStringNative);
    try e.defNative(e.promise_proto, "then", 2, promiseThenNative);
    try e.defNative(e.promise_proto, "catch", 1, promiseCatchNative);
    try e.defNative(e.promise_proto, "finally", 1, promiseFinallyNative);
    const date_methods = [_][]const u8{
        "getTime", "setTime", "getFullYear", "getUTCFullYear", "getMonth", "getUTCMonth", "getDate", "getUTCDate",
        "getDay", "getUTCDay", "getHours", "getUTCHours", "getMinutes", "getUTCMinutes", "getSeconds", "getUTCSeconds",
        "getMilliseconds", "getUTCMilliseconds", "toISOString", "toString", "toDateString", "toUTCString", "toJSON",
        "valueOf", "getTimezoneOffset", "getYear", "setFullYear", "setMonth", "setDate", "setHours", "setMinutes", "setSeconds", "setMilliseconds",
        "toLocaleDateString", "toLocaleTimeString", "toLocaleString",
    };
    for (date_methods) |m| try e.defNative(e.date_proto, m, 1, dateMethod);
    try e.defNative(e.regexp_proto, "exec", 1, regexpMethod);
    try e.defNative(e.regexp_proto, "test", 1, regexpMethod);
    try e.defNative(e.regexp_proto, "toString", 0, regexpMethod);
    try e.regexp_proto.props.put("Symbol(Symbol.match)", .{ .bool = true });
    const map_methods = [_][]const u8{ "get", "set", "has", "delete", "clear", "forEach", "keys", "values", "entries" };
    for (map_methods) |m| try e.defNative(e.map_proto, m, 2, mapMethod);
    try e.map_proto.props.put("Symbol(Symbol.iterator)", .{ .obj = try e.makeNative("Symbol(Symbol.iterator)", 0, mapEntriesIterator) });
    try e.map_proto.props.put("Symbol(Symbol.toStringTag)", .{ .str = "Map" });
    const set_methods = [_][]const u8{ "add", "has", "delete", "clear", "forEach", "keys", "values", "entries" };
    for (set_methods) |m| try e.defNative(e.set_proto, m, 2, setMethod);
    try e.set_proto.props.put("Symbol(Symbol.iterator)", .{ .obj = try e.makeNative("Symbol(Symbol.iterator)", 0, setValuesIterator) });
    try e.set_proto.props.put("Symbol(Symbol.toStringTag)", .{ .str = "Set" });
    try e.obj_proto.props.put("Symbol(Symbol.toStringTag)", .{ .str = "Object" });
    try e.promise_proto.props.put("Symbol(Symbol.toStringTag)", .{ .str = "Promise" });
}
fn installBuiltinsFree(e: *Engine) Error!void {
    const g = e.global;
    try e.def(g, "undefined", .undefined);
    try e.def(g, "NaN", .{ .num = std.math.nan(f64) });
    try e.def(g, "Infinity", .{ .num = std.math.inf(f64) });
    try e.def(g, "globalThis", .{ .obj = g });
    try e.defNativeCtorOn(g, "Object", 1, objectCtor);
    try e.defNativeCtorOn(g, "Function", 1, functionCtor);
    try e.defNativeCtorOn(g, "Array", 1, arrayCtor);
    try e.defNativeCtorOn(g, "String", 1, stringCtor);
    try e.defNativeCtorOn(g, "Number", 1, numberCtor);
    try e.defNativeCtorOn(g, "Boolean", 1, boolCtor);
    try e.defNativeCtorOn(g, "Symbol", 1, symbolCtor);
    try e.defNativeCtorOn(g, "BigInt", 1, bigintCtor);
    try e.defNativeCtorOn(g, "Date", 7, dateCtor);
    try e.defNativeCtorOn(g, "RegExp", 2, regexpCtor);
    try e.defNativeCtorOn(g, "Promise", 1, promiseCtor);
    try e.defNativeCtorOn(g, "Error", 1, errorCtor);
    const err_names = [_][]const u8{ "TypeError", "RangeError", "ReferenceError", "SyntaxError", "URIError", "EvalError", "AggregateError" };
    for (err_names) |n| {
        const f = try e.makeNativeCtor(n, 1, errorCtor);
        try f.props.put("__errname", .{ .str = n });
        const p = try e.newObj(e.error_proto);
        try p.props.put("constructor", .{ .obj = f });
        try p.props.put("name", .{ .str = n });
        try p.props.put("message", .{ .str = "" });
        try f.props.put("prototype", .{ .obj = p });
        try g.props.put(n, .{ .obj = f });
    }
    try e.defNativeCtorOn(g, "Map", 0, mapCtor);
    try e.defNativeCtorOn(g, "Set", 0, setCtor);
    try e.defNativeCtorOn(g, "WeakMap", 0, weakMapCtor);
    try e.defNativeCtorOn(g, "WeakSet", 0, weakSetCtor);
    try e.defNativeCtorOn(g, "WeakRef", 1, weakRefCtor);
    try e.defNativeCtorOn(g, "FinalizationRegistry", 1, finalizationCtor);
    try e.defNativeCtorOn(g, "Proxy", 2, proxyCtor);
    try e.defNativeCtorOn(g, "URL", 2, urlCtor);
    try e.defNativeCtorOn(g, "URLSearchParams", 1, urlSearchParamsCtor);
    try e.defNativeCtorOn(g, "TextEncoder", 0, textEncoderCtor);
    try e.defNativeCtorOn(g, "TextDecoder", 0, textDecoderCtor);
    try e.defNativeCtorOn(g, "ArrayBuffer", 1, arrayBufferCtor);
    try e.defNativeCtorOn(g, "DataView", 1, dataViewCtor);
    try e.defNativeCtorOn(g, "Uint8Array", 3, typedArrayCtor);
    try e.defNativeCtorOn(g, "Uint16Array", 3, typedArrayCtor);
    try e.defNativeCtorOn(g, "Int8Array", 3, typedArrayCtor);
    try e.defNativeCtorOn(g, "Int32Array", 3, typedArrayCtor);
    try e.defNativeCtorOn(g, "Uint32Array", 3, typedArrayCtor);
    try e.defNativeCtorOn(g, "Float32Array", 3, typedArrayCtor);
    try e.defNativeCtorOn(g, "Float64Array", 3, typedArrayCtor);
    try e.defNativeCtorOn(g, "Uint8ClampedArray", 3, typedArrayCtor);
    try e.defNativeCtorOn(g, "Int16Array", 3, typedArrayCtor);
    try e.defNativeCtorOn(g, "BigInt64Array", 3, typedArrayCtor);
    try e.defNativeCtorOn(g, "BigUint64Array", 3, typedArrayCtor);
    try e.defNativeCtorOn(g, "Float16Array", 3, typedArrayCtor);
    const symbol_obj = g.props.get("Symbol").?.obj;
    const sym_names = [_][]const u8{
        "iterator", "asyncIterator", "match", "matchAll", "replace", "split", "search",
        "toPrimitive", "toStringTag", "hasInstance", "isConcatSpreadable", "unscopables", "species", "dispose", "asyncDispose",
    };
    for (sym_names) |n| {
        try symbol_obj.props.put(n, .{ .str = try std.fmt.allocPrint(e.alloc, "Symbol(Symbol.{s})", .{n}) });
    }
    try e.defNative(symbol_obj, "for", 1, symbolForNative);
    try e.defNative(symbol_obj, "keyFor", 1, symbolKeyForNative);
    const promise_ctor = g.props.get("Promise").?.obj;
    try e.defNative(promise_ctor, "resolve", 1, promiseResolveNative);
    try e.defNative(promise_ctor, "reject", 1, promiseRejectNative);
    try e.defNative(promise_ctor, "all", 1, promiseAllNative);
    try e.defNative(promise_ctor, "race", 1, promiseRaceNative);
    try e.defNative(promise_ctor, "allSettled", 1, promiseAllSettledNative);
    try e.defNative(promise_ctor, "any", 1, promiseAnyNative);
    try e.defNative(promise_ctor, "withResolvers", 0, promiseWithResolversNative);
    const array_ctor = g.props.get("Array").?.obj;
    try e.defNative(array_ctor, "isArray", 1, arrayIsArrayNative);
    try e.defNative(array_ctor, "from", 2, arrayFromNative);
    try e.defNative(array_ctor, "of", 1, arrayOfNative);
    const string_ctor = g.props.get("String").?.obj;
    try e.defNative(string_ctor, "fromCharCode", 1, stringFromCharCodeNative);
    try e.defNative(string_ctor, "fromCodePoint", 1, stringFromCodePointNative);
    try e.defNative(string_ctor, "raw", 1, stringRawNative);
    const number_ctor = g.props.get("Number").?.obj;
    try e.defNative(number_ctor, "isNaN", 1, numberStaticNative);
    try e.defNative(number_ctor, "isFinite", 1, numberStaticNative);
    try e.defNative(number_ctor, "isInteger", 1, numberStaticNative);
    try e.defNative(number_ctor, "isSafeInteger", 1, numberStaticNative);
    try e.defNative(number_ctor, "parseInt", 2, numberStaticNative);
    try e.defNative(number_ctor, "parseFloat", 1, numberStaticNative);
    try number_ctor.props.put("EPSILON", .{ .num = 2.220446049250313e-16 });
    try number_ctor.props.put("MAX_SAFE_INTEGER", .{ .num = 9007199254740991 });
    try number_ctor.props.put("MIN_SAFE_INTEGER", .{ .num = -9007199254740991 });
    try number_ctor.props.put("MAX_VALUE", .{ .num = 1.7976931348623157e308 });
    try number_ctor.props.put("MIN_VALUE", .{ .num = 5e-324 });
    try number_ctor.props.put("NEGATIVE_INFINITY", .{ .num = -std.math.inf(f64) });
    try number_ctor.props.put("POSITIVE_INFINITY", .{ .num = std.math.inf(f64) });
    try number_ctor.props.put("NaN", .{ .num = std.math.nan(f64) });
    const object_ctor = g.props.get("Object").?.obj;
    try e.defNative(object_ctor, "keys", 1, objectStatic);
    try e.defNative(object_ctor, "values", 1, objectStatic);
    try e.defNative(object_ctor, "entries", 1, objectStatic);
    try e.defNative(object_ctor, "assign", 2, objectStatic);
    try e.defNative(object_ctor, "create", 2, objectStatic);
    try e.defNative(object_ctor, "freeze", 1, objectStatic);
    try e.defNative(object_ctor, "seal", 1, objectStatic);
    try e.defNative(object_ctor, "preventExtensions", 1, objectStatic);
    try e.defNative(object_ctor, "isFrozen", 1, objectStatic);
    try e.defNative(object_ctor, "isSealed", 1, objectStatic);
    try e.defNative(object_ctor, "isExtensible", 1, objectStatic);
    try e.defNative(object_ctor, "getOwnPropertyNames", 1, objectStatic);
    try e.defNative(object_ctor, "getOwnPropertyDescriptor", 2, objectStatic);
    try e.defNative(object_ctor, "defineProperty", 3, objectStatic);
    try e.defNative(object_ctor, "is", 2, objectStatic);
    try e.defNative(object_ctor, "hasOwn", 2, objectStatic);
    try e.defNative(object_ctor, "defineProperties", 2, objectStatic);
    try e.defNative(object_ctor, "getPrototypeOf", 1, objectStatic);
    try e.defNative(object_ctor, "setPrototypeOf", 2, objectStatic);
    try e.defNative(object_ctor, "fromEntries", 1, objectStatic);
    try e.defNative(object_ctor, "hasOwn", 2, objectStatic);
    try e.defNative(g.props.get("Date").?.obj, "now", 0, dateNowNative);
    try e.defNative(g.props.get("Date").?.obj, "parse", 1, dateParseNative);
    try e.defNative(g.props.get("Date").?.obj, "UTC", 7, dateUtcNative);
    try e.defNative(g.props.get("RegExp").?.obj, "escape", 1, regexpEscapeNative);
    try e.defNative(g.props.get("Proxy").?.obj, "revocable", 2, proxyRevocableNative);
    const math_obj = try e.newObj(e.obj_proto);
    try math_obj.props.put("PI", .{ .num = std.math.pi });
    try math_obj.props.put("E", .{ .num = std.math.e });
    try math_obj.props.put("LN2", .{ .num = std.math.ln2 });
    try math_obj.props.put("LN10", .{ .num = std.math.ln10 });
    try math_obj.props.put("LOG2E", .{ .num = std.math.log2e });
    try math_obj.props.put("LOG10E", .{ .num = std.math.log10e });
    try math_obj.props.put("SQRT1_2", .{ .num = std.math.sqrt(0.5) });
    try math_obj.props.put("SQRT2", .{ .num = std.math.sqrt2 });
    const math_methods = [_][]const u8{
        "abs", "ceil", "floor", "round", "trunc", "sign", "max", "min", "pow", "sqrt", "exp", "log", "log2", "log10",
        "sin", "cos", "tan", "asin", "acos", "atan", "atan2", "sinh", "cosh", "tanh", "hypot", "imul", "clz32", "fround", "random",
    };
    for (math_methods) |m| try e.defNative(math_obj, m, 2, mathMethod);
    try g.props.put("Math", .{ .obj = math_obj });
    const json_obj = try e.newObj(e.obj_proto);
    try e.defNative(json_obj, "parse", 2, jsonParseNative);
    try e.defNative(json_obj, "stringify", 3, jsonStringifyNative);
    try g.props.put("JSON", .{ .obj = json_obj });
    const console_obj = try e.newObj(e.obj_proto);
    const console_methods = [_][]const u8{ "log", "info", "warn", "error", "debug", "dir", "trace", "table", "group", "groupCollapsed", "groupEnd", "count", "countReset", "time", "timeLog", "timeEnd", "clear" };
    for (console_methods) |m| try e.defNative(console_obj, m, 1, consoleLogNative);
    try e.defNative(console_obj, "assert", 2, consoleAssertNative);
    try g.props.put("console", .{ .obj = console_obj });
    const perf_obj = try e.newObj(e.obj_proto);
    try e.defNative(perf_obj, "now", 0, performanceNowNative);
    try e.defNative(perf_obj, "mark", 1, noopNative);
    try e.defNative(perf_obj, "measure", 3, noopNative);
    try e.defNative(perf_obj, "getEntriesByType", 1, emptyArrayNative);
    try e.defNative(perf_obj, "getEntries", 0, emptyArrayNative);
    try e.defNative(perf_obj, "clearMarks", 0, noopNative);
    try e.defNative(perf_obj, "clearMeasures", 0, noopNative);
    try perf_obj.props.put("timeOrigin", .{ .num = @floatFromInt(@divTrunc(nowNs(), 1_000_000)) });
    try e.def(g, "performance", .{ .obj = perf_obj });
    const crypto_obj = try e.newObj(e.obj_proto);
    try e.defNative(crypto_obj, "getRandomValues", 1, cryptoGetRandomNative);
    try e.defNative(crypto_obj, "randomUUID", 0, cryptoUuidNative);
    const subtle = try e.newObj(e.obj_proto);
    try e.defNative(subtle, "digest", 2, cryptoDigestNative);
    try e.defNative(subtle, "generateKey", 2, cryptoDigestNative);
    try e.defNative(subtle, "exportKey", 2, cryptoDigestNative);
    try e.defNative(subtle, "importKey", 4, cryptoDigestNative);
    try e.defNative(subtle, "encrypt", 3, cryptoDigestNative);
    try e.defNative(subtle, "decrypt", 3, cryptoDigestNative);
    try e.defNative(subtle, "sign", 3, cryptoDigestNative);
    try e.defNative(subtle, "verify", 4, cryptoDigestNative);
    try crypto_obj.props.put("subtle", .{ .obj = subtle });
    try g.props.put("crypto", .{ .obj = crypto_obj });
    const reflect_obj = try e.newObj(e.obj_proto);
    const reflect_methods = [_][]const u8{ "get", "set", "has", "ownKeys", "apply", "construct", "defineProperty", "deleteProperty", "getPrototypeOf", "setPrototypeOf", "preventExtensions", "isExtensible", "getOwnPropertyDescriptor" };
    for (reflect_methods) |m| try e.defNative(reflect_obj, m, 3, reflectMethod);
    try g.props.put("Reflect", .{ .obj = reflect_obj });
    const intl_obj = try e.newObj(e.obj_proto);
    try e.defNativeCtorOn(intl_obj, "NumberFormat", 2, numberFormatCtor);
    try e.defNativeCtorOn(intl_obj, "DateTimeFormat", 2, dateTimeFormatCtor);
    try e.defNativeCtorOn(intl_obj, "Collator", 2, collatorCtor);
    try e.defNativeCtorOn(intl_obj, "ListFormat", 2, listFormatCtor);
    try e.defNativeCtorOn(intl_obj, "RelativeTimeFormat", 2, relativeTimeCtor);
    try e.defNativeCtorOn(intl_obj, "Segmenter", 2, segmenterCtor);
    try e.defNativeCtorOn(intl_obj, "PluralRules", 2, pluralRulesCtor);
    try e.defNativeCtorOn(intl_obj, "DisplayNames", 2, displayNamesCtor);
    try intl_obj.props.put("supportedValuesOf", .{ .obj = try e.makeNative("supportedValuesOf", 0, emptyArrayNative) });
    try e.def(g, "Intl", .{ .obj = intl_obj });
    try e.defNative(g, "eval", 1, globalEvalNative);
    try e.defNative(g, "setTimeout", 3, setTimeoutNative);
    try e.defNative(g, "clearTimeout", 1, clearTimeoutNative);
    try e.defNative(g, "setInterval", 3, setIntervalNative);
    try e.defNative(g, "clearInterval", 1, clearTimeoutNative);
    try e.defNative(g, "queueMicrotask", 1, queueMicrotaskNative);
    try e.defNative(g, "requestAnimationFrame", 1, rafNative);
    try e.defNative(g, "cancelAnimationFrame", 1, clearTimeoutNative);
    try e.defNative(g, "parseInt", 2, parseIntNative);
    try e.defNative(g, "parseFloat", 1, parseFloatNative);
    try e.defNative(g, "isNaN", 1, isNanNative);
    try e.defNative(g, "isFinite", 1, isFiniteNative);
    try e.defNative(g, "encodeURIComponent", 1, encodeUriNative);
    try e.defNative(g, "decodeURIComponent", 1, decodeUriNative);
    try e.defNative(g, "encodeURI", 1, encodeUriNative);
    try e.defNative(g, "decodeURI", 1, decodeUriNative);
    try e.defNative(g, "btoa", 1, btoaNative);
    try e.defNative(g, "atob", 1, atobNative);
    try e.defNative(g, "structuredClone", 1, structuredCloneNative);
    try e.defNative(g, "alert", 1, alertNative);
    try e.defNative(g, "confirm", 1, confirmNative);
    try e.defNative(g, "prompt", 2, promptNative);
    try e.def(g, "window", .{ .obj = g });
    try e.def(g, "self", .{ .obj = g });
}
const chunk_marker_b2 = 0;

fn argAt(args: []const Value, i: usize) Value {
    return if (i < args.len) args[i] else .undefined;
}
fn isCallable(v: Value) bool {
    return v == .obj and v.obj.func != null;
}
fn ensureList(e: *Engine, obj: *Object) Error!*std.ArrayList(Value) {
    if (obj.list) |l| return l;
    const l = try e.alloc.create(std.ArrayList(Value));
    l.* = .empty;
    obj.list = l;
    return l;
}
fn ensureItems(e: *Engine, obj: *Object) Error!*std.ArrayList(Value) {
    if (obj.items) |l| return l;
    const l = try e.alloc.create(std.ArrayList(Value));
    l.* = .empty;
    obj.items = l;
    return l;
}
pub fn materializeArrayLike_pub(e: *Engine, v: Value) Error![]const Value {
    return materializeArrayLike(e, v);
}
fn materializeArrayLike(e: *Engine, v: Value) Error![]const Value {
    if (v == .obj and v.obj.items != null) return v.obj.items.?.items;
    const vals = iterateValues(e, v) catch blk: {
        var out: std.ArrayList(Value) = .empty;
        defer out.deinit(e.alloc);
        if (v == .obj) {
            const lv = try getProperty(e, v, "length");
            if (lv == .num and lv.num > 0 and lv.num < 1_000_000) {
                var i: usize = 0;
                while (i < @as(usize, @intFromFloat(lv.num))) : (i += 1) {
                    const key = try std.fmt.allocPrint(e.alloc, "{d}", .{i});
                    try out.append(e.alloc, try getProperty(e, v, key));
                }
            }
        }
        break :blk try out.toOwnedSlice(e.alloc);
    };
    return vals;
}
fn makeIterator(e: *Engine, values: []const Value) Error!Value {
    const o = try e.newObj(e.obj_proto);
    o.kind_tag = "Iterator";
    const l = try e.alloc.create(std.ArrayList(Value));
    l.* = .empty;
    for (values) |v| try l.append(e.alloc, v);
    o.list = l;
    o.num_val = 0;
    try o.props.put("next", .{ .obj = try e.makeNative("next", 0, iteratorNextNative) });
    try o.props.put("Symbol(Symbol.iterator)", .{ .obj = try e.makeNative("Symbol(Symbol.iterator)", 0, iteratorSelfNative) });
    return .{ .obj = o };
}
fn iteratorSelfNative(_: *Engine, _: *Object, this: Value, _: []const Value) Error!Value {
    return this;
}
fn iteratorNextNative(e: *Engine, _: *Object, this: Value, _: []const Value) Error!Value {
    if (this != .obj) return e.typeError("Iterator not object");
    const res = try e.newObj(e.obj_proto);
    const idx_float = this.obj.num_val;
    const idx: usize = if (idx_float < 0) 0 else @intFromFloat(idx_float);
    if (this.obj.list) |l| {
        if (idx < l.items.len) {
            this.obj.num_val = @floatFromInt(idx + 1);
            try res.props.put("value", l.items[idx]);
            try res.props.put("done", .{ .bool = false });
            return .{ .obj = res };
        }
    }
    try res.props.put("value", .undefined);
    try res.props.put("done", .{ .bool = true });
    return .{ .obj = res };
}
fn iterableIterator(e: *Engine, _: *Object, this: Value, _: []const Value) Error!Value {
    const vals = try iterateValues(e, this);
    return makeIterator(e, vals);
}
fn noopNative(_: *Engine, _: *Object, _: Value, _: []const Value) Error!Value {
    return .undefined;
}
fn emptyArrayNative(e: *Engine, _: *Object, _: Value, _: []const Value) Error!Value {
    return .{ .obj = try e.emptyArray() };
}
fn objProtoMethod(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    if (std.mem.eql(u8, name, "toString")) {
        if (this == .undefined) return .{ .str = "[object Undefined]" };
        if (this == .null) return .{ .str = "[object Null]" };
        if (this == .obj) {
            const o = this.obj;
            if (o.items != null) {
                const joined = try arrayJoinStr(e, o.items.?.items, ",");
                return .{ .str = joined };
            }
            if (std.mem.eql(u8, o.kind_tag, "Date")) {
                const dstr = try dateToString(e, o.num_val);
                return .{ .str = dstr };
            }
            if (std.mem.eql(u8, o.kind_tag, "RegExp")) {
                const src = try getProperty(e, this, "source");
                const fl = try getProperty(e, this, "flags");
                return .{ .str = try std.fmt.allocPrint(e.alloc, "/{s}/{s}", .{ try toStringE(e, src), try toStringE(e, fl) }) };
            }
            if (o.kind_tag.len > 0) return .{ .str = try std.fmt.allocPrint(e.alloc, "[object {s}]", .{o.kind_tag}) };
            return .{ .str = "[object Object]" };
        }
        return .{ .str = try toStringE(e, this) };
    }
    if (std.mem.eql(u8, name, "valueOf")) {
        if (this == .obj) {
            if (std.mem.eql(u8, this.obj.kind_tag, "String")) return .{ .str = this.obj.text };
            if (std.mem.eql(u8, this.obj.kind_tag, "Number")) return .{ .num = this.obj.num_val };
            if (std.mem.eql(u8, this.obj.kind_tag, "Boolean")) {
                const bv = this.obj.props.get("__bool") orelse Value{ .bool = false };
                return bv;
            }
            if (std.mem.eql(u8, this.obj.kind_tag, "Date")) return .{ .num = this.obj.num_val };
        }
        return this;
    }
    if (std.mem.eql(u8, name, "hasOwnProperty")) {
        const key = try toPropertyKey(e, argAt(args, 0));
        if (this != .obj) return .{ .bool = false };
        if (this.obj.items != null and isArrayIndex(key) != null) {
            const ix = isArrayIndex(key).?;
            return .{ .bool = ix < this.obj.items.?.items.len };
        }
        return .{ .bool = this.obj.props.contains(key) };
    }
    if (std.mem.eql(u8, name, "isPrototypeOf")) {
        const other = argAt(args, 0);
        if (other != .obj or this != .obj) return .{ .bool = false };
        var cur = other.obj.proto;
        while (cur) |o| {
            if (o == this.obj) return .{ .bool = true };
            cur = o.proto;
        }
        return .{ .bool = false };
    }
    if (std.mem.eql(u8, name, "propertyIsEnumerable")) {
        const key = try toPropertyKey(e, argAt(args, 0));
        if (this != .obj) return .{ .bool = false };
        return .{ .bool = this.obj.props.contains(key) };
    }
    return .undefined;
}
fn arrayJoinStr(e: *Engine, items: []const Value, sep: []const u8) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(e.alloc);
    const w = &out.writer;
    for (items, 0..) |it, i| {
        if (i > 0) try w.writeAll(sep);
        if (it == .null or it == .undefined) continue;
        try w.writeAll(try toStringE(e, it));
    }
    return out.toOwnedSlice();
}
fn funcProtoMethod(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    if (std.mem.eql(u8, name, "call")) {
        var rest: std.ArrayList(Value) = .empty;
        defer rest.deinit(e.alloc);
        for (args[1..]) |a| try rest.append(e.alloc, a);
        return callValue(e, this, argAt(args, 0), rest.items);
    }
    if (std.mem.eql(u8, name, "apply")) {
        const arr = try materializeArrayLike(e, argAt(args, 1));
        return callValue(e, this, argAt(args, 0), arr);
    }
    if (std.mem.eql(u8, name, "bind")) {
        const bound = try e.makeNative("bound", 0, bindNative);
        try bound.props.put("__target", this);
        try bound.props.put("__this", argAt(args, 0));
        const bound_arr = try e.makeArray(args[1..]);
        try bound.props.put("__args", .{ .obj = bound_arr });
        bound.func.?.constructible = this == .obj and this.obj.func != null and this.obj.func.?.constructible;
        return .{ .obj = bound };
    }
    return .undefined;
}
fn bindNative(e: *Engine, func: *Object, _: Value, args: []const Value) Error!Value {
    const target = func.props.get("__target") orelse return .undefined;
    const bound_this = func.props.get("__this") orelse Value.undefined;
    var all: std.ArrayList(Value) = .empty;
    defer all.deinit(e.alloc);
    if (func.props.get("__args")) |ba| {
        if (ba == .obj and ba.obj.items != null) for (ba.obj.items.?.items) |x| try all.append(e.alloc, x);
    }
    for (args) |a| try all.append(e.alloc, a);
    return callValue(e, target, bound_this, all.items);
}
fn funcToStringNative(e: *Engine, _: *Object, this: Value, _: []const Value) Error!Value {
    if (this == .obj) {
        if (this.obj.func) |f| {
            const tag: []const u8 = if (f.native != null) "[native code]" else "SleepycatJS";
            return .{ .str = try std.mem.concat(e.alloc, u8, &.{ "function ", f.name, "() { ", tag, " }" }) };
        }
    }
    return .{ .str = "function () { [native code] }" };
}
fn arrayMethod(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    if (this != .obj) return e.typeError("Array method called on non-object");
    if (std.mem.eql(u8, name, "toString")) {
        const items = try materializeArrayLike(e, this);
        return .{ .str = try arrayJoinStr(e, items, ",") };
    }
    const items_list = try ensureItems(e, this.obj);
    const items = items_list.items;
    if (std.mem.eql(u8, name, "push")) {
        for (args) |a| try items_list.append(e.alloc, a);
        return .{ .num = @floatFromInt(items_list.items.len) };
    }
    if (std.mem.eql(u8, name, "pop")) {
        if (items_list.items.len == 0) return .undefined;
        return items_list.pop().?;
    }
    if (std.mem.eql(u8, name, "shift")) {
        if (items_list.items.len == 0) return .undefined;
        return items_list.orderedRemove(0);
    }
    if (std.mem.eql(u8, name, "unshift")) {
        var n: usize = 0;
        for (args) |a| {
            try items_list.insert(e.alloc, n, a);
            n += 1;
        }
        return .{ .num = @floatFromInt(items_list.items.len) };
    }
    if (std.mem.eql(u8, name, "splice")) {
        const len: i64 = @intCast(items_list.items.len);
        var start: i64 = @intFromFloat(try toNumber(e, argAt(args, 0)));
        if (start < 0) start = @max(len + start, 0) else start = @min(start, len);
        var delete_count: i64 = 0;
        if (args.len == 0) {
            delete_count = 0;
        } else if (args.len == 1) {
            delete_count = len - start;
        } else {
            delete_count = @intFromFloat(try toNumber(e, argAt(args, 1)));
        }
        if (delete_count < 0) delete_count = 0;
        delete_count = @min(delete_count, len - start);
        var removed: std.ArrayList(Value) = .empty;
        defer removed.deinit(e.alloc);
        var k: i64 = 0;
        while (k < delete_count) : (k += 1) try removed.append(e.alloc, items_list.orderedRemove(@intCast(start)));
        var at: usize = @intCast(start);
        for (args[2..]) |a| {
            try items_list.insert(e.alloc, at, a);
            at += 1;
        }
        return .{ .obj = try e.makeArray(removed.items) };
    }
    if (std.mem.eql(u8, name, "slice")) {
        const len: i64 = @intCast(items.len);
        var start: i64 = if (args.len > 0) @intFromFloat(try toNumber(e, argAt(args, 0))) else 0;
        var end: i64 = if (args.len > 1 and argAt(args, 1) != .undefined) @intFromFloat(try toNumber(e, argAt(args, 1))) else len;
        if (start < 0) start = @max(len + start, 0) else start = @min(start, len);
        if (end < 0) end = @max(len + end, 0) else end = @min(end, len);
        var out: std.ArrayList(Value) = .empty;
        defer out.deinit(e.alloc);
        var i: usize = @intCast(start);
        while (i < @as(usize, @intCast(end))) : (i += 1) try out.append(e.alloc, items[i]);
        return .{ .obj = try e.makeArray(out.items) };
    }
    if (std.mem.eql(u8, name, "concat")) {
        var out: std.ArrayList(Value) = .empty;
        defer out.deinit(e.alloc);
        for (items) |it| try out.append(e.alloc, it);
        for (args) |a| {
            if (a == .obj and a.obj.items != null) {
                for (a.obj.items.?.items) |x| try out.append(e.alloc, x);
            } else try out.append(e.alloc, a);
        }
        return .{ .obj = try e.makeArray(out.items) };
    }
    if (std.mem.eql(u8, name, "indexOf") or std.mem.eql(u8, name, "includes") or std.mem.eql(u8, name, "lastIndexOf")) {
        const target = argAt(args, 0);
        const is_inc = std.mem.eql(u8, name, "includes");
        var from: i64 = 0;
        if (args.len > 1) from = @intFromFloat(try toNumber(e, argAt(args, 1)));
        const len: i64 = @intCast(items.len);
        if (std.mem.eql(u8, name, "lastIndexOf")) {
            if (args.len < 2 or argAt(args, 1) == .undefined) from = len - 1 else if (from < 0) from = len + from;
            var i: i64 = @min(from, len - 1);
            while (i >= 0) : (i -= 1) {
                if (sameValueZero(items[@intCast(i)], target)) return .{ .num = @floatFromInt(i) };
            }
            if (is_inc) return .{ .bool = false };
            return .{ .num = -1 };
        }
        if (from < 0) from = @max(len + from, 0);
        var i: usize = @intCast(from);
        while (i < items.len) : (i += 1) {
            const eq = if (is_inc) sameValueZero(items[i], target) else strictEq(items[i], target);
            if (eq) {
                if (is_inc) return .{ .bool = true };
                return .{ .num = @floatFromInt(i) };
            }
        }
        if (is_inc) return .{ .bool = false };
        return .{ .num = -1 };
    }
    if (std.mem.eql(u8, name, "join")) {
        const sep = if (args.len > 0 and argAt(args, 0) != .undefined) try toStringE(e, argAt(args, 0)) else ",";
        return .{ .str = try arrayJoinStr(e, items, sep) };
    }
    if (std.mem.eql(u8, name, "map") or std.mem.eql(u8, name, "filter") or std.mem.eql(u8, name, "forEach") or
        std.mem.eql(u8, name, "find") or std.mem.eql(u8, name, "findIndex") or std.mem.eql(u8, name, "some") or std.mem.eql(u8, name, "every"))
    {
        const cb = argAt(args, 0);
        if (!isCallable(cb)) return e.typeError("callback is not a function");
        const this_arg = argAt(args, 1);
        var out: std.ArrayList(Value) = .empty;
        defer out.deinit(e.alloc);
        for (items, 0..) |it, i| {
            const r = try callValue(e, cb, this_arg, &.{ it, .{ .num = @floatFromInt(i) }, this });
            if (std.mem.eql(u8, name, "map")) try out.append(e.alloc, r);
            if (std.mem.eql(u8, name, "filter") and truthy(r)) try out.append(e.alloc, it);
            if (std.mem.eql(u8, name, "find") and truthy(r)) return it;
            if (std.mem.eql(u8, name, "findIndex") and truthy(r)) return .{ .num = @floatFromInt(i) };
            if (std.mem.eql(u8, name, "some") and truthy(r)) return .{ .bool = true };
            if (std.mem.eql(u8, name, "every") and !truthy(r)) return .{ .bool = false };
        }
        if (std.mem.eql(u8, name, "map") or std.mem.eql(u8, name, "filter")) return .{ .obj = try e.makeArray(out.items) };
        if (std.mem.eql(u8, name, "find")) return .undefined;
        if (std.mem.eql(u8, name, "findIndex")) return .{ .num = -1 };
        if (std.mem.eql(u8, name, "some")) return .{ .bool = false };
        if (std.mem.eql(u8, name, "every")) return .{ .bool = true };
        return .undefined;
    }
    if (std.mem.eql(u8, name, "reduce") or std.mem.eql(u8, name, "reduceRight")) {
        const cb = argAt(args, 0);
        if (!isCallable(cb)) return e.typeError("callback is not a function");
        var acc: Value = undefined;
        var idx: usize = 0;
        const rev = std.mem.eql(u8, name, "reduceRight");
        if (args.len > 1) {
            acc = argAt(args, 1);
        } else {
            if (items.len == 0) return e.typeError("Reduce of empty array with no initial value");
            if (rev) {
                acc = items[items.len - 1];
                idx = items.len - 1;
            } else {
                acc = items[0];
                idx = 1;
            }
        }
        if (rev) {
            var i = if (args.len > 1) items.len else idx;
            while (i > 0) {
                i -= 1;
                if (args.len > 1 and i == items.len - 1 and false) continue;
                acc = try callValue(e, cb, .undefined, &.{ acc, items[i], .{ .num = @floatFromInt(i) }, this });
                if (args.len <= 1 and i == 0) break;
                if (args.len <= 1 and idx == items.len - 1) break;
            }
            return acc;
        }
        while (idx < items.len) : (idx += 1) {
            acc = try callValue(e, cb, .undefined, &.{ acc, items[idx], .{ .num = @floatFromInt(idx) }, this });
        }
        return acc;
    }
    if (std.mem.eql(u8, name, "flat") or std.mem.eql(u8, name, "flatMap")) {
        const depth_arg = if (std.mem.eql(u8, name, "flat") and args.len > 0) try toNumber(e, argAt(args, 0)) else 1;
        const depth: i64 = @intFromFloat(depth_arg);
        var out: std.ArrayList(Value) = .empty;
        defer out.deinit(e.alloc);
        for (items, 0..) |it, i| {
            var v = it;
            if (std.mem.eql(u8, name, "flatMap")) {
                const cb = argAt(args, 0);
                if (!isCallable(cb)) return e.typeError("callback is not a function");
                v = try callValue(e, cb, argAt(args, 1), &.{ it, .{ .num = @floatFromInt(i) }, this });
            }
            try flattenInto(e, &out, v, depth);
        }
        return .{ .obj = try e.makeArray(out.items) };
    }
    if (std.mem.eql(u8, name, "fill")) {
        const val = argAt(args, 0);
        const len: i64 = @intCast(items.len);
        var start: i64 = if (args.len > 1) @intFromFloat(try toNumber(e, argAt(args, 1))) else 0;
        var end: i64 = if (args.len > 2) @intFromFloat(try toNumber(e, argAt(args, 2))) else len;
        if (start < 0) start = @max(len + start, 0);
        if (end < 0) end = @max(len + end, 0);
        var i: usize = @intCast(start);
        while (i < @as(usize, @intCast(end))) : (i += 1) items_list.items[i] = val;
        return this;
    }
    if (std.mem.eql(u8, name, "reverse")) {
        const n = items_list.items.len;
        var i: usize = 0;
        while (i < n / 2) : (i += 1) {
            const tmp = items_list.items[i];
            items_list.items[i] = items_list.items[n - 1 - i];
            items_list.items[n - 1 - i] = tmp;
        }
        return this;
    }
    if (std.mem.eql(u8, name, "sort")) {
        const cmp = argAt(args, 0);
        sortValues(e, items_list.items, if (isCallable(cmp)) cmp else .undefined) catch |err| return err;
        return this;
    }
    if (std.mem.eql(u8, name, "at")) {
        var ix: i64 = @intFromFloat(try toNumber(e, argAt(args, 0)));
        if (ix < 0) ix += @as(i64, @intCast(items.len));
        if (ix < 0 or ix >= @as(i64, @intCast(items.len))) return .undefined;
        return items[@intCast(ix)];
    }
    if (std.mem.eql(u8, name, "keys") or std.mem.eql(u8, name, "values") or std.mem.eql(u8, name, "entries")) {
        var vals: std.ArrayList(Value) = .empty;
        defer vals.deinit(e.alloc);
        for (items, 0..) |it, i| {
            if (std.mem.eql(u8, name, "keys")) try vals.append(e.alloc, .{ .num = @floatFromInt(i) }) else if (std.mem.eql(u8, name, "values")) try vals.append(e.alloc, it) else try vals.append(e.alloc, .{ .obj = try e.makeArray(&.{ .{ .num = @floatFromInt(i) }, it }) });
        }
        return makeIterator(e, vals.items);
    }
    return .undefined;
}
fn flattenInto(e: *Engine, out: *std.ArrayList(Value), v: Value, depth: i64) Error!void {
    if (v == .obj and v.obj.items != null and depth > 0) {
        for (v.obj.items.?.items) |x| try flattenInto(e, out, x, depth - 1);
        return;
    }
    try out.append(e.alloc, v);
}
fn sortValues(e: *Engine, items: []Value, cmp: Value) Error!void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        var j = i;
        while (j > 0) : (j -= 1) {
            var ord: std.math.Order = .eq;
            if (isCallable(cmp)) {
                const r = try callValue(e, cmp, .undefined, &.{ items[j - 1], items[j] });
                const n = try toNumber(e, r);
                ord = if (n < 0) .lt else if (n > 0) .gt else .eq;
            } else {
                const a = try toStringE(e, items[j - 1]);
                const b = try toStringE(e, items[j]);
                ord = std.mem.order(u8, a, b);
            }
            if (ord == .gt) {
                const tmp = items[j - 1];
                items[j - 1] = items[j];
                items[j] = tmp;
            } else break;
        }
    }
}
fn thisString(e: *Engine, this: Value) Error![]const u8 {
    if (this == .obj and std.mem.eql(u8, this.obj.kind_tag, "String")) return this.obj.text;
    if (this == .str) return this.str;
    return toStringE(e, this);
}
fn cpSlice(s: []const u8, start_cp: isize, end_cp_opt: ?isize) []const u8 {
    var idx: usize = 0;
    var cnt: isize = 0;
    var byte_start: usize = 0;
    var byte_end: usize = s.len;
    while (idx < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[idx]) catch @as(usize, 1);
        if (cnt == start_cp) byte_start = idx;
        if (end_cp_opt) |ec| {
            if (cnt == ec) {
                byte_end = idx;
                break;
            }
        }
        idx += @max(1, len);
        cnt += 1;
    }
    if (end_cp_opt == null) byte_end = s.len;
    if (byte_start > byte_end) return "";
    return s[byte_start..byte_end];
}
fn cpCount(s: []const u8) usize {
    var cnt: usize = 0;
    var idx: usize = 0;
    while (idx < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[idx]) catch @as(usize, 1);
        idx += @max(1, len);
        cnt += 1;
    }
    return cnt;
}
fn cpAt(s: []const u8, n: usize) ?[]const u8 {
    var cnt: usize = 0;
    var idx: usize = 0;
    while (idx < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[idx]) catch @as(usize, 1);
        if (cnt == n) return s[idx .. idx + len];
        idx += @max(1, len);
        cnt += 1;
    }
    return null;
}
fn cpCode(s: []const u8, n: usize) ?u32 {
    const sl = cpAt(s, n) orelse return null;
    return std.unicode.utf8Decode(sl) catch null;
}
fn byteIndexOfCp(s: []const u8, n: usize) usize {
    var cnt: usize = 0;
    var idx: usize = 0;
    while (idx < s.len) {
        if (cnt == n) return idx;
        const len = std.unicode.utf8ByteSequenceLength(s[idx]) catch @as(usize, 1);
        idx += @max(1, len);
        cnt += 1;
    }
    return s.len;
}
fn clToSlice(e: *Engine, v: Value) Error![]const Value {
    return materializeArrayLike(e, v);
}
fn stringMethod(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    const s = try thisString(e, this);
    if (std.mem.eql(u8, name, "toString") or std.mem.eql(u8, name, "valueOf")) return .{ .str = s };
    if (std.mem.eql(u8, name, "length")) return .{ .num = @floatFromInt(cpCount(s)) };
    if (std.mem.eql(u8, name, "charAt")) {
        const ix = try toNumber(e, argAt(args, 0));
        if (ix < 0) return .{ .str = "" };
        const ch = cpAt(s, @intFromFloat(ix)) orelse return .{ .str = "" };
        return .{ .str = try e.alloc.dupe(u8, ch) };
    }
    if (std.mem.eql(u8, name, "charCodeAt")) {
        const ix = try toNumber(e, argAt(args, 0));
        if (ix < 0) return .{ .num = std.math.nan(f64) };
        const cp = cpCode(s, @intFromFloat(ix)) orelse return .{ .num = std.math.nan(f64) };
        return .{ .num = @floatFromInt(cp) };
    }
    if (std.mem.eql(u8, name, "codePointAt")) {
        const ix = try toNumber(e, argAt(args, 0));
        if (ix < 0) return .undefined;
        const cp = cpCode(s, @intFromFloat(ix)) orelse return .undefined;
        return .{ .num = @floatFromInt(cp) };
    }
    if (std.mem.eql(u8, name, "at")) {
        var ix: i64 = @intFromFloat(try toNumber(e, argAt(args, 0)));
        const total: i64 = @intCast(cpCount(s));
        if (ix < 0) ix += total;
        if (ix < 0 or ix >= total) return .undefined;
        return .{ .str = cpAt(s, @intCast(ix)).? };
    }
    if (std.mem.eql(u8, name, "slice") or std.mem.eql(u8, name, "substring")) {
        const total: i64 = @intCast(cpCount(s));
        var a: i64 = if (args.len > 0 and argAt(args, 0) != .undefined) @intFromFloat(try toNumber(e, argAt(args, 0))) else 0;
        var b: i64 = if (args.len > 1 and argAt(args, 1) != .undefined) @intFromFloat(try toNumber(e, argAt(args, 1))) else total;
        if (std.mem.eql(u8, name, "slice")) {
            if (a < 0) a = @max(total + a, 0) else a = @min(a, total);
            if (b < 0) b = @max(total + b, 0) else b = @min(b, total);
        } else {
            a = std.math.clamp(a, 0, total);
            b = std.math.clamp(b, 0, total);
            if (a > b) {
                const t = a;
                a = b;
                b = t;
            }
        }
        if (b < a) b = a;
        return .{ .str = try e.alloc.dupe(u8, cpSlice(s, a, b)) };
    }
    if (std.mem.eql(u8, name, "substr")) {
        const total: i64 = @intCast(cpCount(s));
        var a: i64 = @intFromFloat(try toNumber(e, argAt(args, 0)));
        var lenv: i64 = if (args.len > 1) @intFromFloat(try toNumber(e, argAt(args, 1))) else total;
        if (a < 0) a = @max(total + a, 0);
        if (lenv < 0) lenv = 0;
        return .{ .str = try e.alloc.dupe(u8, cpSlice(s, a, a + lenv)) };
    }
    if (std.mem.eql(u8, name, "indexOf") or std.mem.eql(u8, name, "includes") or std.mem.eql(u8, name, "startsWith") or std.mem.eql(u8, name, "endsWith") or std.mem.eql(u8, name, "lastIndexOf")) {
        const needle = try toStringE(e, argAt(args, 0));
        const pos_num = if (args.len > 1) try toNumber(e, argAt(args, 1)) else 0;
        if (std.mem.eql(u8, name, "startsWith")) {
            const startb = byteIndexOfCp(s, @intCast(@max(0, @as(i64, @intFromFloat(pos_num)))));
            return .{ .bool = std.mem.startsWith(u8, s[startb..], needle) };
        }
        if (std.mem.eql(u8, name, "endsWith")) {
            const end_limit = if (args.len > 1 and argAt(args, 1) != .undefined) byteIndexOfCp(s, if (pos_num <= 0) @as(usize, 0) else @as(usize, @intFromFloat(@floor(pos_num)))) else s.len;
            return .{ .bool = std.mem.endsWith(u8, s[0..end_limit], needle) };
        }
        const from_cp: usize = @intCast(@max(0, @as(i64, @intFromFloat(pos_num))));
        const from_b = byteIndexOfCp(s, from_cp);
        if (std.mem.eql(u8, name, "lastIndexOf")) {
            const upto = if (args.len > 1 and argAt(args, 1) != .undefined) byteIndexOfCp(s, if (pos_num <= 0) @as(usize, 0) else @as(usize, @intFromFloat(@floor(pos_num)))) else s.len;
            const found = std.mem.lastIndexOf(u8, s[0..upto], needle);
            if (found) |fb| {
                const before = s[0..fb];
                return .{ .num = @floatFromInt(cpCount(before)) };
            }
            return .{ .num = -1 };
        }
        const found = std.mem.indexOfPos(u8, s, from_b, needle);
        if (std.mem.eql(u8, name, "includes")) return .{ .bool = found != null };
        if (found) |fb| return .{ .num = @floatFromInt(cpCount(s[0..fb])) };
        return .{ .num = -1 };
    }
    if (std.mem.eql(u8, name, "repeat")) {
        var n: i64 = @intFromFloat(try toNumber(e, argAt(args, 0)));
        if (n < 0) return e.rangeError("Invalid count value");
        if (n > 1_000_000) return e.rangeError("Invalid string length");
        var out: std.Io.Writer.Allocating = .init(e.alloc);
        while (n > 0) : (n -= 1) try out.writer.writeAll(s);
        return .{ .str = try out.toOwnedSlice() };
    }
    if (std.mem.eql(u8, name, "padStart") or std.mem.eql(u8, name, "padEnd")) {
        const target: i64 = @intFromFloat(try toNumber(e, argAt(args, 0)));
        const cur: i64 = @intCast(cpCount(s));
        if (target <= cur) return .{ .str = s };
        const pad_str = if (args.len > 1 and argAt(args, 1) != .undefined) try toStringE(e, argAt(args, 1)) else " ";
        if (pad_str.len == 0) return .{ .str = s };
        var need: i64 = target - cur;
        var pad: std.Io.Writer.Allocating = .init(e.alloc);
        while (need > 0) {
            try pad.writer.writeAll(pad_str);
            need -= @intCast(cpCount(pad_str));
        }
        const pad_bytes = try pad.toOwnedSlice();
        const trimmed = cpSlice(pad_bytes, 0, @intCast(target - cur));
        if (std.mem.eql(u8, name, "padStart")) return .{ .str = try std.mem.concat(e.alloc, u8, &.{ trimmed, s }) };
        return .{ .str = try std.mem.concat(e.alloc, u8, &.{ s, trimmed }) };
    }
    if (std.mem.eql(u8, name, "trim") or std.mem.eql(u8, name, "trimStart") or std.mem.eql(u8, name, "trimEnd")) {
        const ws = " \t\n\r\x0b\x0c\u{a0}\u{feff}";
        if (std.mem.eql(u8, name, "trimStart")) return .{ .str = std.mem.trimStart(u8, s, ws) };
        if (std.mem.eql(u8, name, "trimEnd")) return .{ .str = std.mem.trimEnd(u8, s, ws) };
        return .{ .str = std.mem.trim(u8, s, ws) };
    }
    if (std.mem.eql(u8, name, "split")) {
        return stringSplit(e, s, args);
    }
    if (std.mem.eql(u8, name, "replace") or std.mem.eql(u8, name, "replaceAll")) {
        return stringReplace(e, s, args, std.mem.eql(u8, name, "replaceAll"));
    }
    if (std.mem.eql(u8, name, "match")) {
        const pat = argAt(args, 0);
        if (pat == .obj and std.mem.eql(u8, pat.obj.kind_tag, "RegExp")) {
            const src = try getProperty(e, pat, "source");
            const fl = try getProperty(e, pat, "flags");
            const src_s = try toStringE(e, src);
            const fl_s = try toStringE(e, fl);
            const is_global = std.mem.indexOfScalar(u8, fl_s, 'g') != null;
            if (is_global) {
                var out: std.ArrayList(Value) = .empty;
                defer out.deinit(e.alloc);
                var pos: usize = 0;
                while (pos <= s.len) {
                    const m = (try regex.execFrom(e.alloc, src_s, fl_s, s, pos)) orelse break;
                    try out.append(e.alloc, .{ .str = m.groups[0] });
                    const idx = std.mem.indexOfPos(u8, s, pos, m.groups[0]) orelse pos;
                    pos = idx + m.groups[0].len;
                    if (m.groups[0].len == 0) pos += 1;
                }
                return .{ .obj = try e.makeArray(out.items) };
            }
            const m = (try regex.exec(e.alloc, src_s, fl_s, s)) orelse return .null;
            const arr = try e.makeArray(try strValues(e, m.groups));
            const idx = std.mem.indexOf(u8, s, m.groups[0]) orelse 0;
            try arr.props.put("index", .{ .num = @floatFromInt(idx) });
            try arr.props.put("input", .{ .str = s });
            return .{ .obj = arr };
        }
        const needle = try toStringE(e, pat);
        const found = std.mem.indexOf(u8, s, needle);
        if (found) |fb| {
            const arr = try e.makeArray(&.{.{ .str = needle }});
            try arr.props.put("index", .{ .num = @floatFromInt(fb) });
            try arr.props.put("input", .{ .str = s });
            return .{ .obj = arr };
        }
        return .null;
    }
    if (std.mem.eql(u8, name, "matchAll")) {
        const pat = argAt(args, 0);
        if (pat != .obj or !std.mem.eql(u8, pat.obj.kind_tag, "RegExp")) return e.typeError("matchAll requires RegExp");
        const src = try toStringE(e, try getProperty(e, pat, "source"));
        var fl = try toStringE(e, try getProperty(e, pat, "flags"));
        if (std.mem.indexOfScalar(u8, fl, 'g') == null) {
            fl = try std.mem.concat(e.alloc, u8, &.{ fl, "g" });
        }
        var out: std.ArrayList(Value) = .empty;
        defer out.deinit(e.alloc);
        var pos: usize = 0;
        while (pos <= s.len) {
            const m = (try regex.execFrom(e.alloc, src, fl, s, pos)) orelse break;
            const idx = std.mem.indexOfPos(u8, s, pos, m.groups[0]) orelse pos;
            const ma = try e.makeArray(try strValues(e, m.groups));
            try ma.props.put("index", .{ .num = @floatFromInt(idx) });
            try ma.props.put("input", .{ .str = s });
            try out.append(e.alloc, .{ .obj = ma });
            pos = idx + m.groups[0].len;
            if (m.groups[0].len == 0) pos += 1;
        }
        return makeIterator(e, out.items);
    }
    if (std.mem.eql(u8, name, "search")) {
        const pat = argAt(args, 0);
        if (pat == .obj and std.mem.eql(u8, pat.obj.kind_tag, "RegExp")) {
            const src = try toStringE(e, try getProperty(e, pat, "source"));
            const fl = try toStringE(e, try getProperty(e, pat, "flags"));
            const m = (try regex.exec(e.alloc, src, fl, s)) orelse return .{ .num = -1 };
            const idx = std.mem.indexOf(u8, s, m.groups[0]) orelse 0;
            return .{ .num = @floatFromInt(idx) };
        }
        const needle = try toStringE(e, pat);
        const found = std.mem.indexOf(u8, s, needle);
        return .{ .num = if (found) |fb| @floatFromInt(fb) else -1 };
    }
    if (std.mem.eql(u8, name, "localeCompare")) {
        const other = try toStringE(e, argAt(args, 0));
        const ord = std.mem.order(u8, s, other);
        return .{ .num = if (ord == .lt) -1 else if (ord == .gt) 1 else 0 };
    }
    if (std.mem.eql(u8, name, "toLowerCase") or std.mem.eql(u8, name, "toLocaleLowerCase")) {
        const copy = try e.alloc.dupe(u8, s);
        _ = std.ascii.lowerString(copy, copy);
        return .{ .str = copy };
    }
    if (std.mem.eql(u8, name, "toUpperCase") or std.mem.eql(u8, name, "toLocaleUpperCase")) {
        const copy = try e.alloc.dupe(u8, s);
        _ = std.ascii.upperString(copy, copy);
        return .{ .str = copy };
    }
    if (std.mem.eql(u8, name, "normalize")) return .{ .str = s };
    if (std.mem.eql(u8, name, "concat")) {
        var out: std.Io.Writer.Allocating = .init(e.alloc);
        try out.writer.writeAll(s);
        for (args) |a| try out.writer.writeAll(try toStringE(e, a));
        return .{ .str = try out.toOwnedSlice() };
    }
    return .undefined;
}
fn stringSplit(e: *Engine, s: []const u8, args: []const Value) Error!Value {
    const sep_val = argAt(args, 0);
    var limit: usize = std.math.maxInt(usize);
    if (args.len > 1 and argAt(args, 1) != .undefined) {
        const ln = try toNumber(e, argAt(args, 1));
        if (!std.math.isNan(ln) and ln >= 0) limit = @intFromFloat(ln);
    }
    var out: std.ArrayList(Value) = .empty;
    defer out.deinit(e.alloc);
    if (sep_val == .undefined) {
        if (limit > 0) try out.append(e.alloc, .{ .str = s });
        return .{ .obj = try e.makeArray(out.items) };
    }
    if (sep_val == .obj and std.mem.eql(u8, sep_val.obj.kind_tag, "RegExp")) {
        const src = try toStringE(e, try getProperty(e, sep_val, "source"));
        const fl = try toStringE(e, try getProperty(e, sep_val, "flags"));
        var pos: usize = 0;
        while (out.items.len < limit) {
            const m = (try regex.execFrom(e.alloc, src, fl, s, pos)) orelse break;
            const idx = std.mem.indexOfPos(u8, s, pos, m.groups[0]) orelse break;
            try out.append(e.alloc, .{ .str = s[pos..idx] });
            pos = idx + m.groups[0].len;
            if (m.groups[0].len == 0) {
                if (pos >= s.len) break;
                const adv = cpAt(s, cpCount(s[0..pos])) orelse break;
                pos += adv.len;
                try out.append(e.alloc, .{ .str = adv });
            }
            if (pos > s.len) break;
        }
        if (out.items.len < limit) try out.append(e.alloc, .{ .str = s[@min(pos, s.len)..] });
        return .{ .obj = try e.makeArray(out.items) };
    }
    const sep = try toStringE(e, sep_val);
    if (sep.len == 0) {
        var idx: usize = 0;
        while (idx < s.len and out.items.len < limit) {
            const len = std.unicode.utf8ByteSequenceLength(s[idx]) catch @as(usize, 1);
            try out.append(e.alloc, .{ .str = s[idx .. idx + len] });
            idx += len;
        }
        return .{ .obj = try e.makeArray(out.items) };
    }
    var start: usize = 0;
    while (true) {
        if (out.items.len >= limit) break;
        const found = std.mem.indexOfPos(u8, s, start, sep);
        if (found) |f| {
            try out.append(e.alloc, .{ .str = s[start..f] });
            start = f + sep.len;
            if (start > s.len) break;
            continue;
        }
        try out.append(e.alloc, .{ .str = s[start..] });
        break;
    }
    return .{ .obj = try e.makeArray(out.items) };
}
fn substitution(e: *Engine, template: []const u8, whole: []const u8, groups: []const []const u8, matched: []const u8, before: []const u8, after: []const u8) Error![]const u8 {
    _ = matched;
    var out: std.Io.Writer.Allocating = .init(e.alloc);
    const w = &out.writer;
    var i: usize = 0;
    while (i < template.len) {
        if (template[i] == '$' and i + 1 < template.len) {
            const n = template[i + 1];
            if (n == '$') {
                try w.writeByte('$');
                i += 2;
                continue;
            }
            if (n == '&') {
                try w.writeAll(whole);
                i += 2;
                continue;
            }
            if (n == '`') {
                try w.writeAll(before);
                i += 2;
                continue;
            }
            if (n == '\'') {
                try w.writeAll(after);
                i += 2;
                continue;
            }
            if (std.ascii.isDigit(n)) {
                var num: usize = n - '0';
                var consumed: usize = 2;
                if (i + 2 < template.len and std.ascii.isDigit(template[i + 2])) {
                    const two = num * 10 + (template[i + 2] - '0');
                    if (two < groups.len) {
                        num = two;
                        consumed = 3;
                    }
                }
                if (num < groups.len) try w.writeAll(groups[num]) else try w.writeAll(template[i .. i + consumed]);
                i += consumed;
                continue;
            }
        }
        try w.writeByte(template[i]);
        i += 1;
    }
    return out.toOwnedSlice();
}
fn stringReplace(e: *Engine, s: []const u8, args: []const Value, all: bool) Error!Value {
    const pat = argAt(args, 0);
    const repl = argAt(args, 1);
    if (pat == .obj and std.mem.eql(u8, pat.obj.kind_tag, "RegExp")) {
        const src = try toStringE(e, try getProperty(e, pat, "source"));
        var fl = try toStringE(e, try getProperty(e, pat, "flags"));
        const is_global = std.mem.indexOfScalar(u8, fl, 'g') != null;
        if (all and !is_global) fl = try std.mem.concat(e.alloc, u8, &.{ fl, "g" });
        var out: std.Io.Writer.Allocating = .init(e.alloc);
        const w = &out.writer;
        var pos: usize = 0;
        var replaced_any = false;
        while (pos <= s.len) {
            const m = (try regex.execFrom(e.alloc, src, fl, s, pos)) orelse break;
            const idx = std.mem.indexOfPos(u8, s, pos, m.groups[0]) orelse break;
            try w.writeAll(s[pos..idx]);
            if (isCallable(repl)) {
                var call_args: std.ArrayList(Value) = .empty;
                defer call_args.deinit(e.alloc);
                try call_args.append(e.alloc, .{ .str = m.groups[0] });
                for (m.groups[1..]) |g| try call_args.append(e.alloc, .{ .str = g });
                try call_args.append(e.alloc, .{ .num = @floatFromInt(idx) });
                try call_args.append(e.alloc, .{ .str = s });
                const r = try callValue(e, repl, .undefined, call_args.items);
                try w.writeAll(try toStringE(e, r));
            } else {
                const tmpl = try toStringE(e, repl);
                try w.writeAll(try substitution(e, tmpl, m.groups[0], m.groups, m.groups[0], s[0..idx], s[idx + m.groups[0].len ..]));
            }
            replaced_any = true;
            pos = idx + m.groups[0].len;
            if (m.groups[0].len == 0) {
                if (pos < s.len) {
                    const adv = cpAt(s, cpCount(s[0..pos])) orelse "";
                    try w.writeAll(adv);
                    pos += adv.len;
                } else break;
            }
            if (!all and !is_global) break;
            if (!is_global and !all) break;
        }
        if (!replaced_any) return .{ .str = s };
        try w.writeAll(s[pos..]);
        return .{ .str = try out.toOwnedSlice() };
    }
    const needle = try toStringE(e, pat);
    const idx = std.mem.indexOf(u8, s, needle) orelse return .{ .str = s };
    var out: std.Io.Writer.Allocating = .init(e.alloc);
    const w = &out.writer;
    if (needle.len == 0) {
        if (isCallable(repl)) {
            const r = try callValue(e, repl, .undefined, &.{ .{ .str = "" }, .{ .num = 0 }, .{ .str = s } });
            try w.writeAll(try toStringE(e, r));
            try w.writeAll(s);
            return .{ .str = try out.toOwnedSlice() };
        }
    }
    if (!all) {
        try w.writeAll(s[0..idx]);
        if (isCallable(repl)) {
            const r = try callValue(e, repl, .undefined, &.{ .{ .str = needle }, .{ .num = @floatFromInt(idx) }, .{ .str = s } });
            try w.writeAll(try toStringE(e, r));
        } else {
            const tmpl = try toStringE(e, repl);
            try w.writeAll(try substitution(e, tmpl, needle, &.{needle}, needle, s[0..idx], s[idx + needle.len ..]));
        }
        try w.writeAll(s[idx + needle.len ..]);
        return .{ .str = try out.toOwnedSlice() };
    }
    var pos: usize = 0;
    while (pos <= s.len) {
        const found = std.mem.indexOfPos(u8, s, pos, needle) orelse break;
        try w.writeAll(s[pos..found]);
        if (isCallable(repl)) {
            const r = try callValue(e, repl, .undefined, &.{ .{ .str = needle }, .{ .num = @floatFromInt(found) }, .{ .str = s } });
            try w.writeAll(try toStringE(e, r));
        } else {
            const tmpl = try toStringE(e, repl);
            try w.writeAll(try substitution(e, tmpl, needle, &.{needle}, needle, s[0..found], s[found + needle.len ..]));
        }
        pos = found + needle.len;
        if (needle.len == 0) {
            if (pos < s.len) {
                const adv = cpAt(s, cpCount(s[0..pos])) orelse "";
                try w.writeAll(adv);
                pos += adv.len;
            } else break;
        }
    }
    try w.writeAll(s[pos..]);
    return .{ .str = try out.toOwnedSlice() };
}
fn numberMethod(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    var n: f64 = 0;
    if (this == .obj and std.mem.eql(u8, this.obj.kind_tag, "Number")) n = this.obj.num_val else if (this == .num) n = this.num else n = try toNumber(e, this);
    if (std.mem.eql(u8, name, "toString")) {
        if (args.len > 0 and argAt(args, 0) != .undefined) {
            const radix = try toNumber(e, argAt(args, 0));
            if (radix != 10) return .{ .str = try formatRadix(e, n, @intFromFloat(radix)) };
        }
        return .{ .str = try numToString(e, n) };
    }
    if (std.mem.eql(u8, name, "valueOf")) return .{ .num = n };
    if (std.mem.eql(u8, name, "toFixed")) {
        var digits: usize = 2;
        if (args.len > 0 and argAt(args, 0) != .undefined) {
            const d = try toNumber(e, argAt(args, 0));
            if (d < 0 or d > 100) return e.rangeError("toFixed digits out of range");
            digits = @intFromFloat(d);
        }
        return .{ .str = try formatFixed(e, n, digits) };
    }
    if (std.mem.eql(u8, name, "toPrecision")) {
        const prec = try toNumber(e, argAt(args, 0));
        if (prec <= 0 or prec > 100) return e.rangeError("toPrecision out of range");
        return .{ .str = try formatExponential(e, n, @as(usize, @intFromFloat(prec)) - 1) };
    }
    if (std.mem.eql(u8, name, "toExponential")) {
        var digits: usize = 0;
        if (args.len > 0 and argAt(args, 0) != .undefined) digits = @intFromFloat(try toNumber(e, argAt(args, 0)));
        return .{ .str = try formatExponential(e, n, digits) };
    }
    return .undefined;
}
fn formatFixed(e: *Engine, n: f64, digits: usize) Error![]const u8 {
    if (std.math.isNan(n)) return "NaN";
    if (std.math.isInf(n)) return if (n > 0) "Infinity" else "-Infinity";
    const scale = std.math.pow(f64, 10, @floatFromInt(digits));
    const rounded = @round(n * scale) / scale;
    const base = try numToString(e, rounded);
    if (digits == 0) return base;
    if (std.mem.indexOfScalar(u8, base, 'e') != null or std.mem.indexOfScalar(u8, base, 'E') != null) return base;
    const dot = std.mem.indexOfScalar(u8, base, '.');
    var out: std.Io.Writer.Allocating = .init(e.alloc);
    if (dot == null) {
        try out.writer.writeAll(base);
        try out.writer.writeByte('.');
        var i: usize = 0;
        while (i < digits) : (i += 1) try out.writer.writeByte('0');
        return out.toOwnedSlice();
    }
    const d = dot.?;
    const frac = base[d + 1 ..];
    try out.writer.writeAll(base[0 .. d + 1]);
    try out.writer.writeAll(frac[0..@min(frac.len, digits)]);
    var i: usize = @min(frac.len, digits);
    while (i < digits) : (i += 1) try out.writer.writeByte('0');
    return out.toOwnedSlice();
}
fn formatExponential(e: *Engine, n: f64, digits: usize) Error![]const u8 {
    if (std.math.isNan(n)) return "NaN";
    if (std.math.isInf(n)) return if (n > 0) "Infinity" else "-Infinity";
    if (n == 0) {
        var out: std.Io.Writer.Allocating = .init(e.alloc);
        try out.writer.writeByte('0');
        if (digits > 0) {
            try out.writer.writeByte('.');
            var i: usize = 0;
            while (i < digits) : (i += 1) try out.writer.writeByte('0');
        }
        try out.writer.writeAll("e+0");
        return out.toOwnedSlice();
    }
    var exp: i64 = @intFromFloat(@floor(std.math.log10(@abs(n))));
    var mant = n / std.math.pow(f64, 10, @floatFromInt(exp));
    if (@abs(mant) >= 10) {
        exp += 1;
        mant /= 10;
    }
    const mant_str = try formatFixed(e, mant, digits);
    const sign: []const u8 = if (exp >= 0) "+" else "-";
    const exp_abs: u64 = if (exp >= 0) @intCast(exp) else @intCast(-exp);
    return std.mem.concat(e.alloc, u8, &.{ mant_str, "e", sign, try std.fmt.allocPrint(e.alloc, "{d}", .{exp_abs}) });
}
fn formatRadix(e: *Engine, n_in: f64, radix: i64) Error![]const u8 {
    if (radix < 2 or radix > 36) return e.rangeError("Radix out of range");
    if (std.math.isNan(n_in)) return "NaN";
    if (std.math.isInf(n_in)) return if (n_in > 0) "Infinity" else "-Infinity";
    var n = n_in;
    const neg = n < 0;
    if (neg) n = -n;
    const int_part: u64 = @intFromFloat(@floor(n));
    var frac = n - @floor(n);
    var out: std.Io.Writer.Allocating = .init(e.alloc);
    const w = &out.writer;
    if (neg) try w.writeByte('-');
    if (int_part == 0) try w.writeByte('0') else {
        var rev: std.ArrayList(u8) = .empty;
        defer rev.deinit(e.alloc);
        var v = int_part;
        while (v > 0) {
            const d: u64 = v % @as(u64, @intCast(radix));
            try rev.append(e.alloc, @intCast(if (d < 10) '0' + d else 'a' + d - 10));
            v /= @as(u64, @intCast(radix));
        }
        var i = rev.items.len;
        while (i > 0) {
            i -= 1;
            try w.writeByte(rev.items[i]);
        }
    }
    if (frac > 0) {
        try w.writeByte('.');
        var k: usize = 0;
        while (k < 16 and frac > 0) : (k += 1) {
            frac *= @floatFromInt(radix);
            const d: u64 = @intFromFloat(@floor(frac));
            try w.writeByte(@intCast(if (d < 10) '0' + d else 'a' + d - 10));
            frac -= @floor(frac);
        }
    }
    return out.toOwnedSlice();
}
fn boolMethod(e: *Engine, func: *Object, this: Value, _: []const Value) Error!Value {
    _ = e;
    const name = func.func.?.name;
    var b = false;
    if (this == .obj and std.mem.eql(u8, this.obj.kind_tag, "Boolean")) {
        const bv = this.obj.props.get("__bool") orelse Value{ .bool = false };
        b = bv == .bool and bv.bool;
    } else if (this == .bool) b = this.bool;
    if (std.mem.eql(u8, name, "toString")) return .{ .str = if (b) "true" else "false" };
    return .{ .bool = b };
}
fn errorToStringNative(e: *Engine, _: *Object, this: Value, _: []const Value) Error!Value {
    if (this == .obj) {
        const nm = try getProperty(e, this, "name");
        const msg = try getProperty(e, this, "message");
        const ns = try toStringE(e, nm);
        const ms = try toStringE(e, msg);
        if (ms.len == 0) return .{ .str = ns };
        return .{ .str = try std.fmt.allocPrint(e.alloc, "{s}: {s}", .{ ns, ms }) };
    }
    return .{ .str = try toStringE(e, this) };
}
fn promiseThenNative(e: *Engine, _: *Object, this: Value, args: []const Value) Error!Value {
    if (this != .obj or !std.mem.eql(u8, this.obj.kind_tag, "Promise")) return e.typeError("Promise then called on non-promise");
    return thenPromise(e, this.obj, argAt(args, 0), argAt(args, 1));
}
fn promiseCatchNative(e: *Engine, _: *Object, this: Value, args: []const Value) Error!Value {
    if (this != .obj or !std.mem.eql(u8, this.obj.kind_tag, "Promise")) return e.typeError("Promise catch called on non-promise");
    return thenPromise(e, this.obj, .undefined, argAt(args, 0));
}
fn promiseFinallyNative(e: *Engine, _: *Object, this: Value, args: []const Value) Error!Value {
    if (this != .obj or !std.mem.eql(u8, this.obj.kind_tag, "Promise")) return e.typeError("Promise finally called on non-promise");
    const cb = argAt(args, 0);
    const derived = try makePromiseObject(e);
    const kind = this.obj.promise_state;
    const val = this.obj.promise_value;
    if (kind == .pending) {
        if (this.obj.list) |l| {
            const pair_f = try e.makeNative("__finally_f", 1, finallyNative);
            try pair_f.props.put("__derived", .{ .obj = derived });
            try pair_f.props.put("__cb", cb);
            const pair_r = try e.makeNative("__finally_r", 1, finallyNative);
            try pair_r.props.put("__derived", .{ .obj = derived });
            try pair_r.props.put("__cb", cb);
            try pair_r.props.put("__is_reject", .{ .bool = true });
            const pair = try e.makeArray(&.{ .{ .obj = pair_f }, .{ .obj = pair_r }, .{ .obj = derived } });
            try l.append(e.alloc, .{ .obj = pair });
        }
        return .{ .obj = derived };
    }
    if (isCallable(cb)) _ = try callValue(e, cb, .undefined, &.{});
    if (kind == .fulfilled) resolvePromise(e, derived, val) else rejectPromise(e, derived, val);
    return .{ .obj = derived };
}
fn finallyNative(e: *Engine, func: *Object, _: Value, args: []const Value) Error!Value {
    const derived = func.props.get("__derived") orelse return .undefined;
    const cb = func.props.get("__cb") orelse Value.undefined;
    const is_rej = func.props.get("__is_reject") orelse Value{ .bool = false };
    if (isCallable(cb)) _ = callValue(e, cb, .undefined, &.{}) catch {};
    if (derived == .obj) {
        const v = argAt(args, 0);
        if (is_rej == .bool and is_rej.bool) rejectPromise(e, derived.obj, v) else resolvePromise(e, derived.obj, v);
    }
    return .undefined;
}
const Civil = struct { y: i64, m: u32, d: u32 };
fn daysFromCivil(y_in: i64, m_in: u32, d_in: u32) i64 {
    var y = y_in;
    if (m_in <= 2) y -= 1;
    const era = @divFloor(y, 400);
    const yoe: i64 = y - era * 400;
    const mp: i64 = @intCast(if (m_in > 2) m_in - 3 else m_in + 9);
    const doy: i64 = @divFloor(153 * mp + 2, 5) + @as(i64, @intCast(d_in)) - 1;
    const doe: i64 = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}
fn civilFromDays(z_in: i64) Civil {
    const z = z_in + 719468;
    const era = @divFloor(z, 146097);
    const doe: i64 = z - era * 146097;
    const yoe: i64 = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    var y: i64 = yoe + era * 400;
    const doy: i64 = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp: i64 = @divFloor(5 * doy + 2, 153);
    const d: u32 = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1);
    const m: u32 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    if (m <= 2) y += 1;
    return .{ .y = y, .m = m, .d = d };
}
fn dateParts(ms: f64) struct { civil: Civil, hh: u32, mm: u32, ss: u32, ms: u32, weekday: u32 } {
    var total: i64 = @intFromFloat(@floor(ms));
    const days = @divFloor(total, 86400000);
    total -= days * 86400000;
    const civil = civilFromDays(days);
    const hh: u32 = @intCast(@divFloor(total, 3600000));
    total -= @as(i64, hh) * 3600000;
    const mm: u32 = @intCast(@divFloor(total, 60000));
    total -= @as(i64, mm) * 60000;
    const ss: u32 = @intCast(@divFloor(total, 1000));
    const rem: u32 = @intCast(total - @as(i64, ss) * 1000);
    const wd_raw = @mod(days + 4, 7);
    return .{ .civil = civil, .hh = hh, .mm = mm, .ss = ss, .ms = rem, .weekday = @intCast(wd_raw) };
}
fn dateToString(e: *Engine, ms: f64) Error![]const u8 {
    if (std.math.isNan(ms)) return "Invalid Date";
    const p = dateParts(ms);
    const wd_names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    const mo_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    return std.fmt.allocPrint(e.alloc, "{s} {s} {d:0>2} {d} {d:0>2}:{d:0>2}:{d:0>2} GMT+0000 (UTC)", .{
        wd_names[p.weekday], mo_names[p.civil.m - 1], p.civil.d, p.civil.y, p.hh, p.mm, p.ss,
    });
}
fn dateMethod(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    if (this != .obj or !std.mem.eql(u8, this.obj.kind_tag, "Date")) return e.typeError("this is not a Date object");
    const obj = this.obj;
    var ms = obj.num_val;
    const p = dateParts(ms);
    if (std.mem.eql(u8, name, "getTime") or std.mem.eql(u8, name, "valueOf")) return .{ .num = ms };
    if (std.mem.eql(u8, name, "setTime")) {
        ms = try toNumber(e, argAt(args, 0));
        obj.num_val = ms;
        return .{ .num = ms };
    }
    if (std.mem.eql(u8, name, "getFullYear") or std.mem.eql(u8, name, "getUTCFullYear")) return .{ .num = @floatFromInt(p.civil.y) };
    if (std.mem.eql(u8, name, "getYear")) return .{ .num = @floatFromInt(p.civil.y - 1900) };
    if (std.mem.eql(u8, name, "getMonth") or std.mem.eql(u8, name, "getUTCMonth")) return .{ .num = @floatFromInt(p.civil.m - 1) };
    if (std.mem.eql(u8, name, "getDate") or std.mem.eql(u8, name, "getUTCDate")) return .{ .num = @floatFromInt(p.civil.d) };
    if (std.mem.eql(u8, name, "getDay") or std.mem.eql(u8, name, "getUTCDay")) return .{ .num = @floatFromInt(p.weekday) };
    if (std.mem.eql(u8, name, "getHours") or std.mem.eql(u8, name, "getUTCHours")) return .{ .num = @floatFromInt(p.hh) };
    if (std.mem.eql(u8, name, "getMinutes") or std.mem.eql(u8, name, "getUTCMinutes")) return .{ .num = @floatFromInt(p.mm) };
    if (std.mem.eql(u8, name, "getSeconds") or std.mem.eql(u8, name, "getUTCSeconds")) return .{ .num = @as(f64, @floatFromInt(@as(i64, p.ss))) };
    if (std.mem.eql(u8, name, "getMilliseconds") or std.mem.eql(u8, name, "getUTCMilliseconds")) return .{ .num = @as(f64, @floatFromInt(@as(i64, p.ms))) };
    if (std.mem.eql(u8, name, "getTimezoneOffset")) return .{ .num = 0 };
    if (std.mem.startsWith(u8, name, "set")) {
        const day_start = daysFromCivil(p.civil.y, p.civil.m, p.civil.d);
        var base_ms: f64 = @floatFromInt(day_start * 86400000 + @as(i64, p.hh) * 3600000 + @as(i64, p.mm) * 60000 + @as(i64, p.ss) * 1000 + p.ms);
        if (std.mem.eql(u8, name, "setFullYear")) {
            const y = try toNumber(e, argAt(args, 0));
            const mo = if (args.len > 1) try toNumber(e, argAt(args, 1)) else @as(f64, @floatFromInt(@as(i64, p.civil.m) - 1));
            const d = if (args.len > 2) try toNumber(e, argAt(args, 2)) else @as(f64, @floatFromInt(@as(i64, p.civil.d)));
            base_ms = @as(f64, @floatFromInt(daysFromCivil(@intFromFloat(y), @intCast(@as(i64, @intFromFloat(mo)) + 1), @intFromFloat(d)) * 86400000)) + @as(f64, @floatFromInt(p.hh * 3600000 + p.mm * 60000 + p.ss * 1000 + p.ms));
        } else if (std.mem.eql(u8, name, "setMonth")) {
            const mo = try toNumber(e, argAt(args, 0));
            const d = if (args.len > 1) try toNumber(e, argAt(args, 1)) else @as(f64, @floatFromInt(@as(i64, p.civil.d)));
            base_ms = @as(f64, @floatFromInt(daysFromCivil(p.civil.y, @intCast(@as(i64, @intFromFloat(mo)) + 1), @intFromFloat(d)) * 86400000)) + @as(f64, @floatFromInt(p.hh * 3600000 + p.mm * 60000 + p.ss * 1000 + p.ms));
        } else if (std.mem.eql(u8, name, "setDate")) {
            const d = try toNumber(e, argAt(args, 0));
            base_ms = @as(f64, @floatFromInt(daysFromCivil(p.civil.y, p.civil.m, @intFromFloat(d)) * 86400000)) + @as(f64, @floatFromInt(p.hh * 3600000 + p.mm * 60000 + p.ss * 1000 + p.ms));
        } else if (std.mem.eql(u8, name, "setHours")) {
            base_ms = @as(f64, @floatFromInt(day_start * 86400000)) + (try toNumber(e, argAt(args, 0))) * 3600000 +
                (if (args.len > 1) try toNumber(e, argAt(args, 1)) else @as(f64, @floatFromInt(@as(i64, p.mm)))) * 60000 +
                (if (args.len > 2) try toNumber(e, argAt(args, 2)) else @as(f64, @floatFromInt(@as(i64, p.ss)))) * 1000 +
                (if (args.len > 3) try toNumber(e, argAt(args, 3)) else @as(f64, @floatFromInt(@as(i64, p.ms))));
        } else if (std.mem.eql(u8, name, "setMinutes")) {
            base_ms = @as(f64, @floatFromInt(day_start * 86400000 + @as(i64, p.hh) * 3600000)) + (try toNumber(e, argAt(args, 0))) * 60000 +
                (if (args.len > 1) try toNumber(e, argAt(args, 1)) else @as(f64, @floatFromInt(@as(i64, p.ss)))) * 1000 +
                (if (args.len > 2) try toNumber(e, argAt(args, 2)) else @as(f64, @floatFromInt(@as(i64, p.ms))));
        } else if (std.mem.eql(u8, name, "setSeconds")) {
            base_ms = @as(f64, @floatFromInt(day_start * 86400000 + @as(i64, p.hh) * 3600000 + @as(i64, p.mm) * 60000)) + (try toNumber(e, argAt(args, 0))) * 1000 +
                (if (args.len > 1) try toNumber(e, argAt(args, 1)) else @as(f64, @floatFromInt(@as(i64, p.ms))));
        } else if (std.mem.eql(u8, name, "setMilliseconds")) {
            base_ms = @as(f64, @floatFromInt(day_start * 86400000 + @as(i64, p.hh) * 3600000 + @as(i64, p.mm) * 60000 + @as(i64, p.ss) * 1000)) + (try toNumber(e, argAt(args, 0)));
        }
        obj.num_val = base_ms;
        return .{ .num = base_ms };
    }
    if (std.mem.eql(u8, name, "toISOString")) {
        if (std.math.isNan(ms)) return e.rangeError("Invalid time value");
        return .{ .str = try std.fmt.allocPrint(e.alloc, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{ p.civil.y, p.civil.m, p.civil.d, p.hh, p.mm, p.ss, p.ms }) };
    }
    if (std.mem.eql(u8, name, "toString") or std.mem.eql(u8, name, "toLocaleString") or std.mem.eql(u8, name, "toLocaleDateString") or std.mem.eql(u8, name, "toLocaleTimeString")) {
        return .{ .str = try dateToString(e, ms) };
    }
    if (std.mem.eql(u8, name, "toDateString")) {
        if (std.math.isNan(ms)) return .{ .str = "Invalid Date" };
        const wd_names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
        const mo_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
        return .{ .str = try std.fmt.allocPrint(e.alloc, "{s} {s} {d:0>2} {d}", .{ wd_names[p.weekday], mo_names[p.civil.m - 1], p.civil.d, p.civil.y }) };
    }
    if (std.mem.eql(u8, name, "toUTCString")) {
        if (std.math.isNan(ms)) return .{ .str = "Invalid Date" };
        const wd_names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
        const mo_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
        return .{ .str = try std.fmt.allocPrint(e.alloc, "{s}, {d:0>2} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{ wd_names[p.weekday], p.civil.d, mo_names[p.civil.m - 1], p.civil.y, p.hh, p.mm, p.ss }) };
    }
    if (std.mem.eql(u8, name, "toJSON")) {
        if (std.math.isNan(ms)) return .null;
        const iso = try callValue(e, try getProperty(e, this, "toISOString"), this, &.{});
        return iso;
    }
    return .undefined;
}
fn parseDateString(s: []const u8) ?f64 {
    var nums: [7]i64 = .{ 1970, 1, 1, 0, 0, 0, 0 };
    var idx: usize = 0;
    var i: usize = 0;
    var cur: i64 = 0;
    var in_num = false;
    var neg = false;
    var groups: std.ArrayList(i64) = .empty;
    defer groups.deinit(std.heap.page_allocator);
    while (i <= s.len) {
        const c: u8 = if (i < s.len) s[i] else ',';
        if (std.ascii.isDigit(c)) {
            in_num = true;
            cur = cur * 10 + (c - '0');
        } else {
            if (in_num) {
                if (neg) cur = -cur;
                groups.append(std.heap.page_allocator, cur) catch return null;
                cur = 0;
                in_num = false;
                neg = false;
                idx += 1;
                if (idx >= 7) {
                    if (c == '.') {}
                }
            }
            if (c == '-' and groups.items.len == 0) neg = true;
            if (c == ',' or c == 'T' or c == ' ') {
                if (groups.items.len >= 3 and groups.items.len < 6) {}
            }
        }
        i += 1;
    }
    if (groups.items.len < 3) return null;
    for (0..@min(7, groups.items.len)) |k| nums[k] = groups.items[k];
    if (groups.items.len >= 7) {
        const frac = groups.items[6];
        var f = frac;
        var digits: usize = 1;
        var tmp = frac;
        while (tmp >= 10) {
            tmp = @divTrunc(tmp, 10);
            digits += 1;
        }
        while (digits < 3) : (digits += 1) f *= 10;
        while (digits > 3) : (digits -= 1) f = @divTrunc(f, 10);
        nums[6] = f;
    }
    const days = daysFromCivil(nums[0], @intCast(nums[1]), @intCast(nums[2]));
    const ms: f64 = @floatFromInt(days * 86400000 + nums[3] * 3600000 + nums[4] * 60000 + nums[5] * 1000 + nums[6]);
    return ms;
}
fn regexpMethod(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    if (this != .obj or !std.mem.eql(u8, this.obj.kind_tag, "RegExp")) return e.typeError("RegExp method called on non-RegExp");
    const src = try toStringE(e, try getProperty(e, this, "source"));
    const fl = try toStringE(e, try getProperty(e, this, "flags"));
    if (std.mem.eql(u8, name, "toString")) return .{ .str = try std.fmt.allocPrint(e.alloc, "/{s}/{s}", .{ src, fl }) };
    const input = try toStringE(e, argAt(args, 0));
    const is_global = std.mem.indexOfScalar(u8, fl, 'g') != null;
    const is_sticky = std.mem.indexOfScalar(u8, fl, 'y') != null;
    var start_byte: usize = 0;
    if (is_global or is_sticky) {
        const li = try getProperty(e, this, "lastIndex");
        const ln = try toNumber(e, li);
        if (ln > 0) start_byte = @intFromFloat(ln);
    }
    const m = (try regex.execFrom(e.alloc, src, fl, input, start_byte)) orelse {
        if (is_global or is_sticky) try setProperty(e, this, "lastIndex", .{ .num = 0 });
        if (std.mem.eql(u8, name, "test")) return .{ .bool = false };
        return .null;
    };
    const idx = std.mem.indexOfPos(u8, input, start_byte, m.groups[0]) orelse start_byte;
    if (is_sticky and idx != start_byte) {
        try setProperty(e, this, "lastIndex", .{ .num = 0 });
        if (std.mem.eql(u8, name, "test")) return .{ .bool = false };
        return .null;
    }
    if (is_global or is_sticky) {
        try setProperty(e, this, "lastIndex", .{ .num = @floatFromInt(idx + m.groups[0].len) });
    }
    if (std.mem.eql(u8, name, "test")) return .{ .bool = true };
    const arr = try e.makeArray(try strValues(e, m.groups));
    try arr.props.put("index", .{ .num = @floatFromInt(idx) });
    try arr.props.put("input", .{ .str = input });
    const groups_arr = try e.makeArray(try strValues(e, m.groups[1..]));
    try arr.props.put("groups", .{ .obj = groups_arr });
    return .{ .obj = arr };
}
fn mapIndexOf(list: []const Value, key: Value) ?usize {
    var i: usize = 0;
    while (i + 1 < list.len) : (i += 2) {
        if (sameValueZero(list[i], key)) return i / 2;
    }
    return null;
}
fn mapMethod(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    if (this != .obj) return e.typeError("Map method called on non-object");
    const list = try ensureList(e, this.obj);
    if (std.mem.eql(u8, name, "get")) {
        if (mapIndexOf(list.items, argAt(args, 0))) |ix| return list.items[ix * 2 + 1];
        return .undefined;
    }
    if (std.mem.eql(u8, name, "set")) {
        const k = argAt(args, 0);
        const v = argAt(args, 1);
        if (mapIndexOf(list.items, k)) |ix| {
            list.items[ix * 2 + 1] = v;
        } else {
            try list.append(e.alloc, k);
            try list.append(e.alloc, v);
        }
        return this;
    }
    if (std.mem.eql(u8, name, "has")) return .{ .bool = mapIndexOf(list.items, argAt(args, 0)) != null };
    if (std.mem.eql(u8, name, "delete")) {
        if (mapIndexOf(list.items, argAt(args, 0))) |ix| {
            _ = list.orderedRemove(ix * 2);
            _ = list.orderedRemove(ix * 2);
            return .{ .bool = true };
        }
        return .{ .bool = false };
    }
    if (std.mem.eql(u8, name, "clear")) {
        list.clearRetainingCapacity();
        return .undefined;
    }
    if (std.mem.eql(u8, name, "forEach")) {
        const cb = argAt(args, 0);
        if (!isCallable(cb)) return e.typeError("callback is not a function");
        var i: usize = 0;
        while (i + 1 < list.items.len) : (i += 2) {
            _ = try callValue(e, cb, argAt(args, 1), &.{ list.items[i + 1], list.items[i], this });
            if (i + 1 >= list.items.len) break;
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "keys") or std.mem.eql(u8, name, "values") or std.mem.eql(u8, name, "entries")) {
        var vals: std.ArrayList(Value) = .empty;
        defer vals.deinit(e.alloc);
        var i: usize = 0;
        while (i + 1 < list.items.len) : (i += 2) {
            if (std.mem.eql(u8, name, "keys")) try vals.append(e.alloc, list.items[i]) else if (std.mem.eql(u8, name, "values")) try vals.append(e.alloc, list.items[i + 1]) else try vals.append(e.alloc, .{ .obj = try e.makeArray(&.{ list.items[i], list.items[i + 1] }) });
        }
        return makeIterator(e, vals.items);
    }
    return .undefined;
}
fn setMethod(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    if (this != .obj) return e.typeError("Set method called on non-object");
    const list = try ensureList(e, this.obj);
    const hasVal = struct {
        fn f(items: []const Value, v: Value) bool {
            for (items) |x| if (sameValueZero(x, v)) return true;
            return false;
        }
    }.f;
    if (std.mem.eql(u8, name, "add")) {
        var v = argAt(args, 0);
        if (v == .num and v.num == 0) v = .{ .num = 0 };
        if (!hasVal(list.items, v)) try list.append(e.alloc, v);
        return this;
    }
    if (std.mem.eql(u8, name, "has")) return .{ .bool = hasVal(list.items, argAt(args, 0)) };
    if (std.mem.eql(u8, name, "delete")) {
        for (list.items, 0..) |x, i| {
            if (sameValueZero(x, argAt(args, 0))) {
                _ = list.orderedRemove(i);
                return .{ .bool = true };
            }
        }
        return .{ .bool = false };
    }
    if (std.mem.eql(u8, name, "clear")) {
        list.clearRetainingCapacity();
        return .undefined;
    }
    if (std.mem.eql(u8, name, "forEach")) {
        const cb = argAt(args, 0);
        if (!isCallable(cb)) return e.typeError("callback is not a function");
        for (list.items) |x| _ = try callValue(e, cb, argAt(args, 1), &.{ x, x, this });
        return .undefined;
    }
    if (std.mem.eql(u8, name, "values") or std.mem.eql(u8, name, "keys") or std.mem.eql(u8, name, "entries")) {
        var vals: std.ArrayList(Value) = .empty;
        defer vals.deinit(e.alloc);
        for (list.items) |x| {
            if (std.mem.eql(u8, name, "entries")) try vals.append(e.alloc, .{ .obj = try e.makeArray(&.{ x, x }) }) else try vals.append(e.alloc, x);
        }
        return makeIterator(e, vals.items);
    }
    return .undefined;
}
fn mapEntriesIterator(e: *Engine, _: *Object, this: Value, _: []const Value) Error!Value {
    return mapMethod(e, try getFuncNamed(e, "entries"), this, &.{});
}
fn setValuesIterator(e: *Engine, _: *Object, this: Value, _: []const Value) Error!Value {
    return setMethod(e, try getFuncNamed(e, "values"), this, &.{});
}
fn getFuncNamed(e: *Engine, name: []const u8) Error!*Object {
    const f = try e.makeNative(name, 0, noopNative);
    return f;
}
const chunk_marker_b3 = 0;

fn freshThis(e: *Engine, func: *Object, this: Value, tag: []const u8, proto_fallback: *Object) Error!*Object {
    _ = func;
    if (this == .obj and this.obj.kind_tag.len == 0) {
        this.obj.kind_tag = tag;
        this.obj.proto = proto_fallback;
        return this.obj;
    }
    if (this == .obj and std.mem.eql(u8, this.obj.kind_tag, tag)) return this.obj;
    const o = try e.newObj(proto_fallback);
    o.kind_tag = tag;
    return o;
}
fn ctorPrototype(_: *Engine, func: *Object) ?*Object {
    const pv = func.props.get("prototype") orelse return null;
    if (pv == .obj) return pv.obj;
    return null;
}
fn objectCtor(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const a0 = argAt(args, 0);
    if (a0 == .obj) return a0;
    if (a0 == .undefined or a0 == .null) {
        if (this == .obj and this.obj.kind_tag.len == 0) return this;
        return .{ .obj = try e.newObj(e.obj_proto) };
    }
    if (a0 == .str) {
        const o = if (this == .obj and this.obj.kind_tag.len == 0) this.obj else try e.newObj(e.string_proto);
        o.kind_tag = "String";
        o.text = a0.str;
        o.proto = e.string_proto;
        return .{ .obj = o };
    }
    if (a0 == .num) {
        const o = if (this == .obj and this.obj.kind_tag.len == 0) this.obj else try e.newObj(e.number_proto);
        o.kind_tag = "Number";
        o.num_val = a0.num;
        o.proto = e.number_proto;
        return .{ .obj = o };
    }
    if (a0 == .bool) {
        const o = if (this == .obj and this.obj.kind_tag.len == 0) this.obj else try e.newObj(e.bool_proto);
        o.kind_tag = "Boolean";
        o.proto = e.bool_proto;
        try o.props.put("__bool", .{ .bool = a0.bool });
        return .{ .obj = o };
    }
    _ = func;
    return .{ .obj = try e.newObj(e.obj_proto) };
}
fn functionCtor(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    var params_str: []const u8 = "";
    var body_str: []const u8 = "";
    if (args.len == 0) return e.typeError("Function constructor requires arguments");
    if (args.len == 1) {
        body_str = try toStringE(e, args[0]);
    } else {
        var joined: std.Io.Writer.Allocating = .init(e.alloc);
        for (args[0 .. args.len - 1], 0..) |a, i| {
            if (i > 0) try joined.writer.writeByte(',');
            try joined.writer.writeAll(try toStringE(e, a));
        }
        params_str = try joined.toOwnedSlice();
        body_str = try toStringE(e, args[args.len - 1]);
    }
    var param_list: std.ArrayList(Param) = .empty;
    defer param_list.deinit(e.alloc);
    var it = std.mem.tokenizeAny(u8, params_str, ", \t\n");
    while (it.next()) |tok| try param_list.append(e.alloc, .{ .name = tok });
    var lexer: Lexer = .{ .alloc = e.alloc, .src = body_str };
    try lexer.run();
    var parser: Parser = .{ .alloc = e.alloc, .toks = lexer.tokens.items };
    const prog = try parser.parseProgram();
    const fl: FuncLit = .{ .params = try param_list.toOwnedSlice(e.alloc), .body = prog.stmts, .name = "anonymous" };
    return makeJsFunction(e, &fl, e.global_env);
}
fn arrayCtor(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    if (args.len == 1 and argAt(args, 0) == .num) {
        const n = argAt(args, 0).num;
        if (n < 0 or @floor(n) != n or n > 4294967295) return e.rangeError("Invalid array length");
        var out: std.ArrayList(Value) = .empty;
        defer out.deinit(e.alloc);
        var i: usize = 0;
        const want: usize = @intFromFloat(n);
        while (i < want) : (i += 1) try out.append(e.alloc, .undefined);
        return .{ .obj = try e.makeArray(out.items) };
    }
    if (args.len == 1 and argAt(args, 0) == .obj and argAt(args, 0).obj.items != null) {
        const copy = try e.makeArray(argAt(args, 0).obj.items.?.items);
        return .{ .obj = copy };
    }
    return .{ .obj = try e.makeArray(args) };
}
fn stringCtor(e: *Engine, _: *Object, this: Value, args: []const Value) Error!Value {
    const s = if (args.len == 0) "" else try toStringE(e, argAt(args, 0));
    if (this == .obj and this.obj.kind_tag.len == 0) {
        this.obj.kind_tag = "String";
        this.obj.text = s;
        this.obj.proto = e.string_proto;
        return this;
    }
    if (this == .obj and std.mem.eql(u8, this.obj.kind_tag, "String")) {
        this.obj.text = s;
        return this;
    }
    if (this == .obj and this.obj != e.global and this.obj.props.count() == 0 and this.obj.proto != null and this.obj.proto == e.obj_proto) {
        this.obj.kind_tag = "String";
        this.obj.text = s;
        this.obj.proto = e.string_proto;
        return this;
    }
    return .{ .str = s };
}
fn numberCtor(e: *Engine, _: *Object, this: Value, args: []const Value) Error!Value {
    const n = if (args.len == 0) 0 else try toNumber(e, argAt(args, 0));
    if (this == .obj and this.obj.kind_tag.len == 0 and this.obj != e.global and this.obj.props.count() == 0) {
        this.obj.kind_tag = "Number";
        this.obj.num_val = n;
        this.obj.proto = e.number_proto;
        return this;
    }
    if (this == .obj and std.mem.eql(u8, this.obj.kind_tag, "Number")) {
        this.obj.num_val = n;
        return this;
    }
    return .{ .num = n };
}
fn boolCtor(e: *Engine, _: *Object, this: Value, args: []const Value) Error!Value {
    const b = if (args.len == 0) false else truthy(argAt(args, 0));
    if (this == .obj and this.obj.kind_tag.len == 0 and this.obj != e.global and this.obj.props.count() == 0) {
        this.obj.kind_tag = "Boolean";
        this.obj.proto = e.bool_proto;
        this.obj.props.put("__bool", .{ .bool = b }) catch {};
        return this;
    }
    if (this == .obj and std.mem.eql(u8, this.obj.kind_tag, "Boolean")) {
        this.obj.props.put("__bool", .{ .bool = b }) catch {};
        return this;
    }
    return .{ .bool = b };
}
fn symbolCtor(e: *Engine, _: *Object, this: Value, args: []const Value) Error!Value {
    if (this == .obj and this.obj.kind_tag.len == 0 and this.obj != e.global and this.obj.props.count() == 0) {
        return e.typeError("Symbol is not a constructor");
    }
    const desc = if (args.len > 0 and argAt(args, 0) != .undefined) try toStringE(e, argAt(args, 0)) else "";
    const o = try e.newObj(e.obj_proto);
    o.text = try std.fmt.allocPrint(e.alloc, "Symbol({s})", .{desc});
    return .{ .obj = o };
}
fn symbolForNative(e: *Engine, func: *Object, _: Value, args: []const Value) Error!Value {
    _ = func;
    const key = try toStringE(e, argAt(args, 0));
    const cache_key = try std.fmt.allocPrint(e.alloc, "__for_{s}", .{key});
    if (e.global.props.get("__symbol_for_registry")) |reg| {
        if (reg == .obj) {
            if (reg.obj.props.get(cache_key)) |hit| return hit;
        }
    }
    const o = try e.newObj(e.obj_proto);
    o.text = try std.fmt.allocPrint(e.alloc, "Symbol({s})", .{key});
    const reg_obj = blk: {
        if (e.global.props.get("__symbol_for_registry")) |reg| {
            if (reg == .obj) break :blk reg.obj;
        }
        const n = try e.newObj(e.obj_proto);
        try e.global.props.put("__symbol_for_registry", .{ .obj = n });
        break :blk n;
    };
    try reg_obj.props.put(cache_key, .{ .obj = o });
    return .{ .obj = o };
}
fn symbolKeyForNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const a0 = argAt(args, 0);
    if (a0 != .obj) return .undefined;
    if (e.global.props.get("__symbol_for_registry")) |reg| {
        if (reg == .obj) {
            var it = reg.obj.props.iterator();
            while (it.next()) |en| {
                if (en.value_ptr.* == .obj and en.value_ptr.obj == a0.obj) {
                    const k = en.key_ptr.*;
                    if (k.len > 6 and std.mem.startsWith(u8, k, "__for_")) return .{ .str = k[6..] };
                }
            }
        }
    }
    return .undefined;
}
fn bigintCtor(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    if (argAt(args, 0) == .str) {
        const n = parseNumString(argAt(args, 0).str);
        return .{ .num = @trunc(n) };
    }
    const n = try toNumber(e, argAt(args, 0));
    return .{ .num = @trunc(n) };
}
fn dateCtor(e: *Engine, _: *Object, this: Value, args: []const Value) Error!Value {
    var ms: f64 = 0;
    if (args.len == 0) {
        if (this == .obj and std.mem.eql(u8, this.obj.kind_tag, "Date")) return .{ .str = try dateToString(e, @floatFromInt(@divTrunc(nowNs(), 1_000_000))) };
        if (this == .obj and this.obj.kind_tag.len == 0 and this.obj != e.global) {
            this.obj.kind_tag = "Date";
            this.obj.proto = e.date_proto;
            this.obj.num_val = @floatFromInt(@divTrunc(nowNs(), 1_000_000));
            return this;
        }
        return .{ .str = try dateToString(e, @floatFromInt(@divTrunc(nowNs(), 1_000_000))) };
    }
    if (args.len == 1) {
        const a0 = argAt(args, 0);
        if (a0 == .num) ms = a0.num else if (a0 == .str) ms = parseDateString(a0.str) orelse std.math.nan(f64) else if (a0 == .obj and std.mem.eql(u8, a0.obj.kind_tag, "Date")) ms = a0.obj.num_val else ms = try toNumber(e, a0);
    } else {
        var y = try toNumber(e, argAt(args, 0));
        if (y >= 0 and y <= 99) y += 1900;
        const mo = if (args.len > 1) try toNumber(e, argAt(args, 1)) else 0;
        const d = if (args.len > 2 and argAt(args, 2) != .undefined) try toNumber(e, argAt(args, 2)) else 1;
        const hh = if (args.len > 3) try toNumber(e, argAt(args, 3)) else 0;
        const mm = if (args.len > 4) try toNumber(e, argAt(args, 4)) else 0;
        const ss = if (args.len > 5) try toNumber(e, argAt(args, 5)) else 0;
        const mss = if (args.len > 6) try toNumber(e, argAt(args, 6)) else 0;
        const days = daysFromCivil(@intFromFloat(y), @intCast(@as(i64, @intFromFloat(mo)) + 1), @intFromFloat(d));
        ms = @as(f64, @floatFromInt(days * 86400000)) + hh * 3600000 + mm * 60000 + ss * 1000 + mss;
    }
    if (this == .obj and this.obj.kind_tag.len == 0 and this.obj != e.global) {
        this.obj.kind_tag = "Date";
        this.obj.proto = e.date_proto;
        this.obj.num_val = ms;
        return this;
    }
    if (this == .obj and std.mem.eql(u8, this.obj.kind_tag, "Date")) {
        this.obj.num_val = ms;
        return this;
    }
    const o = try e.newObj(e.date_proto);
    o.kind_tag = "Date";
    o.num_val = ms;
    if (args.len == 0) return .{ .str = try dateToString(e, ms) };
    return .{ .obj = o };
}
fn dateNowNative(_: *Engine, _: *Object, _: Value, _: []const Value) Error!Value {
    return .{ .num = @floatFromInt(@divTrunc(nowNs(), 1_000_000)) };
}
fn dateParseNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const s = try toStringE(e, argAt(args, 0));
    const ms = parseDateString(s) orelse std.math.nan(f64);
    return .{ .num = ms };
}
fn dateUtcNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    var y = try toNumber(e, argAt(args, 0));
    if (y >= 0 and y <= 99) y += 1900;
    const mo = if (args.len > 1) try toNumber(e, argAt(args, 1)) else 0;
    const d = if (args.len > 2 and argAt(args, 2) != .undefined) try toNumber(e, argAt(args, 2)) else 1;
    const hh = if (args.len > 3) try toNumber(e, argAt(args, 3)) else 0;
    const mm = if (args.len > 4) try toNumber(e, argAt(args, 4)) else 0;
    const ss = if (args.len > 5) try toNumber(e, argAt(args, 5)) else 0;
    const mss = if (args.len > 6) try toNumber(e, argAt(args, 6)) else 0;
    const days = daysFromCivil(@intFromFloat(y), @intCast(@as(i64, @intFromFloat(mo)) + 1), @intFromFloat(d));
    return .{ .num = @as(f64, @floatFromInt(days * 86400000)) + hh * 3600000 + mm * 60000 + ss * 1000 + mss };
}
fn regexpCtor(e: *Engine, _: *Object, this: Value, args: []const Value) Error!Value {
    var pattern: []const u8 = "";
    var flags: []const u8 = "";
    const a0 = argAt(args, 0);
    if (a0 == .obj and std.mem.eql(u8, a0.obj.kind_tag, "RegExp")) {
        pattern = try toStringE(e, try getProperty(e, a0, "source"));
        if (args.len < 2 or argAt(args, 1) == .undefined) flags = try toStringE(e, try getProperty(e, a0, "flags"));
    } else if (a0 != .undefined) {
        pattern = try toStringE(e, a0);
    }
    if (args.len > 1 and argAt(args, 1) != .undefined) flags = try toStringE(e, argAt(args, 1));
    _ = try regex.exec(e.alloc, pattern, flags, "");
    if (this == .obj and this.obj.kind_tag.len == 0 and this.obj != e.global) {
        this.obj.kind_tag = "RegExp";
        this.obj.proto = e.regexp_proto;
        this.obj.text = pattern;
        try this.obj.props.put("source", .{ .str = pattern });
        try this.obj.props.put("flags", .{ .str = flags });
        try this.obj.props.put("global", .{ .bool = std.mem.indexOfScalar(u8, flags, 'g') != null });
        try this.obj.props.put("ignoreCase", .{ .bool = std.mem.indexOfScalar(u8, flags, 'i') != null });
        try this.obj.props.put("multiline", .{ .bool = std.mem.indexOfScalar(u8, flags, 'm') != null });
        try this.obj.props.put("dotAll", .{ .bool = std.mem.indexOfScalar(u8, flags, 's') != null });
        try this.obj.props.put("sticky", .{ .bool = std.mem.indexOfScalar(u8, flags, 'y') != null });
        try this.obj.props.put("unicode", .{ .bool = std.mem.indexOfScalar(u8, flags, 'u') != null });
        try this.obj.props.put("lastIndex", .{ .num = 0 });
        return this;
    }
    return makeRegexpValue(e, pattern, flags);
}
fn regexpEscapeNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const s = try toStringE(e, argAt(args, 0));
    var out: std.Io.Writer.Allocating = .init(e.alloc);
    for (s) |c| {
        switch (c) {
            '\\', '^', '$', '.', '|', '?', '*', '+', '(', ')', '[', ']', '{', '}', '-', '/' => try out.writer.writeByte('\\'),
            else => {},
        }
        try out.writer.writeByte(c);
    }
    return .{ .str = try out.toOwnedSlice() };
}
fn promiseCtor(e: *Engine, _: *Object, this: Value, args: []const Value) Error!Value {
    if (this != .obj or std.mem.eql(u8, this.obj.kind_tag, "Promise") == false and this.obj.kind_tag.len != 0) {
        if (this == .undefined or this == .null) return e.typeError("Promise resolver undefined is not a function");
    }
    if (this != .obj) return e.typeError("Promise constructor called without new");
    const executor = argAt(args, 0);
    if (!isCallable(executor)) return e.typeError("Promise executor is not a function");
    const o = this.obj;
    if (!std.mem.eql(u8, o.kind_tag, "Promise")) {
        o.kind_tag = "Promise";
        o.proto = e.promise_proto;
        const l = try e.alloc.create(std.ArrayList(Value));
        l.* = .empty;
        o.list = l;
    }
    const res_fn = try makeLaterFn(e, o, true);
    const rej_fn = try makeLaterFn(e, o, false);
    _ = callValue(e, executor, .undefined, &.{ res_fn, rej_fn }) catch |err| {
        if (err == error.Throw) {
            rejectPromise(e, o, e.throw_value);
            return .{ .obj = o };
        }
        return err;
    };
    return .{ .obj = o };
}
fn errorCtor(e: *Engine, func: *Object, _: Value, args: []const Value) Error!Value {
    const err_name = func.props.get("__errname") orelse Value{ .str = "Error" };
    const o = try e.newObj(e.error_proto);
    try o.props.put("name", err_name);
    const msg = if (args.len > 0 and argAt(args, 0) != .undefined) try toStringE(e, argAt(args, 0)) else "";
    try o.props.put("message", .{ .str = msg });
    const pv = func.props.get("prototype");
    if (pv) |p| if (p == .obj) {
        o.proto = p.obj;
    };
    return .{ .obj = o };
}
fn mapCtor(e: *Engine, _: *Object, this: Value, args: []const Value) Error!Value {
    const o = try freshThis(e, undefined_func, this, "Map", e.map_proto);
    if (args.len > 0 and argAt(args, 0) != .undefined and argAt(args, 0) != .null) {
        const vals = try iterateValues(e, argAt(args, 0));
        for (vals) |pair| {
            const kv = try iterateValues(e, pair);
            if (kv.len < 1) continue;
            const k = kv[0];
            const v = if (kv.len > 1) kv[1] else Value.undefined;
            const list = try ensureList(e, o);
            if (mapIndexOf(list.items, k)) |ix| list.items[ix * 2 + 1] = v else {
                try list.append(e.alloc, k);
                try list.append(e.alloc, v);
            }
        }
    }
    return .{ .obj = o };
}
fn setCtor(e: *Engine, _: *Object, this: Value, args: []const Value) Error!Value {
    const o = try freshThis(e, undefined_func, this, "Set", e.set_proto);
    if (args.len > 0 and argAt(args, 0) != .undefined and argAt(args, 0) != .null) {
        const vals = try iterateValues(e, argAt(args, 0));
        const list = try ensureList(e, o);
        for (vals) |v| {
            var found = false;
            for (list.items) |x| if (sameValueZero(x, v)) {
                found = true;
            };
            if (!found) try list.append(e.alloc, v);
        }
    }
    return .{ .obj = o };
}
const undefined_func: *Object = undefined;
fn weakMapCtor(e: *Engine, _: *Object, this: Value, _: []const Value) Error!Value {
    const o = try freshThis(e, undefined_func, this, "WeakMap", e.map_proto);
    _ = try ensureList(e, o);
    try o.props.put("get", .{ .obj = try e.makeNative("get", 1, weakMapMethod) });
    try o.props.put("set", .{ .obj = try e.makeNative("set", 2, weakMapMethod) });
    try o.props.put("has", .{ .obj = try e.makeNative("has", 1, weakMapMethod) });
    try o.props.put("delete", .{ .obj = try e.makeNative("delete", 1, weakMapMethod) });
    return .{ .obj = o };
}
fn weakSetCtor(e: *Engine, _: *Object, this: Value, _: []const Value) Error!Value {
    const o = try freshThis(e, undefined_func, this, "WeakSet", e.set_proto);
    _ = try ensureList(e, o);
    try o.props.put("add", .{ .obj = try e.makeNative("add", 1, weakSetMethod) });
    try o.props.put("has", .{ .obj = try e.makeNative("has", 1, weakSetMethod) });
    try o.props.put("delete", .{ .obj = try e.makeNative("delete", 1, weakSetMethod) });
    return .{ .obj = o };
}
fn weakMapMethod(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    if (this != .obj) return .undefined;
    const list = try ensureList(e, this.obj);
    if (std.mem.eql(u8, name, "get")) {
        if (mapIndexOf(list.items, argAt(args, 0))) |ix| return list.items[ix * 2 + 1];
        return .undefined;
    }
    if (std.mem.eql(u8, name, "set")) {
        const k = argAt(args, 0);
        if (k != .obj) return this;
        if (mapIndexOf(list.items, k)) |ix| list.items[ix * 2 + 1] = argAt(args, 1) else {
            try list.append(e.alloc, k);
            try list.append(e.alloc, argAt(args, 1));
        }
        return this;
    }
    if (std.mem.eql(u8, name, "has")) return .{ .bool = mapIndexOf(list.items, argAt(args, 0)) != null };
    if (std.mem.eql(u8, name, "delete")) {
        if (mapIndexOf(list.items, argAt(args, 0))) |ix| {
            _ = list.orderedRemove(ix * 2);
            _ = list.orderedRemove(ix * 2);
            return .{ .bool = true };
        }
        return .{ .bool = false };
    }
    return .undefined;
}
fn weakSetMethod(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    if (this != .obj) return .undefined;
    const list = try ensureList(e, this.obj);
    if (std.mem.eql(u8, name, "add")) {
        const v = argAt(args, 0);
        if (v == .obj) {
            var found = false;
            for (list.items) |x| if (strictEq(x, v)) {
                found = true;
            };
            if (!found) try list.append(e.alloc, v);
        }
        return this;
    }
    if (std.mem.eql(u8, name, "has")) {
        for (list.items) |x| if (strictEq(x, argAt(args, 0))) return .{ .bool = true };
        return .{ .bool = false };
    }
    if (std.mem.eql(u8, name, "delete")) {
        for (list.items, 0..) |x, i| {
            if (strictEq(x, argAt(args, 0))) {
                _ = list.orderedRemove(i);
                return .{ .bool = true };
            }
        }
        return .{ .bool = false };
    }
    return .undefined;
}
fn weakRefCtor(e: *Engine, _: *Object, this: Value, args: []const Value) Error!Value {
    const o = try freshThis(e, undefined_func, this, "WeakRef", e.obj_proto);
    try o.props.put("__target", argAt(args, 0));
    try o.props.put("deref", .{ .obj = try e.makeNative("deref", 0, weakRefDeref) });
    return .{ .obj = o };
}
fn weakRefDeref(_: *Engine, _: *Object, this: Value, _: []const Value) Error!Value {
    if (this == .obj) {
        if (this.obj.props.get("__target")) |t| return t;
    }
    return .undefined;
}
fn finalizationCtor(e: *Engine, _: *Object, this: Value, _: []const Value) Error!Value {
    const o = try freshThis(e, undefined_func, this, "FinalizationRegistry", e.obj_proto);
    try o.props.put("register", .{ .obj = try e.makeNative("register", 0, noopNative) });
    try o.props.put("unregister", .{ .obj = try e.makeNative("unregister", 0, noopNative) });
    return .{ .obj = o };
}
fn proxyCtor(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const target = argAt(args, 0);
    const handler = argAt(args, 1);
    if (target != .obj and target != .str and target != .num and target != .bool) return e.typeError("Proxy target must be an object");
    if (handler != .obj) return e.typeError("Proxy handler must be an object");
    const o = try e.newObj(if (target == .obj) target.obj.proto else e.obj_proto);
    const px = try e.alloc.create(ProxyInfo);
    px.* = .{ .target = target, .handler = handler.obj };
    o.proxy = px;
    try o.props.put("__target", target);
    try o.props.put("__handler", handler);
    return .{ .obj = o };
}
fn proxyRevocableNative(e: *Engine, func: *Object, _: Value, args: []const Value) Error!Value {
    _ = func;
    const proxy_val = try proxyCtor(e, undefined_func, .undefined, args);
    const res = try e.newObj(e.obj_proto);
    try res.props.put("proxy", proxy_val);
    const revoke_fn = try e.makeNative("revoke", 0, proxyRevokeNative);
    if (proxy_val == .obj) try revoke_fn.props.put("__proxy", proxy_val);
    try res.props.put("revoke", .{ .obj = revoke_fn });
    return .{ .obj = res };
}
fn proxyRevokeNative(_: *Engine, func: *Object, _: Value, _: []const Value) Error!Value {
    if (func.props.get("__proxy")) |pv| {
        if (pv == .obj) pv.obj.proxy = null;
    }
    return .undefined;
}
fn toPromise(e: *Engine, v: Value) Error!*Object {
    if (v == .obj and std.mem.eql(u8, v.obj.kind_tag, "Promise")) return v.obj;
    const p = try makePromiseObject(e);
    resolvePromise(e, p, v);
    return p;
}
fn promiseResolveNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const p = try toPromise(e, argAt(args, 0));
    return .{ .obj = p };
}
fn promiseRejectNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const p = try makePromiseObject(e);
    rejectPromise(e, p, argAt(args, 0));
    return .{ .obj = p };
}
fn promiseWithResolversNative(e: *Engine, _: *Object, _: Value, _: []const Value) Error!Value {
    const p = try makePromiseObject(e);
    const o = try e.newObj(e.obj_proto);
    try o.props.put("promise", .{ .obj = p });
    try o.props.put("resolve", try makeLaterFn(e, p, true));
    try o.props.put("reject", try makeLaterFn(e, p, false));
    return .{ .obj = o };
}
fn collectNative(e: *Engine, func: *Object, _: Value, args: []const Value) Error!Value {
    const state = func.props.get("__state") orelse return .undefined;
    if (state != .obj) return .undefined;
    const derived_val = state.obj.props.get("__derived") orelse return .undefined;
    if (derived_val != .obj) return .undefined;
    const derived = derived_val.obj;
    const mode_val = state.obj.props.get("__mode") orelse Value{ .str = "all" };
    const mode = mode_val.str;
    const idx_val = func.props.get("__idx") orelse Value{ .num = 0 };
    const idx: usize = @intFromFloat(idx_val.num);
    const is_rej = func.props.get("__is_reject") orelse Value{ .bool = false };
    const arg = argAt(args, 0);
    const results_val = state.obj.props.get("__results") orelse return .undefined;
    if (results_val != .obj or results_val.obj.items == null) return .undefined;
    const results = results_val.obj.items.?;
    if (std.mem.eql(u8, mode, "all")) {
        if (is_rej.bool) {
            rejectPromise(e, derived, arg);
            return .undefined;
        }
        results.items[idx] = arg;
    } else if (std.mem.eql(u8, mode, "allSettled")) {
        const outcome = try e.newObj(e.obj_proto);
        if (is_rej.bool) {
            try outcome.props.put("status", .{ .str = "rejected" });
            try outcome.props.put("reason", arg);
        } else {
            try outcome.props.put("status", .{ .str = "fulfilled" });
            try outcome.props.put("value", arg);
        }
        results.items[idx] = .{ .obj = outcome };
    } else if (std.mem.eql(u8, mode, "any")) {
        if (!is_rej.bool) {
            resolvePromise(e, derived, arg);
            return .undefined;
        }
        const errs_val = state.obj.props.get("__errors") orelse return .undefined;
        if (errs_val == .obj and errs_val.obj.items != null) errs_val.obj.items.?.items[idx] = arg;
    } else if (std.mem.eql(u8, mode, "race")) {
        if (is_rej.bool) rejectPromise(e, derived, arg) else resolvePromise(e, derived, arg);
        return .undefined;
    }
    const rem_val = state.obj.props.get("__remaining") orelse Value{ .num = 0 };
    const remaining = rem_val.num - 1;
    try state.obj.props.put("__remaining", .{ .num = remaining });
    if (remaining <= 0) {
        if (std.mem.eql(u8, mode, "any")) {
            const errs_val = state.obj.props.get("__errors") orelse return .undefined;
            const err_obj = try e.newObj(e.error_proto);
            try err_obj.props.put("name", .{ .str = "AggregateError" });
            try err_obj.props.put("message", .{ .str = "All promises were rejected" });
            try err_obj.props.put("errors", errs_val);
            rejectPromise(e, derived, .{ .obj = err_obj });
        } else if (std.mem.eql(u8, mode, "all") or std.mem.eql(u8, mode, "allSettled")) {
            resolvePromise(e, derived, .{ .obj = results_val.obj });
        }
    }
    return .undefined;
}
fn promiseCollect(e: *Engine, arg0: Value, mode: []const u8) Error!Value {
    const vals = try iterateValues(e, arg0);
    const derived = try makePromiseObject(e);
    if (vals.len == 0) {
        if (std.mem.eql(u8, mode, "any")) {
            const err_obj = try e.newObj(e.error_proto);
            try err_obj.props.put("name", .{ .str = "AggregateError" });
            try err_obj.props.put("message", .{ .str = "All promises were rejected" });
            try err_obj.props.put("errors", .{ .obj = try e.emptyArray() });
            rejectPromise(e, derived, .{ .obj = err_obj });
        } else {
            resolvePromise(e, derived, .{ .obj = try e.emptyArray() });
        }
        return .{ .obj = derived };
    }
    const state = try e.newObj(e.obj_proto);
    try state.props.put("__derived", .{ .obj = derived });
    try state.props.put("__mode", .{ .str = mode });
    try state.props.put("__remaining", .{ .num = @floatFromInt(vals.len) });
    const results = try e.makeArray(vals);
    try state.props.put("__results", .{ .obj = results });
    const errors = try e.makeArray(vals);
    try state.props.put("__errors", .{ .obj = errors });
    for (vals, 0..) |v, i| {
        const p = try toPromise(e, v);
        const res_fn = try e.makeNative("__collect", 1, collectNative);
        try res_fn.props.put("__state", .{ .obj = state });
        try res_fn.props.put("__idx", .{ .num = @floatFromInt(i) });
        try res_fn.props.put("__is_reject", .{ .bool = false });
        const rej_fn = try e.makeNative("__collect", 1, collectNative);
        try rej_fn.props.put("__state", .{ .obj = state });
        try rej_fn.props.put("__idx", .{ .num = @floatFromInt(i) });
        try rej_fn.props.put("__is_reject", .{ .bool = true });
        _ = try thenPromise(e, p, .{ .obj = res_fn }, .{ .obj = rej_fn });
    }
    return .{ .obj = derived };
}
fn promiseAllNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    return promiseCollect(e, argAt(args, 0), "all");
}
fn promiseRaceNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    return promiseCollect(e, argAt(args, 0), "race");
}
fn promiseAllSettledNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    return promiseCollect(e, argAt(args, 0), "allSettled");
}
fn promiseAnyNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    return promiseCollect(e, argAt(args, 0), "any");
}
fn arrayIsArrayNative(_: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const a0 = argAt(args, 0);
    return .{ .bool = a0 == .obj and a0.obj.items != null };
}
fn arrayFromNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    var out: std.ArrayList(Value) = .empty;
    defer out.deinit(e.alloc);
    const a0 = argAt(args, 0);
    if (a0 == .obj and a0.obj.items != null) {
        for (a0.obj.items.?.items) |x| try out.append(e.alloc, x);
    } else if (a0 == .str) {
        const vals = try iterateValues(e, a0);
        for (vals) |x| try out.append(e.alloc, x);
    } else {
        const vals = iterateValues(e, a0) catch blk: {
            const lv = getProperty(e, a0, "length") catch Value{ .num = 0 };
            var tmp: std.ArrayList(Value) = .empty;
            defer tmp.deinit(e.alloc);
            if (lv == .num) {
                var i: usize = 0;
                const n: usize = @intFromFloat(@max(0, lv.num));
                while (i < n) : (i += 1) {
                    const key = try std.fmt.allocPrint(e.alloc, "{d}", .{i});
                    try tmp.append(e.alloc, try getProperty(e, a0, key));
                }
            }
            break :blk try tmp.toOwnedSlice(e.alloc);
        };
        for (vals) |x| try out.append(e.alloc, x);
    }
    const mapper = argAt(args, 1);
    if (isCallable(mapper)) {
        const this_arg = argAt(args, 2);
        const arr_obj = try e.makeArray(out.items);
        var mapped_out: std.ArrayList(Value) = .empty;
        defer mapped_out.deinit(e.alloc);
        for (out.items, 0..) |x, i| try mapped_out.append(e.alloc, try callValue(e, mapper, this_arg, &.{ x, .{ .num = @floatFromInt(i) }, .{ .obj = arr_obj } }));
        return .{ .obj = try e.makeArray(mapped_out.items) };
    }
    return .{ .obj = try e.makeArray(out.items) };
}
fn arrayOfNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    return .{ .obj = try e.makeArray(args) };
}
fn stringFromCharCodeNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    var out: std.Io.Writer.Allocating = .init(e.alloc);
    for (args) |a| {
        const n = try toNumber(e, a);
        const cp: u32 = @intCast(toUint32Num(n) & 0xFFFF);
        try out.writer.print("{u}", .{@as(u21, @intCast(cp))});
    }
    return .{ .str = try out.toOwnedSlice() };
}
fn stringFromCodePointNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    var out: std.Io.Writer.Allocating = .init(e.alloc);
    for (args) |a| {
        const n = try toNumber(e, a);
        if (n < 0 or n > 0x10FFFF) return e.rangeError("Invalid code point");
        try out.writer.print("{u}", .{@as(u21, @intCast(@as(u32, @intFromFloat(n))))});
    }
    return .{ .str = try out.toOwnedSlice() };
}
fn stringRawNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const a0 = argAt(args, 0);
    var out: std.Io.Writer.Allocating = .init(e.alloc);
    const w = &out.writer;
    if (a0 == .obj and a0.obj.items != null) {
        for (a0.obj.items.?.items, 0..) |part, i| {
            try w.writeAll(try toStringE(e, part));
            if (i + 1 < args.len) try w.writeAll(try toStringE(e, args[i + 1]));
        }
        if (a0.obj.items.?.items.len > 0 and args.len > a0.obj.items.?.items.len) {
            try w.writeAll(try toStringE(e, args[args.len - 1]));
        }
    }
    return .{ .str = try out.toOwnedSlice() };
}
fn numberStaticNative(e: *Engine, func: *Object, _: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    const a0 = argAt(args, 0);
    if (std.mem.eql(u8, name, "isNaN")) return .{ .bool = a0 == .num and std.math.isNan(a0.num) };
    if (std.mem.eql(u8, name, "isFinite")) return .{ .bool = a0 == .num and !std.math.isNan(a0.num) and !std.math.isInf(a0.num) };
    if (std.mem.eql(u8, name, "isInteger")) return .{ .bool = a0 == .num and !std.math.isNan(a0.num) and !std.math.isInf(a0.num) and @floor(a0.num) == a0.num };
    if (std.mem.eql(u8, name, "isSafeInteger")) return .{ .bool = a0 == .num and @floor(a0.num) == a0.num and @abs(a0.num) <= 9007199254740991 };
    if (std.mem.eql(u8, name, "parseInt")) return parseIntImpl(e, args);
    if (std.mem.eql(u8, name, "parseFloat")) return parseFloatImpl(e, args);
    return .undefined;
}
fn parseIntImpl(e: *Engine, args: []const Value) Error!Value {
    const s = try toStringE(e, argAt(args, 0));
    var radix: i64 = 0;
    if (args.len > 1 and argAt(args, 1) != .undefined) radix = @intFromFloat(try toNumber(e, argAt(args, 1)));
    const t = std.mem.trimStart(u8, s, " \t\n\r\x0b\x0c\u{a0}");
    var idx: usize = 0;
    var neg = false;
    if (idx < t.len and (t[idx] == '+' or t[idx] == '-')) {
        neg = t[idx] == '-';
        idx += 1;
    }
    if (radix == 0) {
        radix = 10;
        if (idx + 1 < t.len and t[idx] == '0' and (t[idx + 1] == 'x' or t[idx + 1] == 'X')) {
            radix = 16;
            idx += 2;
        }
    } else if (radix == 16 and idx + 1 < t.len and t[idx] == '0' and (t[idx + 1] == 'x' or t[idx + 1] == 'X')) idx += 2;
    if (radix < 2 or radix > 36) return .{ .num = std.math.nan(f64) };
    var val: f64 = 0;
    var any = false;
    while (idx < t.len) {
        const c = t[idx];
        const d: i64 = if (std.ascii.isDigit(c)) c - '0' else if (c >= 'a' and c <= 'z') c - 'a' + 10 else if (c >= 'A' and c <= 'Z') c - 'A' + 10 else break;
        if (d >= radix) break;
        val = val * @as(f64, @floatFromInt(radix)) + @as(f64, @floatFromInt(d));
        any = true;
        idx += 1;
    }
    if (!any) return .{ .num = std.math.nan(f64) };
    return .{ .num = if (neg) -val else val };
}
fn parseFloatImpl(e: *Engine, args: []const Value) Error!Value {
    const s = try toStringE(e, argAt(args, 0));
    const t = std.mem.trimStart(u8, s, " \t\n\r\x0b\x0c\u{a0}");
    if (std.mem.startsWith(u8, t, "Infinity") or std.mem.startsWith(u8, t, "+Infinity")) return .{ .num = std.math.inf(f64) };
    if (std.mem.startsWith(u8, t, "-Infinity")) return .{ .num = -std.math.inf(f64) };
    var idx: usize = 0;
    if (idx < t.len and (t[idx] == '+' or t[idx] == '-')) idx += 1;
    var seen_digit = false;
    var seen_dot = false;
    while (idx < t.len) {
        const c = t[idx];
        if (std.ascii.isDigit(c)) {
            seen_digit = true;
            idx += 1;
        } else if (c == '.' and !seen_dot) {
            seen_dot = true;
            idx += 1;
        } else break;
    }
    if (idx < t.len and (t[idx] == 'e' or t[idx] == 'E')) {
        var j = idx + 1;
        if (j < t.len and (t[j] == '+' or t[j] == '-')) j += 1;
        var exp_digit = false;
        while (j < t.len and std.ascii.isDigit(t[j])) {
            exp_digit = true;
            j += 1;
        }
        if (exp_digit) idx = j;
    }
    if (!seen_digit) return .{ .num = std.math.nan(f64) };
    const v = std.fmt.parseFloat(f64, t[0..idx]) catch return .{ .num = std.math.nan(f64) };
    return .{ .num = v };
}
fn objectStatic(e: *Engine, func: *Object, _: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    const a0 = argAt(args, 0);
    if (std.mem.eql(u8, name, "is")) {
        const a1 = argAt(args, 1);
        if (a0 == .num and a1 == .num) {
            if (std.math.isNan(a0.num) and std.math.isNan(a1.num)) return .{ .bool = true };
            if (a0.num == 0 and a1.num == 0) return .{ .bool = std.math.signbit(a0.num) == std.math.signbit(a1.num) };
            return .{ .bool = a0.num == a1.num };
        }
        return .{ .bool = sameValueZero(a0, a1) };
    }
    if (std.mem.eql(u8, name, "hasOwn")) {
        if (a0 != .obj) return e.typeError("Object.hasOwn called on non-object");
        const key = try toPropertyKey(e, argAt(args, 1));
        if (a0.obj.props.contains(key)) return .{ .bool = true };
        const gk = try std.fmt.allocPrint(e.alloc, "get:{s}", .{key});
        const sk = try std.fmt.allocPrint(e.alloc, "set:{s}", .{key});
        return .{ .bool = a0.obj.props.contains(gk) or a0.obj.props.contains(sk) };
    }
    if (std.mem.eql(u8, name, "keys") or std.mem.eql(u8, name, "getOwnPropertyNames")) {
        if (a0 != .obj and a0 != .str) return e.typeError("Cannot convert object to primitive");
        const keys = try ownKeys(e, a0);
        var vals: std.ArrayList(Value) = .empty;
        defer vals.deinit(e.alloc);
        for (keys) |k| try vals.append(e.alloc, .{ .str = k });
        return .{ .obj = try e.makeArray(vals.items) };
    }
    if (std.mem.eql(u8, name, "values")) {
        if (a0 != .obj) return e.typeError("Cannot convert object to primitive");
        const keys = try ownKeys(e, a0);
        var vals: std.ArrayList(Value) = .empty;
        defer vals.deinit(e.alloc);
        for (keys) |k| try vals.append(e.alloc, try getProperty(e, a0, k));
        return .{ .obj = try e.makeArray(vals.items) };
    }
    if (std.mem.eql(u8, name, "entries") or std.mem.eql(u8, name, "fromEntries")) {
        if (std.mem.eql(u8, name, "fromEntries")) {
            const vals = try iterateValues(e, a0);
            const obj = try e.newObj(e.obj_proto);
            for (vals) |pair| {
                const kv = try iterateValues(e, pair);
                if (kv.len >= 2) try setProperty(e, .{ .obj = obj }, try toPropertyKey(e, kv[0]), kv[1]);
            }
            return .{ .obj = obj };
        }
        if (a0 != .obj) return e.typeError("Cannot convert object to primitive");
        const keys = try ownKeys(e, a0);
        var vals: std.ArrayList(Value) = .empty;
        defer vals.deinit(e.alloc);
        for (keys) |k| try vals.append(e.alloc, .{ .obj = try e.makeArray(&.{ .{ .str = k }, try getProperty(e, a0, k) }) });
        return .{ .obj = try e.makeArray(vals.items) };
    }
    if (std.mem.eql(u8, name, "assign")) {
        var target = a0;
        if (target != .obj) {
            if (target == .undefined or target == .null) return e.typeError("Cannot convert undefined or null to object");
            target = try objectCtor(e, undefined_func, .undefined, &.{target});
        }
        for (args[1..]) |src| {
            if (src == .undefined or src == .null) continue;
            const keys = try ownKeys(e, src);
            for (keys) |k| try setProperty(e, target, k, try getProperty(e, src, k));
        }
        return target;
    }
    if (std.mem.eql(u8, name, "create")) {
        const proto_val = a0;
        var proto_obj: ?*Object = null;
        if (proto_val == .obj) proto_obj = proto_val.obj else if (proto_val == .null) proto_obj = null else return e.typeError("Prototype must be an object or null");
        const o = try e.newObj(proto_obj);
        if (args.len > 1 and argAt(args, 1) == .obj) {
            const descs = argAt(args, 1);
            const keys = try ownKeys(e, descs);
            for (keys) |k| {
                const desc = try getProperty(e, descs, k);
                if (desc == .obj) {
                    const gv = try getProperty(e, desc, "get");
                    const sv = try getProperty(e, desc, "set");
                    if (isCallable(gv) or isCallable(sv)) {
                        try defineAccessor(e, o, k, if (isCallable(gv)) gv else null, if (isCallable(sv)) sv else null);
                    } else {
                        const vv = try getProperty(e, desc, "value");
                        try setProperty(e, .{ .obj = o }, k, vv);
                    }
                }
            }
        }
        return .{ .obj = o };
    }
    if (std.mem.eql(u8, name, "freeze") or std.mem.eql(u8, name, "seal") or std.mem.eql(u8, name, "preventExtensions")) return a0;
    if (std.mem.eql(u8, name, "isFrozen") or std.mem.eql(u8, name, "isSealed") or std.mem.eql(u8, name, "isExtensible")) return .{ .bool = true };
    if (std.mem.eql(u8, name, "getPrototypeOf")) {
        if (a0 != .obj) return e.typeError("Object.getPrototypeOf called on non-object");
        if (a0.obj.proto) |p| return .{ .obj = p };
        return .null;
    }
    if (std.mem.eql(u8, name, "setPrototypeOf")) {
        const target = a0;
        const proto_val = argAt(args, 1);
        if (target != .obj) return target;
        if (proto_val == .null) target.obj.proto = null else if (proto_val == .obj) target.obj.proto = proto_val.obj else return e.typeError("Prototype must be an object or null");
        return target;
    }
    if (std.mem.eql(u8, name, "hasOwn")) {
        const key = try toPropertyKey(e, argAt(args, 1));
        if (a0 != .obj) return .{ .bool = false };
        if (a0.obj.items != null and isArrayIndex(key) != null) return .{ .bool = isArrayIndex(key).? < a0.obj.items.?.items.len };
        return .{ .bool = a0.obj.props.contains(key) };
    }
    if (std.mem.eql(u8, name, "getOwnPropertyDescriptor")) {
        const key = try toPropertyKey(e, argAt(args, 1));
        if (a0 != .obj) return .undefined;
        const desc = try e.newObj(e.obj_proto);
        if (a0.obj.props.get(key)) |v| {
            try desc.props.put("value", v);
            try desc.props.put("writable", .{ .bool = true });
            try desc.props.put("enumerable", .{ .bool = true });
            try desc.props.put("configurable", .{ .bool = true });
            return .{ .obj = desc };
        }
        const getter = try findAccessor(e, a0.obj, key, true);
        const setter = try findAccessor(e, a0.obj, key, false);
        if (getter != null or setter != null) {
            if (getter) |g| try desc.props.put("get", g);
            if (setter) |s| try desc.props.put("set", s);
            try desc.props.put("enumerable", .{ .bool = true });
            try desc.props.put("configurable", .{ .bool = true });
            return .{ .obj = desc };
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "defineProperty")) {
        const desc_val = argAt(args, 2);
        const key = try toPropertyKey(e, argAt(args, 1));
        if (a0 != .obj) return e.typeError("Object.defineProperty called on non-object");
        if (desc_val == .obj) {
            const gv = try getProperty(e, desc_val, "get");
            const sv = try getProperty(e, desc_val, "set");
            if (isCallable(gv) or isCallable(sv)) {
                try defineAccessor(e, a0.obj, key, if (isCallable(gv)) gv else null, if (isCallable(sv)) sv else null);
            } else {
                const vv = try getProperty(e, desc_val, "value");
                try setProperty(e, a0, key, vv);
            }
        }
        return a0;
    }
    if (std.mem.eql(u8, name, "defineProperties")) {
        const descs = argAt(args, 1);
        if (a0 == .obj and descs == .obj) {
            const keys = try ownKeys(e, descs);
            for (keys) |k| {
                const desc = try getProperty(e, descs, k);
                _ = try objectStatic(e, func, .undefined, &.{ a0, .{ .str = k }, desc });
            }
        }
        return a0;
    }
    return .undefined;
}
fn mathMethod(e: *Engine, func: *Object, _: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    const nums = struct {
        fn get(e2: *Engine, a: []const Value, i: usize) Error!f64 {
            return toNumber(e2, argAt(a, i));
        }
    };
    if (std.mem.eql(u8, name, "random")) {
        const v = randU64(e);
        return .{ .num = @as(f64, @floatFromInt(v)) / 18446744073709551616.0 };
    }
    if (std.mem.eql(u8, name, "max") or std.mem.eql(u8, name, "min")) {
        var best: f64 = if (std.mem.eql(u8, name, "max")) -std.math.inf(f64) else std.math.inf(f64);
        if (args.len == 0) return .{ .num = best };
        for (args) |a| {
            const n = try toNumber(e, a);
            if (std.math.isNan(n)) return .{ .num = std.math.nan(f64) };
            if (std.mem.eql(u8, name, "max")) best = @max(best, n) else best = @min(best, n);
        }
        return .{ .num = best };
    }
    if (std.mem.eql(u8, name, "imul")) {
        const a = try toInt32(e, argAt(args, 0));
        const b = try toInt32(e, argAt(args, 1));
        return .{ .num = @floatFromInt(@as(i32, @intCast(@as(u32, @bitCast(a)) *% @as(u32, @bitCast(b))))) };
    }
    if (std.mem.eql(u8, name, "clz32")) {
        const u = @as(u32, @bitCast(try toInt32(e, argAt(args, 0))));
        if (u == 0) return .{ .num = 32 };
        return .{ .num = @floatFromInt(@clz(u)) };
    }
    const a = try nums.get(e, args, 0);
    const b = try nums.get(e, args, 1);
    const r: f64 = if (std.mem.eql(u8, name, "abs")) @abs(a)
        else if (std.mem.eql(u8, name, "ceil")) @ceil(a)
        else if (std.mem.eql(u8, name, "floor")) @floor(a)
        else if (std.mem.eql(u8, name, "round")) @round(a)
        else if (std.mem.eql(u8, name, "trunc")) @trunc(a)
        else if (std.mem.eql(u8, name, "sign")) (if (a > 0) @as(f64, 1) else if (a < 0) -1 else a)
        else if (std.mem.eql(u8, name, "pow")) std.math.pow(f64, a, b)
        else if (std.mem.eql(u8, name, "sqrt")) std.math.sqrt(a)
        else if (std.mem.eql(u8, name, "exp")) std.math.exp(a)
        else if (std.mem.eql(u8, name, "log")) std.math.log(f64, std.math.e, a)
        else if (std.mem.eql(u8, name, "log2")) std.math.log2(a)
        else if (std.mem.eql(u8, name, "log10")) std.math.log10(a)
        else if (std.mem.eql(u8, name, "sin")) std.math.sin(a)
        else if (std.mem.eql(u8, name, "cos")) std.math.cos(a)
        else if (std.mem.eql(u8, name, "tan")) std.math.tan(a)
        else if (std.mem.eql(u8, name, "asin")) std.math.asin(a)
        else if (std.mem.eql(u8, name, "acos")) std.math.acos(a)
        else if (std.mem.eql(u8, name, "atan")) std.math.atan(a)
        else if (std.mem.eql(u8, name, "atan2")) std.math.atan2(b, a)
        else if (std.mem.eql(u8, name, "sinh")) std.math.sinh(a)
        else if (std.mem.eql(u8, name, "cosh")) std.math.cosh(a)
        else if (std.mem.eql(u8, name, "tanh")) std.math.tanh(a)
        else if (std.mem.eql(u8, name, "hypot")) blk: {
            var s: f64 = a * a;
            for (args[1..]) |x| {
                const n = try toNumber(e, x);
                s += n * n;
            }
            break :blk std.math.sqrt(s);
        }
        else if (std.mem.eql(u8, name, "fround")) @as(f64, @floatCast(@as(f32, @floatCast(a))))
        else a;
    return .{ .num = r };
}
fn jsonParseNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const s = try toStringE(e, argAt(args, 0));
    const reviver = argAt(args, 1);
    var p: JsonParser = .{ .e = e, .src = s };
    const v = try p.parseValue();
    p.skipWs();
    if (p.pos != p.src.len) return e.syntaxError("Unexpected token in JSON");
    if (isCallable(reviver) and v == .obj) {
        _ = try jsonRevive(e, v, reviver);
        return v;
    }
    return v;
}
fn jsonRevive(e: *Engine, obj_val: Value, reviver: Value) Error!void {
    if (obj_val != .obj) return;
    if (obj_val.obj.items) |items| {
        for (items.items, 0..) |it, i| {
            if (it == .obj) try jsonRevive(e, it, reviver);
            const key = try std.fmt.allocPrint(e.alloc, "{d}", .{i});
            const cur = try getProperty(e, obj_val, key);
            const nv = try callValue(e, reviver, obj_val, &.{ .{ .str = key }, cur });
            try setProperty(e, obj_val, key, nv);
        }
        return;
    }
    const keys = try ownKeys(e, obj_val);
    for (keys) |k| {
        const cur = try getProperty(e, obj_val, k);
        if (cur == .obj) try jsonRevive(e, cur, reviver);
        const nv = try callValue(e, reviver, obj_val, &.{ .{ .str = k }, cur });
        try setProperty(e, obj_val, k, nv);
    }
}
const JsonParser = struct {
    e: *Engine,
    src: []const u8,
    pos: usize = 0,
    fn skipWs(self: *JsonParser) void {
        while (self.pos < self.src.len and (self.src[self.pos] == ' ' or self.src[self.pos] == '\t' or self.src[self.pos] == '\n' or self.src[self.pos] == '\r')) self.pos += 1;
    }
    fn parseValue(self: *JsonParser) Error!Value {
        self.skipWs();
        if (self.pos >= self.src.len) return self.e.syntaxError("Unexpected end of JSON");
        return switch (self.src[self.pos]) {
            '{' => try self.parseObject(),
            '[' => try self.parseArray(),
            '"' => .{ .str = try self.parseString() },
            't' => try self.expectLit("true", .{ .bool = true }),
            'f' => try self.expectLit("false", .{ .bool = false }),
            'n' => try self.expectLit("null", .null),
            else => try self.parseNumber(),
        };
    }
    fn expectLit(self: *JsonParser, lit: []const u8, v: Value) Error!Value {
        if (!std.mem.startsWith(u8, self.src[self.pos..], lit)) return self.e.syntaxError("Unexpected token in JSON");
        self.pos += lit.len;
        return v;
    }
    fn parseObject(self: *JsonParser) Error!Value {
        self.pos += 1;
        const obj = try self.e.newObj(self.e.obj_proto);
        self.skipWs();
        if (self.pos < self.src.len and self.src[self.pos] == '}') {
            self.pos += 1;
            return .{ .obj = obj };
        }
        while (true) {
            self.skipWs();
            if (self.pos >= self.src.len or self.src[self.pos] != '"') return self.e.syntaxError("Expected string key in JSON");
            const key = try self.parseString();
            self.skipWs();
            if (self.pos >= self.src.len or self.src[self.pos] != ':') return self.e.syntaxError("Expected ':' in JSON");
            self.pos += 1;
            const v = try self.parseValue();
            try obj.props.put(key, v);
            self.skipWs();
            if (self.pos < self.src.len and self.src[self.pos] == ',') {
                self.pos += 1;
                continue;
            }
            if (self.pos < self.src.len and self.src[self.pos] == '}') {
                self.pos += 1;
                break;
            }
            return self.e.syntaxError("Expected ',' or '}' in JSON");
        }
        return .{ .obj = obj };
    }
    fn parseArray(self: *JsonParser) Error!Value {
        self.pos += 1;
        var items: std.ArrayList(Value) = .empty;
        defer items.deinit(self.e.alloc);
        self.skipWs();
        if (self.pos < self.src.len and self.src[self.pos] == ']') {
            self.pos += 1;
            return .{ .obj = try self.e.makeArray(&.{}) };
        }
        while (true) {
            const v = try self.parseValue();
            try items.append(self.e.alloc, v);
            self.skipWs();
            if (self.pos < self.src.len and self.src[self.pos] == ',') {
                self.pos += 1;
                continue;
            }
            if (self.pos < self.src.len and self.src[self.pos] == ']') {
                self.pos += 1;
                break;
            }
            return self.e.syntaxError("Expected ',' or ']' in JSON");
        }
        return .{ .obj = try self.e.makeArray(items.items) };
    }
    fn parseString(self: *JsonParser) Error![]const u8 {
        self.pos += 1;
        var out: std.Io.Writer.Allocating = .init(self.e.alloc);
        const w = &out.writer;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            self.pos += 1;
            if (c == '"') return out.toOwnedSlice();
            if (c == '\\') {
                if (self.pos >= self.src.len) break;
                const esc = self.src[self.pos];
                self.pos += 1;
                switch (esc) {
                    '"' => try w.writeByte('"'),
                    '\\' => try w.writeByte('\\'),
                    '/' => try w.writeByte('/'),
                    'b' => try w.writeByte(8),
                    'f' => try w.writeByte(0x0c),
                    'n' => try w.writeByte('\n'),
                    'r' => try w.writeByte('\r'),
                    't' => try w.writeByte('\t'),
                    'u' => {
                        var v = try self.readHex4();
                        if (v >= 0xD800 and v <= 0xDBFF and self.pos + 1 < self.src.len and self.src[self.pos] == '\\' and self.src[self.pos + 1] == 'u') {
                            const save = self.pos;
                            self.pos += 2;
                            const lo = try self.readHex4();
                            if (lo >= 0xDC00 and lo <= 0xDFFF) {
                                v = 0x10000 + (((v - 0xD800) << 10) | (lo - 0xDC00));
                            } else self.pos = save;
                        }
                        try w.print("{u}", .{@as(u21, @intCast(v))});
                    },
                    else => return self.e.syntaxError("Invalid escape in JSON string"),
                }
                continue;
            }
            try w.writeByte(c);
        }
        return self.e.syntaxError("Unterminated JSON string");
    }
    fn readHex4(self: *JsonParser) Error!u32 {
        if (self.pos + 4 > self.src.len) return self.e.syntaxError("Invalid unicode escape");
        const v = std.fmt.parseInt(u32, self.src[self.pos .. self.pos + 4], 16) catch return self.e.syntaxError("Invalid unicode escape");
        self.pos += 4;
        return v;
    }
    fn parseNumber(self: *JsonParser) Error!Value {
        const start = self.pos;
        if (self.pos < self.src.len and self.src[self.pos] == '-') self.pos += 1;
        while (self.pos < self.src.len and (std.ascii.isDigit(self.src[self.pos]) or self.src[self.pos] == '.' or
            self.src[self.pos] == 'e' or self.src[self.pos] == 'E' or self.src[self.pos] == '+' or self.src[self.pos] == '-')) self.pos += 1;
        if (self.pos == start) return self.e.syntaxError("Unexpected token in JSON");
        const v = std.fmt.parseFloat(f64, self.src[start..self.pos]) catch return self.e.syntaxError("Invalid number in JSON");
        return .{ .num = v };
    }
};
fn jsonStringifyNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const v = argAt(args, 0);
    const replacer = argAt(args, 1);
    var indent_str: []const u8 = "";
    if (args.len > 2) {
        const sp = argAt(args, 2);
        if (sp == .num) {
            const clamped = if (std.math.isNan(sp.num)) @as(f64, 0) else std.math.clamp(sp.num, 0, 10);
            const n: usize = @intFromFloat(clamped);
            const buf = try e.alloc.alloc(u8, n);
            @memset(buf, ' ');
            indent_str = buf;
        } else if (sp == .str) {
            indent_str = sp.str[0..@min(10, sp.str.len)];
        }
    }
    const holder = try e.newObj(e.obj_proto);
    try holder.props.put("", v);
    var out: std.Io.Writer.Allocating = .init(e.alloc);
    const ok = try jsonWrite(e, &out.writer, v, indent_str, 0, replacer, "", .{ .obj = holder });
    if (!ok) return .undefined;
    return .{ .str = try out.toOwnedSlice() };
}
fn jsonWrite(e: *Engine, w: *std.Io.Writer, v_in: Value, indent_str: []const u8, depth: usize, replacer: Value, key: []const u8, holder: Value) Error!bool {
    var v = v_in;
    if (isCallable(replacer)) {
        v = try callValue(e, replacer, holder, &.{ .{ .str = key }, v });
    }
    if (v == .obj) {
        const to_json = try getProperty(e, v, "toJSON");
        if (isCallable(to_json)) {
            v = try callValue(e, to_json, v, &.{.{ .str = key }});
        }
    }
    switch (v) {
        .undefined => return false,
        .null => {
            try w.writeAll("null");
            return true;
        },
        .bool => |b| {
            try w.writeAll(if (b) "true" else "false");
            return true;
        },
        .num => |n| {
            if (std.math.isNan(n) or std.math.isInf(n)) {
                try w.writeAll("null");
                return true;
            }
            try w.writeAll(try numToString(e, n));
            return true;
        },
        .str => |s| {
            try writeJsonString(e, w, s);
            return true;
        },
        .obj => |o| {
            if (o.func != null) return false;
            if (o.items) |items| {
                if (items.items.len == 0) {
                    try w.writeAll("[]");
                    return true;
                }
                try w.writeByte('[');
                for (items.items, 0..) |it, i| {
                    if (i > 0) try w.writeByte(',');
                    if (indent_str.len > 0) {
                        try w.writeByte('\n');
                        try writeIndent(w, indent_str, depth + 1);
                    }
                    const ikey = try std.fmt.allocPrint(e.alloc, "{d}", .{i});
                    const ok = try jsonWrite(e, w, it, indent_str, depth + 1, replacer, ikey, v);
                    if (!ok) try w.writeAll("null");
                }
                if (indent_str.len > 0) {
                    try w.writeByte('\n');
                    try writeIndent(w, indent_str, depth);
                }
                try w.writeByte(']');
                return true;
            }
            const keys = try ownKeys(e, v);
            var first = true;
            try w.writeByte('{');
            for (keys) |k| {
                const pv = try getProperty(e, v, k);
                var sub = std.Io.Writer.Allocating.init(e.alloc);
                const ok = try jsonWrite(e, &sub.writer, pv, indent_str, depth + 1, replacer, k, v);
                if (!ok) continue;
                if (!first) try w.writeByte(',');
                first = false;
                if (indent_str.len > 0) {
                    try w.writeByte('\n');
                    try writeIndent(w, indent_str, depth + 1);
                }
                try writeJsonString(e, w, k);
                if (indent_str.len > 0) try w.writeAll(": ") else try w.writeByte(':');
                try w.writeAll(try sub.toOwnedSlice());
            }
            if (!first and indent_str.len > 0) {
                try w.writeByte('\n');
                try writeIndent(w, indent_str, depth);
            }
            try w.writeByte('}');
            return true;
        },
    }
}
fn writeIndent(w: *std.Io.Writer, indent_str: []const u8, depth: usize) Error!void {
    var i: usize = 0;
    while (i < depth) : (i += 1) try w.writeAll(indent_str);
}
fn writeJsonString(e: *Engine, w: *std.Io.Writer, s: []const u8) Error!void {
    _ = e;
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            8 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            else => {
                if (c < 0x20) {
                    try w.print("\\u{d:0>4}", .{c});
                } else try w.writeByte(c);
            },
        }
    }
    try w.writeByte('"');
}
fn consoleLogNative(e: *Engine, func: *Object, _: Value, args: []const Value) Error!Value {
    _ = func;
    var out: std.Io.Writer.Allocating = .init(e.alloc);
    for (args, 0..) |a, i| {
        if (i > 0) try out.writer.writeByte(' ');
        try out.writer.writeAll(try toStringE(e, a));
    }
    e.log(try out.toOwnedSlice());
    return .undefined;
}
fn consoleAssertNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    if (args.len > 0 and truthy(argAt(args, 0))) return .undefined;
    var out: std.Io.Writer.Allocating = .init(e.alloc);
    try out.writer.writeAll("Assertion failed");
    if (args.len > 1) {
        try out.writer.writeByte(' ');
        try out.writer.writeAll(try toStringE(e, argAt(args, 1)));
    }
    e.log(try out.toOwnedSlice());
    return .undefined;
}
fn performanceNowNative(e: *Engine, _: *Object, _: Value, _: []const Value) Error!Value {
    return .{ .num = e.nowMs() };
}
fn bytesFromValue(e: *Engine, v: Value) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(e.alloc);
    if (v == .str) {
        try out.appendSlice(e.alloc, v.str);
        return out.toOwnedSlice(e.alloc);
    }
    if (v == .obj and v.obj.items != null) {
        for (v.obj.items.?.items) |it| {
            const n = try toNumber(e, it);
            try out.append(e.alloc, @intCast(@as(u32, @intFromFloat(@floor(n))) & 0xFF));
        }
        return out.toOwnedSlice(e.alloc);
    }
    if (v == .obj) {
        const bv = try getProperty(e, v, "buffer");
        if (bv == .obj and bv.obj.items != null) return bytesFromValue(e, bv);
        const lv = try getProperty(e, v, "length");
        if (lv == .num) {
            var i: usize = 0;
            const n: usize = @intFromFloat(lv.num);
            while (i < n) : (i += 1) {
                const key = try std.fmt.allocPrint(e.alloc, "{d}", .{i});
                const item = try getProperty(e, v, key);
                const num = try toNumber(e, item);
                try out.append(e.alloc, @intCast(@as(u32, @intFromFloat(@floor(num))) & 0xFF));
            }
            return out.toOwnedSlice(e.alloc);
        }
    }
    const s = try toStringE(e, v);
    try out.appendSlice(e.alloc, s);
    return out.toOwnedSlice(e.alloc);
}
fn cryptoGetRandomNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const a0 = argAt(args, 0);
    if (a0 != .obj) return e.typeError("getRandomValues requires an array");
    const items = try ensureItems(e, a0.obj);
    for (items.items) |*it| it.* = .{ .num = @floatFromInt(@as(u8, @intCast(randU64(e) & 0xFF))) };
    return a0;
}
fn cryptoUuidNative(e: *Engine, _: *Object, _: Value, _: []const Value) Error!Value {
    var b: [16]u8 = undefined;
    for (&b) |*bb| bb.* = @intCast(randU64(e) & 0xFF);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    return .{ .str = try std.fmt.allocPrint(e.alloc, "{x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{ b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15] }) };
}
fn cryptoDigestNative(e: *Engine, func: *Object, _: Value, args: []const Value) Error!Value {
    const p = try makePromiseObject(e);
    const fname = func.func.?.name;
    if (std.mem.eql(u8, fname, "digest")) {
        const algo = try toStringE(e, argAt(args, 0));
        const data = try bytesFromValue(e, argAt(args, 1));
        var hash_bytes: std.ArrayList(Value) = .empty;
        defer hash_bytes.deinit(e.alloc);
        if (std.mem.indexOf(u8, algo, "512") != null) {
            var digest: [64]u8 = undefined;
            std.crypto.hash.sha2.Sha512.hash(data, &digest, .{});
            for (digest) |bb| try hash_bytes.append(e.alloc, .{ .num = @floatFromInt(bb) });
        } else if (std.mem.indexOf(u8, algo, "384") != null) {
            var digest: [48]u8 = undefined;
            std.crypto.hash.sha2.Sha384.hash(data, &digest, .{});
            for (digest) |bb| try hash_bytes.append(e.alloc, .{ .num = @floatFromInt(bb) });
        } else {
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
            for (digest) |bb| try hash_bytes.append(e.alloc, .{ .num = @floatFromInt(bb) });
        }
        resolvePromise(e, p, .{ .obj = try e.makeArray(hash_bytes.items) });
        return .{ .obj = p };
    }
    if (std.mem.eql(u8, fname, "verify")) {
        resolvePromise(e, p, .{ .bool = false });
        return .{ .obj = p };
    }
    const empty = try e.emptyArray();
    resolvePromise(e, p, .{ .obj = empty });
    return .{ .obj = p };
}
fn reflectMethod(e: *Engine, func: *Object, _: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    const target = argAt(args, 0);
    if (std.mem.eql(u8, name, "get")) {
        const key = try toPropertyKey(e, argAt(args, 1));
        const recv = if (args.len > 2) argAt(args, 2) else target;
        _ = recv;
        return getProperty(e, target, key);
    }
    if (std.mem.eql(u8, name, "set")) {
        const key = try toPropertyKey(e, argAt(args, 1));
        try setProperty(e, target, key, argAt(args, 2));
        return .{ .bool = true };
    }
    if (std.mem.eql(u8, name, "has")) {
        const key = try toPropertyKey(e, argAt(args, 1));
        return .{ .bool = try hasProperty(e, target, key) };
    }
    if (std.mem.eql(u8, name, "ownKeys")) {
        const keys = try ownKeys(e, target);
        var vals: std.ArrayList(Value) = .empty;
        defer vals.deinit(e.alloc);
        for (keys) |k| try vals.append(e.alloc, .{ .str = k });
        return .{ .obj = try e.makeArray(vals.items) };
    }
    if (std.mem.eql(u8, name, "apply")) {
        const arr = try materializeArrayLike(e, argAt(args, 2));
        return callValue(e, target, argAt(args, 1), arr);
    }
    if (std.mem.eql(u8, name, "construct")) {
        const arr = try materializeArrayLike(e, argAt(args, 1));
        return constructValue(e, target, arr);
    }
    if (std.mem.eql(u8, name, "defineProperty")) {
        _ = try objectStatic(e, try getFuncNamed(e, "defineProperty"), .undefined, args);
        return .{ .bool = true };
    }
    if (std.mem.eql(u8, name, "deleteProperty")) {
        const key = try toPropertyKey(e, argAt(args, 1));
        return .{ .bool = try deleteProperty(e, target, key) };
    }
    if (std.mem.eql(u8, name, "getPrototypeOf")) {
        if (target != .obj) return e.typeError("Reflect.getPrototypeOf called on non-object");
        if (target.obj.proto) |p| return .{ .obj = p };
        return .null;
    }
    if (std.mem.eql(u8, name, "setPrototypeOf")) {
        const proto_val = argAt(args, 1);
        if (target == .obj) {
            if (proto_val == .null) target.obj.proto = null else if (proto_val == .obj) target.obj.proto = proto_val.obj;
        }
        return .{ .bool = true };
    }
    if (std.mem.eql(u8, name, "preventExtensions")) return .{ .bool = true };
    if (std.mem.eql(u8, name, "isExtensible")) return .{ .bool = true };
    if (std.mem.eql(u8, name, "getOwnPropertyDescriptor")) {
        return objectStatic(e, try getFuncNamed(e, "getOwnPropertyDescriptor"), .undefined, &.{ target, argAt(args, 1) });
    }
    return .undefined;
}
fn percentEncode(e: *Engine, s: []const u8, keep_reserved: bool) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(e.alloc);
    for (s) |c| {
        const unreserved = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '!' or c == '~' or c == '*' or c == '\'' or c == '(' or c == ')';
        const reserved_keep = keep_reserved and (c == ';' or c == '/' or c == '?' or c == ':' or c == '@' or c == '&' or c == '=' or c == '+' or c == '$' or c == ',' or c == '#');
        if (unreserved or reserved_keep or c == '%') {
            try out.writer.writeByte(c);
        } else {
            try out.writer.print("%{X:0>2}", .{c});
        }
    }
    return out.toOwnedSlice();
}
fn percentDecode(e: *Engine, s: []const u8, plus_space: bool) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(e.alloc);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '%' and i + 2 < s.len) {
            const hex = s[i + 1 .. i + 3];
            const v = std.fmt.parseInt(u8, hex, 16) catch {
                try out.append(e.alloc, s[i]);
                i += 1;
                continue;
            };
            try out.append(e.alloc, v);
            i += 3;
            continue;
        }
        if (plus_space and s[i] == '+') {
            try out.append(e.alloc, ' ');
            i += 1;
            continue;
        }
        try out.append(e.alloc, s[i]);
        i += 1;
    }
    return out.toOwnedSlice(e.alloc);
}
fn encodeUriNative(e: *Engine, func: *Object, _: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    const s = try toStringE(e, argAt(args, 0));
    if (std.mem.startsWith(u8, name, "encodeURI") and !std.mem.eql(u8, name, "encodeURIComponent")) {
        return .{ .str = try percentEncode(e, s, true) };
    }
    return .{ .str = try percentEncode(e, s, false) };
}
fn decodeUriNative(e: *Engine, func: *Object, _: Value, args: []const Value) Error!Value {
    _ = func;
    const s = try toStringE(e, argAt(args, 0));
    return .{ .str = try percentDecode(e, s, false) };
}
fn btoaNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const s = try toStringE(e, argAt(args, 0));
    const out_len = std.base64.standard.Encoder.calcSize(s.len);
    const dest = try e.alloc.alloc(u8, out_len);
    const encoded = std.base64.standard.Encoder.encode(dest, s);
    return .{ .str = encoded };
}
fn atobNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const s_in = try toStringE(e, argAt(args, 0));
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(e.alloc);
    for (s_in) |c| {
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') continue;
        try clean.append(e.alloc, c);
    }
    const out_len = std.base64.standard.Decoder.calcSizeForSlice(clean.items) catch return e.syntaxError("Invalid base64 string");
    const dest = try e.alloc.alloc(u8, out_len);
    std.base64.standard.Decoder.decode(dest, clean.items) catch return e.syntaxError("Invalid base64 string");
    return .{ .str = dest };
}
fn structuredCloneNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const v = argAt(args, 0);
    return cloneValue(e, v);
}
fn cloneValue(e: *Engine, v: Value) Error!Value {
    if (v != .obj) return v;
    const o = v.obj;
    if (o.func != null) return e.typeError("could not be cloned");
    if (o.items) |items| {
        var out: std.ArrayList(Value) = .empty;
        defer out.deinit(e.alloc);
        for (items.items) |it| try out.append(e.alloc, try cloneValue(e, it));
        const arr = try e.makeArray(out.items);
        arr.kind_tag = o.kind_tag;
        return .{ .obj = arr };
    }
    const no = try e.newObj(o.proto);
    no.kind_tag = o.kind_tag;
    no.text = o.text;
    no.num_val = o.num_val;
    var it = o.props.iterator();
    while (it.next()) |en| {
        try no.props.put(en.key_ptr.*, try cloneValue(e, en.value_ptr.*));
    }
    return .{ .obj = no };
}
fn globalEvalNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const s = try toStringE(e, argAt(args, 0));
    return evalScriptEnv(e, s, e.global_env);
}
fn setTimeoutNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const cb = argAt(args, 0);
    const delay = if (args.len > 1) try toNumber(e, argAt(args, 1)) else 0;
    if (e.timer_hook) |h| {
        const id = h(e.timer_ctx.?, e, cb, delay, false);
        return .{ .num = @floatFromInt(id) };
    }
    if (cb == .obj and cb.obj.func != null) {
        try e.enqueueMicro(cb, .undefined, .undefined);
    } else if (cb == .str) {
        _ = evalScript(e, cb.str) catch {};
    }
    return .{ .num = 1 };
}
fn setIntervalNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const cb = argAt(args, 0);
    const delay = if (args.len > 1) try toNumber(e, argAt(args, 1)) else 0;
    if (e.timer_hook) |h| {
        const id = h(e.timer_ctx.?, e, cb, delay, true);
        return .{ .num = @floatFromInt(id) };
    }
    return .{ .num = 1 };
}
fn clearTimeoutNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    if (e.clear_timer_hook) |h| {
        const n = try toNumber(e, argAt(args, 0));
        if (n >= 0 and n < 4294967296) h(e.timer_ctx.?, @intFromFloat(n));
    }
    return .undefined;
}
fn queueMicrotaskNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const cb = argAt(args, 0);
    if (!isCallable(cb)) return e.typeError("queueMicrotask requires a function");
    try e.enqueueMicro(cb, .undefined, .undefined);
    return .undefined;
}
fn rafNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const cb = argAt(args, 0);
    if (!isCallable(cb)) return .{ .num = 0 };
    if (e.timer_hook) |h| {
        const id = h(e.timer_ctx.?, e, cb, 16, false);
        return .{ .num = @floatFromInt(id) };
    }
    try e.enqueueMicro(cb, .undefined, .{ .num = e.nowMs() });
    return .{ .num = 1 };
}
fn parseIntNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    return parseIntImpl(e, args);
}
fn parseFloatNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    return parseFloatImpl(e, args);
}
fn isNanNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const n = try toNumber(e, argAt(args, 0));
    return .{ .bool = std.math.isNan(n) };
}
fn isFiniteNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const n = try toNumber(e, argAt(args, 0));
    return .{ .bool = !std.math.isNan(n) and !std.math.isInf(n) };
}
fn alertNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    _ = try toStringE(e, argAt(args, 0));
    return .undefined;
}
fn confirmNative(_: *Engine, _: *Object, _: Value, _: []const Value) Error!Value {
    return .{ .bool = false };
}
fn promptNative(_: *Engine, _: *Object, _: Value, _: []const Value) Error!Value {
    return .null;
}
const UrlParts = struct {
    scheme: []const u8 = "",
    host: []const u8 = "",
    port: ?[]const u8 = null,
    path: []const u8 = "",
    query: ?[]const u8 = null,
    frag: ?[]const u8 = null,
    is_opaque: bool = false,
};
fn parseAuthority(authority: []const u8) struct { host: []const u8, port: ?[]const u8 } {
    var host = authority;
    var port: ?[]const u8 = null;
    if (std.mem.lastIndexOfScalar(u8, authority, ':')) |ci| {
        var all_digit = true;
        for (authority[ci + 1 ..]) |c| if (!std.ascii.isDigit(c)) {
            all_digit = false;
        };
        if (all_digit and ci + 1 < authority.len) {
            host = authority[0..ci];
            port = authority[ci + 1 ..];
        }
    }
    if (host.len >= 2 and host[0] == '[') {
        if (std.mem.indexOfScalar(u8, host, ']')) |end| {
            host = host[0 .. end + 1];
        }
    }
    return .{ .host = host, .port = port };
}
fn parseUrlParts(s: []const u8) ?UrlParts {
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return null;
    if (colon == 0) return null;
    for (s[0..colon], 0..) |c, i| {
        const ok = if (i == 0) std.ascii.isAlphabetic(c) else std.ascii.isAlphanumeric(c) or c == '+' or c == '-' or c == '.';
        if (!ok) return null;
    }
    var rest = s[colon + 1 ..];
    var frag: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, rest, '#')) |fi| {
        frag = rest[fi + 1 ..];
        rest = rest[0..fi];
    }
    var query: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, rest, '?')) |qi| {
        query = rest[qi + 1 ..];
        rest = rest[0..qi];
    }
    if (std.mem.startsWith(u8, rest, "//")) {
        rest = rest[2..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const auth = parseAuthority(rest[0..slash]);
        const path = if (slash < rest.len) rest[slash..] else "";
        return .{ .scheme = s[0..colon], .host = auth.host, .port = auth.port, .path = path, .query = query, .frag = frag };
    }
    return .{ .scheme = s[0..colon], .path = rest, .query = query, .frag = frag, .is_opaque = true };
}
fn removeDotSegments(alloc: std.mem.Allocator, path: []const u8) Error![]const u8 {
    var segs: std.ArrayList([]const u8) = .empty;
    defer segs.deinit(alloc);
    var it = std.mem.splitScalar(u8, path, '/');
    const absolute = path.len > 0 and path[0] == '/';
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (segs.items.len > 0) _ = segs.pop();
            continue;
        }
        try segs.append(alloc, seg);
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    if (absolute) try out.writer.writeByte('/');
    for (segs.items, 0..) |seg, i| {
        if (i > 0) try out.writer.writeByte('/');
        try out.writer.writeAll(seg);
    }
    if (std.mem.endsWith(u8, path, "/") and segs.items.len > 0 and out.written().len > 0 and out.written()[out.written().len - 1] != '/') {
        try out.writer.writeByte('/');
    }
    if (out.written().len == 0 and absolute) return "/";
    return out.toOwnedSlice();
}
fn resolveUrlParts(e: *Engine, s: []const u8, base: ?UrlParts) Error!UrlParts {
    if (parseUrlParts(s)) |p| return p;
    const b = base orelse return e.syntaxError("Invalid URL");
    if (std.mem.startsWith(u8, s, "//")) {
        var rest = s[2..];
        var frag: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, rest, '#')) |fi| {
            frag = rest[fi + 1 ..];
            rest = rest[0..fi];
        }
        var query: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, rest, '?')) |qi| {
            query = rest[qi + 1 ..];
            rest = rest[0..qi];
        }
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const auth = parseAuthority(rest[0..slash]);
        const raw_path = if (slash < rest.len) rest[slash..] else "/";
        return .{ .scheme = b.scheme, .host = auth.host, .port = auth.port, .path = try removeDotSegments(e.alloc, raw_path), .query = query, .frag = frag };
    }
    var frag: ?[]const u8 = null;
    var main = s;
    if (std.mem.indexOfScalar(u8, main, '#')) |fi| {
        frag = main[fi + 1 ..];
        main = main[0..fi];
    }
    if (main.len == 0) {
        return .{ .scheme = b.scheme, .host = b.host, .port = b.port, .path = b.path, .query = b.query, .frag = frag };
    }
    if (main[0] == '?') {
        return .{ .scheme = b.scheme, .host = b.host, .port = b.port, .path = b.path, .query = main[1..], .frag = frag };
    }
    var query: ?[]const u8 = null;
    var path_part = main;
    if (std.mem.indexOfScalar(u8, main, '?')) |qi| {
        query = main[qi + 1 ..];
        path_part = main[0..qi];
    }
    if (path_part.len > 0 and path_part[0] == '/') {
        return .{ .scheme = b.scheme, .host = b.host, .port = b.port, .path = try removeDotSegments(e.alloc, path_part), .query = query, .frag = frag };
    }
    const base_path = if (b.path.len == 0) "/" else b.path;
    const last_slash = std.mem.lastIndexOfScalar(u8, base_path, '/') orelse 0;
    const merged = try std.mem.concat(e.alloc, u8, &.{ base_path[0 .. last_slash + 1], path_part });
    return .{ .scheme = b.scheme, .host = b.host, .port = b.port, .path = try removeDotSegments(e.alloc, merged), .query = query, .frag = frag };
}
fn urlHref(e: *Engine, p: UrlParts) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(e.alloc);
    const w = &out.writer;
    try w.writeAll(p.scheme);
    try w.writeByte(':');
    if (!p.is_opaque) {
        try w.writeAll("//");
        try w.writeAll(p.host);
        if (p.port) |port| {
            try w.writeByte(':');
            try w.writeAll(port);
        }
        try w.writeAll(if (p.path.len == 0) "/" else p.path);
    } else {
        try w.writeAll(p.path);
    }
    if (p.query) |q| {
        try w.writeByte('?');
        try w.writeAll(q);
    }
    if (p.frag) |f| {
        try w.writeByte('#');
        try w.writeAll(f);
    }
    return out.toOwnedSlice();
}
fn makeUrlObject(e: *Engine, func: *Object, this: Value, p: UrlParts) Error!Value {
    var proto: ?*Object = ctorPrototype(e, func) orelse e.obj_proto;
    _ = &proto;
    const o = if (this == .obj and this.obj.kind_tag.len == 0) this.obj else try e.newObj(proto);
    o.kind_tag = "URL";
    o.proto = proto;
    const href = try urlHref(e, p);
    try o.props.put("href", .{ .str = href });
    try o.props.put("protocol", .{ .str = try std.mem.concat(e.alloc, u8, &.{ p.scheme, ":" }) });
    try o.props.put("host", .{ .str = if (p.port) |port| try std.mem.concat(e.alloc, u8, &.{ p.host, ":", port }) else p.host });
    try o.props.put("hostname", .{ .str = p.host });
    try o.props.put("port", .{ .str = p.port orelse "" });
    try o.props.put("pathname", .{ .str = if (p.is_opaque) p.path else (if (p.path.len == 0) "/" else p.path) });
    try o.props.put("search", .{ .str = if (p.query) |q| try std.mem.concat(e.alloc, u8, &.{ "?", q }) else "" });
    try o.props.put("hash", .{ .str = if (p.frag) |f| try std.mem.concat(e.alloc, u8, &.{ "#", f }) else "" });
    const origin = if (p.is_opaque) "null" else try std.mem.concat(e.alloc, u8, &.{
        p.scheme, "://", p.host, if (p.port) |port| try std.mem.concat(e.alloc, u8, &.{ ":", port }) else "",
    });
    try o.props.put("origin", .{ .str = origin });
    const params = try makeSearchParams(e, p.query orelse "", .{ .obj = o });
    try o.props.put("searchParams", params);
    try o.props.put("toString", .{ .obj = try e.makeNative("toString", 0, urlToStringNative) });
    try o.props.put("toJSON", .{ .obj = try e.makeNative("toJSON", 0, urlToStringNative) });
    return .{ .obj = o };
}
fn urlToStringNative(e: *Engine, _: *Object, this: Value, _: []const Value) Error!Value {
    const href = try getProperty(e, this, "href");
    return .{ .str = try toStringE(e, href) };
}
fn urlCtor(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    if (this == .undefined or this == .null or this == .bool or this == .num or this == .str) {
        if (this == .obj) {} else return e.typeError("URL constructor requires new");
    }
    const input = try toStringE(e, argAt(args, 0));
    var base_parts: ?UrlParts = null;
    if (args.len > 1 and argAt(args, 1) != .undefined) {
        const bv = argAt(args, 1);
        if (bv == .obj and std.mem.eql(u8, bv.obj.kind_tag, "URL")) {
            const href = try toStringE(e, try getProperty(e, bv, "href"));
            base_parts = parseUrlParts(href);
        } else {
            const bs = try toStringE(e, bv);
            base_parts = parseUrlParts(bs);
        }
        if (base_parts == null) return e.syntaxError("Invalid URL");
    }
    const p = try resolveUrlParts(e, input, base_parts);
    return makeUrlObject(e, func, this, p);
}
fn queryPairs(e: *Engine, q: []const u8) Error![]Value {
    var out: std.ArrayList(Value) = .empty;
    defer out.deinit(e.alloc);
    if (q.len == 0) return out.toOwnedSlice(e.alloc);
    var it = std.mem.splitScalar(u8, q, '&');
    while (it.next()) |part| {
        if (part.len == 0) continue;
        var kv = std.mem.splitScalar(u8, part, '=');
        const k_raw = kv.next() orelse "";
        const v_raw = kv.rest();
        const k = try percentDecode(e, k_raw, true);
        const v = try percentDecode(e, v_raw, true);
        try out.append(e.alloc, .{ .obj = try e.makeArray(&.{ .{ .str = k }, .{ .str = v } }) });
    }
    return out.toOwnedSlice(e.alloc);
}
fn pairsToQuery(e: *Engine, pairs: []const Value) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(e.alloc);
    for (pairs, 0..) |pair, i| {
        if (i > 0) try out.writer.writeByte('&');
        if (pair != .obj or pair.obj.items == null or pair.obj.items.?.items.len < 2) continue;
        try out.writer.writeAll(try percentEncode(e, try toStringE(e, pair.obj.items.?.items[0]), false));
        try out.writer.writeByte('=');
        try out.writer.writeAll(try percentEncode(e, try toStringE(e, pair.obj.items.?.items[1]), false));
    }
    return out.toOwnedSlice();
}
fn makeSearchParams(e: *Engine, query: []const u8, url_obj: ?Value) Error!Value {
    const o = try e.newObj(e.obj_proto);
    o.kind_tag = "URLSearchParams";
    const pairs = try queryPairs(e, query);
    const list = try ensureList(e, o);
    for (pairs) |p| try list.append(e.alloc, p);
    if (url_obj) |u| try o.props.put("__url", u);
    try o.props.put("get", .{ .obj = try e.makeNative("get", 1, urlSearchParamsMethod) });
    try o.props.put("getAll", .{ .obj = try e.makeNative("getAll", 1, urlSearchParamsMethod) });
    try o.props.put("has", .{ .obj = try e.makeNative("has", 1, urlSearchParamsMethod) });
    try o.props.put("set", .{ .obj = try e.makeNative("set", 2, urlSearchParamsMethod) });
    try o.props.put("append", .{ .obj = try e.makeNative("append", 2, urlSearchParamsMethod) });
    try o.props.put("delete", .{ .obj = try e.makeNative("delete", 1, urlSearchParamsMethod) });
    try o.props.put("forEach", .{ .obj = try e.makeNative("forEach", 2, urlSearchParamsMethod) });
    try o.props.put("keys", .{ .obj = try e.makeNative("keys", 0, urlSearchParamsMethod) });
    try o.props.put("values", .{ .obj = try e.makeNative("values", 0, urlSearchParamsMethod) });
    try o.props.put("entries", .{ .obj = try e.makeNative("entries", 0, urlSearchParamsMethod) });
    try o.props.put("toString", .{ .obj = try e.makeNative("toString", 0, urlSearchParamsMethod) });
    try o.props.put("Symbol(Symbol.iterator)", .{ .obj = try e.makeNative("Symbol(Symbol.iterator)", 0, urlSearchParamsMethod) });
    try o.props.put("size", .{ .num = @floatFromInt(list.items.len) });
    return .{ .obj = o };
}
fn syncSearchParams(e: *Engine, params_obj: *Object) Error!void {
    if (params_obj.props.get("__url")) |u| {
        if (u == .obj) {
            const pairs = if (params_obj.list) |l| l.items else &.{};
            const q = try pairsToQuery(e, pairs);
            try setProperty(e, u, "search", .{ .str = try std.mem.concat(e.alloc, u8, &.{ "?", q }) });
            const href = try getProperty(e, u, "href");
            const hs = try toStringE(e, href);
            var base = hs;
            if (std.mem.indexOfScalar(u8, base, '?')) |qi| base = base[0..qi];
            if (std.mem.indexOfScalar(u8, base, '#')) |fi| base = base[0..fi];
            try setProperty(e, u, "href", .{ .str = try std.mem.concat(e.alloc, u8, &.{ base, "?", q }) });
        }
    }
    try params_obj.props.put("size", .{ .num = @floatFromInt(if (params_obj.list) |l| l.items.len else 0) });
}
fn urlSearchParamsMethod(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    if (this != .obj) return e.typeError("URLSearchParams method called on non-object");
    const list = try ensureList(e, this.obj);
    const pairKey = struct {
        fn get(pair: Value) []const u8 {
            if (pair == .obj and pair.obj.items != null and pair.obj.items.?.items.len > 0 and pair.obj.items.?.items[0] == .str) return pair.obj.items.?.items[0].str;
            return "";
        }
        fn getV(pair: Value) []const u8 {
            if (pair == .obj and pair.obj.items != null and pair.obj.items.?.items.len > 1 and pair.obj.items.?.items[1] == .str) return pair.obj.items.?.items[1].str;
            return "";
        }
    };
    if (std.mem.eql(u8, name, "toString")) {
        return .{ .str = try pairsToQuery(e, list.items) };
    }
    if (std.mem.eql(u8, name, "get")) {
        const k = try toStringE(e, argAt(args, 0));
        for (list.items) |p| if (std.mem.eql(u8, pairKey.get(p), k)) return .{ .str = pairKey.getV(p) };
        return .null;
    }
    if (std.mem.eql(u8, name, "getAll")) {
        const k = try toStringE(e, argAt(args, 0));
        var out: std.ArrayList(Value) = .empty;
        defer out.deinit(e.alloc);
        for (list.items) |p| if (std.mem.eql(u8, pairKey.get(p), k)) try out.append(e.alloc, .{ .str = pairKey.getV(p) });
        return .{ .obj = try e.makeArray(out.items) };
    }
    if (std.mem.eql(u8, name, "has")) {
        const k = try toStringE(e, argAt(args, 0));
        var val_arg: ?[]const u8 = null;
        if (args.len > 1) val_arg = try toStringE(e, argAt(args, 1));
        for (list.items) |p| {
            if (std.mem.eql(u8, pairKey.get(p), k)) {
                if (val_arg) |va| {
                    if (std.mem.eql(u8, pairKey.getV(p), va)) return .{ .bool = true };
                } else return .{ .bool = true };
            }
        }
        return .{ .bool = false };
    }
    if (std.mem.eql(u8, name, "set")) {
        const k = try toStringE(e, argAt(args, 0));
        const v = try toStringE(e, argAt(args, 1));
        var replaced = false;
        for (list.items) |*p| {
            if (p.* == .obj and p.obj.items != null and p.obj.items.?.items.len > 0) {
                if (std.mem.eql(u8, pairKey.get(p.*), k)) {
                    if (!replaced) {
                        p.obj.items.?.items[1] = .{ .str = v };
                        replaced = true;
                    } else if (p.* == .obj and p.obj.items != null and p.obj.items.?.items.len > 1) {
                        p.obj.items.?.items[0] = .{ .str = "" };
                        p.obj.items.?.items[1] = .{ .str = "" };
                    }
                }
            }
        }
        if (!replaced) try list.append(e.alloc, .{ .obj = try e.makeArray(&.{ .{ .str = k }, .{ .str = v } }) });
        try syncSearchParams(e, this.obj);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "append")) {
        const k = try toStringE(e, argAt(args, 0));
        const v = try toStringE(e, argAt(args, 1));
        try list.append(e.alloc, .{ .obj = try e.makeArray(&.{ .{ .str = k }, .{ .str = v } }) });
        try syncSearchParams(e, this.obj);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "delete")) {
        const k = try toStringE(e, argAt(args, 0));
        var i: usize = 0;
        while (i < list.items.len) {
            if (std.mem.eql(u8, pairKey.get(list.items[i]), k)) {
                _ = list.orderedRemove(i);
            } else i += 1;
        }
        try syncSearchParams(e, this.obj);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "forEach")) {
        const cb = argAt(args, 0);
        if (!isCallable(cb)) return e.typeError("callback is not a function");
        for (list.items) |p| {
            _ = try callValue(e, cb, argAt(args, 1), &.{ .{ .str = pairKey.getV(p) }, .{ .str = pairKey.get(p) }, this });
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "keys") or std.mem.eql(u8, name, "values") or std.mem.eql(u8, name, "entries") or std.mem.eql(u8, name, "Symbol(Symbol.iterator)")) {
        var vals: std.ArrayList(Value) = .empty;
        defer vals.deinit(e.alloc);
        for (list.items) |p| {
            if (std.mem.eql(u8, name, "keys")) try vals.append(e.alloc, .{ .str = pairKey.get(p) }) else if (std.mem.eql(u8, name, "values")) try vals.append(e.alloc, .{ .str = pairKey.getV(p) }) else try vals.append(e.alloc, p);
        }
        return makeIterator(e, vals.items);
    }
    return .undefined;
}
fn urlSearchParamsCtor(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const a0 = argAt(args, 0);
    var query: []const u8 = "";
    if (a0 == .undefined) {
        query = "";
    } else if (a0 == .str) {
        query = if (a0.str.len > 0 and a0.str[0] == '?') a0.str[1..] else a0.str;
        const o = try makeSearchParams(e, query, null);
        if (this == .obj and this.obj.kind_tag.len == 0) {
            this.obj.kind_tag = "URLSearchParams";
            this.obj.proto = ctorPrototype(e, func) orelse e.obj_proto;
            this.obj.list = o.obj.list;
            this.obj.props = o.obj.props;
            return this;
        }
        return o;
    } else if (a0 == .obj and a0.obj.items != null) {
        const o = try e.newObj(ctorPrototype(e, func) orelse e.obj_proto);
        o.kind_tag = "URLSearchParams";
        const list = try ensureList(e, o);
        for (a0.obj.items.?.items) |pair| {
            const kv = try iterateValues(e, pair);
            if (kv.len >= 2) try list.append(e.alloc, .{ .obj = try e.makeArray(&.{ .{ .str = try toStringE(e, kv[0]) }, .{ .str = try toStringE(e, kv[1]) } }) });
        }
        try o.props.put("get", .{ .obj = try e.makeNative("get", 1, urlSearchParamsMethod) });
        try o.props.put("getAll", .{ .obj = try e.makeNative("getAll", 1, urlSearchParamsMethod) });
        try o.props.put("has", .{ .obj = try e.makeNative("has", 1, urlSearchParamsMethod) });
        try o.props.put("set", .{ .obj = try e.makeNative("set", 2, urlSearchParamsMethod) });
        try o.props.put("append", .{ .obj = try e.makeNative("append", 2, urlSearchParamsMethod) });
        try o.props.put("delete", .{ .obj = try e.makeNative("delete", 1, urlSearchParamsMethod) });
        try o.props.put("forEach", .{ .obj = try e.makeNative("forEach", 2, urlSearchParamsMethod) });
        try o.props.put("keys", .{ .obj = try e.makeNative("keys", 0, urlSearchParamsMethod) });
        try o.props.put("values", .{ .obj = try e.makeNative("values", 0, urlSearchParamsMethod) });
        try o.props.put("entries", .{ .obj = try e.makeNative("entries", 0, urlSearchParamsMethod) });
        try o.props.put("toString", .{ .obj = try e.makeNative("toString", 0, urlSearchParamsMethod) });
        try o.props.put("size", .{ .num = @floatFromInt(list.items.len) });
        return .{ .obj = o };
    } else if (a0 == .obj) {
        const keys = try ownKeys(e, a0);
        var built: std.Io.Writer.Allocating = .init(e.alloc);
        for (keys, 0..) |k, i| {
            if (i > 0) try built.writer.writeByte('&');
            try built.writer.writeAll(k);
            try built.writer.writeByte('=');
            try built.writer.writeAll(try percentEncode(e, try toStringE(e, try getProperty(e, a0, k)), false));
        }
        query = try built.toOwnedSlice();
        return makeSearchParams(e, query, null);
    }
    return makeSearchParams(e, query, null);
}
fn textEncoderCtor(e: *Engine, func: *Object, this: Value, _: []const Value) Error!Value {
    const o = try freshThis(e, func, this, "TextEncoder", ctorPrototype(e, func) orelse e.obj_proto);
    try o.props.put("encoding", .{ .str = "utf-8" });
    try o.props.put("encode", .{ .obj = try e.makeNative("encode", 1, textEncodeNative) });
    try o.props.put("encodeInto", .{ .obj = try e.makeNative("encodeInto", 2, textEncodeIntoNative) });
    return .{ .obj = o };
}
fn textEncodeNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const s = try toStringE(e, argAt(args, 0));
    var items: std.ArrayList(Value) = .empty;
    defer items.deinit(e.alloc);
    for (s) |b| try items.append(e.alloc, .{ .num = @floatFromInt(b) });
    const arr = try e.makeArray(items.items);
    arr.kind_tag = "Uint8Array";
    return .{ .obj = arr };
}
fn textEncodeIntoNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const s = try toStringE(e, argAt(args, 0));
    const dest = argAt(args, 1);
    if (dest == .obj and dest.obj.items != null) {
        const list = dest.obj.items.?;
        var written: usize = 0;
        for (s) |b| {
            if (written < list.items.len) {
                list.items[written] = .{ .num = @floatFromInt(b) };
                written += 1;
            }
        }
        const res = try e.newObj(e.obj_proto);
        try res.props.put("read", .{ .num = @floatFromInt(s.len) });
        try res.props.put("written", .{ .num = @floatFromInt(written) });
        return .{ .obj = res };
    }
    const res = try e.newObj(e.obj_proto);
    try res.props.put("read", .{ .num = 0 });
    try res.props.put("written", .{ .num = 0 });
    return .{ .obj = res };
}
fn textDecoderCtor(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const o = try freshThis(e, func, this, "TextDecoder", ctorPrototype(e, func) orelse e.obj_proto);
    const enc = if (args.len > 0 and argAt(args, 0) != .undefined) try toStringE(e, argAt(args, 0)) else "utf-8";
    try o.props.put("encoding", .{ .str = enc });
    try o.props.put("decode", .{ .obj = try e.makeNative("decode", 1, textDecodeNative) });
    try o.props.put("fatal", .{ .bool = false });
    try o.props.put("ignoreBOM", .{ .bool = false });
    return .{ .obj = o };
}
fn textDecodeNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const bytes = try bytesFromValue(e, argAt(args, 0));
    return .{ .str = try e.alloc.dupe(u8, bytes) };
}
fn arrayBufferCtor(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    var len: usize = 0;
    if (args.len > 0) {
        const n = try toNumber(e, argAt(args, 0));
        if (n < 0) return e.rangeError("Invalid array buffer length");
        len = if (std.math.isNan(n)) 0 else @intFromFloat(n);
    }
    const o = try freshThis(e, func, this, "ArrayBuffer", ctorPrototype(e, func) orelse e.obj_proto);
    const items = try ensureItems(e, o);
    var i: usize = 0;
    while (i < len) : (i += 1) try items.append(e.alloc, .{ .num = 0 });
    try o.props.put("byteLength", .{ .num = @floatFromInt(len) });
    try o.props.put("slice", .{ .obj = try e.makeNative("slice", 2, arrayBufferSliceNative) });
    return .{ .obj = o };
}
fn arrayBufferSliceNative(e: *Engine, _: *Object, this: Value, args: []const Value) Error!Value {
    if (this != .obj or this.obj.items == null) return e.typeError("ArrayBuffer slice on non-buffer");
    const items = this.obj.items.?.items;
    const len: i64 = @intCast(items.len);
    var start: i64 = if (args.len > 0) @intFromFloat(try toNumber(e, argAt(args, 0))) else 0;
    var end: i64 = if (args.len > 1 and argAt(args, 1) != .undefined) @intFromFloat(try toNumber(e, argAt(args, 1))) else len;
    if (start < 0) start = @max(len + start, 0) else start = @min(start, len);
    if (end < 0) end = @max(len + end, 0) else end = @min(end, len);
    if (end < start) end = start;
    var out: std.ArrayList(Value) = .empty;
    defer out.deinit(e.alloc);
    var i: usize = @intCast(start);
    while (i < @as(usize, @intCast(end))) : (i += 1) try out.append(e.alloc, items[i]);
    const ab = try e.makeArray(out.items);
    ab.kind_tag = "ArrayBuffer";
    try ab.props.put("byteLength", .{ .num = @floatFromInt(out.items.len) });
    return .{ .obj = ab };
}
fn typedArrayCtor(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    const o = if (this == .obj and this.obj.kind_tag.len == 0) this.obj else try e.newObj(e.array_proto);
    o.kind_tag = name;
    const items = try ensureItems(e, o);
    const conv = struct {
        fn cv(nm: []const u8, n: f64) f64 {
            if (std.mem.eql(u8, nm, "Uint8Array") or std.mem.eql(u8, nm, "Uint8ClampedArray")) {
                if (std.mem.eql(u8, nm, "Uint8ClampedArray")) return std.math.clamp(@round(n), 0, 255);
                const m = @mod(@floor(n), 256.0);
                return m;
            }
            if (std.mem.eql(u8, nm, "Int8Array")) {
                var m = @mod(@floor(n), 256.0);
                if (m >= 128) m -= 256;
                return m;
            }
            if (std.mem.eql(u8, nm, "Uint16Array")) return @mod(@floor(n), 65536.0);
            if (std.mem.eql(u8, nm, "Int16Array")) {
                var m = @mod(@floor(n), 65536.0);
                if (m >= 32768) m -= 65536;
                return m;
            }
            if (std.mem.eql(u8, nm, "BigInt64Array") or std.mem.eql(u8, nm, "BigUint64Array")) return @mod(@floor(n), 18446744073709551616.0);
            if (std.mem.eql(u8, nm, "Float16Array")) return @as(f64, @floatCast(@as(f16, @floatCast(n))));
            if (std.mem.eql(u8, nm, "Int32Array")) return @floatFromInt(toInt32Num(n));
            if (std.mem.eql(u8, nm, "Uint32Array")) return @floatFromInt(toUint32Num(n));
            if (std.mem.eql(u8, nm, "Float32Array")) return @as(f64, @floatCast(@as(f32, @floatCast(n))));
            return n;
        }
    };
    const a0 = argAt(args, 0);
    if (a0 == .num) {
        const want: usize = @intFromFloat(@max(0, a0.num));
        var i: usize = 0;
        while (i < want) : (i += 1) try items.append(e.alloc, .{ .num = 0 });
    } else if (a0 == .obj and a0.obj.items != null) {
        for (a0.obj.items.?.items) |x| try items.append(e.alloc, .{ .num = conv.cv(name, try toNumber(e, x)) });
    } else if (a0 == .obj and a0.obj.list != null) {
        for (a0.obj.list.?.items) |x| try items.append(e.alloc, .{ .num = conv.cv(name, try toNumber(e, x)) });
    } else if (a0 != .undefined) {
        const vals = iterateValues(e, a0) catch &.{};
        for (vals) |x| try items.append(e.alloc, .{ .num = conv.cv(name, try toNumber(e, x)) });
    }
    const elem_size: usize = if (std.mem.eql(u8, name, "Uint8Array") or std.mem.eql(u8, name, "Int8Array") or std.mem.eql(u8, name, "Uint8ClampedArray")) 1 else if (std.mem.eql(u8, name, "Uint16Array") or std.mem.eql(u8, name, "Int16Array") or std.mem.eql(u8, name, "Float16Array")) 2 else if (std.mem.eql(u8, name, "Float64Array") or std.mem.eql(u8, name, "BigInt64Array") or std.mem.eql(u8, name, "BigUint64Array")) 8 else 4;
    try o.props.put("BYTES_PER_ELEMENT", .{ .num = @floatFromInt(elem_size) });
    try o.props.put("byteLength", .{ .num = @floatFromInt(items.items.len * elem_size) });
    try o.props.put("byteOffset", .{ .num = 0 });
    const buf = try e.makeArray(&.{});
    try o.props.put("buffer", .{ .obj = buf });
    return .{ .obj = o };
}
fn dataViewCtor(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    var buf_val = argAt(args, 0);
    if (buf_val == .undefined) buf_val = .{ .obj = try e.makeArray(&.{}) };
    const o = if (this == .obj and this.obj.kind_tag.len == 0) this.obj else try e.newObj(e.obj_proto);
    o.kind_tag = "DataView";
    const proto = ctorPrototype(e, func) orelse e.obj_proto;
    o.proto = proto;
    try o.props.put("buffer", buf_val);
    const offset = if (args.len > 1) try toNumber(e, argAt(args, 1)) else 0;
    try o.props.put("byteOffset", .{ .num = offset });
    var blen: usize = 0;
    if (buf_val == .obj and buf_val.obj.items != null) blen = buf_val.obj.items.?.items.len;
    if (args.len > 2 and argAt(args, 2) != .undefined) {
        const ln = try toNumber(e, argAt(args, 2));
        blen = @intFromFloat(ln);
    }
    try o.props.put("byteLength", .{ .num = @floatFromInt(blen) });
    const methods = [_][]const u8{ "getInt8", "getUint8", "getInt16", "getUint16", "getInt32", "getUint32", "getFloat32", "getFloat64", "setInt8", "setUint8", "setInt16", "setUint16", "setInt32", "setUint32", "setFloat32", "setFloat64" };
    for (methods) |m| try o.props.put(m, .{ .obj = try e.makeNative(m, 2, dataViewMethod) });
    return .{ .obj = o };
}
fn dataViewMethod(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    if (this != .obj) return e.typeError("DataView method on non-object");
    const buf = try getProperty(e, this, "buffer");
    const off_val = try getProperty(e, this, "byteOffset");
    const base: usize = if (off_val == .num) @intFromFloat(off_val.num) else 0;
    const pos_num = try toNumber(e, argAt(args, 0));
    const idx = base + @as(usize, @intFromFloat(pos_num));
    const is_set = std.mem.startsWith(u8, name, "set");
    const size: usize = if (std.mem.endsWith(u8, name, "8")) 1 else if (std.mem.endsWith(u8, name, "16")) 2 else if (std.mem.endsWith(u8, name, "32")) 4 else 8;
    const little = args.len > (if (is_set) @as(usize, 2) else 1) and truthy(argAt(args, if (is_set) 2 else 1));
    if (buf != .obj or buf.obj.items == null) return e.typeError("DataView buffer is not an ArrayBuffer");
    const items = buf.obj.items.?;
    if (is_set) {
        const val = argAt(args, 1);
        const n = try toNumber(e, val);
        var bytes: [8]u8 = undefined;
        if (std.mem.endsWith(u8, name, "32") and std.mem.containsAtLeast(u8, name, 1, "Float")) {
            const bits = @as(u32, @bitCast(@as(f32, @floatCast(n))));
            const bb: [4]u8 = @bitCast(bits);
            bytes[0..4].* = bb;
        } else if (std.mem.endsWith(u8, name, "64")) {
            const bits = @as(u64, @bitCast(n));
            bytes = @bitCast(bits);
        } else {
            var u: u64 = @intCast(toUint32Num(n));
            for (0..size) |k| {
                bytes[k] = @intCast(u & 0xFF);
                u >>= 8;
            }
        }
        while (items.items.len < idx + size) try items.append(e.alloc, .{ .num = 0 });
        for (0..size) |k| {
            const bi = if (little) bytes[if (size == 8 or size == 4) k else k] else bytes[size - 1 - k];
            const store_idx = if (little) idx + k else idx + k;
            _ = bi;
            const byte_val: u8 = if (little) bytes[k] else bytes[size - 1 - k];
            items.items[store_idx] = .{ .num = @floatFromInt(byte_val) };
        }
        return .undefined;
    }
    if (idx + size > items.items.len) return e.rangeError("Offset is outside the bounds of the DataView");
    var bytes: [8]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0 };
    for (0..size) |k| {
        const n = try toNumber(e, items.items[idx + k]);
        const b: u8 = @intCast(@as(u32, @intFromFloat(@floor(n))) & 0xFF);
        if (little) bytes[k] = b else bytes[size - 1 - k] = b;
    }
    if (std.mem.endsWith(u8, name, "Float32")) {
        const bits: u32 = @bitCast(bytes[0..4].*);
        const f: f32 = @bitCast(bits);
        return .{ .num = @floatCast(f) };
    }
    if (std.mem.endsWith(u8, name, "Float64")) {
        const bits: u64 = @bitCast(bytes);
        return .{ .num = @bitCast(bits) };
    }
    var u: u64 = 0;
    for (0..size) |k| u |= @as(u64, bytes[k]) << @intCast(k * 8);
    if (std.mem.startsWith(u8, name, "getInt")) {
        const signed: i64 = switch (size) {
            1 => @as(i8, @bitCast(@as(u8, @intCast(u)))),
            2 => @as(i16, @bitCast(@as(u16, @intCast(u)))),
            else => @as(i32, @bitCast(@as(u32, @intCast(u)))),
        };
        return .{ .num = @floatFromInt(signed) };
    }
    return .{ .num = @floatFromInt(u) };
}
fn formatNumberGrouping(e: *Engine, x: f64, min_frac: usize, max_frac: usize, grouping: bool) Error![]const u8 {
    const raw = try formatFixed(e, x, max_frac);
    var s = raw;
    while (s.len > 0 and s[s.len - 1] == '0' and std.mem.indexOfScalar(u8, s, '.') != null) {
        const dot = std.mem.indexOfScalar(u8, s, '.').?;
        const frac_len = s.len - dot - 1;
        if (frac_len <= min_frac) break;
        s = s[0 .. s.len - 1];
    }
    if (grouping) {
        const neg = s.len > 0 and s[0] == '-';
        const body = if (neg) s[1..] else s;
        const dot = std.mem.indexOfScalar(u8, body, '.');
        const int_part = if (dot) |d| body[0..d] else body;
        const rest = if (dot) |d| body[d..] else "";
        var out: std.Io.Writer.Allocating = .init(e.alloc);
        if (neg) try out.writer.writeByte('-');
        var i: usize = 0;
        while (i < int_part.len) : (i += 1) {
            if (i > 0 and (int_part.len - i) % 3 == 0) try out.writer.writeByte(',');
            try out.writer.writeByte(int_part[i]);
        }
        try out.writer.writeAll(rest);
        return out.toOwnedSlice();
    }
    return s;
}
fn intlOptions(_: *Engine, this: Value, args: []const Value, idx: usize) Error!Value {
    _ = idx;
    if (this == .obj) {
        if (this.obj.props.get("__options")) |o| return o;
    }
    if (args.len > 1) return argAt(args, 1);
    return .undefined;
}
fn numberFormatCtor(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const o = if (this == .obj and this.obj.kind_tag.len == 0) this.obj else try e.newObj(ctorPrototype(e, func) orelse e.obj_proto);
    o.kind_tag = "NumberFormat";
    try o.props.put("__locale", argAt(args, 0));
    try o.props.put("__options", argAt(args, 1));
    try o.props.put("format", .{ .obj = try e.makeNative("format", 1, numberFormatMethod) });
    try o.props.put("formatRange", .{ .obj = try e.makeNative("formatRange", 2, numberFormatMethod) });
    try o.props.put("resolvedOptions", .{ .obj = try e.makeNative("resolvedOptions", 0, resolvedOptionsNative) });
    return .{ .obj = o };
}
fn numberFormatMethod(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const name = func.func.?.name;
    if (std.mem.eql(u8, name, "formatRange")) {
        const a = try toNumber(e, argAt(args, 0));
        const b = try toNumber(e, argAt(args, 1));
        const fa = try formatNumberGrouping(e, a, 0, 3, true);
        const fb = try formatNumberGrouping(e, b, 0, 3, true);
        return .{ .str = try std.fmt.allocPrint(e.alloc, "{s} – {s}", .{ fa, fb }) };
    }
    const n = try toNumber(e, argAt(args, 0));
    var min_frac: usize = 0;
    var max_frac: usize = 3;
    var grouping = true;
    const opts = try intlOptions(e, this, args, 1);
    if (opts == .obj) {
        const mf = try getProperty(e, opts, "minimumFractionDigits");
        if (mf == .num) min_frac = @intFromFloat(mf.num);
        const xf = try getProperty(e, opts, "maximumFractionDigits");
        if (xf == .num) max_frac = @intFromFloat(xf.num);
        const ug = try getProperty(e, opts, "useGrouping");
        if (ug == .bool and !ug.bool) grouping = false;
    }
    if (max_frac < min_frac) max_frac = min_frac;
    return .{ .str = try formatNumberGrouping(e, n, min_frac, max_frac, grouping) };
}
fn resolvedOptionsNative(e: *Engine, _: *Object, this: Value, _: []const Value) Error!Value {
    const o = try e.newObj(e.obj_proto);
    const loc = if (this == .obj) (this.obj.props.get("__locale") orelse Value{ .str = "en-US" }) else Value{ .str = "en-US" };
    try o.props.put("locale", if (loc == .str and loc.str.len > 0) loc else Value{ .str = "en-US" });
    try o.props.put("numberingSystem", .{ .str = "latn" });
    return .{ .obj = o };
}
fn dateTimeFormatCtor(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const o = if (this == .obj and this.obj.kind_tag.len == 0) this.obj else try e.newObj(ctorPrototype(e, func) orelse e.obj_proto);
    o.kind_tag = "DateTimeFormat";
    try o.props.put("__locale", argAt(args, 0));
    try o.props.put("__options", argAt(args, 1));
    try o.props.put("format", .{ .obj = try e.makeNative("format", 1, dateTimeFormatMethod) });
    try o.props.put("formatRange", .{ .obj = try e.makeNative("formatRange", 2, dateTimeFormatMethod) });
    try o.props.put("formatToParts", .{ .obj = try e.makeNative("formatToParts", 1, dateTimeFormatPartsNative) });
    try o.props.put("resolvedOptions", .{ .obj = try e.makeNative("resolvedOptions", 0, resolvedOptionsNative) });
    return .{ .obj = o };
}
fn dateTimeFormatMethod(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    _ = func;
    var ms: f64 = @floatFromInt(@divTrunc(nowNs(), 1_000_000));
    if (args.len > 0 and argAt(args, 0) != .undefined) {
        const a0 = argAt(args, 0);
        if (a0 == .obj and std.mem.eql(u8, a0.obj.kind_tag, "Date")) ms = a0.obj.num_val else ms = try toNumber(e, a0);
    }
    _ = this;
    return .{ .str = try dateToString(e, ms) };
}
fn dateTimeFormatPartsNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const s = try dateToString(e, try toNumber(e, argAt(args, 0)));
    const part = try e.newObj(e.obj_proto);
    try part.props.put("type", .{ .str = "literal" });
    try part.props.put("value", .{ .str = s });
    return .{ .obj = try e.makeArray(&.{.{ .obj = part }}) };
}
fn collatorCtor(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const o = if (this == .obj and this.obj.kind_tag.len == 0) this.obj else try e.newObj(ctorPrototype(e, func) orelse e.obj_proto);
    o.kind_tag = "Collator";
    try o.props.put("__locale", argAt(args, 0));
    try o.props.put("__options", argAt(args, 1));
    try o.props.put("compare", .{ .obj = try e.makeNative("compare", 2, collatorCompareNative) });
    try o.props.put("resolvedOptions", .{ .obj = try e.makeNative("resolvedOptions", 0, resolvedOptionsNative) });
    return .{ .obj = o };
}
fn collatorCompareNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const a = try toStringE(e, argAt(args, 0));
    const b = try toStringE(e, argAt(args, 1));
    const ord = std.mem.order(u8, a, b);
    return .{ .num = if (ord == .lt) -1 else if (ord == .gt) 1 else 0 };
}
fn listFormatCtor(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const o = if (this == .obj and this.obj.kind_tag.len == 0) this.obj else try e.newObj(ctorPrototype(e, func) orelse e.obj_proto);
    o.kind_tag = "ListFormat";
    try o.props.put("__options", argAt(args, 1));
    try o.props.put("format", .{ .obj = try e.makeNative("format", 1, listFormatMethod) });
    try o.props.put("formatToParts", .{ .obj = try e.makeNative("formatToParts", 1, listFormatMethod) });
    return .{ .obj = o };
}
fn listFormatMethod(e: *Engine, func: *Object, _: Value, args: []const Value) Error!Value {
    _ = func;
    const vals = try iterateValues(e, argAt(args, 0));
    var out: std.Io.Writer.Allocating = .init(e.alloc);
    for (vals, 0..) |v, i| {
        if (i > 0) try out.writer.writeAll(", ");
        try out.writer.writeAll(try toStringE(e, v));
    }
    return .{ .str = try out.toOwnedSlice() };
}
fn relativeTimeCtor(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const o = if (this == .obj and this.obj.kind_tag.len == 0) this.obj else try e.newObj(ctorPrototype(e, func) orelse e.obj_proto);
    o.kind_tag = "RelativeTimeFormat";
    try o.props.put("format", .{ .obj = try e.makeNative("format", 2, relativeTimeMethod) });
    try o.props.put("formatToParts", .{ .obj = try e.makeNative("formatToParts", 2, relativeTimeMethod) });
    _ = lunarg(args.len);
    return .{ .obj = o };
}
fn lunarg(n: usize) usize {
    return n;
}
fn relativeTimeMethod(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const n = try toNumber(e, argAt(args, 0));
    const unit = try toStringE(e, argAt(args, 1));
    const ns = try numToString(e, n);
    return .{ .str = try std.fmt.allocPrint(e.alloc, "{s} {s}", .{ ns, unit }) };
}
fn segmenterCtor(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const o = if (this == .obj and this.obj.kind_tag.len == 0) this.obj else try e.newObj(ctorPrototype(e, func) orelse e.obj_proto);
    o.kind_tag = "Segmenter";
    try o.props.put("__options", argAt(args, 1));
    try o.props.put("segment", .{ .obj = try e.makeNative("segment", 1, segmenterSegmentNative) });
    try o.props.put("resolvedOptions", .{ .obj = try e.makeNative("resolvedOptions", 0, resolvedOptionsNative) });
    return .{ .obj = o };
}
fn segmenterSegmentNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const s = try toStringE(e, argAt(args, 0));
    var segs: std.ArrayList(Value) = .empty;
    defer segs.deinit(e.alloc);
    var idx: usize = 0;
    var byte_idx: usize = 0;
    while (byte_idx < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[byte_idx]) catch @as(usize, 1);
        const seg = try e.newObj(e.obj_proto);
        try seg.props.put("segment", .{ .str = s[byte_idx .. byte_idx + len] });
        try seg.props.put("index", .{ .num = @floatFromInt(idx) });
        try seg.props.put("isWordLike", .{ .bool = true });
        try segs.append(e.alloc, .{ .obj = seg });
        byte_idx += len;
        idx += 1;
    }
    return makeIterator(e, segs.items);
}
fn pluralRulesCtor(e: *Engine, func: *Object, this: Value, args: []const Value) Error!Value {
    const o = if (this == .obj and this.obj.kind_tag.len == 0) this.obj else try e.newObj(ctorPrototype(e, func) orelse e.obj_proto);
    o.kind_tag = "PluralRules";
    try o.props.put("__options", argAt(args, 1));
    try o.props.put("select", .{ .obj = try e.makeNative("select", 1, pluralSelectNative) });
    try o.props.put("resolvedOptions", .{ .obj = try e.makeNative("resolvedOptions", 0, resolvedOptionsNative) });
    return .{ .obj = o };
}
fn pluralSelectNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    const n = try toNumber(e, argAt(args, 0));
    return .{ .str = if (n == 1) "one" else "other" };
}
fn displayNamesCtor(e: *Engine, func: *Object, this: Value, _: []const Value) Error!Value {
    const o = if (this == .obj and this.obj.kind_tag.len == 0) this.obj else try e.newObj(ctorPrototype(e, func) orelse e.obj_proto);
    o.kind_tag = "DisplayNames";
    try o.props.put("of", .{ .obj = try e.makeNative("of", 1, displayOfNative) });
    return .{ .obj = o };
}
fn displayOfNative(e: *Engine, _: *Object, _: Value, args: []const Value) Error!Value {
    return .{ .str = try toStringE(e, argAt(args, 0)) };
}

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







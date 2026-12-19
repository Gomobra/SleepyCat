const std = @import("std");
const builtin = @import("builtin");
const regex = @import("regex.zig");
const root = @import("engine.zig");
const Error = root.Error;
const Engine = root.Engine;
const Value = root.Value;
const Object = root.Object;
const Param = root.Param;
const ClassField = root.ClassField;
const TokenKind = enum { eof, ident, num, str, regex, template_no_sub, template_head, template_mid, template_tail, punct };
const Token = struct { kind: TokenKind, text: []const u8 = "", num: f64 = 0, flags: []const u8 = "", escaped: bool = false, newline_before: bool = false };
const TemplateCtx = struct { brace_depth: usize = 0 };

pub const Lexer = struct {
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
    fn isIdStartCp(cp: u21) bool {
        if (cp < 0x80) return std.ascii.isAlphabetic(@intCast(cp)) or cp == '_' or cp == '$';
        return true;
    }
    fn isIdPartCp(cp: u21) bool {
        if (cp < 0x80) return std.ascii.isAlphanumeric(@intCast(cp)) or cp == '_' or cp == '$';
        return true;
    }
    fn readIdEscape(self: *Lexer, i: *usize, first: bool) !u21 {
        var p = i.* + 1;
        if (p >= self.src.len) return error.Syntax;
        const c = self.src[p];
        var cp: u21 = undefined;
        if (c == 'u') {
            p += 1;
            if (p < self.src.len and self.src[p] == '{') {
                p += 1;
                const s = p;
                while (p < self.src.len and self.src[p] != '}') p += 1;
                if (p >= self.src.len) return error.Syntax;
                const v = std.fmt.parseInt(u32, self.src[s..p], 16) catch return error.Syntax;
                p += 1;
                cp = @intCast(v);
            } else {
                if (p + 4 > self.src.len) return error.Syntax;
                const v = std.fmt.parseInt(u32, self.src[p..p + 4], 16) catch return error.Syntax;
                p += 4;
                cp = @intCast(v);
                if (cp >= 0xD800 and cp <= 0xDBFF and p + 1 < self.src.len and self.src[p] == '\\' and self.src[p + 1] == 'u') {
                    const save = p;
                    p += 2;
                    if (p + 4 <= self.src.len) {
                        const lo = std.fmt.parseInt(u32, self.src[p..p + 4], 16) catch 0;
                        if (lo >= 0xDC00 and lo <= 0xDFFF) {
                            cp = @intCast(0x10000 + (((@as(u32, cp) - 0xD800) << 10) | (lo - 0xDC00)));
                            p += 4;
                        } else p = save;
                    }
                }
            }
        } else if (c == 'x') {
            p += 1;
            if (p + 2 > self.src.len) return error.Syntax;
            const v = std.fmt.parseInt(u32, self.src[p..p + 2], 16) catch return error.Syntax;
            p += 2;
            cp = @intCast(v);
        } else return error.Syntax;
        if (first) {
            if (!isIdStartCp(cp)) return error.Syntax;
        } else {
            if (!isIdPartCp(cp)) return error.Syntax;
        }
        i.* = p;
        return cp;
    }
    pub fn run(self: *Lexer) Error!void {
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
            if (std.ascii.isAlphabetic(c) or c == '_' or c == '$' or c >= 0x80 or c == '\\' or
                (c == '#' and self.pos + 1 < self.src.len and (std.ascii.isAlphabetic(self.src[self.pos + 1]) or self.src[self.pos + 1] == '_')))
            {
                const start = self.pos;
                if (c == '#') {
                    self.pos += 1;
                    while (self.pos < self.src.len and (std.ascii.isAlphanumeric(self.src[self.pos]) or self.src[self.pos] == '_' or self.src[self.pos] == '$' or self.src[self.pos] >= 0x80)) self.pos += 1;
                    try self.push(.{ .kind = .ident, .text = self.src[start..self.pos] });
                    continue;
                }
                var p = self.pos;
                var first = true;
                var any_esc = false;
                while (p < self.src.len) {
                    const ch = self.src[p];
                    if (ch == '\\') {
                        _ = try self.readIdEscape(&p, first);
                        any_esc = true;
                        first = false;
                    } else if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '$' or ch >= 0x80) {
                        if (first and std.ascii.isDigit(ch)) return error.Syntax;
                        p += 1;
                        first = false;
                    } else break;
                }
                if (!any_esc) {
                    self.pos = p;
                    try self.push(.{ .kind = .ident, .text = self.src[start..p] });
                } else {
                    var buf: std.Io.Writer.Allocating = .init(self.alloc);
                    const w = &buf.writer;
                    var q = start;
                    first = true;
                    while (q < p) {
                        const ch = self.src[q];
                        if (ch == '\\') {
                            const cp = try self.readIdEscape(&q, first);
                            try w.print("{u}", .{cp});
                        } else {
                            try w.writeByte(ch);
                            q += 1;
                        }
                        first = false;
                    }
                    self.pos = p;
                    try self.push(.{ .kind = .ident, .text = try buf.toOwnedSlice(), .escaped = true });
                }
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

pub const Parser = struct {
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
        return !t.escaped and (t.kind == .punct or t.kind == .ident) and std.mem.eql(u8, t.text, text);
    }
    fn isReservedWord(text: []const u8) bool {
        return std.StaticStringMap(void).initComptime(.{
            .{ "break", {} }, .{ "case", {} }, .{ "catch", {} }, .{ "class", {} }, .{ "const", {} },
            .{ "continue", {} }, .{ "debugger", {} }, .{ "default", {} }, .{ "delete", {} },
            .{ "do", {} }, .{ "else", {} }, .{ "enum", {} }, .{ "export", {} }, .{ "extends", {} },
            .{ "false", {} }, .{ "finally", {} }, .{ "for", {} }, .{ "function", {} }, .{ "if", {} },
            .{ "import", {} }, .{ "in", {} }, .{ "instanceof", {} }, .{ "new", {} }, .{ "null", {} },
            .{ "return", {} }, .{ "super", {} }, .{ "switch", {} }, .{ "this", {} }, .{ "throw", {} },
            .{ "true", {} }, .{ "try", {} }, .{ "typeof", {} }, .{ "var", {} }, .{ "void", {} },
            .{ "while", {} }, .{ "with", {} },
        }).has(text);
    }
    fn bindingIdent(self: *Parser) Error![]const u8 {
        if (!self.atKind(.ident)) return error.Syntax;
        const t = self.cur();
        if (isReservedWord(t.text)) return error.Syntax;
        return t.text;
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
    pub fn parseProgram(self: *Parser) Error!Program {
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
                    try list.append(self.alloc, .{ .name = try self.bindingIdent(), .rest = true });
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
                const name = try self.bindingIdent();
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
                item.name = try self.bindingIdent();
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
        if (name.len > 0 and isReservedWord(name)) return error.Syntax;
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
                const save = self.pos;
                const lhs = try self.parsePostfix();
                if (self.at("in") or self.at("of")) {
                    const is_of = self.at("of");
                    self.pos += 1;
                    const over = try self.parseAssign();
                    try self.expect(")");
                    const body = try self.parseStatement();
                    return self.newStmt(.{ .for_inof = .{ .decl = false, .target = lhs, .over = over, .body = body, .is_of = is_of, .is_await = is_await_for } });
                }
                self.pos = save;
                const e0 = try self.parseExpression();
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
                        catch_param = try self.newExpr(.{ .ident = try self.bindingIdent() });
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
            name = try self.bindingIdent();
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
            const pname = try self.bindingIdent();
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


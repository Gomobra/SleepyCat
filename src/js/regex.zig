const std = @import("std");

pub const Match = struct { groups: [][]const u8, present: []bool };
pub const Error = error{InvalidRegex} || std.mem.Allocator.Error;

const Class = struct {
    negated: bool = false,
    ranges: std.ArrayList([2]u32) = .empty,
    digit: bool = false,
    not_digit: bool = false,
    word: bool = false,
    not_word: bool = false,
    space: bool = false,
    not_space: bool = false,
};
const AssertKind = enum { start, end, word_boundary, not_word_boundary };
const Node = union(enum) {
    empty,
    char: u32,
    any,
    class: Class,
    group: struct { idx: ?usize, child: *Node },
    seq: []Node,
    alt: []Node,
    repeat: struct { child: *Node, min: u32, max: i64, greedy: bool },
    anchor: AssertKind,
    lookahead: struct { neg: bool, child: *Node },
    lookbehind: struct { neg: bool, child: *Node },
    backref: usize,
};
const Inst = union(enum) {
    char: u32,
    any_nl,
    any_no_nl,
    class: Class,
    save: usize,
    split: struct { a: usize, b: usize },
    jmp: usize,
    backref: usize,
    begin: AssertKind,
    look: struct { prog: []Inst, neg: bool, behind: bool },
    match,
};
const Flags = struct { i: bool = false, m: bool = false, s: bool = false };

const Parser = struct {
    alloc: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,
    groups: usize = 0,
    fn node(self: *Parser, n: Node) !*Node {
        const p = try self.alloc.create(Node);
        p.* = n;
        return p;
    }
    fn peek(self: *Parser) ?u8 {
        return if (self.pos < self.src.len) self.src[self.pos] else null;
    }
    fn parseAlt(self: *Parser, stop_at_paren: bool) Error!*Node {
        var alts: std.ArrayList(*Node) = .empty;
        defer alts.deinit(self.alloc);
        while (true) {
            const seq_node = try self.parseSeq(stop_at_paren);
            try alts.append(self.alloc, seq_node);
            if (self.peek() == '|') {
                self.pos += 1;
                continue;
            }
            break;
        }
        if (alts.items.len == 1) return alts.items[0];
        var arr = try self.alloc.alloc(Node, alts.items.len);
        for (alts.items, 0..) |a, i| arr[i] = a.*;
        return self.node(.{ .alt = arr });
    }
    fn parseSeq(self: *Parser, stop_at_paren: bool) Error!*Node {
        var items: std.ArrayList(*Node) = .empty;
        defer items.deinit(self.alloc);
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == '|' or (stop_at_paren and c == ')')) break;
            var atom = try self.parseAtom();
            atom = try self.parseQuantifier(atom);
            try items.append(self.alloc, atom);
        }
        if (items.items.len == 0) return self.node(.empty);
        if (items.items.len == 1) return items.items[0];
        var arr = try self.alloc.alloc(Node, items.items.len);
        for (items.items, 0..) |a, i| arr[i] = a.*;
        return self.node(.{ .seq = arr });
    }
    fn parseQuantifier(self: *Parser, atom: *Node) Error!*Node {
        if (self.pos >= self.src.len) return atom;
        const c = self.src[self.pos];
        var min: u32 = 0;
        var max: i64 = 0;
        switch (c) {
            '*' => {
                self.pos += 1;
                min = 0;
                max = -1;
            },
            '+' => {
                self.pos += 1;
                min = 1;
                max = -1;
            },
            '?' => {
                self.pos += 1;
                min = 0;
                max = 1;
            },
            '{' => {
                var j = self.pos + 1;
                var found = false;
                while (j < self.src.len) : (j += 1) if (self.src[j] == '}') {
                    found = true;
                    break;
                };
                if (!found) return atom;
                const inner = std.mem.trim(u8, self.src[self.pos + 1 .. j], " ");
                const comma = std.mem.indexOfScalar(u8, inner, ',');
                if (comma) |ci| {
                    const a = std.mem.trim(u8, inner[0..ci], " ");
                    const b = std.mem.trim(u8, inner[ci + 1 ..], " ");
                    min = if (a.len == 0) 0 else std.fmt.parseInt(u32, a, 10) catch return error.InvalidRegex;
                    max = if (b.len == 0) -1 else @intCast(std.fmt.parseInt(u32, b, 10) catch return error.InvalidRegex);
                } else {
                    const v = std.fmt.parseInt(u32, inner, 10) catch return atom;
                    min = v;
                    max = @intCast(v);
                }
                self.pos = j + 1;
            },
            else => return atom,
        }
        var greedy = true;
        if (self.peek() == '?') {
            greedy = false;
            self.pos += 1;
        } else if (self.peek() == '+') self.pos += 1;
        return self.node(.{ .repeat = .{ .child = atom, .min = min, .max = max, .greedy = greedy } });
    }
    fn readCp(self: *Parser) Error!u32 {
        if (self.pos >= self.src.len) return error.InvalidRegex;
        const len = std.unicode.utf8ByteSequenceLength(self.src[self.pos]) catch return error.InvalidRegex;
        if (self.pos + len > self.src.len) return error.InvalidRegex;
        const cp = std.unicode.utf8Decode(self.src[self.pos .. self.pos + len]) catch return error.InvalidRegex;
        self.pos += len;
        return cp;
    }
    fn parseEscapeClass(self: *Parser, c: u8) Error!?Class {
        _ = self;
        return switch (c) {
            'd' => Class{ .digit = true },
            'D' => Class{ .not_digit = true },
            'w' => Class{ .word = true },
            'W' => Class{ .not_word = true },
            's' => Class{ .space = true },
            'S' => Class{ .not_space = true },
            else => null,
        };
    }
    fn parseClass(self: *Parser) Error!*Node {
        self.pos += 1;
        var cls: Class = .{};
        var first = true;
        if (self.peek() == '^') {
            cls.negated = true;
            self.pos += 1;
        }
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ']' and !first) {
                self.pos += 1;
                return self.node(.{ .class = cls });
            }
            first = false;
            var lo: u32 = undefined;
            if (c == '\\') {
                self.pos += 1;
                if (self.pos >= self.src.len) return error.InvalidRegex;
                const e = self.src[self.pos];
                self.pos += 1;
                if (e == 'd') {
                    cls.digit = true;
                    continue;
                } else if (e == 'D') {
                    cls.not_digit = true;
                    continue;
                } else if (e == 'w') {
                    cls.word = true;
                    continue;
                } else if (e == 'W') {
                    cls.not_word = true;
                    continue;
                } else if (e == 's') {
                    cls.space = true;
                    continue;
                } else if (e == 'S') {
                    cls.not_space = true;
                    continue;
                }
                lo = switch (e) {
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    'f' => 0x0c,
                    'v' => 0x0b,
                    '0' => 0,
                    'b' => 8,
                    else => e,
                };
            } else {
                lo = try self.readCp();
            }
            if (self.peek() == '-' and self.pos + 1 < self.src.len and self.src[self.pos + 1] != ']') {
                self.pos += 1;
                var hi: u32 = undefined;
                if (self.peek() == '\\') {
                    self.pos += 1;
                    const e = self.src[self.pos];
                    self.pos += 1;
                    hi = switch (e) {
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        else => e,
                    };
                } else hi = try self.readCp();
                try cls.ranges.append(self.alloc, .{ lo, hi });
            } else {
                try cls.ranges.append(self.alloc, .{ lo, lo });
            }
        }
        return error.InvalidRegex;
    }
    fn parseAtom(self: *Parser) Error!*Node {
        if (self.pos >= self.src.len) return error.InvalidRegex;
        const c = self.src[self.pos];
        switch (c) {
            '(' => {
                self.pos += 1;
                var capture: ?usize = null;
                var look: ?enum { ahead, behind } = null;
                var neg = false;
                if (self.peek() == '?') {
                    self.pos += 1;
                    const k = self.peek() orelse return error.InvalidRegex;
                    if (k == ':') {
                        self.pos += 1;
                    } else if (k == '=') {
                        self.pos += 1;
                        look = .ahead;
                    } else if (k == '!') {
                        self.pos += 1;
                        look = .ahead;
                        neg = true;
                    } else if (k == '<') {
                        self.pos += 1;
                        const k2 = self.peek() orelse return error.InvalidRegex;
                        if (k2 == '=') {
                            self.pos += 1;
                            look = .behind;
                        } else if (k2 == '!') {
                            self.pos += 1;
                            look = .behind;
                            neg = true;
                        } else {
                            while (self.pos < self.src.len and self.src[self.pos] != '>') self.pos += 1;
                            if (self.pos >= self.src.len) return error.InvalidRegex;
                            self.pos += 1;
                            self.groups += 1;
                            capture = self.groups;
                        }
                    } else if (k == 'P') {
                        self.pos += 1;
                        if (self.peek() != '<') return error.InvalidRegex;
                        while (self.pos < self.src.len and self.src[self.pos] != '>') self.pos += 1;
                        if (self.pos >= self.src.len) return error.InvalidRegex;
                        self.pos += 1;
                        self.groups += 1;
                        capture = self.groups;
                    } else {
                        while (self.pos < self.src.len and (std.ascii.isAlphanumeric(self.src[self.pos]) or self.src[self.pos] == '-')) self.pos += 1;
                        if (self.peek() == ':') self.pos += 1;
                    }
                } else {
                    self.groups += 1;
                    capture = self.groups;
                }
                const inner = try self.parseAlt(true);
                if (self.peek() != ')') return error.InvalidRegex;
                self.pos += 1;
                if (look) |l| {
                    if (l == .ahead) return self.node(.{ .lookahead = .{ .neg = neg, .child = inner } });
                    return self.node(.{ .lookbehind = .{ .neg = neg, .child = inner } });
                }
                return self.node(.{ .group = .{ .idx = capture, .child = inner } });
            },
            '[' => return self.parseClass(),
            '.' => {
                self.pos += 1;
                return self.node(.any);
            },
            '^' => {
                self.pos += 1;
                return self.node(.{ .anchor = .start });
            },
            '$' => {
                self.pos += 1;
                return self.node(.{ .anchor = .end });
            },
            '\\' => {
                self.pos += 1;
                if (self.pos >= self.src.len) return error.InvalidRegex;
                const e = self.src[self.pos];
                self.pos += 1;
                if (try self.parseEscapeClass(e)) |cls| return self.node(.{ .class = cls });
                return switch (e) {
                    'b' => try self.node(.{ .anchor = .word_boundary }),
                    'B' => try self.node(.{ .anchor = .not_word_boundary }),
                    'n' => try self.node(.{ .char = '\n' }),
                    'r' => try self.node(.{ .char = '\r' }),
                    't' => try self.node(.{ .char = '\t' }),
                    'f' => try self.node(.{ .char = 0x0c }),
                    'v' => try self.node(.{ .char = 0x0b }),
                    '0' => try self.node(.{ .char = 0 }),
                    '1'...'9' => try self.node(.{ .backref = e - '0' }),
                    'x' => blk: {
                        const v = try self.readHex(2);
                        break :blk try self.node(.{ .char = v });
                    },
                    'u' => blk: {
                        if (self.peek() == '{') {
                            self.pos += 1;
                            const s = self.pos;
                            while (self.pos < self.src.len and self.src[self.pos] != '}') self.pos += 1;
                            const v = std.fmt.parseInt(u32, self.src[s..self.pos], 16) catch return error.InvalidRegex;
                            if (self.pos < self.src.len) self.pos += 1;
                            break :blk try self.node(.{ .char = v });
                        }
                        const v = try self.readHex(4);
                        break :blk try self.node(.{ .char = v });
                    },
                    'p', 'P' => try self.parseUnicodeProp(e == 'P'),
                    'c' => blk: {
                        if (self.pos < self.src.len) {
                            const ch = self.src[self.pos];
                            self.pos += 1;
                            break :blk try self.node(.{ .char = ch & 0x1f });
                        }
                        break :blk try self.node(.{ .char = 'c' });
                    },
                    'k' => try self.node(.{ .char = 'k' }),
                    else => try self.node(.{ .char = e }),
                };
            },
            else => {
                const cp = try self.readCp();
                return self.node(.{ .char = cp });
            },
        }
    }
    fn readHex(self: *Parser, n: usize) Error!u32 {
        if (self.pos + n > self.src.len) return error.InvalidRegex;
        const v = std.fmt.parseInt(u32, self.src[self.pos .. self.pos + n], 16) catch return error.InvalidRegex;
        self.pos += n;
        return v;
    }
    fn parseUnicodeProp(self: *Parser, neg: bool) Error!*Node {
        if (self.peek() == '{') {
            self.pos += 1;
            const s = self.pos;
            while (self.pos < self.src.len and self.src[self.pos] != '}') self.pos += 1;
            const name = self.src[s..self.pos];
            if (self.pos < self.src.len) self.pos += 1;
            var cls: Class = .{ .negated = neg };
            if (std.mem.eql(u8, name, "L") or std.mem.eql(u8, name, "Letter") or std.mem.eql(u8, name, "Alphabetic")) {
                try cls.ranges.append(self.alloc, .{ 'A', 'Z' });
                try cls.ranges.append(self.alloc, .{ 'a', 'z' });
                try cls.ranges.append(self.alloc, .{ 0x80, 0x10FFFF });
            } else if (std.mem.eql(u8, name, "N") or std.mem.eql(u8, name, "Nd") or std.mem.eql(u8, name, "Number")) {
                try cls.ranges.append(self.alloc, .{ '0', '9' });
            } else if (std.mem.eql(u8, name, "White_Space")) {
                cls.space = true;
            } else {
                try cls.ranges.append(self.alloc, .{ 0, 0x10FFFF });
            }
            return self.node(.{ .class = cls });
        }
        return self.node(.{ .char = 'p' });
    }
};

const Compiler = struct {
    alloc: std.mem.Allocator,
    prog: std.ArrayList(Inst) = .empty,
    flags: Flags,
    fn emit(self: *Compiler, inst: Inst) Error!usize {
        try self.prog.append(self.alloc, inst);
        return self.prog.items.len - 1;
    }
    fn compileNode(self: *Compiler, n: *Node) Error!void {
        switch (n.*) {
            .empty => {},
            .char => |cp| _ = try self.emit(.{ .char = cp }),
            .any => _ = try self.emit(if (self.flags.s) .any_nl else .any_no_nl),
            .class => |cls| _ = try self.emit(.{ .class = cls }),
            .seq => |items| for (items) |*it| try self.compileNode(it),
            .alt => |items| {
                var jmps: std.ArrayList(usize) = .empty;
                defer jmps.deinit(self.alloc);
                for (items, 0..) |*it, idx| {
                    if (idx + 1 < items.len) {
                        const split_at = try self.emit(.{ .split = .{ .a = self.prog.items.len + 1, .b = 0 } });
                        try self.compileNode(it);
                        const jmp_at = try self.emit(.{ .jmp = 0 });
                        try jmps.append(self.alloc, jmp_at);
                        self.prog.items[split_at].split.b = self.prog.items.len;
                    } else try self.compileNode(it);
                }
                for (jmps.items) |j| self.prog.items[j].jmp = self.prog.items.len;
            },
            .group => |g| {
                if (g.idx) |idx| {
                    _ = try self.emit(.{ .save = idx * 2 });
                    try self.compileNode(g.child);
                    _ = try self.emit(.{ .save = idx * 2 + 1 });
                } else try self.compileNode(g.child);
            },
            .repeat => |r| try self.compileRepeat(r.child, r.min, r.max, r.greedy),
            .anchor => |a| _ = try self.emit(.{ .begin = a }),
            .backref => |idx| _ = try self.emit(.{ .backref = idx }),
            .lookahead => |l| {
                const sub = try compileSub(self.alloc, l.child, self.flags);
                _ = try self.emit(.{ .look = .{ .prog = sub, .neg = l.neg, .behind = false } });
            },
            .lookbehind => |l| {
                const sub = try compileSub(self.alloc, l.child, self.flags);
                _ = try self.emit(.{ .look = .{ .prog = sub, .neg = l.neg, .behind = true } });
            },
        }
    }
    fn compileRepeat(self: *Compiler, child: *Node, min: u32, max: i64, greedy: bool) Error!void {
        var i: u32 = 0;
        while (i < min) : (i += 1) try self.compileNode(child);
        if (max < 0) {
            const split_at = try self.emit(.{ .split = .{ .a = 0, .b = 0 } });
            const body_start = self.prog.items.len;
            try self.compileNode(child);
            _ = try self.emit(.{ .jmp = split_at });
            const after = self.prog.items.len;
            self.prog.items[split_at].split = if (greedy) .{ .a = body_start, .b = after } else .{ .a = after, .b = body_start };
            return;
        }
        const opt: u32 = @intCast(@max(0, max - @as(i64, min)));
        var splits: std.ArrayList(usize) = .empty;
        defer splits.deinit(self.alloc);
        var k: u32 = 0;
        while (k < opt) : (k += 1) {
            const split_at = try self.emit(.{ .split = .{ .a = 0, .b = 0 } });
            try splits.append(self.alloc, split_at);
            try self.compileNode(child);
        }
        const after = self.prog.items.len;
        for (splits.items, 0..) |sp, idx| {
            const body_start = sp + 1;
            self.prog.items[sp].split = if (greedy) .{ .a = body_start, .b = after } else .{ .a = after, .b = body_start };
            _ = idx;
        }
    }
};
fn compileSub(alloc: std.mem.Allocator, node: *Node, flags: Flags) Error![]Inst {
    var c: Compiler = .{ .alloc = alloc, .flags = flags };
    try c.compileNode(node);
    _ = try c.emit(.match);
    return c.prog.toOwnedSlice(alloc);
}

const Slot = struct { start: ?usize = null, end: ?usize = null };
pub const VmResult = struct { end: usize, caps: []Slot };
const Vm = struct {
    alloc: std.mem.Allocator,
    input: []const u32,
    flags: Flags,
    steps: usize = 0,
    fn isWord(cp: u32) bool {
        return (cp >= '0' and cp <= '9') or (cp >= 'A' and cp <= 'Z') or (cp >= 'a' and cp <= 'z') or cp == '_' or cp >= 0x80;
    }
    fn classMatches(cls: Class, cp: u32, ci: bool) bool {
        var v = false;
        const c = if (ci and cp < 128) std.ascii.toLower(@intCast(cp)) else cp;
        for (cls.ranges.items) |r| {
            const lo = if (ci and r[0] < 128) std.ascii.toLower(@intCast(r[0])) else r[0];
            const hi = if (ci and r[1] < 128) std.ascii.toLower(@intCast(r[1])) else r[1];
            if (c >= lo and c <= hi) v = true;
        }
        if (cls.digit and cp >= '0' and cp <= '9') v = true;
        if (cls.not_digit and !(cp >= '0' and cp <= '9')) v = true;
        if (cls.word and isWord(cp)) v = true;
        if (cls.not_word and !isWord(cp)) v = true;
        if (cls.space and (cp == ' ' or cp == '\t' or cp == '\n' or cp == '\r' or cp == 0x0b or cp == 0x0c)) v = true;
        if (cls.not_space and !(cp == ' ' or cp == '\t' or cp == '\n' or cp == '\r' or cp == 0x0b or cp == 0x0c)) v = true;
        return if (cls.negated) !v else v;
    }
    fn run(self: *Vm, prog: []Inst, pc_in: usize, pos_in: usize, caps_in: []Slot) Error!?VmResult {
        var pc = pc_in;
        var pos = pos_in;
        var caps = caps_in;
        while (true) {
            self.steps += 1;
            if (self.steps > 2_000_000) return null;
            if (pc >= prog.len) return null;
            switch (prog[pc]) {
                .match => return .{ .end = pos, .caps = caps },
                .char => |cp| {
                    if (pos >= self.input.len) return null;
                    const c = self.input[pos];
                    const eq = if (self.flags.i and cp < 128 and c < 128)
                        std.ascii.toLower(@intCast(cp)) == std.ascii.toLower(@intCast(c))
                    else
                        cp == c;
                    if (!eq) return null;
                    pos += 1;
                    pc += 1;
                },
                .any_no_nl => {
                    if (pos >= self.input.len or self.input[pos] == '\n') return null;
                    pos += 1;
                    pc += 1;
                },
                .any_nl => {
                    if (pos >= self.input.len) return null;
                    pos += 1;
                    pc += 1;
                },
                .class => |cls| {
                    if (pos >= self.input.len) return null;
                    if (!classMatches(cls, self.input[pos], self.flags.i)) return null;
                    pos += 1;
                    pc += 1;
                },
                .save => |slot| {
                    const copy = try self.alloc.dupe(Slot, caps);
                    const group = slot / 2;
                    if (slot % 2 == 0) copy[group].start = pos else copy[group].end = pos;
                    caps = copy;
                    pc += 1;
                },
                .jmp => |t| pc = t,
                .split => |sp| {
                    if (try self.run(prog, sp.a, pos, try self.alloc.dupe(Slot, caps))) |r| return r;
                    pc = sp.b;
                },
                .backref => |idx| {
                    if (idx >= caps.len or caps[idx].start == null or caps[idx].end == null) return null;
                    const s = caps[idx].start.?;
                    const e = caps[idx].end.?;
                    const len = e - s;
                    if (pos + len > self.input.len) return null;
                    for (0..len) |k| if (self.input[pos + k] != self.input[s + k]) return null;
                    pos += len;
                    pc += 1;
                },
                .begin => |a| {
                    var ok = false;
                    switch (a) {
                        .start => ok = pos == 0 or (self.flags.m and pos > 0 and self.input[pos - 1] == '\n'),
                        .end => ok = pos == self.input.len or (self.flags.m and pos < self.input.len and self.input[pos] == '\n'),
                        .word_boundary => {
                            const lw = pos > 0 and isWord(self.input[pos - 1]);
                            const rw = pos < self.input.len and isWord(self.input[pos]);
                            ok = lw != rw;
                        },
                        .not_word_boundary => {
                            const lw = pos > 0 and isWord(self.input[pos - 1]);
                            const rw = pos < self.input.len and isWord(self.input[pos]);
                            ok = lw == rw;
                        },
                    }
                    if (!ok) return null;
                    pc += 1;
                },
                .look => |lk| {
                    var found: ?VmResult = null;
                    if (lk.behind) {
                        var s: usize = 0;
                        while (s <= pos) : (s += 1) {
                            if (try self.runSub(lk.prog, s, try self.alloc.dupe(Slot, caps), pos)) |r| {
                                found = r;
                                break;
                            }
                        }
                    } else {
                        found = try self.runSub(lk.prog, pos, try self.alloc.dupe(Slot, caps), null);
                    }
                    if (lk.neg) {
                        if (found != null) return null;
                    } else {
                        const r = found orelse return null;
                        caps = r.caps;
                        pos = r.end;
                    }
                    pc += 1;
                },
            }
        }
    }
    fn runSub(self: *Vm, prog: []Inst, pos: usize, caps: []Slot, require_end: ?usize) Error!?VmResult {
        const saved_steps = self.steps;
        _ = saved_steps;
        const r = try self.run(prog, 0, pos, caps);
        if (r) |res| {
            if (require_end) |want| {
                if (res.end != want) return null;
            }
            return res;
        }
        return null;
    }
};

pub fn exec(alloc: std.mem.Allocator, pattern: []const u8, flag_str: []const u8, input: []const u8) Error!?Match {
    return execFrom(alloc, pattern, flag_str, input, 0);
}
pub fn execFrom(alloc: std.mem.Allocator, pattern: []const u8, flag_str: []const u8, input: []const u8, start_byte: usize) Error!?Match {
    var flags: Flags = .{};
    for (flag_str) |c| switch (c) {
        'i' => flags.i = true,
        'm' => flags.m = true,
        's' => flags.s = true,
        else => {},
    };
    if (std.mem.eql(u8, pattern, "")) {
        const groups = try alloc.alloc([]const u8, 1);
        const present = try alloc.alloc(bool, 1);
        groups[0] = "";
        present[0] = true;
        return .{ .groups = groups, .present = present };
    }
    var parser: Parser = .{ .alloc = alloc, .src = pattern };
    const root = try parser.parseAlt(false);
    if (parser.pos < parser.src.len) return error.InvalidRegex;
    var comp: Compiler = .{ .alloc = alloc, .flags = flags };
    _ = try comp.emit(.{ .save = 0 });
    try comp.compileNode(root);
    _ = try comp.emit(.{ .save = 1 });
    _ = try comp.emit(.match);
    var cps: std.ArrayList(u32) = .empty;
    defer cps.deinit(alloc);
    var offs: std.ArrayList(usize) = .empty;
    defer offs.deinit(alloc);
    var ii: usize = 0;
    while (ii < input.len) {
        const len = std.unicode.utf8ByteSequenceLength(input[ii]) catch @as(usize, 1);
        const cp = std.unicode.utf8Decode(input[ii .. @min(input.len, ii + len)]) catch @as(u32, input[ii]);
        try offs.append(alloc, ii);
        try cps.append(alloc, cp);
        ii += @max(1, len);
    }
    try offs.append(alloc, input.len);
    var vm: Vm = .{ .alloc = alloc, .input = cps.items, .flags = flags };
    const nslots = parser.groups + 1;
    var start_cp: usize = 0;
    while (start_cp < offs.items.len) {
        if (offs.items[start_cp] >= start_byte or start_cp == offs.items.len - 1) break;
        start_cp += 1;
    }
    var st = start_cp;
    while (st <= cps.items.len) : (st += 1) {
        const caps0 = try alloc.alloc(Slot, nslots);
        for (caps0) |*s| s.* = .{};
        vm.steps = 0;
        const r = try vm.run(comp.prog.items, 0, st, caps0);
        if (r) |res| {
            const ng = nslots;
            const groups = try alloc.alloc([]const u8, ng);
            const present = try alloc.alloc(bool, ng);
            for (0..ng) |g| {
                if (res.caps[g].start) |s| {
                    const e = res.caps[g].end orelse s;
                    groups[g] = input[offs.items[s]..offs.items[e]];
                    present[g] = true;
                } else {
                    groups[g] = "";
                    present[g] = false;
                }
            }
            return .{ .groups = groups, .present = present };
        }
        if (st == cps.items.len) break;
    }
    return null;
}

test "basic groups quantifiers alternation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = (try exec(a, "^(ab)+c$", "", "ababc")).?;
    try std.testing.expectEqualStrings("ababc", m.groups[0]);
    const m2 = (try exec(a, "(\\d+)-(\\w+)", "", "x 42-xy")).?;
    try std.testing.expectEqualStrings("42", m2.groups[1]);
    try std.testing.expectEqualStrings("xy", m2.groups[2]);
    const m3 = (try exec(a, "cat|dog", "i", "DOG")).?;
    try std.testing.expectEqualStrings("DOG", m3.groups[0]);
}

test "lookahead backref class anchors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((try exec(a, "a(?=b)", "", "ab")) != null);
    try std.testing.expect((try exec(a, "a(?!b)", "", "ab")) == null);
    try std.testing.expect((try exec(a, "(.)\\1", "", "aa")) != null);
    try std.testing.expect((try exec(a, "^b", "m", "a\nb")) != null);
    try std.testing.expect((try exec(a, "[^0-9]+", "", "123abc")) != null);
}

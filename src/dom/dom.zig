const std = @import("std");

pub const Attr = struct { name: []const u8, value: []const u8 };
pub const Kind = enum { document, fragment, element, text, comment, doctype };

pub const Node = struct {
    kind: Kind,
    tag: []const u8 = "",
    data: []const u8 = "",
    attrs: std.ArrayList(Attr) = .empty,
    children: std.ArrayList(*Node) = .empty,
    parent: ?*Node = null,

    pub fn getAttr(self: *const Node, name: []const u8) ?[]const u8 {
        for (self.attrs.items) |a| if (std.ascii.eqlIgnoreCase(a.name, name)) return a.value;
        return null;
    }
    pub fn hasAttr(self: *const Node, name: []const u8) bool {
        return self.getAttr(name) != null;
    }
    pub fn setAttr(self: *Node, alloc: std.mem.Allocator, name: []const u8, value: []const u8) !void {
        for (self.attrs.items) |*a| {
            if (std.ascii.eqlIgnoreCase(a.name, name)) {
                a.value = value;
                return;
            }
        }
        try self.attrs.append(alloc, .{ .name = name, .value = value });
    }
    pub fn removeAttr(self: *Node, name: []const u8) void {
        for (self.attrs.items, 0..) |a, i| {
            if (std.ascii.eqlIgnoreCase(a.name, name)) {
                _ = self.attrs.swapRemove(i);
                return;
            }
        }
    }
    pub fn appendChild(self: *Node, alloc: std.mem.Allocator, child: *Node) !void {
        if (child.parent) |p| p.removeChild(child);
        child.parent = self;
        try self.children.append(alloc, child);
    }
    pub fn insertBefore(self: *Node, alloc: std.mem.Allocator, child: *Node, ref: ?*Node) !void {
        if (child.parent) |p| p.removeChild(child);
        child.parent = self;
        if (ref) |r| {
            for (self.children.items, 0..) |c, i| {
                if (c == r) {
                    try self.children.insert(alloc, i, child);
                    return;
                }
            }
        }
        try self.children.append(alloc, child);
    }
    pub fn removeChild(self: *Node, child: *Node) void {
        for (self.children.items, 0..) |c, i| {
            if (c == child) {
                _ = self.children.orderedRemove(i);
                child.parent = null;
                return;
            }
        }
    }
    pub fn firstChild(self: *const Node) ?*Node {
        return if (self.children.items.len > 0) self.children.items[0] else null;
    }
    pub fn lastChild(self: *const Node) ?*Node {
        return if (self.children.items.len > 0) self.children.items[self.children.items.len - 1] else null;
    }
    pub fn nextSibling(self: *const Node) ?*Node {
        const p = self.parent orelse return null;
        for (p.children.items, 0..) |c, i| {
            if (c == self and i + 1 < p.children.items.len) return p.children.items[i + 1];
        }
        return null;
    }
    pub fn prevSibling(self: *const Node) ?*Node {
        const p = self.parent orelse return null;
        for (p.children.items, 0..) |c, i| {
            if (c == self and i > 0) return p.children.items[i - 1];
        }
        return null;
    }
    pub fn textContent(self: *const Node, alloc: std.mem.Allocator) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        try collectText(self, &out.writer);
        return out.toOwnedSlice();
    }
    fn collectText(n: *const Node, w: *std.Io.Writer) !void {
        if (n.kind == .text) return w.writeAll(n.data);
        if (n.kind == .comment or n.kind == .doctype) return;
        for (n.children.items) |c| try collectText(c, w);
    }
    pub fn setTextContent(self: *Node, alloc: std.mem.Allocator, s: []const u8) !void {
        self.children.clearRetainingCapacity();
        if (s.len > 0) {
            const t = try alloc.create(Node);
            t.* = .{ .kind = .text, .data = s, .parent = self };
            try self.appendChild(alloc, t);
        }
    }
    pub fn clone(self: *Node, alloc: std.mem.Allocator, deep: bool) !*Node {
        const n = try alloc.create(Node);
        n.* = .{ .kind = self.kind, .tag = self.tag, .data = self.data };
        for (self.attrs.items) |a| try n.attrs.append(alloc, a);
        if (deep) {
            for (self.children.items) |c| {
                const cc = try c.clone(alloc, true);
                try n.appendChild(alloc, cc);
            }
        }
        return n;
    }
};

pub fn newNode(alloc: std.mem.Allocator, kind: Kind, tag: []const u8) !*Node {
    const n = try alloc.create(Node);
    n.* = .{ .kind = kind, .tag = tag };
    return n;
}
pub fn newText(alloc: std.mem.Allocator, data: []const u8) !*Node {
    const n = try alloc.create(Node);
    n.* = .{ .kind = .text, .data = data };
    return n;
}

pub fn findById(scope: *Node, id: []const u8) ?*Node {
    if (scope.kind == .element) {
        if (scope.getAttr("id")) |v| if (std.mem.eql(u8, v, id)) return scope;
    }
    for (scope.children.items) |c| {
        if (findById(c, id)) |r| return r;
    }
    return null;
}

const void_tags = std.StaticStringMap(void).initComptime(.{
    .{ "area", {} }, .{ "base", {} }, .{ "br", {} }, .{ "col", {} },
    .{ "embed", {} }, .{ "hr", {} }, .{ "img", {} }, .{ "input", {} },
    .{ "link", {} }, .{ "meta", {} },  .{ "param", {} }, .{ "source", {} },
    .{ "track", {} }, .{ "wbr", {} },
});
const head_tags = std.StaticStringMap(void).initComptime(.{
    .{ "base", {} }, .{ "link", {} }, .{ "meta", {} }, .{ "title", {} },
    .{ "script", {} }, .{ "style", {} }, .{ "noscript", {} }, .{ "template", {} },
});
const p_closers = std.StaticStringMap(void).initComptime(.{
    .{ "address", {} }, .{ "article", {} }, .{ "aside", {} }, .{ "blockquote", {} },
    .{ "details", {} }, .{ "div", {} }, .{ "dl", {} }, .{ "fieldset", {} },
    .{ "figcaption", {} }, .{ "figure", {} }, .{ "footer", {} }, .{ "form", {} },
    .{ "h1", {} }, .{ "h2", {} }, .{ "h3", {} }, .{ "h4", {} }, .{ "h5", {} },
    .{ "h6", {} }, .{ "header", {} }, .{ "hr", {} }, .{ "main", {} },
    .{ "nav", {} }, .{ "ol", {} }, .{ "p", {} }, .{ "pre", {} },
    .{ "section", {} }, .{ "table", {} }, .{ "ul", {} },
});

fn closesOn(open: []const u8, tag: []const u8) bool {
    if (p_closers.has(tag) and std.mem.eql(u8, open, "p")) return true;
    if (std.mem.eql(u8, tag, "li") and std.mem.eql(u8, open, "li")) return true;
    if ((std.mem.eql(u8, tag, "dt") or std.mem.eql(u8, tag, "dd")) and
        (std.mem.eql(u8, open, "dt") or std.mem.eql(u8, open, "dd"))) return true;
    if ((std.mem.eql(u8, tag, "td") or std.mem.eql(u8, tag, "th")) and
        (std.mem.eql(u8, open, "td") or std.mem.eql(u8, open, "th"))) return true;
    if (std.mem.eql(u8, tag, "tr") and
        (std.mem.eql(u8, open, "td") or std.mem.eql(u8, open, "th") or std.mem.eql(u8, open, "tr"))) return true;
    if ((std.mem.eql(u8, tag, "thead") or std.mem.eql(u8, tag, "tbody") or std.mem.eql(u8, tag, "tfoot")) and
        (std.mem.eql(u8, open, "td") or std.mem.eql(u8, open, "th") or std.mem.eql(u8, open, "tr") or
            std.mem.eql(u8, open, "thead") or std.mem.eql(u8, open, "tbody") or std.mem.eql(u8, open, "tfoot"))) return true;
    if (std.mem.eql(u8, tag, "option") and std.mem.eql(u8, open, "option")) return true;
    if (std.mem.eql(u8, tag, "optgroup") and (std.mem.eql(u8, open, "option") or std.mem.eql(u8, open, "optgroup"))) return true;
    if (std.mem.eql(u8, tag, "a") and std.mem.eql(u8, open, "a")) return true;
    if (std.mem.eql(u8, tag, "button") and std.mem.eql(u8, open, "button")) return true;
    if (tag.len == 2 and tag[0] == 'h' and tag[1] >= '1' and tag[1] <= '6' and open.len == 2 and open[0] == 'h' and
        open[1] >= '1' and open[1] <= '6') return true;
    return false;
}

const named_refs = std.StaticStringMap([]const u8).initComptime(.{
    .{ "amp", "&" }, .{ "lt", "<" }, .{ "gt", ">" }, .{ "quot", "\"" },
    .{ "apos", "'" }, .{ "nbsp", "\u{a0}" }, .{ "copy", "\u{00a9}" },
    .{ "reg", "\u{00ae}" }, .{ "trade", "\u{2122}" }, .{ "hellip", "\u{2026}" },
    .{ "mdash", "\u{2014}" }, .{ "ndash", "\u{2013}" }, .{ "laquo", "\u{00ab}" },
    .{ "raquo", "\u{00bb}" }, .{ "times", "\u{00d7}" }, .{ "divide", "\u{00f7}" },
    .{ "plusmn", "\u{00b1}" }, .{ "deg", "\u{00b0}" }, .{ "micro", "\u{00b5}" },
    .{ "para", "\u{00b6}" }, .{ "middot", "\u{00b7}" }, .{ "bull", "\u{2022}" },
    .{ "euro", "\u{20ac}" }, .{ "pound", "\u{00a3}" }, .{ "yen", "\u{00a5}" },
    .{ "cent", "\u{00a2}" }, .{ "auml", "\u{00e4}" }, .{ "ouml", "\u{00f6}" },
    .{ "uuml", "\u{00fc}" }, .{ "Auml", "\u{00c4}" }, .{ "Ouml", "\u{00d6}" },
    .{ "Uuml", "\u{00dc}" }, .{ "eacute", "\u{00e9}" }, .{ "egrave", "\u{00e8}" },
    .{ "agrave", "\u{00e0}" }, .{ "ccedil", "\u{00e7}" }, .{ "ntilde", "\u{00f1}" },
    .{ "szlig", "\u{00df}" }, .{ "alpha", "\u{03b1}" }, .{ "beta", "\u{03b2}" },
    .{ "pi", "\u{03c0}" }, .{ "infin", "\u{221e}" }, .{ "ne", "\u{2260}" },
    .{ "le", "\u{2264}" }, .{ "ge", "\u{2265}" }, .{ "rarr", "\u{2192}" },
    .{ "larr", "\u{2190}" }, .{ "uarr", "\u{2191}" }, .{ "darr", "\u{2193}" },
    .{ "harr", "\u{2194}" }, .{ "heart", "\u{2665}" }, .{ "spades", "\u{2660}" },
    .{ "clubs", "\u{2663}" }, .{ "diams", "\u{2666}" }, .{ "check", "\u{2713}" },
    .{ "cross", "\u{2717}" }, .{ "star", "\u{2605}" },
});

pub fn decodeRefs(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '&') == null) return s;
    var out: std.Io.Writer.Allocating = .init(alloc);
    const w = &out.writer;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '&') {
            try w.writeByte(s[i]);
            i += 1;
            continue;
        }
        const semi = std.mem.indexOfScalarPos(u8, s, i, ';') orelse {
            try w.writeAll(s[i..]);
            break;
        };
        if (semi - i > 12) {
            try w.writeByte('&');
            i += 1;
            continue;
        }
        const body = s[i + 1 .. semi];
        if (body.len > 1 and body[0] == '#') {
            const cp: u32 = if (body.len > 2 and (body[1] == 'x' or body[1] == 'X'))
                std.fmt.parseInt(u32, body[2..], 16) catch 0xFFFD
            else
                std.fmt.parseInt(u32, body[1..], 10) catch 0xFFFD;
            var buf: [4]u8 = undefined;
            const enc_len = std.unicode.utf8Encode(@intCast(cp), &buf) catch {
                try w.writeAll("\u{fffd}");
                i = semi + 1;
                continue;
            };
            try w.writeAll(buf[0..enc_len]);
            i = semi + 1;
            continue;
        }
        if (named_refs.get(body)) |rep| {
            try w.writeAll(rep);
            i = semi + 1;
            continue;
        }
        try w.writeByte('&');
        i += 1;
    }
    return out.toOwnedSlice();
}

pub const ScriptHook = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, script: *Node) void,
};

pub const Parser = struct {
    alloc: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,
    doc: *Node,
    stack: std.ArrayList(*Node) = .empty,
    html_el: ?*Node = null,
    head_el: ?*Node = null,
    body_el: ?*Node = null,
    fragment: bool = false,
    hook: ?ScriptHook = null,

    fn top(self: *Parser) *Node {
        if (self.stack.items.len == 0) return self.doc;
        return self.stack.items[self.stack.items.len - 1];
    }
    fn ensureHtml(self: *Parser) !*Node {
        if (self.html_el) |h| return h;
        const h = try newNode(self.alloc, .element, "html");
        try self.doc.appendChild(self.alloc, h);
        try self.stack.append(self.alloc, h);
        self.html_el = h;
        return h;
    }
    fn ensureHead(self: *Parser) !*Node {
        if (self.head_el) |h| return h;
        _ = try self.ensureHtml();
        const h = try newNode(self.alloc, .element, "head");
        const body = self.body_el;
        if (body) |b| {
            try self.html_el.?.insertBefore(self.alloc, h, b);
        } else {
            try self.html_el.?.appendChild(self.alloc, h);
        }
        self.head_el = h;
        return h;
    }
    fn ensureBody(self: *Parser) !*Node {
        if (self.body_el) |b| {
            if (!self.onStack(b)) try self.push(b);
            return b;
        }
        _ = try self.ensureHtml();
        _ = try self.ensureHead();
        while (self.stack.items.len > 0 and self.top() != self.html_el.?) _ = self.stack.pop();
        const b = try newNode(self.alloc, .element, "body");
        try self.html_el.?.appendChild(self.alloc, b);
        try self.stack.append(self.alloc, b);
        self.body_el = b;
        return b;
    }
    fn onStack(self: *Parser, n: *Node) bool {
        for (self.stack.items) |s| if (s == n) return true;
        return false;
    }
    fn push(self: *Parser, n: *Node) !void {
        try self.stack.append(self.alloc, n);
    }
    fn popUntil(self: *Parser, n: *Node) void {
        while (self.stack.items.len > 0) {
            const t = self.stack.pop().?;
            if (t == n) break;
        }
    }
    fn closeImplied(self: *Parser, tag: []const u8) void {
        while (self.stack.items.len > 0) {
            const t = self.top();
            if (t.kind != .element or !closesOn(t.tag, tag)) break;
            _ = self.stack.pop();
        }
    }
    fn inBodyContext(self: *Parser) bool {
        if (self.fragment) return true;
        return self.body_el != null and self.onStack(self.body_el.?);
    }
    fn parentFor(self: *Parser, tag: []const u8) !*Node {
        if (self.fragment) return self.doc;
        if (!self.inBodyContext() and head_tags.has(tag)) {
            const h = try self.ensureHead();
            if (!self.onStack(h)) {
                _ = try self.ensureHtml();
                try self.push(h);
            }
            return self.top();
        }
        const b = try self.ensureBody();
        _ = b;
        return self.top();
    }
    fn appendText(self: *Parser, raw: []const u8, decode: bool) !void {
        if (raw.len == 0) return;
        const text = if (decode) try decodeRefs(self.alloc, raw) else raw;
        if (self.fragment) {
            const t = try newText(self.alloc, text);
            try self.top().appendChild(self.alloc, t);
            return;
        }
        const t = self.top();
        const ws_only = std.mem.trim(u8, text, " \t\n\r\x0c").len == 0;
        if (!self.inBodyContext() and (t == self.doc or t.kind != .element or
            (t == self.html_el or t == self.head_el)))
        {
            if (ws_only) return;
            _ = try self.ensureBody();
        }
        const parent = self.top();
        if (parent.lastChild()) |last| {
            if (last.kind == .text) {
                last.data = try std.mem.concat(self.alloc, u8, &.{ last.data, text });
                return;
            }
        }
        const tn = try newText(self.alloc, text);
        try parent.appendChild(self.alloc, tn);
    }
    fn skipWs(self: *Parser) void {
        while (self.pos < self.src.len and std.ascii.isWhitespace(self.src[self.pos])) self.pos += 1;
    }
    fn parseTagName(self: *Parser) []const u8 {
        const start = self.pos;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (std.ascii.isWhitespace(c) or c == '/' or c == '>') break;
            self.pos += 1;
        }
        return self.src[start..self.pos];
    }
    fn parseAttrs(self: *Parser, el: *Node) !bool {
        while (true) {
            self.skipWs();
            if (self.pos >= self.src.len) return false;
            const c = self.src[self.pos];
            if (c == '>') {
                self.pos += 1;
                return false;
            }
            if (c == '/') {
                self.pos += 1;
                self.skipWs();
                if (self.pos < self.src.len and self.src[self.pos] == '>') {
                    self.pos += 1;
                    return true;
                }
                continue;
            }
            const ns = self.pos;
            while (self.pos < self.src.len) {
                const ch = self.src[self.pos];
                if (std.ascii.isWhitespace(ch) or ch == '=' or ch == '/' or ch == '>') break;
                self.pos += 1;
            }
            const aname_raw = self.src[ns..self.pos];
            if (aname_raw.len == 0) {
                self.pos += 1;
                continue;
            }
            const aname = try self.alloc.dupe(u8, aname_raw);
            _ = std.ascii.lowerString(aname, aname);
            self.skipWs();
            var value: []const u8 = "";
            if (self.pos < self.src.len and self.src[self.pos] == '=') {
                self.pos += 1;
                self.skipWs();
                if (self.pos < self.src.len) {
                    const q = self.src[self.pos];
                    if (q == '"' or q == '\'') {
                        self.pos += 1;
                        const vs = self.pos;
                        while (self.pos < self.src.len and self.src[self.pos] != q) self.pos += 1;
                        value = try decodeRefs(self.alloc, self.src[vs..self.pos]);
                        if (self.pos < self.src.len) self.pos += 1;
                    } else {
                        const vs = self.pos;
                        while (self.pos < self.src.len and !std.ascii.isWhitespace(self.src[self.pos]) and self.src[self.pos] != '>') self.pos += 1;
                        value = try decodeRefs(self.alloc, self.src[vs..self.pos]);
                    }
                }
            }
            if (!el.hasAttr(aname)) try el.attrs.append(self.alloc, .{ .name = aname, .value = value });
        }
    }
    fn scanRawEnd(self: *Parser, tag: []const u8) []const u8 {
        const start = self.pos;
        var i = self.pos;
        while (i < self.src.len) {
            const lt = std.mem.indexOfScalarPos(u8, self.src, i, '<') orelse {
                self.pos = self.src.len;
                return self.src[start..];
            };
            if (lt + 1 >= self.src.len or self.src[lt + 1] != '/') {
                i = lt + 1;
                continue;
            }
            const name_start = lt + 2;
            if (name_start + tag.len > self.src.len) {
                i = lt + 1;
                continue;
            }
            if (!std.ascii.eqlIgnoreCase(self.src[name_start .. name_start + tag.len], tag)) {
                i = lt + 1;
                continue;
            }
            const after = name_start + tag.len;
            if (after >= self.src.len) {
                self.pos = self.src.len;
                return self.src[start..lt];
            }
            const ac = self.src[after];
            if (ac == '>' or ac == '/' or std.ascii.isWhitespace(ac)) {
                const content = self.src[start..lt];
                self.pos = lt + 2 + tag.len;
                while (self.pos < self.src.len and self.src[self.pos] != '>') self.pos += 1;
                if (self.pos < self.src.len) self.pos += 1;
                return content;
            }
            i = lt + 1;
        }
        self.pos = self.src.len;
        return self.src[start..];
    }
    fn handleStartTag(self: *Parser, tag_in: []const u8) !void {
        const tag_buf = try self.alloc.dupe(u8, tag_in);
        _ = std.ascii.lowerString(tag_buf, tag_buf);
        const tag = tag_buf;
        const el = try newNode(self.alloc, .element, tag);
        _ = try self.parseAttrs(el);
        if (!self.fragment and std.mem.eql(u8, tag, "html")) {
            const h = try self.ensureHtml();
            for (el.attrs.items) |a| if (!h.hasAttr(a.name)) try h.attrs.append(self.alloc, a);
            return;
        }
        if (!self.fragment and std.mem.eql(u8, tag, "head")) {
            const h = try self.ensureHead();
            for (el.attrs.items) |a| if (!h.hasAttr(a.name)) try h.attrs.append(self.alloc, a);
            if (!self.onStack(h)) try self.push(h);
            return;
        }
        if (!self.fragment and std.mem.eql(u8, tag, "body")) {
            const b = try self.ensureBody();
            for (el.attrs.items) |a| if (!b.hasAttr(a.name)) try b.attrs.append(self.alloc, a);
            return;
        }
        if (!self.fragment and !self.inBodyContext() and !head_tags.has(tag)) {
            _ = try self.ensureBody();
        }
        self.closeImplied(tag);
        if (std.mem.eql(u8, tag, "form")) {
            for (self.stack.items) |s| if (std.mem.eql(u8, s.tag, "form")) return;
        }
        const parent = try self.parentFor(tag);
        try parent.appendChild(self.alloc, el);
        if (void_tags.has(tag)) return;
        try self.push(el);
        if (std.mem.eql(u8, tag, "script") or std.mem.eql(u8, tag, "style")) {
            const content = self.scanRawEnd(tag);
            if (content.len > 0) {
                const t = try newText(self.alloc, content);
                try el.appendChild(self.alloc, t);
            }
            _ = self.stack.pop();
            if (std.mem.eql(u8, tag, "script")) {
                if (self.hook) |h| h.func(h.ctx, el);
            }
            return;
        }
        if (std.mem.eql(u8, tag, "title") or std.mem.eql(u8, tag, "textarea")) {
            const content = self.scanRawEnd(tag);
            const decoded = try decodeRefs(self.alloc, content);
            if (decoded.len > 0) {
                const t = try newText(self.alloc, decoded);
                try el.appendChild(self.alloc, t);
            }
            _ = self.stack.pop();
            return;
        }
        if (std.mem.eql(u8, tag, "plaintext")) {
            const rest = self.src[self.pos..];
            self.pos = self.src.len;
            const t = try newText(self.alloc, rest);
            try el.appendChild(self.alloc, t);
            _ = self.stack.pop();
            return;
        }
        if (std.mem.eql(u8, tag, "xmp") or std.mem.eql(u8, tag, "iframe") or std.mem.eql(u8, tag, "noembed") or std.mem.eql(u8, tag, "noframes")) {
            const content = self.scanRawEnd(tag);
            if (content.len > 0) {
                const t = try newText(self.alloc, content);
                try el.appendChild(self.alloc, t);
            }
            _ = self.stack.pop();
            return;
        }
    }
    fn handleEndTag(self: *Parser, tag_in: []const u8) !void {
        const tag_buf = try self.alloc.dupe(u8, tag_in);
        _ = std.ascii.lowerString(tag_buf, tag_buf);
        const tag = tag_buf;
        while (self.pos < self.src.len and self.src[self.pos] != '>') self.pos += 1;
        if (self.pos < self.src.len) self.pos += 1;
        if (std.mem.eql(u8, tag, "br")) {
            const el = try newNode(self.alloc, .element, "br");
            const parent = try self.parentFor("br");
            try parent.appendChild(self.alloc, el);
            return;
        }
        if (std.mem.eql(u8, tag, "body") or std.mem.eql(u8, tag, "html")) return;
        if (std.mem.eql(u8, tag, "head")) {
            if (self.head_el) |h| if (self.onStack(h)) self.popUntil(h);
            return;
        }
        var i = self.stack.items.len;
        while (i > 0) {
            i -= 1;
            const n = self.stack.items[i];
            if (n.kind == .element and std.mem.eql(u8, n.tag, tag)) {
                while (self.stack.items.len > i) _ = self.stack.pop();
                return;
            }
            if (self.fragment and n == self.doc) break;
        }
    }
    pub fn run(self: *Parser) !void {
        if (self.fragment) {
            try self.push(self.doc);
        }
        while (self.pos < self.src.len) {
            const lt = std.mem.indexOfScalarPos(u8, self.src, self.pos, '<');
            const text_end = lt orelse self.src.len;
            if (text_end > self.pos) {
                try self.appendText(self.src[self.pos..text_end], true);
                self.pos = text_end;
                continue;
            }
            if (self.pos + 1 >= self.src.len) {
                try self.appendText("<", true);
                self.pos += 1;
                continue;
            }
            const n = self.src[self.pos + 1];
            if (n == '!') {
                if (std.mem.startsWith(u8, self.src[self.pos..], "<!--")) {
                    const end = std.mem.indexOf(u8, self.src[self.pos + 4 ..], "-->") orelse {
                        self.pos = self.src.len;
                        break;
                    };
                    const parent = try self.parentFor("#comment");
                    const c = try newNode(self.alloc, .comment, "");
                    c.data = self.src[self.pos + 4 .. self.pos + 4 + end];
                    try parent.appendChild(self.alloc, c);
                    self.pos = self.pos + 4 + end + 3;
                    continue;
                }
                if (std.ascii.eqlIgnoreCase(self.src[self.pos .. @min(self.src.len, self.pos + 9)], "<!doctype")) {
                    while (self.pos < self.src.len and self.src[self.pos] != '>') self.pos += 1;
                    if (self.pos < self.src.len) self.pos += 1;
                    const d = try newNode(self.alloc, .doctype, "html");
                    try self.doc.appendChild(self.alloc, d);
                    continue;
                }
                while (self.pos < self.src.len and self.src[self.pos] != '>') self.pos += 1;
                if (self.pos < self.src.len) self.pos += 1;
                continue;
            }
            if (n == '?') {
                while (self.pos < self.src.len and self.src[self.pos] != '>') self.pos += 1;
                if (self.pos < self.src.len) self.pos += 1;
                continue;
            }
            if (n == '/') {
                self.pos += 2;
                const name = self.parseTagName();
                if (name.len == 0) {
                    while (self.pos < self.src.len and self.src[self.pos] != '>') self.pos += 1;
                    if (self.pos < self.src.len) self.pos += 1;
                    continue;
                }
                try self.handleEndTag(name);
                continue;
            }
            if (std.ascii.isAlphabetic(n)) {
                self.pos += 1;
                const name = self.parseTagName();
                try self.handleStartTag(name);
                continue;
            }
            try self.appendText("<", true);
            self.pos += 1;
        }
        if (!self.fragment) {
            _ = try self.ensureHtml();
            _ = try self.ensureHead();
            _ = try self.ensureBody();
        }
    }
};

pub fn parse(alloc: std.mem.Allocator, html: []const u8) !*Node {
    return parseWithHook(alloc, html, null);
}
pub fn parseWithHook(alloc: std.mem.Allocator, html: []const u8, hook: ?ScriptHook) !*Node {
    const doc = try newNode(alloc, .document, "");
    return parseInto(alloc, html, hook, doc);
}
pub fn parseInto(alloc: std.mem.Allocator, html: []const u8, hook: ?ScriptHook, doc: *Node) !*Node {
    var p: Parser = .{ .alloc = alloc, .src = html, .doc = doc, .hook = hook };
    try p.run();
    return doc;
}
pub fn parseFragment(alloc: std.mem.Allocator, html: []const u8) !*Node {
    const root = try newNode(alloc, .fragment, "");
    var p: Parser = .{ .alloc = alloc, .src = html, .doc = root, .fragment = true };
    try p.run();
    return root;
}

pub fn serializeNode(alloc: std.mem.Allocator, node: *Node, w: *std.Io.Writer) !void {
    switch (node.kind) {
        .document, .fragment => {
            for (node.children.items) |c| try serializeNode(alloc, c, w);
        },
        .doctype => try w.writeAll("<!DOCTYPE html>"),
        .comment => {
            try w.writeAll("<!--");
            try w.writeAll(node.data);
            try w.writeAll("-->");
        },
        .text => {
            const raw = node.parent != null and (std.mem.eql(u8, node.parent.?.tag, "script") or std.mem.eql(u8, node.parent.?.tag, "style"));
            if (raw) {
                try w.writeAll(node.data);
            } else {
                try escapeText(w, node.data);
            }
        },
        .element => {
            try w.writeByte('<');
            try w.writeAll(node.tag);
            for (node.attrs.items) |a| {
                try w.writeByte(' ');
                try w.writeAll(a.name);
                if (a.value.len > 0 or true) {
                    try w.writeAll("=\"");
                    try escapeAttr(w, a.value);
                    try w.writeByte('"');
                }
            }
            try w.writeByte('>');
            if (void_tags.has(node.tag)) return;
            for (node.children.items) |c| try serializeNode(alloc, c, w);
            try w.writeAll("</");
            try w.writeAll(node.tag);
            try w.writeByte('>');
        },
    }
}
fn escapeText(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            else => try w.writeByte(c),
        }
    }
}
fn escapeAttr(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '&' => try w.writeAll("&amp;"),
            '"' => try w.writeAll("&quot;"),
            else => try w.writeByte(c),
        }
    }
}
pub fn outerHtml(alloc: std.mem.Allocator, node: *Node) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    try serializeNode(alloc, node, &out.writer);
    return out.toOwnedSlice();
}
pub fn innerHtml(alloc: std.mem.Allocator, node: *Node) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    for (node.children.items) |c| try serializeNode(alloc, c, &out.writer);
    return out.toOwnedSlice();
}

const Combinator = enum { descendant, child, adjacent, sibling };
const AttrOp = enum { exists, eq, includes, dash, prefix, suffix, contains };
const PseudoKind = enum { first_child, last_child, only_child, first_of_type, last_of_type, nth_child, nth_of_type, empty, root };
const Pseudo = struct { kind: PseudoKind, a: i64 = 0, b: i64 = 0 };
const AttrCond = struct { name: []const u8, op: AttrOp, value: []const u8 = "" };
const Compound = struct {
    tag: ?[]const u8 = null,
    id: ?[]const u8 = null,
    classes: [][]const u8 = &.{},
    attrs: []AttrCond = &.{},
    pseudos: []Pseudo = &.{},
};
const Complex = struct { compounds: []Compound, combs: []Combinator };

fn skipSelWs(s: []const u8, i: *usize) bool {
    var had = false;
    while (i.* < s.len and std.ascii.isWhitespace(s[i.*])) {
        i.* += 1;
        had = true;
    }
    return had;
}
fn readIdent(s: []const u8, i: *usize) []const u8 {
    const start = i.*;
    while (i.* < s.len) {
        const c = s[i.*];
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80) {
            i.* += 1;
        } else if (c == '\\' and i.* + 1 < s.len) {
            i.* += 2;
        } else break;
    }
    return s[start..i.*];
}
fn parseNth(s0: []const u8) !struct { a: i64, b: i64 } {
    var s: []const u8 = s0;
    const t = std.mem.trim(u8, s0, " \t");
    if (std.mem.eql(u8, t, "odd")) return .{ .a = 2, .b = 1 };
    if (std.mem.eql(u8, t, "even")) return .{ .a = 2, .b = 0 };
    if (std.mem.indexOfScalar(u8, t, 'n')) |idx| {
        const apart = std.mem.trim(u8, t[0..idx], " \t");
        const bpart = std.mem.trim(u8, t[idx + 1 ..], " \t");
        var a: i64 = 1;
        if (apart.len > 0 and !std.mem.eql(u8, apart, "+")) {
            if (std.mem.eql(u8, apart, "-")) a = -1 else a = std.fmt.parseInt(i64, apart, 10) catch return error.InvalidSelector;
        }
        var b: i64 = 0;
        if (bpart.len > 0) b = std.fmt.parseInt(i64, bpart, 10) catch return error.InvalidSelector;
        return .{ .a = a, .b = b };
    }
    _ = &s;
    const v = std.fmt.parseInt(i64, t, 10) catch return error.InvalidSelector;
    return .{ .a = 0, .b = v };
}
fn parseCompound(alloc: std.mem.Allocator, s: []const u8, i: *usize) !Compound {
    var c: Compound = .{};
    var classes: std.ArrayList([]const u8) = .empty;
    var attrs: std.ArrayList(AttrCond) = .empty;
    var pseudos: std.ArrayList(Pseudo) = .empty;
    if (i.* < s.len and s[i.*] == '*') {
        i.* += 1;
    } else if (i.* < s.len and (std.ascii.isAlphabetic(s[i.*]) or s[i.*] == '_' or s[i.*] >= 0x80)) {
        c.tag = readIdent(s, i);
    }
    while (i.* < s.len) {
        const ch = s[i.*];
        if (ch == '.') {
            i.* += 1;
            const cl = readIdent(s, i);
            if (cl.len == 0) return error.InvalidSelector;
            try classes.append(alloc, cl);
        } else if (ch == '#') {
            i.* += 1;
            c.id = readIdent(s, i);
            if (c.id.?.len == 0) return error.InvalidSelector;
        } else if (ch == '[') {
            i.* += 1;
            _ = skipSelWs(s, i);
            const name = readIdent(s, i);
            _ = skipSelWs(s, i);
            var cond: AttrCond = .{ .name = name, .op = .exists };
            if (i.* < s.len and s[i.*] != ']') {
                if (i.* + 1 < s.len and s[i.* + 1] == '=') {
                    cond.op = switch (s[i.*]) {
                        '~' => .includes,
                        '|' => .dash,
                        '^' => .prefix,
                        '$' => .suffix,
                        '*' => .contains,
                        else => return error.InvalidSelector,
                    };
                    i.* += 2;
                } else if (s[i.*] == '=') {
                    cond.op = .eq;
                    i.* += 1;
                } else return error.InvalidSelector;
                _ = skipSelWs(s, i);
                if (i.* < s.len and (s[i.*] == '"' or s[i.*] == '\'')) {
                    const q = s[i.*];
                    i.* += 1;
                    const vs = i.*;
                    while (i.* < s.len and s[i.*] != q) i.* += 1;
                    cond.value = s[vs..i.*];
                    if (i.* < s.len) i.* += 1;
                } else {
                    cond.value = readIdent(s, i);
                }
                _ = skipSelWs(s, i);
            }
            if (i.* >= s.len or s[i.*] != ']') return error.InvalidSelector;
            i.* += 1;
            try attrs.append(alloc, cond);
        } else if (ch == ':') {
            i.* += 1;
            if (i.* < s.len and s[i.*] == ':') return error.InvalidSelector;
            const name = readIdent(s, i);
            const lname_buf = try alloc.dupe(u8, name);
            _ = std.ascii.lowerString(lname_buf, lname_buf);
            var p: Pseudo = undefined;
            if (std.mem.eql(u8, lname_buf, "first-child")) p = .{ .kind = .first_child }
            else if (std.mem.eql(u8, lname_buf, "last-child")) p = .{ .kind = .last_child }
            else if (std.mem.eql(u8, lname_buf, "only-child")) p = .{ .kind = .only_child }
            else if (std.mem.eql(u8, lname_buf, "first-of-type")) p = .{ .kind = .first_of_type }
            else if (std.mem.eql(u8, lname_buf, "last-of-type")) p = .{ .kind = .last_of_type }
            else if (std.mem.eql(u8, lname_buf, "empty")) p = .{ .kind = .empty }
            else if (std.mem.eql(u8, lname_buf, "root")) p = .{ .kind = .root }
            else if (std.mem.eql(u8, lname_buf, "nth-child") or std.mem.eql(u8, lname_buf, "nth-of-type")) {
                if (i.* >= s.len or s[i.*] != '(') return error.InvalidSelector;
                i.* += 1;
                const vs = i.*;
                while (i.* < s.len and s[i.*] != ')') i.* += 1;
                if (i.* >= s.len) return error.InvalidSelector;
                const nth = try parseNth(s[vs..i.*]);
                i.* += 1;
                p = .{ .kind = if (std.mem.eql(u8, lname_buf, "nth-child")) .nth_child else .nth_of_type, .a = nth.a, .b = nth.b };
            } else return error.InvalidSelector;
            try pseudos.append(alloc, p);
        } else break;
    }
    c.classes = try classes.toOwnedSlice(alloc);
    c.attrs = try attrs.toOwnedSlice(alloc);
    c.pseudos = try pseudos.toOwnedSlice(alloc);
    if (c.tag == null and c.id == null and c.classes.len == 0 and c.attrs.len == 0 and c.pseudos.len == 0 and
        !(i.* < s.len and s[i.*] == '*'))
    {
        if (c.tag == null and c.id == null and c.classes.len == 0 and c.attrs.len == 0 and c.pseudos.len == 0) {
            const saved = i.*;
            _ = saved;
        }
    }
    return c;
}
fn parseSelector(alloc: std.mem.Allocator, sel: []const u8) ![]Complex {
    var groups: std.ArrayList(Complex) = .empty;
    var i: usize = 0;
    while (true) {
        _ = skipSelWs(sel, &i);
        var compounds: std.ArrayList(Compound) = .empty;
        var combs: std.ArrayList(Combinator) = .empty;
        const first = try parseCompound(alloc, sel, &i);
        if (first.tag == null and first.id == null and first.classes.len == 0 and first.attrs.len == 0 and first.pseudos.len == 0) {
            if (!(std.mem.indexOfScalar(u8, sel, '*') != null)) return error.InvalidSelector;
        }
        try compounds.append(alloc, first);
        while (true) {
            const had_ws = skipSelWs(sel, &i);
            if (i >= sel.len or sel[i] == ',') break;
            var comb: Combinator = .descendant;
            if (sel[i] == '>') {
                comb = .child;
                i += 1;
                _ = skipSelWs(sel, &i);
            } else if (sel[i] == '+') {
                comb = .adjacent;
                i += 1;
                _ = skipSelWs(sel, &i);
            } else if (sel[i] == '~') {
                comb = .sibling;
                i += 1;
                _ = skipSelWs(sel, &i);
            } else if (!had_ws) return error.InvalidSelector;
            const comp = try parseCompound(alloc, sel, &i);
            try combs.append(alloc, comb);
            try compounds.append(alloc, comp);
        }
        try groups.append(alloc, .{ .compounds = try compounds.toOwnedSlice(alloc), .combs = try combs.toOwnedSlice(alloc) });
        _ = skipSelWs(sel, &i);
        if (i >= sel.len) break;
        if (sel[i] != ',') return error.InvalidSelector;
        i += 1;
    }
    return groups.toOwnedSlice(alloc);
}
fn elementIndex(node: *const Node, of_type: bool) i64 {
    const p = node.parent orelse return 1;
    var idx: i64 = 0;
    for (p.children.items) |c| {
        if (c.kind != .element) continue;
        if (of_type and !std.mem.eql(u8, c.tag, node.tag)) continue;
        idx += 1;
        if (c == node) return idx;
    }
    return idx;
}
fn elementIndexFromEnd(node: *const Node, of_type: bool) i64 {
    const p = node.parent orelse return 1;
    var idx: i64 = 0;
    var j = p.children.items.len;
    while (j > 0) {
        j -= 1;
        const c = p.children.items[j];
        if (c.kind != .element) continue;
        if (of_type and !std.mem.eql(u8, c.tag, node.tag)) continue;
        idx += 1;
        if (c == node) return idx;
    }
    return idx;
}
fn nthMatches(idx: i64, a: i64, b: i64) bool {
    if (a == 0) return idx == b;
    const diff = idx - b;
    if (a > 0) return diff >= 0 and @mod(diff, a) == 0;
    return diff <= 0 and @mod(diff, a) == 0;
}
fn matchCompound(node: *const Node, c: Compound) bool {
    if (node.kind != .element) return false;
    if (c.tag) |t| if (!std.ascii.eqlIgnoreCase(node.tag, t)) return false;
    if (c.id) |id| {
        const v = node.getAttr("id") orelse return false;
        if (!std.mem.eql(u8, v, id)) return false;
    }
    for (c.classes) |cl| {
        const v = node.getAttr("class") orelse return false;
        var it = std.mem.tokenizeAny(u8, v, " \t\n\r\x0c");
        var ok = false;
        while (it.next()) |tok| if (std.mem.eql(u8, tok, cl)) {
            ok = true;
            break;
        };
        if (!ok) return false;
    }
    for (c.attrs) |a| {
        const v = node.getAttr(a.name) orelse return false;
        switch (a.op) {
            .exists => {},
            .eq => if (!std.mem.eql(u8, v, a.value)) return false,
            .includes => {
                var it = std.mem.tokenizeAny(u8, v, " \t\n\r\x0c");
                var ok = false;
                while (it.next()) |tok| if (std.mem.eql(u8, tok, a.value)) {
                    ok = true;
                    break;
                };
                if (!ok) return false;
            },
            .dash => if (!(std.mem.eql(u8, v, a.value) or (v.len > a.value.len and std.mem.eql(u8, v[0..a.value.len], a.value) and v[a.value.len] == '-'))) return false,
            .prefix => if (!std.mem.startsWith(u8, v, a.value)) return false,
            .suffix => if (!std.mem.endsWith(u8, v, a.value)) return false,
            .contains => if (std.mem.indexOf(u8, v, a.value) == null) return false,
        }
    }
    for (c.pseudos) |p| {
        switch (p.kind) {
            .first_child => if (elementIndex(node, false) != 1) return false,
            .last_child => if (elementIndexFromEnd(node, false) != 1) return false,
            .only_child => if (elementIndex(node, false) != 1 or elementIndexFromEnd(node, false) != 1) return false,
            .first_of_type => if (elementIndex(node, true) != 1) return false,
            .last_of_type => if (elementIndexFromEnd(node, true) != 1) return false,
            .nth_child => if (!nthMatches(elementIndex(node, false), p.a, p.b)) return false,
            .nth_of_type => if (!nthMatches(elementIndex(node, true), p.a, p.b)) return false,
            .empty => {
                for (node.children.items) |ch| {
                    if (ch.kind == .element) return false;
                    if (ch.kind == .text and ch.data.len > 0) return false;
                }
            },
            .root => {
                const par = node.parent orelse return false;
                if (par.kind != .document) return false;
            },
        }
    }
    return true;
}
fn prevElement(node: *const Node) ?*Node {
    var cur = node.prevSibling();
    while (cur) |c| {
        if (c.kind == .element) return c;
        cur = c.prevSibling();
    }
    return null;
}
fn matchComplexAt(node: *const Node, cx: Complex, idx: usize) bool {
    if (!matchCompound(node, cx.compounds[idx])) return false;
    if (idx == 0) return true;
    return switch (cx.combs[idx - 1]) {
        .child => if (node.parent) |p| matchComplexAt(p, cx, idx - 1) else false,
        .descendant => blk: {
            var cur = node.parent;
            while (cur) |p| {
                if (matchComplexAt(p, cx, idx - 1)) break :blk true;
                cur = p.parent;
            }
            break :blk false;
        },
        .adjacent => if (prevElement(node)) |p| matchComplexAt(p, cx, idx - 1) else false,
        .sibling => blk: {
            var cur = prevElement(node);
            while (cur) |p| {
                if (matchComplexAt(p, cx, idx - 1)) break :blk true;
                cur = prevElement(p);
            }
            break :blk false;
        },
    };
}
pub fn matchesSelector(alloc: std.mem.Allocator, node: *Node, sel: []const u8) !bool {
    const groups = try parseSelector(alloc, sel);
    for (groups) |g| if (matchComplexAt(node, g, g.compounds.len - 1)) return true;
    return false;
}
fn collectMatches(scope: *Node, groups: []Complex, out: *std.ArrayList(*Node), alloc: std.mem.Allocator) void {
    if (scope.kind == .element) {
        for (groups) |g| if (matchComplexAt(scope, g, g.compounds.len - 1)) {
            out.append(alloc, scope) catch {};
            break;
        };
    }
    for (scope.children.items) |c| collectMatches(c, groups, out, alloc);
}
pub fn querySelectorAll(alloc: std.mem.Allocator, scope: *Node, sel: []const u8) ![]*Node {
    const groups = try parseSelector(alloc, sel);
    var out: std.ArrayList(*Node) = .empty;
    defer out.deinit(alloc);
    for (scope.children.items) |c| collectMatches(c, groups, &out, alloc);
    return out.toOwnedSlice(alloc);
}
pub fn querySelector(alloc: std.mem.Allocator, scope: *Node, sel: []const u8) !?*Node {
    const all = try querySelectorAll(alloc, scope, sel);
    return if (all.len > 0) all[0] else null;
}
pub fn collectElements(scope: *Node, tag: []const u8, out: *std.ArrayList(*Node), alloc: std.mem.Allocator) void {
    for (scope.children.items) |c| {
        if (c.kind == .element and (tag.len == 0 or std.ascii.eqlIgnoreCase(c.tag, tag) or std.mem.eql(u8, tag, "*"))) {
            out.append(alloc, c) catch {};
        }
        collectElements(c, tag, out, alloc);
    }
}

test "implied html head body and serializer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try parse(a, "<!doctype html><title>T</title><p>hi</p>");
    const html = try outerHtml(a, doc);
    try std.testing.expectEqualStrings("<!DOCTYPE html><html><head><title>T</title></head><body><p>hi</p></body></html>", html);
}

test "optional closing void entities rawtext" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try parse(a, "<ul><li>one<li>two &amp; &#65;</ul><br><script>if(a<b){}</script><p>x<p>y");
    const html = try outerHtml(a, doc);
    try std.testing.expect(std.mem.indexOf(u8, html, "<li>one</li><li>two &amp; A</li>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<br><script>if(a<b){}</script>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<p>x</p><p>y</p>") != null);
}

test "querySelector combinators and pseudo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try parse(a, "<div id=main class='wrap x'><p class=a>1</p><span>2</span><p class='a b' data-k=v>3</p></div>");
    const all = try querySelectorAll(a, doc, "div.wrap > p.a");
    try std.testing.expectEqual(@as(usize, 2), all.len);
    const nth = try querySelector(a, doc, "p:nth-child(3)");
    try std.testing.expect(nth != null);
    try std.testing.expectEqualStrings("3", try nth.?.textContent(a));
    const byattr = try querySelector(a, doc, "[data-k='v']");
    try std.testing.expect(byattr == nth);
    const adj = try querySelector(a, doc, "span + p");
    try std.testing.expect(adj == nth);
}

test "text first body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try parse(a, "{\"ja4\":\"abc\"}");
    const html = try outerHtml(a, doc);
    try std.testing.expect(std.mem.indexOf(u8, html, "{\"ja4\":\"abc\"}") != null);
    const doc2 = try parse(a, "hello<p>x</p>");
    const html2 = try outerHtml(a, doc2);
    try std.testing.expect(std.mem.indexOf(u8, html2, "hello<p>x</p>") != null);
}

test "fragment innerHTML parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const frag = try parseFragment(a, "<b>bold</b>text<i>x</i>");
    try std.testing.expectEqual(@as(usize, 3), frag.children.items.len);
    try std.testing.expectEqualStrings("boldtextx", try frag.textContent(a));
}

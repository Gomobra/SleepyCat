const std = @import("std");
const dom = @import("../dom/dom.zig");

pub const Color = struct { r: u8, g: u8, b: u8, a: u8 = 255 };

pub const Display = enum { block, inl, inline_block, flex, none };
pub const DimKind = enum { auto, px, pct };
pub const TextAlign = enum { left, right, center };
pub const FlexDir = enum { row, column };
pub const Justify = enum { start, center, end, space_between };
pub const AlignItems = enum { stretch, start, center, end };
pub const Position = enum { static, relative, absolute, fixed };

pub const Style = struct {
    display: Display = .inl,
    width_kind: DimKind = .auto,
    width_val: f64 = 0,
    height_kind: DimKind = .auto,
    height_val: f64 = 0,
    margin: [4]f64 = .{ 0, 0, 0, 0 },
    margin_auto: [4]bool = .{ false, false, false, false },
    padding: [4]f64 = .{ 0, 0, 0, 0 },
    border_w: [4]f64 = .{ 0, 0, 0, 0 },
    border_color: [4]?Color = .{ null, null, null, null },
    background: ?Color = null,
    color: Color = .{ .r = 0, .g = 0, .b = 0 },
    font_size: f64 = 16,
    line_height: f64 = 1.2,
    text_align: TextAlign = .left,
    flex_direction: FlexDir = .row,
    justify: Justify = .start,
    align_items: AlignItems = .stretch,
    gap: f64 = 0,
    flex_grow: f64 = 0,
    position: Position = .static,
    top: ?f64 = null,
    right: ?f64 = null,
    bottom: ?f64 = null,
    left: ?f64 = null,
    visibility_hidden: bool = false,
    opacity: f64 = 1,
    white_space_pre: bool = false,

    pub fn borderColor(self: *const Style, side: usize) Color {
        return self.border_color[side] orelse self.color;
    }
    pub fn horizontalExt(self: *const Style) f64 {
        return self.padding[1] + self.padding[3] + self.border_w[1] + self.border_w[3];
    }
    pub fn verticalExt(self: *const Style) f64 {
        return self.padding[0] + self.padding[2] + self.border_w[0] + self.border_w[2];
    }
};

pub const Decl = struct { name: []const u8, value: []const u8, important: bool = false };
pub const Rule = struct {
    selector: []const u8,
    decls: []const Decl,
    tier: u8,
    order: usize,
};

pub const ua_css =
    "html,body,div,p,h1,h2,h3,h4,h5,h6,ul,ol,li,dl,dt,dd,table,tr,td,th,section,article,aside,header,footer,nav,main,figure,figcaption,blockquote,pre,form,fieldset,address,hr{display:block}" ++
    "head,title,meta,link,style,script,base{display:none}" ++
    "h1{font-size:2em;font-weight:bold}" ++
    "h2{font-size:1.5em;font-weight:bold}" ++
    "h3{font-size:1.17em;font-weight:bold}" ++
    "h4{font-size:1em;font-weight:bold}" ++
    "h5{font-size:0.83em;font-weight:bold}" ++
    "h6{font-size:0.67em;font-weight:bold}" ++
    "b,strong{font-weight:bold}" ++
    "p{margin-top:1em;margin-bottom:1em}" ++
    "ul,ol{margin-top:1em;margin-bottom:1em;padding-left:40px}" ++
    "body{margin:8px}" ++
    "button,input,select,textarea{display:inline-block}" ++
    "img{display:inline-block}";

pub fn parseDecls(alloc: std.mem.Allocator, text: []const u8) ![]const Decl {
    var out: std.ArrayList(Decl) = .empty;
    defer out.deinit(alloc);
    var it = std.mem.splitScalar(u8, text, ';');
    while (it.next()) |part_raw| {
        const part = std.mem.trim(u8, part_raw, " \t\n\r");
        if (part.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, part, ':') orelse continue;
        const name_raw = std.mem.trim(u8, part[0..colon], " ");
        var value = std.mem.trim(u8, part[colon + 1 ..], " ");
        var important = false;
        if (std.ascii.endsWithIgnoreCase(value, "!important")) {
            important = true;
            value = std.mem.trimEnd(u8, value[0 .. value.len - "!important".len], " ");
        }
        const name_buf = try alloc.dupe(u8, name_raw);
        _ = std.ascii.lowerString(name_buf, name_buf);
        try out.append(alloc, .{
            .name = name_buf,
            .value = try alloc.dupe(u8, value),
            .important = important,
        });
    }
    return out.toOwnedSlice(alloc);
}

fn stripComments(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, text, "/*") == null) return text;
    var out: std.Io.Writer.Allocating = .init(alloc);
    var i: usize = 0;
    while (i < text.len) {
        if (i + 1 < text.len and text[i] == '/' and text[i + 1] == '*') {
            const end = std.mem.indexOf(u8, text[i + 2 ..], "*/") orelse break;
            i = i + 2 + end + 2;
            continue;
        }
        try out.writer.writeByte(text[i]);
        i += 1;
    }
    return out.toOwnedSlice();
}
fn findMatchingBrace(text: []const u8, open_pos: usize) ?usize {
    var depth: usize = 0;
    var i = open_pos;
    while (i < text.len) {
        if (text[i] == '{') depth += 1;
        if (text[i] == '}') {
            depth -= 1;
            if (depth == 0) return i;
        }
        i += 1;
    }
    return null;
}
fn mediaMatches(prelude: []const u8, viewport_w: f64, viewport_h: f64) bool {
    var it = std.mem.splitScalar(u8, prelude, ',');
    while (it.next()) |query_raw| {
        const query = std.mem.trim(u8, query_raw, " ");
        var local_ok = true;
        var q = query;
        if (std.ascii.startsWithIgnoreCase(q, "only ")) q = std.mem.trim(u8, q[5..], " ");
        if (std.ascii.startsWithIgnoreCase(q, "not ")) return false;
        if (!std.ascii.startsWithIgnoreCase(q, "(")) {
            const sp = std.mem.indexOfAny(u8, q, " \t(") orelse q.len;
            const mtype = q[0..sp];
            if (!std.ascii.eqlIgnoreCase(mtype, "all") and !std.ascii.eqlIgnoreCase(mtype, "screen")) local_ok = false;
            q = std.mem.trim(u8, q[sp..], " ");
        }
        while (q.len > 0) {
            if (std.ascii.startsWithIgnoreCase(q, "and ")) q = std.mem.trim(u8, q[4..], " ");
            if (q.len == 0 or q[0] != '(') break;
            const close = std.mem.indexOfScalar(u8, q, ')') orelse break;
            const cond = std.mem.trim(u8, q[1..close], " ");
            const colon = std.mem.indexOfScalar(u8, cond, ':') orelse {
                local_ok = false;
                break;
            };
            const fname = std.mem.trim(u8, cond[0..colon], " ");
            const fval = std.mem.trim(u8, cond[colon + 1 ..], " ");
            const num = parseLengthPx(fval) orelse 0;
            if (std.ascii.eqlIgnoreCase(fname, "min-width")) {
                if (viewport_w < num) local_ok = false;
            } else if (std.ascii.eqlIgnoreCase(fname, "max-width")) {
                if (viewport_w > num) local_ok = false;
            } else if (std.ascii.eqlIgnoreCase(fname, "width")) {
                if (viewport_w != num) local_ok = false;
            } else if (std.ascii.eqlIgnoreCase(fname, "min-height")) {
                if (viewport_h < num) local_ok = false;
            } else if (std.ascii.eqlIgnoreCase(fname, "max-height")) {
                if (viewport_h > num) local_ok = false;
            } else if (std.ascii.eqlIgnoreCase(fname, "orientation")) {
                const portrait = viewport_h >= viewport_w;
                if (std.ascii.eqlIgnoreCase(fval, "portrait") and !portrait) local_ok = false;
                if (std.ascii.eqlIgnoreCase(fval, "landscape") and portrait) local_ok = false;
            }
            q = std.mem.trim(u8, q[close + 1 ..], " ");
        }
        if (local_ok) return true;
    }
    return false;
}
fn parseLengthPx(s: []const u8) ?f64 {
    const t = std.mem.trim(u8, s, " ");
    var end = t.len;
    if (std.ascii.endsWithIgnoreCase(t, "px")) end -= 2;
    return std.fmt.parseFloat(f64, std.mem.trim(u8, t[0..end], " ")) catch null;
}
pub fn parseStylesheet(alloc: std.mem.Allocator, text_in: []const u8, tier: u8, viewport_w: f64, viewport_h: f64, order_start: usize) !struct { rules: []const Rule, next_order: usize } {
    const text = try stripComments(alloc, text_in);
    var rules: std.ArrayList(Rule) = .empty;
    defer rules.deinit(alloc);
    var order = order_start;
    var pos: usize = 0;
    while (pos < text.len) {
        while (pos < text.len and std.ascii.isWhitespace(text[pos])) pos += 1;
        if (pos >= text.len) break;
        if (text[pos] == '@') {
            var prelude_end = pos;
            while (prelude_end < text.len and text[prelude_end] != '{' and text[prelude_end] != ';') prelude_end += 1;
            if (prelude_end >= text.len) break;
            const prelude = std.mem.trim(u8, text[pos..prelude_end], " ");
            if (text[prelude_end] == ';') {
                pos = prelude_end + 1;
                continue;
            }
            const close = findMatchingBrace(text, prelude_end) orelse break;
            if (std.ascii.startsWithIgnoreCase(prelude, "@media")) {
                const query = std.mem.trim(u8, prelude[6..], " ");
                if (mediaMatches(query, viewport_w, viewport_h)) {
                    const inner = text[prelude_end + 1 .. close];
                    const sub = try parseStylesheet(alloc, inner, tier, viewport_w, viewport_h, order);
                    for (sub.rules) |r| try rules.append(alloc, r);
                    order = sub.next_order;
                }
            }
            pos = close + 1;
            continue;
        }
        const open = std.mem.indexOfScalarPos(u8, text, pos, '{') orelse break;
        const selector = std.mem.trim(u8, text[pos..open], " \t\n\r");
        const close = findMatchingBrace(text, open) orelse break;
        const decl_text = text[open + 1 .. close];
        if (selector.len > 0) {
            // split selector list on commas not inside brackets/parens
            var sel_it = std.mem.splitScalar(u8, selector, ',');
            while (sel_it.next()) |sel_raw| {
                const sel = std.mem.trim(u8, sel_raw, " ");
                if (sel.len == 0) continue;
                try rules.append(alloc, .{
                    .selector = sel,
                    .decls = try parseDecls(alloc, decl_text),
                    .tier = tier,
                    .order = order,
                });
                order += 1;
            }
        }
        pos = close + 1;
    }
    return .{ .rules = try rules.toOwnedSlice(alloc), .next_order = order };
}

pub fn specificity(selector: []const u8) [3]usize {
    var spec = [3]usize{ 0, 0, 0 };
    var i: usize = 0;
    var in_bracket = false;
    var in_paren = false;
    while (i < selector.len) {
        const c = selector[i];
        if (c == '[') {
            in_bracket = true;
            spec[1] += 1;
            i += 1;
            continue;
        }
        if (c == ']') {
            in_bracket = false;
            i += 1;
            continue;
        }
        if (in_bracket) {
            i += 1;
            continue;
        }
        if (c == '(') {
            in_paren = true;
            i += 1;
            continue;
        }
        if (c == ')') {
            in_paren = false;
            i += 1;
            continue;
        }
        if (in_paren) {
            i += 1;
            continue;
        }
        if (c == '#') {
            spec[0] += 1;
        } else if (c == '.') {
            spec[1] += 1;
        } else if (c == ':') {
            if (i + 1 < selector.len and selector[i + 1] == ':') {
                spec[2] += 1;
                i += 1;
            } else spec[1] += 1;
        } else if (std.ascii.isAlphabetic(c) or c == '_') {
            if (i == 0 or std.mem.indexOfScalar(u8, " \t>+~*", selector[i - 1]) != null) spec[2] += 1;
        }
        i += 1;
    }
    return spec;
}
fn specCmp(a: [3]usize, b: [3]usize) std.math.Order {
    if (a[0] != b[0]) return std.math.order(a[0], b[0]);
    if (a[1] != b[1]) return std.math.order(a[1], b[1]);
    return std.math.order(a[2], b[2]);
}

pub fn parseColor(s_in: []const u8) ?Color {
    const s = std.mem.trim(u8, s_in, " ");
    if (s.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(s, "transparent")) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    const named = std.StaticStringMap(Color).initComptime(.{
        .{ "black", Color{ .r = 0, .g = 0, .b = 0 } },
        .{ "white", Color{ .r = 255, .g = 255, .b = 255 } },
        .{ "red", Color{ .r = 255, .g = 0, .b = 0 } },
        .{ "green", Color{ .r = 0, .g = 128, .b = 0 } },
        .{ "blue", Color{ .r = 0, .g = 0, .b = 255 } },
        .{ "yellow", Color{ .r = 255, .g = 255, .b = 0 } },
        .{ "gray", Color{ .r = 128, .g = 128, .b = 128 } },
        .{ "grey", Color{ .r = 128, .g = 128, .b = 128 } },
        .{ "silver", Color{ .r = 192, .g = 192, .b = 192 } },
        .{ "maroon", Color{ .r = 128, .g = 0, .b = 0 } },
        .{ "purple", Color{ .r = 128, .g = 0, .b = 128 } },
        .{ "fuchsia", Color{ .r = 255, .g = 0, .b = 255 } },
        .{ "lime", Color{ .r = 0, .b = 0, .g = 255 } },
        .{ "olive", Color{ .r = 128, .g = 128, .b = 0 } },
        .{ "navy", Color{ .r = 0, .g = 0, .b = 128 } },
        .{ "teal", Color{ .r = 0, .g = 128, .b = 128 } },
        .{ "aqua", Color{ .r = 0, .g = 255, .b = 255 } },
        .{ "orange", Color{ .r = 255, .g = 165, .b = 0 } },
        .{ "pink", Color{ .r = 255, .g = 192, .b = 203 } },
        .{ "brown", Color{ .r = 165, .g = 42, .b = 42 } },
    });
    var low_buf: [32]u8 = undefined;
    if (s.len <= low_buf.len) {
        const low = std.ascii.lowerString(low_buf[0..s.len], s);
        if (named.get(low)) |c| return c;
    }
    if (s[0] == '#') {
        const hex = s[1..];
        if (hex.len == 3) {
            const r = std.fmt.parseInt(u8, hex[0..1], 16) catch return null;
            const g = std.fmt.parseInt(u8, hex[1..2], 16) catch return null;
            const b = std.fmt.parseInt(u8, hex[2..3], 16) catch return null;
            return .{ .r = r * 17, .g = g * 17, .b = b * 17 };
        }
        if (hex.len == 6 or hex.len == 8) {
            const r = std.fmt.parseInt(u8, hex[0..2], 16) catch return null;
            const g = std.fmt.parseInt(u8, hex[2..4], 16) catch return null;
            const b = std.fmt.parseInt(u8, hex[4..6], 16) catch return null;
            const a: u8 = if (hex.len == 8) std.fmt.parseInt(u8, hex[6..8], 16) catch 255 else 255;
            return .{ .r = r, .g = g, .b = b, .a = a };
        }
        return null;
    }
    if (std.ascii.startsWithIgnoreCase(s, "rgb(") or std.ascii.startsWithIgnoreCase(s, "rgba(")) {
        const open = std.mem.indexOfScalar(u8, s, '(') orelse return null;
        const close = std.mem.indexOfScalar(u8, s, ')') orelse return null;
        const inner = s[open + 1 .. close];
        var parts: [4][]const u8 = @splat("");
        var np: usize = 0;
        var it = std.mem.splitScalar(u8, inner, ',');
        while (it.next()) |part| {
            if (np < 4) {
                parts[np] = std.mem.trim(u8, part, " ");
                np += 1;
            }
        }
        if (np < 3) return null;
        var rgb: [3]u8 = undefined;
        for (0..3) |i| {
            const part = parts[i];
            if (std.mem.endsWith(u8, part, "%")) {
                const fv = std.fmt.parseFloat(f64, part[0 .. part.len - 1]) catch return null;
                rgb[i] = @intFromFloat(std.math.clamp(fv * 255.0 / 100.0, 0, 255));
            } else {
                const fv = std.fmt.parseFloat(f64, part) catch return null;
                rgb[i] = @intFromFloat(std.math.clamp(fv, 0, 255));
            }
        }
        var alpha: u8 = 255;
        if (np > 3) {
            const av = std.fmt.parseFloat(f64, parts[3]) catch 1;
            alpha = @intFromFloat(std.math.clamp(av * 255.0, 0, 255));
        }
        return .{ .r = rgb[0], .g = rgb[1], .b = rgb[2], .a = alpha };
    }
    return null;
}

fn splitValues(alloc: std.mem.Allocator, s: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(alloc);
    var depth: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '(') depth += 1;
        if (c == ')') depth -= 1;
        if (c == ' ' and depth == 0) {
            if (i > start) try out.append(alloc, s[start..i]);
            start = i + 1;
        }
        i += 1;
    }
    if (start < s.len) try out.append(alloc, s[start..]);
    return out.toOwnedSlice(alloc);
}

pub fn resolveLength(value: []const u8, font_size: f64, pct_base: ?f64) ?f64 {
    const t = std.mem.trim(u8, value, " ");
    if (t.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(t, "auto")) return null;
    if (std.ascii.endsWithIgnoreCase(t, "px")) {
        return std.fmt.parseFloat(f64, std.mem.trim(u8, t[0 .. t.len - 2], " ")) catch null;
    }
    if (std.ascii.endsWithIgnoreCase(t, "rem")) {
        const v = std.fmt.parseFloat(f64, std.mem.trim(u8, t[0 .. t.len - 3], " ")) catch return null;
        return v * 16.0;
    }
    if (std.ascii.endsWithIgnoreCase(t, "em")) {
        const v = std.fmt.parseFloat(f64, std.mem.trim(u8, t[0 .. t.len - 2], " ")) catch return null;
        return v * font_size;
    }
    if (std.ascii.endsWithIgnoreCase(t, "%")) {
        const base = pct_base orelse return null;
        const v = std.fmt.parseFloat(f64, std.mem.trim(u8, t[0 .. t.len - 1], " ")) catch return null;
        return v * base / 100.0;
    }
    if (std.ascii.eqlIgnoreCase(t, "thin")) return 1;
    if (std.ascii.eqlIgnoreCase(t, "medium")) return 3;
    if (std.ascii.eqlIgnoreCase(t, "thick")) return 5;
    return std.fmt.parseFloat(f64, t) catch null;
}
fn resolveFontSize(value: []const u8, parent_size: f64) ?f64 {
    const t = std.mem.trim(u8, value, " ");
    const keywords = std.StaticStringMap(f64).initComptime(.{
        .{ "xx-small", 9 }, .{ "x-small", 10 }, .{ "small", 13 }, .{ "medium", 16 },
        .{ "large", 18 },    .{ "x-large", 24 }, .{ "xx-large", 32 },
    });
    var low_buf: [32]u8 = undefined;
    if (t.len <= low_buf.len) {
        const low = std.ascii.lowerString(low_buf[0..t.len], t);
        if (keywords.get(low)) |v| return v;
    }
    if (std.ascii.eqlIgnoreCase(t, "larger")) return parent_size * 1.2;
    if (std.ascii.eqlIgnoreCase(t, "smaller")) return parent_size / 1.2;
    return resolveLength(value, parent_size, parent_size);
}
fn expand4(values: []const []const u8) [4][]const u8 {
    if (values.len == 0) return .{ "", "", "", "" };
    if (values.len == 1) return .{ values[0], values[0], values[0], values[0] };
    if (values.len == 2) return .{ values[0], values[1], values[0], values[1] };
    if (values.len == 3) return .{ values[0], values[1], values[2], values[1] };
    return .{ values[0], values[1], values[2], values[3] };
}
fn sideIndex(name: []const u8, base: []const u8) ?usize {
    if (!std.mem.startsWith(u8, name, base)) return null;
    const rest = name[base.len..];
    if (std.mem.eql(u8, rest, "top")) return 0;
    if (std.mem.eql(u8, rest, "right")) return 1;
    if (std.mem.eql(u8, rest, "bottom")) return 2;
    if (std.mem.eql(u8, rest, "left")) return 3;
    return null;
}

fn applyDecl(alloc: std.mem.Allocator, style: *Style, name: []const u8, value_raw: []const u8, parent_font_size: f64) void {
    const value = std.mem.trim(u8, value_raw, " ");
    const fs = style.font_size;
    if (std.mem.eql(u8, name, "display")) {
        if (std.ascii.eqlIgnoreCase(value, "block")) style.display = .block else if (std.ascii.eqlIgnoreCase(value, "inline")) style.display = .inl else if (std.ascii.eqlIgnoreCase(value, "inline-block")) style.display = .inline_block else if (std.ascii.eqlIgnoreCase(value, "flex") or std.ascii.eqlIgnoreCase(value, "inline-flex")) style.display = .flex else if (std.ascii.eqlIgnoreCase(value, "none")) style.display = .none;
        return;
    }
    if (std.mem.eql(u8, name, "width")) {
        if (std.ascii.eqlIgnoreCase(value, "auto")) {
            style.width_kind = .auto;
        } else if (std.mem.endsWith(u8, value, "%")) {
            style.width_kind = .pct;
            style.width_val = std.fmt.parseFloat(f64, std.mem.trim(u8, value[0 .. value.len - 1], " ")) catch 0;
        } else if (resolveLength(value, fs, null)) |v| {
            style.width_kind = .px;
            style.width_val = v;
        }
        return;
    }
    if (std.mem.eql(u8, name, "height")) {
        if (std.ascii.eqlIgnoreCase(value, "auto")) {
            style.height_kind = .auto;
        } else if (std.mem.endsWith(u8, value, "%")) {
            style.height_kind = .pct;
            style.height_val = std.fmt.parseFloat(f64, std.mem.trim(u8, value[0 .. value.len - 1], " ")) catch 0;
        } else if (resolveLength(value, fs, null)) |v| {
            style.height_kind = .px;
            style.height_val = v;
        }
        return;
    }
    if (std.mem.eql(u8, name, "margin") or std.mem.eql(u8, name, "padding")) {
        const is_margin = std.mem.eql(u8, name, "margin");
        const parts = splitValues(alloc, value) catch return;
        defer alloc.free(parts);
        const ex = expand4(parts);
        for (0..4) |i| {
            if (std.ascii.eqlIgnoreCase(ex[i], "auto")) {
                if (is_margin) style.margin_auto[i] = true;
                continue;
            }
            if (resolveLength(ex[i], fs, null)) |v| {
                if (is_margin) {
                    style.margin[i] = v;
                    style.margin_auto[i] = false;
                } else style.padding[i] = v;
            }
        }
        return;
    }
    if (sideIndex(name, "margin-")) |si| {
        if (std.ascii.eqlIgnoreCase(value, "auto")) {
            style.margin_auto[si] = true;
        } else if (resolveLength(value, fs, null)) |v| {
            style.margin[si] = v;
            style.margin_auto[si] = false;
        }
        return;
    }
    if (sideIndex(name, "padding-")) |si| {
        if (resolveLength(value, fs, null)) |v| style.padding[si] = v;
        return;
    }
    if (std.mem.eql(u8, name, "border-width")) {
        const parts = splitValues(alloc, value) catch return;
        defer alloc.free(parts);
        const ex = expand4(parts);
        for (0..4) |i| {
            if (resolveLength(ex[i], fs, null)) |v| style.border_w[i] = v;
        }
        return;
    }
    if (sideIndex(name, "border-")) |si| {
        const rest = name["border-".len..];
        if (std.mem.eql(u8, rest, "top-width") or std.mem.eql(u8, rest, "right-width") or std.mem.eql(u8, rest, "bottom-width") or std.mem.eql(u8, rest, "left-width")) {
            if (resolveLength(value, fs, null)) |v| style.border_w[si] = v;
        } else if (std.mem.endsWith(u8, rest, "-color")) {
            if (parseColor(value)) |c| style.border_color[si] = c;
        } else if (std.mem.eql(u8, rest, "top") or std.mem.eql(u8, rest, "right") or std.mem.eql(u8, rest, "bottom") or std.mem.eql(u8, rest, "left")) {
            applyBorderShorthand(alloc, style, value, si);
        }
        return;
    }
    if (std.mem.eql(u8, name, "border")) {
        applyBorderShorthand(alloc, style, value, null);
        return;
    }
    if (std.mem.eql(u8, name, "border-color")) {
        const parts = splitValues(alloc, value) catch return;
        defer alloc.free(parts);
        const ex = expand4(parts);
        for (0..4) |i| {
            if (parseColor(ex[i])) |c| style.border_color[i] = c;
        }
        return;
    }
    if (std.mem.eql(u8, name, "background-color")) {
        if (parseColor(value)) |c| style.background = c;
        return;
    }
    if (std.mem.eql(u8, name, "background")) {
        const parts = splitValues(alloc, value) catch return;
        defer alloc.free(parts);
        for (parts) |p| {
            if (parseColor(p)) |c| {
                style.background = c;
                break;
            }
        }
        return;
    }
    if (std.mem.eql(u8, name, "color")) {
        if (parseColor(value)) |c| style.color = c;
        return;
    }
    if (std.mem.eql(u8, name, "font-size")) {
        if (resolveFontSize(value, parent_font_size)) |v| style.font_size = @max(0, v);
        return;
    }
    if (std.mem.eql(u8, name, "line-height")) {
        if (std.ascii.eqlIgnoreCase(value, "normal")) {
            style.line_height = 1.2;
        } else if (std.fmt.parseFloat(f64, value) catch null) |v| {
            style.line_height = v;
        } else if (resolveLength(value, fs, null)) |v| {
            style.line_height = v / @max(1, fs);
        }
        return;
    }
    if (std.mem.eql(u8, name, "text-align")) {
        if (std.ascii.eqlIgnoreCase(value, "center")) style.text_align = .center else if (std.ascii.eqlIgnoreCase(value, "right") or std.ascii.eqlIgnoreCase(value, "end")) style.text_align = .right else style.text_align = .left;
        return;
    }
    if (std.mem.eql(u8, name, "flex-direction")) {
        if (std.ascii.eqlIgnoreCase(value, "column")) style.flex_direction = .column else if (std.ascii.eqlIgnoreCase(value, "row")) style.flex_direction = .row;
        return;
    }
    if (std.mem.eql(u8, name, "justify-content")) {
        if (std.ascii.eqlIgnoreCase(value, "center")) style.justify = .center else if (std.ascii.eqlIgnoreCase(value, "flex-end") or std.ascii.eqlIgnoreCase(value, "end")) style.justify = .end else if (std.ascii.eqlIgnoreCase(value, "space-between")) style.justify = .space_between else style.justify = .start;
        return;
    }
    if (std.mem.eql(u8, name, "align-items")) {
        if (std.ascii.eqlIgnoreCase(value, "center")) style.align_items = .center else if (std.ascii.eqlIgnoreCase(value, "flex-start") or std.ascii.eqlIgnoreCase(value, "start")) style.align_items = .start else if (std.ascii.eqlIgnoreCase(value, "flex-end") or std.ascii.eqlIgnoreCase(value, "end")) style.align_items = .end else style.align_items = .stretch;
        return;
    }
    if (std.mem.eql(u8, name, "gap") or std.mem.eql(u8, name, "row-gap") or std.mem.eql(u8, name, "column-gap")) {
        if (resolveLength(value, fs, null)) |v| style.gap = v;
        return;
    }
    if (std.mem.eql(u8, name, "flex-grow")) {
        style.flex_grow = std.fmt.parseFloat(f64, value) catch 0;
        return;
    }
    if (std.mem.eql(u8, name, "flex")) {
        if (std.ascii.eqlIgnoreCase(value, "none")) {
            style.flex_grow = 0;
        } else {
            const parts = splitValues(alloc, value) catch return;
            defer alloc.free(parts);
            if (parts.len > 0) style.flex_grow = std.fmt.parseFloat(f64, parts[0]) catch 0;
        }
        return;
    }
    if (std.mem.eql(u8, name, "position")) {
        if (std.ascii.eqlIgnoreCase(value, "relative")) style.position = .relative else if (std.ascii.eqlIgnoreCase(value, "absolute")) style.position = .absolute else if (std.ascii.eqlIgnoreCase(value, "fixed")) style.position = .fixed else style.position = .static;
        return;
    }
    if (std.mem.eql(u8, name, "top")) {
        style.top = resolveLength(value, fs, null);
        return;
    }
    if (std.mem.eql(u8, name, "right")) {
        style.right = resolveLength(value, fs, null);
        return;
    }
    if (std.mem.eql(u8, name, "bottom")) {
        style.bottom = resolveLength(value, fs, null);
        return;
    }
    if (std.mem.eql(u8, name, "left")) {
        style.left = resolveLength(value, fs, null);
        return;
    }
    if (std.mem.eql(u8, name, "visibility")) {
        style.visibility_hidden = std.ascii.eqlIgnoreCase(value, "hidden") or std.ascii.eqlIgnoreCase(value, "collapse");
        return;
    }
    if (std.mem.eql(u8, name, "opacity")) {
        const v = std.fmt.parseFloat(f64, value) catch return;
        style.opacity = std.math.clamp(v, 0, 1);
        return;
    }
    if (std.mem.eql(u8, name, "white-space")) {
        style.white_space_pre = std.ascii.eqlIgnoreCase(value, "pre") or std.ascii.eqlIgnoreCase(value, "pre-wrap") or std.ascii.eqlIgnoreCase(value, "pre-line") or std.ascii.eqlIgnoreCase(value, "break-spaces");
        return;
    }
}
fn applyBorderShorthand(alloc: std.mem.Allocator, style: *Style, value: []const u8, only_side: ?usize) void {
    const parts = splitValues(alloc, value) catch return;
    defer alloc.free(parts);
    var width: ?f64 = null;
    var color: ?Color = null;
    var style_none = false;
    for (parts) |p| {
        if (std.ascii.eqlIgnoreCase(p, "none") or std.ascii.eqlIgnoreCase(p, "hidden")) style_none = true;
        if (resolveLength(p, style.font_size, null)) |v| width = v;
        if (parseColor(p)) |c| color = c;
    }
    const sides = [_]usize{ 0, 1, 2, 3 };
    for (sides) |si| {
        if (only_side) |os| {
            if (si != os) continue;
        }
        if (style_none) {
            style.border_w[si] = 0;
            continue;
        }
        if (width) |wd| style.border_w[si] = wd;
        if (color) |c| style.border_color[si] = c;
    }
}

pub const ComputedStyles = struct {
    alloc: std.mem.Allocator,
    map: std.AutoHashMap(*dom.Node, Style),

    pub fn get(self: *ComputedStyles, node: *dom.Node, fallback: Style) Style {
        return self.map.get(node) orelse fallback;
    }
};

fn defaultDisplayForTag(tag: []const u8) Display {
    const blocks = std.StaticStringMap(void).initComptime(.{
        .{ "html", {} }, .{ "body", {} }, .{ "div", {} }, .{ "p", {} }, .{ "h1", {} }, .{ "h2", {} }, .{ "h3", {} },
        .{ "h4", {} }, .{ "h5", {} }, .{ "h6", {} }, .{ "ul", {} }, .{ "ol", {} }, .{ "li", {} }, .{ "dl", {} },
        .{ "dt", {} }, .{ "dd", {} }, .{ "table", {} }, .{ "section", {} }, .{ "article", {} }, .{ "aside", {} },
        .{ "header", {} }, .{ "footer", {} }, .{ "nav", {} }, .{ "main", {} }, .{ "figure", {} }, .{ "figcaption", {} },
        .{ "blockquote", {} }, .{ "pre", {} }, .{ "form", {} }, .{ "fieldset", {} }, .{ "address", {} }, .{ "hr", {} },
    });
    if (blocks.has(tag)) return .block;
    const nones = std.StaticStringMap(void).initComptime(.{
        .{ "head", {} }, .{ "title", {} }, .{ "meta", {} }, .{ "link", {} }, .{ "style", {} }, .{ "script", {} }, .{ "base", {} },
    });
    if (nones.has(tag)) return .none;
    return .inl;
}

fn inheritedStyle(parent: ?Style, tag: []const u8) Style {
    var s: Style = .{};
    s.display = defaultDisplayForTag(tag);
    if (parent) |p| {
        s.color = p.color;
        s.font_size = p.font_size;
        s.line_height = p.line_height;
        s.text_align = p.text_align;
        s.visibility_hidden = p.visibility_hidden;
        s.white_space_pre = p.white_space_pre;
    }
    if (std.mem.eql(u8, tag, "pre")) s.white_space_pre = true;
    return s;
}

pub fn computeStyles(alloc: std.mem.Allocator, doc: *dom.Node, ua_rules: []const Rule, author_rules: []const Rule) !ComputedStyles {
    var cs: ComputedStyles = .{ .alloc = alloc, .map = std.AutoHashMap(*dom.Node, Style).init(alloc) };
    try computeNode(alloc, &cs, doc, null, ua_rules, author_rules);
    return cs;
}
fn computeNode(alloc: std.mem.Allocator, cs: *ComputedStyles, node: *dom.Node, parent: ?Style, ua_rules: []const Rule, author_rules: []const Rule) !void {
    var style: Style = .{};
    const parent_fs: f64 = if (parent) |p| p.font_size else 16;
    if (node.kind == .element) {
        style = inheritedStyle(parent, node.tag);
        // tier 0: UA normal
        for (ua_rules) |rule| {
            if (dom.matchesSelector(alloc, node, rule.selector) catch false) {
                for (rule.decls) |d| applyDecl(alloc, &style, d.name, d.value, parent_fs);
            }
        }
        // tier 1: author normal (specificity/order resolved by pre-sorting application)
        try applyAuthorRules(alloc, node, &style, author_rules, false, parent_fs);
        // tier 2: inline normal
        if (node.getAttr("style")) |inline_text| {
            const decls = try parseDecls(alloc, inline_text);
            for (decls) |d| {
                if (!d.important) applyDecl(alloc, &style, d.name, d.value, parent_fs);
            }
        }
        // tier 3: author important
        try applyAuthorRules(alloc, node, &style, author_rules, true, parent_fs);
        // tier 4: inline important
        if (node.getAttr("style")) |inline_text| {
            const decls = try parseDecls(alloc, inline_text);
            for (decls) |d| {
                if (d.important) applyDecl(alloc, &style, d.name, d.value, parent_fs);
            }
        }
        try cs.map.put(node, style);
    }
    for (node.children.items) |child| {
        try computeNode(alloc, cs, child, if (node.kind == .element) style else parent, ua_rules, author_rules);
    }
}
const MatchedRule = struct { rule: Rule, spec: [3]usize };
fn applyAuthorRules(alloc: std.mem.Allocator, node: *dom.Node, style: *Style, rules: []const Rule, important_only: bool, parent_fs: f64) !void {
    var matched: std.ArrayList(MatchedRule) = .empty;
    defer matched.deinit(alloc);
    for (rules) |rule| {
        var any_imp = false;
        var any_norm = false;
        for (rule.decls) |d| {
            if (d.important) any_imp = true else any_norm = true;
        }
        if (important_only and !any_imp) continue;
        if (!important_only and !any_norm) continue;
        if (dom.matchesSelector(alloc, node, rule.selector) catch false) {
            try matched.append(alloc, .{ .rule = rule, .spec = specificity(rule.selector) });
        }
    }
    std.mem.sort(MatchedRule, matched.items, {}, struct {
        fn lt(_: void, a: MatchedRule, b: MatchedRule) bool {
            const ord = specCmp(a.spec, b.spec);
            if (ord != .eq) return ord == .lt;
            return a.rule.order < b.rule.order;
        }
    }.lt);
    for (matched.items) |m| {
        for (m.rule.decls) |d| {
            if (d.important == important_only) applyDecl(alloc, style, d.name, d.value, parent_fs);
        }
    }
}

test "css parse specificity color" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try parseStylesheet(a, "div.x { color: #ff0000; margin: 1px 2px } @media (max-width: 500px) { p { display: none } }", 1, 800, 600, 0);
    try std.testing.expectEqual(@as(usize, 1), parsed.rules.len);
    try std.testing.expectEqual(@as(usize, 0), parsed.rules[0].order);
    const spec = specificity("div#app .x > p");
    try std.testing.expectEqual([3]usize{ 1, 1, 2 }, spec);
    const c = parseColor("#0f0").?;
    try std.testing.expectEqual(@as(u8, 0), c.r);
    try std.testing.expectEqual(@as(u8, 255), c.g);
    const s = parseColor("rgb(10, 20, 30)").?;
    try std.testing.expectEqual(@as(u8, 10), s.r);
    try std.testing.expectEqual(@as(u8, 30), s.b);
}

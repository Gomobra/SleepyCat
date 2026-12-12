const std = @import("std");
const dom = @import("../dom/dom.zig");
const css = @import("css.zig");
const fontmod = @import("font.zig");
const imgmod = @import("image.zig");

pub const Box = struct {
    node: ?*dom.Node = null,
    style: css.Style = .{},
    x: f64 = 0,
    y: f64 = 0,
    w: f64 = 0,
    h: f64 = 0,
    cw: f64 = 0,
    ch: f64 = 0,
    ml: f64 = 0,
    mr: f64 = 0,
    mt: f64 = 0,
    mb: f64 = 0,
    eff_mt: f64 = 0,
    eff_mb: f64 = 0,
    is_fixed: bool = false,
    children: std.ArrayList(*Box) = .empty,
    pending: std.ArrayList(*Box) = .empty,
    lines: std.ArrayList(Line) = .empty,
    image: ?imgmod.Image = null,
};
pub const Atom = struct {
    x: f64 = 0,
    y: f64 = 0,
    w: f64 = 0,
    h: f64 = 0,
    text: []const u8 = "",
    owner: ?*dom.Node = null,
    owner_bg: ?css.Color = null,
    color: css.Color = .{ .r = 0, .g = 0, .b = 0 },
    font_size: f64 = 16,
    opacity: f64 = 1,
    is_space: bool = false,
    is_break: bool = false,
    box: ?*Box = null,
};
pub const Line = struct {
    y: f64 = 0,
    height: f64 = 0,
    atoms: []Atom = &.{},
};

const Ctx = struct {
    alloc: std.mem.Allocator,
    styles: *css.ComputedStyles,
    font: ?*fontmod.Font,
    images: *std.AutoHashMap(*dom.Node, imgmod.Image),
    vw: f64,
    vh: f64,
    glyph_cache: std.AutoHashMap(u64, fontmod.GlyphBitmap),

    fn styleOf(self: *Ctx, node: *dom.Node) css.Style {
        return self.styles.map.get(node) orelse .{};
    }
    fn measure(self: *Ctx, s: []const u8, px: f64) f64 {
        if (self.font) |f| {
            var total: f64 = 0;
            var view = std.unicode.Utf8View.init(s) catch {
                return @as(f64, @floatFromInt(s.len)) * px * 0.5;
            };
            var it = view.iterator();
            while (it.nextCodepoint()) |cp| total += fontmod.measureAdvance(f, cp, px);
            return total;
        }
        var n: usize = 0;
        var view = std.unicode.Utf8View.init(s) catch {
            return @as(f64, @floatFromInt(s.len)) * px * 0.5;
        };
        var it = view.iterator();
        while (it.nextCodepoint()) |_| n += 1;
        return @as(f64, @floatFromInt(n)) * px * 0.5;
    }
    fn spaceW(self: *Ctx, px: f64) f64 {
        return self.measure(" ", px);
    }
    fn ascent(self: *Ctx, px: f64) f64 {
        if (self.font) |f| return fontmod.ascentPx(f, px);
        return px * 0.8;
    }
    fn descent(self: *Ctx, px: f64) f64 {
        if (self.font) |f| return fontmod.descentPx(f, px);
        return px * 0.2;
    }
};

fn isReplacedTag(tag: []const u8) bool {
    return std.mem.eql(u8, tag, "img") or std.mem.eql(u8, tag, "input") or std.mem.eql(u8, tag, "select") or std.mem.eql(u8, tag, "textarea") or std.mem.eql(u8, tag, "canvas");
}
fn isBlockLevel(st: css.Style) bool {
    return st.display == .block or st.display == .flex;
}
fn numAttr(node: *dom.Node, name: []const u8) ?f64 {
    const raw = node.getAttr(name) orelse return null;
    return std.fmt.parseFloat(f64, std.mem.trim(u8, raw, " ")) catch null;
}
fn marginFixed(st: css.Style, i: usize) f64 {
    return if (st.margin_auto[i]) 0 else st.margin[i];
}

fn shiftSubtree(box: *Box, dx: f64, dy: f64) void {
    box.x += dx;
    box.y += dy;
    for (box.children.items) |c| shiftSubtree(c, dx, dy);
}
fn placeBox(parent: *Box, child: *Box, x: f64, y: f64) void {
    shiftSubtree(child, x - child.x, y - child.y);
    if (child.style.position == .relative) {
        const dx = (child.style.left orelse 0) - (child.style.right orelse 0);
        const dy = (child.style.top orelse 0) - (child.style.bottom orelse 0);
        shiftSubtree(child, dx, dy);
    }
    _ = parent;
}

fn intrinsicLeafSize(ctx: *Ctx, node: *dom.Node, st: css.Style) struct { w: f64, h: f64 } {
    const tag = node.tag;
    if (std.mem.eql(u8, tag, "img")) {
        if (ctx.images.get(node)) |im| return .{ .w = @floatFromInt(im.w), .h = @floatFromInt(im.h) };
        return .{ .w = numAttr(node, "width") orelse 0, .h = numAttr(node, "height") orelse 0 };
    }
    if (std.mem.eql(u8, tag, "canvas")) {
        return .{ .w = numAttr(node, "width") orelse 300, .h = numAttr(node, "height") orelse 150 };
    }
    if (std.mem.eql(u8, tag, "input")) {
        const t = node.getAttr("type") orelse "text";
        if (std.ascii.eqlIgnoreCase(t, "checkbox") or std.ascii.eqlIgnoreCase(t, "radio")) return .{ .w = 13, .h = 13 };
        if (std.ascii.eqlIgnoreCase(t, "range")) return .{ .w = 129, .h = 21 };
        const size = numAttr(node, "size") orelse 20;
        return .{ .w = @max(60, size * st.font_size * 0.6), .h = st.font_size * 1.2 };
    }
    if (std.mem.eql(u8, tag, "select")) {
        var txt: []const u8 = "";
        for (node.children.items) |c| {
            if (c.kind == .element and std.mem.eql(u8, c.tag, "option")) {
                txt = c.textContent(ctx.alloc) catch "";
                break;
            }
        }
        return .{ .w = ctx.measure(txt, st.font_size) + 28, .h = st.font_size * 1.2 };
    }
    if (std.mem.eql(u8, tag, "textarea")) {
        const cols = numAttr(node, "cols") orelse 20;
        const rows = numAttr(node, "rows") orelse 2;
        return .{ .w = cols * st.font_size * 0.6, .h = rows * st.font_size * st.line_height };
    }
    if (std.mem.eql(u8, tag, "button")) {
        const txt = node.textContent(ctx.alloc) catch "";
        return .{ .w = ctx.measure(txt, st.font_size), .h = st.font_size * st.line_height };
    }
    return .{ .w = 0, .h = 0 };
}

fn prefContentWidth(ctx: *Ctx, node: *dom.Node) f64 {
    const st = ctx.styleOf(node);
    if (st.width_kind == .px) return st.width_val;
    if (isReplacedTag(node.tag)) return intrinsicLeafSize(ctx, node, st).w;
    if (std.mem.eql(u8, node.tag, "button")) return intrinsicLeafSize(ctx, node, st).w;
    if (st.display == .flex and st.flex_direction == .row) {
        var sum: f64 = 0;
        var n: usize = 0;
        for (node.children.items) |c| {
            if (c.kind == .text) {
                const txt = collapsedText(ctx.alloc, c.data) catch continue;
                sum += ctx.measure(txt, st.font_size);
                n += 1;
                continue;
            }
            if (c.kind != .element) continue;
            const cst = ctx.styleOf(c);
            if (cst.display == .none or cst.position == .absolute or cst.position == .fixed) continue;
            sum += prefContentWidth(ctx, c) + cst.horizontalExt() + marginFixed(cst, 1) + marginFixed(cst, 3);
            n += 1;
        }
        if (n > 1) sum += st.gap * @as(f64, @floatFromInt(n - 1));
        return sum;
    }
    // block container: max(block children pref, inline runs pref)
    var best: f64 = 0;
    var run: f64 = 0;
    for (node.children.items) |c| {
        if (c.kind == .text) {
            run += ctx.measure(collapsedText(ctx.alloc, c.data) catch "", st.font_size);
            continue;
        }
        if (c.kind != .element) continue;
        const cst = ctx.styleOf(c);
        if (cst.display == .none or cst.position == .absolute or cst.position == .fixed) continue;
        if (isBlockLevel(cst)) {
            best = @max(best, run);
            run = 0;
            best = @max(best, prefContentWidth(ctx, c) + cst.horizontalExt() + marginFixed(cst, 1) + marginFixed(cst, 3));
        } else {
            run += inlinePref(ctx, c);
        }
    }
    return @max(best, run);
}
fn inlinePref(ctx: *Ctx, node: *dom.Node) f64 {
    const st = ctx.styleOf(node);
    if (st.width_kind == .px) return st.width_val + st.horizontalExt();
    if (isReplacedTag(node.tag) or std.mem.eql(u8, node.tag, "button")) {
        return intrinsicLeafSize(ctx, node, st).w + st.horizontalExt() + marginFixed(st, 1) + marginFixed(st, 3);
    }
    var sum: f64 = 0;
    for (node.children.items) |c| {
        if (c.kind == .text) {
            sum += ctx.measure(collapsedText(ctx.alloc, c.data) catch "", st.font_size);
        } else if (c.kind == .element) {
            const cst = ctx.styleOf(c);
            if (cst.display == .none or cst.position == .absolute or cst.position == .fixed) continue;
            sum += inlinePref(ctx, c);
        }
    }
    return sum;
}
fn collapsedText(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var last_space = true;
    for (s) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 0x0C) {
            if (!last_space) {
                try out.append(alloc, ' ');
                last_space = true;
            }
        } else {
            try out.append(alloc, ch);
            last_space = false;
        }
    }
    if (out.items.len > 0 and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
    return out.toOwnedSlice(alloc);
}

const LayoutOpts = struct {
    avail_w: f64,
    shrink: bool = false,
    forced_cw: ?f64 = null,
    forced_ch: ?f64 = null,
    parent_def_h: ?f64 = null,
};

fn layoutBox(ctx: *Ctx, node: *dom.Node, opts: LayoutOpts) anyerror!*Box {
    const st = ctx.styleOf(node);
    const box = try ctx.alloc.create(Box);
    box.* = .{
        .node = node,
        .style = st,
        .ml = marginFixed(st, 3),
        .mr = marginFixed(st, 1),
        .mt = marginFixed(st, 0),
        .mb = marginFixed(st, 2),
        .eff_mt = marginFixed(st, 0),
        .eff_mb = marginFixed(st, 2),
    };
    if (isReplacedTag(node.tag)) {
        try layoutLeaf(ctx, box, node, opts);
        return box;
    }
    const def_h: ?f64 = blk: {
        if (opts.forced_ch) |v| break :blk v;
        if (st.height_kind == .px) break :blk st.height_val;
        if (st.height_kind == .pct) if (opts.parent_def_h) |ph| break :blk ph * st.height_val / 100.0;
        break :blk null;
    };
    var cw: f64 = 0;
    if (opts.forced_cw) |v| {
        cw = v;
    } else if (st.width_kind == .px) {
        cw = st.width_val;
    } else if (st.width_kind == .pct) {
        cw = opts.avail_w * st.width_val / 100.0;
    } else if (opts.shrink) {
        cw = prefContentWidth(ctx, node);
    } else {
        cw = opts.avail_w - box.ml - box.mr - st.horizontalExt();
    }
    cw = @max(0, cw);
    box.cw = cw;
    var ch: f64 = 0;
    if (st.display == .flex) {
        ch = try layoutFlex(ctx, box, def_h);
    } else {
        ch = try layoutBlockFlow(ctx, box, def_h);
    }
    if (def_h) |dh| ch = dh;
    box.ch = @max(0, ch);
    box.w = box.cw + st.horizontalExt();
    box.h = box.ch + st.verticalExt();
    if (st.position != .static) try positionPending(ctx, box);
    return box;
}

fn layoutLeaf(ctx: *Ctx, box: *Box, node: *dom.Node, opts: LayoutOpts) !void {
    const st = box.style;
    const intr = intrinsicLeafSize(ctx, node, st);
    var cw = intr.w;
    var ch = intr.h;
    if (opts.forced_cw) |v| cw = v else if (st.width_kind == .px) cw = st.width_val else if (st.width_kind == .pct) cw = opts.avail_w * st.width_val / 100.0 else if (!opts.shrink) cw = @max(cw, opts.avail_w - box.ml - box.mr - st.horizontalExt());
    if (st.height_kind == .px) {
        ch = st.height_val;
    } else if (st.height_kind == .pct) {
        if (opts.parent_def_h) |ph| ch = ph * st.height_val / 100.0;
    }
    if (opts.forced_ch) |v| ch = v;
    if (ctx.images.get(node)) |im| {
        box.image = im;
        const specified_w = opts.forced_cw != null or st.width_kind != .auto;
        const specified_h = opts.forced_ch != null or st.height_kind != .auto;
        if (specified_w and !specified_h and im.w > 0) ch = cw * @as(f64, @floatFromInt(im.h)) / @as(f64, @floatFromInt(im.w));
        if (specified_h and !specified_w and im.h > 0) cw = ch * @as(f64, @floatFromInt(im.w)) / @as(f64, @floatFromInt(im.h));
    }
    box.cw = @max(0, cw);
    box.ch = @max(0, ch);
    box.w = box.cw + st.horizontalExt();
    box.h = box.ch + st.verticalExt();
}

fn layoutBlockFlow(ctx: *Ctx, box: *Box, def_h: ?f64) anyerror!f64 {
    const node = box.node.?;
    const st = box.style;
    const content_x = st.border_w[3] + st.padding[3];
    var cursor: f64 = 0;
    var prev_mb: f64 = 0;
    var first = true;
    var eff_mt = box.eff_mt;
    var eff_mb = box.eff_mb;
    var inline_run: std.ArrayList(*dom.Node) = .empty;
    defer inline_run.deinit(ctx.alloc);
    const is_root = node.kind == .element and std.mem.eql(u8, node.tag, "html");
    const collapse_top = !is_root and st.border_w[0] == 0 and st.padding[0] == 0;
    const collapse_bottom = !is_root and st.border_w[2] == 0 and st.padding[2] == 0 and def_h == null;
    var idx: usize = 0;
    while (idx <= node.children.items.len) : (idx += 1) {
        var do_flush = idx == node.children.items.len;
        var block_child: ?*dom.Node = null;
        if (idx < node.children.items.len) {
            const child = node.children.items[idx];
            if (child.kind == .text) {
                try inline_run.append(ctx.alloc, child);
            } else if (child.kind == .element) {
                const cst = ctx.styleOf(child);
                if (cst.display == .none) {
                    // skip, run continues
                } else if (cst.position == .absolute or cst.position == .fixed) {
                    try inline_run.append(ctx.alloc, child); // handled in flush as pending
                } else if (isBlockLevel(cst)) {
                    do_flush = true;
                    block_child = child;
                } else {
                    try inline_run.append(ctx.alloc, child);
                }
            }
        }
        if (do_flush and inline_run.items.len > 0) {
            const run_nodes = inline_run.items;
            inline_run = .empty;
            const gap: f64 = if (first) 0 else @max(prev_mb, 0);
            const run_top = cursor + gap;
            const run_h = try buildInlineLines(ctx, box, run_nodes, box.cw, st, run_top);
            first = false;
            cursor = run_top + run_h;
            prev_mb = 0;
        }
        if (block_child) |child| {
            const cst = ctx.styleOf(child);
            const child_box = try layoutBox(ctx, child, .{ .avail_w = box.cw, .parent_def_h = def_h });
            try box.children.append(ctx.alloc, child_box);
            try box.pending.appendSlice(ctx.alloc, child_box.pending.items);
            child_box.pending.clearRetainingCapacity();
            // horizontal: auto margins absorb leftover when width specified
            const fixed_ml = marginFixed(cst, 3);
            const fixed_mr = marginFixed(cst, 1);
            if (cst.width_kind != .auto) {
                const leftover = box.cw - child_box.w - fixed_ml - fixed_mr;
                if (cst.margin_auto[3] and cst.margin_auto[1]) {
                    child_box.ml = @max(0, leftover / 2);
                    child_box.mr = @max(0, leftover - child_box.ml);
                } else if (cst.margin_auto[3]) {
                    child_box.ml = @max(0, leftover);
                } else if (cst.margin_auto[1]) {
                    child_box.mr = @max(0, leftover);
                }
            }
            const cx = content_x + child_box.ml;
            var cy: f64 = 0;
            if (first and collapse_top) {
                eff_mt = @max(eff_mt, child_box.eff_mt);
                cy = cursor;
            } else {
                const gap = if (first) child_box.eff_mt else @max(prev_mb, child_box.eff_mt);
                cy = cursor + gap;
            }
            first = false;
            placeBox(box, child_box, cx, st.border_w[0] + st.padding[0] + cy);
            cursor = cy + child_box.h;
            prev_mb = child_box.eff_mb;
        }
    }
    var total = cursor;
    if (!collapse_bottom) {
        total += prev_mb;
    } else {
        eff_mb = @max(eff_mb, prev_mb);
    }
    box.eff_mt = eff_mt;
    box.eff_mb = eff_mb;
    return total;
}

fn classifyInlineAtomText(ctx: *Ctx, owner_style: css.Style, owner: ?*dom.Node, text: []const u8, atoms: *std.ArrayList(Atom)) !void {
    if (owner_style.white_space_pre) {
        var start: usize = 0;
        for (text, 0..) |ch, i| {
            if (ch == '\n') {
                const seg = text[start..i];
                if (seg.len > 0) try atoms.append(ctx.alloc, .{
                    .text = seg,
                    .w = ctx.measure(seg, owner_style.font_size),
                    .h = owner_style.font_size * owner_style.line_height,
                    .owner = owner,
                    .owner_bg = owner_style.background,
                    .color = owner_style.color,
                    .font_size = owner_style.font_size,
                    .opacity = owner_style.opacity,
                });
                try atoms.append(ctx.alloc, .{ .is_break = true });
                start = i + 1;
            }
        }
        const seg = text[start..];
        if (seg.len > 0) try atoms.append(ctx.alloc, .{
            .text = seg,
            .w = ctx.measure(seg, owner_style.font_size),
            .h = owner_style.font_size * owner_style.line_height,
            .owner = owner,
            .owner_bg = owner_style.background,
            .color = owner_style.color,
            .font_size = owner_style.font_size,
            .opacity = owner_style.opacity,
        });
        return;
    }
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == ' ' or text[i] == '\t' or text[i] == '\n' or text[i] == '\r' or text[i] == 0x0C) {
            try atoms.append(ctx.alloc, .{
                .text = " ",
                .is_space = true,
                .w = ctx.spaceW(owner_style.font_size),
                .h = owner_style.font_size * owner_style.line_height,
                .owner = owner,
                .owner_bg = owner_style.background,
                .color = owner_style.color,
                .font_size = owner_style.font_size,
                .opacity = owner_style.opacity,
            });
            while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\n' or text[i] == '\r' or text[i] == 0x0C)) i += 1;
            continue;
        }
        const start = i;
        while (i < text.len and !(text[i] == ' ' or text[i] == '\t' or text[i] == '\n' or text[i] == '\r' or text[i] == 0x0C)) i += 1;
        const word = text[start..i];
        try atoms.append(ctx.alloc, .{
            .text = word,
            .w = ctx.measure(word, owner_style.font_size),
            .h = owner_style.font_size * owner_style.line_height,
            .owner = owner,
            .owner_bg = owner_style.background,
            .color = owner_style.color,
            .font_size = owner_style.font_size,
            .opacity = owner_style.opacity,
        });
    }
}

fn collectInline(ctx: *Ctx, box: *Box, node: *dom.Node, owner_style: css.Style, owner: ?*dom.Node, avail_w: f64, atoms: *std.ArrayList(Atom)) anyerror!void {
    if (node.kind == .text) {
        try classifyInlineAtomText(ctx, owner_style, owner, node.data, atoms);
        return;
    }
    if (node.kind != .element) return;
    const st = ctx.styleOf(node);
    if (st.display == .none) return;
    if (st.position == .absolute or st.position == .fixed) {
        const ab = try layoutBox(ctx, node, .{ .avail_w = avail_w, .shrink = true });
        ab.is_fixed = st.position == .fixed;
        try box.pending.append(ctx.alloc, ab);
        return;
    }
    if (std.mem.eql(u8, node.tag, "br")) {
        try atoms.append(ctx.alloc, .{ .is_break = true, .h = st.font_size * st.line_height });
        return;
    }
    const is_atom_box = isReplacedTag(node.tag) or st.display == .inline_block or st.display == .flex or std.mem.eql(u8, node.tag, "button");
    if (is_atom_box) {
        if (std.mem.eql(u8, node.tag, "img") and ctx.images.get(node) == null) {
            if (node.getAttr("alt")) |alt| {
                if (alt.len > 0) {
                    try classifyInlineAtomText(ctx, st, node, alt, atoms);
                    return;
                }
            }
        }
        const shrink = st.width_kind == .auto;
        const ib = try layoutBox(ctx, node, .{ .avail_w = avail_w, .shrink = shrink });
        try box.children.append(ctx.alloc, ib);
        try box.pending.appendSlice(ctx.alloc, ib.pending.items);
        ib.pending.clearRetainingCapacity();
        try atoms.append(ctx.alloc, .{
            .w = ib.w + ib.ml + ib.mr,
            .h = ib.h + ib.mt + ib.mb,
            .box = ib,
            .font_size = st.font_size,
        });
        return;
    }
    for (node.children.items) |c| try collectInline(ctx, box, c, st, node, avail_w, atoms);
}

fn buildInlineLines(ctx: *Ctx, box: *Box, run_nodes: []const *dom.Node, content_w: f64, container_style: css.Style, run_top: f64) anyerror!f64 {
    var atoms: std.ArrayList(Atom) = .empty;
    defer atoms.deinit(ctx.alloc);
    for (run_nodes) |n| try collectInline(ctx, box, n, container_style, box.node, content_w, &atoms);
    // break into lines
    var y: f64 = 0;
    var cur: std.ArrayList(Atom) = .empty;
    defer cur.deinit(ctx.alloc);
    var cur_w: f64 = 0;
    var total_h: f64 = 0;
    const finishLine = struct {
        fn f(c: *Ctx, b: *Box, line_atoms: []Atom, line_w: f64, top: f64, cw: f64, align_mode: css.TextAlign) !f64 {
            // trim trailing spaces
            var end = line_atoms.len;
            while (end > 0 and line_atoms[end - 1].is_space) end -= 1;
            if (end == 0) {
                const lh = line_atoms.len > 0 and line_atoms[0].h > 0;
                _ = lh;
                return 0;
            }
            var lh: f64 = 0;
            for (line_atoms[0..end]) |a| {
                lh = @max(lh, a.h);
            }
            if (lh == 0) lh = 16;
            const trimmed_w = blk: {
                var s: f64 = 0;
                for (line_atoms[0..end]) |a| s += a.w;
                break :blk s;
            };
            const leftover = @max(0, cw - trimmed_w);
            const shift: f64 = switch (align_mode) {
                .center => leftover / 2,
                .right => leftover,
                .left => 0,
            };
            var x: f64 = shift;
            var owned = try c.alloc.alloc(Atom, end);
            for (line_atoms[0..end], 0..) |a, i| {
                var aa = a;
                aa.x = x;
                x += a.w;
                if (a.box) |bx| {
                    aa.y = top;
                    // position box relative to container border box: content origin computed by caller offset passed via b
                    const cox = b.style.border_w[3] + b.style.padding[3];
                    const coy = b.style.border_w[0] + b.style.padding[0];
                    placeBox(b, bx, cox + a.x + bx.ml, coy + top + (lh - bx.h - bx.mt - bx.mb) / 2 + bx.mt);
                } else {
                    const asc = c.ascent(a.font_size);
                    const desc = c.descent(a.font_size);
                    const text_h = asc + desc;
                    aa.y = top + (lh - text_h) / 2 + asc;
                }
                owned[i] = aa;
            }
            _ = line_w;
            try b.lines.append(c.alloc, .{ .y = top, .height = lh, .atoms = owned });
            return lh;
        }
    };
    var i: usize = 0;
    while (i < atoms.items.len) : (i += 1) {
        const a = atoms.items[i];
        if (a.is_break) {
            if (cur.items.len == 0) try cur.append(ctx.alloc, .{ .h = container_style.font_size * container_style.line_height });
            const h = try finishLine.f(ctx, box, cur.items, cur_w, run_top + y, content_w, container_style.text_align);
            y += @max(h, container_style.font_size * container_style.line_height);
            total_h = y;
            cur.clearRetainingCapacity();
            cur_w = 0;
            continue;
        }
        if (!a.is_space and cur.items.len > 0 and cur_w + a.w > content_w) {
            const h = try finishLine.f(ctx, box, cur.items, cur_w, run_top + y, content_w, container_style.text_align);
            y += h;
            total_h = y;
            cur.clearRetainingCapacity();
            cur_w = 0;
        }
        try cur.append(ctx.alloc, a);
        cur_w += a.w;
    }
    if (cur.items.len > 0) {
        const h = try finishLine.f(ctx, box, cur.items, cur_w, run_top + y, content_w, container_style.text_align);
        y += h;
        total_h = y;
    }
    return total_h;
}

fn layoutFlex(ctx: *Ctx, box: *Box, def_h: ?f64) anyerror!f64 {
    const node = box.node.?;
    const st = box.style;
    const content_x = st.border_w[3] + st.padding[3];
    const content_y = st.border_w[0] + st.padding[0];
    const cw = box.cw;
    var items: std.ArrayList(*Box) = .empty;
    defer items.deinit(ctx.alloc);
    for (node.children.items) |child| {
        if (child.kind == .text) {
            const txt = try collapsedText(ctx.alloc, child.data);
            if (txt.len == 0) continue;
            const tb = try ctx.alloc.create(Box);
            tb.* = .{ .node = child, .style = st };
            var atoms: std.ArrayList(Atom) = .empty;
            defer atoms.deinit(ctx.alloc);
            try classifyInlineAtomText(ctx, st, child, child.data, &atoms);
            var tx: f64 = 0;
            for (atoms.items) |*a| {
                a.x = tx;
                tx += a.w;
                a.y = ctx.ascent(a.font_size);
            }
            const wdt = ctx.measure(txt, st.font_size);
            tb.cw = wdt;
            tb.w = wdt;
            tb.h = st.font_size * st.line_height;
            tb.ch = tb.h;
            try tb.lines.append(ctx.alloc, .{ .y = 0, .height = tb.h, .atoms = try atoms.toOwnedSlice(ctx.alloc) });
            try items.append(ctx.alloc, tb);
            continue;
        }
        if (child.kind != .element) continue;
        const cst = ctx.styleOf(child);
        if (cst.display == .none) continue;
        if (cst.position == .absolute or cst.position == .fixed) {
            const ab = try layoutBox(ctx, child, .{ .avail_w = cw, .shrink = true });
            ab.is_fixed = cst.position == .fixed;
            try box.pending.append(ctx.alloc, ab);
            continue;
        }
        var base_cw: f64 = prefContentWidth(ctx, child);
        if (cst.width_kind == .px) base_cw = cst.width_val;
        if (cst.width_kind == .pct) base_cw = cw * cst.width_val / 100.0;
        const shrink = st.flex_direction == .row;
        const ib = try layoutBox(ctx, child, .{ .avail_w = cw, .shrink = shrink, .forced_cw = if (st.flex_direction == .row) base_cw else null, .parent_def_h = def_h });
        try items.append(ctx.alloc, ib);
        try box.pending.appendSlice(ctx.alloc, ib.pending.items);
        ib.pending.clearRetainingCapacity();
    }
    const n = items.items.len;
    if (st.flex_direction == .row) {
        var total: f64 = 0;
        for (items.items) |it| total += it.w + it.ml + it.mr;
        if (n > 1) total += st.gap * @as(f64, @floatFromInt(n - 1));
        var free = cw - total;
        // grow
        var grow_sum: f64 = 0;
        for (items.items) |it| grow_sum += it.style.flex_grow;
        if (free > 0 and grow_sum > 0) {
            for (items.items) |*it| {
                if (it.*.style.flex_grow <= 0) continue;
                const extra = free * it.*.style.flex_grow / grow_sum;
                const grown = try layoutBox(ctx, it.*.node.?, .{ .avail_w = cw, .forced_cw = it.*.cw + extra, .parent_def_h = def_h });
                try box.pending.appendSlice(ctx.alloc, grown.pending.items);
                grown.pending.clearRetainingCapacity();
                it.* = grown;
            }
            free = 0;
        }
        var cross: f64 = 0;
        for (items.items) |it| cross = @max(cross, it.h + it.mt + it.mb);
        const ch = def_h orelse cross;
        var start_x = content_x;
        var extra_gap: f64 = 0;
        switch (st.justify) {
            .center => start_x += @max(0, free) / 2,
            .end => start_x += @max(0, free),
            .space_between => {
                if (n > 1) extra_gap = @max(0, free) / @as(f64, @floatFromInt(n - 1));
            },
            .start => {},
        }
        var x = start_x;
        for (items.items) |it| {
            try box.children.append(ctx.alloc, it);
            if (st.align_items == .stretch and it.style.height_kind == .auto) {
                it.h = @max(0, ch - it.mt - it.mb);
                it.ch = @max(0, it.h - it.style.verticalExt());
            }
            var y = content_y + it.mt;
            switch (st.align_items) {
                .center => y = content_y + (ch - it.h - it.mt - it.mb) / 2 + it.mt,
                .end => y = content_y + ch - it.mb - it.h,
                else => {},
            }
            placeBox(box, it, x + it.ml, y);
            x += it.ml + it.w + it.mr + st.gap + extra_gap;
        }
        return ch;
    }
    // column
    var total_main: f64 = 0;
    for (items.items) |it| total_main += it.h + it.mt + it.mb;
    if (n > 1) total_main += st.gap * @as(f64, @floatFromInt(n - 1));
    const ch = def_h orelse total_main;
    var free_v = ch - total_main;
    var grow_sum: f64 = 0;
    for (items.items) |it| grow_sum += it.style.flex_grow;
    if (free_v > 0 and grow_sum > 0 and def_h != null) {
        for (items.items) |*it| {
            if (it.*.style.flex_grow <= 0) continue;
            it.*.h += free_v * it.*.style.flex_grow / grow_sum;
            it.*.ch = @max(0, it.*.h - it.*.style.verticalExt());
        }
        free_v = 0;
    }
    var start_y = content_y;
    var extra_gap: f64 = 0;
    switch (st.justify) {
        .center => start_y += @max(0, free_v) / 2,
        .end => start_y += @max(0, free_v),
        .space_between => {
            if (n > 1) extra_gap = @max(0, free_v) / @as(f64, @floatFromInt(n - 1));
        },
        .start => {},
    }
    var y = start_y;
    for (items.items) |it| {
        try box.children.append(ctx.alloc, it);
        var x = content_x + it.ml;
        switch (st.align_items) {
            .center => x = content_x + (cw - it.w - it.ml - it.mr) / 2 + it.ml,
            .end => x = content_x + cw - it.mr - it.w,
            else => {},
        }
        placeBox(box, it, x, y + it.mt);
        y += it.mt + it.h + it.mb + st.gap + extra_gap;
    }
    return ch;
}

fn positionPending(ctx: *Ctx, owner: *Box) anyerror!void {
    const st = owner.style;
    const cb_x = st.border_w[3];
    const cb_y = st.border_w[0];
    const cb_w = owner.w - st.border_w[3] - st.border_w[1];
    const cb_h = owner.h - st.border_w[0] - st.border_w[2];
    var retained: std.ArrayList(*Box) = .empty;
    defer retained.deinit(ctx.alloc);
    const pending_copy = owner.pending.items;
    owner.pending = .empty;
    for (pending_copy) |ab| {
        if (ab.is_fixed) {
            try retained.append(ctx.alloc, ab);
            continue;
        }
        const ast = ab.style;
        var ax: f64 = cb_x + ab.ml;
        var ay: f64 = cb_y + ab.mt;
        if (ast.left) |l| {
            ax = cb_x + l + ab.ml;
        } else if (ast.right) |r| {
            ax = cb_x + cb_w - r - ab.mr - ab.w;
        }
        if (ast.top) |t| {
            ay = cb_y + t + ab.mt;
        } else if (ast.bottom) |b| {
            ay = cb_y + cb_h - b - ab.mb - ab.h;
        }
        placeBox(owner, ab, ax, ay);
        try owner.children.append(ctx.alloc, ab);
        if (ab.pending.items.len > 0) try positionPending(ctx, ab);
    }
    try owner.pending.appendSlice(ctx.alloc, retained.items);
}
fn positionFixedAtRoot(ctx: *Ctx, root: *Box, pending: []const *Box) anyerror!void {
    for (pending) |ab| {
        if (!ab.is_fixed) continue;
        const ast = ab.style;
        var ax: f64 = ab.ml;
        var ay: f64 = ab.mt;
        if (ast.left) |l| {
            ax = l + ab.ml;
        } else if (ast.right) |r| {
            ax = ctx.vw - r - ab.mr - ab.w;
        }
        if (ast.top) |t| {
            ay = t + ab.mt;
        } else if (ast.bottom) |b| {
            ay = ctx.vh - b - ab.mb - ab.h;
        }
        placeBox(root, ab, ax, ay);
        try root.children.append(ctx.alloc, ab);
        if (ab.pending.items.len > 0) try positionPending(ctx, ab);
    }
}

pub fn findBox(box: *Box, node: *dom.Node) ?*Box {
    if (box.node == node) return box;
    for (box.children.items) |c| {
        if (findBox(c, node)) |r| return r;
    }
    return null;
}
pub fn findHtml(doc: *dom.Node) ?*dom.Node {
    if (doc.kind == .element) return doc;
    for (doc.children.items) |c| {
        if (findHtml(c)) |r| return r;
    }
    return null;
}

pub const Clip = struct { x: f64, y: f64, w: f64, h: f64 };
pub const RenderResult = struct {
    png: []u8,
    root: *Box,
};

fn layoutRoot(ctx: *Ctx, alloc: std.mem.Allocator, doc: *dom.Node, vw: usize) anyerror!*Box {
    const html = findHtml(doc) orelse doc;
    const root = try layoutBox(ctx, html, .{ .avail_w = @floatFromInt(vw) });
    try positionPending(ctx, root);
    var pend_fixed: std.ArrayList(*Box) = .empty;
    defer pend_fixed.deinit(alloc);
    collectFixed(alloc, root, &pend_fixed);
    clearFixed(root);
    placeBox(root, root, 0, 0);
    try positionFixedAtRoot(ctx, root, pend_fixed.items);
    return root;
}
pub fn layoutDocument(alloc: std.mem.Allocator, doc: *dom.Node, styles: *css.ComputedStyles, vw: usize, vh: usize, font: ?*fontmod.Font, images: *std.AutoHashMap(*dom.Node, imgmod.Image)) !*Box {
    var ctx = Ctx{
        .alloc = alloc,
        .styles = styles,
        .font = font,
        .images = images,
        .vw = @floatFromInt(vw),
        .vh = @floatFromInt(vh),
        .glyph_cache = std.AutoHashMap(u64, fontmod.GlyphBitmap).init(alloc),
    };
    return layoutRoot(&ctx, alloc, doc, vw);
}
pub const FramebufferResult = struct { rgba: []u8, w: usize, h: usize, root: *Box };
pub fn renderToFramebuffer(alloc: std.mem.Allocator, doc: *dom.Node, styles: *css.ComputedStyles, vw: usize, vh: usize, font: ?*fontmod.Font, images: *std.AutoHashMap(*dom.Node, imgmod.Image)) !FramebufferResult {
    var ctx = Ctx{
        .alloc = alloc,
        .styles = styles,
        .font = font,
        .images = images,
        .vw = @floatFromInt(vw),
        .vh = @floatFromInt(vh),
        .glyph_cache = std.AutoHashMap(u64, fontmod.GlyphBitmap).init(alloc),
    };
    const html = findHtml(doc) orelse doc;
    const root = try layoutRoot(&ctx, alloc, doc, vw);
    var fb = Framebuffer{ .w = vw, .h = vh, .rgba = try alloc.alloc(u8, vw * vh * 4) };
    var canvas_bg: ?css.Color = null;
    {
        const hs = ctx.styleOf(html);
        if (hs.background) |c| {
            canvas_bg = c;
        } else if (findTag(doc, "body")) |body| {
            const bs = ctx.styleOf(body);
            if (bs.background) |c| canvas_bg = c;
        }
    }
    const bgc = canvas_bg orelse css.Color{ .r = 255, .g = 255, .b = 255 };
    fillAll(&fb, bgc, 1);
    var painter = Painter{ .ctx = &ctx };
    try painter.paintBox(&fb, root);
    return .{ .rgba = fb.rgba, .w = vw, .h = vh, .root = root };
}
pub fn renderDocument(alloc: std.mem.Allocator, doc: *dom.Node, styles: *css.ComputedStyles, vw: usize, vh: usize, font: ?*fontmod.Font, images: *std.AutoHashMap(*dom.Node, imgmod.Image), clip: ?Clip) !RenderResult {
    const fbres = try renderToFramebuffer(alloc, doc, styles, vw, vh, font, images);
    const root = fbres.root;
    var fb = Framebuffer{ .w = vw, .h = vh, .rgba = fbres.rgba };
    var out_w = vw;
    var out_h = vh;
    var out_rgba = fb.rgba;
    if (clip) |cl| {
        const cx: usize = @intFromFloat(@max(0, @min(cl.x, @as(f64, @floatFromInt(vw)))));
        const cy: usize = @intFromFloat(@max(0, @min(cl.y, @as(f64, @floatFromInt(vh)))));
        const cw2: usize = @intFromFloat(@max(1, @min(cl.w, @as(f64, @floatFromInt(vw)) - @as(f64, @floatFromInt(cx)))));
        const ch2: usize = @intFromFloat(@max(1, @min(cl.h, @as(f64, @floatFromInt(vh)) - @as(f64, @floatFromInt(cy)))));
        var cropped = try alloc.alloc(u8, cw2 * ch2 * 4);
        for (0..ch2) |row| {
            const src_off = ((cy + row) * vw + cx) * 4;
            @memcpy(cropped[row * cw2 * 4 .. (row + 1) * cw2 * 4], fb.rgba[src_off .. src_off + cw2 * 4]);
        }
        out_rgba = cropped;
        out_w = cw2;
        out_h = ch2;
    }
    const png = try encodePng(alloc, out_w, out_h, out_rgba);
    return .{ .png = png, .root = root };
}
fn collectFixed(alloc: std.mem.Allocator, box: *Box, out: *std.ArrayList(*Box)) void {
    for (box.pending.items) |p| {
        if (p.is_fixed) out.append(alloc, p) catch {};
    }
    for (box.children.items) |c| collectFixed(alloc, c, out);
}
fn clearFixed(box: *Box) void {
    var i: usize = 0;
    while (i < box.pending.items.len) {
        if (box.pending.items[i].is_fixed) {
            _ = box.pending.orderedRemove(i);
        } else i += 1;
    }
    for (box.children.items) |c| clearFixed(c);
}
fn findTag(node: *dom.Node, tag: []const u8) ?*dom.Node {
    if (node.kind == .element and std.mem.eql(u8, node.tag, tag)) return node;
    for (node.children.items) |c| {
        if (findTag(c, tag)) |r| return r;
    }
    return null;
}

const Framebuffer = struct { w: usize, h: usize, rgba: []u8 };
fn fillAll(fb: *Framebuffer, c: css.Color, opacity: f64) void {
    const a: f64 = @as(f64, @floatFromInt(c.a)) / 255.0 * opacity;
    var i: usize = 0;
    while (i < fb.rgba.len) : (i += 4) {
        fb.rgba[i] = blendChan(fb.rgba[i], c.r, a);
        fb.rgba[i + 1] = blendChan(fb.rgba[i + 1], c.g, a);
        fb.rgba[i + 2] = blendChan(fb.rgba[i + 2], c.b, a);
        fb.rgba[i + 3] = 255;
    }
}
fn blendChan(dst: u8, src: u8, a: f64) u8 {
    const d: f64 = @floatFromInt(dst);
    const s: f64 = @floatFromInt(src);
    return @intFromFloat(@max(0, @min(255, s * a + d * (1 - a))));
}
fn fillRect(fb: *Framebuffer, x: f64, y: f64, w: f64, h: f64, c: css.Color, opacity: f64) void {
    if (w <= 0 or h <= 0) return;
    const a: f64 = @as(f64, @floatFromInt(c.a)) / 255.0 * opacity;
    if (a <= 0) return;
    const x0: i64 = @intFromFloat(@max(-100000, @floor(x)));
    const y0: i64 = @intFromFloat(@max(-100000, @floor(y)));
    const x1: i64 = @intFromFloat(@ceil(x + w));
    const y1: i64 = @intFromFloat(@ceil(y + h));
    var py = y0;
    while (py < y1) : (py += 1) {
        if (py < 0 or py >= @as(i64, @intCast(fb.h))) continue;
        var px = x0;
        while (px < x1) : (px += 1) {
            if (px < 0 or px >= @as(i64, @intCast(fb.w))) continue;
            const idx = (@as(usize, @intCast(py)) * fb.w + @as(usize, @intCast(px))) * 4;
            fb.rgba[idx] = blendChan(fb.rgba[idx], c.r, a);
            fb.rgba[idx + 1] = blendChan(fb.rgba[idx + 1], c.g, a);
            fb.rgba[idx + 2] = blendChan(fb.rgba[idx + 2], c.b, a);
            fb.rgba[idx + 3] = 255;
        }
    }
}

const Painter = struct {
    ctx: *Ctx,
    fn paintBox(self: *Painter, fb: *Framebuffer, box: *Box) !void {
        const st = box.style;
        const hidden = st.visibility_hidden;
        const op = st.opacity;
        if (!hidden) {
            if (st.background) |c| fillRect(fb, box.x, box.y, box.w, box.h, c, op);
            // borders
            if (st.border_w[0] > 0) fillRect(fb, box.x, box.y, box.w, st.border_w[0], st.borderColor(0), op);
            if (st.border_w[2] > 0) fillRect(fb, box.x, box.y + box.h - st.border_w[2], box.w, st.border_w[2], st.borderColor(2), op);
            if (st.border_w[3] > 0) fillRect(fb, box.x, box.y, st.border_w[3], box.h, st.borderColor(3), op);
            if (st.border_w[1] > 0) fillRect(fb, box.x + box.w - st.border_w[1], box.y, st.border_w[1], box.h, st.borderColor(1), op);
            if (box.image) |im| {
                const ix = box.x + st.border_w[3] + st.padding[3];
                const iy = box.y + st.border_w[0] + st.padding[0];
                drawImage(fb, im, ix, iy, box.cw, box.ch, op);
            }
            try self.paintLines(fb, box);
        }
        for (box.children.items) |c| try self.paintBox(fb, c);
    }
    fn paintLines(self: *Painter, fb: *Framebuffer, box: *Box) !void {
        const st = box.style;
        const ox = box.x + st.border_w[3] + st.padding[3];
        const oy = box.y + st.border_w[0] + st.padding[0];
        for (box.lines.items) |line| {
            // inline bg groups
            var i: usize = 0;
            while (i < line.atoms.len) {
                const a0 = line.atoms[i];
                if (a0.box != null or a0.is_space or a0.owner_bg == null) {
                    i += 1;
                    continue;
                }
                var j = i;
                var x1 = a0.x + a0.w;
                while (j + 1 < line.atoms.len and line.atoms[j + 1].owner == a0.owner and line.atoms[j + 1].box == null) : (j += 1) {
                    x1 = line.atoms[j + 1].x + line.atoms[j + 1].w;
                }
                fillRect(fb, ox + a0.x, oy + line.y, x1 - a0.x, line.height, a0.owner_bg.?, a0.opacity);
                i = j + 1;
            }
            for (line.atoms) |a| {
                if (a.box != null) continue;
                try self.drawText(fb, ox + a.x, oy + a.y, a);
            }
        }
    }
    fn drawText(self: *Painter, fb: *Framebuffer, x: f64, baseline: f64, atom: Atom) !void {
        const f = self.ctx.font orelse return;
        const px_key: u64 = @intFromFloat(@max(0, atom.font_size));
        var view = std.unicode.Utf8View.init(atom.text) catch return;
        var it = view.iterator();
        var cx = x;
        while (it.nextCodepoint()) |cp| {
            const gid = fontmod.glyphId(f, cp);
            const key = (@as(u64, gid) << 16) | px_key;
            const bmp = if (self.ctx.glyph_cache.get(key)) |b| b else blk: {
                const b = try fontmod.rasterize(f, gid, atom.font_size);
                try self.ctx.glyph_cache.put(key, b);
                break :blk b;
            };
            const base_y = baseline - @as(f64, @floatFromInt(bmp.top - @as(i32, @intCast(bmp.h))));
            var row: usize = 0;
            while (row < bmp.h) : (row += 1) {
                const sy_f = base_y + @as(f64, @floatFromInt(row));
                const sy: i64 = @intFromFloat(@floor(sy_f));
                if (sy < 0 or sy >= @as(i64, @intCast(fb.h))) continue;
                var col: usize = 0;
                while (col < bmp.w) : (col += 1) {
                    const av = bmp.alpha[row * bmp.w + col];
                    if (av == 0) continue;
                    const sx_f = cx + @as(f64, @floatFromInt(bmp.left)) + @as(f64, @floatFromInt(col));
                    const sx: i64 = @intFromFloat(@floor(sx_f));
                    if (sx < 0 or sx >= @as(i64, @intCast(fb.w))) continue;
                    const idx = (@as(usize, @intCast(sy)) * fb.w + @as(usize, @intCast(sx))) * 4;
                    const al: f64 = @as(f64, @floatFromInt(av)) / 255.0 * atom.opacity;
                    fb.rgba[idx] = blendChan(fb.rgba[idx], atom.color.r, al);
                    fb.rgba[idx + 1] = blendChan(fb.rgba[idx + 1], atom.color.g, al);
                    fb.rgba[idx + 2] = blendChan(fb.rgba[idx + 2], atom.color.b, al);
                    fb.rgba[idx + 3] = 255;
                }
            }
            cx += bmp.advance;
        }
    }
};
fn drawImage(fb: *Framebuffer, im: imgmod.Image, x: f64, y: f64, w: f64, h: f64, opacity: f64) void {
    if (w <= 0 or h <= 0 or im.w == 0 or im.h == 0) return;
    const x0: i64 = @intFromFloat(@floor(x));
    const y0: i64 = @intFromFloat(@floor(y));
    const x1: i64 = @intFromFloat(@ceil(x + w));
    const y1: i64 = @intFromFloat(@ceil(y + h));
    var py = y0;
    while (py < y1) : (py += 1) {
        if (py < 0 or py >= @as(i64, @intCast(fb.h))) continue;
        const sy: usize = @intFromFloat(@min(@as(f64, @floatFromInt(im.h - 1)), @max(0, (@as(f64, @floatFromInt(py)) - y) * @as(f64, @floatFromInt(im.h)) / h)));
        var px = x0;
        while (px < x1) : (px += 1) {
            if (px < 0 or px >= @as(i64, @intCast(fb.w))) continue;
            const sx: usize = @intFromFloat(@min(@as(f64, @floatFromInt(im.w - 1)), @max(0, (@as(f64, @floatFromInt(px)) - x) * @as(f64, @floatFromInt(im.w)) / w)));
            const si = (sy * im.w + sx) * 4;
            const di = (@as(usize, @intCast(py)) * fb.w + @as(usize, @intCast(px))) * 4;
            const a: f64 = @as(f64, @floatFromInt(im.rgba[si + 3])) / 255.0 * opacity;
            if (a <= 0) continue;
            fb.rgba[di] = blendChan(fb.rgba[di], im.rgba[si], a);
            fb.rgba[di + 1] = blendChan(fb.rgba[di + 1], im.rgba[si + 1], a);
            fb.rgba[di + 2] = blendChan(fb.rgba[di + 2], im.rgba[si + 2], a);
            fb.rgba[di + 3] = 255;
        }
    }
}

pub fn encodePng(alloc: std.mem.Allocator, w: usize, h: usize, rgba: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "\x89PNG\r\n\x1a\n");
    // raw scanlines filter 0
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    for (0..h) |row| {
        try raw.append(alloc, 0);
        try raw.appendSlice(alloc, rgba[row * w * 4 .. (row + 1) * w * 4]);
    }
    var zlib: std.ArrayList(u8) = .empty;
    defer zlib.deinit(alloc);
    try zlib.appendSlice(alloc, &.{ 0x78, 0x01 });
    var pos: usize = 0;
    while (true) {
        const remaining = raw.items.len - pos;
        const chunk_len = @min(remaining, 65535);
        const last: u8 = if (pos + chunk_len >= raw.items.len) 1 else 0;
        try zlib.append(alloc, last);
        var lenb: [2]u8 = undefined;
        std.mem.writeInt(u16, &lenb, @intCast(chunk_len), .little);
        try zlib.appendSlice(alloc, &lenb);
        var nlenb: [2]u8 = undefined;
        std.mem.writeInt(u16, &nlenb, @intCast(~@as(u16, @intCast(chunk_len))), .little);
        try zlib.appendSlice(alloc, &nlenb);
        try zlib.appendSlice(alloc, raw.items[pos .. pos + chunk_len]);
        pos += chunk_len;
        if (last == 1) break;
    }
    const ad = std.hash.Adler32.hash(raw.items);
    var adlb: [4]u8 = undefined;
    std.mem.writeInt(u32, &adlb, ad, .big);
    try zlib.appendSlice(alloc, &adlb);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], @intCast(w), .big);
    std.mem.writeInt(u32, ihdr[4..8], @intCast(h), .big);
    ihdr[8] = 8;
    ihdr[9] = 6;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try appendChunk(alloc, &out, "IHDR", &ihdr);
    try appendChunk(alloc, &out, "IDAT", zlib.items);
    try appendChunk(alloc, &out, "IEND", &.{});
    return out.toOwnedSlice(alloc);
}
fn appendChunk(alloc: std.mem.Allocator, out: *std.ArrayList(u8), typ: []const u8, data: []const u8) !void {
    var lenb: [4]u8 = undefined;
    std.mem.writeInt(u32, &lenb, @intCast(data.len), .big);
    try out.appendSlice(alloc, &lenb);
    const crc_in = try std.mem.concat(alloc, u8, &.{ typ, data });
    defer alloc.free(crc_in);
    const crc = std.hash.Crc32.hash(crc_in);
    try out.appendSlice(alloc, typ);
    try out.appendSlice(alloc, data);
    var crcb: [4]u8 = undefined;
    std.mem.writeInt(u32, &crcb, crc, .big);
    try out.appendSlice(alloc, &crcb);
}

test "layout block text paint png" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try dom.parse(a, "<html><head><style>#b{background:#00ff00;width:100px} p{margin:0}</style></head><body><div id=b><p>hi</p></div></body></html>");
    const ua = try css.parseStylesheet(a, css.ua_css, 0, 800, 600, 0);
    const author = try css.parseStylesheet(a, "#b{background:#00ff00;width:100px} p{margin:0}", 1, 800, 600, 0);
    var styles = try css.computeStyles(a, doc, ua.rules, author.rules);
    var images = std.AutoHashMap(*dom.Node, imgmod.Image).init(a);
    const res = try renderDocument(a, doc, &styles, 800, 600, null, &images, null);
    try std.testing.expect(std.mem.startsWith(u8, res.png, "\x89PNG"));
    const div = findTag(doc, "div").?;
    const b = findBox(res.root, div).?;
    try std.testing.expectEqual(@as(f64, 100), b.w);
    try std.testing.expect(b.h > 10);
}

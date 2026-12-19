const std = @import("std");
const page_mod = @import("page_mod");

const Peak = struct {
    child: std.mem.Allocator,
    current: usize = 0,
    peak: usize = 0,
    vtable: std.mem.Allocator.VTable = undefined,

    fn init(child: std.mem.Allocator) Peak {
        var p = Peak{ .child = child };
        p.vtable = .{ .alloc = allocFn, .resize = resizeFn, .remap = remapFn, .free = freeFn };
        return p;
    }
    fn allocator(self: *Peak) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &self.vtable };
    }
    fn allocFn(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ptr));
        const r = p.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        p.current += len;
        if (p.current > p.peak) p.peak = p.current;
        return r;
    }
    fn freeFn(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const p: *Peak = @ptrCast(@alignCast(ptr));
        p.current -%= memory.len;
        p.child.rawFree(memory, alignment, ret_addr);
    }
    fn resizeFn(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = ptr;
        _ = memory;
        _ = alignment;
        _ = new_len;
        _ = ret_addr;
        return false;
    }
    fn remapFn(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ptr));
        const r = p.child.rawAlloc(new_len, alignment, ret_addr) orelse return null;
        const n = @min(memory.len, new_len);
        @memcpy(r[0..n], memory[0..n]);
        p.current -%= memory.len;
        p.current += new_len;
        if (p.current > p.peak) p.peak = p.current;
        p.child.rawFree(memory, alignment, ret_addr);
        return r;
    }
};

const Prelude =
    \\globalThis.$262 = { global: globalThis, gc: function () {}, evalScript: function (c) { return eval(c); }, detachArrayBuffer: function (b) { try { if (b.transfer) b.transfer(); } catch (e) {} }, createRealm: function () { return globalThis; }, drainMicrotasks: function () {} };
;

const Options = struct {
    suite: ?[]const u8 = null,
    filter: ?[]const u8 = null,
    limit: usize = 0,
    min_rate: f64 = 0.0,
    out: ?[]const u8 = null,
};

const Stats = struct {
    total: usize = 0,
    passed: usize = 0,
    failed: usize = 0,
    skipped: usize = 0,
    failures: std.ArrayList([]const u8) = .empty,
};

fn readFile(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(32 * 1024 * 1024));
}

fn collectFiles(io: std.Io, alloc: std.mem.Allocator, dir: []const u8, out: *std.ArrayList([]const u8)) !void {
    var d = try std.Io.Dir.openDirAbsolute(io, dir, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        if (entry.name.len == 0) continue;
        const child = try std.fs.path.join(alloc, &.{ dir, entry.name });
        if (entry.kind == .directory) {
            try collectFiles(io, alloc, child, out);
        } else if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".js")) {
            try out.append(alloc, child);
        }
    }
}

const Fm = struct {
    includes: std.ArrayList([]const u8),
    flags: std.ArrayList([]const u8),
    negative_throw: bool,
};

fn parseFm(meta: []const u8, alloc: std.mem.Allocator) !Fm {
    var f = Fm{ .includes = .empty, .flags = .empty, .negative_throw = false };
    var it = std.mem.splitScalar(u8, meta, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "includes:")) {
            try appendList(&f.includes, line["includes:".len..], alloc);
        } else if (std.mem.startsWith(u8, line, "flags:")) {
            try appendList(&f.flags, line["flags:".len..], alloc);
        } else if (std.mem.startsWith(u8, line, "negative:")) {
            if (std.mem.indexOf(u8, line, "throw") != null) f.negative_throw = true;
        }
    }
    return f;
}

fn appendList(list: *std.ArrayList([]const u8), value: []const u8, alloc: std.mem.Allocator) !void {
    var v = std.mem.trim(u8, value, " \t\r");
    if (v.len > 1 and v[0] == '[') v = v[1 .. v.len - 1];
    var it = std.mem.splitScalar(u8, v, ',');
    while (it.next()) |part| {
        const p = std.mem.trim(u8, part, " \t\r\"'");
        if (p.len > 0) try list.append(alloc, p);
    }
}

const Split = struct { meta: []const u8, body: []const u8 };

fn splitFrontmatter(src: []const u8) Split {
    const start = std.mem.indexOf(u8, src, "/*---") orelse return .{ .meta = "", .body = src };
    const rest = src[start + 5 ..];
    const end = std.mem.indexOf(u8, rest, "---*/") orelse return .{ .meta = "", .body = src };
    const meta = rest[0..end];
    const body = rest[end + 4 ..];
    return .{ .meta = meta, .body = body };
}

fn hasInc(f: Fm, name: []const u8) bool {
    for (f.includes.items) |inc| if (std.mem.eql(u8, inc, name)) return true;
    return false;
}

fn fileExists(io: std.Io, path: []const u8) bool {
    if (std.Io.Dir.cwd().openFile(io, path, .{})) |f| {
        f.close(io);
        return true;
    } else |_| {
        return false;
    }
}

fn resolveInclude(io: std.Io, alloc: std.mem.Allocator, suite: []const u8, harness_dir: []const u8, test_path: []const u8, name: []const u8) !?[]const u8 {
    const cands = [_][]const u8{
        try std.fs.path.join(alloc, &.{ harness_dir, name }),
        try std.fs.path.join(alloc, &.{ suite, name }),
        try std.fs.path.join(alloc, &.{ std.fs.path.dirname(test_path) orelse "", name }),
    };
    for (cands) |c| {
        if (fileExists(io, c)) return c;
    }
    return null;
}

fn evalThrows(page: *page_mod.page.Page, code: []const u8) bool {
    const v = page.eval(code) catch {
        return true;
    };
    _ = v;
    return false;
}

fn normSep(in: []const u8, out: []u8, to_slash: bool) []const u8 {
        for (in, 0..) |c, i| out[i] = if (to_slash and c == '\\') '/' else if (!to_slash and c == '/') '\\' else c;
        return out[0..in.len];
    }

fn runAll(io: std.Io, peak: *Peak, alloc: std.mem.Allocator, suite: []const u8, opts: Options, st: *Stats) void {
    runTest262(io, peak, alloc, suite, opts, st) catch |err| {
        std.debug.print("F11 runner error: {s}\n", .{@errorName(err)});
    };
}

fn runTest262(
    io: std.Io,
    peak: *Peak,
    alloc: std.mem.Allocator,
    suite: []const u8,
    opts: Options,
    st: *Stats,
) !void {
    const harness_dir = try std.fs.path.join(alloc, &.{ suite, "harness" });
    const test_root = try std.fs.path.join(alloc, &.{ suite, "test" });
    var files: std.ArrayList([]const u8) = .empty;
    try collectFiles(io, alloc, test_root, &files);
    const sta = try readFile(io, alloc, try std.fs.path.join(alloc, &.{ harness_dir, "sta.js" }));
    const assert_js = try readFile(io, alloc, try std.fs.path.join(alloc, &.{ harness_dir, "assert.js" }));

    var idx: usize = 0;
    for (files.items) |path| {
        idx += 1;
        if (opts.limit != 0 and st.total >= opts.limit) break;
        const rel = path[suite.len + 1 ..];
        if (opts.filter) |f| {
            var rbuf: [2048]u8 = undefined;
            var fbuf: [2048]u8 = undefined;
            const relN = normSep(rel, &rbuf, true);
            const fN = normSep(f, &fbuf, true);
            if (std.mem.indexOf(u8, relN, fN) == null) continue;
        }
        st.total += 1;

        var ta = std.heap.ArenaAllocator.init(peak.allocator());
        defer ta.deinit();
        const talloc = ta.allocator();

        const src = readFile(io, talloc, path) catch {
            st.skipped += 1;
            continue;
        };
        const sf = splitFrontmatter(src);
        const fm = try parseFm(sf.meta, talloc);
        var skip = false;
        for (fm.flags.items) |fl| {
            if (std.mem.eql(u8, fl, "skip")) {
                skip = true;
                break;
            }
        }
        if (skip) {
            st.skipped += 1;
            continue;
        }

        var script: std.ArrayList(u8) = .empty;
        try script.appendSlice(talloc, Prelude);
        if (!hasInc(fm, "sta.js")) try script.appendSlice(talloc, sta);
        if (!hasInc(fm, "assert.js")) try script.appendSlice(talloc, assert_js);
        for (fm.includes.items) |inc| {
            if (std.mem.eql(u8, inc, "sta.js") or std.mem.eql(u8, inc, "assert.js")) continue;
            const hp = resolveInclude(io, alloc, suite, harness_dir, path, inc) catch null orelse {
                st.skipped += 1;
                continue;
            };
            const hs = readFile(io, talloc, hp) catch {
                st.skipped += 1;
                continue;
            };
            try script.appendSlice(talloc, hs);
            try script.appendSlice(talloc, "\n");
        }
        try script.appendSlice(talloc, sf.body);

        const ctx = try talloc.create(page_mod.page.Context);
        ctx.* = try page_mod.page.Context.init(talloc, io);
        var page = try talloc.create(page_mod.page.Page);
        page.* = try page_mod.page.Page.init(talloc, ctx, "about:blank");
        try page.loadHtml("<!DOCTYPE html><html><body></body></html>", "about:blank");

        const threw = evalThrows(page, script.items);
        if (threw == fm.negative_throw) {
            st.passed += 1;
        } else {
            st.failed += 1;
            if (st.failures.items.len < 200) {
                const msg = if (threw) page.last_eval_text else "expected throw";
                try st.failures.append(alloc, try std.fmt.allocPrint(alloc, "{s}: {s}", .{ rel, msg }));
            }
        }

        if (st.total % 500 == 0) {
            std.debug.print("  ... {d} tests, passed {d}\n", .{ st.total, st.passed });
        }
    }
}

fn peakRssMb(io: std.Io, alloc: std.mem.Allocator) f64 {
    if (@import("builtin").os.tag != .linux) return 0;
    const status = readFile(io, alloc, "/proc/self/status") catch return 0;
    var it = std.mem.splitScalar(u8, status, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "VmHWM:")) {
            const v = std.mem.trim(u8, line["VmHWM:".len..], " \t");
            const kb = std.fmt.parseInt(u64, v, 10) catch return 0;
            return @as(f64, @floatFromInt(kb)) / 1024.0;
        }
    }
    return 0;
}

pub fn main(init: std.process.Init.Minimal) !void {
    const page_alloc = std.heap.page_allocator;
    var peak = Peak.init(page_alloc);
    var threaded: std.Io.Threaded = .init(page_alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var run_arena = std.heap.ArenaAllocator.init(page_alloc);
    defer run_arena.deinit();
    const alloc = run_arena.allocator();

    var opts = Options{};
    var it = try std.process.Args.iterateAllocator(init.args, page_alloc);
    defer it.deinit();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--suite")) {
            opts.suite = try alloc.dupe(u8, it.next() orelse break);
        } else if (std.mem.eql(u8, arg, "--filter")) {
            opts.filter = try alloc.dupe(u8, it.next() orelse break);
        } else if (std.mem.eql(u8, arg, "--limit")) {
            opts.limit = try std.fmt.parseInt(usize, it.next() orelse break, 10);
        } else if (std.mem.eql(u8, arg, "--min-rate")) {
            opts.min_rate = try std.fmt.parseFloat(f64, it.next() orelse break);
        } else if (std.mem.eql(u8, arg, "--out")) {
            opts.out = try alloc.dupe(u8, it.next() orelse break);
        }
    }

    if (opts.suite == null) {
        std.debug.print("usage: f11 --suite <test262-root> [--filter substr] [--limit n] [--min-rate f] [--out file]\n", .{});
        std.process.exit(2);
    }

    var st = Stats{ .failures = .empty };
    const worker = try std.Thread.spawn(.{ .stack_size = 64 * 1024 * 1024 }, runAll, .{ io, &peak, alloc, opts.suite.?, opts, &st });
    worker.join();

    const rate: f64 = if (st.total == 0) 0 else @as(f64, @floatFromInt(st.passed)) / @as(f64, @floatFromInt(@max(1, st.passed + st.failed)));
    const rss = peakRssMb(io, alloc);
    std.debug.print(
        "F11 test262 total={d} passed={d} failed={d} skipped={d} rate={d:.3} peak_alloc_mb={d:.1} peak_rss_mb={d:.1}\n",
        .{ st.total, st.passed, st.failed, st.skipped, rate, @as(f64, @floatFromInt(peak.peak)) / 1048576.0, rss },
    );
    if (st.failures.items.len > 0) {
        for (st.failures.items) |f| std.debug.print("  FAIL {s}\n", .{f});
    }
    if (opts.out) |o| {
        const json = try std.fmt.allocPrint(alloc,
            "{{\"suite\":\"test262\",\"total\":{d},\"passed\":{d},\"failed\":{d},\"skipped\":{d},\"rate\":{d:.4},\"peak_alloc_mb\":{d:.1},\"peak_rss_mb\":{d:.1}}}\n",
            .{ st.total, st.passed, st.failed, st.skipped, rate, @as(f64, @floatFromInt(peak.peak)) / 1048576.0, rss },
        );
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = o, .data = json });
    }
    if (st.total == 0) std.process.exit(2);
    if (rate < opts.min_rate) std.process.exit(1);
}
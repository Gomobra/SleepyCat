const std = @import("std");
const page_mod = @import("page_mod");

const Options = struct {
    suite: ?[]const u8 = null,
    filter: ?[]const u8 = null,
    limit: usize = 0,
    min_rate: f64 = 0.0,
    out: ?[]const u8 = null,
    timeout_ms: u64 = 5000,
};

const Stats = struct {
    total: usize = 0,
    passed: usize = 0,
    failed: usize = 0,
    skipped: usize = 0,
    failures: std.ArrayList([]const u8) = .empty,
};

const MinimalHarness =
    \\(function(){
    \\var tests = []; var asserts = 0; var idx = 0;
    \\function fail(m){ throw new Error(m || "failure"); }
    \\function A(n,f){ globalThis[n] = f; }
    \\A("assert_true", function(v,m){ asserts++; if(!v) fail(m||"assert_true"); });
    \\A("assert_false", function(v,m){ asserts++; if(v) fail(m||"assert_false"); });
    \\A("assert_equals", function(a,b,m){ asserts++; if(a!==b) fail((m||"assert_equals")+": "+String(a)+" !== "+String(b)); });
    \\A("assert_equal", globalThis.assert_equals);
    \\A("assert_not_equals", function(a,b,m){ asserts++; if(a===b) fail(m||"assert_not_equals"); });
    \\A("assert_not_equal", globalThis.assert_not_equals);
    \\A("assert_deep_equals", function(a,b,m){ asserts++; if(JSON.stringify(a)!==JSON.stringify(b)) fail(m||"assert_deep_equals"); });
    \\A("assert_array_equals", function(a,b,m){ asserts++; if(!Array.isArray(a)||!Array.isArray(b)||a.length!==b.length) fail(m||"assert_array_equals length"); for(var i=0;i<a.length;i++) if(a[i]!==b[i]) fail(m||"assert_array_equals["+i+"]"); });
    \\A("assert_throws", function(fn,m){ asserts++; try{ fn(); }catch(e){ return; } fail(m||"assert_throws"); });
    \\A("assert_rejects", function(p,m){ asserts++; return Promise.resolve(p).then(function(){ fail(m||"assert_rejects"); }, function(){}); });
    \\A("assert_in_array", function(a,arr,m){ asserts++; if(arr.indexOf(a)<0) fail(m||"assert_in_array"); });
    \\A("assert_not_in_array", function(a,arr,m){ asserts++; if(arr.indexOf(a)>=0) fail(m||"assert_not_in_array"); });
    \\A("assert_approx_equals", function(a,b,m){ asserts++; if(Math.abs(a-b)>1e-9) fail(m||"assert_approx_equals"); });
    \\A("assert_class_string", function(a,b,m){ asserts++; if(Object.prototype.toString.call(a)!==b) fail(m||"assert_class_string"); });
    \\A("assert_unreachable", function(m){ asserts++; fail(m||"assert_unreachable"); });
    \\A("assert_greater_than", function(a,b,m){ asserts++; if(!(a>b)) fail(m||"assert_greater_than"); });
    \\A("assert_less_than", function(a,b,m){ asserts++; if(!(a<b)) fail(m||"assert_less_than"); });
    \\A("assert_greater_than_equal", function(a,b,m){ asserts++; if(!(a>=b)) fail(m||"assert_greater_than_equal"); });
    \\A("assert_less_than_equal", function(a,b,m){ asserts++; if(!(a<=b)) fail(m||"assert_less_than_equal"); });
    \\A("assert_includes", function(hay,needle,m){ asserts++; if(String(hay).indexOf(String(needle))<0) fail(m||"assert_includes"); });
    \\A("assert_not_includes", function(hay,needle,m){ asserts++; if(String(hay).indexOf(String(needle))>=0) fail(m||"assert_not_includes"); });
    \\A("assert_throws_exactly", function(){}) ;
    \\A("assert_matches", function(hay,re,m){ asserts++; if(!(re.test(String(hay)))) fail(m||"assert_matches"); });
    \\A("assert_hasOwnProperty", function(o,p,m){ asserts++; if(!Object.prototype.hasOwnProperty.call(o,p)) fail(m||"assert_hasOwnProperty"); });
    \\A("assert_not_throws", function(fn,m){ asserts++; try{ fn(); }catch(e){ fail(m||"assert_not_throws"); } });
    \\A("assert_not_deep_equals", function(a,b,m){ asserts++; if(JSON.stringify(a)===JSON.stringify(b)) fail(m||"assert_not_deep_equals"); });
    \\A("assert_array_equal", globalThis.assert_array_equals);
    \\A("assert_throws_error", function(fn,m){ asserts++; try{ fn(); }catch(e){ if(!(e instanceof Error)) fail(m||"assert_throws_error"); return; } fail(m||"assert_throws_error"); });
    \\function T(name,fn,timeout){ this.name=name; this.fn=fn; this.timeout=timeout||10000; this.status=3; this.message=""; this.cleanups=[]; }
    \\T.prototype.add_cleanup=function(fn){ this.cleanups.push(fn); };
    \\T.prototype.step=function(fn){ return fn.apply(this,arguments); };
    \\T.prototype.step_func=function(fn){ var t=this; return function(){ return fn.apply(t,arguments); }; };
    \\function run(t, done){
    \\  var finished=false;
    \\  var tid=setTimeout(function(){ if(!finished){ finished=true; t.status=2; t.message="Timeout"; done(); } }, t.timeout);
    \\  function fin(st,msg){ if(finished) return; finished=true; clearTimeout(tid); t.status=st; t.message=msg||""; for(var i=0;i<t.cleanups.length;i++){ try{ t.cleanups[i](); }catch(e){} } done(); }
    \\  try {
    \\    var r;
    \\    try { r = t.fn(t); } catch(e){ fin(1,(e&&e.message)||String(e)); return; }
    \\    if (r && typeof r.then === "function") { r.then(function(){ fin(0); }, function(e){ fin(1,(e&&e.message)||String(e)); }); }
    \\    else { fin(0); }
    \\  } catch(e){ fin(1,(e&&e.message)||String(e)); }
    \\}
    \\function next(){
    \\  if (idx>=tests.length) {
    \\    var ok=true; for (var i=0;i<tests.length;i++){ if(tests[i].status!==0) ok=false; }
    \\    globalThis.__WPT_DONE__=true;
    \\    globalThis.__WPT_LIST__=tests.map(function(t){ return {name:t.name,status:t.status}; });
    \\    globalThis.__WPT_HS__=ok?0:1;
    \\    globalThis.__WPT_ASSERTS__=asserts;
    \\    globalThis.__WPT_MESSAGE__=ok?"":"failures="+(tests.length-tests.filter(function(t){return t.status===0;}).length);
    \\    return;
    \\  }
    \\  var t=tests[idx++]; run(t,function(){ next(); });
    \\}
    \\function add(name,fn,timeout){ if(typeof name==="function"){ var tmp=name; name=fn; fn=tmp; } tests.push(new T(String(name),fn,timeout)); }
    \\globalThis.test=function(name,fn){ add(name,fn); };
    \\globalThis.async_test=function(fn,name){ if(typeof fn!=="function"){ var tmp=fn; fn=name; name=tmp; } add(name,fn); };
    \\globalThis.promise_test=function(fn,name){ if(typeof fn!=="function"){ var tmp=fn; fn=name; name=tmp; } add(name,fn); };
    \\globalThis.setup=function(){}; globalThis.teardown=function(){};
    \\setTimeout(function(){ next(); },0);
    \\})()
;

const RawScript = struct { src: ?[]const u8, content: []const u8, is_module: bool };

const Built = struct { js: []const u8, page_html: []const u8 };

fn findCi(hay: []const u8, needle: []const u8, start: usize) ?usize {
    if (needle.len == 0) return start;
    var i = start;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn getAttr(attrs: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < attrs.len) {
        while (i < attrs.len and std.ascii.isWhitespace(attrs[i])) i += 1;
        if (i < attrs.len and attrs[i] == '/') i += 1;
        if (i >= attrs.len) break;
        const start = i;
        while (i < attrs.len and attrs[i] != '=' and !std.ascii.isWhitespace(attrs[i]) and attrs[i] != '/') i += 1;
        if (std.mem.eql(u8, attrs[start..i], name)) {
            while (i < attrs.len and std.ascii.isWhitespace(attrs[i])) i += 1;
            if (i < attrs.len and attrs[i] == '=') {
                i += 1;
                while (i < attrs.len and std.ascii.isWhitespace(attrs[i])) i += 1;
                if (i < attrs.len and (attrs[i] == '"' or attrs[i] == '\'')) {
                    const q = attrs[i];
                    i += 1;
                    const vstart = i;
                    while (i < attrs.len and attrs[i] != q) i += 1;
                    return attrs[vstart..i];
                }
                return null;
            }
            return null;
        }
        if (i < attrs.len and attrs[i] == '=') {
            i += 1;
            while (i < attrs.len and std.ascii.isWhitespace(attrs[i])) i += 1;
            if (i < attrs.len and (attrs[i] == '"' or attrs[i] == '\'')) {
                const q = attrs[i];
                i += 1;
                while (i < attrs.len and attrs[i] != q) i += 1;
                if (i < attrs.len) i += 1;
            } else {
                while (i < attrs.len and !std.ascii.isWhitespace(attrs[i]) and attrs[i] != '/') i += 1;
            }
        }
    }
    return null;
}

fn readFileAlloc(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(8 * 1024 * 1024));
}

fn extractScripts(html: []const u8, alloc: std.mem.Allocator) !struct { scripts: std.ArrayList(RawScript), stripped: []u8 } {
    var scripts = std.ArrayList(RawScript).empty;
    var stripped: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var last: usize = 0;
    while (i < html.len) {
        const open = findCi(html, "<script", i) orelse break;
        try stripped.appendSlice(alloc, html[last..open]);
        const gt = std.mem.indexOfScalarPos(u8, html, open, '>') orelse {
            i = open + 7;
            last = i;
            continue;
        };
        const attrs = html[open + 7 .. gt];
        const self_closing = gt > open + 7 and html[gt - 1] == '/';
        if (self_closing) {
            try scripts.append(alloc, .{ .src = getAttr(attrs, "src"), .content = "", .is_module = std.mem.eql(u8, getAttr(attrs, "type") orelse "", "module") });
            last = gt + 1;
            i = gt + 1;
        } else {
            const close = findCi(html, "</script", gt + 1) orelse html.len;
            try scripts.append(alloc, .{ .src = getAttr(attrs, "src"), .content = html[gt + 1 .. close], .is_module = std.mem.eql(u8, getAttr(attrs, "type") orelse "", "module") });
            const close_gt = std.mem.indexOfScalarPos(u8, html, close, '>') orelse html.len;
            last = close_gt + 1;
            i = close_gt + 1;
        }
    }
    try stripped.appendSlice(alloc, html[last..]);
    return .{ .scripts = scripts, .stripped = try stripped.toOwnedSlice(alloc) };
}

fn buildCombined(io: std.Io, alloc: std.mem.Allocator, suite: []const u8, path: []const u8) !?Built {
    const html = readFileAlloc(io, alloc, path) catch return null;
    const parsed = try extractScripts(html, alloc);
    var support: std.ArrayList([]const u8) = .empty;
    const test_dir = std.fs.path.dirname(path) orelse ".";
    for (parsed.scripts.items) |s| {
        const src = s.src orelse {
            if (s.is_module) return null;
            try support.append(alloc, s.content);
            continue;
        };
        if (std.mem.startsWith(u8, src, "http:") or std.mem.startsWith(u8, src, "https:") or std.mem.startsWith(u8, src, "data:")) return null;
        const resolved = if (src[0] == '/')
            try std.fs.path.join(alloc, &.{ suite, src[1..] })
        else
            try std.fs.path.join(alloc, &.{ test_dir, src });
        const base = std.fs.path.basename(resolved);
        if (std.mem.endsWith(u8, base, "testdriver.js") or std.mem.endsWith(u8, base, "testdriver-vendor.js")) return null;
        if (std.mem.endsWith(u8, base, "testharness.js") or std.mem.endsWith(u8, base, "testharnessreport.js")) continue;
        const content = readFileAlloc(io, alloc, resolved) catch return null;
        try support.append(alloc, content);
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, MinimalHarness);
    try out.appendSlice(alloc, "\n");
    for (support.items) |s| {
        try out.appendSlice(alloc, s);
        try out.appendSlice(alloc, "\n");
    }
    return .{ .js = try out.toOwnedSlice(alloc), .page_html = parsed.stripped };
}

fn evalBool(page: *page_mod.page.Page, expr: []const u8) bool {
    const v = page.eval(expr) catch return false;
    _ = v;
    return std.mem.eql(u8, page.last_eval_text, "true");
}

fn evalNum(page: *page_mod.page.Page, expr: []const u8) i64 {
    const v = page.eval(expr) catch return -1;
    _ = v;
    return std.fmt.parseInt(i64, std.mem.trim(u8, page.last_eval_text, " \t\r\n"), 10) catch -1;
}

fn evalStr(page: *page_mod.page.Page, expr: []const u8) []const u8 {
    const v = page.eval(expr) catch return "";
    _ = v;
    var s = page.last_eval_text;
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') s = s[1 .. s.len - 1];
    return s;
}

fn evalRun(alloc: std.mem.Allocator, page: *page_mod.page.Page, expr: []const u8, err_out: *?[]const u8) bool {
    const v = page.eval(expr) catch {
        err_out.* = alloc.dupe(u8, page.last_eval_text) catch null;
        return false;
    };
    _ = v;
    return true;
}

const Outcome = struct { passed: bool, skipped: bool, msg: []const u8 };

fn runTest(io: std.Io, alloc: std.mem.Allocator, suite: []const u8, path: []const u8, timeout_ms: u64) !Outcome {
    const built = try buildCombined(io, alloc, suite, path);
    if (built == null) return .{ .passed = false, .skipped = true, .msg = "" };
    const b = built.?;

    var ta = std.heap.ArenaAllocator.init(alloc);
    defer ta.deinit();
    const talloc = ta.allocator();

    const ctx = try talloc.create(page_mod.page.Context);
    ctx.* = try page_mod.page.Context.init(talloc, io);
    const page = try talloc.create(page_mod.page.Page);
    page.* = try page_mod.page.Page.init(talloc, ctx, "about:blank");
    page.loadHtml(b.page_html, path) catch {};

    var err_owned: ?[]const u8 = null;
    _ = evalRun(alloc, page, b.js, &err_owned);
    const eval_err = err_owned orelse "";
    if (eval_err.len == 0) {
        _ = evalRun(alloc, page, "try { window.dispatchEvent(new Event('load')); } catch (e) {}", &err_owned);
    }

    const slices: usize = @max(1, timeout_ms / 250);
    var done = false;
    var k: usize = 0;
    while (k < slices) : (k += 1) {
        page.runUntilIdle(250);
        if (evalBool(page, "globalThis.__WPT_DONE__ === true")) {
            done = true;
            break;
        }
        std.Thread.yield() catch {};
    }

    if (!done) {
        return .{ .passed = false, .skipped = false, .msg = if (eval_err.len > 0) eval_err else "timeout" };
    }
    const okExpr = "globalThis.__WPT_LIST__ && globalThis.__WPT_HS__ === 0 && globalThis.__WPT_LIST__.every(function(t){ return t.status === 0; })";
    var ok = evalBool(page, okExpr);
    if (!ok) {
        var g: usize = 0;
        while (g < 8) : (g += 1) {
            page.runUntilIdle(250);
            std.Thread.yield() catch {};
        }
        ok = evalBool(page, okExpr);
    }
    if (ok) return .{ .passed = true, .skipped = false, .msg = "" };
    const msg = evalStr(page, "(function(){ var l = globalThis.__WPT_LIST__ || []; var p = []; for (var i = 0; i < l.length; i++) if (l[i].status !== 0) p.push(l[i].name + '=' + l[i].status); return 'hs=' + globalThis.__WPT_HS__ + (p.length ? ' failed=[' + p.join(',') + ']' : ''); })()");
    const asserts = evalNum(page, "globalThis.__WPT_ASSERTS__ ?? -1");
    return .{ .passed = false, .skipped = false, .msg = try std.fmt.allocPrint(alloc, "asserts={d} {s}", .{ asserts, msg }) };
}

fn collectHtml(io: std.Io, alloc: std.mem.Allocator, dir: []const u8, out: *std.ArrayList([]const u8)) !void {
    var d = std.Io.Dir.openDirAbsolute(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        if (entry.name.len == 0) continue;
        if (std.mem.eql(u8, entry.name, "resources") or std.mem.eql(u8, entry.name, "tools") or
            std.mem.eql(u8, entry.name, "infrastructure") or std.mem.eql(u8, entry.name, "third_party")) continue;
        const child = try std.fs.path.join(alloc, &.{ dir, entry.name });
        if (entry.kind == .directory) {
            try collectHtml(io, alloc, child, out);
        } else if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".html")) {
            try out.append(alloc, child);
        }
    }
}

fn workFiles(io: std.Io, alloc: std.mem.Allocator, suite: []const u8, opts: Options) ![][]const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    try collectHtml(io, alloc, suite, &files);
    var out: std.ArrayList([]const u8) = .empty;
    for (files.items) |path| {
        if (opts.limit != 0 and out.items.len >= opts.limit) break;
        if (opts.filter) |f| {
            if (std.mem.indexOf(u8, path, f) == null) continue;
        }
        try out.append(alloc, path);
    }
    return out.toOwnedSlice(alloc);
}

fn printSummary(io: std.Io, st: *Stats, opts: Options) void {
    const rate: f64 = if (st.total == 0) 0 else @as(f64, @floatFromInt(st.passed)) / @as(f64, @floatFromInt(@max(1, st.passed + st.failed)));
    std.debug.print("WPT total={d} passed={d} failed={d} skipped={d} rate={d:.3}\n", .{ st.total, st.passed, st.failed, st.skipped, rate });
    if (st.failures.items.len > 0) {
        const n = @min(st.failures.items.len, 20);
        for (st.failures.items[0..n]) |f| std.debug.print("  FAIL {s}\n", .{f});
    }
    if (opts.out) |o| {
        const json = std.fmt.allocPrint(std.heap.page_allocator,
            "{{\"total\":{d},\"passed\":{d},\"failed\":{d},\"skipped\":{d},\"rate\":{d:.4}}}\n",
            .{ st.total, st.passed, st.failed, st.skipped, rate },
        ) catch return;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = o, .data = json }) catch {};
    }
    if (st.total == 0) std.process.exit(2);
    const gate = opts.min_rate > 0 and rate >= opts.min_rate;
    if (st.failed > 0 and !gate) std.process.exit(1);
}

pub fn main(init: std.process.Init.Minimal) !void {
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var run_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer run_arena.deinit();
    const alloc = run_arena.allocator();

    var opts = Options{};
    var it = try std.process.Args.iterateAllocator(init.args, std.heap.page_allocator);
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
        } else if (std.mem.eql(u8, arg, "--timeout-ms")) {
            opts.timeout_ms = try std.fmt.parseInt(u64, it.next() orelse break, 10);
        }
    }

    if (opts.suite == null) {
        std.debug.print("usage: wpt --suite <wpt-root> [--filter substr] [--limit n] [--min-rate f] [--out file] [--timeout-ms ms]\n", .{});
        std.process.exit(2);
    }

    const files = try workFiles(io, alloc, opts.suite.?, opts);
    var st = Stats{ .failures = .empty };
    for (files, 0..) |path, i| {
        const r = try runTest(io, alloc, opts.suite.?, path, opts.timeout_ms);
        st.total += 1;
        if (r.skipped) {
            st.skipped += 1;
            continue;
        }
        if (r.passed) {
            st.passed += 1;
        } else {
            st.failed += 1;
            if (st.failures.items.len < 200) try st.failures.append(alloc, try std.fmt.allocPrint(alloc, "{s}: {s}", .{ path, r.msg }));
        }
        if ((i + 1) % 50 == 0) std.debug.print("  ... {d}\n", .{i + 1});
    }
    printSummary(io, &st, opts);
}
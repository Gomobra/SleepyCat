const std = @import("std");
const dom = @import("../dom/dom.zig");
const js = @import("../js/engine.zig");
const page_mod = @import("../browser/page.zig");
const render = @import("../render/render.zig");

const ELEMENT_KEY = "element-6066-11e4-a52e-4f735466cecf";

const State = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    ctx: page_mod.Context,
    page: page_mod.Page,
    active: bool = false,
    session_id: []const u8 = "sleepycat-session-1",
    elements: std.StringHashMap(*dom.Node),
    next_el: u64 = 1,
    lock: std.Io.Mutex = .init,

    fn elementId(self: *State, node: *dom.Node) ![]const u8 {
        var it = self.elements.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* == node) return kv.key_ptr.*;
        }
        const id = try std.fmt.allocPrint(self.alloc, "sleepycat-el-{d}", .{self.next_el});
        self.next_el += 1;
        try self.elements.put(id, node);
        return id;
    }
    fn nodeFor(self: *State, id: []const u8) ?*dom.Node {
        return self.elements.get(id);
    }
};

const ConnCtx = struct {
    gpa: std.mem.Allocator,
    state: *State,
    stream: std.Io.net.Stream,
};

pub fn serve(gpa: std.mem.Allocator, io: std.Io, port: u16) !void {
    const state = try gpa.create(State);
    state.alloc = gpa;
    state.io = io;
    state.ctx = try page_mod.Context.init(gpa, io);
    state.page = try page_mod.Page.init(gpa, &state.ctx, "about:blank");
    state.active = false;
    state.session_id = "sleepycat-session-1";
    state.elements = std.StringHashMap(*dom.Node).init(gpa);
    state.next_el = 1;
    state.lock = .init;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    var server = try addr.listen(io, .{});
    std.debug.print("sleepycat webdriver listening on http://127.0.0.1:{d}\n", .{port});
    while (true) {
        const stream = server.accept(io) catch continue;
        const c = gpa.create(ConnCtx) catch {
            stream.socket.close(io);
            continue;
        };
        c.* = .{ .gpa = gpa, .state = state, .stream = stream };
        const thread = std.Thread.spawn(.{}, connThread, .{c}) catch {
            stream.socket.close(io);
            gpa.destroy(c);
            continue;
        };
        thread.detach();
    }
}

fn connThread(c: *ConnCtx) void {
    defer c.gpa.destroy(c);
    defer c.stream.socket.close(c.state.io);
    var rbuf: [8192]u8 = undefined;
    var reader = c.stream.reader(c.state.io, &rbuf);
    var wbuf: [8192]u8 = undefined;
    var writer = c.stream.writer(c.state.io, &wbuf);
    while (true) {
        const req = readRequest(c.state, &reader.interface) catch return;
        const resp = (handleRequest(c.state, req.method, req.path, req.body) catch |err| errResp(c.state.alloc, 500, "unknown error", @errorName(err))) catch Response{ .status = 500, .body = "{}" };
        writeResponse(c.state, &writer.interface, resp) catch return;
    }
}

const Request = struct { method: []const u8, path: []const u8, body: []const u8 };
const Response = struct { status: u16, body: []const u8 };

fn readRequest(state: *State, reader: *std.Io.Reader) !Request {
    var head: std.ArrayList(u8) = .empty;
    defer head.deinit(state.alloc);
    while (head.items.len < 65536) {
        const b = reader.takeByte() catch return error.EndOfStream;
        try head.append(state.alloc, b);
        if (head.items.len >= 4 and std.mem.eql(u8, head.items[head.items.len - 4 ..], "\r\n\r\n")) break;
    }
    const head_str = head.items;
    const first_nl = std.mem.indexOfScalar(u8, head_str, '\r') orelse return error.InvalidRequest;
    const req_line = head_str[0..first_nl];
    var parts = std.mem.tokenizeAny(u8, req_line, " ");
    const method = parts.next() orelse return error.InvalidRequest;
    const path = parts.next() orelse return error.InvalidRequest;
    var content_length: usize = 0;
    var lines = std.mem.splitScalar(u8, head_str, '\n');
    _ = lines.next();
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " ");
        const value = std.mem.trim(u8, line[colon + 1 ..], " ");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_length = std.fmt.parseInt(usize, value, 10) catch 0;
        }
    }
    const body = try state.alloc.alloc(u8, content_length);
    if (content_length > 0) try reader.readSliceAll(body);
    return .{ .method = try state.alloc.dupe(u8, method), .path = try state.alloc.dupe(u8, path), .body = body };
}

fn writeResponse(state: *State, writer: *std.Io.Writer, resp: Response) !void {
    const reason: []const u8 = switch (resp.status) {
        200 => "OK",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        else => "Internal Server Error",
    };
    try writer.print("HTTP/1.1 {d} {s}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {d}\r\nConnection: keep-alive\r\n\r\n", .{ resp.status, reason, resp.body.len });
    try writer.writeAll(resp.body);
    try writer.flush();
    _ = state;
}

fn jsonResp(alloc: std.mem.Allocator, status: u16, value: std.json.Value) !Response {
    var top = std.json.ObjectMap.empty;
    try top.put(alloc, "value", value);
    const body = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .object = top }, .{});
    return .{ .status = status, .body = body };
}
fn okResp(alloc: std.mem.Allocator, value: std.json.Value) !Response {
    return jsonResp(alloc, 200, value);
}
fn errResp(alloc: std.mem.Allocator, status: u16, err_name: []const u8, message: []const u8) !Response {
    var inner = std.json.ObjectMap.empty;
    try inner.put(alloc, "error", .{ .string = err_name });
    try inner.put(alloc, "message", .{ .string = message });
    try inner.put(alloc, "stacktrace", .{ .string = "" });
    return jsonResp(alloc, status, .{ .object = inner });
}
fn nullResp(alloc: std.mem.Allocator) !Response {
    return okResp(alloc, .{ .null = {} });
}
fn objGet(v: std.json.Value, name: []const u8) std.json.Value {
    if (v != .object) return .{ .null = {} };
    return v.object.get(name) orelse .{ .null = {} };
}
fn strVal(v: std.json.Value) []const u8 {
    return if (v == .string) v.string else "";
}
fn numVal(f: f64) std.json.Value {
    if (f == @floor(f) and f >= -9.0e15 and f <= 9.0e15) return .{ .integer = @intFromFloat(f) };
    return .{ .float = f };
}
fn numF(v: std.json.Value) f64 {
    return switch (v) {
        .integer => @floatFromInt(v.integer),
        .float => v.float,
        else => 0,
    };
}
fn windowRect(alloc: std.mem.Allocator, page: *page_mod.Page) !Response {
    var m = std.json.ObjectMap.empty;
    try m.put(alloc, "x", numVal(0));
    try m.put(alloc, "y", numVal(0));
    try m.put(alloc, "width", numVal(@floatFromInt(page.viewport_w)));
    try m.put(alloc, "height", numVal(@floatFromInt(page.viewport_h)));
    return okResp(alloc, .{ .object = m });
}

fn handleRequest(state: *State, method: []const u8, path_in: []const u8, body: []const u8) !Response {
    state.lock.lock(state.io) catch {};
    defer state.lock.unlock(state.io);
    const path = blk: {
        if (std.mem.indexOfScalar(u8, path_in, '?')) |qi| break :blk path_in[0..qi];
        break :blk path_in;
    };
    var parsed: std.json.Value = .{ .null = {} };
    if (body.len > 0) {
        if (std.json.parseFromSlice(std.json.Value, state.alloc, body, .{}) catch null) |par| parsed = par.value;
    }
    if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/status")) {
        var inner = std.json.ObjectMap.empty;
        try inner.put(state.alloc, "ready", .{ .bool = true });
        try inner.put(state.alloc, "message", .{ .string = "Sleepycat WebDriver ready" });
        return okResp(state.alloc, .{ .object = inner });
    }
    if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/session")) {
        state.active = true;
        _ = state.page.ensureEngine() catch {};
        var caps = std.json.ObjectMap.empty;
        try caps.put(state.alloc, "browserName", .{ .string = "sleepycat" });
        try caps.put(state.alloc, "browserVersion", .{ .string = "0.1.0" });
        try caps.put(state.alloc, "platformName", .{ .string = "linux" });
        var val = std.json.ObjectMap.empty;
        try val.put(state.alloc, "sessionId", .{ .string = state.session_id });
        try val.put(state.alloc, "capabilities", .{ .object = caps });
        return okResp(state.alloc, .{ .object = val });
    }
    const prefix = "/session/";
    if (!std.mem.startsWith(u8, path, prefix)) {
        return errResp(state.alloc, 404, "unknown command", "unknown endpoint");
    }
    const rest = path[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const sid = rest[0..slash];
    const tail = rest[slash..];
    if (!std.mem.eql(u8, sid, state.session_id) or !state.active) {
        return errResp(state.alloc, 404, "invalid session id", "session does not exist");
    }
    if (tail.len == 0 and std.mem.eql(u8, method, "DELETE")) {
        state.active = false;
        return nullResp(state.alloc);
    }
    return handleSession(state, method, tail, parsed);
}

fn handleSession(state: *State, method: []const u8, tail: []const u8, params: std.json.Value) !Response {
    const alloc = state.alloc;
    const page = &state.page;
    if (std.mem.eql(u8, tail, "/url")) {
        if (std.mem.eql(u8, method, "POST")) {
            const url = strVal(objGet(params, "url"));
            if (url.len == 0) return errResp(alloc, 400, "invalid argument", "url required");
            page.goto(url) catch |err| return errResp(alloc, 500, "unknown error", @errorName(err));
            return nullResp(alloc);
        }
        if (std.mem.eql(u8, method, "GET")) return okResp(alloc, .{ .string = page.url });
    }
    if (std.mem.eql(u8, tail, "/title") and std.mem.eql(u8, method, "GET")) {
        const v = page.eval("document.title") catch return okResp(alloc, .{ .string = "" });
        return okResp(alloc, .{ .string = if (v == .str) v.str else "" });
    }
    if (std.mem.eql(u8, tail, "/source") and std.mem.eql(u8, method, "GET")) {
        const doc = page.doc orelse return okResp(alloc, .{ .string = "" });
        const full = dom.outerHtml(alloc, doc) catch return okResp(alloc, .{ .string = "" });
        return okResp(alloc, .{ .string = full });
    }
    if (std.mem.eql(u8, method, "POST") and (std.mem.eql(u8, tail, "/execute/sync") or std.mem.eql(u8, tail, "/execute/async"))) {
        return handleExecute(state, params, std.mem.eql(u8, tail, "/execute/async"));
    }
    if (std.mem.eql(u8, method, "POST") and (std.mem.eql(u8, tail, "/element") or std.mem.eql(u8, tail, "/elements"))) {
        const using = strVal(objGet(params, "using"));
        const value = strVal(objGet(params, "value"));
        const found = findAll(state, using, value) catch return errResp(alloc, 400, "invalid selector", "selector parse failed");
        if (std.mem.eql(u8, tail, "/elements")) {
            var arr = std.json.Array.init(alloc);
            for (found) |n| {
                var m = std.json.ObjectMap.empty;
                const eid = try state.elementId(n);
                try m.put(alloc, ELEMENT_KEY, .{ .string = eid });
                try m.put(alloc, "ELEMENT", .{ .string = eid });
                try arr.append(.{ .object = m });
            }
            return okResp(alloc, .{ .array = arr });
        }
        if (found.len == 0) return errResp(alloc, 404, "no such element", "Unable to locate element");
        const eid = try state.elementId(found[0]);
        var m = std.json.ObjectMap.empty;
        try m.put(alloc, ELEMENT_KEY, .{ .string = eid });
        try m.put(alloc, "ELEMENT", .{ .string = eid });
        return okResp(alloc, .{ .object = m });
    }
    if (std.mem.startsWith(u8, tail, "/element/")) {
        return handleElement(state, method, tail["/element/".len..], params);
    }
    if (std.mem.eql(u8, tail, "/window") and std.mem.eql(u8, method, "GET")) return okResp(alloc, .{ .string = "main" });
    if (std.mem.eql(u8, tail, "/window/handles") and std.mem.eql(u8, method, "GET")) {
        var arr = std.json.Array.init(alloc);
        try arr.append(.{ .string = "main" });
        return okResp(alloc, .{ .array = arr });
    }
    if (std.mem.eql(u8, tail, "/window") and std.mem.eql(u8, method, "POST")) return nullResp(alloc);
    if (std.mem.eql(u8, tail, "/window/rect")) {
        if (std.mem.eql(u8, method, "POST")) {
            const w = numF(objGet(params, "width"));
            const h = numF(objGet(params, "height"));
            if (w > 0 and h > 0) page.setViewport(@intFromFloat(w), @intFromFloat(h)) catch {};
        } else if (!std.mem.eql(u8, method, "GET")) return errResp(alloc, 405, "unknown method", "endpoint not implemented");
        return windowRect(alloc, page);
    }
    if (std.mem.eql(u8, tail, "/window/maximize") and std.mem.eql(u8, method, "POST")) {
        page.setViewport(1920, 1080) catch {};
        return windowRect(alloc, page);
    }
    if ((std.mem.eql(u8, tail, "/window/minimize") or std.mem.eql(u8, tail, "/window/fullscreen")) and std.mem.eql(u8, method, "POST")) {
        return windowRect(alloc, page);
    }
    if (std.mem.startsWith(u8, tail, "/timeouts")) return nullResp(alloc);
    if (std.mem.eql(u8, tail, "/refresh") and std.mem.eql(u8, method, "POST")) {
        const url = page.url;
        page.goto(url) catch {};
        return nullResp(alloc);
    }
    if ((std.mem.eql(u8, tail, "/back") or std.mem.eql(u8, tail, "/forward")) and std.mem.eql(u8, method, "POST")) return nullResp(alloc);
    if (std.mem.eql(u8, tail, "/screenshot") and std.mem.eql(u8, method, "GET")) {
        const png = page.captureScreenshotPng(alloc, null) catch return errResp(alloc, 500, "unknown error", "screenshot failed");
        const b64_len = std.base64.standard.Encoder.calcSize(png.len);
        const b64 = try alloc.alloc(u8, b64_len);
        _ = std.base64.standard.Encoder.encode(b64, png);
        return okResp(alloc, .{ .string = b64 });
    }
    if (std.mem.eql(u8, tail, "/cookie") and std.mem.eql(u8, method, "GET")) {
        var arr = std.json.Array.init(alloc);
        for (page.ctx.cookies.items) |c| {
            var m = std.json.ObjectMap.empty;
            try m.put(alloc, "name", .{ .string = c.name });
            try m.put(alloc, "value", .{ .string = c.value });
            try m.put(alloc, "path", .{ .string = c.path });
            try m.put(alloc, "domain", .{ .string = c.domain });
            try m.put(alloc, "secure", .{ .bool = c.secure });
            try m.put(alloc, "httpOnly", .{ .bool = c.http_only });
            try arr.append(.{ .object = m });
        }
        return okResp(alloc, .{ .array = arr });
    }
    if (std.mem.eql(u8, tail, "/cookie") and std.mem.eql(u8, method, "POST")) {
        const c = objGet(params, "cookie");
        const name = strVal(objGet(c, "name"));
        if (name.len > 0) {
            const path_v = strVal(objGet(c, "path"));
            try page.ctx.cookies.append(alloc, .{
                .name = name,
                .value = strVal(objGet(c, "value")),
                .domain = strVal(objGet(c, "domain")),
                .path = if (path_v.len > 0) path_v else "/",
                .secure = objGet(c, "secure") == .bool and objGet(c, "secure").bool,
                .http_only = objGet(c, "httpOnly") == .bool and objGet(c, "httpOnly").bool,
            });
        }
        return nullResp(alloc);
    }
    if (std.mem.eql(u8, tail, "/cookie") and std.mem.eql(u8, method, "DELETE")) {
        page.ctx.cookies.clearRetainingCapacity();
        return nullResp(alloc);
    }
    if (std.mem.startsWith(u8, tail, "/cookie/") and std.mem.eql(u8, method, "DELETE")) {
        const name = tail["/cookie/".len..];
        var i: usize = 0;
        while (i < page.ctx.cookies.items.len) {
            if (std.mem.eql(u8, page.ctx.cookies.items[i].name, name)) {
                _ = page.ctx.cookies.orderedRemove(i);
            } else i += 1;
        }
        return nullResp(alloc);
    }
    return errResp(alloc, 405, "unknown method", "endpoint not implemented");
}

fn handleElement(state: *State, method: []const u8, rest: []const u8, params: std.json.Value) !Response {
    const alloc = state.alloc;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const eid = rest[0..slash];
    const tail = rest[slash..];
    const node = state.nodeFor(eid) orelse return errResp(alloc, 404, "stale element reference", "element not found");
    const page = &state.page;
    if (tail.len == 0 and std.mem.eql(u8, method, "GET")) {
        var m = std.json.ObjectMap.empty;
        try m.put(alloc, ELEMENT_KEY, .{ .string = eid });
        return okResp(alloc, .{ .object = m });
    }
    if (std.mem.eql(u8, tail, "/text") and std.mem.eql(u8, method, "GET")) {
        const txt = node.textContent(alloc) catch "";
        const collapsed = collapseWhitespace(alloc, txt) catch txt;
        return okResp(alloc, .{ .string = collapsed });
    }
    if (std.mem.startsWith(u8, tail, "/attribute/") and std.mem.eql(u8, method, "GET")) {
        const attr = tail["/attribute/".len..];
        const e = page.ensureEngine() catch return okResp(alloc, .null);
        _ = js.setProperty(e, .{ .obj = e.global }, "__sleepycat_wd_el", page.wrapNode(node)) catch {};
        const expr = if (std.mem.eql(u8, attr, "value"))
            try std.fmt.allocPrint(alloc, "(() => {{ const el = globalThis.__sleepycat_wd_el; const v = el.value; return v === undefined ? el.getAttribute('value') : String(v); }})()", .{})
        else
            try std.fmt.allocPrint(alloc, "(() => globalThis.__sleepycat_wd_el.getAttribute({s}))()", .{try std.json.Stringify.valueAlloc(alloc, attr, .{})});
        const v = page.eval(expr) catch return okResp(alloc, .{ .null = {} });
        if (v == .str) return okResp(alloc, .{ .string = v.str });
        if (v == .null or v == .undefined) return okResp(alloc, .{ .null = {} });
        const s = js.toStringE(e, v) catch return okResp(alloc, .{ .null = {} });
        return okResp(alloc, .{ .string = s });
    }
    if (std.mem.eql(u8, tail, "/displayed") and std.mem.eql(u8, method, "GET")) {
        return okResp(alloc, .{ .bool = page.isCheckVisible(node) });
    }
    if (std.mem.eql(u8, tail, "/enabled") and std.mem.eql(u8, method, "GET")) {
        return okResp(alloc, .{ .bool = !node.hasAttr("disabled") });
    }
    if (std.mem.eql(u8, tail, "/click") and std.mem.eql(u8, method, "POST")) {
        page.clickNode(node);
        page.pumpWorkers();
        return nullResp(alloc);
    }
    if (std.mem.eql(u8, tail, "/clear") and std.mem.eql(u8, method, "POST")) {
        const e = page.ensureEngine() catch return nullResp(alloc);
        _ = js.setProperty(e, .{ .obj = e.global }, "__sleepycat_wd_el", page.wrapNode(node)) catch {};
        _ = page.eval("(() => { const el = globalThis.__sleepycat_wd_el; el.focus(); if ('value' in el) el.value = ''; el.dispatchEvent(new Event('input', {bubbles:true})); })()") catch {};
        return nullResp(alloc);
    }
    if (std.mem.eql(u8, tail, "/value") and std.mem.eql(u8, method, "POST")) {
        const text = strVal(objGet(params, "text"));
        if (text.len == 0) {
            if (objGet(params, "value") == .array) {
                var sb: std.Io.Writer.Allocating = .init(alloc);
                for (objGet(params, "value").array.items) |it| {
                    if (it == .string) try sb.writer.writeAll(it.string);
                }
                const joined = try sb.toOwnedSlice();
                return setElementValue(state, node, joined);
            }
        }
        return setElementValue(state, node, text);
    }
    if (std.mem.eql(u8, tail, "/rect") and std.mem.eql(u8, method, "GET")) {
        const r = page.nodeRect(node) orelse return okResp(alloc, .{ .object = std.json.ObjectMap.empty });
        var m = std.json.ObjectMap.empty;
        try m.put(alloc, "x", numVal(r.x));
        try m.put(alloc, "y", numVal(r.y));
        try m.put(alloc, "width", numVal(r.w));
        try m.put(alloc, "height", numVal(r.h));
        return okResp(alloc, .{ .object = m });
    }
    if (std.mem.startsWith(u8, tail, "/css/") and std.mem.eql(u8, method, "GET")) {
        const prop = tail["/css/".len..];
        const e = page.ensureEngine() catch return okResp(alloc, .{ .string = "" });
        _ = js.setProperty(e, .{ .obj = e.global }, "__sleepycat_wd_el", page.wrapNode(node)) catch {};
        const expr = try std.fmt.allocPrint(alloc, "(() => {{ const cs = getComputedStyle(globalThis.__sleepycat_wd_el); const v = cs.getPropertyValue({s}) || cs[{s}]; return v === undefined ? '' : String(v); }})()", .{ try std.json.Stringify.valueAlloc(alloc, prop, .{}), try std.json.Stringify.valueAlloc(alloc, prop, .{}) });
        const v = page.eval(expr) catch return okResp(alloc, .{ .string = "" });
        return okResp(alloc, .{ .string = if (v == .str) v.str else "" });
    }
    if (std.mem.eql(u8, tail, "/name") and std.mem.eql(u8, method, "GET")) {
        return okResp(alloc, .{ .string = node.tag });
    }
    if (std.mem.eql(u8, tail, "/selected") and std.mem.eql(u8, method, "GET")) {
        const sel = if (std.ascii.eqlIgnoreCase(node.tag, "option"))
            node.hasAttr("selected")
        else
            node.getAttr("checked") != null;
        return okResp(alloc, .{ .bool = sel });
    }
    if (std.mem.startsWith(u8, tail, "/property/") and std.mem.eql(u8, method, "GET")) {
        const prop = tail["/property/".len..];
        const e = page.ensureEngine() catch return okResp(alloc, .{ .null = {} });
        _ = js.setProperty(e, .{ .obj = e.global }, "__sleepycat_wd_el", page.wrapNode(node)) catch {};
        const expr = try std.fmt.allocPrint(alloc, "(() => {{ const v = globalThis.__sleepycat_wd_el[{s}]; return v === undefined ? null : v; }})()", .{try std.json.Stringify.valueAlloc(alloc, prop, .{})});
        const v = page.eval(expr) catch return okResp(alloc, .{ .null = {} });
        if (v == .str) return okResp(alloc, .{ .string = v.str });
        if (v == .bool) return okResp(alloc, .{ .bool = v.bool });
        if (v == .num) return okResp(alloc, numVal(v.num));
        return okResp(alloc, .{ .null = {} });
    }
    if (std.mem.eql(u8, tail, "/screenshot") and std.mem.eql(u8, method, "GET")) {
        const r = page.nodeRect(node) orelse return errResp(alloc, 500, "unknown error", "element has no rect");
        const png = page.captureScreenshotPng(alloc, render.Clip{ .x = r.x, .y = r.y, .w = r.w, .h = r.h }) catch return errResp(alloc, 500, "unknown error", "element screenshot failed");
        const b64_len = std.base64.standard.Encoder.calcSize(png.len);
        const b64 = try alloc.alloc(u8, b64_len);
        _ = std.base64.standard.Encoder.encode(b64, png);
        return okResp(alloc, .{ .string = b64 });
    }
    return errResp(alloc, 405, "unknown method", "element endpoint not implemented");
}
fn setElementValue(state: *State, node: *dom.Node, text: []const u8) !Response {
    const page = &state.page;
    const e = page.ensureEngine() catch return nullResp(state.alloc);
    _ = js.setProperty(e, .{ .obj = e.global }, "__sleepycat_wd_el", page.wrapNode(node)) catch {};
    const lit = try std.json.Stringify.valueAlloc(state.alloc, text, .{});
    const expr = try std.fmt.allocPrint(state.alloc, "(() => {{ const el = globalThis.__sleepycat_wd_el; el.focus(); el.value = {s}; el.dispatchEvent(new Event('input', {{bubbles:true}})); el.dispatchEvent(new Event('change', {{bubbles:true}})); }})()", .{lit});
    _ = page.eval(expr) catch {};
    return nullResp(state.alloc);
}
fn collapseWhitespace(alloc: std.mem.Allocator, txt: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var last_space = true;
    for (txt) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') {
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
fn w3cArgToJs(state: *State, e: *js.Engine, v: std.json.Value, counter: *u32) ![]const u8 {
    switch (v) {
        .null => return "null",
        .bool => |b| return if (b) "true" else "false",
        .integer => |i| return try std.fmt.allocPrint(state.alloc, "{d}", .{i}),
        .number_string => |s| return s,
        .float => |f| return try std.fmt.allocPrint(state.alloc, "{d}", .{f}),
        .string => |s| return std.json.Stringify.valueAlloc(state.alloc, s, .{}),
        .array => |arr| {
            var sb: std.Io.Writer.Allocating = .init(state.alloc);
            try sb.writer.writeByte('[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try sb.writer.writeAll(", ");
                try sb.writer.writeAll(try w3cArgToJs(state, e, item, counter));
            }
            try sb.writer.writeByte(']');
            return sb.toOwnedSlice();
        },
        .object => |obj| {
            if (obj.get(ELEMENT_KEY)) |eidv| {
                if (eidv == .string) {
                    if (state.nodeFor(eidv.string)) |node| {
                        const gname = try std.fmt.allocPrint(state.alloc, "__sleepycat_wd_arg{d}", .{counter.*});
                        counter.* += 1;
                        _ = js.setProperty(e, .{ .obj = e.global }, gname, state.page.wrapNode(node)) catch {};
                        return try std.fmt.allocPrint(state.alloc, "globalThis.{s}", .{gname});
                    }
                }
            }
            var sb: std.Io.Writer.Allocating = .init(state.alloc);
            try sb.writer.writeByte('{');
            var first = true;
            var it = obj.iterator();
            while (it.next()) |kv| {
                if (!first) try sb.writer.writeAll(", ");
                first = false;
                try sb.writer.writeAll(try std.json.Stringify.valueAlloc(state.alloc, kv.key_ptr.*, .{}));
                try sb.writer.writeAll(": ");
                try sb.writer.writeAll(try w3cArgToJs(state, e, kv.value_ptr.*, counter));
            }
            try sb.writer.writeByte('}');
            return sb.toOwnedSlice();
        },
    }
}
fn valueToJson(state: *State, e: *js.Engine, v: js.Value, depth: usize) std.json.Value {
    if (depth > 6) return .{ .null = {} };
    return switch (v) {
        .undefined => .{ .null = {} },
        .null => .{ .null = {} },
        .bool => |b| .{ .bool = b },
        .num => |n| numVal(n),
        .str => |s| .{ .string = s },
        .obj => |o| blk: {
            if (page_mod.nodeOfValue(v)) |node| {
                var m = std.json.ObjectMap.empty;
                const eid = state.elementId(node) catch break :blk .{ .null = {} };
                m.put(state.alloc, ELEMENT_KEY, .{ .string = eid }) catch {};
                m.put(state.alloc, "ELEMENT", .{ .string = eid }) catch {};
                break :blk .{ .object = m };
            }
            if (o.items) |items| {
                var arr = std.json.Array.init(state.alloc);
                for (items.items) |it| arr.append(valueToJson(state, e, it, depth + 1)) catch {};
                break :blk .{ .array = arr };
            }
            if (o.func != null) break :blk .{ .null = {} };
            var m = std.json.ObjectMap.empty;
            const keys = js.ownKeys(e, v) catch &.{} ;
            for (keys) |k| {
                const pv = js.getProperty(e, v, k) catch continue;
                m.put(state.alloc, k, valueToJson(state, e, pv, depth + 1)) catch {};
            }
            break :blk .{ .object = m };
        },
    };
}
fn handleExecute(state: *State, params: std.json.Value, is_async: bool) !Response {
    const alloc = state.alloc;
    const page = &state.page;
    const e = page.ensureEngine() catch return errResp(alloc, 500, "unknown error", "engine unavailable");
    const script = strVal(objGet(params, "script"));
    const args_v = objGet(params, "args");
    var counter: u32 = 0;
    var args_src: std.ArrayList(u8) = .empty;
    defer args_src.deinit(alloc);
    try args_src.append(alloc, '[');
    if (args_v == .array) {
        for (args_v.array.items, 0..) |item, i| {
            if (i > 0) try args_src.append(alloc, ',');
            try args_src.appendSlice(alloc, try w3cArgToJs(state, e, item, &counter));
        }
    }
    try args_src.append(alloc, ']');
    const expr = if (!is_async)
        try std.fmt.allocPrint(alloc, "(() => {{ const arguments = {s}; return (function() {{{s}}}).apply(null, arguments); }})()", .{ args_src.items, script })
    else
        try std.fmt.allocPrint(alloc, "(() => {{ const arguments = {s}; return new Promise((resolve) => {{ (function() {{{s}}}).apply(null, [...arguments, (result) => resolve(result === undefined ? null : result)]); }}); }})()", .{ args_src.items, script });
    var result = page.eval(expr) catch |err| {
        if (err == error.Throw) {
            const msg = js.toStringE(e, e.throw_value) catch "script error";
            return errResp(alloc, 500, "javascript error", msg);
        }
        return errResp(alloc, 500, "unknown error", @errorName(err));
    };
    if (result == .obj and std.mem.eql(u8, result.obj.kind_tag, "Promise")) {
        page.runUntilIdle(3000);
        if (result.obj.promise_state == .fulfilled) {
            result = result.obj.promise_value;
        } else if (result.obj.promise_state == .rejected) {
            const msg = js.toStringE(e, result.obj.promise_value) catch "script error";
            return errResp(alloc, 500, "javascript error", msg);
        }
    }
    return okResp(alloc, valueToJson(state, e, result, 0));
}
fn findAll(state: *State, using: []const u8, value: []const u8) ![]*dom.Node {
    const doc = state.page.doc orelse return try state.alloc.alloc(*dom.Node, 0);
    var out: std.ArrayList(*dom.Node) = .empty;
    errdefer out.deinit(state.alloc);
    if (std.mem.eql(u8, using, "css selector")) {
        const all = try dom.querySelectorAll(state.alloc, doc, value);
        return all;
    }
    if (std.mem.eql(u8, using, "xpath")) {
        try xpathFind(state.alloc, doc, value, &out);
        return try out.toOwnedSlice(state.alloc);
    }
    var stack: std.ArrayList(*dom.Node) = .empty;
    defer stack.deinit(state.alloc);
    try stack.append(state.alloc, doc);
    while (stack.items.len > 0) {
        const n = stack.orderedRemove(0);
        if (n.kind == .element) {
            const match = blk: {
                if (std.mem.eql(u8, using, "id")) break :blk std.mem.eql(u8, n.getAttr("id") orelse "", value);
                if (std.mem.eql(u8, using, "class name")) {
                    const cls = n.getAttr("class") orelse "";
                    var tok = std.mem.tokenizeAny(u8, cls, " \t");
                    var found = false;
                    while (tok.next()) |t| if (std.mem.eql(u8, t, value)) {
                        found = true;
                    };
                    break :blk found;
                }
                if (std.mem.eql(u8, using, "tag name")) break :blk std.ascii.eqlIgnoreCase(n.tag, value);
                if (std.mem.eql(u8, using, "name")) break :blk std.mem.eql(u8, n.getAttr("name") orelse "", value);
                if (std.mem.eql(u8, using, "link text") or std.mem.eql(u8, using, "partial link text")) {
                    if (!std.mem.eql(u8, n.tag, "a")) break :blk false;
                    const txt = collapseWhitespace(state.alloc, n.textContent(state.alloc) catch "") catch "";
                    break :blk if (std.mem.eql(u8, using, "link text")) std.mem.eql(u8, txt, value) else std.mem.indexOf(u8, txt, value) != null;
                }
                break :blk false;
            };
            if (match) try out.append(state.alloc, n);
        }
        for (n.children.items) |c| try stack.append(state.alloc, c);
    }
    return out.toOwnedSlice(state.alloc);
}
fn xpathFind(alloc: std.mem.Allocator, doc: *dom.Node, xp: []const u8, out: *std.ArrayList(*dom.Node)) !void {
    var s = std.mem.trim(u8, xp, " ");
    if (std.mem.startsWith(u8, s, ".//")) s = s[3..];
    if (!std.mem.startsWith(u8, s, "//") and !std.mem.startsWith(u8, s, "/")) return error.InvalidSelector;
    const descendant = std.mem.startsWith(u8, s, "//");
    var rest = if (descendant) s[2..] else s[1..];
    var idx: ?usize = null;
    var tag: []const u8 = rest;
    var pred_attr: ?[]const u8 = null;
    var pred_val: ?[]const u8 = null;
    var pred_contains = false;
    var pred_text = false;
    if (std.mem.indexOfScalar(u8, rest, '[')) |bi| {
        tag = rest[0..bi];
        const close = std.mem.indexOfScalar(u8, rest, ']') orelse return error.InvalidSelector;
        const pred = std.mem.trim(u8, rest[bi + 1 .. close], " ");
        rest = rest[close + 1 ..];
        if (std.mem.startsWith(u8, pred, "@")) {
            const eq = std.mem.indexOfScalar(u8, pred, '=') orelse return error.InvalidSelector;
            pred_attr = std.mem.trim(u8, pred[1..eq], " ");
            pred_val = std.mem.trim(u8, std.mem.trim(u8, pred[eq + 1 ..], " "), "'\"");
        } else if (std.mem.startsWith(u8, pred, "contains(")) {
            pred_contains = true;
            const inner = pred["contains(".len .. pred.len - 1];
            const comma = std.mem.indexOfScalar(u8, inner, ',') orelse return error.InvalidSelector;
            const lhs = std.mem.trim(u8, inner[0..comma], " ");
            pred_val = std.mem.trim(u8, std.mem.trim(u8, inner[comma + 1 ..], " "), "'\"");
            if (std.mem.eql(u8, lhs, ".")) {
                pred_text = true;
            } else if (lhs.len > 0 and lhs[0] == '@') {
                pred_attr = lhs[1..];
            } else return error.InvalidSelector;
        } else if (std.mem.startsWith(u8, pred, "text()")) {
            const eq = std.mem.indexOfScalar(u8, pred, '=') orelse return error.InvalidSelector;
            pred_text = true;
            pred_val = std.mem.trim(u8, std.mem.trim(u8, pred[eq + 1 ..], " "), "'\"");
        } else {
            idx = std.fmt.parseInt(usize, pred, 10) catch return error.InvalidSelector;
            idx = idx.? - 1;
        }
    }
    if (rest.len > 0 and descendant) return error.InvalidSelector;
    var matches: std.ArrayList(*dom.Node) = .empty;
    defer matches.deinit(alloc);
    var stack: std.ArrayList(*dom.Node) = .empty;
    defer stack.deinit(alloc);
    if (descendant) {
        try stack.append(alloc, doc);
        while (stack.items.len > 0) {
            const n = stack.orderedRemove(0);
            if (n.kind == .element and (std.mem.eql(u8, tag, "*") or std.ascii.eqlIgnoreCase(n.tag, tag))) {
                var ok = true;
                if (pred_attr) |pa| {
                    const av = n.getAttr(pa) orelse "";
                    ok = if (pred_contains) std.mem.indexOf(u8, av, pred_val.?) != null else std.mem.eql(u8, av, pred_val.?);
                } else if (pred_text) {
                    const tv = collapseWhitespace(alloc, n.textContent(alloc) catch "") catch "";
                    ok = if (pred_contains) std.mem.indexOf(u8, tv, pred_val.?) != null else std.mem.eql(u8, tv, pred_val.?);
                }
                if (ok) try matches.append(alloc, n);
            }
            for (n.children.items) |c| try stack.append(alloc, c);
        }
    } else {
        var step_list: std.ArrayList([]const u8) = .empty;
        defer step_list.deinit(alloc);
        var steps = std.mem.splitScalar(u8, rest, '/');
        while (steps.next()) |step| {
            if (step.len > 0) try step_list.append(alloc, step);
        }
        var cur = doc;
        var si: usize = 0;
        while (si < step_list.items.len) : (si += 1) {
            const step = step_list.items[si];
            var stag = step;
            var sidx: ?usize = null;
            if (std.mem.indexOfScalar(u8, step, '[')) |bi| {
                stag = step[0..bi];
                const close = std.mem.indexOfScalar(u8, step, ']') orelse return error.InvalidSelector;
                const inside = step[bi + 1 .. close];
                sidx = (std.fmt.parseInt(usize, inside, 10) catch return error.InvalidSelector) - 1;
            }
            var candidates: std.ArrayList(*dom.Node) = .empty;
            defer candidates.deinit(alloc);
            for (cur.children.items) |c| {
                if (c.kind == .element and (std.mem.eql(u8, stag, "*") or std.ascii.eqlIgnoreCase(c.tag, stag))) try candidates.append(alloc, c);
            }
            if (candidates.items.len == 0) break;
            if (sidx) |ix| {
                if (ix >= candidates.items.len) break;
                cur = candidates.items[ix];
            } else {
                cur = candidates.items[0];
            }
            if (si == step_list.items.len - 1) try matches.append(alloc, cur);
        }
    }
    if (idx) |ii| {
        if (ii < matches.items.len) try out.append(alloc, matches.items[ii]);
        return;
    }
    for (matches.items) |m| try out.append(alloc, m);
}

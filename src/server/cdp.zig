const std = @import("std");
const dom = @import("../dom/dom.zig");
const js = @import("../js/engine.zig");
const page_mod = @import("../browser/page.zig");
const render_mod = @import("../render/render.zig");

pub var adopted_page: ?*page_mod.Page = null;
pub var adopted_ctx: ?*page_mod.Context = null;

pub fn setAdopted(page: *page_mod.Page, ctx: *page_mod.Context) void {
    adopted_page = page;
    adopted_ctx = ctx;
}

const TargetPage = struct {
    page: *page_mod.Page,
    session_id: []const u8,
    target_id: []const u8,
    target_num: u64,
    announced: bool = false,
};
const State = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    writer: *std.Io.Writer,
    ctx: *page_mod.Context,
    page: *page_mod.Page,
    active: *TargetPage,
    by_target: std.StringHashMap(*TargetPage),
    by_session: std.StringHashMap(*TargetPage),
    contexts: std.StringHashMap(*page_mod.Context),
    next_target_num: u64 = 2,
    next_context_num: u64 = 2,
    node_ids: std.AutoHashMap(*dom.Node, u64),
    id_nodes: std.AutoHashMap(u64, *dom.Node),
    obj_values: std.AutoHashMap(usize, js.Value),
    next_node_id: u64 = 1,
    loader_counter: u64 = 1,
    attached: bool = false,
    adopted: bool = false,
    waiting_debugger: bool = false,
    closed: bool = false,
    current_session: []const u8 = "",
    session_id: []const u8 = "sess-1",
    log_enabled: bool = false,
    auto_attach_enabled: bool = false,

    fn registerNode(self: *State, node: *dom.Node) u64 {
        if (self.node_ids.get(node)) |id| return id;
        const id = self.next_node_id;
        self.next_node_id += 1;
        self.node_ids.put(node, id) catch {};
        self.id_nodes.put(id, node) catch {};
        return id;
    }
    fn resetNodes(self: *State) void {
        self.node_ids.clearRetainingCapacity();
        self.id_nodes.clearRetainingCapacity();
    }
};

const ConnCtx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,
    port: u16,
    closed: *std.atomic.Value(bool),
};
fn connThread(ctx: *ConnCtx) void {
    const closed = handleConnection(ctx.gpa, ctx.io, ctx.stream) catch false;
    ctx.stream.socket.close(ctx.io);
    if (closed) {
        ctx.closed.store(true, .seq_cst);
        const addr = std.Io.net.IpAddress.parse("127.0.0.1", ctx.port) catch {
            ctx.gpa.destroy(ctx);
            return;
        };
        const wake = addr.connect(ctx.io, .{ .mode = .stream }) catch {
            ctx.gpa.destroy(ctx);
            return;
        };
        wake.socket.close(ctx.io);
    }
    ctx.gpa.destroy(ctx);
}
pub fn serve(gpa: std.mem.Allocator, io: std.Io, port: u16) !void {
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    var server = try addr.listen(io, .{});
    var closed_flag = std.atomic.Value(bool).init(false);
    std.debug.print("sleepycat serve listening on ws://127.0.0.1:{d}\n", .{port});
    while (true) {
        const stream = server.accept(io) catch {
            if (closed_flag.load(.seq_cst)) break;
            continue;
        };
        if (closed_flag.load(.seq_cst)) {
            stream.socket.close(io);
            break;
        }
        const ctx = gpa.create(ConnCtx) catch {
            stream.socket.close(io);
            continue;
        };
        ctx.* = .{ .gpa = gpa, .io = io, .stream = stream, .port = port, .closed = &closed_flag };
        const thread = std.Thread.spawn(.{}, connThread, .{ctx}) catch {
            stream.socket.close(io);
            gpa.destroy(ctx);
            continue;
        };
        thread.detach();
    }
    server.socket.close(io);
}

fn readHttpHead(reader: *std.Io.Reader, alloc: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    while (out.items.len < 65536) {
        const b = reader.takeByte() catch return error.EndOfStream;
        try out.append(alloc, b);
        if (out.items.len >= 4 and std.mem.eql(u8, out.items[out.items.len - 4 ..], "\r\n\r\n")) break;
    }
    return out.toOwnedSlice(alloc);
}
fn headerValue(head: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, head, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " ");
        if (std.ascii.eqlIgnoreCase(key, name)) {
            return std.mem.trim(u8, line[colon + 1 ..], " ");
        }
    }
    return null;
}
fn firstLine(head: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, head, '\n') orelse head.len;
    return std.mem.trimEnd(u8, head[0..end], "\r");
}
fn writeAll(io_writer: *std.Io.Writer, data: []const u8) void {
    io_writer.writeAll(data) catch {};
    io_writer.flush() catch {};
}
fn handleConnection(gpa: std.mem.Allocator, io: std.Io, stream: std.Io.net.Stream) !bool {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    var read_buf: [16384]u8 = undefined;
    var write_buf: [16384]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var writer = stream.writer(io, &write_buf);
    const head = readHttpHead(&reader.interface, alloc) catch return false;
    const line = firstLine(head);
    var parts = std.mem.tokenizeAny(u8, line, " ");
    _ = parts.next();
    const path = parts.next() orelse "/";
    const is_upgrade = headerValue(head, "sec-websocket-key") != null;
    if (!is_upgrade) {
        if (std.mem.startsWith(u8, path, "/json/version")) {
            const ctx_probe = try page_mod.Context.init(alloc, io);
            const body = try std.json.Stringify.valueAlloc(alloc, .{
                .Browser = "Sleepycat/0.1.0",
                .@"Protocol-Version" = "1.3",
                .@"User-Agent" = ctx_probe.user_agent,
                .@"V8-Version" = "",
                .@"WebKit-Version" = "537.36",
                .webSocketDebuggerUrl = try std.fmt.allocPrint(alloc, "ws://{s}/devtools/browser/sleepycat-1", .{headerValue(head, "host") orelse "127.0.0.1:9222"}),
            }, .{});
            const resp = try std.fmt.allocPrint(alloc, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
            writeAll(&writer.interface, resp);
            return false;
        }
        if (std.mem.startsWith(u8, path, "/json/list")) {
            writeAll(&writer.interface, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n[]");
            return false;
        }
        writeAll(&writer.interface, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        return false;
    }
    const key = headerValue(head, "sec-websocket-key") orelse return false;
    const accept_src = try std.mem.concat(alloc, u8, &.{ key, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11" });
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(accept_src, &digest, .{});
    const accept_len = std.base64.standard.Encoder.calcSize(digest.len);
    const accept_dest = try alloc.alloc(u8, accept_len);
    const accept = std.base64.standard.Encoder.encode(accept_dest, &digest);
    const resp_head = try std.fmt.allocPrint(alloc, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{accept});
    writeAll(&writer.interface, resp_head);

    const state = try alloc.create(State);
    const is_adopted = adopted_page != null and adopted_ctx != null;
    const ctx_ptr = if (is_adopted) adopted_ctx.? else blk: {
        const c = try alloc.create(page_mod.Context);
        c.* = try page_mod.Context.init(alloc, io);
        break :blk c;
    };
    const pg = if (is_adopted) adopted_page.? else blk: {
        const p = try alloc.create(page_mod.Page);
        p.* = try page_mod.Page.init(alloc, ctx_ptr, "about:blank");
        break :blk p;
    };
    const tp = try alloc.create(TargetPage);
    tp.* = .{
        .page = pg,
        .session_id = "sess-1",
        .target_id = "sleepycat-target-1",
        .target_num = 1,
    };
    state.* = .{
        .alloc = alloc,
        .io = io,
        .writer = &writer.interface,
        .ctx = ctx_ptr,
        .adopted = is_adopted,
        .page = tp.page,
        .active = tp,
        .by_target = std.StringHashMap(*TargetPage).init(alloc),
        .by_session = std.StringHashMap(*TargetPage).init(alloc),
        .contexts = std.StringHashMap(*page_mod.Context).init(alloc),
        .node_ids = std.AutoHashMap(*dom.Node, u64).init(alloc),
        .id_nodes = std.AutoHashMap(u64, *dom.Node).init(alloc),
        .obj_values = std.AutoHashMap(usize, js.Value).init(alloc),
    };
    try state.by_target.put(tp.target_id, tp);
    try state.by_session.put(tp.session_id, tp);
    try state.contexts.put("sleepycat-ctx-1", ctx_ptr);
    if (std.c.getenv("SLEEPYCAT_CDP_LOG")) |_| state.log_enabled = true;
    _ = try state.page.ensureEngine();
    return wsLoop(state, &reader.interface);
}
fn sendFrame(state: *State, opcode: u8, payload: []const u8) void {
    var hdr: std.ArrayList(u8) = .empty;
    defer hdr.deinit(state.alloc);
    hdr.append(state.alloc, 0x80 | opcode) catch {};
    if (payload.len < 126) {
        hdr.append(state.alloc, @intCast(payload.len)) catch {};
    } else if (payload.len < 65536) {
        hdr.append(state.alloc, 126) catch {};
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, @intCast(payload.len), .big);
        hdr.appendSlice(state.alloc, &b) catch {};
    } else {
        hdr.append(state.alloc, 127) catch {};
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, @intCast(payload.len), .big);
        hdr.appendSlice(state.alloc, &b) catch {};
    }
    state.writer.writeAll(hdr.items) catch {};
    state.writer.writeAll(payload) catch {};
    state.writer.flush() catch {};
}
fn sendJson(state: *State, value: anytype) void {
    const payload = std.json.Stringify.valueAlloc(state.alloc, value, .{}) catch return;
    if (state.log_enabled) std.debug.print("cdp >> send len={d}\n", .{payload.len});
    sendFrame(state, 1, payload);
}
fn sendResult(state: *State, id: std.json.Value, result: anytype) void {
    if (state.current_session.len > 0) {
        sendJson(state, .{ .id = id, .result = result, .sessionId = state.current_session });
    } else {
        sendJson(state, .{ .id = id, .result = result });
    }
}
fn sendResultValue(state: *State, id: std.json.Value, result: std.json.Value) void {
    var inner = std.json.ObjectMap.empty;
    inner.put(state.alloc, "result", result) catch {};
    var m = std.json.ObjectMap.empty;
    m.put(state.alloc, "id", id) catch {};
    m.put(state.alloc, "result", .{ .object = inner }) catch {};
    if (state.current_session.len > 0) m.put(state.alloc, "sessionId", .{ .string = state.current_session }) catch {};
    sendJson(state, std.json.Value{ .object = m });
}
fn sendExceptionResult(state: *State, id: std.json.Value, thrown_str: []const u8) void {
    var exc_map = std.json.ObjectMap.empty;
    exc_map.put(state.alloc, "type", .{ .string = "object" }) catch {};
    exc_map.put(state.alloc, "subtype", .{ .string = "error" }) catch {};
    exc_map.put(state.alloc, "className", .{ .string = "Error" }) catch {};
    exc_map.put(state.alloc, "description", .{ .string = thrown_str }) catch {};
    var details = std.json.ObjectMap.empty;
    details.put(state.alloc, "exceptionId", .{ .integer = 1 }) catch {};
    details.put(state.alloc, "text", .{ .string = "Uncaught" }) catch {};
    details.put(state.alloc, "lineNumber", .{ .integer = 0 }) catch {};
    details.put(state.alloc, "columnNumber", .{ .integer = 0 }) catch {};
    details.put(state.alloc, "exception", .{ .object = exc_map }) catch {};
    var resp = std.json.ObjectMap.empty;
    resp.put(state.alloc, "id", id) catch {};
    resp.put(state.alloc, "result", .{ .object = exc_map }) catch {};
    resp.put(state.alloc, "exceptionDetails", .{ .object = details }) catch {};
    if (state.current_session.len > 0) resp.put(state.alloc, "sessionId", .{ .string = state.current_session }) catch {};
    sendJson(state, std.json.Value{ .object = resp });
}
fn sendError(state: *State, id: std.json.Value, code: i64, message: []const u8) void {
    if (state.current_session.len > 0) {
        sendJson(state, .{ .id = id, .@"error" = .{ .code = code, .message = message }, .sessionId = state.current_session });
    } else {
        sendJson(state, .{ .id = id, .@"error" = .{ .code = code, .message = message } });
    }
}
fn sendEvent(state: *State, method: []const u8, params: anytype) void {
    if (state.log_enabled) std.debug.print("cdp >> event {s} session={s}\n", .{ method, state.session_id });
    if (state.attached) {
        sendJson(state, .{ .method = method, .params = params, .sessionId = state.session_id });
    } else {
        sendJson(state, .{ .method = method, .params = params });
    }
}
fn sendBrowserEvent(state: *State, method: []const u8, params: anytype) void {
    sendJson(state, .{ .method = method, .params = params });
}
const Frame = struct { opcode: u8, payload: []const u8, fin: bool };
fn readFrame(reader: *std.Io.Reader, alloc: std.mem.Allocator) !?Frame {
    const b0 = reader.takeByte() catch return null;
    const b1 = reader.takeByte() catch return null;
    const fin = b0 & 0x80 != 0;
    const opcode = b0 & 0x0F;
    const masked = b1 & 0x80 != 0;
    var len: u64 = b1 & 0x7F;
    if (len == 126) {
        const ext = reader.takeArray(2) catch return null;
        len = std.mem.readInt(u16, ext, .big);
    } else if (len == 127) {
        const ext = reader.takeArray(8) catch return null;
        len = std.mem.readInt(u64, ext, .big);
    }
    var mask_key: [4]u8 = .{ 0, 0, 0, 0 };
    if (masked) {
        const mk = reader.takeArray(4) catch return null;
        mask_key = mk.*;
    }
    if (len > 64 * 1024 * 1024) return null;
    const payload = try alloc.alloc(u8, @intCast(len));
    if (len > 0) reader.readSliceAll(payload) catch return null;
    if (masked) {
        for (payload, 0..) |*b, i| b.* ^= mask_key[i % 4];
    }
    return .{ .opcode = opcode, .payload = payload, .fin = fin };
}
fn wsLoop(state: *State, reader: *std.Io.Reader) !bool {
    var fragments: std.ArrayList(u8) = .empty;
    defer fragments.deinit(state.alloc);
    while (true) {
        const frame = (try readFrame(reader, state.alloc)) orelse return false;
        if (frame.opcode == 9) {
            sendFrame(state, 10, frame.payload);
            continue;
        }
        if (frame.opcode == 8) return state.closed;
        if (frame.opcode == 0 or frame.opcode == 1 or frame.opcode == 2) {
            try fragments.appendSlice(state.alloc, frame.payload);
            if (!frame.fin) continue;
            const text = try fragments.toOwnedSlice(state.alloc);
            fragments.clearRetainingCapacity();
            if (text.len == 0) continue;
            dispatchMessage(state, text);
            if (state.closed) return true;
        }
    }
}
fn jsonArray(state: *State, items: []const std.json.Value) !std.json.Value {
    var a = std.json.Array.init(state.alloc);
    for (items) |it| try a.append(it);
    return .{ .array = a };
}
fn numVal(f: f64) std.json.Value {
    if (f == @floor(f) and f >= -9.0e15 and f <= 9.0e15) return .{ .integer = @intFromFloat(f) };
    return .{ .float = f };
}
fn quadValOrNull(state: *State, x: f64, y: f64, w: f64, h: f64) std.json.Value {
    return quadVal(state, x, y, w, h) catch .null;
}
fn quadVal(state: *State, x: f64, y: f64, w: f64, h: f64) !std.json.Value {
    const pts = [_]f64{ x, y, x + w, y, x + w, y + h, x, y + h };
    var items: [8]std.json.Value = undefined;
    for (pts, 0..) |p, i| items[i] = numVal(p);
    return jsonArray(state, &items);
}
fn objGet(v: std.json.Value, name: []const u8) std.json.Value {
    if (v != .object) return .{ .null = {} };
    return v.object.get(name) orelse .{ .null = {} };
}
fn paramStr(params: std.json.Value, name: []const u8) []const u8 {
    const v = objGet(params, name);
    if (v == .string) return v.string;
    return "";
}
fn paramNum(params: std.json.Value, name: []const u8) f64 {
    const v = objGet(params, name);
    if (v == .integer) return @floatFromInt(v.integer);
    if (v == .float) return v.float;
    return 0;
}
fn paramNodeId(params: std.json.Value) u64 {
    const nid = objGet(params, "nodeId");
    if (nid == .integer) return @intCast(nid.integer);
    const bid = objGet(params, "backendNodeId");
    if (bid == .integer) return @intCast(bid.integer);
    const oid = paramStr(params, "objectId");
    if (std.mem.startsWith(u8, oid, "node-")) return std.fmt.parseInt(u64, oid[5..], 10) catch 0;
    return 0;
}
fn paramBool(params: std.json.Value, name: []const u8) bool {
    const v = objGet(params, name);
    return v == .bool and v.bool;
}
fn dispatchMessage(state: *State, text: []const u8) void {
    const parsed = std.json.parseFromSlice(std.json.Value, state.alloc, text, .{}) catch return;
    const msg = parsed.value;
    const method = paramStr(msg, "method");
    const params = objGet(msg, "params");
    const id = objGet(msg, "id");
    const sid = paramStr(msg, "sessionId");
    if (sid.len > 0) {
        if (state.by_session.get(sid)) |tp| {
            state.active = tp;
            state.page = tp.page;
            state.session_id = tp.session_id;
        }
    }
    state.current_session = sid;
    if (state.log_enabled) std.debug.print("cdp << {s} session={s}\n", .{ method, state.current_session });
    handleMethod(state, id, method, params);
    if (state.page.binding_calls.items.len > 0) {
        var calls = state.page.binding_calls;
        state.page.binding_calls = .empty;
        for (calls.items) |c| {
            sendEvent(state, "Runtime.bindingCalled", .{ .name = c.name, .payload = c.payload, .executionContextId = 2 });
        }
        calls.deinit(state.page.alloc);
    }
    state.current_session = "";
}
fn targetInfoJson(state: *State) !std.json.Value {
    var m = std.json.ObjectMap.empty;
    try m.put(state.alloc, "targetId", .{ .string = state.active.target_id });
    try m.put(state.alloc, "type", .{ .string = "page" });
    try m.put(state.alloc, "title", .{ .string = "" });
    try m.put(state.alloc, "url", .{ .string = state.page.url });
    try m.put(state.alloc, "attached", .{ .bool = state.attached });
    try m.put(state.alloc, "browserContextId", .{ .string = "sleepycat-ctx-1" });
    try m.put(state.alloc, "canAccessOpener", .{ .bool = false });
    return .{ .object = m };
}
fn frameInfoJson(state: *State) !std.json.Value {
    var m = std.json.ObjectMap.empty;
    try m.put(state.alloc, "id", .{ .string = "sleepycat-frame-1" });
    try m.put(state.alloc, "loaderId", .{ .string = try std.fmt.allocPrint(state.alloc, "{d}", .{state.loader_counter}) });
    try m.put(state.alloc, "url", .{ .string = state.page.url });
    try m.put(state.alloc, "securityOrigin", .{ .string = page_mod.originOf(state.page.url) });
    try m.put(state.alloc, "mimeType", .{ .string = "text/html" });
    try m.put(state.alloc, "unreachableSecurityOrigin", .{ .bool = false });
    return .{ .object = m };
}
fn sendExecutionContextCreated(state: *State) void {
    const ctx_json = blk: {
        var cm = std.json.ObjectMap.empty;
        cm.put(state.alloc, "id", .{ .integer = 1 }) catch {};
        cm.put(state.alloc, "origin", .{ .string = page_mod.originOf(state.page.url) }) catch {};
        cm.put(state.alloc, "name", .{ .string = "" }) catch {};
        var aux = std.json.ObjectMap.empty;
        aux.put(state.alloc, "isDefault", .{ .bool = true }) catch {};
        aux.put(state.alloc, "type", .{ .string = "default" }) catch {};
        aux.put(state.alloc, "frameId", .{ .string = "sleepycat-frame-1" }) catch {};
        cm.put(state.alloc, "auxData", .{ .object = aux }) catch {};
        break :blk std.json.Value{ .object = cm };
    };
    sendEvent(state, "Runtime.executionContextCreated", .{ .context = ctx_json });
}
fn announceAttached(state: *State) void {
    if (state.active.announced) return;
    state.active.announced = true;
    const ti = targetInfoJson(state) catch return;
    sendBrowserEvent(state, "Target.attachedToTarget", .{
        .sessionId = state.session_id,
        .targetInfo = ti,
        .waitingForDebugger = state.waiting_debugger,
    });
}
fn handleMethod(state: *State, id: std.json.Value, method: []const u8, params: std.json.Value) void {
    if (state.adopted) {
        page_mod.guiLock();
        defer page_mod.guiUnlock();
        handleMethodInner(state, id, method, params);
        page_mod.gui_dirty.store(true, .seq_cst);
        return;
    }
    handleMethodInner(state, id, method, params);
}

fn handleMethodInner(state: *State, id: std.json.Value, method: []const u8, params: std.json.Value) void {
    const eql = std.mem.eql;
    if (eql(u8, method, "Browser.getVersion")) {
        sendResult(state, id, .{
            .protocolVersion = "1.3",
            .product = "Sleepycat/0.1.0",
            .revision = "",
            .userAgent = state.ctx.user_agent,
            .jsVersion = "SleepycatJS/0.1",
        });
        return;
    }
    if (eql(u8, method, "Browser.getWindowForTarget") or eql(u8, method, "Browser.getWindowBounds")) {
        sendResult(state, id, .{
            .windowId = 1,
            .bounds = .{ .left = 0, .top = 0, .width = state.page.viewport_w, .height = state.page.viewport_h, .windowState = "normal" },
        });
        return;
    }
    if (eql(u8, method, "Browser.setWindowBounds")) {
        sendResult(state, id, .{});
        return;
    }
    if (eql(u8, method, "Browser.close")) {
        sendResult(state, id, .{});
        state.closed = true;
        return;
    }
    if (eql(u8, method, "Browser.setDownloadBehavior") or eql(u8, method, "Browser.ignoreInputEvents")) {
        sendResult(state, id, .{});
        return;
    }
    if (eql(u8, method, "Target.setDiscoverTargets")) {
        sendResult(state, id, .{});
        return;
    }
    if (eql(u8, method, "Target.setAutoAttach")) {
        state.attached = true;
        state.auto_attach_enabled = paramBool(params, "autoAttach");
        state.waiting_debugger = paramBool(params, "waitForDebuggerOnStart");
        sendResult(state, id, .{});
        if (state.auto_attach_enabled) announceAttached(state);
        return;
    }
    if (eql(u8, method, "Target.getBrowserContexts")) {
        sendResult(state, id, .{ .browserContextIds = .{"sleepycat-ctx-1"} });
        return;
    }
    if (eql(u8, method, "Target.createBrowserContext")) {
        const cnum = state.next_context_num;
        state.next_context_num += 1;
        const cid = std.fmt.allocPrint(state.alloc, "sleepycat-ctx-{d}", .{cnum}) catch {
            sendError(state, id, -32000, "out of memory");
            return;
        };
        const nctx = state.alloc.create(page_mod.Context) catch {
            sendError(state, id, -32000, "out of memory");
            return;
        };
        nctx.* = page_mod.Context.init(state.alloc, state.io) catch {
            sendError(state, id, -32000, "out of memory");
            return;
        };
        state.contexts.put(cid, nctx) catch {};
        sendResult(state, id, .{ .browserContextId = cid });
        return;
    }
    if (eql(u8, method, "Target.disposeBrowserContext")) {
        sendResult(state, id, .{ .success = true });
        return;
    }
    if (eql(u8, method, "Target.createTarget")) {
        const url = paramStr(params, "url");
        if (state.adopted) {
            if (state.by_session.get("sess-1")) |init_tp| {
                state.active = init_tp;
                state.page = init_tp.page;
                state.session_id = "sess-1";
            }
            if (url.len > 0 and !eql(u8, url, "about:blank")) {
                state.page.goto(url) catch |err| {
                    sendError(state, id, -32000, @errorName(err));
                    return;
                };
            }
            sendResult(state, id, .{ .targetId = state.active.target_id });
            return;
        }
        const bcid = paramStr(params, "browserContextId");
        const ctx_use: *page_mod.Context = if (bcid.len > 0) (state.contexts.get(bcid) orelse state.ctx) else state.ctx;
        const num = state.next_target_num;
        state.next_target_num += 1;
        const tid = std.fmt.allocPrint(state.alloc, "sleepycat-target-{d}", .{num}) catch {
            sendError(state, id, -32000, "out of memory");
            return;
        };
        const sid = std.fmt.allocPrint(state.alloc, "sess-{d}", .{num}) catch {
            sendError(state, id, -32000, "out of memory");
            return;
        };
        const tp = state.alloc.create(TargetPage) catch {
            sendError(state, id, -32000, "out of memory");
            return;
        };
        const new_page = state.alloc.create(page_mod.Page) catch {
            sendError(state, id, -32000, "out of memory");
            return;
        };
        new_page.* = page_mod.Page.init(state.alloc, ctx_use, "about:blank") catch {
            sendError(state, id, -32000, "out of memory");
            return;
        };
        tp.* = .{
            .page = new_page,
            .session_id = sid,
            .target_id = tid,
            .target_num = num,
        };
        state.by_target.put(tid, tp) catch {};
        state.by_session.put(sid, tp) catch {};
        state.active = tp;
        state.page = tp.page;
        state.session_id = sid;
        if (url.len > 0 and !eql(u8, url, "about:blank")) {
            state.page.goto(url) catch |err| {
                sendError(state, id, -32000, @errorName(err));
                return;
            };
        }
        if (state.auto_attach_enabled) {
            state.attached = true;
            announceAttached(state);
        }
        sendResult(state, id, .{ .targetId = tid });
        return;
    }
    if (eql(u8, method, "Target.getTargets")) {
        const ti = targetInfoJson(state) catch return;
        sendResult(state, id, .{ .targetInfos = .{ti} });
        return;
    }
    if (eql(u8, method, "Target.getTargetInfo")) {
        const ti = targetInfoJson(state) catch return;
        sendResult(state, id, .{ .targetInfo = ti });
        return;
    }
    if (eql(u8, method, "Target.attachToTarget")) {
        const want_target = paramStr(params, "targetId");
        if (want_target.len > 0) {
            if (state.by_target.get(want_target)) |tp| {
                state.active = tp;
                state.page = tp.page;
                state.session_id = tp.session_id;
            }
        }
        state.attached = true;
        state.waiting_debugger = paramBool(params, "waitForDebuggerOnStart");
        sendResult(state, id, .{ .sessionId = state.session_id });
        announceAttached(state);
        return;
    }
    if (eql(u8, method, "Target.closeTarget")) {
        sendResult(state, id, .{ .success = true });
        return;
    }
    if (eql(u8, method, "Target.activateTarget") or eql(u8, method, "Target.setBypassCSP") or
        eql(u8, method, "Page.enable") or eql(u8, method, "DOM.enable") or eql(u8, method, "Network.enable") or
        eql(u8, method, "Emulation.enable") or eql(u8, method, "Input.setIgnoreInputEvents") or
        eql(u8, method, "Page.setBypassCSP") or eql(u8, method, "Fetch.enable") or eql(u8, method, "Debugger.enable") or
        eql(u8, method, "Storage.enable") or eql(u8, method, "Log.enable") or eql(u8, method, "Accessibility.enable") or
        eql(u8, method, "CSS.enable") or eql(u8, method, "Overlay.enable") or eql(u8, method, "Inspector.enable"))
    {
        sendResult(state, id, .{});
        return;
    }
    if (eql(u8, method, "Runtime.enable")) {
        sendResult(state, id, .{});
        if (state.attached and !state.waiting_debugger) sendExecutionContextCreated(state);
        return;
    }
    if (eql(u8, method, "Runtime.runIfWaitingForDebugger")) {
        sendResult(state, id, .{});
        state.waiting_debugger = false;
        sendExecutionContextCreated(state);
        return;
    }
    if (eql(u8, method, "Page.navigate")) {
        const url = paramStr(params, "url");
        state.resetNodes();
        state.page.goto(url) catch |err| {
            sendResult(state, id, .{ .frameId = "sleepycat-frame-1", .loaderId = "0", .errorText = @errorName(err) });
            return;
        };
        state.loader_counter += 1;
        const loader_str = std.fmt.allocPrint(state.alloc, "{d}", .{state.loader_counter}) catch "1";
        sendResult(state, id, .{
            .frameId = "sleepycat-frame-1",
            .loaderId = loader_str,
            .isDownload = false,
        });
        const frame = frameInfoJson(state) catch return;
        sendEvent(state, "Page.frameStartedLoading", .{ .frameId = "sleepycat-frame-1" });
        sendEvent(state, "Page.frameNavigated", .{ .frame = frame });
        sendEvent(state, "Page.lifecycleEvent", .{ .frameId = "sleepycat-frame-1", .loaderId = loader_str, .name = "init", .timestamp = @as(f64, @floatFromInt(@divTrunc(js.nowNs(), 1_000_000_000))) });
        if (state.attached) sendExecutionContextCreated(state);
        const ts: f64 = @floatFromInt(@divTrunc(js.nowNs(), 1_000_000_000));
        sendEvent(state, "Page.lifecycleEvent", .{ .frameId = "sleepycat-frame-1", .loaderId = loader_str, .name = "DOMContentLoaded", .timestamp = ts });
        sendEvent(state, "Page.loadEventFired", .{ .timestamp = ts });
        sendEvent(state, "Page.lifecycleEvent", .{ .frameId = "sleepycat-frame-1", .loaderId = loader_str, .name = "load", .timestamp = ts });
        sendEvent(state, "Page.frameStoppedLoading", .{ .frameId = "sleepycat-frame-1" });
        return;
    }
    if (eql(u8, method, "Page.reload")) {
        const url = state.page.url;
        state.resetNodes();
        state.page.goto(url) catch |err| {
            sendError(state, id, -32000, @errorName(err));
            return;
        };
        state.loader_counter += 1;
        sendResult(state, id, .{});
        const frame = frameInfoJson(state) catch return;
        const loader_str = std.fmt.allocPrint(state.alloc, "{d}", .{state.loader_counter}) catch "1";
        sendEvent(state, "Page.frameStartedLoading", .{ .frameId = "sleepycat-frame-1" });
        sendEvent(state, "Page.frameNavigated", .{ .frame = frame });
        sendEvent(state, "Page.lifecycleEvent", .{ .frameId = "sleepycat-frame-1", .loaderId = loader_str, .name = "init", .timestamp = @as(f64, @floatFromInt(@divTrunc(js.nowNs(), 1_000_000_000))) });
        const ts: f64 = @floatFromInt(@divTrunc(js.nowNs(), 1_000_000_000));
        sendEvent(state, "Page.lifecycleEvent", .{ .frameId = "sleepycat-frame-1", .loaderId = loader_str, .name = "DOMContentLoaded", .timestamp = ts });
        sendEvent(state, "Page.loadEventFired", .{ .timestamp = ts });
        sendEvent(state, "Page.lifecycleEvent", .{ .frameId = "sleepycat-frame-1", .loaderId = loader_str, .name = "load", .timestamp = ts });
        sendEvent(state, "Page.frameStoppedLoading", .{ .frameId = "sleepycat-frame-1" });
        return;
    }
    if (eql(u8, method, "Page.getFrameTree")) {
        const frame = frameInfoJson(state) catch return;
        sendResult(state, id, .{ .frameTree = .{ .frame = frame } });
        return;
    }
    if (eql(u8, method, "Page.getLayoutMetrics")) {
        const w: f64 = @floatFromInt(state.page.viewport_w);
        const h: f64 = @floatFromInt(state.page.viewport_h);
        sendResult(state, id, .{
            .layoutViewport = .{ .pageX = 0, .pageY = 0, .clientWidth = w, .clientHeight = h },
            .visualViewport = .{ .offsetX = 0, .offsetY = 0, .pageX = 0, .pageY = 0, .clientWidth = w, .clientHeight = h, .scale = 1 },
            .contentSize = .{ .x = 0, .y = 0, .width = w, .height = h },
        });
        return;
    }
    if (eql(u8, method, "Page.addScriptToEvaluateOnNewDocument")) {
        state.page.addInitScript(paramStr(params, "source")) catch {};
        sendResult(state, id, .{ .identifier = "init-1" });
        return;
    }
    if (eql(u8, method, "Page.createIsolatedWorld")) {
        sendResult(state, id, .{ .executionContextId = 2 });
        const world_name = paramStr(params, "worldName");
        const fid = paramStr(params, "frameId");
        var cm = std.json.ObjectMap.empty;
        cm.put(state.alloc, "id", .{ .integer = 2 }) catch {};
        cm.put(state.alloc, "origin", .{ .string = page_mod.originOf(state.page.url) }) catch {};
        cm.put(state.alloc, "name", .{ .string = world_name }) catch {};
        var aux = std.json.ObjectMap.empty;
        aux.put(state.alloc, "isDefault", .{ .bool = false }) catch {};
        aux.put(state.alloc, "type", .{ .string = "isolated" }) catch {};
        aux.put(state.alloc, "frameId", .{ .string = if (fid.len > 0) fid else "sleepycat-frame-1" }) catch {};
        cm.put(state.alloc, "auxData", .{ .object = aux }) catch {};
        sendEvent(state, "Runtime.executionContextCreated", .{ .context = std.json.Value{ .object = cm } });
        return;
    }
    if (eql(u8, method, "Page.captureScreenshot")) {
        const fmt = paramStr(params, "format");
        if (fmt.len > 0 and !eql(u8, fmt, "png")) {
            sendError(state, id, -32000, "unsupported screenshot format");
            return;
        }
        const clip_v = objGet(params, "clip");
        var clip: ?render_mod.Clip = null;
        if (clip_v == .object) {
            clip = .{ .x = paramNum(clip_v, "x"), .y = paramNum(clip_v, "y"), .w = paramNum(clip_v, "width"), .h = paramNum(clip_v, "height") };
        }
        const png = state.page.captureScreenshotPng(state.alloc, clip) catch {
            sendError(state, id, -32000, "screenshot failed");
            return;
        };
        const b64_len = std.base64.standard.Encoder.calcSize(png.len);
        const b64 = state.alloc.alloc(u8, b64_len) catch {
            sendError(state, id, -32000, "out of memory");
            return;
        };
        _ = std.base64.standard.Encoder.encode(b64, png);
        sendResult(state, id, .{ .data = b64 });
        return;
    }
    if (eql(u8, method, "Runtime.addBinding")) {
        state.page.addBinding(paramStr(params, "name")) catch {
            sendError(state, id, -32000, "addBinding failed");
            return;
        };
        sendResult(state, id, .{});
        return;
    }
    if (eql(u8, method, "Runtime.removeBinding")) {
        state.page.removeBinding(paramStr(params, "name")) catch {};
        sendResult(state, id, .{});
        return;
    }
    if (eql(u8, method, "Runtime.evaluate")) {
        handleEvaluate(state, id, params);
        return;
    }
    if (eql(u8, method, "Runtime.callFunctionOn")) {
        handleCallFunctionOn(state, id, params);
        return;
    }
    if (eql(u8, method, "Runtime.getProperties")) {
        handleGetProperties(state, id, params);
        return;
    }
    if (eql(u8, method, "Runtime.releaseObject") or eql(u8, method, "Runtime.discardConsoleEntries") or
        eql(u8, method, "Runtime.setAsyncCallStackDepth") or eql(u8, method, "Runtime.setCustomObjectFormatterEnabled") or
        eql(u8, method, "Runtime.queryObjects") or eql(u8, method, "Page.removeScriptToEvaluateOnNewDocument") or
        eql(u8, method, "Page.handleJavaScriptDialog") or eql(u8, method, "Page.setLifecycleEventsEnabled") or
        eql(u8, method, "Page.startScreencast") or eql(u8, method, "Page.stopScreencast"))
    {
        sendResult(state, id, .{});
        return;
    }
    if (eql(u8, method, "DOM.getDocument")) {
        _ = state.page.ensureEngine() catch {};
        const doc = state.page.doc orelse {
            sendError(state, id, -32000, "no document");
            return;
        };
        const depth_i = objGet(params, "depth");
        const depth: i64 = if (depth_i == .integer) depth_i.integer else -1;
        const node_json = cdpNode(state, doc, depth) catch {
            sendError(state, id, -32000, "failed to serialize document");
            return;
        };
        sendResult(state, id, .{ .root = node_json });
        return;
    }
    if (eql(u8, method, "DOM.querySelector")) {
        const node_id_i = objGet(params, "nodeId");
        const node_id: u64 = if (node_id_i == .integer) @intCast(node_id_i.integer) else 1;
        const scope = state.id_nodes.get(node_id) orelse state.page.doc;
        if (scope == null) {
            sendResult(state, id, .{ .nodeId = 0 });
            return;
        }
        const sel = paramStr(params, "selector");
        const found = dom.querySelector(state.alloc, scope.?, sel) catch {
            sendError(state, id, -32000, "Invalid selector");
            return;
        };
        if (found) |f| {
            sendResult(state, id, .{ .nodeId = state.registerNode(f) });
        } else {
            sendResult(state, id, .{ .nodeId = 0 });
        }
        return;
    }
    if (eql(u8, method, "DOM.querySelectorAll")) {
        const node_id_i = objGet(params, "nodeId");
        const node_id: u64 = if (node_id_i == .integer) @intCast(node_id_i.integer) else 1;
        const scope = state.id_nodes.get(node_id) orelse state.page.doc;
        if (scope == null) {
            sendResult(state, id, .{ .nodeIds = .{} });
            return;
        }
        const sel = paramStr(params, "selector");
        const all = dom.querySelectorAll(state.alloc, scope.?, sel) catch {
            sendError(state, id, -32000, "Invalid selector");
            return;
        };
        var ids: std.ArrayList(u64) = .empty;
        defer ids.deinit(state.alloc);
        for (all) |n| ids.append(state.alloc, state.registerNode(n)) catch {};
        sendResult(state, id, .{ .nodeIds = ids.items });
        return;
    }
    if (eql(u8, method, "DOM.describeNode")) {
        if (state.log_enabled) {
            const pj = std.json.Stringify.valueAlloc(state.alloc, params, .{}) catch "";
            std.debug.print("describeNode params={s}\n", .{pj});
        }
        var node_id: u64 = 0;
        const oid = paramStr(params, "objectId");
        if (std.mem.startsWith(u8, oid, "node-")) {
            node_id = std.fmt.parseInt(u64, oid[5..], 10) catch 0;
        }
        if (node_id == 0) {
            const nid = objGet(params, "nodeId");
            if (nid == .integer) node_id = @intCast(nid.integer);
        }
        if (node_id == 0) {
            const bid = objGet(params, "backendNodeId");
            if (bid == .integer) node_id = @intCast(bid.integer);
        }
        const node = state.id_nodes.get(node_id) orelse {
            sendError(state, id, -32000, "node not found");
            return;
        };
        const depth_i = objGet(params, "depth");
        const depth: i64 = if (depth_i == .integer) depth_i.integer else 1;
        const node_json = cdpNode(state, node, depth) catch {
            sendError(state, id, -32000, "describe failed");
            return;
        };
        sendResult(state, id, .{ .node = node_json });
        return;
    }
    if (eql(u8, method, "DOM.adoptBackendNode")) {
        const bid = objGet(params, "backendNodeId");
        const backend_id: u64 = if (bid == .integer) @intCast(bid.integer) else 0;
        const node = state.id_nodes.get(backend_id) orelse {
            sendError(state, id, -32000, "backend node not found");
            return;
        };
        sendResult(state, id, .{ .nodeId = state.registerNode(node) });
        return;
    }
    if (eql(u8, method, "DOM.getBoxModel")) {
        const node_id = paramNodeId(params);
        const node = state.id_nodes.get(node_id) orelse {
            sendError(state, id, -32000, "node not found");
            return;
        };
        const r = state.page.nodeRect(node) orelse {
            sendError(state, id, -32000, "no box");
            return;
        };
        var model = std.json.ObjectMap.empty;
        model.put(state.alloc, "content", quadValOrNull(state, r.cx, r.cy, r.cw, r.ch)) catch {};
        model.put(state.alloc, "padding", quadValOrNull(state, r.x + r.bw[3], r.y + r.bw[0], r.w - r.bw[3] - r.bw[1], r.h - r.bw[0] - r.bw[2])) catch {};
        model.put(state.alloc, "border", quadValOrNull(state, r.x, r.y, r.w, r.h)) catch {};
        model.put(state.alloc, "margin", quadValOrNull(state, r.x - r.ml, r.y - r.mt, r.w + r.ml + r.mr, r.h + r.mt + r.mb)) catch {};
        model.put(state.alloc, "width", numVal(r.w)) catch {};
        model.put(state.alloc, "height", numVal(r.h)) catch {};
        sendResult(state, id, .{ .model = std.json.Value{ .object = model } });
        return;
    }
    if (eql(u8, method, "DOM.getContentQuads")) {
        if (state.log_enabled) {
            const pj = std.json.Stringify.valueAlloc(state.alloc, params, .{}) catch "";
            std.debug.print("getContentQuads params={s}\n", .{pj});
        }
        const node_id = paramNodeId(params);
        const node = state.id_nodes.get(node_id) orelse {
            sendError(state, id, -32000, "node not found");
            return;
        };
        const r = state.page.nodeRect(node) orelse {
            sendError(state, id, -32000, "no box");
            return;
        };
        var arr = std.json.Array.init(state.alloc);
        arr.append(quadValOrNull(state, r.x, r.y, r.w, r.h)) catch {};
        sendResult(state, id, .{ .quads = std.json.Value{ .array = arr } });
        return;
    }
    if (eql(u8, method, "DOM.resolveNode")) {
        if (state.log_enabled) {
            const pj = std.json.Stringify.valueAlloc(state.alloc, params, .{}) catch "";
            std.debug.print("resolveNode params={s}\n", .{pj});
        }
        var node_id: u64 = 0;
        const bid = objGet(params, "backendNodeId");
        if (bid == .integer) node_id = @intCast(bid.integer);
        if (node_id == 0) {
            const nid = objGet(params, "nodeId");
            if (nid == .integer) node_id = @intCast(nid.integer);
        }
        if (node_id == 0) node_id = 1;
        const node = state.id_nodes.get(node_id) orelse state.page.doc;
        if (node == null) {
            sendError(state, id, -32000, "node not found");
            return;
        }
        const obj_id = std.fmt.allocPrint(state.alloc, "node-{d}", .{node_id}) catch {
            sendError(state, id, -32000, "out of memory");
            return;
        };
        var desc_buf: std.Io.Writer.Allocating = .init(state.alloc);
        writeNodeDescription(&desc_buf.writer, node.?) catch {};
        const desc = desc_buf.toOwnedSlice() catch "";
        sendResult(state, id, .{
            .object = .{
                .objectId = obj_id,
                .type = "object",
                .subtype = "node",
                .className = if (node.?.kind == .element) "Element" else "Node",
                .description = desc,
            },
        });
        return;
    }
    if (eql(u8, method, "DOM.describeNode")) {
        const node_id_i = objGet(params, "nodeId");
        const node_id: u64 = if (node_id_i == .integer) @intCast(node_id_i.integer) else 1;
        const node = state.id_nodes.get(node_id) orelse state.page.doc;
        if (node == null) {
            sendError(state, id, -32000, "node not found");
            return;
        }
        const node_json = cdpNode(state, node.?, 0) catch {
            sendError(state, id, -32000, "failed");
            return;
        };
        sendResult(state, id, .{ .node = node_json });
        return;
    }
    if (eql(u8, method, "DOM.getOuterHTML")) {
        const node_id_i = objGet(params, "nodeId");
        const node_id: u64 = if (node_id_i == .integer) @intCast(node_id_i.integer) else 1;
        const node = state.id_nodes.get(node_id) orelse state.page.doc;
        if (node == null) {
            sendError(state, id, -32000, "node not found");
            return;
        }
        const html = dom.outerHtml(state.alloc, node.?) catch "";
        sendResult(state, id, .{ .outerHTML = html });
        return;
    }
    if (eql(u8, method, "DOM.requestChildNodes")) {
        sendResult(state, id, .{});
        return;
    }
    if (eql(u8, method, "Input.dispatchMouseEvent")) {
        const type_str = paramStr(params, "type");
        const mx = paramNum(params, "x");
        const my = paramNum(params, "y");
        const hit = state.page.elementAtPoint(mx, my) orelse findBody(state.page.doc);
        if (hit) |t| {
            if (std.mem.eql(u8, type_str, "mousePressed")) {
                _ = state.page.dispatchOnNode(t, "mousedown", true);
            } else if (std.mem.eql(u8, type_str, "mouseMoved")) {
                _ = state.page.dispatchOnNode(t, "mousemove", true);
            } else if (std.mem.eql(u8, type_str, "mouseReleased")) {
                _ = state.page.dispatchOnNode(t, "mouseup", true);
                state.page.clickNode(t);
            }
        }
        sendResult(state, id, .{});
        return;
    }
    if (eql(u8, method, "Input.dispatchKeyEvent")) {
        const type_str = paramStr(params, "type");
        const text = paramStr(params, "text");
        const key = paramStr(params, "key");
        if (std.mem.eql(u8, type_str, "char") or std.mem.eql(u8, type_str, "keyDown")) {
            if (findBody(state.page.doc)) |b| {
                _ = state.page.dispatchOnNode(b, "keydown", true);
                if (text.len > 0) {
                    _ = state.page.dispatchOnNode(b, "keypress", true);
                    const snippet = std.fmt.allocPrint(state.alloc, "(()=>{{const el=document.activeElement||document.body; if(el&&(el.tagName==='INPUT'||el.tagName==='TEXTAREA')){{el.value=(el.value||'')+{s}; el.dispatchEvent(new Event('input',{{bubbles:true}}));}}}})()", .{jsStringLiteral(state.alloc, text) catch "''"}) catch "";
                    _ = state.page.eval(snippet) catch {};
                }
                _ = state.page.dispatchOnNode(b, "keyup", true);
                _ = key;
            }
        }
        sendResult(state, id, .{});
        return;
    }
    if (eql(u8, method, "Input.insertText")) {
        const text = paramStr(params, "text");
        const snippet = std.fmt.allocPrint(state.alloc, "(()=>{{const el=document.activeElement||document.body; if(el&&(el.tagName==='INPUT'||el.tagName==='TEXTAREA')){{el.value=(el.value||'')+{s};}}}})()", .{jsStringLiteral(state.alloc, text) catch "''"}) catch "";
        _ = state.page.eval(snippet) catch {};
        sendResult(state, id, .{});
        return;
    }
    if (eql(u8, method, "Emulation.setDeviceMetricsOverride")) {
        const w: u32 = @intFromFloat(paramNum(params, "width"));
        const h: u32 = @intFromFloat(paramNum(params, "height"));
        state.page.setViewport(w, h) catch {};
        sendResult(state, id, .{});
        return;
    }
    if (eql(u8, method, "Emulation.setUserAgentOverride")) {
        state.page.setUserAgent(paramStr(params, "userAgent")) catch {};
        sendResult(state, id, .{});
        return;
    }
    if (eql(u8, method, "Emulation.setTouchEmulationEnabled") or eql(u8, method, "Emulation.setEmulatedMedia") or
        eql(u8, method, "Emulation.setLocaleOverride") or eql(u8, method, "Emulation.setTimezoneOverride") or
        eql(u8, method, "Emulation.clearDeviceMetricsOverride"))
    {
        sendResult(state, id, .{});
        return;
    }
    if (eql(u8, method, "Storage.getCookies")) {
        var cookies: std.ArrayList(std.json.Value) = .empty;
        defer cookies.deinit(state.alloc);
        for (state.page.ctx.cookies.items) |c| {
            var cm = std.json.ObjectMap.empty;
            cm.put(state.alloc, "name", .{ .string = c.name }) catch {};
            cm.put(state.alloc, "value", .{ .string = c.value }) catch {};
            cm.put(state.alloc, "domain", .{ .string = c.domain }) catch {};
            cm.put(state.alloc, "path", .{ .string = c.path }) catch {};
            cm.put(state.alloc, "expires", .{ .float = -1 }) catch {};
            cm.put(state.alloc, "size", .{ .integer = @intCast(c.name.len + c.value.len) }) catch {};
            cm.put(state.alloc, "httpOnly", .{ .bool = c.http_only }) catch {};
            cm.put(state.alloc, "secure", .{ .bool = c.secure }) catch {};
            cm.put(state.alloc, "sameSite", .{ .string = "Lax" }) catch {};
            cookies.append(state.alloc, .{ .object = cm }) catch {};
        }
        sendResult(state, id, .{ .cookies = cookies.items });
        return;
    }
    if (eql(u8, method, "Storage.clearCookies")) {
        state.page.ctx.cookies.clearRetainingCapacity();
        sendResult(state, id, .{});
        return;
    }
    if (eql(u8, method, "Storage.setCookies")) {
        const arr = objGet(params, "cookies");
        if (arr == .array) {
            for (arr.array.items) |cv| {
                const nm = paramStr(cv, "name");
                const vl = paramStr(cv, "value");
                const dm = paramStr(cv, "domain");
                const pa = paramStr(cv, "path");
                const hdr = std.fmt.allocPrint(state.alloc, "{s}={s}; Domain={s}; Path={s}", .{ nm, vl, dm, if (pa.len > 0) pa else "/" }) catch continue;
                state.page.ctx.addCookieFromHeader(hdr, state.page.url) catch {};
            }
        }
        sendResult(state, id, .{});
        return;
    }
    if (eql(u8, method, "Network.getCookies")) {
        var cookies: std.ArrayList(std.json.Value) = .empty;
        defer cookies.deinit(state.alloc);
        for (state.page.ctx.cookies.items) |c| {
            var cm = std.json.ObjectMap.empty;
            cm.put(state.alloc, "name", .{ .string = c.name }) catch {};
            cm.put(state.alloc, "value", .{ .string = c.value }) catch {};
            cm.put(state.alloc, "domain", .{ .string = c.domain }) catch {};
            cm.put(state.alloc, "path", .{ .string = c.path }) catch {};
            cm.put(state.alloc, "expires", .{ .float = -1 }) catch {};
            cm.put(state.alloc, "size", .{ .integer = @intCast(c.name.len + c.value.len) }) catch {};
            cm.put(state.alloc, "httpOnly", .{ .bool = c.http_only }) catch {};
            cm.put(state.alloc, "secure", .{ .bool = c.secure }) catch {};
            cm.put(state.alloc, "session", .{ .bool = true }) catch {};
            cookies.append(state.alloc, .{ .object = cm }) catch {};
        }
        sendResult(state, id, .{ .cookies = cookies.items });
        return;
    }
    if (eql(u8, method, "Network.clearBrowserCookies")) {
        state.page.ctx.cookies.clearRetainingCapacity();
        sendResult(state, id, .{});
        return;
    }
    if (std.mem.endsWith(u8, method, ".enable")) {
        sendResult(state, id, .{});
        return;
    }
    if (std.mem.startsWith(u8, method, "Page.") or std.mem.startsWith(u8, method, "Runtime.") or
        std.mem.startsWith(u8, method, "DOM.") or std.mem.startsWith(u8, method, "Network.") or
        std.mem.startsWith(u8, method, "Input.") or std.mem.startsWith(u8, method, "Emulation.") or
        std.mem.startsWith(u8, method, "Storage.") or std.mem.startsWith(u8, method, "Fetch.") or
        std.mem.startsWith(u8, method, "Debugger.") or std.mem.startsWith(u8, method, "Accessibility.") or
        std.mem.startsWith(u8, method, "CSS.") or std.mem.startsWith(u8, method, "Overlay.") or
        std.mem.startsWith(u8, method, "Log.") or std.mem.startsWith(u8, method, "Inspector.") or
        std.mem.startsWith(u8, method, "ServiceWorker."))
    {
        sendResult(state, id, .{});
        return;
    }
    sendError(state, id, -32601, std.fmt.allocPrint(state.alloc, "method not found: {s}", .{method}) catch "method not found");
}
fn findBody(doc: ?*dom.Node) ?*dom.Node {
    const d = doc orelse return null;
    return findTag(d, "body");
}
fn findTag(node: *dom.Node, tag: []const u8) ?*dom.Node {
    if (node.kind == .element and std.mem.eql(u8, node.tag, tag)) return node;
    for (node.children.items) |c| {
        if (findTag(c, tag)) |r| return r;
    }
    return null;
}
fn writeNodeDescription(w: *std.Io.Writer, node: *dom.Node) !void {
    if (node.kind != .element) {
        try w.writeAll(switch (node.kind) {
            .document => "#document",
            .text => "#text",
            .comment => "#comment",
            else => "Node",
        });
        return;
    }
    try w.writeAll(node.tag);
    if (node.getAttr("id")) |id| {
        try w.writeByte('#');
        try w.writeAll(id);
    }
    if (node.getAttr("class")) |cls| {
        var it = std.mem.tokenizeAny(u8, cls, " \t\n\r");
        while (it.next()) |tok| {
            try w.writeByte('.');
            try w.writeAll(tok);
        }
    }
}
fn cdpNode(state: *State, node: *dom.Node, depth: i64) !std.json.Value {
    var m = std.json.ObjectMap.empty;
    const id = state.registerNode(node);
    try m.put(state.alloc, "nodeId", .{ .integer = @intCast(id) });
    try m.put(state.alloc, "backendNodeId", .{ .integer = @intCast(id) });
    const node_type: i64 = switch (node.kind) {
        .document => 9,
        .element => 1,
        .text => 3,
        .comment => 8,
        .doctype => 10,
        .fragment => 11,
    };
    try m.put(state.alloc, "nodeType", .{ .integer = node_type });
    const node_name: []const u8 = switch (node.kind) {
        .document => "#document",
        .element => std.ascii.upperString(try state.alloc.dupe(u8, node.tag), node.tag),
        .text => "#text",
        .comment => "#comment",
        .doctype => "html",
        .fragment => "#document-fragment",
    };
    try m.put(state.alloc, "nodeName", .{ .string = node_name });
    try m.put(state.alloc, "localName", .{ .string = if (node.kind == .element) node.tag else "" });
    try m.put(state.alloc, "nodeValue", if (node.kind == .text or node.kind == .comment) .{ .string = node.data } else .{ .null = {} });
    var attrs: std.ArrayList(std.json.Value) = .empty;
    defer attrs.deinit(state.alloc);
    if (node.kind == .element) {
        for (node.attrs.items) |a| {
            try attrs.append(state.alloc, .{ .string = a.name });
            try attrs.append(state.alloc, .{ .string = a.value });
        }
    }
    try m.put(state.alloc, "attributes", try jsonArray(state, attrs.items));
    try m.put(state.alloc, "childNodeCount", .{ .integer = @intCast(node.children.items.len) });
    try m.put(state.alloc, "publicId", .{ .string = "" });
    try m.put(state.alloc, "systemId", .{ .string = "" });
    if (depth != 0) {
        var children: std.ArrayList(std.json.Value) = .empty;
        defer children.deinit(state.alloc);
        for (node.children.items) |c| {
            const child_depth: i64 = if (depth < 0) -1 else depth - 1;
            try children.append(state.alloc, try cdpNode(state, c, child_depth));
        }
        try m.put(state.alloc, "children", try jsonArray(state, children.items));
    }
    return .{ .object = m };
}
fn jsStringLiteral(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    try out.writer.writeByte('\'');
    for (s) |c| {
        switch (c) {
            '\'' => try out.writer.writeAll("\\'"),
            '\\' => try out.writer.writeAll("\\\\"),
            '\n' => try out.writer.writeAll("\\n"),
            '\r' => try out.writer.writeAll("\\r"),
            '\t' => try out.writer.writeAll("\\t"),
            else => try out.writer.writeByte(c),
        }
    }
    try out.writer.writeByte('\'');
    return out.toOwnedSlice();
}
fn remoteObject(state: *State, e: *js.Engine, v: js.Value, return_by_value: bool) std.json.Value {
    var m = std.json.ObjectMap.empty;
    switch (v) {
        .undefined => {
            m.put(state.alloc, "type", .{ .string = "undefined" }) catch {};
        },
        .null => {
            m.put(state.alloc, "type", .{ .string = "object" }) catch {};
            m.put(state.alloc, "subtype", .{ .string = "null" }) catch {};
            m.put(state.alloc, "value", .{ .null = {} }) catch {};
        },
        .bool => |b| {
            m.put(state.alloc, "type", .{ .string = "boolean" }) catch {};
            m.put(state.alloc, "value", .{ .bool = b }) catch {};
        },
        .num => |n| {
            m.put(state.alloc, "type", .{ .string = "number" }) catch {};
            if (std.math.isNan(n)) {
                m.put(state.alloc, "description", .{ .string = "NaN" }) catch {};
                m.put(state.alloc, "unserializableValue", .{ .string = "NaN" }) catch {};
            } else if (std.math.isInf(n)) {
                const desc: []const u8 = if (n > 0) "Infinity" else "-Infinity";
                m.put(state.alloc, "description", .{ .string = desc }) catch {};
                m.put(state.alloc, "unserializableValue", .{ .string = desc }) catch {};
            } else {
                m.put(state.alloc, "value", .{ .float = n }) catch {};
                m.put(state.alloc, "description", .{ .string = js.numToString(e, n) catch "0" }) catch {};
            }
        },
        .str => |s| {
            m.put(state.alloc, "type", .{ .string = "string" }) catch {};
            m.put(state.alloc, "value", .{ .string = s }) catch {};
        },
        .obj => |o| {
            if (o.func != null) {
                m.put(state.alloc, "type", .{ .string = "function" }) catch {};
                m.put(state.alloc, "className", .{ .string = "Function" }) catch {};
                const fname = o.func.?.name;
                m.put(state.alloc, "description", .{ .string = std.fmt.allocPrint(state.alloc, "function {s}() {{ }}", .{fname}) catch "function" }) catch {};
                registerObjValue(state, v);
                const oid = std.fmt.allocPrint(state.alloc, "obj-{d}", .{@intFromPtr(o)}) catch "";
                m.put(state.alloc, "objectId", .{ .string = oid }) catch {};
                return .{ .object = m };
            }
            if (return_by_value) {
                const converted = convertToJson(state, e, v, 0);
                m.put(state.alloc, "type", .{ .string = "object" }) catch {};
                if (o.items != null) {
                    m.put(state.alloc, "subtype", .{ .string = "array" }) catch {};
                    m.put(state.alloc, "className", .{ .string = "Array" }) catch {};
                } else {
                    m.put(state.alloc, "className", .{ .string = classNameOf(o) }) catch {};
                }
                m.put(state.alloc, "value", converted) catch {};
                return .{ .object = m };
            }
            m.put(state.alloc, "type", .{ .string = "object" }) catch {};
            if (nodeOfValuePage(v) != null) {
                m.put(state.alloc, "subtype", .{ .string = "node" }) catch {};
            }
            m.put(state.alloc, "className", .{ .string = classNameOf(o) }) catch {};
            const oid = registerObj(state, v);
            m.put(state.alloc, "objectId", .{ .string = oid }) catch {};
            const desc = describeValue(state, e, v);
            m.put(state.alloc, "description", .{ .string = desc }) catch {};
        },
    }
    return .{ .object = m };
}
fn registerObjValue(state: *State, v: js.Value) void {
    if (v == .obj) state.obj_values.put(@intFromPtr(v.obj), v) catch {};
}
fn registerObj(state: *State, v: js.Value) []const u8 {
    registerObjValue(state, v);
    if (v == .obj) {
        const node = nodeOfValuePage(v);
        if (node) |n| {
            const nid = state.registerNode(n);
            return std.fmt.allocPrint(state.alloc, "node-{d}", .{nid}) catch "";
        }
        return std.fmt.allocPrint(state.alloc, "obj-{d}", .{@intFromPtr(v.obj)}) catch "";
    }
    return "";
}
fn nodeOfValuePage(v: js.Value) ?*dom.Node {
    return page_mod.nodeOfValue(v);
}
fn classNameOf(o: *js.Object) []const u8 {
    if (o.kind_tag.len > 0) return o.kind_tag;
    if (o.items != null) return "Array";
    return "Object";
}
fn describeValue(state: *State, e: *js.Engine, v: js.Value) []const u8 {
    if (v != .obj) return "";
    const o = v.obj;
    if (nodeOfValuePage(v)) |n| {
        var buf: std.Io.Writer.Allocating = .init(state.alloc);
        writeNodeDescription(&buf.writer, n) catch {};
        return buf.toOwnedSlice() catch "";
    }
    if (o.items != null) return "[]";
    if (o.kind_tag.len > 0) return std.fmt.allocPrint(state.alloc, "{s} {{}}", .{o.kind_tag}) catch "";
    _ = e;
    return "Object {}";
}
fn convertToJson(state: *State, e: *js.Engine, v: js.Value, depth: usize) std.json.Value {
    if (depth > 8) return .{ .null = {} };
    return switch (v) {
        .undefined => .{ .null = {} },
        .null => .{ .null = {} },
        .bool => |b| .{ .bool = b },
        .num => |n| blk: {
            if (std.math.isNan(n) or std.math.isInf(n)) break :blk .{ .null = {} };
            if (n == @floor(n) and @abs(n) < 9e15) break :blk .{ .integer = @intFromFloat(n) };
            break :blk .{ .float = n };
        },
        .str => |s| .{ .string = s },
        .obj => |o| blk: {
            if (o.func != null) break :blk .{ .null = {} };
            if (o == e.global) break :blk std.json.Value{ .object = std.json.ObjectMap.empty };
            if (o.items != null) {
                var arr: std.ArrayList(std.json.Value) = .empty;
                defer arr.deinit(state.alloc);
                for (o.items.?.items) |it| arr.append(state.alloc, convertToJson(state, e, it, depth + 1)) catch {};
                break :blk jsonArray(state, arr.items) catch .{ .null = {} };
            }
            if (nodeOfValuePage(v)) |n| {
                const html = dom.outerHtml(state.alloc, n) catch "";
                break :blk .{ .string = html };
            }
            var m = std.json.ObjectMap.empty;
            const keys = js.ownKeys(e, v) catch &.{} ;
            var converted: usize = 0;
            for (keys) |k| {
                if (converted >= 100) break;
                converted += 1;
                const pv = js.getProperty(e, v, k) catch continue;
                m.put(state.alloc, k, convertToJson(state, e, pv, depth + 1)) catch {};
            }
            break :blk .{ .object = m };
        },
    };
}
fn handleEvaluate(state: *State, id: std.json.Value, params: std.json.Value) void {
    const expr = paramStr(params, "expression");
    if (state.log_enabled) {
        const cid = objGet(params, "contextId");
        const cid_str = std.fmt.allocPrint(state.alloc, "{any}", .{cid}) catch "?";
        std.debug.print("eval cid={s} byval={} len={d} expr={s}\n", .{ cid_str, paramBool(params, "returnByValue"), expr.len, expr[0..@min(120, expr.len)] });
    }
    const return_by_value = paramBool(params, "returnByValue");
    const await_promise = paramBool(params, "awaitPromise");
    const e = state.page.ensureEngine() catch {
        sendError(state, id, -32000, "engine unavailable");
        return;
    };
    const result = state.page.eval(expr) catch |err| {
        if (err == error.Throw) {
            const thrown_str = js.toStringE(e, e.throw_value) catch "Uncaught";
            sendExceptionResult(state, id, thrown_str);
            return;
        }
        sendError(state, id, -32000, @errorName(err));
        return;
    };
    var final_val = result;
    if (await_promise and result == .obj and std.mem.eql(u8, result.obj.kind_tag, "Promise")) {
        state.page.runUntilIdle(3000);
        if (result.obj.promise_state == .fulfilled) {
            final_val = result.obj.promise_value;
        } else if (result.obj.promise_state == .rejected) {
            const thrown_str = js.toStringE(e, result.obj.promise_value) catch "Uncaught";
            sendExceptionResult(state, id, thrown_str);
            return;
        }
    }
    const remote = remoteObject(state, e, final_val, return_by_value);
    sendResultValue(state, id, remote);
}
fn handleCallFunctionOn(state: *State, id: std.json.Value, params: std.json.Value) void {
    const fn_decl = paramStr(params, "functionDeclaration");
    const object_id = paramStr(params, "objectId");
    if (state.log_enabled) {
        std.debug.print("callFn oid={s} byval={} decl={s}\n", .{ object_id, paramBool(params, "returnByValue"), fn_decl[0..@min(250, fn_decl.len)] });
        const avs = objGet(params, "arguments");
        if (avs == .array) {
            for (avs.array.items) |av| {
                std.debug.print("  arg oid={s} hasval={}\n", .{ paramStr(av, "objectId"), av == .object and av.object.contains("value") });
            }
        }
    }
    const return_by_value = paramBool(params, "returnByValue");
    const e = state.page.ensureEngine() catch {
        sendError(state, id, -32000, "engine unavailable");
        return;
    };
    var this_expr: []const u8 = "undefined";
    if (std.mem.startsWith(u8, object_id, "node-")) {
        const nid = std.fmt.parseInt(u64, object_id[5..], 10) catch 0;
        if (state.id_nodes.get(nid)) |node| {
            const wrapped = state.page.wrapNode(node);
            _ = js.setProperty(e, .{ .obj = e.global }, "__sleepycat_this", wrapped) catch {};
            this_expr = "globalThis.__sleepycat_this";
        }
    } else if (std.mem.startsWith(u8, object_id, "obj-")) {
        const addr = std.fmt.parseInt(usize, object_id[4..], 10) catch 0;
        if (state.obj_values.get(addr)) |ov| {
            _ = js.setProperty(e, .{ .obj = e.global }, "__sleepycat_this", ov) catch {};
            this_expr = "globalThis.__sleepycat_this";
        }
    }
    var arg_exprs: std.Io.Writer.Allocating = .init(state.alloc);
    const args_val = objGet(params, "arguments");
    if (args_val == .array) {
        for (args_val.array.items, 0..) |av, i| {
            if (i > 0) arg_exprs.writer.writeAll(", ") catch {};
            const val = objGet(av, "value");
            if (val != .null or av.object.contains("value")) {
                const lit = std.json.Stringify.valueAlloc(state.alloc, val, .{}) catch continue;
                arg_exprs.writer.writeAll(lit) catch {};
                continue;
            }
            const oid = paramStr(av, "objectId");
            if (std.mem.startsWith(u8, oid, "node-")) {
                const nid = std.fmt.parseInt(u64, oid[5..], 10) catch 0;
                if (state.id_nodes.get(nid)) |node| {
                    const gname = std.fmt.allocPrint(state.alloc, "__sleepycat_arg{d}", .{i}) catch "__sleepycat_arg";
                    _ = js.setProperty(e, .{ .obj = e.global }, gname, state.page.wrapNode(node)) catch {};
                    arg_exprs.writer.writeAll("globalThis.") catch {};
                    arg_exprs.writer.writeAll(gname) catch {};
                    continue;
                }
            }
            if (std.mem.startsWith(u8, oid, "obj-")) {
                const addr = std.fmt.parseInt(usize, oid[4..], 10) catch 0;
                if (state.obj_values.get(addr)) |ov| {
                    const gname = std.fmt.allocPrint(state.alloc, "__sleepycat_arg{d}", .{i}) catch "__sleepycat_arg";
                    _ = js.setProperty(e, .{ .obj = e.global }, gname, ov) catch {};
                    arg_exprs.writer.writeAll("globalThis.") catch {};
                    arg_exprs.writer.writeAll(gname) catch {};
                    continue;
                }
            }
            arg_exprs.writer.writeAll("undefined") catch {};
        }
    }
    const expr = std.fmt.allocPrint(state.alloc, "({s}).call({s}{s}{s})", .{
        fn_decl,
        this_expr,
        if (arg_exprs.written().len > 0) ", " else "",
        arg_exprs.written(),
    }) catch {
        sendError(state, id, -32000, "failed to build call");
        return;
    };
    var result = state.page.eval(expr) catch |err| {
        if (err == error.Throw) {
            const thrown_str = js.toStringE(e, e.throw_value) catch "Uncaught";
            if (state.log_enabled) std.debug.print("callFn THROW {s}\n", .{thrown_str});
            sendExceptionResult(state, id, thrown_str);
            return;
        }
        sendError(state, id, -32000, @errorName(err));
        return;
    };
    if (paramBool(params, "awaitPromise") and result == .obj and std.mem.eql(u8, result.obj.kind_tag, "Promise")) {
        state.page.runUntilIdle(3000);
        if (result.obj.promise_state == .fulfilled) {
            result = result.obj.promise_value;
        } else if (result.obj.promise_state == .rejected) {
            const thrown_str = js.toStringE(e, result.obj.promise_value) catch "Uncaught";
            if (state.log_enabled) std.debug.print("callFn REJECTED {s}\n", .{thrown_str});
            sendExceptionResult(state, id, thrown_str);
            return;
        }
    }
    if (state.log_enabled) std.debug.print("callFn done kind={s} desc={s}\n", .{ @tagName(result), describeValue(state, e, result) });
    const remote = remoteObject(state, e, result, return_by_value);
    sendResultValue(state, id, remote);
    if (state.log_enabled) std.debug.print("callFn sent\n", .{});
}
fn handleGetProperties(state: *State, id: std.json.Value, params: std.json.Value) void {
    const object_id = paramStr(params, "objectId");
    var result_props: std.ArrayList(std.json.Value) = .empty;
    defer result_props.deinit(state.alloc);
    if (std.mem.startsWith(u8, object_id, "node-")) {
        const nid = std.fmt.parseInt(u64, object_id[5..], 10) catch 0;
        if (state.id_nodes.get(nid)) |node| {
            const e = state.page.ensureEngine() catch null;
            if (e) |eng| {
                const wrapped = state.page.wrapNode(node);
                const keys = js.ownKeys(eng, wrapped) catch &.{};
                for (keys) |k| {
                    const pv = js.getProperty(eng, wrapped, k) catch continue;
                    var pm = std.json.ObjectMap.empty;
                    pm.put(state.alloc, "name", .{ .string = k }) catch {};
                    pm.put(state.alloc, "configurable", .{ .bool = true }) catch {};
                    pm.put(state.alloc, "enumerable", .{ .bool = true }) catch {};
                    pm.put(state.alloc, "value", remoteObject(state, eng, pv, false)) catch {};
                    result_props.append(state.alloc, .{ .object = pm }) catch {};
                }
                var pm2 = std.json.ObjectMap.empty;
                pm2.put(state.alloc, "name", .{ .string = "nodeType" }) catch {};
                pm2.put(state.alloc, "configurable", .{ .bool = true }) catch {};
                pm2.put(state.alloc, "enumerable", .{ .bool = true }) catch {};
                var vm = std.json.ObjectMap.empty;
                vm.put(state.alloc, "type", .{ .string = "number" }) catch {};
                vm.put(state.alloc, "value", .{ .integer = switch (node.kind) {
                    .document => 9,
                    .element => 1,
                    .text => 3,
                    .comment => 8,
                    .doctype => 10,
                    .fragment => 11,
                } }) catch {};
                pm2.put(state.alloc, "value", .{ .object = vm }) catch {};
                result_props.append(state.alloc, .{ .object = pm2 }) catch {};
            }
        }
    }
    sendResult(state, id, .{ .result = result_props.items });
}

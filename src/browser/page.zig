const std = @import("std");
const builtin = @import("builtin");
const dom = @import("../dom/dom.zig");
const js = @import("../js/engine.zig");
const tls_client = @import("../net/tls_client.zig");
const brotli_mod = @import("../net/brotli.zig");
const wasm = @import("../js/wasm.zig");
const http2 = @import("../net/http2.zig");
const css = @import("../render/css.zig");
const fontmod = @import("../render/font.zig");
const imagemod = @import("../render/image.zig");
const render = @import("../render/render.zig");

const is_android = builtin.target.abi == .android;
fn envVar(name: [:0]const u8) ?[]const u8 {
    const v = std.c.getenv(name) orelse return null;
    return std.mem.span(v);
}
pub const Header = struct { name: []const u8, value: []const u8 };
pub const Response = struct {
    status: u16,
    url: []const u8,
    body: []const u8,
    headers: []const Header,
};
pub const Cookie = struct {
    name: []const u8,
    value: []const u8,
    domain: []const u8,
    path: []const u8 = "/",
    secure: bool = false,
    http_only: bool = false,
};

var gui_lock_state: std.atomic.Value(u8) = std.atomic.Value(u8).init(0);
pub fn guiLock() void {
    while (gui_lock_state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}
pub fn guiUnlock() void {
    gui_lock_state.store(0, .release);
}
pub var gui_dirty: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

pub const Context = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    ca_bundle: std.crypto.Certificate.Bundle = .empty,
    ca_lock: std.Io.RwLock = .init,
    ca_loaded: bool = false,
    cookies: std.ArrayList(Cookie) = .empty,
    local_storage: std.StringHashMap(std.StringHashMap([]const u8)) = undefined,
    session_storage: std.StringHashMap(std.StringHashMap([]const u8)) = undefined,
    robots_cache: std.StringHashMap(std.ArrayList([]const u8)) = undefined,
    obey_robots: bool = false,
    user_agent: []const u8 = "",
    platform: []const u8 = "",
    language: []const u8 = "en-US",
    timezone: []const u8 = "UTC",
    screen_w: u32 = 1280,
    screen_h: u32 = 800,
    touch_points: u32 = 0,
    cores: u32 = 4,
    android_version: []const u8 = "14",
    device_model: []const u8 = "",

    pub fn init(alloc: std.mem.Allocator, io: std.Io) !Context {
        var ctx: Context = .{
            .alloc = alloc,
            .io = io,
            .local_storage = std.StringHashMap(std.StringHashMap([]const u8)).init(alloc),
            .session_storage = std.StringHashMap(std.StringHashMap([]const u8)).init(alloc),
            .robots_cache = std.StringHashMap(std.ArrayList([]const u8)).init(alloc),
        };
        if (envVar("SLEEPYCAT_ANDROID_VERSION")) |v| {
            if (v.len > 0) ctx.android_version = try alloc.dupe(u8, v);
        }
        if (envVar("SLEEPYCAT_DEVICE_MODEL")) |v| {
            if (v.len > 0) ctx.device_model = try alloc.dupe(u8, v);
        }
        switch (builtin.os.tag) {
            .windows => {
                ctx.user_agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) Sleepycat/0.1.0";
                ctx.platform = "Win32";
            },
            .macos => {
                ctx.user_agent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Sleepycat/0.1.0";
                ctx.platform = "MacIntel";
            },
            else => {
                if (is_android) {
                    if (ctx.device_model.len == 0) ctx.device_model = "Pixel 8";
                    ctx.user_agent = try std.fmt.allocPrint(alloc, "Mozilla/5.0 (Linux; Android {s}; {s}) Sleepycat/0.1.0", .{ ctx.android_version, ctx.device_model });
                    ctx.platform = "Linux aarch64";
                    ctx.screen_w = 412;
                    ctx.screen_h = 915;
                    ctx.touch_points = 5;
                } else {
                    ctx.user_agent = "Mozilla/5.0 (X11; Linux x86_64) Sleepycat/0.1.0";
                    ctx.platform = "Linux x86_64";
                }
            },
        }
        if (envVar("LANG")) |lang| {
            if (lang.len > 0) {
                const cut = std.mem.indexOfAny(u8, lang, ".@") orelse lang.len;
                const base = lang[0..cut];
                if (base.len > 0) {
                    var lang_buf: std.ArrayList(u8) = .empty;
                    defer lang_buf.deinit(alloc);
                    for (base) |ch| try lang_buf.append(alloc, if (ch == '_') '-' else ch);
                    ctx.language = try lang_buf.toOwnedSlice(alloc);
                }
            }
        }
        if (envVar("TZ")) |tz| {
            if (tz.len > 0) ctx.timezone = tz;
        }
        ctx.cores = @intCast(std.Thread.getCpuCount() catch 4);
        return ctx;
    }
    fn ensureCa(self: *Context) !void {
        if (self.ca_loaded) return;
        try self.ca_lock.lock(self.io);
        defer self.ca_lock.unlock(self.io);
        if (self.ca_loaded) return;
        const now = std.Io.Clock.real.now(self.io);
        self.ca_bundle.rescan(self.alloc, self.io, now) catch {};
        if (self.ca_bundle.map.count() == 0) {
            self.ca_bundle.addCertsFromDirPathAbsolute(self.alloc, self.io, now, "/system/etc/security/cacerts") catch {};
            if (envVar("SSL_CERT_DIR")) |dir| {
                if (dir.len > 0) self.ca_bundle.addCertsFromDirPathAbsolute(self.alloc, self.io, now, dir) catch {};
            }
            if (envVar("PREFIX")) |prefix| {
                if (prefix.len > 0) {
                    const tls_dir = std.fmt.allocPrint(self.alloc, "{s}/etc/tls", .{prefix}) catch null;
                    if (tls_dir) |d| self.ca_bundle.addCertsFromDirPathAbsolute(self.alloc, self.io, now, d) catch {};
                }
            }
        }
        self.ca_loaded = true;
    }
    fn storageFor(self: *Context, origin: []const u8, session: bool) !*std.StringHashMap([]const u8) {
        const map = if (session) &self.session_storage else &self.local_storage;
        const gop = try map.getOrPut(origin);
        if (!gop.found_existing) {
            gop.value_ptr.* = std.StringHashMap([]const u8).init(self.alloc);
        }
        return gop.value_ptr;
    }
    pub fn cookieHeader(self: *Context, url: []const u8) !?[]const u8 {
        const parts = splitUrl(url);
        if (parts.host.len == 0) return null;
        const is_https = std.mem.eql(u8, parts.scheme, "https");
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        var first = true;
        for (self.cookies.items) |c| {
            if (c.secure and !is_https) continue;
            if (!domainMatches(parts.host, c.domain)) continue;
            const path = if (parts.path.len == 0) "/" else parts.path;
            if (!std.mem.startsWith(u8, path, c.path)) continue;
            if (!first) try out.writer.writeAll("; ");
            first = false;
            try out.writer.writeAll(c.name);
            try out.writer.writeByte('=');
            try out.writer.writeAll(c.value);
        }
        if (first) return null;
        const owned: []const u8 = try out.toOwnedSlice();
        return owned;
    }
    pub fn addCookieFromHeader(self: *Context, header: []const u8, url: []const u8) !void {
        const parts = splitUrl(url);
        var it = std.mem.splitScalar(u8, header, ';');
        const first_pair = it.next() orelse return;
        const eq = std.mem.indexOfScalar(u8, first_pair, '=') orelse return;
        const name = std.mem.trim(u8, first_pair[0..eq], " ");
        const value = std.mem.trim(u8, first_pair[eq + 1 ..], " ");
        if (name.len == 0) return;
        var cookie: Cookie = .{ .name = try self.alloc.dupe(u8, name), .value = try self.alloc.dupe(u8, value), .domain = parts.host, .path = "/" };
        var max_age_zero = false;
        while (it.next()) |raw_attr| {
            const attr = std.mem.trim(u8, raw_attr, " ");
            var kv = std.mem.splitScalar(u8, attr, '=');
            const raw_aname = kv.next() orelse "";
            const aname = std.ascii.lowerString(try self.alloc.dupe(u8, raw_aname), raw_aname);
            const aval = kv.rest();
            if (std.mem.eql(u8, aname, "domain")) {
                cookie.domain = std.mem.trim(u8, aval, " ");
                if (cookie.domain.len > 0 and cookie.domain[0] == '.') cookie.domain = cookie.domain[1..];
            } else if (std.mem.eql(u8, aname, "path")) {
                cookie.path = std.mem.trim(u8, aval, " ");
            } else if (std.mem.eql(u8, aname, "secure")) {
                cookie.secure = true;
            } else if (std.mem.eql(u8, aname, "httponly")) {
                cookie.http_only = true;
            } else if (std.mem.eql(u8, aname, "max-age")) {
                if (std.mem.eql(u8, std.mem.trim(u8, aval, " "), "0")) max_age_zero = true;
            }
        }
        for (self.cookies.items, 0..) |c, i| {
            if (std.mem.eql(u8, c.name, cookie.name) and std.mem.eql(u8, c.domain, cookie.domain) and std.mem.eql(u8, c.path, cookie.path)) {
                if (max_age_zero) {
                    _ = self.cookies.orderedRemove(i);
                } else {
                    self.cookies.items[i] = cookie;
                }
                return;
            }
        }
        if (!max_age_zero) try self.cookies.append(self.alloc, cookie);
    }
};

pub const UrlParts = struct { scheme: []const u8, host: []const u8, port: ?[]const u8, path: []const u8, query: ?[]const u8 };
pub fn splitUrl(url: []const u8) UrlParts {
    var scheme: []const u8 = "";
    var rest = url;
    if (std.mem.indexOf(u8, url, "://")) |i| {
        scheme = url[0..i];
        rest = url[i + 3 ..];
    } else if (std.mem.indexOfScalar(u8, url, ':')) |i| {
        scheme = url[0..i];
        rest = url[i + 1 ..];
    }
    if (std.mem.indexOfScalar(u8, rest, '#')) |fi| rest = rest[0..fi];
    var query: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, rest, '?')) |qi| {
        query = rest[qi + 1 ..];
        rest = rest[0..qi];
    }
    var host: []const u8 = rest;
    var port: ?[]const u8 = null;
    var path: []const u8 = "";
    if (std.mem.indexOfScalar(u8, rest, '/')) |si| {
        host = rest[0..si];
        path = rest[si..];
    }
    if (std.mem.lastIndexOfScalar(u8, host, ':')) |ci| {
        if (ci + 1 < host.len) {
            var digits = true;
            for (host[ci + 1 ..]) |c| if (!std.ascii.isDigit(c)) {
                digits = false;
            };
            if (digits) {
                port = host[ci + 1 ..];
                host = host[0..ci];
            }
        }
    }
    if (host.len >= 2 and host[0] == '[') {
        if (std.mem.indexOfScalar(u8, host, ']')) |end| {
            const after = host[end + 1 ..];
            if (after.len > 1 and after[0] == ':') {
                port = after[1..];
                host = host[0 .. end + 1];
            }
        }
    }
    return .{ .scheme = scheme, .host = host, .port = port, .path = path, .query = query };
}
fn domainMatches(host: []const u8, domain: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, domain)) return true;
    if (domain.len == 0) return true;
    if (host.len > domain.len and host[host.len - domain.len - 1] == '.') {
        return std.ascii.eqlIgnoreCase(host[host.len - domain.len ..], domain);
    }
    return false;
}
pub fn originOf(url: []const u8) []const u8 {
    const p = splitUrl(url);
    var end = p.scheme.len + 3 + p.host.len;
    if (p.port) |port| end += 1 + port.len;
    if (end > url.len) end = url.len;
    return url[0..end];
}
fn removeDotSegments(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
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
pub fn resolveUrl(alloc: std.mem.Allocator, base: []const u8, ref: []const u8) ![]const u8 {
    var r = std.mem.trim(u8, ref, " \t\n\r");
    if (r.len == 0) return base;
    if (std.mem.indexOf(u8, r, "://") != null) return r;
    if (std.mem.indexOfScalar(u8, r, ':') != null) {
        const colon = std.mem.indexOfScalar(u8, r, ':').?;
        var scheme_ok = colon > 0;
        for (r[0..colon], 0..) |c, i| {
            const ok = if (i == 0) std.ascii.isAlphabetic(c) else std.ascii.isAlphanumeric(c) or c == '+' or c == '-' or c == '.';
            if (!ok) scheme_ok = false;
        }
        if (scheme_ok) return r;
    }
    const b = splitUrl(base);
    var out: std.Io.Writer.Allocating = .init(alloc);
    const w = &out.writer;
    try w.writeAll(b.scheme);
    try w.writeAll("://");
    try w.writeAll(b.host);
    if (b.port) |p| {
        try w.writeByte(':');
        try w.writeAll(p);
    }
    if (std.mem.startsWith(u8, r, "//")) {
        if (b.scheme.len == 0) return r;
        return std.mem.concat(alloc, u8, &.{ b.scheme, ":", r });
    }
    if (r[0] == '#') {
        try w.writeAll(if (b.path.len == 0) "/" else b.path);
        if (b.query) |q| {
            try w.writeByte('?');
            try w.writeAll(q);
        }
        try w.writeAll(r);
        return out.toOwnedSlice();
    }
    if (r[0] == '?') {
        try w.writeAll(if (b.path.len == 0) "/" else b.path);
        try w.writeAll(r);
        return out.toOwnedSlice();
    }
    var query_part: ?[]const u8 = null;
    var frag_part: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, r, '#')) |fi| {
        frag_part = r[fi + 1 ..];
        r = r[0..fi];
    }
    if (std.mem.indexOfScalar(u8, r, '?')) |qi| {
        query_part = r[qi + 1 ..];
        r = r[0..qi];
    }
    if (r.len > 0 and r[0] == '/') {
        try w.writeAll(try removeDotSegments(alloc, r));
    } else {
        const base_path = if (b.path.len == 0) "/" else b.path;
        const last = std.mem.lastIndexOfScalar(u8, base_path, '/') orelse 0;
        const merged = try std.mem.concat(alloc, u8, &.{ base_path[0 .. last + 1], r });
        try w.writeAll(try removeDotSegments(alloc, merged));
    }
    if (query_part) |q| {
        try w.writeByte('?');
        try w.writeAll(q);
    }
    if (frag_part) |f| {
        try w.writeByte('#');
        try w.writeAll(f);
    }
    return out.toOwnedSlice();
}

const Timer = struct { id: u32, deadline_ns: i64, interval_ns: i64 = 0, cb: js.Value, is_raf: bool = false };
const Listener = struct { type: []const u8, cb: js.Value, capture: bool = false };
const DomWrap = struct { page: *Page, node: *dom.Node };
const PageWrap = struct { page: *Page };
const StorageWrap = struct { page: *Page, session: bool };
const DatasetWrap = struct { page: *Page, node: *dom.Node };
const ClassListWrap = struct { page: *Page, node: *dom.Node };
const StyleWrap = struct { page: *Page, node: *dom.Node };
const HeadersWrap = struct { page: *Page, headers: []const Header };
const LocationWrap = struct { page: *Page };
const ImageWrap = struct { page: *Page, obj: *js.Object };

pub const FetchHookFn = *const fn (*anyopaque, *Context, []const u8, []const u8, []const Header, ?[]const u8) anyerror!Response;

fn tcpConnect(ctx: *Context, host: []const u8, port: u16) !std.Io.net.Stream {
    const hn = std.Io.net.HostName.init(host) catch return error.UnknownHostName;
    return hn.connect(ctx.io, port, .{ .mode = .stream });
}
const ProxyInfo = struct { host: []const u8, port: u16, auth: ?[]const u8 };
fn noProxyMatches(host: []const u8) bool {
    const raw = envVar("NO_PROXY") orelse envVar("no_proxy") orelse return false;
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |entry_raw| {
        const entry = std.mem.trim(u8, entry_raw, " ");
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;
        const suffix = if (entry[0] == '.') entry[1..] else entry;
        if (std.ascii.eqlIgnoreCase(host, suffix)) return true;
        if (host.len > suffix.len and std.ascii.endsWithIgnoreCase(host, suffix) and host[host.len - suffix.len - 1] == '.') return true;
    }
    return false;
}
fn proxyFor(alloc: std.mem.Allocator, scheme: []const u8, host: []const u8) ?ProxyInfo {
    if (noProxyMatches(host)) return null;
    const raw = envVar("SLEEPYCAT_PROXY") orelse blk: {
        if (std.mem.eql(u8, scheme, "https")) break :blk envVar("HTTPS_PROXY") orelse envVar("https_proxy");
        break :blk envVar("HTTP_PROXY") orelse envVar("http_proxy");
    } orelse return null;
    var rest = raw;
    if (std.mem.indexOf(u8, rest, "://")) |i| rest = rest[i + 3 ..];
    if (std.mem.indexOfScalar(u8, rest, '/')) |i| rest = rest[0..i];
    var auth: ?[]const u8 = null;
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |at| {
        auth = percentDecode(alloc, rest[0..at]) catch rest[0..at];
        rest = rest[at + 1 ..];
    }
    var phost = rest;
    var pport: u16 = 8080;
    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |ci| {
        phost = rest[0..ci];
        pport = std.fmt.parseInt(u16, rest[ci + 1 ..], 10) catch 8080;
    }
    if (phost.len == 0) return null;
    return .{ .host = phost, .port = pport, .auth = auth };
}
fn readLineAlloc(reader: *std.Io.Reader, alloc: std.mem.Allocator, max_len: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    while (out.items.len < max_len) {
        const b = reader.takeByte() catch {
            if (out.items.len == 0) return error.EndOfStream;
            break;
        };
        try out.append(alloc, b);
        if (b == '\n') break;
    }
    return out.toOwnedSlice(alloc);
}
fn readExactPage(reader: *std.Io.Reader, alloc: std.mem.Allocator, n: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var remaining = n;
    while (remaining > 0) {
        const chunk_len = @min(remaining, 8192);
        const chunk = reader.take(chunk_len) catch return error.EndOfStream;
        if (chunk.len == 0) return error.EndOfStream;
        try out.appendSlice(alloc, chunk);
        remaining -= chunk.len;
    }
    return out.toOwnedSlice(alloc);
}
fn h1Request(alloc: std.mem.Allocator, reader: *std.Io.Reader, writer: *std.Io.Writer, underlying: *std.Io.Writer, method: []const u8, path_q: []const u8, authority: []const u8, headers: []const Header, body: ?[]const u8) !Response {
    var head: std.Io.Writer.Allocating = .init(alloc);
    const hw = &head.writer;
    try hw.print("{s} {s} HTTP/1.1\r\n", .{ method, path_q });
    try hw.print("Host: {s}\r\n", .{authority});
    for (headers) |h| {
        try hw.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    if (body) |b| {
        try hw.print("Content-Length: {d}\r\n", .{b.len});
    }
    try hw.writeAll("\r\n");
    try writer.writeAll(try head.toOwnedSlice());
    if (body) |b| try writer.writeAll(b);
    try writer.flush();
    try underlying.flush();
    if (envVar("SLEEPYCAT_TLS_TRACE") != null) std.debug.print("h1 request sent\n", .{});

    const status_line = try readLineAlloc(reader, alloc, 8192);
    if (envVar("SLEEPYCAT_TLS_TRACE") != null) std.debug.print("h1 status: {s}", .{status_line});
    var status: u16 = 0;
    {
        var it = std.mem.tokenizeAny(u8, status_line, " ");
        _ = it.next();
        if (it.next()) |code_str| status = std.fmt.parseInt(u16, code_str, 10) catch 0;
    }
    var resp_headers: std.ArrayList(Header) = .empty;
    defer resp_headers.deinit(alloc);
    var content_length: ?usize = null;
    var chunked = false;
    while (true) {
        const line = try readLineAlloc(reader, alloc, 65536);
        const trimmed = std.mem.trimEnd(u8, line, "\r\n");
        if (trimmed.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse continue;
        const name = std.mem.trim(u8, trimmed[0..colon], " ");
        const value = std.mem.trim(u8, trimmed[colon + 1 ..], " ");
        try resp_headers.append(alloc, .{ .name = try alloc.dupe(u8, name), .value = try alloc.dupe(u8, value) });
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_length = std.fmt.parseInt(usize, value, 10) catch null;
        }
        if (std.ascii.eqlIgnoreCase(name, "transfer-encoding") and std.mem.indexOf(u8, value, "chunked") != null) {
            chunked = true;
        }
    }
    var body_out: std.ArrayList(u8) = .empty;
    defer body_out.deinit(alloc);
    if (!std.mem.eql(u8, method, "HEAD") and status != 204 and status != 304) {
        if (chunked) {
            while (true) {
                const size_line = try readLineAlloc(reader, alloc, 8192);
                const size_trimmed = std.mem.trimEnd(u8, size_line, "\r\n");
                const size_str = std.mem.trim(u8, size_trimmed, " ");
                const semi = std.mem.indexOfScalar(u8, size_str, ';') orelse size_str.len;
                const chunk_size = std.fmt.parseInt(usize, std.mem.trim(u8, size_str[0..semi], " "), 16) catch return error.InvalidChunkSize;
                if (chunk_size == 0) {
                    while (true) {
                        const trailer = try readLineAlloc(reader, alloc, 65536);
                        if (std.mem.trimEnd(u8, trailer, "\r\n").len == 0) break;
                    }
                    break;
                }
                const chunk = try readExactPage(reader, alloc, chunk_size);
                try body_out.appendSlice(alloc, chunk);
                const crlf = try readExactPage(reader, alloc, 2);
                _ = crlf;
            }
        } else if (content_length) |cl| {
            const data = try readExactPage(reader, alloc, cl);
            try body_out.appendSlice(alloc, data);
        } else {
            while (true) {
                const chunk = reader.take(8192) catch break;
                if (chunk.len == 0) break;
                try body_out.appendSlice(alloc, chunk);
                if (chunk.len < 8192) {
                    const more = reader.peekByte() catch break;
                    _ = more;
                }
            }
        }
    }
    return .{
        .status = status,
        .url = "",
        .body = try body_out.toOwnedSlice(alloc),
        .headers = try resp_headers.toOwnedSlice(alloc),
    };
}
fn decompressBody(alloc: std.mem.Allocator, body: []const u8, encoding: ?[]const u8) ![]const u8 {
    const enc_raw = encoding orelse return body;
    const enc_trim = std.mem.trim(u8, enc_raw, " ");
    if (enc_trim.len == 0 or std.ascii.eqlIgnoreCase(enc_trim, "identity")) return body;
    if (std.ascii.eqlIgnoreCase(enc_trim, "gzip") or std.ascii.eqlIgnoreCase(enc_trim, "x-gzip") or std.ascii.eqlIgnoreCase(enc_trim, "deflate")) {
        var br = std.Io.Reader.fixed(body);
        const window = try alloc.alloc(u8, std.compress.flate.max_window_len);
        const container: std.compress.flate.Container = if (std.ascii.eqlIgnoreCase(enc_trim, "deflate")) .zlib else .gzip;
        var dec = std.compress.flate.Decompress.init(&br, container, window);
        var aw: std.Io.Writer.Allocating = .init(alloc);
        _ = dec.reader.streamRemaining(&aw.writer) catch return error.DecompressionFailed;
        return aw.toOwnedSlice();
    }
    if (std.ascii.eqlIgnoreCase(enc_trim, "br")) {
        return brotli_mod.decompress(alloc, body) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.DecompressionFailed,
        };
    }
    if (std.ascii.eqlIgnoreCase(enc_trim, "zstd")) {
        var br = std.Io.Reader.fixed(body);
        const window = try alloc.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max);
        var dec = std.compress.zstd.Decompress.init(&br, window, .{});
        var aw: std.Io.Writer.Allocating = .init(alloc);
        _ = dec.reader.streamRemaining(&aw.writer) catch return error.DecompressionFailed;
        return aw.toOwnedSlice();
    }
    return error.UnsupportedCompression;
}
fn headerValueOf(headers: []const Header, name: []const u8) ?[]const u8 {
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    }
    return null;
}

pub const BindingCall = struct { name: []const u8, payload: []const u8 };
pub const NodeRect = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    cx: f64,
    cy: f64,
    cw: f64,
    ch: f64,
    bw: [4]f64,
    pad: [4]f64,
    ml: f64,
    mr: f64,
    mt: f64,
    mb: f64,
};
pub const RenderInputs = struct {
    styles: css.ComputedStyles,
    images: std.AutoHashMap(*dom.Node, imagemod.Image),
};
fn collectAuthorCss(page: *Page, alloc: std.mem.Allocator, node: *dom.Node, rules: *std.ArrayList(css.Rule), order: *usize, vw: f64, vh: f64) !void {
    if (node.kind == .element) {
        if (std.mem.eql(u8, node.tag, "style")) {
            const text = node.textContent(alloc) catch "";
            const parsed = try css.parseStylesheet(alloc, text, 1, vw, vh, order.*);
            order.* = parsed.next_order;
            for (parsed.rules) |r| try rules.append(alloc, r);
        } else if (std.mem.eql(u8, node.tag, "link")) {
            const rel = node.getAttr("rel") orelse "";
            var is_css = false;
            var tok = std.mem.tokenizeAny(u8, rel, " \t");
            while (tok.next()) |t| {
                if (std.ascii.eqlIgnoreCase(t, "stylesheet")) is_css = true;
            }
            if (is_css) {
                if (node.getAttr("href")) |href| {
                    if (resolveUrl(alloc, page.url, href)) |resolved| {
                        if (page.fetchRaw(resolved, "GET", &.{}, null)) |resp| {
                            const parsed = try css.parseStylesheet(alloc, resp.body, 1, vw, vh, order.*);
                            order.* = parsed.next_order;
                            for (parsed.rules) |r| try rules.append(alloc, r);
                        } else |_| {}
                    } else |_| {}
                }
            }
        }
    }
    for (node.children.items) |c| try collectAuthorCss(page, alloc, c, rules, order, vw, vh);
}
fn collectImages(page: *Page, alloc: std.mem.Allocator, node: *dom.Node, images: *std.AutoHashMap(*dom.Node, imagemod.Image)) void {
    if (node.kind == .element and std.mem.eql(u8, node.tag, "img")) {
        if (node.getAttr("src")) |src| {
            if (decodeImageBytes(page, alloc, src)) |im| {
                images.put(node, im) catch {};
            } else |_| {}
        }
    }
    for (node.children.items) |c| collectImages(page, alloc, c, images);
}
fn percentDecode(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '%' and i + 2 < s.len) {
            const hexv = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch 0;
            try out.append(alloc, hexv);
            i += 3;
        } else {
            try out.append(alloc, s[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}
fn dataUriBytes(alloc: std.mem.Allocator, uri: []const u8) ![]u8 {
    const comma = std.mem.indexOfScalar(u8, uri, ',') orelse return error.InvalidDataUri;
    const meta = uri[5..comma];
    const payload = uri[comma + 1 ..];
    if (std.mem.indexOf(u8, meta, "base64") != null) {
        const size = try std.base64.standard.Decoder.calcSizeForSlice(payload);
        const buf = try alloc.alloc(u8, size);
        try std.base64.standard.Decoder.decode(buf, payload);
        return buf;
    }
    return percentDecode(alloc, payload);
}
fn decodeImageBytes(page: *Page, alloc: std.mem.Allocator, src: []const u8) !imagemod.Image {
    if (std.mem.startsWith(u8, src, "data:")) {
        const bytes = try dataUriBytes(alloc, src);
        return imagemod.decode(alloc, bytes);
    }
    const resolved = try resolveUrl(page.alloc, page.url, src);
    const resp = try page.fetchRaw(resolved, "GET", &.{}, null);
    return imagemod.decode(alloc, resp.body);
}

const WsMsg = struct { opcode: u8, data: []u8 };
const WsConn = struct {
    page: *Page,
    obj: *js.Object,
    origin: []const u8,
    stream: std.Io.net.Stream,
    tcp_reader: std.Io.net.Stream.Reader,
    tcp_writer: std.Io.net.Stream.Writer,
    tls: ?*tls_client.Client = null,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    queue: std.ArrayList(WsMsg) = .empty,
    queue_lock: std.Io.Mutex = .init,
    send_lock: std.Io.Mutex = .init,
    thread: ?std.Thread = null,
    thread_done: std.atomic.Value(bool) = .init(false),
    joined: bool = false,
    open_fired: bool = false,
    error_pending: bool = false,
    reader_closed: bool = false,
    finished: bool = false,
    close_code: u16 = 1006,
    close_reason: []const u8 = "",
    has_stream: bool = true,
    frag_opcode: u8 = 0,
    frag_data: std.ArrayList(u8) = .empty,
};
fn wsWriteFrame(conn: *WsConn, opcode: u8, payload: []const u8) !void {
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(conn.page.alloc);
    try frame.append(conn.page.alloc, 0x80 | opcode);
    if (payload.len < 126) {
        try frame.append(conn.page.alloc, @intCast(0x80 | payload.len));
    } else if (payload.len <= 0xFFFF) {
        try frame.append(conn.page.alloc, 0x80 | 126);
        try frame.append(conn.page.alloc, @intCast((payload.len >> 8) & 0xFF));
        try frame.append(conn.page.alloc, @intCast(payload.len & 0xFF));
    } else {
        try frame.append(conn.page.alloc, 0x80 | 127);
        var nb: [8]u8 = undefined;
        std.mem.writeInt(u64, &nb, payload.len, .big);
        try frame.appendSlice(conn.page.alloc, &nb);
    }
    var mask: [4]u8 = undefined;
    std.Io.random(conn.page.ctx.io, &mask);
    try frame.appendSlice(conn.page.alloc, &mask);
    const base = frame.items.len;
    try frame.appendSlice(conn.page.alloc, payload);
    for (payload, 0..) |b, i| frame.items[base + i] = b ^ mask[i % 4];
    conn.send_lock.lock(conn.page.ctx.io) catch {};
    defer conn.send_lock.unlock(conn.page.ctx.io);
    try conn.writer.writeAll(frame.items);
    try conn.writer.flush();
}
const WsFrame = struct { opcode: u8, fin: bool, data: []u8 };
fn wsReadFrame(r: *std.Io.Reader, alloc: std.mem.Allocator) !WsFrame {
    var h: [2]u8 = undefined;
    try r.readSliceAll(&h);
    var len: u64 = h[1] & 0x7F;
    if (len == 126) {
        var b2: [2]u8 = undefined;
        try r.readSliceAll(&b2);
        len = std.mem.readInt(u16, &b2, .big);
    } else if (len == 127) {
        var b8: [8]u8 = undefined;
        try r.readSliceAll(&b8);
        len = std.mem.readInt(u64, &b8, .big);
    }
    var mask: [4]u8 = .{ 0, 0, 0, 0 };
    if (h[1] & 0x80 != 0) try r.readSliceAll(&mask);
    const data = try r.readAllocAll(alloc, @intCast(len));
    if (h[1] & 0x80 != 0) {
        for (data, 0..) |*b, i| b.* ^= mask[i % 4];
    }
    return .{ .opcode = h[0] & 0x0F, .fin = h[0] & 0x80 != 0, .data = data };
}
fn wsReaderMain(conn: *WsConn) void {
    defer conn.thread_done.store(true, .seq_cst);
    const alloc = conn.page.alloc;
    while (true) {
        const fr = wsReadFrame(conn.reader, alloc) catch break;
        switch (fr.opcode) {
            8 => {
                var code: u16 = 1005;
                var reason: []const u8 = "";
                if (fr.data.len >= 2) {
                    code = std.mem.readInt(u16, fr.data[0..2], .big);
                    reason = fr.data[2..];
                }
                conn.queue_lock.lock(conn.page.ctx.io) catch {};
                conn.close_code = code;
                conn.close_reason = reason;
                conn.queue_lock.unlock(conn.page.ctx.io);
                wsWriteFrame(conn, 8, fr.data) catch {};
                break;
            },
            9 => wsWriteFrame(conn, 0xA, fr.data) catch {},
            10 => {},
            1, 2 => {
                if (fr.fin) {
                    conn.queue_lock.lock(conn.page.ctx.io) catch {};
                    conn.queue.append(alloc, .{ .opcode = fr.opcode, .data = fr.data }) catch {};
                    conn.queue_lock.unlock(conn.page.ctx.io);
                } else {
                    conn.frag_opcode = fr.opcode;
                    conn.frag_data.appendSlice(alloc, fr.data) catch {};
                }
            },
            0 => {
                conn.frag_data.appendSlice(alloc, fr.data) catch {};
                if (fr.fin) {
                    const joined = conn.frag_data.toOwnedSlice(alloc) catch fr.data;
                    conn.queue_lock.lock(conn.page.ctx.io) catch {};
                    conn.queue.append(alloc, .{ .opcode = conn.frag_opcode, .data = joined }) catch {};
                    conn.queue_lock.unlock(conn.page.ctx.io);
                    conn.frag_opcode = 0;
                }
            },
            else => {},
        }
    }
    conn.queue_lock.lock(conn.page.ctx.io) catch {};
    conn.reader_closed = true;
    conn.queue_lock.unlock(conn.page.ctx.io);
}
pub const Page = struct {
    alloc: std.mem.Allocator,
    ctx: *Context,
    url: []const u8 = "about:blank",
    doc: ?*dom.Node = null,
    engine: ?*js.Engine = null,
    timers: std.ArrayList(Timer) = .empty,
    next_timer_id: u32 = 1,
    listeners: std.AutoHashMap(*dom.Node, std.ArrayList(Listener)) = undefined,
    window_listeners: std.ArrayList(Listener) = .empty,
    wrap_cache: std.AutoHashMap(*dom.Node, js.Value) = undefined,
    style_cache: std.AutoHashMap(*dom.Node, js.Value) = undefined,
    ready_state: []const u8 = "complete",
    last_eval_text: []const u8 = "",
    pending_nav: ?[]const u8 = null,
    init_scripts: std.ArrayList([]const u8) = .empty,
    deferred_scripts: std.ArrayList([]const u8) = .empty,
    viewport_w: u32 = 0,
    viewport_h: u32 = 0,
    fetch_hook: ?FetchHookFn = null,
    fetch_hook_ctx: ?*anyopaque = null,
    element_proto: ?*js.Object = null,
    doc_proto: ?*js.Object = null,
    text_proto: ?*js.Object = null,
    event_proto: ?*js.Object = null,
    font_ptr: ?*fontmod.Font = null,
    font_tried: bool = false,
    binding_calls: std.ArrayList(BindingCall) = .empty,
    workers: std.ArrayList(*WorkerState) = .empty,
    blob_urls: std.StringHashMap([]const u8) = undefined,
    blob_counter: u32 = 0,
    wasm_modules: std.ArrayList(*wasm.Module) = .empty,
    wasm_instances: std.ArrayList(*wasm.Instance) = .empty,
    focused: ?*dom.Node = null,
    wasm_memories: std.ArrayList(*wasm.Memory) = .empty,
    wasm_tables: std.ArrayList(*wasm.Table) = .empty,
    websockets: std.ArrayList(*WsConn) = .empty,

    pub fn init(alloc: std.mem.Allocator, ctx: *Context, url: []const u8) !Page {
        return .{
            .alloc = alloc,
            .ctx = ctx,
            .url = url,
            .listeners = std.AutoHashMap(*dom.Node, std.ArrayList(Listener)).init(alloc),
            .wrap_cache = std.AutoHashMap(*dom.Node, js.Value).init(alloc),
            .style_cache = std.AutoHashMap(*dom.Node, js.Value).init(alloc),
            .blob_urls = std.StringHashMap([]const u8).init(alloc),
            .viewport_w = ctx.screen_w,
            .viewport_h = ctx.screen_h,
        };
    }
    fn activate(self: *Page) void {
        active_page = self;
    }
    pub fn ensureEngine(self: *Page) !*js.Engine {
        if (self.engine) |e| return e;
        if (self.doc == null) {
            self.doc = try dom.newNode(self.alloc, .document, "");
        }
        const e = try js.Engine.create(self.alloc);
        self.engine = e;
        e.timer_hook = timerHookFn;
        e.timer_ctx = self;
        e.clear_timer_hook = clearTimerHookFn;
        e.fetch_hook = fetchHookFn;
        e.fetch_ctx = self;
        e.log_hook = logHookFn;
        e.log_ctx = self;
        e.binding_hook = bindingHookFn;
        e.binding_ctx = self;
        self.activate();
        try self.installGlobals(e);
        return e;
    }
    fn logHookFn(_: *anyopaque, msg: []const u8) void {
        std.debug.print("{s}\n", .{msg});
    }
    fn bindingNativeFn(e: *js.Engine, _: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
        if (e.binding_hook) |h| {
            if (e.binding_ctx) |c| h(c, e, args);
        }
        return .undefined;
    }
    fn bindingHookFn(ctx: *anyopaque, e: *js.Engine, args: []const js.Value) void {
        const self: *Page = @ptrCast(@alignCast(ctx));
        if (args.len == 0 or args[0] != .str) return;
        const name = args[0].str;
        const rest = args[1..];
        var payload: []const u8 = "";
        const json_obj = e.global.props.get("JSON") orelse {
            self.binding_calls.append(self.alloc, .{ .name = name, .payload = payload }) catch {};
            return;
        };
        if (json_obj == .obj) {
            if (json_obj.obj.props.get("stringify")) |f| {
                if (e.makeArray(rest)) |arr| {
                    if (js.callValue(e, f, .undefined, &.{.{ .obj = arr }})) |r| {
                        if (r == .str) payload = r.str;
                    } else |_| {}
                } else |_| {}
            }
        }
        self.binding_calls.append(self.alloc, .{ .name = name, .payload = payload }) catch {};
    }
    pub fn addBinding(self: *Page, name: []const u8) !void {
        const e = try self.ensureEngine();
        self.activate();
        const quoted = try std.json.Stringify.valueAlloc(self.alloc, name, .{});
        const src = try std.fmt.allocPrint(self.alloc, "globalThis[{s}] = function(...args) {{ return globalThis.__sleepycatBindingCall({s}, ...args); }};", .{ quoted, quoted });
        _ = js.evalScript(e, src) catch {};
    }
    pub fn removeBinding(self: *Page, name: []const u8) !void {
        const e = try self.ensureEngine();
        self.activate();
        const quoted = try std.json.Stringify.valueAlloc(self.alloc, name, .{});
        const src = try std.fmt.allocPrint(self.alloc, "delete globalThis[{s}];", .{quoted});
        _ = js.evalScript(e, src) catch {};
    }
    fn timerHookFn(ctx: *anyopaque, e: *js.Engine, cb: js.Value, delay: f64, interval: bool) u32 {
        _ = e;
        const self: *Page = @ptrCast(@alignCast(ctx));
        self.activate();
        const id = self.next_timer_id;
        self.next_timer_id += 1;
        const delay_ms: i64 = if (std.math.isNan(delay) or delay < 0) 0 else @intFromFloat(delay);
        const interval_ns: i64 = if (interval) @max(delay_ms, 1) * 1_000_000 else 0;
        self.timers.append(self.alloc, .{
            .id = id,
            .deadline_ns = js.nowNs() + delay_ms * 1_000_000,
            .interval_ns = interval_ns,
            .cb = cb,
        }) catch {};
        return id;
    }
    fn clearTimerHookFn(ctx: *anyopaque, id: u32) void {
        const self: *Page = @ptrCast(@alignCast(ctx));
        for (self.timers.items, 0..) |t, i| {
            if (t.id == id) {
                _ = self.timers.orderedRemove(i);
                return;
            }
        }
    }
    pub fn runUntilIdle(self: *Page, max_ms: u32) void {
        const e = self.engine orelse return;
        self.activate();
        const start = js.nowNs();
        var budget_ms: i64 = max_ms;
        var iterations: usize = 0;
        while (iterations < 2000) : (iterations += 1) {
            e.flushMicrotasks();
            if (self.pending_nav) |nav| {
                self.pending_nav = null;
                self.goto(nav) catch {};
                return;
            }
            self.pumpWorkers();
            self.pumpWebSockets();
            if (self.timers.items.len == 0) {
                if (!self.hasWorkerActivity() and !self.hasWsActivity()) break;
                const elapsed_w = @divTrunc(js.nowNs() - start, 1_000_000);
                if (elapsed_w >= budget_ms) break;
                std.Io.sleep(self.ctx.io, .fromMilliseconds(5), .awake) catch {};
                continue;
            }
            const now = js.nowNs();
            var earliest: ?usize = null;
            for (self.timers.items, 0..) |t, i| {
                if (earliest == null or t.deadline_ns < self.timers.items[earliest.?].deadline_ns) earliest = i;
            }
            const ei = earliest.?;
            const timer = self.timers.items[ei];
            if (timer.deadline_ns > now) {
                const wait_ns = timer.deadline_ns - now;
                const elapsed_ms = @divTrunc(js.nowNs() - start, 1_000_000);
                if (elapsed_ms >= budget_ms) break;
                var sleep_ms: u64 = @intCast(@min(@divTrunc(wait_ns, 1_000_000) + 1, budget_ms - elapsed_ms));
                if (self.hasWsActivity()) sleep_ms = @min(sleep_ms, 5);
                if (sleep_ms > 0) std.Io.sleep(self.ctx.io, .fromMilliseconds(@as(i64, @intCast(sleep_ms))), .awake) catch {};
                continue;
            }
            _ = self.timers.orderedRemove(ei);
            if (timer.interval_ns > 0) {
                var nt = timer;
                nt.deadline_ns = @max(timer.deadline_ns + timer.interval_ns, js.nowNs());
                self.timers.append(self.alloc, nt) catch {};
            }
            if (timer.is_raf) {
                _ = js.callValue(e, timer.cb, .{ .obj = e.global }, &.{.{ .num = e.nowMs() }}) catch |err| self.reportScriptError(err);
            } else {
                _ = js.callValue(e, timer.cb, .{ .obj = e.global }, &.{}) catch |err| self.reportScriptError(err);
            }
            budget_ms = @max(budget_ms, max_ms);
        }
        e.flushMicrotasks();
    }
    fn reportScriptError(self: *Page, err: anyerror) void {
        const e = self.engine orelse return;
        if (err == error.Throw) {
            const msg = js.toStringE(e, e.throw_value) catch "script error";
            std.debug.print("Uncaught (in Sleepycat): {s}\n", .{msg});
        }
    }
    pub fn fetchRaw(self: *Page, url: []const u8, method: []const u8, extra: []const Header, body: ?[]const u8) !Response {
        return self.fetchRawOpts(url, method, extra, body, true);
    }
    fn fetchOnce(self: *Page, url: []const u8, method: []const u8, extra: []const Header, body: ?[]const u8) !Response {
        const parts = splitUrl(url);
        const is_https = std.mem.eql(u8, parts.scheme, "https");
        if (!std.mem.eql(u8, parts.scheme, "http") and !is_https) return error.UnsupportedUrl;
        const default_port: u16 = if (is_https) 443 else 80;
        const port: u16 = if (parts.port) |ps| std.fmt.parseInt(u16, ps, 10) catch default_port else default_port;
        var final_headers: std.ArrayList(Header) = .empty;
        defer final_headers.deinit(self.alloc);
        try final_headers.append(self.alloc, .{ .name = "User-Agent", .value = self.ctx.user_agent });
        try final_headers.append(self.alloc, .{ .name = "Accept-Encoding", .value = "gzip, deflate, br, zstd" });
        try final_headers.append(self.alloc, .{ .name = "Connection", .value = "close" });
        var has_cookie = false;
        for (extra) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "cookie")) has_cookie = true;
            if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) continue;
            if (std.ascii.eqlIgnoreCase(h.name, "accept-encoding")) continue;
            if (std.ascii.eqlIgnoreCase(h.name, "host") or std.ascii.eqlIgnoreCase(h.name, "content-length") or std.ascii.eqlIgnoreCase(h.name, "connection")) continue;
            try final_headers.append(self.alloc, h);
        }
        if (!has_cookie) {
            if (try self.ctx.cookieHeader(url)) |ch| {
                try final_headers.append(self.alloc, .{ .name = "Cookie", .value = ch });
            }
        }
        const path_q = blk: {
            var aw: std.Io.Writer.Allocating = .init(self.alloc);
            try aw.writer.writeAll(if (parts.path.len == 0) "/" else parts.path);
            if (parts.query) |q| {
                try aw.writer.writeByte('?');
                try aw.writer.writeAll(q);
            }
            break :blk try aw.toOwnedSlice();
        };
        const authority = if (parts.port) |pt| try std.fmt.allocPrint(self.alloc, "{s}:{s}", .{ parts.host, pt }) else parts.host;
        const proxy = proxyFor(self.alloc, parts.scheme, parts.host);
        var stream = try tcpConnect(self.ctx, if (proxy) |p| p.host else parts.host, if (proxy) |p| p.port else port);
        defer stream.socket.close(self.ctx.io);
        const read_buf = try self.alloc.alloc(u8, 65536);
        const write_buf = try self.alloc.alloc(u8, 65536);
        var tcp_reader = stream.reader(self.ctx.io, read_buf);
        var tcp_writer = stream.writer(self.ctx.io, write_buf);
        if (proxy) |p| {
            if (is_https) {
                const target = try std.fmt.allocPrint(self.alloc, "{s}:{d}", .{ parts.host, port });
                try tcp_writer.interface.print("CONNECT {s} HTTP/1.1\r\nHost: {s}\r\n", .{ target, target });
                if (p.auth) |a| {
                    const enc = try b64Encode(self.alloc, a);
                    try tcp_writer.interface.print("Proxy-Authorization: Basic {s}\r\n", .{enc});
                }
                try tcp_writer.interface.writeAll("\r\n");
                try tcp_writer.interface.flush();
                const status_line = try readLineAlloc(&tcp_reader.interface, self.alloc, 8192);
                if (!std.mem.containsAtLeast(u8, status_line, 1, " 200")) return error.ProxyConnectFailed;
                while (true) {
                    const line = try readLineAlloc(&tcp_reader.interface, self.alloc, 8192);
                    if (std.mem.eql(u8, line, "\r\n") or std.mem.eql(u8, line, "\n") or line.len == 0) break;
                }
            }
        }
        if (is_https) {
            try self.ctx.ensureCa();
            var entropy: [tls_client.Client.Options.entropy_len]u8 = undefined;
            std.Io.random(self.ctx.io, &entropy);
            const tls_read = try self.alloc.alloc(u8, 32768);
            const tls_write = try self.alloc.alloc(u8, 32768);
            var alert_val: std.crypto.tls.Alert = undefined;
            var prof_use = tls_client.Profile.sleepycat;
            if (envVar("SLEEPYCAT_NO_H2") != null) prof_use.alpn = &.{"http/1.1"};
            var tls_c = tls_client.Client.init(&tcp_reader.interface, &tcp_writer.interface, .{
                .host = .{ .explicit = parts.host },
                .ca = .{ .bundle = .{ .gpa = self.alloc, .io = self.ctx.io, .lock = &self.ctx.ca_lock, .bundle = &self.ctx.ca_bundle } },
                .write_buffer = tls_write,
                .read_buffer = tls_read,
                .entropy = &entropy,
                .realtime_now = std.Io.Clock.real.now(self.ctx.io),
                .profile = if (envVar("SLEEPYCAT_TLS_DEFAULT")) |_| null else prof_use,
                .allow_truncation_attacks = true,
                .alert = &alert_val,
            }) catch |err| {
                std.debug.print("tls init failed: {s} alert={any} bundle={d}\n", .{ @errorName(err), alert_val.description, self.ctx.ca_bundle.map.count() });
                return err;
            };
            const negotiated = tls_c.negotiated_alpn orelse "";
            if (envVar("SLEEPYCAT_TLS_TRACE") != null) std.debug.print("tls ok negotiated={s}\n", .{negotiated});
            if (std.mem.eql(u8, negotiated, "h2")) {
                var h2_headers: std.ArrayList(http2.Header) = .empty;
                defer h2_headers.deinit(self.alloc);
                for (final_headers.items) |h| {
                    if (std.ascii.eqlIgnoreCase(h.name, "connection") or std.ascii.eqlIgnoreCase(h.name, "host") or std.ascii.eqlIgnoreCase(h.name, "transfer-encoding")) continue;
                    try h2_headers.append(self.alloc, .{ .name = h.name, .value = h.value });
                }
                const r2 = try http2.request(self.alloc, &tls_c.reader, &tls_c.writer, &tcp_writer.interface, .{
                    .method = method,
                    .path = path_q,
                    .authority = authority,
                    .scheme = "https",
                    .headers = h2_headers.items,
                    .body = body,
                });
                var hdrs: std.ArrayList(Header) = .empty;
                defer hdrs.deinit(self.alloc);
                for (r2.headers) |h| try hdrs.append(self.alloc, .{ .name = h.name, .value = h.value });
                return .{
                    .status = r2.status,
                    .url = url,
                    .body = r2.body,
                    .headers = try hdrs.toOwnedSlice(self.alloc),
                };
            }
            var resp = try h1Request(self.alloc, &tls_c.reader, &tls_c.writer, &tcp_writer.interface, method, path_q, authority, final_headers.items, body);
            resp.url = url;
            return resp;
        }
        const req_path = if (proxy != null) try std.fmt.allocPrint(self.alloc, "{s}://{s}{s}", .{ parts.scheme, authority, path_q }) else path_q;
        var resp = try h1Request(self.alloc, &tcp_reader.interface, &tcp_writer.interface, &tcp_writer.interface, method, req_path, authority, final_headers.items, body);
        resp.url = url;
        return resp;
    }
    fn fetchRawOpts(self: *Page, url: []const u8, method: []const u8, extra: []const Header, body: ?[]const u8, check_robots: bool) !Response {
        if (self.fetch_hook) |hook| {
            return hook(self.fetch_hook_ctx.?, self.ctx, url, method, extra, body);
        }
        if (check_robots and self.ctx.obey_robots) {
            try self.checkRobots(url);
        }
        var cur_url = url;
        var cur_method = method;
        var cur_body = body;
        var redirects: usize = 0;
        while (true) {
            var resp = try self.fetchOnce(cur_url, cur_method, extra, cur_body);
            for (resp.headers) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "set-cookie")) {
                    try self.ctx.addCookieFromHeader(h.value, cur_url);
                }
            }
            const loc = headerValueOf(resp.headers, "location");
            const is_redirect = resp.status == 301 or resp.status == 302 or resp.status == 303 or resp.status == 307 or resp.status == 308;
            if (is_redirect and loc != null) {
                if (redirects >= 5) return error.TooManyRedirects;
                redirects += 1;
                const next = try resolveUrl(self.alloc, cur_url, loc.?);
                if (resp.status == 303 or ((resp.status == 301 or resp.status == 302) and !std.mem.eql(u8, cur_method, "GET") and !std.mem.eql(u8, cur_method, "HEAD"))) {
                    cur_method = "GET";
                    cur_body = null;
                }
                cur_url = next;
                continue;
            }
            resp.url = cur_url;
            resp.body = try decompressBody(self.alloc, resp.body, headerValueOf(resp.headers, "content-encoding"));
            return resp;
        }
    }
    fn checkRobots(self: *Page, url: []const u8) error{RobotsBlocked, OutOfMemory}!void {
        const parts = splitUrl(url);
        if (parts.host.len == 0) return;
        const origin = try std.fmt.allocPrint(self.alloc, "{s}://{s}", .{ parts.scheme, parts.host });
        const disallows = blk: {
            if (self.ctx.robots_cache.get(origin)) |list| break :blk list;
            var list: std.ArrayList([]const u8) = .empty;
            const robots_url = try std.mem.concat(self.alloc, u8, &.{ origin, "/robots.txt" });
            const resp = self.fetchRawOpts(robots_url, "GET", &.{}, null, false) catch return;
            if (resp.status == 200) {
                var star = false;
                var lines = std.mem.splitScalar(u8, resp.body, '\n');
                while (lines.next()) |line_raw| {
                    const line = std.mem.trim(u8, line_raw, " \t\r");
                    if (line.len == 0 or line[0] == '#') continue;
                    const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                    const field = std.ascii.lowerString(try self.alloc.dupe(u8, std.mem.trim(u8, line[0..colon], " ")), std.mem.trim(u8, line[0..colon], " "));
                    const value = std.mem.trim(u8, line[colon + 1 ..], " ");
                    if (std.mem.eql(u8, field, "user-agent")) {
                        star = std.mem.eql(u8, value, "*");
                    } else if (std.mem.eql(u8, field, "disallow") and star) {
                        if (value.len > 0) try list.append(self.alloc, try self.alloc.dupe(u8, value));
                    }
                }
            }
            try self.ctx.robots_cache.put(origin, list);
            break :blk list;
        };
        const path = if (parts.path.len == 0) "/" else parts.path;
        for (disallows.items) |d| {
            if (std.mem.startsWith(u8, path, d)) return error.RobotsBlocked;
        }
    }
    fn scriptHookFn(ctx: *anyopaque, script: *dom.Node) void {
        const self: *Page = @ptrCast(@alignCast(ctx));
        self.activate();
        self.execScriptNode(script) catch |err| self.reportScriptError(err);
    }
    fn execScriptNode(self: *Page, script: *dom.Node) !void {
        const e = self.engine orelse return;
        const type_attr = script.getAttr("type") orelse "";
        const t = std.mem.trim(u8, type_attr, " \t");
        var lower_buf: [64]u8 = undefined;
        const t_lower = if (t.len <= lower_buf.len) blk: {
            @memcpy(lower_buf[0..t.len], t);
            _ = std.ascii.lowerString(lower_buf[0..t.len], lower_buf[0..t.len]);
            break :blk lower_buf[0..t.len];
        } else t;
        const is_module = std.mem.eql(u8, t_lower, "module");
        const js_types = [_][]const u8{ "", "text/javascript", "application/javascript", "text/ecmascript", "application/ecmascript", "module" };
        var allowed = false;
        for (js_types) |jt| if (std.mem.eql(u8, t_lower, jt)) {
            allowed = true;
        };
        if (!allowed) return;
        if (script.getAttr("src")) |src| {
            const resolved = try resolveUrl(self.alloc, self.url, src);
            if (is_module or script.hasAttr("defer")) {
                try self.deferred_scripts.append(self.alloc, resolved);
                return;
            }
            const resp = self.fetchRaw(resolved, "GET", &.{}, null) catch |err| {
                std.debug.print("failed to load script {s}: {s}\n", .{ resolved, @errorName(err) });
                return;
            };
            _ = js.evalScript(e, resp.body) catch |err| {
                self.reportScriptError(err);
                return;
            };
            return;
        }
        if (is_module) {
            const code = try script.textContent(self.alloc);
            try self.deferred_scripts.append(self.alloc, code);
            return;
        }
        const code = try script.textContent(self.alloc);
        if (code.len == 0) return;
        _ = js.evalScript(e, code) catch |err| {
            self.reportScriptError(err);
        };
    }
    pub fn loadHtml(self: *Page, html: []const u8, base_url: []const u8) !void {
        self.stopWebSockets();
        self.url = base_url;
        self.timers.clearRetainingCapacity();
        self.deferred_scripts.clearRetainingCapacity();
        self.pending_nav = null;
        self.listeners.clearRetainingCapacity();
        self.window_listeners.clearRetainingCapacity();
        self.wrap_cache.clearRetainingCapacity();
        self.style_cache.clearRetainingCapacity();
        self.doc = try dom.newNode(self.alloc, .document, "");
        self.engine = null;
        const e = try self.ensureEngine();
        self.ready_state = "loading";
        const doc = try dom.parseInto(self.alloc, html, .{ .ctx = self, .func = scriptHookFn }, self.doc.?);
        self.activate();
        if (self.deferred_scripts.items.len > 0) {
            var deferred = self.deferred_scripts;
            self.deferred_scripts = .empty;
            defer deferred.deinit(self.alloc);
            for (deferred.items) |entry| {
                if (std.mem.startsWith(u8, entry, "http://") or std.mem.startsWith(u8, entry, "https://")) {
                    const resp = self.fetchRaw(entry, "GET", &.{}, null) catch continue;
                    _ = js.evalScript(e, resp.body) catch |err| self.reportScriptError(err);
                } else {
                    _ = js.evalScript(e, entry) catch |err| self.reportScriptError(err);
                }
            }
        }
        for (self.init_scripts.items) |src_code| {
            _ = js.evalScript(e, src_code) catch |err| self.reportScriptError(err);
        }
        self.ready_state = "interactive";
        _ = self.dispatchOnNode(doc, "DOMContentLoaded", true);
        self.ready_state = "complete";
        self.dispatchWindowEvent("load");
        self.runUntilIdle(3000);
    }
    pub fn goto(self: *Page, url: []const u8) !void {
        if (std.mem.startsWith(u8, url, "data:")) {
            const body = try dataUriBytes(self.alloc, url);
            try self.loadHtml(body, url);
            return;
        }
        if (std.mem.eql(u8, url, "about:blank")) {
            try self.loadHtml("", url);
            return;
        }
        if (std.mem.startsWith(u8, url, "file:")) {
            var rest = url[5..];
            if (std.mem.startsWith(u8, rest, "//")) rest = rest[2..];
            if (rest.len > 2 and rest[0] == '/' and rest[2] == ':') rest = rest[1..];
            const path = try percentDecode(self.alloc, rest);
            var f = try std.Io.Dir.openFileAbsolute(self.ctx.io, path, .{});
            defer f.close(self.ctx.io);
            const st = try f.stat(self.ctx.io);
            var rbuf: [8192]u8 = undefined;
            var reader = f.reader(self.ctx.io, &rbuf);
            const body = try reader.interface.readAllocAll(self.alloc, @intCast(st.size));
            try self.loadHtml(body, url);
            return;
        }
        const resolved = try resolveUrl(self.alloc, self.url, url);
        const resp = try self.fetchRaw(resolved, "GET", &.{}, null);
        try self.loadHtml(resp.body, resp.url);
    }
    fn cachedFont(self: *Page) ?*fontmod.Font {
        if (!self.font_tried) {
            self.font_tried = true;
            self.font_ptr = fontmod.loadDefault(self.alloc, self.ctx.io);
        }
        return self.font_ptr;
    }
    fn buildRenderInputs(self: *Page, alloc: std.mem.Allocator, fetch_images: bool) !RenderInputs {
        const vw: f64 = @floatFromInt(@max(1, self.viewport_w));
        const vh: f64 = @floatFromInt(@max(1, self.viewport_h));
        const doc = self.doc orelse return .{
            .styles = .{ .alloc = alloc, .map = std.AutoHashMap(*dom.Node, css.Style).init(alloc) },
            .images = std.AutoHashMap(*dom.Node, imagemod.Image).init(alloc),
        };
        const ua = try css.parseStylesheet(alloc, css.ua_css, 0, vw, vh, 0);
        var author_rules: std.ArrayList(css.Rule) = .empty;
        defer author_rules.deinit(alloc);
        var order: usize = 0;
        try collectAuthorCss(self, alloc, doc, &author_rules, &order, vw, vh);
        const styles = try css.computeStyles(alloc, doc, ua.rules, author_rules.items);
        var images = std.AutoHashMap(*dom.Node, imagemod.Image).init(alloc);
        if (fetch_images) collectImages(self, alloc, doc, &images);
        return .{ .styles = styles, .images = images };
    }
    pub const FramebufferData = struct { rgba: []u8, w: u32, h: u32 };
    pub fn captureFramebuffer(self: *Page, out_alloc: std.mem.Allocator) !FramebufferData {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var inputs = try self.buildRenderInputs(alloc, true);
        const vw: usize = @max(1, self.viewport_w);
        const vh: usize = @max(1, self.viewport_h);
        const res = try render.renderToFramebuffer(alloc, self.doc orelse return error.NoDocument, &inputs.styles, vw, vh, self.cachedFont(), &inputs.images);
        return .{ .rgba = try out_alloc.dupe(u8, res.rgba), .w = @intCast(res.w), .h = @intCast(res.h) };
    }
    pub fn captureScreenshotPng(self: *Page, out_alloc: std.mem.Allocator, clip: ?render.Clip) ![]u8 {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var inputs = try self.buildRenderInputs(alloc, true);
        const vw: usize = @max(1, self.viewport_w);
        const vh: usize = @max(1, self.viewport_h);
        const res = try render.renderDocument(alloc, self.doc orelse return error.NoDocument, &inputs.styles, vw, vh, self.cachedFont(), &inputs.images, clip);
        return try out_alloc.dupe(u8, res.png);
    }
    pub fn elementAtPoint(self: *Page, x: f64, y: f64) ?*dom.Node {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var inputs = self.buildRenderInputs(alloc, false) catch return null;
        const doc = self.doc orelse return null;
        const root = render.layoutDocument(alloc, doc, &inputs.styles, @max(1, self.viewport_w), @max(1, self.viewport_h), self.cachedFont(), &inputs.images) catch return null;
        return hitTestBox(root, x, y);
    }
    fn hitTestBox(box: *render.Box, x: f64, y: f64) ?*dom.Node {
        if (x < box.x or y < box.y or x >= box.x + box.w or y >= box.y + box.h) return null;
        var i = box.children.items.len;
        while (i > 0) {
            i -= 1;
            if (hitTestBox(box.children.items[i], x, y)) |n| return n;
        }
        if (box.node) |n| {
            if (n.kind == .element and !box.style.visibility_hidden) return n;
        }
        return null;
    }
    pub fn computedStyleValue(self: *Page, e: *js.Engine, node: *dom.Node) !js.Value {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var inputs = self.buildRenderInputs(alloc, false) catch return .{ .obj = try e.makeObject(e.obj_proto) };
        const doc = self.doc orelse return .{ .obj = try e.makeObject(e.obj_proto) };
        const root = render.layoutDocument(alloc, doc, &inputs.styles, @max(1, self.viewport_w), @max(1, self.viewport_h), self.cachedFont(), &inputs.images) catch null;
        const box = if (root) |r| render.findBox(r, node) else null;
        const st = inputs.styles.map.get(node) orelse css.Style{};
        const o = try e.makeObject(e.obj_proto);
        const px = struct {
            fn f(ee: *js.Engine, v: f64) ![]const u8 {
                return try std.fmt.allocPrint(ee.alloc, "{s}px", .{try js.numToString(ee, v)});
            }
        };
        const disp_name: []const u8 = switch (st.display) {
            .block => "block",
            .inl => "inline",
            .inline_block => "inline-block",
            .flex => "flex",
            .none => "none",
        };
        try o.props.put("display", .{ .str = disp_name });
        try o.props.put("visibility", .{ .str = if (st.visibility_hidden) "hidden" else "visible" });
        try o.props.put("opacity", .{ .str = try js.numToString(e, st.opacity) });
        const pos_name: []const u8 = switch (st.position) {
            .static => "static",
            .relative => "relative",
            .absolute => "absolute",
            .fixed => "fixed",
        };
        try o.props.put("position", .{ .str = pos_name });
        const color_str = try std.fmt.allocPrint(e.alloc, "rgb({d}, {d}, {d})", .{ st.color.r, st.color.g, st.color.b });
        try o.props.put("color", .{ .str = color_str });
        const bg_str: []const u8 = if (st.background) |c| blk: {
            if (c.a == 255) break :blk try std.fmt.allocPrint(e.alloc, "rgb({d}, {d}, {d})", .{ c.r, c.g, c.b });
            break :blk try std.fmt.allocPrint(e.alloc, "rgba({d}, {d}, {d}, {s})", .{ c.r, c.g, c.b, try js.numToString(e, @as(f64, @floatFromInt(c.a)) / 255.0) });
        } else "rgba(0, 0, 0, 0)";
        try o.props.put("background-color", .{ .str = bg_str });
        try o.props.put("font-size", .{ .str = try px.f(e, st.font_size) });
        try o.props.put("line-height", .{ .str = try px.f(e, st.font_size * st.line_height) });
        const bold_tags = [_][]const u8{ "b", "strong", "h1", "h2", "h3", "h4", "h5", "h6" };
        var is_bold = false;
        for (bold_tags) |bt| {
            if (std.mem.eql(u8, node.tag, bt)) is_bold = true;
        }
        try o.props.put("font-weight", .{ .str = if (is_bold) "700" else "400" });
        try o.props.put("font-family", .{ .str = "sans-serif" });
        try o.props.put("text-align", .{ .str = switch (st.text_align) {
            .left => "left",
            .right => "right",
            .center => "center",
        } });
        try o.props.put("cursor", .{ .str = "auto" });
        try o.props.put("transform", .{ .str = "none" });
        try o.props.put("overflow-x", .{ .str = "visible" });
        try o.props.put("overflow-y", .{ .str = "visible" });
        try o.props.put("box-sizing", .{ .str = "content-box" });
        const cw = if (box) |b| b.cw else @as(f64, 0);
        const ch = if (box) |b| b.ch else @as(f64, 0);
        try o.props.put("width", .{ .str = try px.f(e, cw) });
        try o.props.put("height", .{ .str = try px.f(e, ch) });
        const margins = if (box) |b| [_]f64{ b.mt, b.mr, b.mb, b.ml } else st.margin;
        const sides = [_][]const u8{ "top", "right", "bottom", "left" };
        for (sides, 0..) |side, i| {
            try o.props.put(try std.fmt.allocPrint(e.alloc, "margin-{s}", .{side}), .{ .str = try px.f(e, margins[i]) });
            try o.props.put(try std.fmt.allocPrint(e.alloc, "padding-{s}", .{side}), .{ .str = try px.f(e, st.padding[i]) });
            try o.props.put(try std.fmt.allocPrint(e.alloc, "border-{s}-width", .{side}), .{ .str = try px.f(e, st.border_w[i]) });
        }
        try o.props.put("gap", .{ .str = try px.f(e, st.gap) });
        try o.props.put("flex-direction", .{ .str = if (st.flex_direction == .column) "column" else "row" });
        return .{ .obj = o };
    }
    pub fn isCheckVisible(self: *Page, node: *dom.Node) bool {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var inputs = self.buildRenderInputs(alloc, false) catch return false;
        const doc = self.doc orelse return false;
        const root = render.layoutDocument(alloc, doc, &inputs.styles, @max(1, self.viewport_w), @max(1, self.viewport_h), self.cachedFont(), &inputs.images) catch return false;
        const b = render.findBox(root, node) orelse return false;
        if (b.w <= 0 or b.h <= 0) return false;
        var cur: ?*dom.Node = node;
        while (cur) |n| {
            if (n.kind == .element) {
                const st = inputs.styles.map.get(n) orelse break;
                if (st.display == .none or st.visibility_hidden) return false;
            }
            cur = n.parent;
        }
        return true;
    }
    pub fn nodeRect(self: *Page, node: *dom.Node) ?NodeRect {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var inputs = self.buildRenderInputs(alloc, false) catch return null;
        const doc = self.doc orelse return null;
        const root = render.layoutDocument(alloc, doc, &inputs.styles, @max(1, self.viewport_w), @max(1, self.viewport_h), self.cachedFont(), &inputs.images) catch return null;
        const b = render.findBox(root, node) orelse return null;
        const st = b.style;
        return .{
            .x = b.x,
            .y = b.y,
            .w = b.w,
            .h = b.h,
            .cx = b.x + st.border_w[3] + st.padding[3],
            .cy = b.y + st.border_w[0] + st.padding[0],
            .cw = b.cw,
            .ch = b.ch,
            .bw = st.border_w,
            .pad = st.padding,
            .ml = b.ml,
            .mr = b.mr,
            .mt = b.mt,
            .mb = b.mb,
        };
    }
    fn wsConnFor(self: *Page, obj: *js.Object) ?*WsConn {
        for (self.websockets.items) |c| {
            if (c.obj == obj) return c;
        }
        return null;
    }
    fn hasWsActivity(self: *Page) bool {
        for (self.websockets.items) |c| {
            if (!c.finished) return true;
        }
        return false;
    }
    fn stopWebSockets(self: *Page) void {
        for (self.websockets.items) |c| {
            if (c.has_stream) c.stream.shutdown(self.ctx.io, .both) catch {};
        }
        for (self.websockets.items) |c| {
            if (c.thread) |th| {
                th.join();
                c.thread = null;
                c.joined = true;
            }
        }
        self.websockets.clearRetainingCapacity();
    }
    pub fn pumpWebSockets(self: *Page) void {
        const e = self.engine orelse return;
        self.activate();
        var i: usize = 0;
        while (i < self.websockets.items.len) {
            const conn = self.websockets.items[i];
            if (!conn.open_fired and !conn.error_pending) {
                conn.open_fired = true;
                conn.obj.props.put("readyState", .{ .num = 1 }) catch {};
                fireWs(self, e, conn.obj, "open", null);
            }
            var msgs: std.ArrayList(WsMsg) = .empty;
            {
                conn.queue_lock.lock(conn.page.ctx.io) catch {};
                std.mem.swap(std.ArrayList(WsMsg), &msgs, &conn.queue);
                conn.queue_lock.unlock(conn.page.ctx.io);
            }
            defer msgs.deinit(self.alloc);
            for (msgs.items) |m| {
                const ev = self.makeEvent("message", false) catch continue;
                if (ev == .obj) {
                    ev.obj.props.put("target", .{ .obj = conn.obj }) catch {};
                    ev.obj.props.put("origin", .{ .str = conn.origin }) catch {};
                    ev.obj.props.put("lastEventId", .{ .str = "" }) catch {};
                    if (m.opcode == 1) {
                        ev.obj.props.put("data", .{ .str = m.data }) catch {};
                    } else {
                        const bt = conn.obj.props.get("binaryType") orelse js.Value{ .str = "blob" };
                        if (bt == .str and std.mem.eql(u8, bt.str, "arraybuffer")) {
                            var items: std.ArrayList(js.Value) = .empty;
                            defer items.deinit(self.alloc);
                            for (m.data) |b| items.append(self.alloc, .{ .num = @floatFromInt(b) }) catch {};
                            const arr = e.makeArray(items.items) catch continue;
                            arr.kind_tag = "ArrayBuffer";
                            ev.obj.props.put("data", .{ .obj = arr }) catch {};
                        } else {
                            const blob = self.makeBlob(m.data, "") catch continue;
                            ev.obj.props.put("data", blob) catch {};
                        }
                    }
                }
                fireWs(self, e, conn.obj, "message", ev);
            }
            const closed_now = blk: {
                conn.queue_lock.lock(conn.page.ctx.io) catch {};
                defer conn.queue_lock.unlock(conn.page.ctx.io);
                break :blk conn.reader_closed;
            };
            if (closed_now and !conn.finished) {
                conn.finished = true;
                if (conn.error_pending) fireWs(self, e, conn.obj, "error", null);
                const ev = self.makeEvent("close", false) catch .undefined;
                var code: u16 = 1006;
                var reason: []const u8 = "";
                {
                    conn.queue_lock.lock(conn.page.ctx.io) catch {};
                    code = conn.close_code;
                    reason = conn.close_reason;
                    conn.queue_lock.unlock(conn.page.ctx.io);
                }
                if (ev == .obj) {
                    ev.obj.props.put("target", .{ .obj = conn.obj }) catch {};
                    ev.obj.props.put("code", .{ .num = @floatFromInt(code) }) catch {};
                    ev.obj.props.put("reason", .{ .str = reason }) catch {};
                    ev.obj.props.put("wasClean", .{ .bool = code != 1006 }) catch {};
                }
                conn.obj.props.put("readyState", .{ .num = 3 }) catch {};
                fireWs(self, e, conn.obj, "close", ev);
                if (!conn.joined and conn.thread_done.load(.seq_cst)) {
                    if (conn.thread) |th| th.join();
                    conn.thread = null;
                    conn.joined = true;
                }
                _ = self.websockets.swapRemove(i);
                continue;
            }
            i += 1;
        }
    }
    pub fn pumpWorkers(self: *Page) void {
        self.activate();
        var i: usize = 0;
        while (i < self.workers.items.len) : (i += 1) {
            const state = self.workers.items[i];
            if (state.terminated) continue;
            pumpWorkerToMain(state);
            pumpWorkerToWorker(state);
            pumpWorkerTimers(state);
            pumpWorkerToMain(state);
        }
    }
    pub fn hasWorkerActivity(self: *Page) bool {
        for (self.workers.items) |s| {
            if (s.terminated) continue;
            if (s.to_main.items.len > 0 or s.to_worker.items.len > 0 or s.timers.items.len > 0) return true;
        }
        return false;
    }
    pub fn eval(self: *Page, code: []const u8) !js.Value {
        const e = try self.ensureEngine();
        self.activate();
        const result = js.evalScript(e, code) catch |err| {
            if (err == error.Throw) {
                self.last_eval_text = js.toStringE(e, e.throw_value) catch "error";
            } else {
                self.last_eval_text = @errorName(err);
            }
            return err;
        };
        self.last_eval_text = js.toStringE(e, result) catch "";
        e.flushMicrotasks();
        self.pumpWorkers();
        self.pumpWebSockets();
        e.flushMicrotasks();
        return result;
    }
    pub fn clickNode(self: *Page, node: *dom.Node) void {
        self.activate();
        _ = self.dispatchWithTarget(node, "click", true);
        if (node.kind == .element and std.mem.eql(u8, node.tag, "a")) {
            if (node.getAttr("href")) |href| {
                if (href.len > 0 and href[0] != '#') {
                    self.pending_nav = resolveUrl(self.alloc, self.url, href) catch href;
                }
            }
        }
        if (self.engine) |e| e.flushMicrotasks();
    }
    pub fn setViewport(self: *Page, w: u32, h: u32) !void {
        self.viewport_w = w;
        self.viewport_h = h;
        if (self.engine) |e| {
            try e.global.props.put("innerWidth", .{ .num = @floatFromInt(w) });
            try e.global.props.put("innerHeight", .{ .num = @floatFromInt(h) });
        }
    }
    pub fn setUserAgent(self: *Page, ua: []const u8) !void {
        self.ctx.user_agent = try self.alloc.dupe(u8, ua);
        if (self.engine) |e| {
            if (e.global.props.get("navigator")) |nav| {
                if (nav == .obj) try nav.obj.props.put("userAgent", .{ .str = ua });
            }
        }
    }
    pub fn addInitScript(self: *Page, source: []const u8) !void {
        try self.init_scripts.append(self.alloc, source);
    }
    pub fn query(self: *Page, selector: []const u8) !?*dom.Node {
        const doc = self.doc orelse return null;
        return dom.querySelector(self.alloc, doc, selector);
    }
    pub fn dispatchOnNode(self: *Page, node: *dom.Node, type_name: []const u8, bubbles: bool) js.Value {
        return self.dispatchWithTarget(node, type_name, bubbles);
    }
    pub fn dispatchWindowEvent(self: *Page, type_name: []const u8) void {
        const e = self.engine orelse return;
        const ev = self.makeEvent(type_name, true) catch return;
        if (ev != .obj) return;
        self.activate();
        const listeners = self.window_listeners.items;
        for (listeners) |l| {
            if (!std.mem.eql(u8, l.type, type_name)) continue;
            _ = js.callValue(e, l.cb, .{ .obj = e.global }, &.{ev}) catch |err| self.reportScriptError(err);
        }
    }
    fn dispatchWithTarget(self: *Page, target: *dom.Node, type_name: []const u8, bubbles: bool) js.Value {
        const e = self.engine orelse return .undefined;
        self.activate();
        const ev = self.makeEvent(type_name, bubbles) catch return .undefined;
        if (ev != .obj) return .undefined;
        ev.obj.props.put("target", self.wrapNode(target)) catch {};
        var path: std.ArrayList(*dom.Node) = .empty;
        defer path.deinit(self.alloc);
        var cur: ?*dom.Node = target;
        while (cur) |n| {
            path.append(self.alloc, n) catch {};
            if (!bubbles) break;
            cur = n.parent;
        }
        for (path.items) |n| {
            ev.obj.props.put("currentTarget", self.wrapNode(n)) catch {};
            if (self.listeners.get(n)) |list| {
                for (list.items) |l| {
                    if (!std.mem.eql(u8, l.type, type_name)) continue;
                    _ = js.callValue(e, l.cb, self.wrapNode(n), &.{ev}) catch |err| self.reportScriptError(err);
                }
            }
            if (std.fmt.allocPrint(self.alloc, "on{s}", .{type_name}) catch null) |nm| {
                const wv = self.wrapNode(n);
                if (wv == .obj and wv.obj.func == null) {
                    if (wv.obj.props.get(nm)) |h| {
                        if (h == .obj and h.obj.func != null) {
                            _ = js.callValue(e, h, wv, &.{ev}) catch |err| self.reportScriptError(err);
                        }
                    }
                }
            }
            if (ev.obj.props.get("__stop")) |sv| {
                if (sv == .bool and sv.bool) break;
            }
        }
        if (bubbles) {
            ev.obj.props.put("currentTarget", .{ .obj = e.global }) catch {};
            for (self.window_listeners.items) |l| {
                if (!std.mem.eql(u8, l.type, type_name)) continue;
                _ = js.callValue(e, l.cb, .{ .obj = e.global }, &.{ev}) catch |err| self.reportScriptError(err);
            }
        }
        return ev;
    }
    pub fn makeEvent(self: *Page, type_name: []const u8, bubbles: bool) !js.Value {
        const e = self.engine orelse return error.Throw;
        const o = try e.makeObject(self.event_proto orelse e.obj_proto);
        try o.props.put("type", .{ .str = type_name });
        try o.props.put("bubbles", .{ .bool = bubbles });
        try o.props.put("cancelable", .{ .bool = true });
        try o.props.put("defaultPrevented", .{ .bool = false });
        try o.props.put("target", .null);
        try o.props.put("currentTarget", .null);
        try o.props.put("timeStamp", .{ .num = e.nowMs() });
        try o.props.put("__stop", .{ .bool = false });
        return .{ .obj = o };
    }
    pub fn wrapNode(self: *Page, node: *dom.Node) js.Value {
        if (self.wrap_cache.get(node)) |v| return v;
        const e = self.engine orelse return .undefined;
        const o = e.makeObject(null) catch return .undefined;
        const w = self.alloc.create(DomWrap) catch return .undefined;
        w.* = .{ .page = self, .node = node };
        o.kind_tag = "Node";
        o.host = .{ .ptr = w, .vt = &dom_vtable };
        o.proto = switch (node.kind) {
            .text, .comment => self.text_proto orelse e.obj_proto,
            .document => self.doc_proto orelse e.obj_proto,
            else => self.element_proto orelse e.obj_proto,
        };
        const v: js.Value = .{ .obj = o };
        self.wrap_cache.put(node, v) catch {};
        return v;
    }
    fn getStyleObject(self: *Page, node: *dom.Node) !js.Value {
        if (self.style_cache.get(node)) |v| return v;
        const e = self.engine orelse return error.Throw;
        const o = try e.makeObject(e.obj_proto);
        const w = try self.alloc.create(StyleWrap);
        w.* = .{ .page = self, .node = node };
        o.host = .{ .ptr = w, .vt = &style_vtable };
        o.kind_tag = "CSSStyleDeclaration";
        const v: js.Value = .{ .obj = o };
        try self.style_cache.put(node, v);
        return v;
    }
    fn addListener(self: *Page, node: *dom.Node, type_name: []const u8, cb: js.Value, capture: bool) !void {
        const gop = try self.listeners.getOrPut(node);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        for (gop.value_ptr.items) |l| {
            if (std.mem.eql(u8, l.type, type_name) and l.cb == .obj and cb == .obj and l.cb.obj == cb.obj and l.capture == capture) return;
        }
        try gop.value_ptr.append(self.alloc, .{ .type = type_name, .cb = cb, .capture = capture });
    }
    fn removeListener(self: *Page, node: *dom.Node, type_name: []const u8, cb: js.Value) void {
        if (self.listeners.getPtr(node)) |list| {
            for (list.items, 0..) |l, i| {
                if (std.mem.eql(u8, l.type, type_name) and l.cb == .obj and cb == .obj and l.cb.obj == cb.obj) {
                    _ = list.orderedRemove(i);
                    return;
                }
            }
        }
    }
    fn dispatchExisting(self: *Page, target: *dom.Node, ev: js.Value) !bool {
        const e = self.engine orelse return true;
        self.activate();
        if (ev != .obj) return true;
        const type_val = try js.getProperty(e, ev, "type");
        const type_name = try js.toStringE(e, type_val);
        const bubbles_val = try js.getProperty(e, ev, "bubbles");
        const bubbles = bubbles_val == .bool and bubbles_val.bool;
        try js.setProperty(e, ev, "target", self.wrapNode(target));
        var path: std.ArrayList(*dom.Node) = .empty;
        defer path.deinit(self.alloc);
        var cur: ?*dom.Node = target;
        while (cur) |n| {
            try path.append(self.alloc, n);
            if (!bubbles) break;
            cur = n.parent;
        }
        for (path.items) |n| {
            try js.setProperty(e, ev, "currentTarget", self.wrapNode(n));
            if (self.listeners.get(n)) |list| {
                for (list.items) |l| {
                    if (!std.mem.eql(u8, l.type, type_name)) continue;
                    _ = js.callValue(e, l.cb, self.wrapNode(n), &.{ev}) catch |err| self.reportScriptError(err);
                }
            }
            if (std.fmt.allocPrint(self.alloc, "on{s}", .{type_name}) catch null) |nm| {
                const wv = self.wrapNode(n);
                if (wv == .obj and wv.obj.func == null) {
                    if (wv.obj.props.get(nm)) |h| {
                        if (h == .obj and h.obj.func != null) {
                            _ = js.callValue(e, h, wv, &.{ev}) catch |err| self.reportScriptError(err);
                        }
                    }
                }
            }
            const stop_val = try js.getProperty(e, ev, "__stop");
            if (stop_val == .bool and stop_val.bool) break;
        }
        if (bubbles) {
            try js.setProperty(e, ev, "currentTarget", .{ .obj = e.global });
            for (self.window_listeners.items) |l| {
                if (!std.mem.eql(u8, l.type, type_name)) continue;
                _ = js.callValue(e, l.cb, .{ .obj = e.global }, &.{ev}) catch |err| self.reportScriptError(err);
            }
        }
        const prevented = try js.getProperty(e, ev, "defaultPrevented");
        return !(prevented == .bool and prevented.bool);
    }
    fn locationObject(self: *Page) !js.Value {
        const e = self.engine orelse return error.Throw;
        if (e.global.props.get("location")) |existing| {
            if (existing == .obj and existing.obj.host != null) return existing;
        }
        const o = try e.makeObject(e.obj_proto);
        const w = try self.alloc.create(LocationWrap);
        w.* = .{ .page = self };
        o.host = .{ .ptr = w, .vt = &location_vtable };
        o.kind_tag = "Location";
        const v: js.Value = .{ .obj = o };
        try e.global.props.put("location", v);
        return v;
    }
    fn headersObject(self: *Page, headers: []const Header) !js.Value {
        const e = self.engine orelse return error.Throw;
        const o = try e.makeObject(e.obj_proto);
        o.kind_tag = "Headers";
        const list = try self.alloc.create(std.ArrayList(js.Value));
        list.* = .empty;
        for (headers) |h| {
            try list.append(self.alloc, .{ .str = h.name });
            try list.append(self.alloc, .{ .str = h.value });
        }
        o.list = list;
        try o.props.put("get", .{ .obj = try e.makeNative("get", 1, headersMethod) });
        try o.props.put("has", .{ .obj = try e.makeNative("has", 1, headersMethod) });
        try o.props.put("set", .{ .obj = try e.makeNative("set", 2, headersMethod) });
        try o.props.put("append", .{ .obj = try e.makeNative("append", 2, headersMethod) });
        try o.props.put("delete", .{ .obj = try e.makeNative("delete", 1, headersMethod) });
        try o.props.put("forEach", .{ .obj = try e.makeNative("forEach", 2, headersMethod) });
        try o.props.put("entries", .{ .obj = try e.makeNative("entries", 0, headersMethod) });
        try o.props.put("keys", .{ .obj = try e.makeNative("keys", 0, headersMethod) });
        try o.props.put("values", .{ .obj = try e.makeNative("values", 0, headersMethod) });
        try o.props.put("Symbol(Symbol.iterator)", .{ .obj = try e.makeNative("Symbol(Symbol.iterator)", 0, headersMethod) });
        return .{ .obj = o };
    }
    fn makeBlob(self: *Page, body: []const u8, type_str: []const u8) !js.Value {
        const e = self.engine orelse return error.Throw;
        const o = try e.makeObject(e.obj_proto);
        o.kind_tag = "Blob";
        try o.props.put("size", .{ .num = @floatFromInt(body.len) });
        try o.props.put("type", .{ .str = type_str });
        try o.props.put("__body", .{ .str = body });
        try o.props.put("text", .{ .obj = try e.makeNative("text", 0, blobMethod) });
        try o.props.put("arrayBuffer", .{ .obj = try e.makeNative("arrayBuffer", 0, blobMethod) });
        try o.props.put("slice", .{ .obj = try e.makeNative("slice", 3, blobMethod) });
        try o.props.put("stream", .{ .obj = try e.makeNative("stream", 0, blobMethod) });
        return .{ .obj = o };
    }
    fn promiseResolved(self: *Page, v: js.Value) !js.Value {
        const e = self.engine orelse return .undefined;
        const promise_ctor = try js.getProperty(e, .{ .obj = e.global }, "Promise");
        const resolve = try js.getProperty(e, promise_ctor, "resolve");
        return js.callValue(e, resolve, promise_ctor, &.{v});
    }
    fn promiseRejected(self: *Page, v: js.Value) !js.Value {
        const e = self.engine orelse return .undefined;
        const promise_ctor = try js.getProperty(e, .{ .obj = e.global }, "Promise");
        const reject = try js.getProperty(e, promise_ctor, "reject");
        return js.callValue(e, reject, promise_ctor, &.{v});
    }
    fn makeResponseObject(self: *Page, resp: Response, requested: []const u8) !js.Value {
        const e = self.engine orelse return error.Throw;
        const o = try e.makeObject(e.obj_proto);
        o.kind_tag = "Response";
        const status_text: []const u8 = switch (resp.status) {
            200 => "OK",
            201 => "Created",
            204 => "No Content",
            301 => "Moved Permanently",
            302 => "Found",
            304 => "Not Modified",
            400 => "Bad Request",
            401 => "Unauthorized",
            403 => "Forbidden",
            404 => "Not Found",
            500 => "Internal Server Error",
            else => "",
        };
        try o.props.put("status", .{ .num = @floatFromInt(resp.status) });
        try o.props.put("ok", .{ .bool = resp.status >= 200 and resp.status < 300 });
        try o.props.put("statusText", .{ .str = status_text });
        try o.props.put("type", .{ .str = "basic" });
        try o.props.put("url", .{ .str = resp.url });
        try o.props.put("redirected", .{ .bool = !std.mem.eql(u8, resp.url, requested) });
        try o.props.put("bodyUsed", .{ .bool = false });
        try o.props.put("__body", .{ .str = resp.body });
        try o.props.put("headers", try self.headersObject(resp.headers));
        try o.props.put("text", .{ .obj = try e.makeNative("text", 0, responseMethod) });
        try o.props.put("json", .{ .obj = try e.makeNative("json", 0, responseMethod) });
        try o.props.put("blob", .{ .obj = try e.makeNative("blob", 0, responseMethod) });
        try o.props.put("arrayBuffer", .{ .obj = try e.makeNative("arrayBuffer", 0, responseMethod) });
        try o.props.put("clone", .{ .obj = try e.makeNative("clone", 0, responseMethod) });
        const body_obj = try e.makeObject(e.obj_proto);
        try body_obj.props.put("__response", .{ .obj = o });
        try o.props.put("body", .{ .obj = body_obj });
        return .{ .obj = o };
    }
    fn makeIterator(self: *Page, values: []const js.Value) !js.Value {
        const e = self.engine orelse return error.Throw;
        const o = try e.makeObject(e.obj_proto);
        o.kind_tag = "Iterator";
        const list = try self.alloc.create(std.ArrayList(js.Value));
        list.* = .empty;
        for (values) |v| try list.append(self.alloc, v);
        o.list = list;
        try o.props.put("__idx", .{ .num = 0 });
        try o.props.put("next", .{ .obj = try e.makeNative("next", 0, iteratorNextPage) });
        try o.props.put("Symbol(Symbol.iterator)", .{ .obj = try e.makeNative("Symbol(Symbol.iterator)", 0, iteratorSelfPage) });
        return .{ .obj = o };
    }
    fn installGlobals(self: *Page, e: *js.Engine) !void {
        const g = e.global;
        try g.props.put("__sleepycatBindingCall", .{ .obj = try e.makeNative("__sleepycatBindingCall", 0, bindingNativeFn) });
        try g.props.put("parent", .{ .obj = g });
        try g.props.put("top", .{ .obj = g });
        try g.props.put("self", .{ .obj = g });
        try g.props.put("window", .{ .obj = g });
        try g.props.put("opener", .null);
        if (g.props.get("URL")) |uv| {
            if (uv == .obj) {
                try uv.obj.props.put("createObjectURL", .{ .obj = try e.makeNative("createObjectURL", 1, urlObjectNative) });
                try uv.obj.props.put("revokeObjectURL", .{ .obj = try e.makeNative("revokeObjectURL", 1, urlObjectNative) });
            }
        }
        {
            const wa = try e.makeObject(e.obj_proto);
            wa.kind_tag = "WebAssembly";
            try wa.props.put("Module", .{ .obj = try e.makeNativeCtor("Module", 1, wasmModuleCtor) });
            try wa.props.put("Instance", .{ .obj = try e.makeNativeCtor("Instance", 2, wasmInstanceCtor) });
            try wa.props.put("Memory", .{ .obj = try e.makeNativeCtor("Memory", 1, wasmMemoryCtor) });
            try wa.props.put("Table", .{ .obj = try e.makeNativeCtor("Table", 1, wasmTableCtor) });
            try wa.props.put("Global", .{ .obj = try e.makeNativeCtor("Global", 1, wasmGlobalCtor) });
            try wa.props.put("compile", .{ .obj = try e.makeNative("compile", 1, wasmCompileNative) });
            try wa.props.put("instantiate", .{ .obj = try e.makeNative("instantiate", 2, wasmInstantiateNative) });
            try wa.props.put("validate", .{ .obj = try e.makeNative("validate", 1, wasmValidateNative) });
            try g.props.put("WebAssembly", .{ .obj = wa });
        }
        self.element_proto = try e.makeObject(e.obj_proto);
        self.doc_proto = try e.makeObject(e.obj_proto);
        try self.element_proto.?.props.put("checkVisibility", .{ .obj = try e.makeNative("checkVisibility", 0, domMethod) });
        self.text_proto = try e.makeObject(e.obj_proto);
        const ev_proto = try e.makeObject(e.obj_proto);
        self.event_proto = ev_proto;
        try ev_proto.props.put("preventDefault", .{ .obj = try e.makeNative("preventDefault", 0, eventMethod) });
        try ev_proto.props.put("stopPropagation", .{ .obj = try e.makeNative("stopPropagation", 0, eventMethod) });
        try ev_proto.props.put("stopImmediatePropagation", .{ .obj = try e.makeNative("stopImmediatePropagation", 0, eventMethod) });
        try ev_proto.props.put("composedPath", .{ .obj = try e.makeNative("composedPath", 0, eventMethod) });
        const element_ctor = try e.makeNativeCtor("Element", 0, plainProtoCtor);
        try element_ctor.props.put("prototype", .{ .obj = self.element_proto.? });
        try self.element_proto.?.props.put("constructor", .{ .obj = element_ctor });
        try g.props.put("Element", .{ .obj = element_ctor });
        const node_ctor = try e.makeNativeCtor("Node", 0, plainProtoCtor);
        try node_ctor.props.put("prototype", .{ .obj = self.element_proto.? });
        const node_consts = [_]struct { name: []const u8, value: f64 }{
            .{ .name = "ELEMENT_NODE", .value = 1 },
            .{ .name = "ATTRIBUTE_NODE", .value = 2 },
            .{ .name = "TEXT_NODE", .value = 3 },
            .{ .name = "CDATA_SECTION_NODE", .value = 4 },
            .{ .name = "ENTITY_REFERENCE_NODE", .value = 5 },
            .{ .name = "ENTITY_NODE", .value = 6 },
            .{ .name = "PROCESSING_INSTRUCTION_NODE", .value = 7 },
            .{ .name = "COMMENT_NODE", .value = 8 },
            .{ .name = "DOCUMENT_NODE", .value = 9 },
            .{ .name = "DOCUMENT_TYPE_NODE", .value = 10 },
            .{ .name = "DOCUMENT_FRAGMENT_NODE", .value = 11 },
            .{ .name = "NOTATION_NODE", .value = 12 },
        };
        for (node_consts) |nc| try node_ctor.props.put(nc.name, .{ .num = nc.value });
        try g.props.put("Node", .{ .obj = node_ctor });
        const text_ctor = try e.makeNativeCtor("Text", 0, plainProtoCtor);
        try text_ctor.props.put("prototype", .{ .obj = self.text_proto.? });
        try self.text_proto.?.props.put("constructor", .{ .obj = text_ctor });
        try g.props.put("Text", .{ .obj = text_ctor });
        try g.props.put("Comment", .{ .obj = try e.makeNativeCtor("Comment", 0, plainProtoCtor) });
        try g.props.put("CharacterData", .{ .obj = try e.makeNativeCtor("CharacterData", 0, plainProtoCtor) });
        try g.props.put("DocumentFragment", .{ .obj = try e.makeNativeCtor("DocumentFragment", 0, plainProtoCtor) });
        const doc_ctor = try e.makeNativeCtor("Document", 0, plainProtoCtor);
        try doc_ctor.props.put("prototype", .{ .obj = self.doc_proto.? });
        try g.props.put("Document", .{ .obj = doc_ctor });
        const shadow_root_ctor = try e.makeNativeCtor("ShadowRoot", 0, plainProtoCtor);
        const shadow_proto = try e.makeObject(e.obj_proto);
        try shadow_root_ctor.props.put("prototype", .{ .obj = shadow_proto });
        try g.props.put("ShadowRoot", .{ .obj = shadow_root_ctor });
        const label_ctor = try e.makeNativeCtor("HTMLLabelElement", 0, plainProtoCtor);
        const label_proto = try e.makeObject(self.element_proto.?);
        try label_ctor.props.put("prototype", .{ .obj = label_proto });
        try g.props.put("HTMLLabelElement", .{ .obj = label_ctor });
        const html_element_ctor = try e.makeNativeCtor("HTMLElement", 0, plainProtoCtor);
        try html_element_ctor.props.put("prototype", .{ .obj = self.element_proto.? });
        try g.props.put("HTMLElement", .{ .obj = html_element_ctor });
        const svg_element_ctor = try e.makeNativeCtor("SVGElement", 0, plainProtoCtor);
        const svg_proto = try e.makeObject(self.element_proto.?);
        try svg_element_ctor.props.put("prototype", .{ .obj = svg_proto });
        try g.props.put("SVGElement", .{ .obj = svg_element_ctor });
        try g.props.put("HTMLDivElement", .{ .obj = try e.makeNativeCtor("HTMLDivElement", 0, plainProtoCtor) });
        try g.props.put("HTMLInputElement", .{ .obj = try e.makeNativeCtor("HTMLInputElement", 0, plainProtoCtor) });
        try g.props.put("HTMLAnchorElement", .{ .obj = try e.makeNativeCtor("HTMLAnchorElement", 0, plainProtoCtor) });
        try g.props.put("HTMLButtonElement", .{ .obj = try e.makeNativeCtor("HTMLButtonElement", 0, plainProtoCtor) });
        try g.props.put("HTMLFormElement", .{ .obj = try e.makeNativeCtor("HTMLFormElement", 0, plainProtoCtor) });
        try g.props.put("EventTarget", .{ .obj = try e.makeNativeCtor("EventTarget", 0, plainProtoCtor) });
        const event_ctor = try e.makeNativeCtor("Event", 2, eventCtorNative);
        try event_ctor.props.put("prototype", .{ .obj = ev_proto });
        try g.props.put("Event", .{ .obj = event_ctor });
        try g.props.put("CustomEvent", .{ .obj = try e.makeNativeCtor("CustomEvent", 2, eventCtorNative) });
        try g.props.put("KeyboardEvent", .{ .obj = try e.makeNativeCtor("KeyboardEvent", 2, eventCtorNative) });
        try g.props.put("MouseEvent", .{ .obj = try e.makeNativeCtor("MouseEvent", 2, eventCtorNative) });
        try g.props.put("FocusEvent", .{ .obj = try e.makeNativeCtor("FocusEvent", 2, eventCtorNative) });
        try g.props.put("InputEvent", .{ .obj = try e.makeNativeCtor("InputEvent", 2, eventCtorNative) });
        try g.props.put("ProgressEvent", .{ .obj = try e.makeNativeCtor("ProgressEvent", 2, eventCtorNative) });
        try g.props.put("PointerEvent", .{ .obj = try e.makeNativeCtor("PointerEvent", 2, eventCtorNative) });
        if (self.doc) |doc| {
            try g.props.put("document", self.wrapNode(doc));
        }
        const nav = try e.makeObject(e.obj_proto);
        nav.kind_tag = "Navigator";
        try nav.props.put("userAgent", .{ .str = self.ctx.user_agent });
        try nav.props.put("platform", .{ .str = self.ctx.platform });
        try nav.props.put("language", .{ .str = self.ctx.language });
        const langs = try e.makeArray(&.{ .{ .str = self.ctx.language }, .{ .str = "en" } });
        try nav.props.put("languages", .{ .obj = langs });
        try nav.props.put("hardwareConcurrency", .{ .num = @floatFromInt(self.ctx.cores) });
        try nav.props.put("deviceMemory", .{ .num = 8 });
        try nav.props.put("maxTouchPoints", .{ .num = @floatFromInt(self.ctx.touch_points) });
        try nav.props.put("webdriver", .{ .bool = false });
        try nav.props.put("cookieEnabled", .{ .bool = true });
        try nav.props.put("onLine", .{ .bool = true });
        try nav.props.put("vendor", .{ .str = "" });
        try nav.props.put("product", .{ .str = "Gecko" });
        try nav.props.put("appVersion", .{ .str = if (self.ctx.user_agent.len > 8) self.ctx.user_agent[8..] else self.ctx.user_agent });
        try nav.props.put("appName", .{ .str = "Netscape" });
        try nav.props.put("appCodeName", .{ .str = "Mozilla" });
        try nav.props.put("doNotTrack", .null);
        try nav.props.put("userAgentData", .undefined);
        const conn = try e.makeObject(e.obj_proto);
        try conn.props.put("effectiveType", .{ .str = "4g" });
        try conn.props.put("downlink", .{ .num = 10 });
        try conn.props.put("rtt", .{ .num = 50 });
        try conn.props.put("saveData", .{ .bool = false });
        try nav.props.put("connection", .{ .obj = conn });
        const geo = try e.makeObject(e.obj_proto);
        try geo.props.put("getCurrentPosition", .{ .obj = try e.makeNative("getCurrentPosition", 3, navigatorMethod) });
        try geo.props.put("watchPosition", .{ .obj = try e.makeNative("watchPosition", 3, navigatorMethod) });
        try geo.props.put("clearWatch", .{ .obj = try e.makeNative("clearWatch", 1, navigatorMethod) });
        try nav.props.put("geolocation", .{ .obj = geo });
        const perms = try e.makeObject(e.obj_proto);
        try perms.props.put("query", .{ .obj = try e.makeNative("query", 1, navigatorMethod) });
        try nav.props.put("permissions", .{ .obj = perms });
        const clip = try e.makeObject(e.obj_proto);
        try clip.props.put("readText", .{ .obj = try e.makeNative("readText", 0, navigatorMethod) });
        try clip.props.put("writeText", .{ .obj = try e.makeNative("writeText", 1, navigatorMethod) });
        try clip.props.put("read", .{ .obj = try e.makeNative("read", 0, navigatorMethod) });
        try clip.props.put("write", .{ .obj = try e.makeNative("write", 1, navigatorMethod) });
        try nav.props.put("clipboard", .{ .obj = clip });
        const media = try e.makeObject(e.obj_proto);
        try media.props.put("enumerateDevices", .{ .obj = try e.makeNative("enumerateDevices", 0, navigatorMethod) });
        try media.props.put("getUserMedia", .{ .obj = try e.makeNative("getUserMedia", 1, navigatorMethod) });
        try media.props.put("getDisplayMedia", .{ .obj = try e.makeNative("getDisplayMedia", 1, navigatorMethod) });
        try media.props.put("supports", .{ .obj = try e.makeNative("supports", 1, navigatorMethod) });
        try nav.props.put("mediaDevices", .{ .obj = media });
        const locks = try e.makeObject(e.obj_proto);
        try locks.props.put("request", .{ .obj = try e.makeNative("request", 2, navigatorMethod) });
        try nav.props.put("locks", .{ .obj = locks });
        const storage_mgr = try e.makeObject(e.obj_proto);
        try storage_mgr.props.put("estimate", .{ .obj = try e.makeNative("estimate", 0, navigatorMethod) });
        try storage_mgr.props.put("persist", .{ .obj = try e.makeNative("persist", 0, navigatorMethod) });
        try storage_mgr.props.put("persisted", .{ .obj = try e.makeNative("persisted", 0, navigatorMethod) });
        try nav.props.put("storage", .{ .obj = storage_mgr });
        try nav.props.put("getBattery", .{ .obj = try e.makeNative("getBattery", 0, navigatorMethod) });
        try nav.props.put("sendBeacon", .{ .obj = try e.makeNative("sendBeacon", 2, navigatorMethod) });
        try nav.props.put("vibrate", .{ .obj = try e.makeNative("vibrate", 1, navigatorMethod) });
        try nav.props.put("javaEnabled", .{ .obj = try e.makeNative("javaEnabled", 0, navigatorMethod) });
        try nav.props.put("serviceWorker", .{ .obj = try e.makeObject(e.obj_proto) });
        try g.props.put("navigator", .{ .obj = nav });
        _ = try self.locationObject();
        const hist = try e.makeObject(e.obj_proto);
        try hist.props.put("length", .{ .num = 1 });
        try hist.props.put("state", .null);
        try hist.props.put("scrollRestoration", .{ .str = "auto" });
        try hist.props.put("pushState", .{ .obj = try e.makeNative("pushState", 3, historyMethod) });
        try hist.props.put("replaceState", .{ .obj = try e.makeNative("replaceState", 3, historyMethod) });
        try hist.props.put("back", .{ .obj = try e.makeNative("back", 0, historyMethod) });
        try hist.props.put("forward", .{ .obj = try e.makeNative("forward", 0, historyMethod) });
        try hist.props.put("go", .{ .obj = try e.makeNative("go", 1, historyMethod) });
        try hist.props.put("toString", .{ .obj = try e.makeNative("toString", 0, historyMethod) });
        try g.props.put("history", .{ .obj = hist });
        const screen = try e.makeObject(e.obj_proto);
        try screen.props.put("width", .{ .num = @floatFromInt(self.ctx.screen_w) });
        try screen.props.put("height", .{ .num = @floatFromInt(self.ctx.screen_h) });
        try screen.props.put("availWidth", .{ .num = @floatFromInt(self.ctx.screen_w) });
        try screen.props.put("availHeight", .{ .num = @floatFromInt(self.ctx.screen_h) });
        try screen.props.put("availLeft", .{ .num = 0 });
        try screen.props.put("availTop", .{ .num = 0 });
        try screen.props.put("colorDepth", .{ .num = 24 });
        try screen.props.put("pixelDepth", .{ .num = 24 });
        try screen.props.put("isExtended", .{ .bool = false });
        try screen.props.put("orientation", .{ .obj = blk: {
            const o = try e.makeObject(e.obj_proto);
            try o.props.put("type", .{ .str = "portrait-primary" });
            try o.props.put("angle", .{ .num = 0 });
            break :blk o;
        } });
        try g.props.put("screen", .{ .obj = screen });
        try g.props.put("innerWidth", .{ .num = @floatFromInt(self.viewport_w) });
        try g.props.put("innerHeight", .{ .num = @floatFromInt(self.viewport_h) });
        try g.props.put("outerWidth", .{ .num = @floatFromInt(self.viewport_w) });
        try g.props.put("outerHeight", .{ .num = @floatFromInt(self.viewport_h) });
        try g.props.put("devicePixelRatio", .{ .num = 1 });
        try g.props.put("scrollX", .{ .num = 0 });
        try g.props.put("scrollY", .{ .num = 0 });
        try g.props.put("pageXOffset", .{ .num = 0 });
        try g.props.put("pageYOffset", .{ .num = 0 });
        try g.props.put("name", .{ .str = "" });
        try g.props.put("closed", .{ .bool = false });
        try g.props.put("length", .{ .num = 0 });
        try g.props.put("isSecureContext", .{ .bool = blk: {
            const p = splitUrl(self.url);
            break :blk std.mem.eql(u8, p.scheme, "https") or std.mem.eql(u8, p.host, "localhost") or std.mem.eql(u8, p.host, "127.0.0.1");
        } });
        const vv = try e.makeObject(e.obj_proto);
        try vv.props.put("width", .{ .num = @floatFromInt(self.viewport_w) });
        try vv.props.put("height", .{ .num = @floatFromInt(self.viewport_h) });
        try vv.props.put("scale", .{ .num = 1 });
        try g.props.put("visualViewport", .{ .obj = vv });
        const ls_wrap = try self.alloc.create(StorageWrap);
        ls_wrap.* = .{ .page = self, .session = false };
        const ls = try e.makeObject(e.obj_proto);
        ls.kind_tag = "Storage";
        ls.host = .{ .ptr = ls_wrap, .vt = &storage_vtable };
        try g.props.put("localStorage", .{ .obj = ls });
        const ss_wrap = try self.alloc.create(StorageWrap);
        ss_wrap.* = .{ .page = self, .session = true };
        const ss = try e.makeObject(e.obj_proto);
        ss.kind_tag = "Storage";
        ss.host = .{ .ptr = ss_wrap, .vt = &storage_vtable };
        try g.props.put("sessionStorage", .{ .obj = ss });
        try e.defNative(g, "addEventListener", 3, windowAddEventNative);
        try e.defNative(g, "removeEventListener", 3, windowRemoveEventNative);
        try e.defNative(g, "dispatchEvent", 1, windowDispatchNative);
        try e.defNative(g, "matchMedia", 1, matchMediaNative);
        try e.defNative(g, "getComputedStyle", 1, getComputedStyleNative);
        try e.defNative(g, "fetch", 2, fetchGlobalNative);
        try e.defNative(g, "scrollTo", 2, scrollNative);
        try e.defNative(g, "scrollBy", 2, scrollNative);
        try e.defNative(g, "scroll", 2, scrollNative);
        try e.defNative(g, "postMessage", 2, noopPageNative);
        try e.defNative(g, "open", 3, openNative);
        try e.defNative(g, "close", 0, noopPageNative);
        try e.defNative(g, "focus", 0, noopPageNative);
        try e.defNative(g, "blur", 0, noopPageNative);
        try e.defNative(g, "print", 0, noopPageNative);
        try e.defNative(g, "getSelection", 0, getSelectionNative);
        try e.defNative(g, "requestIdleCallback", 2, ricNative);
        try e.defNative(g, "cancelIdleCallback", 1, noopPageNative);
        try e.defNativeCtorOn(g, "Image", 2, imageCtorNative);
        try e.defNativeCtorOn(g, "XMLHttpRequest", 0, xhrCtorNative);
        try e.defNativeCtorOn(g, "Worker", 1, workerCtorNative);
        try e.defNativeCtorOn(g, "MutationObserver", 1, observerCtorNative);
        try e.defNativeCtorOn(g, "IntersectionObserver", 1, observerCtorNative);
        try e.defNativeCtorOn(g, "ResizeObserver", 1, observerCtorNative);
        try e.defNativeCtorOn(g, "FormData", 0, formDataCtorNative);
        try e.defNativeCtorOn(g, "Headers", 1, headersCtorNative);
        try e.defNativeCtorOn(g, "Request", 2, requestCtorNative);
        try e.defNativeCtorOn(g, "Response", 2, responseCtorNative);
        try e.defNativeCtorOn(g, "Blob", 2, blobCtorNative);
        try e.defNativeCtorOn(g, "FileReader", 0, fileReaderCtorNative);
        try e.defNativeCtorOn(g, "DOMParser", 0, domParserCtorNative);
        try e.defNativeCtorOn(g, "XMLSerializer", 0, xmlSerializerCtorNative);
        try e.defNativeCtorOn(g, "AbortController", 0, abortControllerCtorNative);
        try e.defNativeCtorOn(g, "AbortSignal", 0, abortSignalCtorNative);
        try e.defNativeCtorOn(g, "EventSource", 1, eventSourceCtorNative);
        try e.defNativeCtorOn(g, "WebSocket", 2, webSocketCtorNative);
        try e.defNativeCtorOn(g, "File", 3, fileCtorNative);
        try e.defNativeCtorOn(g, "FileList", 0, plainProtoCtor);
        try e.defNativeCtorOn(g, "NodeList", 0, plainProtoCtor);
        try e.defNativeCtorOn(g, "HTMLCollection", 0, plainProtoCtor);
        try e.defNativeCtorOn(g, "CSSStyleDeclaration", 0, plainProtoCtor);
        try e.defNativeCtorOn(g, "DOMRect", 5, domRectCtorNative);
    }
};
const chunk_marker_page_b = 0;

var active_page: ?*Page = null;

fn pageOfThis(this: js.Value) ?*Page {
    if (this != .obj) return null;
    const o = this.obj;
    if (o.host) |h| {
        if (h.vt == &dom_vtable) {
            const w: *DomWrap = @ptrCast(@alignCast(h.ptr));
            return w.page;
        }
        if (h.vt == &location_vtable) {
            const w: *LocationWrap = @ptrCast(@alignCast(h.ptr));
            return w.page;
        }
    }
    return active_page;
}
fn wrapOf(e: *js.Engine, this: js.Value) Error2!DomWrap {
    _ = e;
    if (this != .obj or this.obj.host == null) return error.NotWrapped;
    const h = this.obj.host.?;
    if (h.vt != &dom_vtable) return error.NotWrapped;
    const w: *DomWrap = @ptrCast(@alignCast(h.ptr));
    return w.*;
}
const Error2 = error{NotWrapped};
pub fn nodeOfValue(v: js.Value) ?*dom.Node {
    if (v != .obj or v.obj.host == null) return null;
    const h = v.obj.host.?;
    if (h.vt != &dom_vtable) return null;
    const w: *DomWrap = @ptrCast(@alignCast(h.ptr));
    return w.node;
}
fn methodObj(e: *js.Engine, name: []const u8, native: js.NativeFn) ?js.Value {
    const f = e.makeNative(name, 1, native) catch return null;
    return .{ .obj = f };
}
fn isIndexKey(key: []const u8) ?usize {
    if (key.len == 0 or key.len > 9) return null;
    for (key) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(usize, key, 10) catch null;
}
fn cpCountLocal(s: []const u8) usize {
    var cnt: usize = 0;
    var idx: usize = 0;
    while (idx < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[idx]) catch @as(usize, 1);
        idx += @max(1, len);
        cnt += 1;
    }
    return cnt;
}
fn findFirst(node: *dom.Node, tag: []const u8) ?*dom.Node {
    if (node.kind == .element and std.mem.eql(u8, node.tag, tag)) return node;
    for (node.children.items) |c| {
        if (findFirst(c, tag)) |r| return r;
    }
    return null;
}
fn findAllByTag(page: *Page, scope: *dom.Node, tag: []const u8) ![]const js.Value {
    var nodes: std.ArrayList(*dom.Node) = .empty;
    defer nodes.deinit(page.alloc);
    dom.collectElements(scope, tag, &nodes, page.alloc);
    var out: std.ArrayList(js.Value) = .empty;
    defer out.deinit(page.alloc);
    for (nodes.items) |n| try out.append(page.alloc, page.wrapNode(n));
    return out.toOwnedSlice(page.alloc);
}
fn collectByClass(scope: *dom.Node, class_names: []const u8, out: *std.ArrayList(*dom.Node), alloc: std.mem.Allocator) void {
    for (scope.children.items) |c| {
        if (c.kind == .element) {
            const cls = c.getAttr("class") orelse "";
            var all_ok = true;
            var it = std.mem.tokenizeAny(u8, class_names, " \t\n\r\x0c");
            var wanted_any = false;
            while (it.next()) |want| {
                wanted_any = true;
                var found = false;
                var cit = std.mem.tokenizeAny(u8, cls, " \t\n\r\x0c");
                while (cit.next()) |tok| if (std.mem.eql(u8, tok, want)) {
                    found = true;
                };
                if (!found) all_ok = false;
            }
            if (wanted_any and all_ok) out.append(alloc, c) catch {};
        }
        collectByClass(c, class_names, out, alloc);
    }
}
fn classTokens(alloc: std.mem.Allocator, node: *dom.Node) !std.ArrayList([]const u8) {
    var out: std.ArrayList([]const u8) = .empty;
    const cls = node.getAttr("class") orelse "";
    var it = std.mem.tokenizeAny(u8, cls, " \t\n\r\x0c");
    while (it.next()) |tok| try out.append(alloc, tok);
    return out;
}
fn setClassAttr(page: *Page, node: *dom.Node, tokens: []const []const u8) void {
    var joined: std.Io.Writer.Allocating = .init(page.alloc);
    for (tokens, 0..) |t, i| {
        if (i > 0) joined.writer.writeByte(' ') catch {};
        joined.writer.writeAll(t) catch {};
    }
    node.setAttr(page.alloc, "class", joined.toOwnedSlice() catch "") catch {};
}
fn camelToDash(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    for (s) |c| {
        if (std.ascii.isUpper(c)) {
            try out.writer.writeByte('-');
            try out.writer.writeByte(std.ascii.toLower(c));
        } else try out.writer.writeByte(c);
    }
    return out.toOwnedSlice();
}
fn dashToCamel(alloc: std.mem.Allocator, s_in: []const u8) ![]const u8 {
    if (std.mem.eql(u8, s_in, "float")) return "cssFloat";
    var out: std.Io.Writer.Allocating = .init(alloc);
    var upper_next = false;
    for (s_in) |c| {
        if (c == '-') {
            upper_next = true;
            continue;
        }
        if (upper_next) {
            try out.writer.writeByte(std.ascii.toUpper(c));
            upper_next = false;
        } else try out.writer.writeByte(c);
    }
    return out.toOwnedSlice();
}
const StyleDecl = struct { name: []const u8, value: []const u8 };
fn parseStyleDecls(alloc: std.mem.Allocator, style: []const u8) !std.ArrayList(StyleDecl) {
    var out: std.ArrayList(StyleDecl) = .empty;
    var it = std.mem.splitScalar(u8, style, ';');
    while (it.next()) |part_raw| {
        const part = std.mem.trim(u8, part_raw, " ");
        if (part.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, part, ':') orelse continue;
        try out.append(alloc, .{
            .name = std.mem.trim(u8, part[0..colon], " "),
            .value = std.mem.trim(u8, part[colon + 1 ..], " "),
        });
    }
    return out;
}
fn serializeStyle(alloc: std.mem.Allocator, decls: []const StyleDecl) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    for (decls, 0..) |d, i| {
        if (i > 0) try out.writer.writeAll("; ");
        try out.writer.writeAll(d.name);
        try out.writer.writeAll(": ");
        try out.writer.writeAll(d.value);
    }
    if (decls.len > 0) try out.writer.writeByte(';');
    return out.toOwnedSlice();
}
fn getInlineStyle(page: *Page, node: *dom.Node, prop_dash: []const u8) []const u8 {
    const style = node.getAttr("style") orelse return "";
    var decls = parseStyleDecls(page.alloc, style) catch return "";
    defer decls.deinit(page.alloc);
    for (decls.items) |d| {
        if (std.ascii.eqlIgnoreCase(d.name, prop_dash)) return d.value;
    }
    return "";
}
fn setInlineStyle(page: *Page, node: *dom.Node, prop_dash: []const u8, value: []const u8) void {
    const current = node.getAttr("style") orelse "";
    var decls = parseStyleDecls(page.alloc, current) catch return;
    defer decls.deinit(page.alloc);
    var found = false;
    for (decls.items) |*d| {
        if (std.ascii.eqlIgnoreCase(d.name, prop_dash)) {
            d.value = value;
            found = true;
        }
    }
    if (!found and value.len > 0) {
        decls.append(page.alloc, .{ .name = prop_dash, .value = value }) catch return;
    }
    var kept: std.ArrayList(StyleDecl) = .empty;
    defer kept.deinit(page.alloc);
    for (decls.items) |d| {
        if (d.value.len > 0) kept.append(page.alloc, d) catch {};
    }
    const ser = serializeStyle(page.alloc, kept.items) catch return;
    node.setAttr(page.alloc, "style", ser) catch {};
}
fn blankPng(alloc: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "\x89PNG\r\n\x1a\n");
    try appendPngChunk(alloc, &out, "IHDR", &.{ 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0 });
    try appendPngChunk(alloc, &out, "IDAT", &.{ 0x78, 0x01, 0x01, 0x05, 0x00, 0xFA, 0xFF, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05, 0x00, 0x01 });
    try appendPngChunk(alloc, &out, "IEND", &.{});
    return out.toOwnedSlice(alloc);
}
fn appendPngChunk(alloc: std.mem.Allocator, out: *std.ArrayList(u8), typ: []const u8, data: []const u8) !void {
    var lenb: [4]u8 = undefined;
    std.mem.writeInt(u32, &lenb, @intCast(data.len), .big);
    try out.appendSlice(alloc, &lenb);
    const crc_input = try std.mem.concat(alloc, u8, &.{ typ, data });
    const crc = std.hash.Crc32.hash(crc_input);
    try out.appendSlice(alloc, typ);
    try out.appendSlice(alloc, data);
    var crcb: [4]u8 = undefined;
    std.mem.writeInt(u32, &crcb, crc, .big);
    try out.appendSlice(alloc, &crcb);
}
fn b64Encode(alloc: std.mem.Allocator, data: []const u8) ![]const u8 {
    const out_len = std.base64.standard.Encoder.calcSize(data.len);
    const dest = try alloc.alloc(u8, out_len);
    return std.base64.standard.Encoder.encode(dest, data);
}
fn statusTextOf(code: u16) []const u8 {
    return switch (code) {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        301 => "Moved Permanently",
        302 => "Found",
        304 => "Not Modified",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        500 => "Internal Server Error",
        else => "",
    };
}
fn makePageError(e: *js.Engine, name: []const u8, msg: []const u8) js.Value {
    const ctor = js.getProperty(e, .{ .obj = e.global }, name) catch .undefined;
    if (ctor == .obj and ctor.obj.func != null) {
        return js.callValue(e, ctor, .undefined, &.{.{ .str = msg }}) catch blk: {
            const o = e.makeObject(e.obj_proto) catch return .undefined;
            o.props.put("name", .{ .str = name }) catch {};
            o.props.put("message", .{ .str = msg }) catch {};
            break :blk .{ .obj = o };
        };
    }
    const o = e.makeObject(e.obj_proto) catch return .undefined;
    o.props.put("name", .{ .str = name }) catch {};
    o.props.put("message", .{ .str = msg }) catch {};
    return .{ .obj = o };
}

const dom_vtable: js.VTable = .{ .get = domGet, .set = domSet, .call = domCall };
fn domCall(_: *anyopaque, _: *js.Engine, _: *js.Object, _: []const u8, _: []const js.Value) ?js.Value {
    return null;
}
fn domMethodNames() std.StaticStringMap(void) {
    return std.StaticStringMap(void).initComptime(.{
        .{ "getAttribute", {} }, .{ "setAttribute", {} }, .{ "hasAttribute", {} }, .{ "removeAttribute", {} },
        .{ "toggleAttribute", {} }, .{ "getAttributeNames", {} }, .{ "appendChild", {} }, .{ "removeChild", {} },
        .{ "insertBefore", {} }, .{ "replaceChild", {} }, .{ "append", {} }, .{ "prepend", {} },
        .{ "before", {} }, .{ "after", {} }, .{ "replaceChildren", {} }, .{ "remove", {} },
        .{ "cloneNode", {} }, .{ "normalize", {} }, .{ "querySelector", {} }, .{ "querySelectorAll", {} },
        .{ "getElementById", {} }, .{ "getElementsByClassName", {} }, .{ "getElementsByTagName", {} },
        .{ "getElementsByName", {} }, .{ "matches", {} }, .{ "closest", {} }, .{ "contains", {} },
        .{ "addEventListener", {} }, .{ "removeEventListener", {} }, .{ "dispatchEvent", {} }, .{ "click", {} },
        .{ "focus", {} }, .{ "blur", {} }, .{ "select", {} }, .{ "getBoundingClientRect", {} }, .{ "getClientRects", {} },
        .{ "scrollIntoView", {} }, .{ "scrollTo", {} }, .{ "scrollBy", {} }, .{ "scroll", {} },
        .{ "getContext", {} }, .{ "toDataURL", {} }, .{ "toBlob", {} }, .{ "captureStream", {} },
        .{ "checkValidity", {} }, .{ "reportValidity", {} }, .{ "setCustomValidity", {} }, .{ "requestFullscreen", {} },
        .{ "exitFullscreen", {} }, .{ "requestPointerLock", {} }, .{ "getRootNode", {} }, .{ "checkVisibility", {} }, .{ "isEqualNode", {} },
        .{ "isSameNode", {} }, .{ "compareDocumentPosition", {} }, .{ "lookupPrefix", {} }, .{ "lookupNamespaceURI", {} },
        .{ "insertAdjacentHTML", {} }, .{ "insertAdjacentElement", {} }, .{ "insertAdjacentText", {} },
        .{ "animate", {} }, .{ "getAnimations", {} }, .{ "createElement", {} }, .{ "createTextNode", {} },
        .{ "createComment", {} }, .{ "createDocumentFragment", {} }, .{ "createEvent", {} }, .{ "importNode", {} },
        .{ "adoptNode", {} }, .{ "execCommand", {} }, .{ "hasFocus", {} }, .{ "elementFromPoint", {} },
        .{ "elementsFromPoint", {} }, .{ "caretPositionFromPoint", {} }, .{ "getSelection", {} },
        .{ "write", {} }, .{ "writeln", {} }, .{ "open", {} }, .{ "close", {} }, .{ "hasAttributeNS", {} },
        .{ "getAttributeNS", {} }, .{ "setAttributeNS", {} }, .{ "removeAttributeNS", {} },
        .{ "showModal", {} }, .{ "showPicker", {} }, .{ "setPointerCapture", {} }, .{ "releasePointerCapture", {} },
        .{ "hasPointerCapture", {} }, .{ "setCapture", {} }, .{ "releaseCapture", {} },
        .{ "toString", {} }, .{ "toLocaleString", {} }, .{ "valueOf", {} },
    });
}
fn domGet(ptr: *anyopaque, e: *js.Engine, key: []const u8) ?js.Value {
    const w: *DomWrap = @ptrCast(@alignCast(ptr));
    const page = w.page;
    const node = w.node;
    page.activate();
    if (domMethodNames().has(key)) return methodObj(e, key, domMethod);
    if (node.kind == .document) return docGet(page, node, e, key);
    if (node.kind == .text or node.kind == .comment) {
        if (std.mem.eql(u8, key, "data") or std.mem.eql(u8, key, "nodeValue") or std.mem.eql(u8, key, "textContent") or std.mem.eql(u8, key, "wholeText")) {
            return .{ .str = node.data };
        }
        if (std.mem.eql(u8, key, "length")) return .{ .num = @floatFromInt(cpCountLocal(node.data)) };
        if (std.mem.eql(u8, key, "nodeType")) return .{ .num = if (node.kind == .text) @as(f64, 3) else 8 };
        if (std.mem.eql(u8, key, "nodeName")) return .{ .str = if (node.kind == .text) "#text" else "#comment" };
        if (std.mem.eql(u8, key, "ownerDocument")) {
            if (page.doc) |d| return page.wrapNode(d);
            return .null;
        }
    }
    if (node.kind != .element) {
        if (std.mem.eql(u8, key, "nodeType")) return .{ .num = @floatFromInt(@as(u8, @intFromEnum(node.kind))) };
        if (std.mem.eql(u8, key, "textContent")) {
            const t = node.textContent(page.alloc) catch return .{ .str = "" };
            return .{ .str = t };
        }
        return null;
    }
    const upper_buf = page.alloc.dupe(u8, node.tag) catch return null;
    const upper = std.ascii.upperString(upper_buf, upper_buf);
    if (std.mem.eql(u8, key, "tagName") or std.mem.eql(u8, key, "nodeName")) return .{ .str = upper };
    if (std.mem.eql(u8, key, "localName")) return .{ .str = node.tag };
    if (std.mem.eql(u8, key, "nodeType")) return .{ .num = 1 };
    if (std.mem.eql(u8, key, "nodeValue")) return .null;
    if (std.mem.eql(u8, key, "prefix")) return .null;
    if (std.mem.eql(u8, key, "namespaceURI")) return .{ .str = "http://www.w3.org/1999/xhtml" };
    if (std.mem.eql(u8, key, "ownerDocument")) {
        if (page.doc) |d| return page.wrapNode(d);
        return .null;
    }
    if (std.mem.eql(u8, key, "baseURI")) return .{ .str = page.url };
    if (std.mem.eql(u8, key, "isConnected")) {
        var cur: ?*dom.Node = node;
        while (cur) |n| {
            if (n.kind == .document) return .{ .bool = true };
            cur = n.parent;
        }
        return .{ .bool = false };
    }
    if (std.mem.eql(u8, key, "textContent") or std.mem.eql(u8, key, "innerText") or std.mem.eql(u8, key, "outerText")) {
        const t = node.textContent(page.alloc) catch return .{ .str = "" };
        return .{ .str = t };
    }
    if (std.mem.eql(u8, key, "innerHTML")) {
        const h = dom.innerHtml(page.alloc, node) catch return .{ .str = "" };
        return .{ .str = h };
    }
    if (std.mem.eql(u8, key, "outerHTML")) {
        const h = dom.outerHtml(page.alloc, node) catch return .{ .str = "" };
        return .{ .str = h };
    }
    if (std.mem.eql(u8, key, "children")) {
        var out: std.ArrayList(js.Value) = .empty;
        defer out.deinit(page.alloc);
        for (node.children.items) |c| if (c.kind == .element) out.append(page.alloc, page.wrapNode(c)) catch {};
        const arr = e.makeArray(out.items) catch return null;
        return .{ .obj = arr };
    }
    if (std.mem.eql(u8, key, "childNodes")) {
        var out: std.ArrayList(js.Value) = .empty;
        defer out.deinit(page.alloc);
        for (node.children.items) |c| out.append(page.alloc, page.wrapNode(c)) catch {};
        const arr = e.makeArray(out.items) catch return null;
        return .{ .obj = arr };
    }
    if (std.mem.eql(u8, key, "childElementCount")) {
        var cnt: usize = 0;
        for (node.children.items) |c| if (c.kind == .element) {
            cnt += 1;
        };
        return .{ .num = @floatFromInt(cnt) };
    }
    if (std.mem.eql(u8, key, "firstChild")) {
        if (node.firstChild()) |c| return page.wrapNode(c);
        return .null;
    }
    if (std.mem.eql(u8, key, "lastChild")) {
        if (node.lastChild()) |c| return page.wrapNode(c);
        return .null;
    }
    if (std.mem.eql(u8, key, "firstElementChild")) {
        for (node.children.items) |c| if (c.kind == .element) return page.wrapNode(c);
        return .null;
    }
    if (std.mem.eql(u8, key, "lastElementChild")) {
        var i = node.children.items.len;
        while (i > 0) {
            i -= 1;
            if (node.children.items[i].kind == .element) return page.wrapNode(node.children.items[i]);
        }
        return .null;
    }
    if (std.mem.eql(u8, key, "nextSibling")) {
        if (node.nextSibling()) |c| return page.wrapNode(c);
        return .null;
    }
    if (std.mem.eql(u8, key, "previousSibling")) {
        if (node.prevSibling()) |c| return page.wrapNode(c);
        return .null;
    }
    if (std.mem.eql(u8, key, "nextElementSibling")) {
        var cur = node.nextSibling();
        while (cur) |c| {
            if (c.kind == .element) return page.wrapNode(c);
            cur = c.nextSibling();
        }
        return .null;
    }
    if (std.mem.eql(u8, key, "previousElementSibling")) {
        var cur = node.prevSibling();
        while (cur) |c| {
            if (c.kind == .element) return page.wrapNode(c);
            cur = c.prevSibling();
        }
        return .null;
    }
    if (std.mem.eql(u8, key, "parentNode")) {
        if (node.parent) |p| return page.wrapNode(p);
        return .null;
    }
    if (std.mem.eql(u8, key, "parentElement")) {
        if (node.parent) |p| {
            if (p.kind == .element) return page.wrapNode(p);
        }
        return .null;
    }
    if (std.mem.eql(u8, key, "attributes")) {
        var out: std.ArrayList(js.Value) = .empty;
        defer out.deinit(page.alloc);
        for (node.attrs.items) |a| {
            const ao = e.makeObject(e.obj_proto) catch continue;
            ao.props.put("name", .{ .str = a.name }) catch {};
            ao.props.put("value", .{ .str = a.value }) catch {};
            ao.props.put("specified", .{ .bool = true }) catch {};
            out.append(page.alloc, .{ .obj = ao }) catch {};
        }
        const arr = e.makeArray(out.items) catch return null;
        return .{ .obj = arr };
    }
    if (std.mem.eql(u8, key, "dataset")) {
        const o = e.makeObject(e.obj_proto) catch return null;
        const dw = page.alloc.create(DatasetWrap) catch return null;
        dw.* = .{ .page = page, .node = node };
        o.host = .{ .ptr = dw, .vt = &dataset_vtable };
        o.kind_tag = "DOMStringMap";
        return .{ .obj = o };
    }
    if (std.mem.eql(u8, key, "classList")) {
        const o = e.makeObject(e.obj_proto) catch return null;
        const cw = page.alloc.create(ClassListWrap) catch return null;
        cw.* = .{ .page = page, .node = node };
        o.host = .{ .ptr = cw, .vt = &classlist_vtable };
        o.kind_tag = "DOMTokenList";
        o.props.put("Symbol(Symbol.iterator)", .{ .obj = (methodObj(e, "Symbol(Symbol.iterator)", classListMethod) orelse return null).obj }) catch {};
        return .{ .obj = o };
    }
    if (std.mem.eql(u8, key, "style")) {
        const v = page.getStyleObject(node) catch return null;
        return v;
    }
    if (std.mem.eql(u8, key, "id")) return .{ .str = node.getAttr("id") orelse "" };
    if (std.mem.eql(u8, key, "className")) return .{ .str = node.getAttr("class") orelse "" };
    if (std.mem.eql(u8, key, "title")) return .{ .str = node.getAttr("title") orelse (findFirst(page.doc orelse node, "title") orelse return .{ .str = "" }).textContent(page.alloc) catch "" };
    if (std.mem.eql(u8, key, "lang")) return .{ .str = node.getAttr("lang") orelse "" };
    if (std.mem.eql(u8, key, "dir")) return .{ .str = node.getAttr("dir") orelse "" };
    if (std.mem.eql(u8, key, "tabIndex")) {
        const raw = node.getAttr("tabindex") orelse return .{ .num = -1 };
        return .{ .num = std.fmt.parseFloat(f64, raw) catch -1 };
    }
    if (std.mem.eql(u8, key, "hidden")) return .{ .bool = node.hasAttr("hidden") };
    if (std.mem.eql(u8, key, "checked")) return .{ .bool = node.hasAttr("checked") };
    if (std.mem.eql(u8, key, "disabled")) return .{ .bool = node.hasAttr("disabled") };
    if (std.mem.eql(u8, key, "selected")) return .{ .bool = node.hasAttr("selected") };
    if (std.mem.eql(u8, key, "readOnly")) return .{ .bool = node.hasAttr("readonly") };
    if (std.mem.eql(u8, key, "required")) return .{ .bool = node.hasAttr("required") };
    if (std.mem.eql(u8, key, "multiple")) return .{ .bool = node.hasAttr("multiple") };
    if (std.mem.eql(u8, key, "open")) return .{ .bool = node.hasAttr("open") };
    if (std.mem.eql(u8, key, "value")) return elementValue(page, node);
    if (std.mem.eql(u8, key, "type")) {
        if (node.getAttr("type")) |t| return .{ .str = t };
        if (std.mem.eql(u8, node.tag, "input")) return .{ .str = "text" };
        if (std.mem.eql(u8, node.tag, "button")) return .{ .str = "submit" };
        return .{ .str = "" };
    }
    if (std.mem.eql(u8, key, "name")) return .{ .str = node.getAttr("name") orelse "" };
    if (std.mem.eql(u8, key, "placeholder")) return .{ .str = node.getAttr("placeholder") orelse "" };
    if (std.mem.eql(u8, key, "href")) {
        const raw = node.getAttr("href") orelse return .{ .str = "" };
        return .{ .str = resolveUrl(page.alloc, page.url, raw) catch raw };
    }
    if (std.mem.eql(u8, key, "src")) {
        const raw = node.getAttr("src") orelse return .{ .str = "" };
        return .{ .str = resolveUrl(page.alloc, page.url, raw) catch raw };
    }
    if (std.mem.eql(u8, key, "action")) {
        const raw = node.getAttr("action") orelse return .{ .str = page.url };
        return .{ .str = resolveUrl(page.alloc, page.url, raw) catch raw };
    }
    if (std.mem.eql(u8, key, "method")) {
        const raw = node.getAttr("method") orelse return .{ .str = "get" };
        const low = std.ascii.lowerString(page.alloc.dupe(u8, raw) catch return .{ .str = raw }, raw);
        return .{ .str = low };
    }
    if (std.mem.eql(u8, key, "form")) {
        var cur = node.parent;
        while (cur) |p| {
            if (p.kind == .element and std.mem.eql(u8, p.tag, "form")) return page.wrapNode(p);
            cur = p.parent;
        }
        return .null;
    }
    if (std.mem.eql(u8, key, "labels")) {
        const arr = e.makeArray(&.{}) catch return null;
        return .{ .obj = arr };
    }
    if (std.mem.eql(u8, key, "files")) {
        const arr = e.makeArray(&.{}) catch return null;
        return .{ .obj = arr };
    }
    if (std.mem.eql(u8, key, "options") and std.mem.eql(u8, node.tag, "select")) {
        const opts = findAllByTag(page, node, "option") catch return null;
        const arr = e.makeArray(opts) catch return null;
        return .{ .obj = arr };
    }
    if (std.mem.eql(u8, key, "selectedIndex") and std.mem.eql(u8, node.tag, "select")) {
        var idx: usize = 0;
        var found: i64 = -1;
        for (node.children.items) |c| {
            if (c.kind == .element and std.mem.eql(u8, c.tag, "option")) {
                if (c.hasAttr("selected")) found = @intCast(idx);
                idx += 1;
            }
        }
        if (found >= 0) return .{ .num = @floatFromInt(found) };
        return .{ .num = if (idx > 0) 0 else -1 };
    }
    if (std.mem.eql(u8, key, "validity")) {
        const o = e.makeObject(e.obj_proto) catch return null;
        o.props.put("valid", .{ .bool = true }) catch {};
        o.props.put("badInput", .{ .bool = false }) catch {};
        o.props.put("valueMissing", .{ .bool = false }) catch {};
        o.props.put("typeMismatch", .{ .bool = false }) catch {};
        o.props.put("patternMismatch", .{ .bool = false }) catch {};
        o.props.put("tooLong", .{ .bool = false }) catch {};
        o.props.put("tooShort", .{ .bool = false }) catch {};
        o.props.put("rangeUnderflow", .{ .bool = false }) catch {};
        o.props.put("rangeOverflow", .{ .bool = false }) catch {};
        o.props.put("stepMismatch", .{ .bool = false }) catch {};
        o.props.put("customError", .{ .bool = false }) catch {};
        return .{ .obj = o };
    }
    if (std.mem.eql(u8, key, "validationMessage")) return .{ .str = "" };
    if (std.mem.eql(u8, key, "width")) {
        if (node.getAttr("width")) |raw| return .{ .num = std.fmt.parseFloat(f64, raw) catch 0 };
        return .{ .num = 0 };
    }
    if (std.mem.eql(u8, key, "height")) {
        if (node.getAttr("height")) |raw| return .{ .num = std.fmt.parseFloat(f64, raw) catch 0 };
        return .{ .num = 0 };
    }
    if (std.mem.eql(u8, key, "clientWidth") or std.mem.eql(u8, key, "clientHeight") or std.mem.eql(u8, key, "clientLeft") or std.mem.eql(u8, key, "clientTop") or std.mem.eql(u8, key, "offsetWidth") or std.mem.eql(u8, key, "offsetHeight") or std.mem.eql(u8, key, "offsetLeft") or std.mem.eql(u8, key, "offsetTop") or std.mem.eql(u8, key, "scrollWidth") or std.mem.eql(u8, key, "scrollHeight")) {
        const r = page.nodeRect(node);
        const is_root = node.kind == .element and std.mem.eql(u8, node.tag, "html");
        if (std.mem.eql(u8, key, "clientWidth")) return .{ .num = if (is_root) @floatFromInt(page.viewport_w) else if (r) |rr| rr.cw else 0 };
        if (std.mem.eql(u8, key, "clientHeight")) return .{ .num = if (is_root) @floatFromInt(page.viewport_h) else if (r) |rr| rr.ch else 0 };
        if (std.mem.eql(u8, key, "clientLeft")) return .{ .num = if (r) |rr| rr.bw[3] else 0 };
        if (std.mem.eql(u8, key, "clientTop")) return .{ .num = if (r) |rr| rr.bw[0] else 0 };
        if (std.mem.eql(u8, key, "offsetWidth")) return .{ .num = if (r) |rr| rr.w else 0 };
        if (std.mem.eql(u8, key, "offsetHeight")) return .{ .num = if (r) |rr| rr.h else 0 };
        if (std.mem.eql(u8, key, "offsetLeft")) return .{ .num = if (r) |rr| rr.x else 0 };
        if (std.mem.eql(u8, key, "offsetTop")) return .{ .num = if (r) |rr| rr.y else 0 };
        if (std.mem.eql(u8, key, "scrollWidth")) return .{ .num = if (is_root) @floatFromInt(page.viewport_w) else if (r) |rr| @max(rr.cw, rr.x + rr.w) else 0 };
        if (std.mem.eql(u8, key, "scrollHeight")) return .{ .num = if (is_root) @max(@as(f64, @floatFromInt(page.viewport_h)), if (r) |rr| rr.h else 0) else if (r) |rr| @max(rr.ch, rr.y + rr.h) else 0 };
    }
    const layout_zero = [_][]const u8{ "scrollLeft", "scrollTop" };
    for (layout_zero) |lz| if (std.mem.eql(u8, key, lz)) return .{ .num = 0 };
    if (std.mem.eql(u8, key, "offsetParent")) return .null;
    if (std.mem.eql(u8, key, "shadowRoot")) return .null;
    if (std.mem.eql(u8, key, "assignedSlot")) return .null;
    if (std.mem.eql(u8, key, "prevElementSibling")) return null;
    const attr_names = [_][]const u8{
        "alt", "accept", "autocomplete", "autofocus", "cols", "rows", "colspan", "rowspan", "size", "maxlength", "minlength",
        "min", "max", "step", "pattern", "rows", "wrap", "loading", "decoding", "referrerpolicy", "target", "download",
        "ping", "rel", "media", "sizes", "srcset", "poster", "preload", "autoplay", "controls", "loop", "muted", "kind",
        "srclang", "default", "value", "list", "formaction", "formenctype", "formmethod", "formtarget", "novalidate",
        "formnovalidate", "onclick", "onload", "onerror",
    };
    for (attr_names) |an| {
        if (std.mem.eql(u8, key, an)) return .{ .str = node.getAttr(an) orelse "" };
    }
    return null;
}
fn elementValue(page: *Page, node: *dom.Node) js.Value {
    if (std.mem.eql(u8, node.tag, "textarea")) {
        return .{ .str = node.textContent(page.alloc) catch "" };
    }
    if (std.mem.eql(u8, node.tag, "select")) {
        var chosen: ?*dom.Node = null;
        var first_opt: ?*dom.Node = null;
        for (node.children.items) |c| {
            if (c.kind == .element and std.mem.eql(u8, c.tag, "option")) {
                if (first_opt == null) first_opt = c;
                if (c.hasAttr("selected")) chosen = c;
            }
        }
        const opt = chosen orelse first_opt orelse return .{ .str = "" };
        if (opt.getAttr("value")) |v| return .{ .str = v };
        return .{ .str = opt.textContent(page.alloc) catch "" };
    }
    return .{ .str = node.getAttr("value") orelse "" };
}
fn docGet(page: *Page, doc: *dom.Node, e: *js.Engine, key: []const u8) ?js.Value {
    if (std.mem.eql(u8, key, "title")) {
        if (findFirst(doc, "title")) |t| return .{ .str = t.textContent(page.alloc) catch "" };
        return .{ .str = "" };
    }
    if (std.mem.eql(u8, key, "body")) {
        if (findFirst(doc, "body")) |b| return page.wrapNode(b);
        return .null;
    }
    if (std.mem.eql(u8, key, "head")) {
        if (findFirst(doc, "head")) |h| return page.wrapNode(h);
        return .null;
    }
    if (std.mem.eql(u8, key, "documentElement")) {
        if (findFirst(doc, "html")) |h| return page.wrapNode(h);
        return .null;
    }
    if (std.mem.eql(u8, key, "doctype")) {
        for (doc.children.items) |c| if (c.kind == .doctype) return page.wrapNode(c);
        return .null;
    }
    if (std.mem.eql(u8, key, "readyState")) return .{ .str = page.ready_state };
    if (std.mem.eql(u8, key, "URL") or std.mem.eql(u8, key, "documentURI")) return .{ .str = page.url };
    if (std.mem.eql(u8, key, "characterSet") or std.mem.eql(u8, key, "charset")) return .{ .str = "UTF-8" };
    if (std.mem.eql(u8, key, "compatMode")) return .{ .str = "CSS1Compat" };
    if (std.mem.eql(u8, key, "contentType")) return .{ .str = "text/html" };
    if (std.mem.eql(u8, key, "referrer")) return .{ .str = "" };
    if (std.mem.eql(u8, key, "domain")) return .{ .str = splitUrl(page.url).host };
    if (std.mem.eql(u8, key, "cookie")) {
        const ch = page.ctx.cookieHeader(page.url) catch return .{ .str = "" };
        return .{ .str = ch orelse "" };
    }
    if (std.mem.eql(u8, key, "location")) {
        const loc = page.locationObject() catch return .null;
        return loc;
    }
    if (std.mem.eql(u8, key, "defaultView")) return .{ .obj = e.global };
    if (std.mem.eql(u8, key, "activeElement")) {
        if (page.focused) |f| return page.wrapNode(f);
        if (findFirst(doc, "body")) |b| return page.wrapNode(b);
        return .null;
    }
    if (std.mem.eql(u8, key, "nodeType")) return .{ .num = 9 };
    if (std.mem.eql(u8, key, "nodeName")) return .{ .str = "#document" };
    if (std.mem.eql(u8, key, "implementation")) {
        const o = e.makeObject(e.obj_proto) catch return null;
        o.props.put("hasFeature", .{ .obj = (methodObj(e, "hasFeature", plainBoolNative) orelse return null).obj }) catch {};
        return .{ .obj = o };
    }
    if (std.mem.eql(u8, key, "forms") or std.mem.eql(u8, key, "images") or std.mem.eql(u8, key, "links") or std.mem.eql(u8, key, "anchors")) {
        const tag: []const u8 = if (std.mem.eql(u8, key, "forms")) "form" else if (std.mem.eql(u8, key, "images")) "img" else if (std.mem.eql(u8, key, "links")) "a" else "a";
        const nodes = findAllByTag(page, doc, tag) catch return null;
        const arr = e.makeArray(nodes) catch return null;
        return .{ .obj = arr };
    }
    if (std.mem.eql(u8, key, "textContent")) return .null;
    if (std.mem.eql(u8, key, "ownerDocument")) return .null;
    return null;
}
fn plainBoolNative(_: *js.Engine, _: *js.Object, _: js.Value, _: []const js.Value) !js.Value {
    return .{ .bool = true };
}
fn domSet(ptr: *anyopaque, e: *js.Engine, key: []const u8, val: js.Value) bool {
    const w: *DomWrap = @ptrCast(@alignCast(ptr));
    const page = w.page;
    const node = w.node;
    page.activate();
    const s = js.toStringE(e, val) catch return false;
    if (node.kind == .document) {
        if (std.mem.eql(u8, key, "title")) {
            if (findFirst(node, "title")) |t| {
                t.setTextContent(page.alloc, s) catch {};
                return true;
            }
            if (findFirst(node, "head")) |h| {
                const t = dom.newNode(page.alloc, .element, "title") catch return false;
                t.setTextContent(page.alloc, s) catch {};
                h.appendChild(page.alloc, t) catch {};
                if (t.firstChild()) |fc| fc.parent = t;
                return true;
            }
            return false;
        }
        if (std.mem.eql(u8, key, "cookie")) {
            page.ctx.addCookieFromHeader(s, page.url) catch {};
            return true;
        }
        return false;
    }
    if (node.kind == .text or node.kind == .comment) {
        if (std.mem.eql(u8, key, "data") or std.mem.eql(u8, key, "nodeValue") or std.mem.eql(u8, key, "textContent")) {
            node.data = s;
            return true;
        }
        return false;
    }
    if (node.kind != .element) return false;
    if (std.mem.eql(u8, key, "id")) {
        node.setAttr(page.alloc, "id", s) catch {};
        return true;
    }
    if (std.mem.eql(u8, key, "className")) {
        node.setAttr(page.alloc, "class", s) catch {};
        return true;
    }
    if (std.mem.eql(u8, key, "title") or std.mem.eql(u8, key, "lang") or std.mem.eql(u8, key, "dir") or
        std.mem.eql(u8, key, "name") or std.mem.eql(u8, key, "placeholder") or std.mem.eql(u8, key, "alt") or
        std.mem.eql(u8, key, "action") or std.mem.eql(u8, key, "method") or std.mem.eql(u8, key, "type") or
        std.mem.eql(u8, key, "href") or std.mem.eql(u8, key, "src"))
    {
        node.setAttr(page.alloc, key, s) catch {};
        return true;
    }
    if (std.mem.eql(u8, key, "textContent") or std.mem.eql(u8, key, "innerText") or std.mem.eql(u8, key, "outerText")) {
        node.setTextContent(page.alloc, s) catch {};
        return true;
    }
    if (std.mem.eql(u8, key, "innerHTML")) {
        const frag = dom.parseFragment(page.alloc, s) catch return false;
        const kids = page.alloc.dupe(*dom.Node, frag.children.items) catch return false;
        node.children.clearRetainingCapacity();
        for (kids) |k| node.appendChild(page.alloc, k) catch {};
        return true;
    }
    if (std.mem.eql(u8, key, "outerHTML")) {
        const parent = node.parent orelse return false;
        const frag = dom.parseFragment(page.alloc, s) catch return false;
        var idx: usize = 0;
        for (parent.children.items, 0..) |c, i| if (c == node) {
            idx = i;
        };
        _ = parent.children.orderedRemove(idx);
        for (frag.children.items, 0..) |k, i| {
            parent.insertBefore(page.alloc, k, if (idx + i < parent.children.items.len) parent.children.items[idx + i] else null) catch {};
        }
        return true;
    }
    if (std.mem.eql(u8, key, "value")) {
        if (std.mem.eql(u8, node.tag, "textarea")) {
            node.setTextContent(page.alloc, s) catch {};
            return true;
        }
        if (std.mem.eql(u8, node.tag, "select")) {
            for (node.children.items) |c| {
                if (c.kind == .element and std.mem.eql(u8, c.tag, "option")) {
                    const ov = c.getAttr("value") orelse (c.textContent(page.alloc) catch "");
                    if (std.mem.eql(u8, ov, s)) {
                        c.setAttr(page.alloc, "selected", "") catch {};
                    } else c.removeAttr("selected");
                }
            }
            return true;
        }
        node.setAttr(page.alloc, "value", s) catch {};
        return true;
    }
    if (std.mem.eql(u8, key, "checked")) {
        if (val == .bool and val.bool) {
            node.setAttr(page.alloc, "checked", "") catch {};
            if (std.mem.eql(u8, node.getAttr("type") orelse "", "radio")) {
                if (node.getAttr("name")) |nm| {
                    if (page.doc) |doc| {
                        var all: std.ArrayList(*dom.Node) = .empty;
                        defer all.deinit(page.alloc);
                        dom.collectElements(doc, "input", &all, page.alloc);
                        for (all.items) |other| {
                            if (other != node and std.mem.eql(u8, other.getAttr("name") orelse "", nm)) other.removeAttr("checked");
                        }
                    }
                }
            }
        } else node.removeAttr("checked");
        return true;
    }
    if (std.mem.eql(u8, key, "disabled")) {
        if (val == .bool and val.bool) node.setAttr(page.alloc, "disabled", "") catch {} else node.removeAttr("disabled");
        return true;
    }
    if (std.mem.eql(u8, key, "hidden")) {
        if (val == .bool and val.bool) node.setAttr(page.alloc, "hidden", "") catch {} else node.removeAttr("hidden");
        return true;
    }
    if (std.mem.eql(u8, key, "selected")) {
        if (val == .bool and val.bool) node.setAttr(page.alloc, "selected", "") catch {} else node.removeAttr("selected");
        return true;
    }
    if (std.mem.eql(u8, key, "tabIndex")) {
        node.setAttr(page.alloc, "tabindex", s) catch {};
        return true;
    }
    if (std.mem.eql(u8, key, "width")) {
        node.setAttr(page.alloc, "width", s) catch {};
        return true;
    }
    if (std.mem.eql(u8, key, "height")) {
        node.setAttr(page.alloc, "height", s) catch {};
        return true;
    }
    return false;
}
fn makeRect(e: *js.Engine, x: f64, y: f64, w: f64, h: f64) !js.Value {
    const o = try e.makeObject(e.obj_proto);
    try o.props.put("x", .{ .num = x });
    try o.props.put("y", .{ .num = y });
    try o.props.put("width", .{ .num = w });
    try o.props.put("height", .{ .num = h });
    try o.props.put("top", .{ .num = y });
    try o.props.put("right", .{ .num = x + w });
    try o.props.put("bottom", .{ .num = y + h });
    try o.props.put("left", .{ .num = x });
    try o.props.put("toJSON", .{ .obj = try e.makeNative("toJSON", 0, rectToJsonNative) });
    return .{ .obj = o };
}
fn rectToJsonNative(e: *js.Engine, _: *js.Object, this: js.Value, _: []const js.Value) !js.Value {
    const o = try e.makeObject(e.obj_proto);
    const fields = [_][]const u8{ "x", "y", "width", "height", "top", "right", "bottom", "left" };
    for (fields) |f| try o.props.put(f, try js.getProperty(e, this, f));
    return .{ .obj = o };
}
fn domMethod(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) js.Error!js.Value {
    var w = wrapOf(e, this) catch return e.typeError("Illegal invocation");
    const page = w.page;
    page.activate();
    const node = w.node;
    const name = func.func.?.name;
    const a0 = if (args.len > 0) args[0] else js.Value.undefined;
    const a1 = if (args.len > 1) args[1] else js.Value.undefined;
    if (std.mem.eql(u8, name, "valueOf")) return this;
    if (std.mem.eql(u8, name, "toString") or std.mem.eql(u8, name, "toLocaleString")) {
        if (node.kind == .document) return .{ .str = "[object HTMLDocument]" };
        if (node.kind == .text) return .{ .str = "[object Text]" };
        if (node.kind == .comment) return .{ .str = "[object Comment]" };
        const upper = std.ascii.upperString(try page.alloc.dupe(u8, node.tag), node.tag);
        return .{ .str = try std.mem.concat(e.alloc, u8, &.{ "[object HTML", upper, "Element]" }) };
    }
    if (std.mem.eql(u8, name, "getAttribute")) {
        const an = try js.toStringE(e, a0);
        if (node.getAttr(an)) |v| return .{ .str = v };
        return .null;
    }
    if (std.mem.eql(u8, name, "setAttribute")) {
        const an = try js.toStringE(e, a0);
        const av = try js.toStringE(e, a1);
        try node.setAttr(page.alloc, an, av);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "hasAttribute")) {
        const an = try js.toStringE(e, a0);
        return .{ .bool = node.hasAttr(an) };
    }
    if (std.mem.eql(u8, name, "removeAttribute")) {
        const an = try js.toStringE(e, a0);
        node.removeAttr(an);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "toggleAttribute")) {
        const an = try js.toStringE(e, a0);
        const has = node.hasAttr(an);
        var force: ?bool = null;
        if (args.len > 1) {
            if (a1 == .bool) force = a1.bool else force = js.truthy(a1);
        }
        const want = force orelse !has;
        if (want) {
            if (!has) try node.setAttr(page.alloc, an, if (args.len > 2) try js.toStringE(e, args[2]) else "");
        } else node.removeAttr(an);
        return .{ .bool = want };
    }
    if (std.mem.eql(u8, name, "getAttributeNames")) {
        var out: std.ArrayList(js.Value) = .empty;
        defer out.deinit(page.alloc);
        for (node.attrs.items) |a| try out.append(page.alloc, .{ .str = a.name });
        return .{ .obj = try e.makeArray(out.items) };
    }
    if (std.mem.eql(u8, name, "appendChild")) {
        const child = nodeOfValue(a0) orelse return e.typeError("appendChild argument is not a Node");
        try node.appendChild(page.alloc, child);
        return a0;
    }
    if (std.mem.eql(u8, name, "removeChild")) {
        const child = nodeOfValue(a0) orelse return e.typeError("removeChild argument is not a Node");
        if (child.parent != node) return e.typeError("removeChild: node is not a child");
        node.removeChild(child);
        return a0;
    }
    if (std.mem.eql(u8, name, "insertBefore")) {
        const child = nodeOfValue(a0) orelse return e.typeError("insertBefore argument is not a Node");
        const ref_node = if (a1 == .undefined or a1 == .null) null else nodeOfValue(a1);
        try node.insertBefore(page.alloc, child, ref_node);
        return a0;
    }
    if (std.mem.eql(u8, name, "replaceChild")) {
        const nw = nodeOfValue(a0) orelse return e.typeError("replaceChild argument is not a Node");
        const old = nodeOfValue(a1) orelse return e.typeError("replaceChild old node is not a Node");
        try node.insertBefore(page.alloc, nw, old);
        node.removeChild(old);
        return a1;
    }
    if (std.mem.eql(u8, name, "append") or std.mem.eql(u8, name, "prepend")) {
        var idx: usize = 0;
        for (args) |arg| {
            const child: *dom.Node = blk: {
                if (arg == .str) {
                    const t = try dom.newText(page.alloc, arg.str);
                    break :blk t;
                }
                break :blk nodeOfValue(arg) orelse return e.typeError("argument is not a Node");
            };
            if (std.mem.eql(u8, name, "append")) {
                try node.appendChild(page.alloc, child);
            } else {
                const ref = if (node.children.items.len > idx) node.children.items[idx] else null;
                try node.insertBefore(page.alloc, child, ref);
                idx += 1;
            }
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "before") or std.mem.eql(u8, name, "after")) {
        const parent = node.parent orelse return .undefined;
        for (args) |arg| {
            const child: *dom.Node = blk: {
                if (arg == .str) break :blk try dom.newText(page.alloc, arg.str);
                break :blk nodeOfValue(arg) orelse return e.typeError("argument is not a Node");
            };
            if (std.mem.eql(u8, name, "before")) {
                try parent.insertBefore(page.alloc, child, node);
            } else {
                const ref = node.nextSibling();
                try parent.insertBefore(page.alloc, child, ref);
            }
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "replaceChildren")) {
        const kids = try page.alloc.dupe(*dom.Node, node.children.items);
        node.children.clearRetainingCapacity();
        for (kids) |k| k.parent = null;
        for (args) |arg| {
            if (arg == .str) {
                const t = try dom.newText(page.alloc, arg.str);
                try node.appendChild(page.alloc, t);
            } else if (nodeOfValue(arg)) |child| {
                try node.appendChild(page.alloc, child);
            }
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "remove")) {
        if (node.parent) |p| p.removeChild(node);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "cloneNode")) {
        const deep = args.len > 0 and js.truthy(a0);
        const cloned = try node.clone(page.alloc, deep);
        return page.wrapNode(cloned);
    }
    if (std.mem.eql(u8, name, "normalize")) return .undefined;
    if (std.mem.eql(u8, name, "querySelector")) {
        const sel = try js.toStringE(e, a0);
        const found = dom.querySelector(page.alloc, node, sel) catch return e.syntaxError("Invalid selector");
        if (found) |f| return page.wrapNode(f);
        return .null;
    }
    if (std.mem.eql(u8, name, "querySelectorAll")) {
        const sel = try js.toStringE(e, a0);
        const all = dom.querySelectorAll(page.alloc, node, sel) catch return e.syntaxError("Invalid selector");
        var out: std.ArrayList(js.Value) = .empty;
        defer out.deinit(page.alloc);
        for (all) |n| try out.append(page.alloc, page.wrapNode(n));
        return .{ .obj = try e.makeArray(out.items) };
    }
    if (std.mem.eql(u8, name, "getElementById")) {
        const id = try js.toStringE(e, a0);
        if (dom.findById(node, id)) |f| return page.wrapNode(f);
        return .null;
    }
    if (std.mem.eql(u8, name, "getElementsByClassName")) {
        const cn = try js.toStringE(e, a0);
        var nodes: std.ArrayList(*dom.Node) = .empty;
        defer nodes.deinit(page.alloc);
        collectByClass(node, cn, &nodes, page.alloc);
        var out: std.ArrayList(js.Value) = .empty;
        defer out.deinit(page.alloc);
        for (nodes.items) |n| try out.append(page.alloc, page.wrapNode(n));
        return .{ .obj = try e.makeArray(out.items) };
    }
    if (std.mem.eql(u8, name, "getElementsByTagName")) {
        const tag = try js.toStringE(e, a0);
        const nodes = try findAllByTag(page, node, tag);
        return .{ .obj = try e.makeArray(nodes) };
    }
    if (std.mem.eql(u8, name, "getElementsByName")) {
        const nm = try js.toStringE(e, a0);
        var out: std.ArrayList(js.Value) = .empty;
        defer out.deinit(page.alloc);
        var all: std.ArrayList(*dom.Node) = .empty;
        defer all.deinit(page.alloc);
        dom.collectElements(node, "*", &all, page.alloc);
        for (all.items) |n| {
            if (std.mem.eql(u8, n.getAttr("name") orelse "", nm)) {
                try out.append(page.alloc, page.wrapNode(n));
            }
        }
        return .{ .obj = try e.makeArray(out.items) };
    }
    if (std.mem.eql(u8, name, "matches")) {
        const sel = try js.toStringE(e, a0);
        const ok = dom.matchesSelector(page.alloc, node, sel) catch return e.syntaxError("Invalid selector");
        return .{ .bool = ok };
    }
    if (std.mem.eql(u8, name, "closest")) {
        const sel = try js.toStringE(e, a0);
        var cur: ?*dom.Node = node;
        while (cur) |n| {
            if (n.kind == .element) {
                const ok = dom.matchesSelector(page.alloc, n, sel) catch return e.syntaxError("Invalid selector");
                if (ok) return page.wrapNode(n);
            }
            cur = n.parent;
        }
        return .null;
    }
    if (std.mem.eql(u8, name, "contains")) {
        const other = nodeOfValue(a0) orelse return .{ .bool = false };
        var cur: ?*dom.Node = other;
        while (cur) |n| {
            if (n == node) return .{ .bool = true };
            cur = n.parent;
        }
        return .{ .bool = false };
    }
    if (std.mem.eql(u8, name, "addEventListener")) {
        const type_name = try js.toStringE(e, a0);
        if (a1 == .obj and a1.obj.func != null) {
            var capture = false;
            if (args.len > 2) {
                const opt = args[2];
                if (opt == .bool) capture = opt.bool else if (opt == .obj) {
                    const cv = try js.getProperty(e, opt, "capture");
                    capture = cv == .bool and cv.bool;
                }
            }
            try page.addListener(node, type_name, a1, capture);
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "removeEventListener")) {
        const type_name = try js.toStringE(e, a0);
        page.removeListener(node, type_name, a1);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "dispatchEvent")) {
        const ok = try page.dispatchExisting(node, a0);
        return .{ .bool = ok };
    }
    if (std.mem.eql(u8, name, "click")) {
        page.clickNode(node);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "focus")) {
        page.focused = node;
        _ = page.dispatchOnNode(node, "focus", false);
        _ = page.dispatchOnNode(node, "focusin", true);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "blur")) {
        if (page.focused == node) page.focused = null;
        _ = page.dispatchOnNode(node, "blur", false);
        _ = page.dispatchOnNode(node, "focusout", true);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "select")) {
        _ = page.dispatchOnNode(node, "select", true);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "getBoundingClientRect")) {
        if (page.nodeRect(node)) |r| return makeRect(e, r.x, r.y, r.w, r.h);
        const wdt = if (node.getAttr("width")) |raw| std.fmt.parseFloat(f64, raw) catch 0 else 0;
        const hgt = if (node.getAttr("height")) |raw| std.fmt.parseFloat(f64, raw) catch 0 else 0;
        return makeRect(e, 0, 0, wdt, hgt);
    }
    if (std.mem.eql(u8, name, "getClientRects")) {
        const r = try domMethod(e, try e.makeNative("getBoundingClientRect", 0, domMethod), this, &.{});
        return .{ .obj = try e.makeArray(&.{r}) };
    }
    if (std.mem.eql(u8, name, "getContext")) {
        const type_str = try js.toStringE(e, a0);
        return canvasContext(page, e, this, node, type_str);
    }
    if (std.mem.eql(u8, name, "toDataURL")) {
        if (node.kind != .element or !std.mem.eql(u8, node.tag, "canvas")) return e.typeError("toDataURL called on non-canvas element");
        const png = try blankPng(page.alloc);
        const encoded = try b64Encode(page.alloc, png);
        return .{ .str = try std.mem.concat(page.alloc, u8, &.{ "data:image/png;base64,", encoded }) };
    }
    if (std.mem.eql(u8, name, "toBlob")) {
        if (a0 == .obj) {
            const png = try blankPng(page.alloc);
            const blob = try page.makeBlob(png, "image/png");
            _ = js.callValue(e, a0, .undefined, &.{blob}) catch |err| page.reportScriptError(err);
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "insertAdjacentHTML")) {
        const pos = try js.toStringE(e, a0);
        const html = try js.toStringE(e, a1);
        const frag = try dom.parseFragment(page.alloc, html);
        const kids = try page.alloc.dupe(*dom.Node, frag.children.items);
        try insertAdjacent(page, node, pos, kids);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "insertAdjacentText")) {
        const pos = try js.toStringE(e, a0);
        const txt = try dom.newText(page.alloc, try js.toStringE(e, a1));
        try insertAdjacent(page, node, pos, &.{txt});
        return .undefined;
    }
    if (std.mem.eql(u8, name, "insertAdjacentElement")) {
        const pos = try js.toStringE(e, a0);
        const child = nodeOfValue(a1) orelse return .null;
        try insertAdjacent(page, node, pos, &.{child});
        return a1;
    }
    if (std.mem.eql(u8, name, "createElement")) {
        const tag_raw = try js.toStringE(e, a0);
        const tag = std.ascii.lowerString(try page.alloc.dupe(u8, tag_raw), tag_raw);
        const el = try dom.newNode(page.alloc, .element, tag);
        if (args.len > 1) {
            const opts = args[1];
            if (opts == .obj) {
                const is_val = try js.getProperty(e, opts, "is");
                if (is_val == .str) try el.setAttr(page.alloc, "is", is_val.str);
            }
        }
        return page.wrapNode(el);
    }
    if (std.mem.eql(u8, name, "createTextNode")) {
        const t = try dom.newText(page.alloc, try js.toStringE(e, a0));
        return page.wrapNode(t);
    }
    if (std.mem.eql(u8, name, "createComment")) {
        const c = try dom.newNode(page.alloc, .comment, "");
        c.data = try js.toStringE(e, a0);
        return page.wrapNode(c);
    }
    if (std.mem.eql(u8, name, "createDocumentFragment")) {
        const f = try dom.newNode(page.alloc, .fragment, "");
        return page.wrapNode(f);
    }
    if (std.mem.eql(u8, name, "createEvent")) {
        const type_str = try js.toStringE(e, a0);
        const ev = try page.makeEvent(type_str, false);
        if (ev == .obj) {
            try ev.obj.props.put("initEvent", .{ .obj = try e.makeNative("initEvent", 3, eventInitNative) });
        }
        return ev;
    }
    if (std.mem.eql(u8, name, "importNode")) {
        const src_node = nodeOfValue(a0) orelse return .null;
        const deep = args.len > 1 and js.truthy(a1);
        const cloned = try src_node.clone(page.alloc, deep);
        return page.wrapNode(cloned);
    }
    if (std.mem.eql(u8, name, "adoptNode")) {
        const child = nodeOfValue(a0) orelse return .null;
        if (child.parent) |p| p.removeChild(child);
        return a0;
    }
    if (std.mem.eql(u8, name, "execCommand")) return .{ .bool = true };
    if (std.mem.eql(u8, name, "hasFocus")) return .{ .bool = true };
    if (std.mem.eql(u8, name, "checkVisibility")) {
        return .{ .bool = page.isCheckVisible(node) };
    }
    if (std.mem.eql(u8, name, "elementFromPoint")) {
        const fx = if (a0 == .num) a0.num else 0;
        const fy = if (a1 == .num) a1.num else 0;
        if (page.elementAtPoint(fx, fy)) |hit| return page.wrapNode(hit);
        return .null;
    }
    if (std.mem.eql(u8, name, "elementsFromPoint")) {
        const fx = if (a0 == .num) a0.num else 0;
        const fy = if (a1 == .num) a1.num else 0;
        var stack: std.ArrayList(js.Value) = .empty;
        defer stack.deinit(page.alloc);
        var cur = page.elementAtPoint(fx, fy);
        while (cur) |n| {
            if (n.kind == .element) try stack.append(page.alloc, page.wrapNode(n));
            cur = n.parent;
        }
        return .{ .obj = try e.makeArray(stack.items) };
    }
    if (std.mem.eql(u8, name, "getSelection")) {
        return getSelectionNative(e, func, this, args);
    }
    if (std.mem.eql(u8, name, "getRootNode")) {
        var cur: *dom.Node = node;
        while (cur.parent) |p| cur = p;
        return page.wrapNode(cur);
    }
    if (std.mem.eql(u8, name, "isEqualNode")) {
        const other = nodeOfValue(a0) orelse return .{ .bool = false };
        const a_html = try dom.outerHtml(page.alloc, node);
        const b_html = try dom.outerHtml(page.alloc, other);
        return .{ .bool = std.mem.eql(u8, a_html, b_html) };
    }
    if (std.mem.eql(u8, name, "isSameNode")) {
        const other = nodeOfValue(a0) orelse return .{ .bool = false };
        return .{ .bool = other == node };
    }
    if (std.mem.eql(u8, name, "compareDocumentPosition")) {
        const other = nodeOfValue(a0) orelse return .{ .num = 1 };
        if (other == node) return .{ .num = 0 };
        var cur: ?*dom.Node = other;
        while (cur) |n| {
            if (n == node) return .{ .num = 20 };
            cur = n.parent;
        }
        cur = node;
        while (cur) |n| {
            if (n == other) return .{ .num = 10 };
            cur = n.parent;
        }
        return .{ .num = 1 };
    }
    if (std.mem.eql(u8, name, "checkValidity") or std.mem.eql(u8, name, "reportValidity")) return .{ .bool = true };
    if (std.mem.eql(u8, name, "requestFullscreen")) {
        return page.promiseResolved(.undefined);
    }
    if (std.mem.eql(u8, name, "animate")) {
        const o = try e.makeObject(e.obj_proto);
        try o.props.put("finished", try page.promiseResolved(.undefined));
        try o.props.put("play", .{ .obj = try e.makeNative("play", 0, noopPageNative) });
        try o.props.put("pause", .{ .obj = try e.makeNative("pause", 0, noopPageNative) });
        try o.props.put("cancel", .{ .obj = try e.makeNative("cancel", 0, noopPageNative) });
        try o.props.put("finish", .{ .obj = try e.makeNative("finish", 0, noopPageNative) });
        try o.props.put("currentTime", .{ .num = 0 });
        try o.props.put("playState", .{ .str = "running" });
        return .{ .obj = o };
    }
    if (std.mem.eql(u8, name, "getAnimations")) return .{ .obj = try e.makeArray(&.{}) };
    if (std.mem.eql(u8, name, "open") and node.kind == .document) return .null;
    if (std.mem.eql(u8, name, "close") and node.kind == .document) return .undefined;
    if (std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "writeln")) {
        var combined: std.Io.Writer.Allocating = .init(page.alloc);
        for (args) |a| try combined.writer.writeAll(try js.toStringE(e, a));
        if (std.mem.eql(u8, name, "writeln")) try combined.writer.writeByte('\n');
        const code = try combined.toOwnedSlice();
        const frag = try dom.parseFragment(page.alloc, code);
        const kids = try page.alloc.dupe(*dom.Node, frag.children.items);
        var target_node = node;
        if (findFirst(page.doc orelse node, "body")) |b| target_node = b;
        for (kids) |k| target_node.appendChild(page.alloc, k) catch {};
        return .undefined;
    }
    if (std.mem.eql(u8, name, "lookupPrefix") or std.mem.eql(u8, name, "lookupNamespaceURI")) return .null;
    if (std.mem.eql(u8, name, "hasAttributeNS") or std.mem.eql(u8, name, "getAttributeNS")) {
        const an = try js.toStringE(e, a1);
        if (std.mem.eql(u8, name, "hasAttributeNS")) return .{ .bool = node.hasAttr(an) };
        if (node.getAttr(an)) |v| return .{ .str = v };
        return .null;
    }
    if (std.mem.eql(u8, name, "setAttributeNS")) {
        const an = try js.toStringE(e, a1);
        try node.setAttr(page.alloc, an, try js.toStringE(e, a1));
        return .undefined;
    }
    if (std.mem.eql(u8, name, "removeAttributeNS")) {
        const an = try js.toStringE(e, a1);
        node.removeAttr(an);
        return .undefined;
    }
    const noop_names = [_][]const u8{
        "scrollIntoView", "scrollTo", "scrollBy", "scroll", "setCustomValidity", "reportValidity", "showModal", "close",
        "showPicker", "setPointerCapture", "releasePointerCapture", "setCapture", "releaseCapture", "exitFullscreen",
        "requestPointerLock", "captureStream",
    };
    for (noop_names) |nn| if (std.mem.eql(u8, name, nn)) {
        if (std.mem.eql(u8, nn, "close") and node.kind == .document) return .undefined;
        return .undefined;
    };
    if (std.mem.eql(u8, name, "hasPointerCapture")) return .{ .bool = false };
    if (std.mem.eql(u8, name, "caretPositionFromPoint")) return .null;
    _ = &w;
    return .undefined;
}
fn insertAdjacent(page: *Page, node: *dom.Node, pos: []const u8, kids: []const *dom.Node) js.Error!void {
    if (std.mem.eql(u8, pos, "beforebegin")) {
        const parent = node.parent orelse return;
        for (kids) |k| try parent.insertBefore(page.alloc, k, node);
    } else if (std.mem.eql(u8, pos, "afterbegin")) {
        var idx: usize = 0;
        for (kids) |k| {
            const ref = if (idx < node.children.items.len) node.children.items[idx] else null;
            try node.insertBefore(page.alloc, k, ref);
            idx += 1;
        }
    } else if (std.mem.eql(u8, pos, "beforeend")) {
        for (kids) |k| try node.appendChild(page.alloc, k);
    } else if (std.mem.eql(u8, pos, "afterend")) {
        const parent = node.parent orelse return;
        const ref = node.nextSibling();
        for (kids) |k| try parent.insertBefore(page.alloc, k, ref);
    } else {
        return error.Throw;
    }
}
fn eventInitNative(e: *js.Engine, _: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    if (this == .obj) {
        try js.setProperty(e, this, "type", argOr(args, 0));
        try js.setProperty(e, this, "bubbles", .{ .bool = js.truthy(argOr(args, 1)) });
        try js.setProperty(e, this, "cancelable", .{ .bool = js.truthy(argOr(args, 2)) });
    }
    return .undefined;
}
fn argOr(args: []const js.Value, i: usize) js.Value {
    return if (i < args.len) args[i] else .undefined;
}
const chunk_marker_page_c = 0;

fn iteratorNextPage(e: *js.Engine, _: *js.Object, this: js.Value, _: []const js.Value) !js.Value {
    if (this != .obj) return .undefined;
    const res = try e.makeObject(e.obj_proto);
    const idx_val = this.obj.props.get("__idx") orelse js.Value{ .num = 0 };
    const idx: usize = if (idx_val.num < 0) 0 else @intFromFloat(idx_val.num);
    if (this.obj.list) |l| {
        if (idx < l.items.len) {
            try this.obj.props.put("__idx", .{ .num = @floatFromInt(idx + 1) });
            try res.props.put("value", l.items[idx]);
            try res.props.put("done", .{ .bool = false });
            return .{ .obj = res };
        }
    }
    try res.props.put("value", .undefined);
    try res.props.put("done", .{ .bool = true });
    return .{ .obj = res };
}
fn iteratorSelfPage(_: *js.Engine, _: *js.Object, this: js.Value, _: []const js.Value) !js.Value {
    return this;
}
fn noopPageNative(_: *js.Engine, _: *js.Object, _: js.Value, _: []const js.Value) !js.Value {
    return .undefined;
}
fn plainProtoCtor(e: *js.Engine, func: *js.Object, this: js.Value, _: []const js.Value) !js.Value {
    _ = func;
    if (this == .obj and this.obj != e.global) return this;
    return .{ .obj = try e.makeObject(e.obj_proto) };
}
fn eventMethod(e: *js.Engine, func: *js.Object, this: js.Value, _: []const js.Value) !js.Value {
    const name = func.func.?.name;
    if (this != .obj) return .undefined;
    if (std.mem.eql(u8, name, "preventDefault")) {
        try js.setProperty(e, this, "defaultPrevented", .{ .bool = true });
        return .undefined;
    }
    if (std.mem.eql(u8, name, "stopPropagation") or std.mem.eql(u8, name, "stopImmediatePropagation")) {
        try js.setProperty(e, this, "__stop", .{ .bool = true });
        return .undefined;
    }
    if (std.mem.eql(u8, name, "composedPath")) {
        var out: std.ArrayList(js.Value) = .empty;
        defer out.deinit(e.alloc);
        const target = try js.getProperty(e, this, "target");
        if (target == .obj) try out.append(e.alloc, target);
        return .{ .obj = try e.makeArray(out.items) };
    }
    return .undefined;
}
fn eventCtorNative(e: *js.Engine, _: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse {
        const o = try e.makeObject(e.obj_proto);
        try o.props.put("type", .{ .str = try js.toStringE(e, argOr(args, 0)) });
        return .{ .obj = o };
    };
    const type_name = try js.toStringE(e, argOr(args, 0));
    var bubbles = false;
    if (args.len > 1 and args[1] == .obj) {
        const bv = try js.getProperty(e, args[1], "bubbles");
        bubbles = bv == .bool and bv.bool;
    }
    const ev = try page.makeEvent(type_name, bubbles);
    if (ev == .obj and args.len > 1 and args[1] == .obj) {
        const detail = try js.getProperty(e, args[1], "detail");
        try ev.obj.props.put("detail", detail);
        const cancelable = try js.getProperty(e, args[1], "cancelable");
        if (cancelable == .bool) try ev.obj.props.put("cancelable", cancelable);
    }
    return ev;
}

const style_vtable: js.VTable = .{ .get = styleGetFn, .set = styleSetFn, .call = domCall };
fn styleMethodNames() std.StaticStringMap(void) {
    return std.StaticStringMap(void).initComptime(.{
        .{ "getPropertyValue", {} }, .{ "setProperty", {} }, .{ "removeProperty", {} },
        .{ "getPropertyPriority", {} }, .{ "item", {} },
    });
}
fn styleGetFn(ptr: *anyopaque, e: *js.Engine, key: []const u8) ?js.Value {
    const w: *StyleWrap = @ptrCast(@alignCast(ptr));
    if (std.mem.eql(u8, key, "cssText")) return .{ .str = w.node.getAttr("style") orelse "" };
    if (styleMethodNames().has(key)) return methodObj(e, key, styleMethod);
    const dash = camelToDash(w.page.alloc, key) catch return .{ .str = "" };
    return .{ .str = getInlineStyle(w.page, w.node, dash) };
}
fn styleSetFn(ptr: *anyopaque, e: *js.Engine, key: []const u8, val: js.Value) bool {
    const w: *StyleWrap = @ptrCast(@alignCast(ptr));
    const s = js.toStringE(e, val) catch return false;
    if (std.mem.eql(u8, key, "cssText")) {
        w.node.setAttr(w.page.alloc, "style", s) catch {};
        return true;
    }
    if (styleMethodNames().has(key)) return false;
    const dash = camelToDash(w.page.alloc, key) catch return false;
    setInlineStyle(w.page, w.node, dash, s);
    return true;
}
fn styleMethod(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const name = func.func.?.name;
    if (this != .obj or this.obj.host == null) return .undefined;
    const h = this.obj.host.?;
    if (h.vt != &style_vtable) return .undefined;
    const w: *StyleWrap = @ptrCast(@alignCast(h.ptr));
    const page = w.page;
    const node = w.node;
    const a0 = argOr(args, 0);
    const a1 = argOr(args, 1);
    if (std.mem.eql(u8, name, "getPropertyValue")) {
        return .{ .str = getInlineStyle(page, node, try js.toStringE(e, a0)) };
    }
    if (std.mem.eql(u8, name, "setProperty")) {
        const prop = try js.toStringE(e, a0);
        const val = try js.toStringE(e, a1);
        setInlineStyle(page, node, prop, val);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "removeProperty")) {
        const prop = try js.toStringE(e, a0);
        const old = getInlineStyle(page, node, prop);
        setInlineStyle(page, node, prop, "");
        return .{ .str = try page.alloc.dupe(u8, old) };
    }
    if (std.mem.eql(u8, name, "getPropertyPriority")) return .{ .str = "" };
    if (std.mem.eql(u8, name, "item")) {
        const n = try js.toNumber(e, a0);
        const idx: usize = if (n < 0) 0 else @intFromFloat(n);
        const style = node.getAttr("style") orelse return .{ .str = "" };
        var decls = try parseStyleDecls(page.alloc, style);
        defer decls.deinit(page.alloc);
        if (idx < decls.items.len) return .{ .str = decls.items[idx].name };
        return .{ .str = "" };
    }
    return .undefined;
}
const dataset_vtable: js.VTable = .{ .get = datasetGetFn, .set = datasetSetFn, .call = domCall };
fn datasetGetFn(ptr: *anyopaque, _: *js.Engine, key: []const u8) ?js.Value {
    const w: *DatasetWrap = @ptrCast(@alignCast(ptr));
    const attr = std.fmt.allocPrint(w.page.alloc, "data-{s}", .{camelToDash(w.page.alloc, key) catch return .undefined}) catch return .undefined;
    if (w.node.getAttr(attr)) |v| return .{ .str = v };
    return .undefined;
}
fn datasetSetFn(ptr: *anyopaque, e: *js.Engine, key: []const u8, val: js.Value) bool {
    const w: *DatasetWrap = @ptrCast(@alignCast(ptr));
    const attr = std.fmt.allocPrint(w.page.alloc, "data-{s}", .{camelToDash(w.page.alloc, key) catch return false}) catch return false;
    const s = js.toStringE(e, val) catch return false;
    w.node.setAttr(w.page.alloc, attr, s) catch {};
    return true;
}
const classlist_vtable: js.VTable = .{ .get = classListGetFn, .set = classListSetFn, .call = domCall };
fn classListGetFn(ptr: *anyopaque, e: *js.Engine, key: []const u8) ?js.Value {
    const w: *ClassListWrap = @ptrCast(@alignCast(ptr));
    const page = w.page;
    const names = [_][]const u8{ "add", "remove", "toggle", "contains", "replace", "item", "forEach", "entries", "keys", "values", "supports", "toString", "Symbol(Symbol.iterator)" };
    for (names) |n| {
        if (std.mem.eql(u8, key, n)) return methodObj(e, key, classListMethod);
    }
    var tokens = classTokens(page.alloc, w.node) catch return .{ .num = 0 };
    defer tokens.deinit(page.alloc);
    if (std.mem.eql(u8, key, "length")) return .{ .num = @floatFromInt(tokens.items.len) };
    if (std.mem.eql(u8, key, "value")) return .{ .str = w.node.getAttr("class") orelse "" };
    if (isIndexKey(key)) |ix| {
        if (ix < tokens.items.len) return .{ .str = tokens.items[ix] };
        return .undefined;
    }
    return null;
}
fn classListSetFn(ptr: *anyopaque, e: *js.Engine, key: []const u8, val: js.Value) bool {
    const w: *ClassListWrap = @ptrCast(@alignCast(ptr));
    if (std.mem.eql(u8, key, "value")) {
        const s = js.toStringE(e, val) catch return false;
        w.node.setAttr(w.page.alloc, "class", s) catch {};
        return true;
    }
    return false;
}
fn classListMethod(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const name = func.func.?.name;
    if (this != .obj or this.obj.host == null) return .undefined;
    const h = this.obj.host.?;
    if (h.vt != &classlist_vtable) return .undefined;
    const w: *ClassListWrap = @ptrCast(@alignCast(h.ptr));
    const page = w.page;
    const node = w.node;
    page.activate();
    if (std.mem.eql(u8, name, "toString")) return .{ .str = node.getAttr("class") orelse "" };
    if (std.mem.eql(u8, name, "Symbol(Symbol.iterator)") or std.mem.eql(u8, name, "values")) {
        var tokens = try classTokens(page.alloc, node);
        defer tokens.deinit(page.alloc);
        var vals: std.ArrayList(js.Value) = .empty;
        defer vals.deinit(page.alloc);
        for (tokens.items) |t| try vals.append(page.alloc, .{ .str = t });
        return page.makeIterator(vals.items);
    }
    if (std.mem.eql(u8, name, "entries")) {
        var tokens = try classTokens(page.alloc, node);
        defer tokens.deinit(page.alloc);
        var vals: std.ArrayList(js.Value) = .empty;
        defer vals.deinit(page.alloc);
        for (tokens.items, 0..) |t, i| try vals.append(page.alloc, .{ .obj = try e.makeArray(&.{ .{ .num = @floatFromInt(i) }, .{ .str = t } }) });
        return page.makeIterator(vals.items);
    }
    if (std.mem.eql(u8, name, "keys")) {
        var tokens = try classTokens(page.alloc, node);
        defer tokens.deinit(page.alloc);
        var vals: std.ArrayList(js.Value) = .empty;
        defer vals.deinit(page.alloc);
        for (tokens.items, 0..) |_, i| try vals.append(page.alloc, .{ .num = @floatFromInt(i) });
        return page.makeIterator(vals.items);
    }
    if (std.mem.eql(u8, name, "forEach")) {
        const cb = argOr(args, 0);
        var tokens = try classTokens(page.alloc, node);
        defer tokens.deinit(page.alloc);
        for (tokens.items, 0..) |t, i| {
            _ = try js.callValue(e, cb, argOr(args, 1), &.{ .{ .str = t }, .{ .num = @floatFromInt(i) }, this });
        }
        return .undefined;
    }
    var tokens = try classTokens(page.alloc, node);
    defer tokens.deinit(page.alloc);
    const containsTok = struct {
        fn f(list: []const []const u8, tok: []const u8) bool {
            for (list) |x| if (std.mem.eql(u8, x, tok)) return true;
            return false;
        }
        fn remove(list: *std.ArrayList([]const u8), tok: []const u8) void {
            for (list.items, 0..) |x, i| {
                if (std.mem.eql(u8, x, tok)) {
                    _ = list.orderedRemove(i);
                    return;
                }
            }
        }
    };
    if (std.mem.eql(u8, name, "contains")) {
        const tok = try js.toStringE(e, argOr(args, 0));
        return .{ .bool = containsTok.f(tokens.items, tok) };
    }
    if (std.mem.eql(u8, name, "add")) {
        for (args) |a| {
            const tok = try js.toStringE(e, a);
            if (tok.len == 0 or std.mem.indexOfAny(u8, tok, " \t\n\r\x0c") != null) return e.typeError("Invalid token");
            if (!containsTok.f(tokens.items, tok)) try tokens.append(page.alloc, tok);
        }
        setClassAttr(page, node, tokens.items);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "remove")) {
        for (args) |a| {
            const tok = try js.toStringE(e, a);
            containsTok.remove(&tokens, tok);
        }
        setClassAttr(page, node, tokens.items);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "toggle")) {
        const tok = try js.toStringE(e, argOr(args, 0));
        const has = containsTok.f(tokens.items, tok);
        var want = !has;
        if (args.len > 1) want = js.truthy(args[1]);
        if (want and !has) try tokens.append(page.alloc, tok);
        if (!want and has) containsTok.remove(&tokens, tok);
        setClassAttr(page, node, tokens.items);
        return .{ .bool = want };
    }
    if (std.mem.eql(u8, name, "replace")) {
        const old_tok = try js.toStringE(e, argOr(args, 0));
        const new_tok = try js.toStringE(e, argOr(args, 1));
        var done = false;
        for (tokens.items) |*t| {
            if (std.mem.eql(u8, t.*, old_tok)) {
                t.* = new_tok;
                done = true;
            }
        }
        if (done) setClassAttr(page, node, tokens.items);
        return .{ .bool = done };
    }
    if (std.mem.eql(u8, name, "item")) {
        const n = try js.toNumber(e, argOr(args, 0));
        const ix: usize = if (n < 0) 0 else @intFromFloat(n);
        if (ix < tokens.items.len) return .{ .str = tokens.items[ix] };
        return .null;
    }
    if (std.mem.eql(u8, name, "supports")) {
        const tok = try js.toStringE(e, argOr(args, 0));
        return .{ .bool = tok.len > 0 and std.mem.indexOfAny(u8, tok, " \t\n\r\x0c") == null };
    }
    return .undefined;
}
const storage_vtable: js.VTable = .{ .get = storageGetFn, .set = storageSetFn, .call = domCall };
fn storageGetFn(ptr: *anyopaque, e: *js.Engine, key: []const u8) ?js.Value {
    const w: *StorageWrap = @ptrCast(@alignCast(ptr));
    const page = w.page;
    const names = [_][]const u8{ "getItem", "setItem", "removeItem", "clear", "key" };
    for (names) |n| if (std.mem.eql(u8, key, n)) return methodObj(e, key, storageMethod);
    const origin = originOf(page.url);
    if (std.mem.eql(u8, key, "length")) {
        const map = page.ctx.storageFor(origin, w.session) catch return .{ .num = 0 };
        return .{ .num = @floatFromInt(map.count()) };
    }
    const map = page.ctx.storageFor(origin, w.session) catch return .undefined;
    if (map.get(key)) |v| return .{ .str = v };
    return .undefined;
}
fn storageSetFn(ptr: *anyopaque, e: *js.Engine, key: []const u8, val: js.Value) bool {
    const w: *StorageWrap = @ptrCast(@alignCast(ptr));
    const page = w.page;
    const s = js.toStringE(e, val) catch return false;
    const origin = originOf(page.url);
    const map = page.ctx.storageFor(origin, w.session) catch return false;
    map.put(key, s) catch {};
    return true;
}
fn storageMethod(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const name = func.func.?.name;
    if (this != .obj or this.obj.host == null) return .undefined;
    const h = this.obj.host.?;
    if (h.vt != &storage_vtable) return .undefined;
    const w: *StorageWrap = @ptrCast(@alignCast(h.ptr));
    const page = w.page;
    const origin = originOf(page.url);
    const map = try page.ctx.storageFor(origin, w.session);
    if (std.mem.eql(u8, name, "getItem")) {
        const k = try js.toStringE(e, argOr(args, 0));
        if (map.get(k)) |v| return .{ .str = v };
        return .null;
    }
    if (std.mem.eql(u8, name, "setItem")) {
        try map.put(try js.toStringE(e, argOr(args, 0)), try js.toStringE(e, argOr(args, 1)));
        return .undefined;
    }
    if (std.mem.eql(u8, name, "removeItem")) {
        _ = map.remove(try js.toStringE(e, argOr(args, 0)));
        return .undefined;
    }
    if (std.mem.eql(u8, name, "clear")) {
        map.clearRetainingCapacity();
        return .undefined;
    }
    if (std.mem.eql(u8, name, "key")) {
        const n = try js.toNumber(e, argOr(args, 0));
        const ix: usize = if (n < 0) 0 else @intFromFloat(n);
        var it = map.keyIterator();
        var i: usize = 0;
        while (it.next()) |k| : (i += 1) {
            if (i == ix) return .{ .str = k.* };
        }
        return .null;
    }
    return .undefined;
}
const location_vtable: js.VTable = .{ .get = locationGetFn, .set = locationSetFn, .call = domCall };
fn locationGetFn(ptr: *anyopaque, e: *js.Engine, key: []const u8) ?js.Value {
    const w: *LocationWrap = @ptrCast(@alignCast(ptr));
    const page = w.page;
    const names = [_][]const u8{ "assign", "replace", "reload", "toString", "valueOf" };
    for (names) |n| if (std.mem.eql(u8, key, n)) return methodObj(e, key, locationMethod);
    const p = splitUrl(page.url);
    if (std.mem.eql(u8, key, "href")) return .{ .str = page.url };
    if (std.mem.eql(u8, key, "protocol")) return .{ .str = std.fmt.allocPrint(page.alloc, "{s}:", .{p.scheme}) catch return null };
    if (std.mem.eql(u8, key, "host")) {
        if (p.port) |port| return .{ .str = std.fmt.allocPrint(page.alloc, "{s}:{s}", .{ p.host, port }) catch return null };
        return .{ .str = p.host };
    }
    if (std.mem.eql(u8, key, "hostname")) return .{ .str = p.host };
    if (std.mem.eql(u8, key, "port")) return .{ .str = p.port orelse "" };
    if (std.mem.eql(u8, key, "pathname")) return .{ .str = if (p.path.len == 0) "/" else p.path };
    if (std.mem.eql(u8, key, "search")) {
        if (p.query) |q| return .{ .str = std.fmt.allocPrint(page.alloc, "?{s}", .{q}) catch return null };
        return .{ .str = "" };
    }
    if (std.mem.eql(u8, key, "hash")) {
        if (std.mem.indexOfScalar(u8, page.url, '#')) |fi| return .{ .str = page.url[fi..] };
        return .{ .str = "" };
    }
    if (std.mem.eql(u8, key, "origin")) {
        if (p.port) |port| return .{ .str = std.fmt.allocPrint(page.alloc, "{s}://{s}:{s}", .{ p.scheme, p.host, port }) catch return null };
        return .{ .str = std.fmt.allocPrint(page.alloc, "{s}://{s}", .{ p.scheme, p.host }) catch return null };
    }
    return null;
}
fn rebuildUrl(page: *Page, scheme: []const u8, host: []const u8, port: ?[]const u8, path: []const u8, query: ?[]const u8, frag: ?[]const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(page.alloc);
    try out.writer.writeAll(scheme);
    try out.writer.writeAll("://");
    try out.writer.writeAll(host);
    if (port) |pt| {
        try out.writer.writeByte(':');
        try out.writer.writeAll(pt);
    }
    try out.writer.writeAll(if (path.len == 0) "/" else path);
    if (query) |q| {
        if (q.len > 0) {
            try out.writer.writeByte('?');
            try out.writer.writeAll(q);
        }
    }
    if (frag) |f| {
        try out.writer.writeByte('#');
        try out.writer.writeAll(f);
    }
    return out.toOwnedSlice();
}
fn locationSetFn(ptr: *anyopaque, e: *js.Engine, key: []const u8, val: js.Value) bool {
    const w: *LocationWrap = @ptrCast(@alignCast(ptr));
    const page = w.page;
    const s = js.toStringE(e, val) catch return false;
    const p = splitUrl(page.url);
    var frag: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, page.url, '#')) |fi| frag = page.url[fi + 1 ..];
    if (std.mem.eql(u8, key, "href")) {
        page.pending_nav = resolveUrl(page.alloc, page.url, s) catch s;
        return true;
    }
    if (std.mem.eql(u8, key, "pathname")) {
        const np = if (s.len > 0 and s[0] == '/') s else std.fmt.allocPrint(page.alloc, "/{s}", .{s}) catch return false;
        page.pending_nav = rebuildUrl(page, p.scheme, p.host, p.port, np, p.query, frag) catch return false;
        return true;
    }
    if (std.mem.eql(u8, key, "search")) {
        const q: []const u8 = if (s.len > 0 and s[0] == '?') s[1..] else s;
        page.pending_nav = rebuildUrl(page, p.scheme, p.host, p.port, p.path, q, frag) catch return false;
        return true;
    }
    if (std.mem.eql(u8, key, "hash")) {
        const f: []const u8 = if (s.len > 0 and s[0] == '#') s[1..] else s;
        page.pending_nav = rebuildUrl(page, p.scheme, p.host, p.port, p.path, p.query, f) catch return false;
        return true;
    }
    if (std.mem.eql(u8, key, "host")) {
        const auth = splitUrl(std.mem.concat(page.alloc, u8, &.{ "//", s }) catch return false);
        page.pending_nav = rebuildUrl(page, p.scheme, auth.host, auth.port, p.path, p.query, frag) catch return false;
        return true;
    }
    if (std.mem.eql(u8, key, "hostname")) {
        page.pending_nav = rebuildUrl(page, p.scheme, s, p.port, p.path, p.query, frag) catch return false;
        return true;
    }
    if (std.mem.eql(u8, key, "port")) {
        page.pending_nav = rebuildUrl(page, p.scheme, p.host, if (s.len == 0) null else s, p.path, p.query, frag) catch return false;
        return true;
    }
    if (std.mem.eql(u8, key, "protocol")) {
        const sch = std.mem.trimEnd(u8, s, ":");
        page.pending_nav = rebuildUrl(page, sch, p.host, p.port, p.path, p.query, frag) catch return false;
        return true;
    }
    return false;
}
fn locationMethod(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const name = func.func.?.name;
    _ = this;
    const page = active_page orelse return .undefined;
    page.activate();
    if (std.mem.eql(u8, name, "toString") or std.mem.eql(u8, name, "valueOf")) return .{ .str = page.url };
    if (std.mem.eql(u8, name, "assign") or std.mem.eql(u8, name, "replace")) {
        const u = try js.toStringE(e, argOr(args, 0));
        page.pending_nav = try resolveUrl(page.alloc, page.url, u);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "reload")) {
        page.pending_nav = page.url;
        return .undefined;
    }
    return .undefined;
}
const image_vtable: js.VTable = .{ .get = imageGetFn, .set = imageSetFn, .call = domCall };
fn imageGetFn(ptr: *anyopaque, e: *js.Engine, key: []const u8) ?js.Value {
    const w: *ImageWrap = @ptrCast(@alignCast(ptr));
    _ = e;
    if (std.mem.eql(u8, key, "src")) {
        if (w.obj.props.get("__src")) |v| return v;
        return .{ .str = "" };
    }
    if (std.mem.eql(u8, key, "width") or std.mem.eql(u8, key, "naturalWidth")) {
        if (w.obj.props.get("__w")) |v| return v;
        return .{ .num = 0 };
    }
    if (std.mem.eql(u8, key, "height") or std.mem.eql(u8, key, "naturalHeight")) {
        if (w.obj.props.get("__h")) |v| return v;
        return .{ .num = 0 };
    }
    if (std.mem.eql(u8, key, "complete")) {
        if (w.obj.props.get("__complete")) |v| return v;
        return .{ .bool = false };
    }
    if (std.mem.eql(u8, key, "currentSrc")) {
        if (w.obj.props.get("__src")) |v| return v;
        return .{ .str = "" };
    }
    return null;
}
fn imageSetFn(ptr: *anyopaque, e: *js.Engine, key: []const u8, val: js.Value) bool {
    const w: *ImageWrap = @ptrCast(@alignCast(ptr));
    if (std.mem.eql(u8, key, "src")) {
        const s = js.toStringE(e, val) catch return false;
        w.obj.props.put("__src", .{ .str = s }) catch {};
        w.obj.props.put("__complete", .{ .bool = false }) catch {};
        if (s.len == 0) return true;
        const page = w.page;
        page.activate();
        if (std.mem.startsWith(u8, s, "data:")) {
            w.obj.props.put("__complete", .{ .bool = true }) catch {};
            fireImageEvent(page, e, w.obj, "load");
            return true;
        }
        const resolved = resolveUrl(page.alloc, page.url, s) catch s;
        const resp = page.fetchRaw(resolved, "GET", &.{}, null) catch {
            w.obj.props.put("__complete", .{ .bool = true }) catch {};
            fireImageEvent(page, e, w.obj, "error");
            return true;
        };
        if (resp.body.len >= 24 and std.mem.eql(u8, resp.body[0..8], "\x89PNG\r\n\x1a\n")) {
            const wdt = std.mem.readInt(u32, resp.body[16..20][0..4], .big);
            const hgt = std.mem.readInt(u32, resp.body[20..24][0..4], .big);
            w.obj.props.put("__w", .{ .num = @floatFromInt(wdt) }) catch {};
            w.obj.props.put("__h", .{ .num = @floatFromInt(hgt) }) catch {};
        }
        w.obj.props.put("__complete", .{ .bool = true }) catch {};
        fireImageEvent(page, e, w.obj, "load");
        return true;
    }
    if (std.mem.eql(u8, key, "width")) {
        w.obj.props.put("__w", val) catch {};
        return true;
    }
    if (std.mem.eql(u8, key, "height")) {
        w.obj.props.put("__h", val) catch {};
        return true;
    }
    return false;
}
fn fireImageEvent(page: *Page, e: *js.Engine, obj: *js.Object, type_name: []const u8) void {
    const handler_name = std.fmt.allocPrint(page.alloc, "on{s}", .{type_name}) catch return;
    const hv = js.getProperty(e, .{ .obj = obj }, handler_name) catch return;
    if (hv == .obj and hv.obj.func != null) {
        const ev = page.makeEvent(type_name, false) catch return;
        if (ev == .obj) ev.obj.props.put("target", .{ .obj = obj }) catch {};
        _ = js.callValue(e, hv, .{ .obj = obj }, &.{ev}) catch |err| page.reportScriptError(err);
    }
}
fn canvasContext(_: *Page, e: *js.Engine, this: js.Value, node: *dom.Node, type_str: []const u8) js.Error!js.Value {
    if (std.mem.eql(u8, type_str, "2d")) {
        if (this == .obj) {
            if (this.obj.props.get("__ctx2d")) |cached| return cached;
        }
        const o = try e.makeObject(e.obj_proto);
        o.kind_tag = "CanvasRenderingContext2D";
        try o.props.put("canvas", this);
        try o.props.put("fillStyle", .{ .str = "#000000" });
        try o.props.put("strokeStyle", .{ .str = "#000000" });
        try o.props.put("globalAlpha", .{ .num = 1 });
        try o.props.put("globalCompositeOperation", .{ .str = "source-over" });
        try o.props.put("font", .{ .str = "10px sans-serif" });
        try o.props.put("textAlign", .{ .str = "start" });
        try o.props.put("textBaseline", .{ .str = "alphabetic" });
        try o.props.put("lineWidth", .{ .num = 1 });
        try o.props.put("lineCap", .{ .str = "butt" });
        try o.props.put("lineJoin", .{ .str = "miter" });
        try o.props.put("miterLimit", .{ .num = 10 });
        try o.props.put("shadowColor", .{ .str = "rgba(0, 0, 0, 0)" });
        try o.props.put("shadowBlur", .{ .num = 0 });
        try o.props.put("shadowOffsetX", .{ .num = 0 });
        try o.props.put("shadowOffsetY", .{ .num = 0 });
        try o.props.put("imageSmoothingEnabled", .{ .bool = true });
        try o.props.put("direction", .{ .str = "ltr" });
        try o.props.put("filter", .{ .str = "none" });
        const methods = [_][]const u8{
            "fillRect", "strokeRect", "clearRect", "fillText", "strokeText", "beginPath", "closePath", "moveTo", "lineTo",
            "bezierCurveTo", "quadraticCurveTo", "arc", "arcTo", "ellipse", "rect", "fill", "stroke", "save", "restore",
            "translate", "rotate", "scale", "transform", "setTransform", "resetTransform", "setLineDash", "getLineDash",
            "clip", "drawImage", "putImageData", "createPattern", "measureText", "getImageData", "createImageData",
            "createLinearGradient", "createRadialGradient", "createConicGradient", "isPointInPath", "isPointInStroke",
            "roundRect", "getTransform",
        };
        for (methods) |m| try o.props.put(m, .{ .obj = try e.makeNative(m, 1, canvasMethod) });
        if (this == .obj) try this.obj.props.put("__ctx2d", .{ .obj = o });
        _ = node;
        return .{ .obj = o };
    }
    if (std.mem.startsWith(u8, type_str, "webgl")) {
        if (this == .obj) {
            if (this.obj.props.get("__webgl")) |cached| return cached;
        }
        const o = try e.makeObject(e.obj_proto);
        o.kind_tag = if (std.mem.eql(u8, type_str, "webgl2")) "WebGL2RenderingContext" else "WebGLRenderingContext";
        try o.props.put("canvas", this);
        const consts = [_]struct { name: []const u8, val: f64 }{
            .{ .name = "DEPTH_BUFFER_BIT", .val = 256 }, .{ .name = "STENCIL_BUFFER_BIT", .val = 1024 },
            .{ .name = "COLOR_BUFFER_BIT", .val = 16384 }, .{ .name = "POINTS", .val = 0 },
            .{ .name = "LINES", .val = 1 }, .{ .name = "TRIANGLES", .val = 4 },
            .{ .name = "VERTEX_SHADER", .val = 35633 }, .{ .name = "FRAGMENT_SHADER", .val = 35632 },
            .{ .name = "ARRAY_BUFFER", .val = 34962 }, .{ .name = "ELEMENT_ARRAY_BUFFER", .val = 34963 },
            .{ .name = "STATIC_DRAW", .val = 35044 }, .{ .name = "DYNAMIC_DRAW", .val = 35048 },
            .{ .name = "TEXTURE_2D", .val = 3553 }, .{ .name = "TEXTURE0", .val = 33984 },
            .{ .name = "RGBA", .val = 6408 }, .{ .name = "UNSIGNED_BYTE", .val = 5121 },
            .{ .name = "UNSIGNED_SHORT", .val = 5123 }, .{ .name = "FLOAT", .val = 5126 },
            .{ .name = "DEPTH_TEST", .val = 2929 }, .{ .name = "BLEND", .val = 3042 },
            .{ .name = "CULL_FACE", .val = 2884 }, .{ .name = "FRONT", .val = 1024 },
            .{ .name = "BACK", .val = 1025 }, .{ .name = "TEXTURE_MAG_FILTER", .val = 10240 },
            .{ .name = "TEXTURE_MIN_FILTER", .val = 10241 }, .{ .name = "TEXTURE_WRAP_S", .val = 10242 },
            .{ .name = "TEXTURE_WRAP_T", .val = 10243 }, .{ .name = "LINEAR", .val = 9729 },
            .{ .name = "NEAREST", .val = 9728 }, .{ .name = "CLAMP_TO_EDGE", .val = 33071 },
            .{ .name = "REPEAT", .val = 10497 }, .{ .name = "NO_ERROR", .val = 0 },
            .{ .name = "INVALID_OPERATION", .val = 1282 }, .{ .name = "INVALID_ENUM", .val = 1280 },
            .{ .name = "INVALID_VALUE", .val = 1281 }, .{ .name = "OUT_OF_MEMORY", .val = 1285 },
            .{ .name = "MAX_TEXTURE_SIZE", .val = 3379 }, .{ .name = "MAX_VIEWPORT_DIMS", .val = 3428 },
            .{ .name = "VERSION", .val = 7938 }, .{ .name = "VENDOR", .val = 7936 },
            .{ .name = "RENDERER", .val = 7937 }, .{ .name = "SHADING_LANGUAGE_VERSION", .val = 35724 },
            .{ .name = "UNPACK_FLIP_Y_WEBGL", .val = 37440 },
        };
        for (consts) |c| try o.props.put(c.name, .{ .num = c.val });
        const methods = [_][]const u8{
            "getParameter", "getExtension", "getSupportedExtensions", "getShaderPrecisionFormat", "getContextAttributes",
            "getActiveUniform", "getActiveAttrib", "getUniformLocation", "getAttribLocation", "getProgramInfoLog",
            "getShaderInfoLog", "getError", "getBoundBuffer", "getBufferParameter", "getTexParameter",
        };
        for (methods) |m| try o.props.put(m, .{ .obj = try e.makeNative(m, 2, webglMethod) });
        if (this == .obj) try this.obj.props.put("__webgl", .{ .obj = o });
        return .{ .obj = o };
    }
    return .null;
}
fn canvasMethod(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const name = func.func.?.name;
    if (std.mem.eql(u8, name, "measureText")) {
        const text = try js.toStringE(e, argOr(args, 0));
        var font_size: f64 = 10;
        if (this == .obj) {
            const fv = try js.getProperty(e, this, "font");
            if (fv == .str) {
                const fs = fv.str;
                var num_buf: std.ArrayList(u8) = .empty;
                defer num_buf.deinit(e.alloc);
                for (fs) |c| {
                    if (std.ascii.isDigit(c) or c == '.') {
                        num_buf.append(e.alloc, c) catch {};
                    } else if (num_buf.items.len > 0) break;
                }
                if (num_buf.items.len > 0) {
                    font_size = std.fmt.parseFloat(f64, num_buf.items) catch 10;
                }
            }
        }
        const o = try e.makeObject(e.obj_proto);
        try o.props.put("width", .{ .num = @as(f64, @floatFromInt(cpCountLocal(text))) * font_size * 0.6 });
        return .{ .obj = o };
    }
    if (std.mem.eql(u8, name, "getImageData") or std.mem.eql(u8, name, "createImageData")) {
        var w: usize = 1;
        var h: usize = 1;
        if (std.mem.eql(u8, name, "getImageData")) {
            if (args.len > 2) w = @intFromFloat(@max(0, try js.toNumber(e, args[2])));
            if (args.len > 3) h = @intFromFloat(@max(0, try js.toNumber(e, args[3])));
        } else {
            if (args.len > 0) {
                const a0 = args[0];
                if (a0 == .obj) {
                    const wv = try js.getProperty(e, a0, "width");
                    const hv = try js.getProperty(e, a0, "height");
                    if (wv == .num) w = @intFromFloat(@max(0, wv.num));
                    if (hv == .num) h = @intFromFloat(@max(0, hv.num));
                } else {
                    w = @intFromFloat(@max(0, try js.toNumber(e, a0)));
                    if (args.len > 1) h = @intFromFloat(@max(0, try js.toNumber(e, args[1])));
                }
            }
        }
        const total = @min(w * h * 4, 16_000_000);
        var items: std.ArrayList(js.Value) = .empty;
        defer items.deinit(e.alloc);
        var i: usize = 0;
        while (i < total) : (i += 1) try items.append(e.alloc, .{ .num = 0 });
        const data_arr = try e.makeArray(items.items);
        data_arr.kind_tag = "Uint8ClampedArray";
        try data_arr.props.put("BYTES_PER_ELEMENT", .{ .num = 1 });
        try data_arr.props.put("byteLength", .{ .num = @floatFromInt(total) });
        const o = try e.makeObject(e.obj_proto);
        try o.props.put("data", .{ .obj = data_arr });
        try o.props.put("width", .{ .num = @floatFromInt(w) });
        try o.props.put("height", .{ .num = @floatFromInt(h) });
        try o.props.put("colorSpace", .{ .str = "srgb" });
        return .{ .obj = o };
    }
    if (std.mem.startsWith(u8, name, "create") and std.mem.endsWith(u8, name, "Gradient")) {
        const o = try e.makeObject(e.obj_proto);
        try o.props.put("addColorStop", .{ .obj = try e.makeNative("addColorStop", 2, noopPageNative) });
        return .{ .obj = o };
    }
    if (std.mem.eql(u8, name, "createPattern")) return .null;
    if (std.mem.eql(u8, name, "isPointInPath") or std.mem.eql(u8, name, "isPointInStroke")) return .{ .bool = false };
    if (std.mem.eql(u8, name, "getLineDash")) return .{ .obj = try e.makeArray(&.{}) };
    if (std.mem.eql(u8, name, "getTransform")) {
        const o = try e.makeObject(e.obj_proto);
        const fields = [_][]const u8{ "a", "b", "c", "d", "e", "f" };
        const vals = [_]f64{ 1, 0, 0, 1, 0, 0 };
        for (fields, vals) |f, v| try o.props.put(f, .{ .num = v });
        return .{ .obj = o };
    }
    return .undefined;
}
fn webglMethod(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    _ = this;
    const name = func.func.?.name;
    if (std.mem.eql(u8, name, "getParameter")) {
        const p = try js.toNumber(e, argOr(args, 0));
        const pi: i64 = @intFromFloat(p);
        return switch (pi) {
            7936 => .{ .str = "Sleepycat" },
            7937 => .{ .str = "Sleepycat Software" },
            7938 => .{ .str = "WebGL 1.0" },
            35724 => .{ .str = "WebGL GLSL ES 1.0" },
            3379 => .{ .num = 8192 },
            3428 => .{ .obj = try e.makeArray(&.{ .{ .num = 1280 }, .{ .num = 800 } }) },
            34047 => .{ .num = 16384 },
            34930 => .{ .num = 8 },
            35661 => .{ .num = 8 },
            36348 => .{ .num = 16 },
            36349 => .{ .num = 1024 },
            34076 => .{ .num = 1024 },
            3386 => .{ .obj = try e.makeArray(&.{ .{ .num = 1280 }, .{ .num = 800 } }) },
            else => .{ .num = 0 },
        };
    }
    if (std.mem.eql(u8, name, "getExtension")) return .null;
    if (std.mem.eql(u8, name, "getSupportedExtensions")) {
        return .{ .obj = try e.makeArray(&.{
            .{ .str = "ANGLE_instanced_arrays" }, .{ .str = "EXT_texture_filter_anisotropic" },
            .{ .str = "OES_element_index_uint" }, .{ .str = "OES_standard_derivatives" },
            .{ .str = "WEBGL_depth_texture" }, .{ .str = "WEBGL_draw_buffers" },
        }) };
    }
    if (std.mem.eql(u8, name, "getShaderPrecisionFormat")) {
        const o = try e.makeObject(e.obj_proto);
        try o.props.put("precision", .{ .num = 23 });
        try o.props.put("rangeMin", .{ .num = 127 });
        try o.props.put("rangeMax", .{ .num = 127 });
        return .{ .obj = o };
    }
    if (std.mem.eql(u8, name, "getContextAttributes")) {
        const o = try e.makeObject(e.obj_proto);
        try o.props.put("alpha", .{ .bool = true });
        try o.props.put("antialias", .{ .bool = false });
        try o.props.put("depth", .{ .bool = true });
        try o.props.put("stencil", .{ .bool = false });
        try o.props.put("premultipliedAlpha", .{ .bool = true });
        try o.props.put("preserveDrawingBuffer", .{ .bool = false });
        try o.props.put("powerPreference", .{ .str = "default" });
        try o.props.put("failIfMajorPerformanceCaveat", .{ .bool = false });
        try o.props.put("desynchronized", .{ .bool = false });
        return .{ .obj = o };
    }
    if (std.mem.eql(u8, name, "getError")) return .{ .num = 0 };
    if (std.mem.eql(u8, name, "getAttribLocation")) return .{ .num = 0 };
    if (std.mem.eql(u8, name, "getUniformLocation")) return .{ .obj = try e.makeObject(e.obj_proto) };
    if (std.mem.eql(u8, name, "getProgramInfoLog") or std.mem.eql(u8, name, "getShaderInfoLog")) return .{ .str = "" };
    if (std.mem.startsWith(u8, name, "get")) return .null;
    if (std.mem.startsWith(u8, name, "create") or std.mem.startsWith(u8, name, "gen")) {
        return .{ .obj = try e.makeObject(e.obj_proto) };
    }
    return .undefined;
}
const chunk_marker_page_d = 0;

fn headersFromValue(page: *Page, e: *js.Engine, v: js.Value) ![]const Header {
    var out: std.ArrayList(Header) = .empty;
    defer out.deinit(page.alloc);
    if (v == .undefined or v == .null) return out.toOwnedSlice(page.alloc);
    if (v == .obj and std.mem.eql(u8, v.obj.kind_tag, "Headers")) {
        if (v.obj.list) |l| {
            var i: usize = 0;
            while (i + 1 < l.items.len) : (i += 2) {
                try out.append(page.alloc, .{
                    .name = try js.toStringE(e, l.items[i]),
                    .value = try js.toStringE(e, l.items[i + 1]),
                });
            }
        }
        return out.toOwnedSlice(page.alloc);
    }
    if (v == .obj and v.obj.items != null) {
        for (v.obj.items.?.items) |pair| {
            const kv = try js.iterateValues(e, pair);
            if (kv.len >= 2) {
                try out.append(page.alloc, .{
                    .name = try js.toStringE(e, kv[0]),
                    .value = try js.toStringE(e, kv[1]),
                });
            }
        }
        return out.toOwnedSlice(page.alloc);
    }
    if (v == .obj) {
        const keys = try js.ownKeys(e, v);
        for (keys) |k| {
            const hv = try js.getProperty(e, v, k);
            if (hv == .undefined) continue;
            try out.append(page.alloc, .{ .name = k, .value = try js.toStringE(e, hv) });
        }
    }
    return out.toOwnedSlice(page.alloc);
}
fn bodyBytesFromValue(page: *Page, e: *js.Engine, v: js.Value) !?[]const u8 {
    if (v == .undefined or v == .null) return null;
    if (v == .str) return v.str;
    if (v == .obj) {
        const o = v.obj;
        if (std.mem.eql(u8, o.kind_tag, "FormData")) {
            if (o.list) |l| {
                var out: std.Io.Writer.Allocating = .init(page.alloc);
                var i: usize = 0;
                var first = true;
                while (i + 1 < l.items.len) : (i += 2) {
                    if (!first) try out.writer.writeByte('&');
                    first = false;
                    const k = try js.toStringE(e, l.items[i]);
                    var vs: []const u8 = "";
                    const vv = l.items[i + 1];
                    if (vv == .obj and std.mem.eql(u8, vv.obj.kind_tag, "Blob")) {
                        if (vv.obj.props.get("__body")) |b| vs = try js.toStringE(e, b);
                    } else vs = try js.toStringE(e, vv);
                    try out.writer.writeAll(try percentEncodePage(page.alloc, k, false));
                    try out.writer.writeByte('=');
                    try out.writer.writeAll(try percentEncodePage(page.alloc, vs, false));
                }
                const owned: []const u8 = try out.toOwnedSlice();
                return owned;
            }
            return "";
        }
        if (std.mem.eql(u8, o.kind_tag, "URLSearchParams")) {
            const m = try js.getProperty(e, v, "toString");
            if (m == .obj and m.obj.func != null) {
                const r = try js.callValue(e, m, v, &.{});
                return try js.toStringE(e, r);
            }
        }
        if (std.mem.eql(u8, o.kind_tag, "Blob")) {
            if (o.props.get("__body")) |b| return try js.toStringE(e, b);
        }
        if (o.items != null) {
            var bytes: std.ArrayList(u8) = .empty;
            defer bytes.deinit(page.alloc);
            for (o.items.?.items) |it| {
                const n = try js.toNumber(e, it);
                try bytes.append(page.alloc, @intCast(@as(u32, @intFromFloat(@floor(n))) & 0xFF));
            }
            const owned: []const u8 = try bytes.toOwnedSlice(page.alloc);
            return owned;
        }
        if (o.props.get("buffer")) |buf| {
            if (buf == .obj and buf.obj.items != null) {
                var bytes: std.ArrayList(u8) = .empty;
                defer bytes.deinit(page.alloc);
                for (buf.obj.items.?.items) |it| {
                    const n = try js.toNumber(e, it);
                    try bytes.append(page.alloc, @intCast(@as(u32, @intFromFloat(@floor(n))) & 0xFF));
                }
                const owned: []const u8 = try bytes.toOwnedSlice(page.alloc);
            return owned;
            }
        }
    }
    return try js.toStringE(e, v);
}
fn percentEncodePage(alloc: std.mem.Allocator, s: []const u8, keep_reserved: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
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
fn fetchHookFn(ctx: *anyopaque, e: *js.Engine, args: []const js.Value) js.Error!js.Value {
    const page: *Page = @ptrCast(@alignCast(ctx));
    page.activate();
    const a0 = argOr(args, 0);
    var url_str: []const u8 = "";
    var method: []const u8 = "GET";
    var headers: []const Header = &.{};
    var body: ?[]const u8 = null;
    var is_form_data = false;
    if (a0 == .obj and (std.mem.eql(u8, a0.obj.kind_tag, "Request") or a0.obj.props.contains("url"))) {
        const uv = try js.getProperty(e, a0, "url");
        url_str = try js.toStringE(e, uv);
        const mv = try js.getProperty(e, a0, "method");
        if (mv == .str and mv.str.len > 0) method = mv.str;
        const hv = try js.getProperty(e, a0, "headers");
        headers = try headersFromValue(page, e, hv);
        const bv = try js.getProperty(e, a0, "body");
        body = try bodyBytesFromValue(page, e, bv);
    } else {
        url_str = try js.toStringE(e, a0);
        if (args.len > 1 and args[1] == .obj) {
            const init = args[1];
            const mv = try js.getProperty(e, init, "method");
            if (mv == .str and mv.str.len > 0) method = mv.str;
            const hv = try js.getProperty(e, init, "headers");
            headers = try headersFromValue(page, e, hv);
            const bv = try js.getProperty(e, init, "body");
            if (bv == .obj and std.mem.eql(u8, bv.obj.kind_tag, "FormData")) is_form_data = true;
            body = try bodyBytesFromValue(page, e, bv);
        }
    }
    const resolved = try resolveUrl(page.alloc, page.url, url_str);
    var hdrs: std.ArrayList(Header) = .empty;
    defer hdrs.deinit(page.alloc);
    for (headers) |h| try hdrs.append(page.alloc, h);
    if (is_form_data) {
        var has_ct = false;
        for (hdrs.items) |h| if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
            has_ct = true;
        };
        if (!has_ct) try hdrs.append(page.alloc, .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" });
    }
    const resp = page.fetchRaw(resolved, method, hdrs.items, body) catch {
        const err_obj = makePageError(e, "TypeError", "Failed to fetch");
        return page.promiseRejected(err_obj);
    };
    const resp_val = try page.makeResponseObject(resp, resolved);
    return page.promiseResolved(resp_val);
}
fn fetchGlobalNative(e: *js.Engine, _: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const hook = e.fetch_hook orelse return e.typeError("fetch not available");
    return hook(e.fetch_ctx.?, e, args);
}
fn windowAddEventNative(e: *js.Engine, _: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .undefined;
    page.activate();
    const type_name = try js.toStringE(e, argOr(args, 0));
    const cb = argOr(args, 1);
    if (cb == .obj and cb.obj.func != null) {
        var capture = false;
        if (args.len > 2) {
            const opt = args[2];
            if (opt == .bool) capture = opt.bool else if (opt == .obj) {
                const cv = try js.getProperty(e, opt, "capture");
                capture = cv == .bool and cv.bool;
            }
        }
        for (page.window_listeners.items) |l| {
            if (std.mem.eql(u8, l.type, type_name) and l.cb == .obj and cb == .obj and l.cb.obj == cb.obj) return .undefined;
        }
        try page.window_listeners.append(page.alloc, .{ .type = type_name, .cb = cb, .capture = capture });
    }
    return .undefined;
}
fn windowRemoveEventNative(e: *js.Engine, _: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .undefined;
    const type_name = try js.toStringE(e, argOr(args, 0));
    const cb = argOr(args, 1);
    for (page.window_listeners.items, 0..) |l, i| {
        if (std.mem.eql(u8, l.type, type_name) and l.cb == .obj and cb == .obj and l.cb.obj == cb.obj) {
            _ = page.window_listeners.orderedRemove(i);
            break;
        }
    }
    return .undefined;
}
fn windowDispatchNative(e: *js.Engine, _: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .{ .bool = true };
    page.activate();
    const ev = argOr(args, 0);
    if (ev != .obj) return .{ .bool = true };
    const type_val = try js.getProperty(e, ev, "type");
    const type_name = try js.toStringE(e, type_val);
    try js.setProperty(e, ev, "target", .{ .obj = e.global });
    try js.setProperty(e, ev, "currentTarget", .{ .obj = e.global });
    for (page.window_listeners.items) |l| {
        if (!std.mem.eql(u8, l.type, type_name)) continue;
        _ = js.callValue(e, l.cb, .{ .obj = e.global }, &.{ev}) catch |err| page.reportScriptError(err);
    }
    const prevented = try js.getProperty(e, ev, "defaultPrevented");
    return .{ .bool = !(prevented == .bool and prevented.bool) };
}
fn matchMediaNative(e: *js.Engine, _: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const o = try e.makeObject(e.obj_proto);
    try o.props.put("matches", .{ .bool = false });
    try o.props.put("media", .{ .str = try js.toStringE(e, argOr(args, 0)) });
    try o.props.put("onchange", .null);
    try o.props.put("addEventListener", .{ .obj = try e.makeNative("addEventListener", 2, noopPageNative) });
    try o.props.put("removeEventListener", .{ .obj = try e.makeNative("removeEventListener", 2, noopPageNative) });
    try o.props.put("addListener", .{ .obj = try e.makeNative("addListener", 1, noopPageNative) });
    try o.props.put("removeListener", .{ .obj = try e.makeNative("removeListener", 1, noopPageNative) });
    try o.props.put("dispatchEvent", .{ .obj = try e.makeNative("dispatchEvent", 1, noopPageNative) });
    return .{ .obj = o };
}
fn getComputedStyleNative(e: *js.Engine, _: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .{ .obj = try e.makeObject(e.obj_proto) };
    const node = nodeOfValue(argOr(args, 0)) orelse return .{ .obj = try e.makeObject(e.obj_proto) };
    return page.computedStyleValue(e, node) catch page.getStyleObject(node);
}
fn scrollNative(e: *js.Engine, _: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    var x: f64 = 0;
    var y: f64 = 0;
    if (args.len > 0 and args[0] == .obj) {
        const xv = try js.getProperty(e, args[0], "left");
        const yv = try js.getProperty(e, args[0], "top");
        if (xv == .num) x = xv.num;
        if (yv == .num) y = yv.num;
        if (x == 0 and y == 0) {
            const xv2 = try js.getProperty(e, args[0], "x");
            const yv2 = try js.getProperty(e, args[0], "y");
            if (xv2 == .num) x = xv2.num;
            if (yv2 == .num) y = yv2.num;
        }
    } else {
        if (args.len > 0) x = try js.toNumber(e, args[0]);
        if (args.len > 1) y = try js.toNumber(e, args[1]);
    }
    try e.global.props.put("scrollX", .{ .num = x });
    try e.global.props.put("scrollY", .{ .num = y });
    try e.global.props.put("pageXOffset", .{ .num = x });
    try e.global.props.put("pageYOffset", .{ .num = y });
    return .undefined;
}
fn openNative(_: *js.Engine, _: *js.Object, _: js.Value, _: []const js.Value) !js.Value {
    return .null;
}
fn getSelectionNative(e: *js.Engine, _: *js.Object, _: js.Value, _: []const js.Value) !js.Value {
    const o = try e.makeObject(e.obj_proto);
    try o.props.put("rangeCount", .{ .num = 0 });
    try o.props.put("anchorNode", .null);
    try o.props.put("focusNode", .null);
    try o.props.put("anchorOffset", .{ .num = 0 });
    try o.props.put("focusOffset", .{ .num = 0 });
    try o.props.put("isCollapsed", .{ .bool = true });
    try o.props.put("type", .{ .str = "None" });
    try o.props.put("toString", .{ .obj = try e.makeNative("toString", 0, selectionToStringNative) });
    try o.props.put("collapse", .{ .obj = try e.makeNative("collapse", 2, noopPageNative) });
    try o.props.put("removeAllRanges", .{ .obj = try e.makeNative("removeAllRanges", 0, noopPageNative) });
    try o.props.put("addRange", .{ .obj = try e.makeNative("addRange", 1, noopPageNative) });
    try o.props.put("getRangeAt", .{ .obj = try e.makeNative("getRangeAt", 1, selectionRangeNative) });
    try o.props.put("setBaseAndExtent", .{ .obj = try e.makeNative("setBaseAndExtent", 4, noopPageNative) });
    try o.props.put("empty", .{ .obj = try e.makeNative("empty", 0, noopPageNative) });
    return .{ .obj = o };
}
fn selectionToStringNative(_: *js.Engine, _: *js.Object, _: js.Value, _: []const js.Value) !js.Value {
    return .{ .str = "" };
}
fn selectionRangeNative(e: *js.Engine, _: *js.Object, _: js.Value, _: []const js.Value) !js.Value {
    const o = try e.makeObject(e.obj_proto);
    try o.props.put("collapsed", .{ .bool = true });
    try o.props.put("startOffset", .{ .num = 0 });
    try o.props.put("endOffset", .{ .num = 0 });
    return .{ .obj = o };
}
fn ricNative(e: *js.Engine, _: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .{ .num = 0 };
    const cb = argOr(args, 0);
    if (e.timer_hook) |h| {
        const id = h(page, e, cb, 0, false);
        return .{ .num = @floatFromInt(id) };
    }
    return .{ .num = 0 };
}
fn navigatorMethod(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const name = func.func.?.name;
    const page = active_page;
    if (std.mem.eql(u8, name, "getHighEntropyValues")) {
        const o = try e.makeObject(e.obj_proto);
        const fields = [_][]const u8{ "architecture", "bitness", "brands", "fullVersionList", "mobile", "model", "platform", "platformVersion" };
        var requested: std.ArrayList([]const u8) = .empty;
        defer requested.deinit(e.alloc);
        if (args.len > 0) {
            const vals = js.materializeArrayLike_pub(e, argOr(args, 0)) catch &.{};
            for (vals) |v| try requested.append(e.alloc, try js.toStringE(e, v));
        }
        for (fields) |f| {
            var want = requested.items.len == 0;
            if (!want) {
                for (requested.items) |r| if (std.mem.eql(u8, r, f)) {
                    want = true;
                };
            }
            if (!want) continue;
            if (this == .obj) {
                if (this.obj.props.get(f)) |v| {
                    try o.props.put(f, v);
                    continue;
                }
            }
            try o.props.put(f, .undefined);
        }
        if (page) |p| return p.promiseResolved(.{ .obj = o });
        return .{ .obj = o };
    }
    if (std.mem.eql(u8, name, "toJSON")) return this;
    if (std.mem.eql(u8, name, "getCurrentPosition") or std.mem.eql(u8, name, "watchPosition")) {
        const err_cb = argOr(args, 1);
        if (err_cb == .obj and err_cb.obj.func != null) {
            const err_obj = try e.makeObject(e.obj_proto);
            try err_obj.props.put("code", .{ .num = 1 });
            try err_obj.props.put("message", .{ .str = "Permission denied" });
            try err_obj.props.put("PERMISSION_DENIED", .{ .num = 1 });
            try err_obj.props.put("POSITION_UNAVAILABLE", .{ .num = 2 });
            try err_obj.props.put("TIMEOUT", .{ .num = 3 });
            _ = js.callValue(e, err_cb, .undefined, &.{.{ .obj = err_obj }}) catch {};
        }
        if (std.mem.eql(u8, name, "watchPosition")) return .{ .num = 1 };
        return .undefined;
    }
    if (std.mem.eql(u8, name, "clearWatch")) return .undefined;
    if (std.mem.eql(u8, name, "query")) {
        const o = try e.makeObject(e.obj_proto);
        var pname: []const u8 = "";
        if (args.len > 0 and args[0] == .obj) {
            const nv = try js.getProperty(e, args[0], "name");
            if (nv == .str) pname = nv.str;
        }
        try o.props.put("name", .{ .str = pname });
        try o.props.put("state", .{ .str = "prompt" });
        try o.props.put("onchange", .null);
        if (page) |p| return p.promiseResolved(.{ .obj = o });
        return .{ .obj = o };
    }
    if (std.mem.eql(u8, name, "readText")) {
        if (page) |p| return p.promiseResolved(.{ .str = "" });
        return .undefined;
    }
    if (std.mem.eql(u8, name, "enumerateDevices")) {
        if (page) |p| return p.promiseResolved(.{ .obj = try e.makeArray(&.{}) });
        return .undefined;
    }
    if (std.mem.eql(u8, name, "getUserMedia") or std.mem.eql(u8, name, "getDisplayMedia")) {
        const err_obj = makePageError(e, "NotAllowedError", "Permission denied");
        if (page) |p| return p.promiseRejected(err_obj);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "supports")) return .{ .bool = false };
    if (std.mem.eql(u8, name, "request")) {
        const cb = argOr(args, 1);
        var result: js.Value = .undefined;
        if (cb == .obj and cb.obj.func != null) {
            const lock = try e.makeObject(e.obj_proto);
            try lock.props.put("name", argOr(args, 0));
            try lock.props.put("mode", .{ .str = "exclusive" });
            result = try js.callValue(e, cb, .undefined, &.{.{ .obj = lock }});
        }
        if (page) |p| return p.promiseResolved(result);
        return result;
    }
    if (std.mem.eql(u8, name, "estimate")) {
        const o = try e.makeObject(e.obj_proto);
        try o.props.put("usage", .{ .num = 0 });
        try o.props.put("quota", .{ .num = 100000000 });
        if (page) |p| return p.promiseResolved(.{ .obj = o });
        return .{ .obj = o };
    }
    if (std.mem.eql(u8, name, "persist")) {
        if (page) |p| return p.promiseResolved(.{ .bool = true });
        return .{ .bool = true };
    }
    if (std.mem.eql(u8, name, "persisted")) {
        if (page) |p| return p.promiseResolved(.{ .bool = false });
        return .{ .bool = false };
    }
    if (std.mem.eql(u8, name, "getBattery")) {
        const o = try e.makeObject(e.obj_proto);
        try o.props.put("charging", .{ .bool = true });
        try o.props.put("chargingTime", .{ .num = 0 });
        try o.props.put("dischargingTime", .{ .num = std.math.inf(f64) });
        try o.props.put("level", .{ .num = 1 });
        try o.props.put("addEventListener", .{ .obj = try e.makeNative("addEventListener", 2, noopPageNative) });
        try o.props.put("removeEventListener", .{ .obj = try e.makeNative("removeEventListener", 2, noopPageNative) });
        if (page) |p| return p.promiseResolved(.{ .obj = o });
        return .{ .obj = o };
    }
    if (std.mem.eql(u8, name, "sendBeacon")) return .{ .bool = false };
    if (std.mem.eql(u8, name, "vibrate")) return .{ .bool = false };
    if (std.mem.eql(u8, name, "javaEnabled")) return .{ .bool = false };
    if (std.mem.eql(u8, name, "writeText") or std.mem.eql(u8, name, "write")) {
        if (page) |p| return p.promiseResolved(.undefined);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "read")) {
        if (page) |p| return p.promiseResolved(.{ .obj = try e.makeArray(&.{}) });
        return .undefined;
    }
    return .undefined;
}
fn historyMethod(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const name = func.func.?.name;
    const page = active_page orelse return .undefined;
    page.activate();
    if (std.mem.eql(u8, name, "pushState") or std.mem.eql(u8, name, "replaceState")) {
        const state = argOr(args, 0);
        const url_val = argOr(args, 2);
        if (this == .obj) try this.obj.props.put("state", state);
        if (url_val == .str and url_val.str.len > 0) {
            page.url = try resolveUrl(page.alloc, page.url, url_val.str);
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "back") or std.mem.eql(u8, name, "forward")) return .undefined;
    if (std.mem.eql(u8, name, "go")) {
        const n = if (args.len > 0) try js.toNumber(e, args[0]) else 0;
        if (n == 0) page.pending_nav = page.url;
        return .undefined;
    }
    if (std.mem.eql(u8, name, "toString")) return .{ .str = page.url };
    return .undefined;
}
fn imageCtorNative(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .{ .obj = try e.makeObject(e.obj_proto) };
    page.activate();
    var o: *js.Object = undefined;
    if (this == .obj and this.obj.kind_tag.len == 0) {
        o = this.obj;
    } else {
        o = try e.makeObject(ctorPrototypePub(func) orelse e.obj_proto);
    }
    const w = try page.alloc.create(ImageWrap);
    w.* = .{ .page = page, .obj = o };
    o.host = .{ .ptr = w, .vt = &image_vtable };
    o.kind_tag = "HTMLImageElement";
    try o.props.put("__src", .{ .str = "" });
    try o.props.put("__complete", .{ .bool = false });
    try o.props.put("__w", .{ .num = 0 });
    try o.props.put("__h", .{ .num = 0 });
    if (args.len > 0) {
        const src = try js.toStringE(e, args[0]);
        try js.setProperty(e, .{ .obj = o }, "src", .{ .str = src });
    }
    if (args.len > 1) {
        const wv = try js.toNumber(e, args[1]);
        try o.props.put("__w", .{ .num = wv });
    }
    if (args.len > 2) {
        const hv = try js.toNumber(e, args[2]);
        try o.props.put("__h", .{ .num = hv });
    }
    return .{ .obj = o };
}
fn ctorPrototypePub(func: *js.Object) ?*js.Object {
    const pv = func.props.get("prototype") orelse return null;
    if (pv == .obj) return pv.obj;
    return null;
}
fn xhrCtorNative(e: *js.Engine, func: *js.Object, this: js.Value, _: []const js.Value) !js.Value {
    var o: *js.Object = undefined;
    if (this == .obj and this.obj.kind_tag.len == 0) {
        o = this.obj;
    } else {
        o = try e.makeObject(ctorPrototypePub(func) orelse e.obj_proto);
    }
    o.kind_tag = "XMLHttpRequest";
    const state = try e.makeObject(e.obj_proto);
    state.kind_tag = "XHRState";
    const hlist = try e.alloc.create(std.ArrayList(js.Value));
    hlist.* = .empty;
    state.list = hlist;
    try state.props.put("__method", .{ .str = "GET" });
    try state.props.put("__url", .{ .str = "" });
    try state.props.put("__async", .{ .bool = true });
    try state.props.put("__sent", .{ .bool = false });
    const listeners_arr = try e.makeArray(&.{});
    try state.props.put("__listeners", .{ .obj = listeners_arr });
    try o.props.put("__state", .{ .obj = state });
    try o.props.put("readyState", .{ .num = 0 });
    try o.props.put("status", .{ .num = 0 });
    try o.props.put("statusText", .{ .str = "" });
    try o.props.put("responseText", .{ .str = "" });
    try o.props.put("response", .{ .str = "" });
    try o.props.put("responseType", .{ .str = "" });
    try o.props.put("responseURL", .{ .str = "" });
    try o.props.put("timeout", .{ .num = 0 });
    try o.props.put("withCredentials", .{ .bool = false });
    try o.props.put("upload", .{ .obj = try e.makeObject(e.obj_proto) });
    const methods = [_][]const u8{ "open", "send", "abort", "setRequestHeader", "getResponseHeader", "getAllResponseHeaders", "overrideMimeType", "addEventListener", "removeEventListener", "dispatchEvent" };
    for (methods) |m| try o.props.put(m, .{ .obj = try e.makeNative(m, 2, xhrMethod) });
    const l = try e.alloc.create(std.ArrayList(js.Value));
    l.* = .empty;
    o.list = l;
    return .{ .obj = o };
}
fn fireWs(page: *Page, e: *js.Engine, obj: *js.Object, type_name: []const u8, ev_in: ?js.Value) void {
    const ev = ev_in orelse (page.makeEvent(type_name, false) catch .undefined);
    if (ev == .obj and ev.obj.props.get("target") == null) ev.obj.props.put("target", .{ .obj = obj }) catch {};
    const handler_name = std.fmt.allocPrint(page.alloc, "on{s}", .{type_name}) catch return;
    if (js.getProperty(e, .{ .obj = obj }, handler_name)) |hv| {
        if (hv == .obj and hv.obj.func != null) {
            _ = js.callValue(e, hv, .{ .obj = obj }, &.{ev}) catch |err| page.reportScriptError(err);
        }
    } else |_| {}
    if (obj.props.get("__state")) |sv| {
        if (sv == .obj) {
            if (sv.obj.props.get("__listeners")) |lv| {
                if (lv == .obj and lv.obj.items != null) {
                    const items = lv.obj.items.?.items;
                    var i: usize = 0;
                    while (i + 1 < items.len) : (i += 2) {
                        const lt = items[i];
                        const cb = items[i + 1];
                        if (lt == .str and std.mem.eql(u8, lt.str, type_name) and cb == .obj and cb.obj.func != null) {
                            _ = js.callValue(e, cb, .{ .obj = obj }, &.{ev}) catch |err| page.reportScriptError(err);
                        }
                    }
                }
            }
        }
    }
}
fn fireXhr(page: *Page, e: *js.Engine, xhr: *js.Object, type_name: []const u8) void {
    const handler_name = std.fmt.allocPrint(page.alloc, "on{s}", .{type_name}) catch return;
    const hv = js.getProperty(e, .{ .obj = xhr }, handler_name) catch return;
    const ev = page.makeEvent(type_name, false) catch .undefined;
    if (ev == .obj) ev.obj.props.put("target", .{ .obj = xhr }) catch {};
    if (hv == .obj and hv.obj.func != null) {
        _ = js.callValue(e, hv, .{ .obj = xhr }, &.{ev}) catch |err| page.reportScriptError(err);
    }
    if (xhr.props.get("__state")) |sv| {
        if (sv == .obj) {
            if (sv.obj.props.get("__listeners")) |lv| {
            if (lv == .obj and lv.obj.items != null) {
                const items = lv.obj.items.?.items;
                var i: usize = 0;
                while (i + 1 < items.len) : (i += 2) {
                    const lt = items[i];
                    const cb = items[i + 1];
                    if (lt == .str and std.mem.eql(u8, lt.str, type_name) and cb == .obj and cb.obj.func != null) {
                        _ = js.callValue(e, cb, .{ .obj = xhr }, &.{ev}) catch |err| page.reportScriptError(err);
                    }
                }
            }
            }
        }
    }
}
fn xhrMethod(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const name = func.func.?.name;
    const page = active_page orelse return .undefined;
    page.activate();
    if (this != .obj) return e.typeError("XMLHttpRequest method called on non-object");
    const xhr = this.obj;
    const state_val = xhr.props.get("__state") orelse return .undefined;
    if (state_val != .obj) return .undefined;
    const state = state_val.obj;
    if (std.mem.eql(u8, name, "open")) {
        const method = try js.toStringE(e, argOr(args, 0));
        const url = try js.toStringE(e, argOr(args, 1));
        var async_flag = true;
        if (args.len > 2) async_flag = js.truthy(args[2]);
        try state.props.put("__method", .{ .str = method });
        try state.props.put("__url", .{ .str = url });
        try state.props.put("__async", .{ .bool = async_flag });
        try xhr.props.put("readyState", .{ .num = 1 });
        fireXhr(page, e, xhr, "readystatechange");
        return .undefined;
    }
    if (std.mem.eql(u8, name, "setRequestHeader")) {
        const list = state.list orelse return .undefined;
        try list.append(page.alloc, .{ .str = try js.toStringE(e, argOr(args, 0)) });
        try list.append(page.alloc, .{ .str = try js.toStringE(e, argOr(args, 1)) });
        return .undefined;
    }
    if (std.mem.eql(u8, name, "addEventListener")) {
        const lv = state.props.get("__listeners") orelse return .undefined;
        if (lv != .obj or lv.obj.items == null) return .undefined;
        const list = lv.obj.items.?;
        const type_name = try js.toStringE(e, argOr(args, 0));
        try list.append(page.alloc, .{ .str = type_name });
        try list.append(page.alloc, argOr(args, 1));
        return .undefined;
    }
    if (std.mem.eql(u8, name, "removeEventListener")) return .undefined;
    if (std.mem.eql(u8, name, "overrideMimeType")) return .undefined;
    if (std.mem.eql(u8, name, "abort")) {
        try xhr.props.put("readyState", .{ .num = 0 });
        try xhr.props.put("status", .{ .num = 0 });
        fireXhr(page, e, xhr, "abort");
        fireXhr(page, e, xhr, "loadend");
        return .undefined;
    }
    if (std.mem.eql(u8, name, "getResponseHeader")) {
        const want = try js.toStringE(e, argOr(args, 0));
        if (xhr.list) |l| {
            var i: usize = 0;
            while (i + 1 < l.items.len) : (i += 2) {
                const hn = try js.toStringE(e, l.items[i]);
                if (std.ascii.eqlIgnoreCase(hn, want)) return .{ .str = try js.toStringE(e, l.items[i + 1]) };
            }
        }
        return .null;
    }
    if (std.mem.eql(u8, name, "getAllResponseHeaders")) {
        var out: std.Io.Writer.Allocating = .init(page.alloc);
        if (xhr.list) |l| {
            var i: usize = 0;
            while (i + 1 < l.items.len) : (i += 2) {
                try out.writer.writeAll(try js.toStringE(e, l.items[i]));
                try out.writer.writeAll(": ");
                try out.writer.writeAll(try js.toStringE(e, l.items[i + 1]));
                try out.writer.writeAll("\r\n");
            }
        }
        return .{ .str = try out.toOwnedSlice() };
    }
    if (std.mem.eql(u8, name, "dispatchEvent")) {
        const ev = argOr(args, 0);
        const tv = try js.getProperty(e, ev, "type");
        const tn = try js.toStringE(e, tv);
        fireXhr(page, e, xhr, tn);
        return .{ .bool = true };
    }
    if (std.mem.eql(u8, name, "send")) {
        const url_raw = if (state.props.get("__url")) |v| try js.toStringE(e, v) else "";
        const method = if (state.props.get("__method")) |v| try js.toStringE(e, v) else "GET";
        var hdrs: std.ArrayList(Header) = .empty;
        defer hdrs.deinit(page.alloc);
        if (state.list) |l| {
            var i: usize = 0;
            var stray: usize = 0;
            while (i + 1 < l.items.len) : (i += 2) {
                if (l.items[i] == .str and l.items[i].str.len > 0 and (stray == 0 or true)) {
                    const hn = try js.toStringE(e, l.items[i]);
                    const hv = try js.toStringE(e, l.items[i + 1]);
                    try hdrs.append(page.alloc, .{ .name = hn, .value = hv });
                    stray += 1;
                }
            }
        }
        const body = try bodyBytesFromValue(page, e, argOr(args, 0));
        const resolved = try resolveUrl(page.alloc, page.url, url_raw);
        const resp = page.fetchRaw(resolved, method, hdrs.items, body) catch {
            try xhr.props.put("status", .{ .num = 0 });
            try xhr.props.put("readyState", .{ .num = 4 });
            fireXhr(page, e, xhr, "readystatechange");
            fireXhr(page, e, xhr, "error");
            fireXhr(page, e, xhr, "loadend");
            return .undefined;
        };
        try xhr.props.put("status", .{ .num = @floatFromInt(resp.status) });
        try xhr.props.put("statusText", .{ .str = statusTextOf(resp.status) });
        try xhr.props.put("responseText", .{ .str = resp.body });
        try xhr.props.put("responseURL", .{ .str = resp.url });
        const rt = xhr.props.get("responseType") orelse js.Value{ .str = "" };
        if (rt == .str and std.mem.eql(u8, rt.str, "json")) {
            const json_ctor = try js.getProperty(e, .{ .obj = e.global }, "JSON");
            const parse_fn = try js.getProperty(e, json_ctor, "parse");
            const parsed = js.callValue(e, parse_fn, json_ctor, &.{.{ .str = resp.body }}) catch .null;
            try xhr.props.put("response", parsed);
        } else if (rt == .str and std.mem.eql(u8, rt.str, "arraybuffer")) {
            var items: std.ArrayList(js.Value) = .empty;
            defer items.deinit(page.alloc);
            for (resp.body) |b| try items.append(page.alloc, .{ .num = @floatFromInt(b) });
            const arr = try e.makeArray(items.items);
            arr.kind_tag = "ArrayBuffer";
            try xhr.props.put("response", .{ .obj = arr });
        } else if (rt == .str and std.mem.eql(u8, rt.str, "blob")) {
            try xhr.props.put("response", try page.makeBlob(resp.body, ""));
        } else {
            try xhr.props.put("response", .{ .str = resp.body });
        }
        const rl = try ensureListLocal(page, xhr);
        rl.clearRetainingCapacity();
        for (resp.headers) |h| {
            try rl.append(page.alloc, .{ .str = h.name });
            try rl.append(page.alloc, .{ .str = h.value });
        }
        try xhr.props.put("readyState", .{ .num = 4 });
        fireXhr(page, e, xhr, "readystatechange");
        fireXhr(page, e, xhr, "load");
        fireXhr(page, e, xhr, "loadend");
        return .undefined;
    }
    return .undefined;
}
fn ensureListLocal(page: *Page, obj: *js.Object) !*std.ArrayList(js.Value) {
    if (obj.list) |l| return l;
    const l = try page.alloc.create(std.ArrayList(js.Value));
    l.* = .empty;
    obj.list = l;
    return l;
}
fn fileLogHookFn(_: *anyopaque, msg: []const u8) void {
    std.debug.print("{s}\n", .{msg});
}
const WorkerTimer = struct { id: u32, deadline_ns: i64, interval_ns: i64, cb: js.Value };
const WorkerListener = struct { type: []const u8, cb: js.Value };
const WorkerState = struct {
    page: *Page,
    engine: *js.Engine,
    obj: *js.Object,
    url: []const u8 = "",
    terminated: bool = false,
    pumping: bool = false,
    to_worker: std.ArrayList(js.Value) = .empty,
    to_main: std.ArrayList(js.Value) = .empty,
    main_listeners: std.ArrayList(WorkerListener) = .empty,
    worker_listeners: std.ArrayList(WorkerListener) = .empty,
    timers: std.ArrayList(WorkerTimer) = .empty,
    next_timer_id: u32 = 1,
};
var active_worker: ?*WorkerState = null;
fn workerStub(e: *js.Engine) !js.Value {
    const o = try e.makeObject(e.obj_proto);
    o.kind_tag = "Worker";
    try o.props.put("postMessage", .{ .obj = try e.makeNative("postMessage", 1, noopPageNative) });
    try o.props.put("terminate", .{ .obj = try e.makeNative("terminate", 0, noopPageNative) });
    try o.props.put("addEventListener", .{ .obj = try e.makeNative("addEventListener", 2, noopPageNative) });
    try o.props.put("removeEventListener", .{ .obj = try e.makeNative("removeEventListener", 2, noopPageNative) });
    try o.props.put("onmessage", .null);
    try o.props.put("onerror", .null);
    try o.props.put("onmessageerror", .null);
    return .{ .obj = o };
}
fn makeMessageEvent(e: *js.Engine, data: js.Value) !js.Value {
    const o = try e.makeObject(e.obj_proto);
    try o.props.put("type", .{ .str = "message" });
    try o.props.put("data", data);
    try o.props.put("origin", .{ .str = "" });
    try o.props.put("source", .null);
    try o.props.put("ports", .{ .obj = try e.makeArray(&.{}) });
    try o.props.put("lastEventId", .{ .str = "" });
    try o.props.put("isTrusted", .{ .bool = true });
    return .{ .obj = o };
}
fn workerStateForObj(page: *Page, obj: *js.Object) ?*WorkerState {
    for (page.workers.items) |s| {
        if (s.obj == obj) return s;
    }
    return null;
}
fn pumpWorkerTimers(state: *WorkerState) void {
    if (state.terminated) return;
    const we = state.engine;
    var guard: usize = 0;
    while (guard < 1000) : (guard += 1) {
        const now = js.nowNs();
        var due_idx: ?usize = null;
        for (state.timers.items, 0..) |t, i| {
            if (t.deadline_ns <= now and (due_idx == null or t.deadline_ns < state.timers.items[due_idx.?].deadline_ns)) due_idx = i;
        }
        const idx = due_idx orelse break;
        const timer = state.timers.orderedRemove(idx);
        if (timer.interval_ns > 0) {
            state.timers.append(state.page.alloc, .{ .id = timer.id, .deadline_ns = now + timer.interval_ns, .interval_ns = timer.interval_ns, .cb = timer.cb }) catch {};
        }
        _ = js.callValue(we, timer.cb, .{ .obj = we.global }, &.{}) catch {};
        we.flushMicrotasks();
    }
}
fn pumpWorkerToWorker(state: *WorkerState) void {
    if (state.pumping or state.terminated) return;
    state.pumping = true;
    defer state.pumping = false;
    const prev = active_worker;
    active_worker = state;
    defer active_worker = prev;
    const we = state.engine;
    while (state.to_worker.items.len > 0) {
        const msg = state.to_worker.orderedRemove(0);
        const ev = makeMessageEvent(we, msg) catch continue;
        if (we.global.props.get("onmessage")) |cb| {
            if (cb == .obj and cb.obj.func != null) _ = js.callValue(we, cb, .{ .obj = we.global }, &.{ev}) catch {};
        }
        var li: usize = 0;
        while (li < state.worker_listeners.items.len) : (li += 1) {
            const lis = state.worker_listeners.items[li];
            if (std.mem.eql(u8, lis.type, "message")) _ = js.callValue(we, lis.cb, .{ .obj = we.global }, &.{ev}) catch {};
        }
        we.flushMicrotasks();
    }
    pumpWorkerTimers(state);
}
fn pumpWorkerToMain(state: *WorkerState) void {
    if (state.pumping or state.terminated) return;
    state.pumping = true;
    defer state.pumping = false;
    const page = state.page;
    const e = page.engine orelse return;
    page.activate();
    while (state.to_main.items.len > 0) {
        const msg = state.to_main.orderedRemove(0);
        const ev = makeMessageEvent(e, msg) catch continue;
        if (state.obj.props.get("onmessage")) |cb| {
            if (cb == .obj and cb.obj.func != null) _ = js.callValue(e, cb, .{ .obj = state.obj }, &.{ev}) catch {};
        }
        var li: usize = 0;
        while (li < state.main_listeners.items.len) : (li += 1) {
            const lis = state.main_listeners.items[li];
            if (std.mem.eql(u8, lis.type, "message")) _ = js.callValue(e, lis.cb, .{ .obj = state.obj }, &.{ev}) catch {};
        }
        e.flushMicrotasks();
    }
}
fn workerObjNative(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    _ = e;
    const page = active_page orelse return .undefined;
    if (this != .obj) return .undefined;
    const state = workerStateForObj(page, this.obj) orelse return .undefined;
    const name = func.func.?.name;
    if (std.mem.eql(u8, name, "postMessage")) {
        if (state.terminated) return .undefined;
        state.to_worker.append(page.alloc, argOr(args, 0)) catch {};
        pumpWorkerToWorker(state);
        return .undefined;
    }
    if (std.mem.eql(u8, name, "terminate")) {
        state.terminated = true;
        state.to_worker.clearRetainingCapacity();
        state.to_main.clearRetainingCapacity();
        state.timers.clearRetainingCapacity();
        return .undefined;
    }
    if (std.mem.eql(u8, name, "addEventListener")) {
        const t = if (argOr(args, 0) == .str) argOr(args, 0).str else "";
        const cb = argOr(args, 1);
        if (cb == .obj and cb.obj.func != null) state.main_listeners.append(page.alloc, .{ .type = t, .cb = cb }) catch {};
        return .undefined;
    }
    if (std.mem.eql(u8, name, "removeEventListener")) {
        const t = if (argOr(args, 0) == .str) argOr(args, 0).str else "";
        const cb = argOr(args, 1);
        var i = state.main_listeners.items.len;
        while (i > 0) {
            i -= 1;
            const lis = state.main_listeners.items[i];
            if (std.mem.eql(u8, lis.type, t) and lis.cb == .obj and cb == .obj and lis.cb.obj == cb.obj) _ = state.main_listeners.orderedRemove(i);
        }
        return .undefined;
    }
    return .undefined;
}
fn workerPostNative(_: *js.Engine, _: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const state = active_worker orelse return .undefined;
    if (state.terminated) return .undefined;
    state.to_main.append(state.page.alloc, argOr(args, 0)) catch {};
    return .undefined;
}
fn workerListenerNative(_: *js.Engine, func: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const state = active_worker orelse return .undefined;
    const name = func.func.?.name;
    const t = if (argOr(args, 0) == .str) argOr(args, 0).str else "";
    const cb = argOr(args, 1);
    if (std.mem.eql(u8, name, "addEventListener")) {
        if (cb == .obj and cb.obj.func != null) state.worker_listeners.append(state.page.alloc, .{ .type = t, .cb = cb }) catch {};
    } else {
        var i = state.worker_listeners.items.len;
        while (i > 0) {
            i -= 1;
            const lis = state.worker_listeners.items[i];
            if (std.mem.eql(u8, lis.type, t) and lis.cb == .obj and cb == .obj and lis.cb.obj == cb.obj) _ = state.worker_listeners.orderedRemove(i);
        }
    }
    return .undefined;
}
fn importScriptsNative(e: *js.Engine, _: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const state = active_worker orelse return .undefined;
    const page = state.page;
    for (args) |a| {
        if (a != .str) continue;
        const body: []const u8 = blk: {
            if (std.mem.startsWith(u8, a.str, "data:")) break :blk dataUriBytes(page.alloc, a.str) catch continue;
            const resolved = resolveUrl(page.alloc, state.url, a.str) catch a.str;
            const resp = page.fetchRaw(resolved, "GET", &.{}, null) catch continue;
            break :blk resp.body;
        };
        _ = js.evalScript(e, body) catch {};
    }
    return .undefined;
}
fn workerTimerHookFn(ctx: *anyopaque, _: *js.Engine, cb: js.Value, delay: f64, interval: bool) u32 {
    const state: *WorkerState = @ptrCast(@alignCast(ctx));
    const id = state.next_timer_id;
    state.next_timer_id += 1;
    const delay_ms: i64 = if (std.math.isNan(delay) or delay < 0) 0 else @intFromFloat(delay);
    state.timers.append(state.page.alloc, .{
        .id = id,
        .deadline_ns = js.nowNs() + delay_ms * 1_000_000,
        .interval_ns = if (interval) @max(delay_ms, 1) * 1_000_000 else 0,
        .cb = cb,
    }) catch {};
    return id;
}
fn workerClearTimerHookFn(ctx: *anyopaque, id: u32) void {
    const state: *WorkerState = @ptrCast(@alignCast(ctx));
    var i = state.timers.items.len;
    while (i > 0) {
        i -= 1;
        if (state.timers.items[i].id == id) _ = state.timers.orderedRemove(i);
    }
}
fn urlObjectNative(e: *js.Engine, func: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .undefined;
    const name = func.func.?.name;
    if (std.mem.eql(u8, name, "createObjectURL")) {
        const blob = argOr(args, 0);
        var body: []const u8 = "";
        if (blob == .obj) {
            if (js.getProperty(e, blob, "__body")) |bv| {
                if (bv == .str) body = bv.str;
            } else |_| {}
        }
        page.blob_counter += 1;
        const url = try std.fmt.allocPrint(page.alloc, "blob:{s}/{d}", .{ originOf(page.url), page.blob_counter });
        try page.blob_urls.put(url, body);
        return .{ .str = url };
    }
    if (argOr(args, 0) == .str) _ = page.blob_urls.remove(argOr(args, 0).str);
    return .undefined;
}
const HostImportCtx = struct { page: *Page, func: js.Value, ty: wasm.FuncType, err_msg: []const u8 = "" };
fn jsToWVal(page: *Page, e: *js.Engine, v: js.Value, kind: wasm.ValType) wasm.WVal {
    return switch (kind) {
        .i32 => blk: {
            const n = js.toNumber(e, v) catch 0;
            if (std.math.isNan(n)) break :blk wasm.WVal.i32v(0);
            const m = @mod(@trunc(n), 4294967296.0);
            break :blk wasm.WVal.i32v(@bitCast(@as(u32, @intFromFloat(m))));
        },
        .i64 => blk: {
            const n = js.toNumber(e, v) catch 0;
            if (std.math.isNan(n)) break :blk wasm.WVal.i64v(0);
            const m = @mod(@trunc(n), 18446744073709551616.0);
            break :blk wasm.WVal.i64v(@bitCast(@as(u64, @intFromFloat(m))));
        },
        .f32 => wasm.WVal.f32v(@floatCast(js.toNumber(e, v) catch 0)),
        .f64 => wasm.WVal.f64v(js.toNumber(e, v) catch 0),
        .funcref, .ref, .ref_null => blk: {
            if (v == .obj) {
                const iv = js.getProperty(e, v, "__wasm_inst") catch .undefined;
                if (iv == .num) {
                    const fv = js.getProperty(e, v, "__wasm_func") catch .undefined;
                    if (fv == .num) {
                        const ii: usize = @intFromFloat(iv.num);
                        if (ii < page.wasm_instances.items.len) break :blk wasm.WVal.funcrefVal(page.wasm_instances.items[ii], @intCast(@as(u32, @intFromFloat(fv.num))));
                    }
                }
            }
            break :blk wasm.WVal.nullRef();
        },
        .externref => wasm.WVal.zero(.externref),
        .v128 => blk: {
            const n = js.toNumber(e, v) catch 0;
            var b: [16]u8 = @splat(0);
            if (!std.math.isNan(n)) {
                const m = @mod(@trunc(n), 18446744073709551616.0);
                std.mem.writeInt(u64, b[0..8], @intFromFloat(m), .little);
            }
            break :blk wasm.WVal.v128v(b);
        },
    };
}
fn wvalToJs(page: *Page, e: *js.Engine, v: wasm.WVal) js.Error!js.Value {
    return switch (v.kind) {
        .i32 => .{ .num = @floatFromInt(v.toI32()) },
        .i64 => .{ .num = @floatFromInt(v.toI64()) },
        .f32 => .{ .num = v.toF32() },
        .f64 => .{ .num = v.f },
        .funcref, .ref, .ref_null => if (v.is_null_ref or v.func_inst == null) .null else makeWasmFuncValue(page, e, v.func_inst.?, v.func_idx) catch .null,
        .externref => .null,
        .v128 => .{ .num = @floatFromInt(v.i) },
    };
}
fn hostCallGlue(ctx_ptr: *anyopaque, args: []const wasm.WVal, out: []wasm.WVal) anyerror!usize {
    const ctx: *HostImportCtx = @ptrCast(@alignCast(ctx_ptr));
    const page = ctx.page;
    const e = page.engine orelse return error.OutOfMemory;
    page.activate();
    var jargs: std.ArrayList(js.Value) = .empty;
    defer jargs.deinit(page.alloc);
    for (args) |a| try jargs.append(page.alloc, try wvalToJs(page, e, a));
    const res = js.callValue(e, ctx.func, .undefined, jargs.items) catch |err| {
        if (err == error.Throw) ctx.err_msg = js.toStringE(e, e.throw_value) catch "host trapped";
        return err;
    };
    if (ctx.ty.results.len == 1) {
        out[0] = jsToWVal(page, e, res, ctx.ty.results[0]);
        return 1;
    }
    if (res == .obj and res.obj.items != null) {
        for (ctx.ty.results, 0..) |rt, i| {
            const item = if (i < res.obj.items.?.items.len) res.obj.items.?.items[i] else js.Value.undefined;
            out[i] = jsToWVal(page, e, item, rt);
        }
        return ctx.ty.results.len;
    }
    return 0;
}
fn wasmFuncNative(e: *js.Engine, func: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .undefined;
    const inst_idx: usize = blk: {
        const v = js.getProperty(e, .{ .obj = func }, "__wasm_inst") catch return .undefined;
        if (v != .num) return .undefined;
        break :blk @intFromFloat(v.num);
    };
    const func_idx: u32 = blk: {
        const v = js.getProperty(e, .{ .obj = func }, "__wasm_func") catch return .undefined;
        if (v != .num) return .undefined;
        break :blk @intFromFloat(v.num);
    };
    if (inst_idx >= page.wasm_instances.items.len) return .undefined;
    const inst = page.wasm_instances.items[inst_idx];
    const ty = wasm.funcType(inst, func_idx) orelse return .undefined;
    var wargs: std.ArrayList(wasm.WVal) = .empty;
    defer wargs.deinit(page.alloc);
    for (ty.params, 0..) |pt, i| {
        try wargs.append(page.alloc, if (i < args.len) jsToWVal(page, e, args[i], pt) else wasm.WVal.zero(pt));
    }
    const results = wasm.callFunc(page.alloc, inst, func_idx, wargs.items) catch {
        const msg = if (inst.trap_msg.len > 0) try std.fmt.allocPrint(e.alloc, "wasm trap: {s}", .{inst.trap_msg}) else "wasm trap";
        return e.throwErr("RuntimeError", msg);
    };
    if (results.len == 0) return .undefined;
    if (results.len == 1) return wvalToJs(page, e, results[0]);
    var arr: std.ArrayList(js.Value) = .empty;
    defer arr.deinit(page.alloc);
    for (results) |r| try arr.append(page.alloc, try wvalToJs(page, e, r));
    return .{ .obj = try e.makeArray(arr.items) };
}
fn makeWasmFuncValue(page: *Page, e: *js.Engine, inst: *wasm.Instance, func_idx: u32) !js.Value {
    var inst_idx: usize = page.wasm_instances.items.len;
    for (page.wasm_instances.items, 0..) |it, i| {
        if (it == inst) {
            inst_idx = i;
            break;
        }
    }
    if (inst_idx == page.wasm_instances.items.len) {
        try page.wasm_instances.append(page.alloc, inst);
    }
    const ty = wasm.funcType(inst, func_idx) orelse return .null;
    const f = try e.makeNative("", ty.params.len, wasmFuncNative);
    try f.props.put("__wasm_inst", .{ .num = @floatFromInt(inst_idx) });
    try f.props.put("__wasm_func", .{ .num = @floatFromInt(func_idx) });
    return .{ .obj = f };
}
fn wasmBytesFromValue(e: *js.Engine, v: js.Value) ![]u8 {
    if (v == .obj and v.obj.items != null) {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(e.alloc);
        for (v.obj.items.?.items) |it| {
            if (it == .num) try out.append(e.alloc, @intCast(@as(u32, @intFromFloat(@mod(@trunc(it.num), 256.0)))));
        }
        return out.toOwnedSlice(e.alloc);
    }
    if (v == .str) return e.alloc.dupe(u8, v.str);
    return error.InvalidWasm;
}
fn makeWasmModuleObject(page: *Page, e: *js.Engine, mod: *wasm.Module) !js.Value {
    const idx = page.wasm_modules.items.len;
    try page.wasm_modules.append(page.alloc, mod);
    const o = try e.makeObject(e.obj_proto);
    o.kind_tag = "WebAssembly.Module";
    try o.props.put("__mod_idx", .{ .num = @floatFromInt(idx) });
    return .{ .obj = o };
}
fn wasmModuleCtor(e: *js.Engine, func: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    _ = func;
    const page = active_page orelse return e.typeError("WebAssembly.Module: no page");
    const bytes = wasmBytesFromValue(e, argOr(args, 0)) catch return e.typeError("WebAssembly.Module(): argument must be bytes");
    const mod = wasm.parseModule(page.alloc, bytes) catch return e.typeError("WebAssembly.Module(): failed to parse module");
    return makeWasmModuleObject(page, e, mod);
}
fn makeArrayBufferValue(page: *Page, e: *js.Engine, mem: *wasm.Memory) !js.Value {
    var arr: std.ArrayList(js.Value) = .empty;
    defer arr.deinit(page.alloc);
    for (mem.data) |b| try arr.append(page.alloc, .{ .num = @floatFromInt(b) });
    const arr_val: js.Value = .{ .obj = try e.makeArray(arr.items) };
    const ctor = e.global.props.get("ArrayBuffer") orelse return arr_val;
    const buf = js.callValue(e, ctor, .undefined, &.{.{ .num = @floatFromInt(mem.data.len) }}) catch return arr_val;
    if (buf == .obj and buf.obj.items != null) {
        const items = buf.obj.items.?;
        items.clearRetainingCapacity();
        for (mem.data) |b| items.append(e.alloc, .{ .num = @floatFromInt(b) }) catch {};
    }
    return buf;
}
fn makeWasmMemoryObject(page: *Page, e: *js.Engine, mem: *wasm.Memory) !js.Value {
    var idx: usize = page.wasm_memories.items.len;
    for (page.wasm_memories.items, 0..) |m, i| {
        if (m == mem) {
            idx = i;
            break;
        }
    }
    if (idx == page.wasm_memories.items.len) try page.wasm_memories.append(page.alloc, mem);
    const o = try e.makeObject(e.obj_proto);
    o.kind_tag = "WebAssembly.Memory";
    try o.props.put("__mem_idx", .{ .num = @floatFromInt(idx) });
    try o.props.put("buffer", try makeArrayBufferValue(page, e, mem));
    try o.props.put("grow", .{ .obj = try e.makeNative("grow", 1, wasmMemoryNative) });
    return .{ .obj = o };
}
fn wasmMemoryNative(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .undefined;
    if (this != .obj) return .undefined;
    const idx_v = js.getProperty(e, this, "__mem_idx") catch return .undefined;
    if (idx_v != .num) return .undefined;
    const idx: usize = @intFromFloat(idx_v.num);
    if (idx >= page.wasm_memories.items.len) return .undefined;
    const mem = page.wasm_memories.items[idx];
    _ = func;
    const delta: u32 = @intFromFloat(js.toNumber(e, argOr(args, 0)) catch 0);
    const old = mem.grow(page.alloc, delta);
    if (old >= 0) {
        try this.obj.props.put("buffer", try makeArrayBufferValue(page, e, mem));
    }
    return .{ .num = @floatFromInt(old) };
}
fn makeWasmTableObject(page: *Page, e: *js.Engine, t: *wasm.Table) !js.Value {
    var idx: usize = page.wasm_tables.items.len;
    for (page.wasm_tables.items, 0..) |tt, i| {
        if (tt == t) {
            idx = i;
            break;
        }
    }
    if (idx == page.wasm_tables.items.len) try page.wasm_tables.append(page.alloc, t);
    const o = try e.makeObject(e.obj_proto);
    o.kind_tag = "WebAssembly.Table";
    try o.props.put("__table_idx", .{ .num = @floatFromInt(idx) });
    try o.props.put("length", .{ .num = @floatFromInt(t.elems.items.len) });
    try o.props.put("get", .{ .obj = try e.makeNative("get", 1, wasmTableNative) });
    try o.props.put("set", .{ .obj = try e.makeNative("set", 2, wasmTableNative) });
    try o.props.put("grow", .{ .obj = try e.makeNative("grow", 2, wasmTableNative) });
    return .{ .obj = o };
}
fn wasmTableNative(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .undefined;
    if (this != .obj) return .undefined;
    const idx_v = js.getProperty(e, this, "__table_idx") catch return .undefined;
    if (idx_v != .num) return .undefined;
    const idx: usize = @intFromFloat(idx_v.num);
    if (idx >= page.wasm_tables.items.len) return .undefined;
    const t = page.wasm_tables.items[idx];
    const name = func.func.?.name;
    if (std.mem.eql(u8, name, "get")) {
        const i: usize = @intFromFloat(js.toNumber(e, argOr(args, 0)) catch 0);
        if (i >= t.elems.items.len) return .undefined;
        return wvalToJs(page, e, t.elems.items[i]);
    }
    if (std.mem.eql(u8, name, "set")) {
        const i: usize = @intFromFloat(js.toNumber(e, argOr(args, 0)) catch 0);
        if (i >= t.elems.items.len) return .undefined;
        t.elems.items[i] = jsToWVal(page, e, argOr(args, 1), .funcref);
        return .undefined;
    }
    const delta: u32 = @intFromFloat(js.toNumber(e, argOr(args, 0)) catch 0);
    const old: i64 = @intCast(t.elems.items.len);
    if (t.max) |mx| {
        if (old + delta > mx) return .{ .num = -1 };
    }
    const initv = if (args.len > 1) jsToWVal(page, e, args[1], .funcref) else wasm.WVal.nullRef();
    var i: u32 = 0;
    while (i < delta) : (i += 1) t.elems.append(page.alloc, initv) catch return .{ .num = -1 };
    try this.obj.props.put("length", .{ .num = @floatFromInt(t.elems.items.len) });
    return .{ .num = @floatFromInt(old) };
}
fn resolveWasmImports(page: *Page, e: *js.Engine, module: *wasm.Module, imports_obj: js.Value) !wasm.ImportValues {
    var funcs: std.ArrayList(wasm.FuncInst) = .empty;
    errdefer funcs.deinit(page.alloc);
    var memories: std.ArrayList(*wasm.Memory) = .empty;
    errdefer memories.deinit(page.alloc);
    var globals: std.ArrayList(*wasm.GlobalCell) = .empty;
    errdefer globals.deinit(page.alloc);
    var tables: std.ArrayList(*wasm.Table) = .empty;
    errdefer tables.deinit(page.alloc);
    for (module.imports) |imp| {
        var entry: js.Value = .undefined;
        if (imports_obj == .obj) {
            if (js.getProperty(e, imports_obj, imp.module)) |modv| {
                if (modv == .obj) entry = js.getProperty(e, modv, imp.name) catch .undefined;
            } else |_| {}
        }
        switch (imp.kind) {
            .func => {
                if (entry != .obj or entry.obj.func == null) return e.typeError(try std.fmt.allocPrint(e.alloc, "WebAssembly.instantiate(): Import #{s}.#{s} is not a function", .{ imp.module, imp.name }));
                if (imp.type_idx >= module.types.len or module.types[imp.type_idx].kind != .func) return e.typeError("WebAssembly.instantiate(): invalid import type");
                const fty = module.types[imp.type_idx].kind.func;
                const ctx = try page.alloc.create(HostImportCtx);
                ctx.* = .{ .page = page, .func = entry, .ty = fty };
                try funcs.append(page.alloc, .{ .host = .{ .ty = fty, .ctx = ctx, .call = hostCallGlue } });
            },
            .memory => {
                var mem: ?*wasm.Memory = null;
                if (entry == .obj) {
                    if (js.getProperty(e, entry, "__mem_idx")) |iv| {
                        if (iv == .num) {
                            const ii: usize = @intFromFloat(iv.num);
                            if (ii < page.wasm_memories.items.len) mem = page.wasm_memories.items[ii];
                        }
                    } else |_| {}
                }
                if (mem == null) {
                    const nmem = try page.alloc.create(wasm.Memory);
                    nmem.* = .{ .data = try page.alloc.alloc(u8, @as(usize, imp.limits.min) * 65536), .max_pages = imp.limits.max };
                    @memset(nmem.data, 0);
                    try page.wasm_memories.append(page.alloc, nmem);
                    mem = nmem;
                }
                try memories.append(page.alloc, mem.?);
            },
            .global => {
                const cell = try page.alloc.create(wasm.GlobalCell);
                var gv: js.Value = .undefined;
                if (entry == .obj) gv = js.getProperty(e, entry, "value") catch .undefined;
                if (entry == .num) gv = entry;
                cell.* = .{ .val = jsToWVal(page, e, gv, imp.global_type.ty), .mutable = imp.global_type.mutable };
                try globals.append(page.alloc, cell);
            },
            .table => {
                var tab: ?*wasm.Table = null;
                if (entry == .obj) {
                    if (js.getProperty(e, entry, "__table_idx")) |iv| {
                        if (iv == .num) {
                            const ii: usize = @intFromFloat(iv.num);
                            if (ii < page.wasm_tables.items.len) tab = page.wasm_tables.items[ii];
                        }
                    } else |_| {}
                }
                if (tab == null) {
                    const nt = try page.alloc.create(wasm.Table);
                    nt.* = .{ .elems = .empty, .elem_type = imp.table_type.elem, .max = imp.table_type.limits.max };
                    for (0..imp.table_type.limits.min) |_| try nt.elems.append(page.alloc, wasm.WVal.nullRef());
                    try page.wasm_tables.append(page.alloc, nt);
                    tab = nt;
                }
                try tables.append(page.alloc, tab.?);
            },
        }
    }
    return .{
        .funcs = try funcs.toOwnedSlice(page.alloc),
        .memories = try memories.toOwnedSlice(page.alloc),
        .globals = try globals.toOwnedSlice(page.alloc),
        .tables = try tables.toOwnedSlice(page.alloc),
    };
}
fn buildWasmInstanceObject(page: *Page, e: *js.Engine, inst: *wasm.Instance) !js.Value {
    const idx = page.wasm_instances.items.len;
    try page.wasm_instances.append(page.alloc, inst);
    const exports_obj = try e.makeObject(e.obj_proto);
    for (inst.module.exports) |exp| {
        const val: js.Value = switch (exp.kind) {
            .func => try makeWasmFuncValue(page, e, inst, exp.index),
            .memory => if (exp.index < inst.memories.len) try makeWasmMemoryObject(page, e, inst.memories[exp.index]) else .null,
            .table => if (exp.index < inst.tables.len) try makeWasmTableObject(page, e, inst.tables[exp.index]) else .null,
            .global => blk: {
                const o = try e.makeObject(e.obj_proto);
                o.kind_tag = "WebAssembly.Global";
                if (exp.index < inst.globals.len) try o.props.put("value", try wvalToJs(page, e, inst.globals[exp.index].val));
                break :blk .{ .obj = o };
            },
        };
        try exports_obj.props.put(exp.name, val);
    }
    const o = try e.makeObject(e.obj_proto);
    o.kind_tag = "WebAssembly.Instance";
    try o.props.put("__inst_idx", .{ .num = @floatFromInt(idx) });
    try o.props.put("exports", .{ .obj = exports_obj });
    try o.props.put("module", try makeWasmModuleObject(page, e, inst.module));
    return .{ .obj = o };
}
fn wasmInstanceCtor(e: *js.Engine, func: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    _ = func;
    const page = active_page orelse return e.typeError("WebAssembly.Instance: no page");
    const mod_v = argOr(args, 0);
    if (mod_v != .obj) return e.typeError("WebAssembly.Instance(): module required");
    const mod_idx_v = js.getProperty(e, mod_v, "__mod_idx") catch return e.typeError("WebAssembly.Instance(): invalid module");
    if (mod_idx_v != .num) return e.typeError("WebAssembly.Instance(): invalid module");
    const mod_idx: usize = @intFromFloat(mod_idx_v.num);
    if (mod_idx >= page.wasm_modules.items.len) return e.typeError("WebAssembly.Instance(): invalid module");
    const module = page.wasm_modules.items[mod_idx];
    const imports = resolveWasmImports(page, e, module, argOr(args, 1)) catch |err| return err;
    const inst = wasm.instantiate(page.alloc, module, imports) catch {
        return e.throwErr("RuntimeError", "wasm trap during instantiation");
    };
    return buildWasmInstanceObject(page, e, inst);
}
fn wasmMemoryCtor(e: *js.Engine, func: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    _ = func;
    const page = active_page orelse return e.typeError("WebAssembly.Memory: no page");
    const desc = argOr(args, 0);
    var initial: u32 = 0;
    var maximum: ?u32 = null;
    var shared = false;
    if (desc == .obj) {
        if (js.getProperty(e, desc, "initial")) |iv| {
            if (iv == .num) initial = @intFromFloat(iv.num);
        } else |_| {}
        if (js.getProperty(e, desc, "maximum")) |mv| {
            if (mv == .num) maximum = @intFromFloat(mv.num);
        } else |_| {}
        if (js.getProperty(e, desc, "shared")) |sv| {
            if (sv == .bool) shared = sv.bool;
        } else |_| {}
    }
    if (shared and maximum == null) return e.typeError("WebAssembly.Memory(): shared memory requires a maximum");
    const mem = try page.alloc.create(wasm.Memory);
    mem.* = .{ .data = try page.alloc.alloc(u8, @as(usize, initial) * 65536), .max_pages = maximum, .shared = shared };
    @memset(mem.data, 0);
    return makeWasmMemoryObject(page, e, mem);
}
fn wasmTableCtor(e: *js.Engine, func: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    _ = func;
    const page = active_page orelse return e.typeError("WebAssembly.Table: no page");
    const desc = argOr(args, 0);
    var initial: u32 = 0;
    var maximum: ?u32 = null;
    if (desc == .obj) {
        if (js.getProperty(e, desc, "initial")) |iv| {
            if (iv == .num) initial = @intFromFloat(iv.num);
        } else |_| {}
        if (js.getProperty(e, desc, "maximum")) |mv| {
            if (mv == .num) maximum = @intFromFloat(mv.num);
        } else |_| {}
    }
    const t = try page.alloc.create(wasm.Table);
    t.* = .{ .elems = .empty, .elem_type = .funcref, .max = maximum };
    for (0..initial) |_| try t.elems.append(page.alloc, wasm.WVal.nullRef());
    return makeWasmTableObject(page, e, t);
}
fn wasmGlobalCtor(e: *js.Engine, func: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    _ = func;
    const desc = argOr(args, 0);
    const o = try e.makeObject(e.obj_proto);
    o.kind_tag = "WebAssembly.Global";
    var val: js.Value = .undefined;
    var mutable = false;
    if (desc == .obj) {
        val = js.getProperty(e, desc, "value") catch .undefined;
        if (js.getProperty(e, desc, "mutable")) |mv| {
            mutable = mv == .bool and mv.bool;
        } else |_| {}
    }
    try o.props.put("value", val);
    try o.props.put("mutable", .{ .bool = mutable });
    return .{ .obj = o };
}
fn wasmCompileNative(e: *js.Engine, _: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return e.typeError("WebAssembly.compile: no page");
    const bytes = wasmBytesFromValue(e, argOr(args, 0)) catch return e.typeError("WebAssembly.compile(): argument must be bytes");
    const mod = wasm.parseModule(page.alloc, bytes) catch return e.typeError("WebAssembly.compile(): failed to parse module");
    const mv = try makeWasmModuleObject(page, e, mod);
    return page.promiseResolved(mv);
}
fn wasmInstantiateNative(e: *js.Engine, _: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return e.typeError("WebAssembly.instantiate: no page");
    const first = argOr(args, 0);
    var module: *wasm.Module = undefined;
    var module_val: js.Value = .undefined;
    if (first == .obj and first.obj.kind_tag.len > 0 and std.mem.eql(u8, first.obj.kind_tag, "WebAssembly.Module")) {
        const idx_v = js.getProperty(e, first, "__mod_idx") catch return e.typeError("WebAssembly.instantiate(): invalid module");
        if (idx_v != .num) return e.typeError("WebAssembly.instantiate(): invalid module");
        const mi: usize = @intFromFloat(idx_v.num);
        if (mi >= page.wasm_modules.items.len) return e.typeError("WebAssembly.instantiate(): invalid module");
        module = page.wasm_modules.items[mi];
        module_val = first;
    } else {
        const bytes = wasmBytesFromValue(e, first) catch return e.typeError("WebAssembly.instantiate(): argument must be bytes or Module");
        module = wasm.parseModule(page.alloc, bytes) catch return e.typeError("WebAssembly.instantiate(): failed to parse module");
        module_val = try makeWasmModuleObject(page, e, module);
    }
    const imports = resolveWasmImports(page, e, module, argOr(args, 1)) catch |err| return err;
    const inst = wasm.instantiate(page.alloc, module, imports) catch return e.throwErr("RuntimeError", "wasm trap during instantiation");
    const inst_val = try buildWasmInstanceObject(page, e, inst);
    const res_obj = try e.makeObject(e.obj_proto);
    try res_obj.props.put("module", module_val);
    try res_obj.props.put("instance", inst_val);
    return page.promiseResolved(.{ .obj = res_obj });
}
fn wasmValidateNative(e: *js.Engine, _: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .{ .bool = false };
    const bytes = wasmBytesFromValue(e, argOr(args, 0)) catch return .{ .bool = false };
    _ = wasm.parseModule(page.alloc, bytes) catch return .{ .bool = false };
    return .{ .bool = true };
}
fn workerCtorNative(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    _ = func;
    _ = this;
    const page = active_page orelse return workerStub(e);
    page.activate();
    const url_str: []const u8 = if (argOr(args, 0) == .str) argOr(args, 0).str else "";
    if (page.engine == null) return workerStub(e);
    if (url_str.len == 0) return workerStub(e);
    const resolved_url: []const u8 = blk: {
        if (std.mem.startsWith(u8, url_str, "blob:") or std.mem.startsWith(u8, url_str, "data:")) break :blk url_str;
        break :blk resolveUrl(page.alloc, page.url, url_str) catch url_str;
    };
    const body: []const u8 = blk: {
        if (std.mem.startsWith(u8, url_str, "blob:")) break :blk page.blob_urls.get(url_str) orelse return workerStub(e);
        if (std.mem.startsWith(u8, url_str, "data:")) break :blk dataUriBytes(page.alloc, url_str) catch return workerStub(e);
        const resp = page.fetchRaw(resolved_url, "GET", &.{}, null) catch return workerStub(e);
        break :blk resp.body;
    };
    const we = js.Engine.create(page.alloc) catch return workerStub(e);
    const state = page.alloc.create(WorkerState) catch return workerStub(e);
    const o = e.makeObject(e.obj_proto) catch return workerStub(e);
    o.kind_tag = "Worker";
    state.* = .{ .page = page, .engine = we, .obj = o, .url = resolved_url };
    page.workers.append(page.alloc, state) catch {};
    try o.props.put("url", .{ .str = url_str });
    try o.props.put("postMessage", .{ .obj = try e.makeNative("postMessage", 1, workerObjNative) });
    try o.props.put("terminate", .{ .obj = try e.makeNative("terminate", 0, workerObjNative) });
    try o.props.put("addEventListener", .{ .obj = try e.makeNative("addEventListener", 2, workerObjNative) });
    try o.props.put("removeEventListener", .{ .obj = try e.makeNative("removeEventListener", 2, workerObjNative) });
    try o.props.put("onmessage", .null);
    try o.props.put("onerror", .null);
    try o.props.put("onmessageerror", .null);
    we.log_hook = fileLogHookFn;
    we.log_ctx = state;
    we.timer_hook = workerTimerHookFn;
    we.timer_ctx = state;
    we.clear_timer_hook = workerClearTimerHookFn;
    we.fetch_hook = fetchHookFn;
    we.fetch_ctx = page;
    try we.global.props.put("self", .{ .obj = we.global });
    try we.global.props.put("postMessage", .{ .obj = try we.makeNative("postMessage", 1, workerPostNative) });
    try we.global.props.put("addEventListener", .{ .obj = try we.makeNative("addEventListener", 2, workerListenerNative) });
    try we.global.props.put("removeEventListener", .{ .obj = try we.makeNative("removeEventListener", 2, workerListenerNative) });
    try we.global.props.put("importScripts", .{ .obj = try we.makeNative("importScripts", 1, importScriptsNative) });
    try we.global.props.put("onmessage", .null);
    try we.global.props.put("onerror", .null);
    const prev = active_worker;
    active_worker = state;
    _ = js.evalScript(we, body) catch |err| {
        std.debug.print("worker eval failed: {s} url={s}\n", .{ @errorName(err), url_str });
    };
    we.flushMicrotasks();
    active_worker = prev;
    return .{ .obj = o };
}
fn observerCtorNative(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    _ = func;
    _ = this;
    const o = try e.makeObject(e.obj_proto);
    try o.props.put("__callback", argOr(args, 0));
    try o.props.put("observe", .{ .obj = try e.makeNative("observe", 2, observerMethod) });
    try o.props.put("unobserve", .{ .obj = try e.makeNative("unobserve", 1, observerMethod) });
    try o.props.put("disconnect", .{ .obj = try e.makeNative("disconnect", 0, observerMethod) });
    try o.props.put("takeRecords", .{ .obj = try e.makeNative("takeRecords", 0, observerTakeRecordsNative) });
    return .{ .obj = o };
}
fn observerMethod(_: *js.Engine, _: *js.Object, _: js.Value, _: []const js.Value) !js.Value {
    return .undefined;
}
fn observerTakeRecordsNative(e: *js.Engine, _: *js.Object, _: js.Value, _: []const js.Value) !js.Value {
    return .{ .obj = try e.makeArray(&.{}) };
}
fn formDataCtorNative(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    var o: *js.Object = undefined;
    if (this == .obj and this.obj.kind_tag.len == 0) {
        o = this.obj;
    } else {
        o = try e.makeObject(ctorPrototypePub(func) orelse e.obj_proto);
    }
    o.kind_tag = "FormData";
    const list = try ensureListLocal(active_page orelse return .{ .obj = o }, o);
    var entries: std.ArrayList(js.Value) = .empty;
    defer entries.deinit(e.alloc);
    _ = &entries;
    try o.props.put("__list", .{ .obj = o });
    try o.props.put("append", .{ .obj = try e.makeNative("append", 2, formDataMethod) });
    try o.props.put("set", .{ .obj = try e.makeNative("set", 2, formDataMethod) });
    try o.props.put("get", .{ .obj = try e.makeNative("get", 1, formDataMethod) });
    try o.props.put("getAll", .{ .obj = try e.makeNative("getAll", 1, formDataMethod) });
    try o.props.put("has", .{ .obj = try e.makeNative("has", 1, formDataMethod) });
    try o.props.put("delete", .{ .obj = try e.makeNative("delete", 1, formDataMethod) });
    try o.props.put("forEach", .{ .obj = try e.makeNative("forEach", 2, formDataMethod) });
    try o.props.put("entries", .{ .obj = try e.makeNative("entries", 0, formDataMethod) });
    try o.props.put("keys", .{ .obj = try e.makeNative("keys", 0, formDataMethod) });
    try o.props.put("values", .{ .obj = try e.makeNative("values", 0, formDataMethod) });
    try o.props.put("Symbol(Symbol.iterator)", .{ .obj = try e.makeNative("Symbol(Symbol.iterator)", 0, formDataMethod) });
    if (args.len > 0 and args[0] == .obj) {
        const form_node = nodeOfValue(args[0]);
        if (form_node) |fn_| {
            var inputs: std.ArrayList(*dom.Node) = .empty;
            defer inputs.deinit(e.alloc);
            dom.collectElements(fn_, "*", &inputs, e.alloc);
            for (inputs.items) |inp| {
                const nm = inp.getAttr("name") orelse continue;
                if (nm.len == 0) continue;
                const tag = inp.tag;
                var val = inp.getAttr("value") orelse "";
                if (std.mem.eql(u8, tag, "textarea")) val = inp.textContent(e.alloc) catch "";
                if (std.mem.eql(u8, tag, "select")) {
                    for (inp.children.items) |c| {
                        if (c.kind == .element and std.mem.eql(u8, c.tag, "option") and c.hasAttr("selected")) {
                            val = c.getAttr("value") orelse (c.textContent(e.alloc) catch "");
                        }
                    }
                }
                if ((std.mem.eql(u8, inp.getAttr("type") orelse "", "checkbox") or std.mem.eql(u8, inp.getAttr("type") orelse "", "radio")) and !inp.hasAttr("checked")) continue;
                try list.append(e.alloc, .{ .str = nm });
                try list.append(e.alloc, .{ .str = val });
            }
        }
    }
    return .{ .obj = o };
}
fn formDataMethod(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const name = func.func.?.name;
    const page = active_page orelse return .undefined;
    if (this != .obj or this.obj.list == null) return .undefined;
    const list = this.obj.list.?;
    if (std.mem.eql(u8, name, "append")) {
        try list.append(page.alloc, .{ .str = try js.toStringE(e, argOr(args, 0)) });
        try list.append(page.alloc, argOr(args, 1));
        return .undefined;
    }
    if (std.mem.eql(u8, name, "set")) {
        const k = try js.toStringE(e, argOr(args, 0));
        var replaced = false;
        var i: usize = 0;
        while (i + 1 < list.items.len) : (i += 2) {
            const kk = try js.toStringE(e, list.items[i]);
            if (std.mem.eql(u8, kk, k)) {
                if (!replaced) {
                    list.items[i + 1] = argOr(args, 1);
                    replaced = true;
                } else {
                    list.items[i] = .{ .str = "" };
                }
            }
        }
        if (!replaced) {
            try list.append(page.alloc, .{ .str = k });
            try list.append(page.alloc, argOr(args, 1));
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "get")) {
        const k = try js.toStringE(e, argOr(args, 0));
        var i: usize = 0;
        while (i + 1 < list.items.len) : (i += 2) {
            const kk = try js.toStringE(e, list.items[i]);
            if (std.mem.eql(u8, kk, k)) return list.items[i + 1];
        }
        return .null;
    }
    if (std.mem.eql(u8, name, "getAll")) {
        const k = try js.toStringE(e, argOr(args, 0));
        var out: std.ArrayList(js.Value) = .empty;
        defer out.deinit(page.alloc);
        var i: usize = 0;
        while (i + 1 < list.items.len) : (i += 2) {
            const kk = try js.toStringE(e, list.items[i]);
            if (std.mem.eql(u8, kk, k)) try out.append(page.alloc, list.items[i + 1]);
        }
        return .{ .obj = try e.makeArray(out.items) };
    }
    if (std.mem.eql(u8, name, "has")) {
        const k = try js.toStringE(e, argOr(args, 0));
        var i: usize = 0;
        while (i + 1 < list.items.len) : (i += 2) {
            const kk = try js.toStringE(e, list.items[i]);
            if (std.mem.eql(u8, kk, k)) return .{ .bool = true };
        }
        return .{ .bool = false };
    }
    if (std.mem.eql(u8, name, "delete")) {
        const k = try js.toStringE(e, argOr(args, 0));
        var i: usize = 0;
        while (i + 1 < list.items.len) {
            const kk = try js.toStringE(e, list.items[i]);
            if (std.mem.eql(u8, kk, k)) {
                _ = list.orderedRemove(i);
                _ = list.orderedRemove(i);
            } else i += 2;
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "forEach")) {
        const cb = argOr(args, 0);
        var i: usize = 0;
        while (i + 1 < list.items.len) : (i += 2) {
            _ = try js.callValue(e, cb, argOr(args, 1), &.{ list.items[i + 1], list.items[i], this });
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "keys") or std.mem.eql(u8, name, "values") or std.mem.eql(u8, name, "entries") or std.mem.eql(u8, name, "Symbol(Symbol.iterator)")) {
        var vals: std.ArrayList(js.Value) = .empty;
        defer vals.deinit(page.alloc);
        var i: usize = 0;
        while (i + 1 < list.items.len) : (i += 2) {
            if (std.mem.eql(u8, name, "keys")) try vals.append(page.alloc, list.items[i]) else if (std.mem.eql(u8, name, "values")) try vals.append(page.alloc, list.items[i + 1]) else try vals.append(page.alloc, .{ .obj = try e.makeArray(&.{ list.items[i], list.items[i + 1] }) });
        }
        return page.makeIterator(vals.items);
    }
    return .undefined;
}
fn headersCtorNative(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .{ .obj = try e.makeObject(e.obj_proto) };
    page.activate();
    var headers: []const Header = &.{};
    if (args.len > 0) headers = try headersFromValue(page, e, args[0]);
    const v = try page.headersObject(headers);
    if (v == .obj) {
        if (this == .obj and this.obj.kind_tag.len == 0) {
            this.obj.kind_tag = "Headers";
            this.obj.list = v.obj.list;
            this.obj.props = v.obj.props;
            this.obj.proto = ctorPrototypePub(func) orelse e.obj_proto;
            return this;
        }
        if (this == .obj and this.obj.kind_tag.len == 0) return this;
        v.obj.proto = ctorPrototypePub(func) orelse v.obj.proto;
    }
    return v;
}
fn headersMethod(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const name = func.func.?.name;
    const page = active_page orelse return .undefined;
    if (this != .obj or this.obj.list == null) return .undefined;
    const list = this.obj.list.?;
    if (std.mem.eql(u8, name, "get")) {
        const want = try js.toStringE(e, argOr(args, 0));
        var out: std.Io.Writer.Allocating = .init(page.alloc);
        var found = false;
        var i: usize = 0;
        while (i + 1 < list.items.len) : (i += 2) {
            const hn = try js.toStringE(e, list.items[i]);
            if (std.ascii.eqlIgnoreCase(hn, want)) {
                if (found) try out.writer.writeAll(", ");
                found = true;
                try out.writer.writeAll(try js.toStringE(e, list.items[i + 1]));
            }
        }
        if (!found) return .null;
        return .{ .str = try out.toOwnedSlice() };
    }
    if (std.mem.eql(u8, name, "has")) {
        const want = try js.toStringE(e, argOr(args, 0));
        var i: usize = 0;
        while (i + 1 < list.items.len) : (i += 2) {
            const hn = try js.toStringE(e, list.items[i]);
            if (std.ascii.eqlIgnoreCase(hn, want)) return .{ .bool = true };
        }
        return .{ .bool = false };
    }
    if (std.mem.eql(u8, name, "set")) {
        const want = try js.toStringE(e, argOr(args, 0));
        const val = try js.toStringE(e, argOr(args, 1));
        var replaced = false;
        var i: usize = 0;
        while (i + 1 < list.items.len) : (i += 2) {
            const hn = try js.toStringE(e, list.items[i]);
            if (std.ascii.eqlIgnoreCase(hn, want)) {
                if (!replaced) {
                    list.items[i + 1] = .{ .str = val };
                    replaced = true;
                } else {
                    list.items[i] = .{ .str = "" };
                    list.items[i + 1] = .{ .str = "" };
                }
            }
        }
        if (!replaced) {
            try list.append(page.alloc, .{ .str = want });
            try list.append(page.alloc, .{ .str = val });
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "append")) {
        try list.append(page.alloc, .{ .str = try js.toStringE(e, argOr(args, 0)) });
        try list.append(page.alloc, .{ .str = try js.toStringE(e, argOr(args, 1)) });
        return .undefined;
    }
    if (std.mem.eql(u8, name, "delete")) {
        const want = try js.toStringE(e, argOr(args, 0));
        var i: usize = 0;
        while (i + 1 < list.items.len) {
            const hn = try js.toStringE(e, list.items[i]);
            if (std.ascii.eqlIgnoreCase(hn, want)) {
                _ = list.orderedRemove(i);
                _ = list.orderedRemove(i);
            } else i += 2;
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "forEach")) {
        const cb = argOr(args, 0);
        var i: usize = 0;
        while (i + 1 < list.items.len) : (i += 2) {
            _ = try js.callValue(e, cb, argOr(args, 1), &.{ list.items[i + 1], list.items[i], this });
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "keys") or std.mem.eql(u8, name, "values") or std.mem.eql(u8, name, "entries") or std.mem.eql(u8, name, "Symbol(Symbol.iterator)")) {
        var vals: std.ArrayList(js.Value) = .empty;
        defer vals.deinit(page.alloc);
        var i: usize = 0;
        while (i + 1 < list.items.len) : (i += 2) {
            if (std.mem.eql(u8, name, "keys")) try vals.append(page.alloc, list.items[i]) else if (std.mem.eql(u8, name, "values")) try vals.append(page.alloc, list.items[i + 1]) else try vals.append(page.alloc, .{ .obj = try e.makeArray(&.{ list.items[i], list.items[i + 1] }) });
        }
        return page.makeIterator(vals.items);
    }
    return .undefined;
}
fn requestCtorNative(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .{ .obj = try e.makeObject(e.obj_proto) };
    page.activate();
    var o: *js.Object = undefined;
    if (this == .obj and this.obj.kind_tag.len == 0) {
        o = this.obj;
    } else {
        o = try e.makeObject(ctorPrototypePub(func) orelse e.obj_proto);
    }
    o.kind_tag = "Request";
    const a0 = argOr(args, 0);
    var url_s: []const u8 = "";
    var method_s: []const u8 = "GET";
    var headers: []const Header = &.{};
    var body_str: []const u8 = "";
    if (a0 == .obj and std.mem.eql(u8, a0.obj.kind_tag, "Request")) {
        const uv = try js.getProperty(e, a0, "url");
        url_s = try js.toStringE(e, uv);
        const mv = try js.getProperty(e, a0, "method");
        if (mv == .str) method_s = mv.str;
        const hv = try js.getProperty(e, a0, "headers");
        headers = try headersFromValue(page, e, hv);
        const bv = try js.getProperty(e, a0, "body");
        body_str = try bodyBytesFromValue(page, e, bv) orelse "";
    } else {
        url_s = try resolveUrl(page.alloc, page.url, try js.toStringE(e, a0));
    }
    if (args.len > 1 and args[1] == .obj) {
        const init = args[1];
        const mv = try js.getProperty(e, init, "method");
        if (mv == .str and mv.str.len > 0) method_s = mv.str;
        const hv = try js.getProperty(e, init, "headers");
        if (hv != .undefined) headers = try headersFromValue(page, e, hv);
        const bv = try js.getProperty(e, init, "body");
        body_str = try bodyBytesFromValue(page, e, bv) orelse "";
    }
    try o.props.put("url", .{ .str = url_s });
    try o.props.put("method", .{ .str = method_s });
    try o.props.put("headers", try page.headersObject(headers));
    try o.props.put("body", .{ .str = body_str });
    try signalsPut(o, e);
    try o.props.put("mode", .{ .str = "cors" });
    try o.props.put("credentials", .{ .str = "same-origin" });
    try o.props.put("cache", .{ .str = "default" });
    try o.props.put("redirect", .{ .str = "follow" });
    try o.props.put("referrer", .{ .str = "" });
    try o.props.put("integrity", .{ .str = "" });
    try o.props.put("keepalive", .{ .bool = false });
    try o.props.put("clone", .{ .obj = try e.makeNative("clone", 0, requestCloneNative) });
    try o.props.put("text", .{ .obj = try e.makeNative("text", 0, responseTextNative) });
    try o.props.put("json", .{ .obj = try e.makeNative("json", 0, responseTextNative) });
    try o.props.put("blob", .{ .obj = try e.makeNative("blob", 0, responseTextNative) });
    try o.props.put("arrayBuffer", .{ .obj = try e.makeNative("arrayBuffer", 0, responseTextNative) });
    try o.props.put("formData", .{ .obj = try e.makeNative("formData", 0, responseTextNative) });
    return .{ .obj = o };
}
fn signalsPut(o: *js.Object, e: *js.Engine) !void {
    const sig = try e.makeObject(e.obj_proto);
    try sig.props.put("aborted", .{ .bool = false });
    try o.props.put("signal", .{ .obj = sig });
}
fn requestCloneNative(e: *js.Engine, _: *js.Object, this: js.Value, _: []const js.Value) !js.Value {
    const page = active_page orelse return this;
    if (this != .obj) return this;
    const o = try e.makeObject(e.obj_proto);
    o.kind_tag = "Request";
    var it = this.obj.props.iterator();
    while (it.next()) |en| try o.props.put(en.key_ptr.*, en.value_ptr.*);
    _ = page;
    return .{ .obj = o };
}
fn responseCtorNative(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .{ .obj = try e.makeObject(e.obj_proto) };
    page.activate();
    var body_str: []const u8 = "";
    if (args.len > 0) body_str = try bodyBytesFromValue(page, e, args[0]) orelse "";
    var status: u16 = 200;
    var headers: []const Header = &.{};
    if (args.len > 1 and args[1] == .obj) {
        const sv = try js.getProperty(e, args[1], "status");
        if (sv == .num) status = @intFromFloat(sv.num);
        const hv = try js.getProperty(e, args[1], "headers");
        headers = try headersFromValue(page, e, hv);
    }
    const resp = Response{ .status = status, .url = page.url, .body = body_str, .headers = headers };
    const v = try page.makeResponseObject(resp, page.url);
    if (this == .obj and this.obj.kind_tag.len == 0 and v == .obj) {
        this.obj.kind_tag = "Response";
        this.obj.proto = ctorPrototypePub(func) orelse e.obj_proto;
        this.obj.props = v.obj.props;
        this.obj.list = v.obj.list;
        return this;
    }
    if (v == .obj) v.obj.proto = ctorPrototypePub(func) orelse v.obj.proto;
    return v;
}
fn responseMethod(e: *js.Engine, func: *js.Object, this: js.Value, _: []const js.Value) !js.Value {
    const name = func.func.?.name;
    const page = active_page orelse return .undefined;
    page.activate();
    if (this != .obj) return e.typeError("Response method called on non-object");
    const body_val = this.obj.props.get("__body") orelse js.Value{ .str = "" };
    const body_str = try js.toStringE(e, body_val);
    if (std.mem.eql(u8, name, "clone")) {
        const o = try e.makeObject(e.obj_proto);
        o.kind_tag = "Response";
        var it = this.obj.props.iterator();
        while (it.next()) |en| try o.props.put(en.key_ptr.*, en.value_ptr.*);
        try o.props.put("bodyUsed", .{ .bool = false });
        return .{ .obj = o };
    }
    const used_val = this.obj.props.get("bodyUsed") orelse js.Value{ .bool = false };
    if (used_val == .bool and used_val.bool) {
        const err_obj = makePageError(e, "TypeError", "Body is unusable: Body has already been read");
        return page.promiseRejected(err_obj);
    }
    try this.obj.props.put("bodyUsed", .{ .bool = true });
    if (std.mem.eql(u8, name, "text")) return page.promiseResolved(.{ .str = body_str });
    if (std.mem.eql(u8, name, "json")) {
        const json_ctor = try js.getProperty(e, .{ .obj = e.global }, "JSON");
        const parse_fn = try js.getProperty(e, json_ctor, "parse");
        const parsed = js.callValue(e, parse_fn, json_ctor, &.{.{ .str = body_str }}) catch |err| {
            if (err == error.Throw) return page.promiseRejected(e.throw_value);
            return err;
        };
        return page.promiseResolved(parsed);
    }
    if (std.mem.eql(u8, name, "blob")) {
        var ctype: []const u8 = "";
        if (this.obj.props.get("headers")) |hv| {
            if (hv == .obj and hv.obj.list != null) {
                const l = hv.obj.list.?;
                var i: usize = 0;
                while (i + 1 < l.items.len) : (i += 2) {
                    const hn = try js.toStringE(e, l.items[i]);
                    if (std.ascii.eqlIgnoreCase(hn, "content-type")) ctype = try js.toStringE(e, l.items[i + 1]);
                }
            }
        }
        return page.promiseResolved(try page.makeBlob(body_str, ctype));
    }
    if (std.mem.eql(u8, name, "arrayBuffer")) {
        var items: std.ArrayList(js.Value) = .empty;
        defer items.deinit(page.alloc);
        for (body_str) |b| try items.append(page.alloc, .{ .num = @floatFromInt(b) });
        const arr = try e.makeArray(items.items);
        arr.kind_tag = "ArrayBuffer";
        try arr.props.put("byteLength", .{ .num = @floatFromInt(body_str.len) });
        return page.promiseResolved(.{ .obj = arr });
    }
    return .undefined;
}
fn responseTextNative(e: *js.Engine, func: *js.Object, this: js.Value, _: []const js.Value) !js.Value {
    const name = func.func.?.name;
    const page = active_page orelse return .undefined;
    if (this != .obj) return .undefined;
    const body_val = this.obj.props.get("body") orelse js.Value{ .str = "" };
    const body_str = try js.toStringE(e, body_val);
    if (std.mem.eql(u8, name, "text")) return page.promiseResolved(.{ .str = body_str });
    if (std.mem.eql(u8, name, "json")) {
        const json_ctor = try js.getProperty(e, .{ .obj = e.global }, "JSON");
        const parse_fn = try js.getProperty(e, json_ctor, "parse");
        const parsed = js.callValue(e, parse_fn, json_ctor, &.{.{ .str = body_str }}) catch |err| {
            if (err == error.Throw) return page.promiseRejected(e.throw_value);
            return err;
        };
        return page.promiseResolved(parsed);
    }
    if (std.mem.eql(u8, name, "blob")) return page.promiseResolved(try page.makeBlob(body_str, ""));
    if (std.mem.eql(u8, name, "arrayBuffer")) {
        var items: std.ArrayList(js.Value) = .empty;
        defer items.deinit(page.alloc);
        for (body_str) |b| try items.append(page.alloc, .{ .num = @floatFromInt(b) });
        const arr = try e.makeArray(items.items);
        arr.kind_tag = "ArrayBuffer";
        return page.promiseResolved(.{ .obj = arr });
    }
    if (std.mem.eql(u8, name, "formData")) return page.promiseRejected(makePageError(e, "TypeError", "formData not implemented"));
    return .undefined;
}
fn blobCtorNative(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .{ .obj = try e.makeObject(e.obj_proto) };
    var body_str: std.ArrayList(u8) = .empty;
    defer body_str.deinit(e.alloc);
    if (args.len > 0) {
        const parts = try js.iterateValues(e, args[0]);
        for (parts) |p| {
            if (p == .str) {
                try body_str.appendSlice(e.alloc, p.str);
            } else if (p == .obj and std.mem.eql(u8, p.obj.kind_tag, "Blob")) {
                if (p.obj.props.get("__body")) |b| try body_str.appendSlice(e.alloc, try js.toStringE(e, b));
            } else if (p == .obj and p.obj.items != null) {
                for (p.obj.items.?.items) |it| {
                    const n = try js.toNumber(e, it);
                    try body_str.append(e.alloc, @intCast(@as(u32, @intFromFloat(@floor(n))) & 0xFF));
                }
            } else {
                try body_str.appendSlice(e.alloc, try js.toStringE(e, p));
            }
        }
    }
    var type_str: []const u8 = "";
    if (args.len > 1 and args[1] == .obj) {
        const tv = try js.getProperty(e, args[1], "type");
        if (tv == .str) type_str = tv.str;
    }
    const v = try page.makeBlob(try body_str.toOwnedSlice(e.alloc), type_str);
    if (this == .obj and this.obj.kind_tag.len == 0 and v == .obj) {
        this.obj.kind_tag = "Blob";
        this.obj.proto = ctorPrototypePub(func) orelse e.obj_proto;
        this.obj.props = v.obj.props;
        return this;
    }
    if (v == .obj) v.obj.proto = ctorPrototypePub(func) orelse v.obj.proto;
    return v;
}
fn blobMethod(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) js.Error!js.Value {
    const name = func.func.?.name;
    const page = active_page orelse return .undefined;
    if (this != .obj) return .undefined;
    const body_val = this.obj.props.get("__body") orelse js.Value{ .str = "" };
    const body_str = try js.toStringE(e, body_val);
    if (std.mem.eql(u8, name, "text")) return page.promiseResolved(.{ .str = body_str });
    if (std.mem.eql(u8, name, "arrayBuffer")) {
        var items: std.ArrayList(js.Value) = .empty;
        defer items.deinit(page.alloc);
        for (body_str) |b| try items.append(page.alloc, .{ .num = @floatFromInt(b) });
        const arr = try e.makeArray(items.items);
        arr.kind_tag = "ArrayBuffer";
        return page.promiseResolved(.{ .obj = arr });
    }
    if (std.mem.eql(u8, name, "slice")) {
        const len: i64 = @intCast(body_str.len);
        var start: i64 = @intFromFloat(try js.toNumber(e, argOr(args, 0)));
        var end: i64 = if (args.len > 1 and args[1] != .undefined) @intFromFloat(try js.toNumber(e, args[1])) else len;
        if (start < 0) start = @max(len + start, 0) else start = @min(start, len);
        if (end < 0) end = @max(len + end, 0) else end = @min(end, len);
        if (end < start) end = start;
        var type_str: []const u8 = "";
        if (args.len > 2 and args[2] == .str) type_str = args[2].str;
        return page.makeBlob(body_str[@intCast(start)..@intCast(end)], type_str);
    }
    if (std.mem.eql(u8, name, "stream")) {
        const o = try e.makeObject(e.obj_proto);
        try o.props.put("__body", .{ .str = body_str });
        try o.props.put("getReader", .{ .obj = try e.makeNative("getReader", 0, streamGetReaderNative) });
        return .{ .obj = o };
    }
    return .undefined;
}
fn streamGetReaderNative(e: *js.Engine, _: *js.Object, this: js.Value, _: []const js.Value) !js.Value {
    const o = try e.makeObject(e.obj_proto);
    if (this == .obj) {
        if (this.obj.props.get("__body")) |b| try o.props.put("__body", b);
    }
    try o.props.put("read", .{ .obj = try e.makeNative("read", 0, streamReadNative) });
    try o.props.put("releaseLock", .{ .obj = try e.makeNative("releaseLock", 0, noopPageNative) });
    try o.props.put("cancel", .{ .obj = try e.makeNative("cancel", 1, streamReadNative) });
    return .{ .obj = o };
}
fn streamReadNative(e: *js.Engine, _: *js.Object, this: js.Value, _: []const js.Value) !js.Value {
    const page = active_page orelse return .undefined;
    const o = try e.makeObject(e.obj_proto);
    if (this == .obj) {
        if (this.obj.props.get("__done")) |d| {
            if (d == .bool and d.bool) {
                try o.props.put("value", .undefined);
                try o.props.put("done", .{ .bool = true });
                return page.promiseResolved(.{ .obj = o });
            }
        }
        try this.obj.props.put("__done", .{ .bool = true });
        const body_val = this.obj.props.get("__body") orelse js.Value{ .str = "" };
        const body_str = try js.toStringE(e, body_val);
        var items: std.ArrayList(js.Value) = .empty;
        defer items.deinit(e.alloc);
        for (body_str) |b| try items.append(e.alloc, .{ .num = @floatFromInt(b) });
        const arr = try e.makeArray(items.items);
        arr.kind_tag = "Uint8Array";
        try o.props.put("value", .{ .obj = arr });
    }
    try o.props.put("done", .{ .bool = false });
    return page.promiseResolved(.{ .obj = o });
}
fn fileReaderCtorNative(e: *js.Engine, func: *js.Object, this: js.Value, _: []const js.Value) !js.Value {
    var o: *js.Object = undefined;
    if (this == .obj and this.obj.kind_tag.len == 0) {
        o = this.obj;
    } else {
        o = try e.makeObject(ctorPrototypePub(func) orelse e.obj_proto);
    }
    o.kind_tag = "FileReader";
    try o.props.put("result", .null);
    try o.props.put("readyState", .{ .num = 0 });
    try o.props.put("error", .null);
    try o.props.put("onload", .null);
    try o.props.put("onerror", .null);
    try o.props.put("onabort", .null);
    try o.props.put("onloadstart", .null);
    try o.props.put("onloadend", .null);
    try o.props.put("onprogress", .null);
    try o.props.put("readAsText", .{ .obj = try e.makeNative("readAsText", 1, fileReaderMethod) });
    try o.props.put("readAsArrayBuffer", .{ .obj = try e.makeNative("readAsArrayBuffer", 1, fileReaderMethod) });
    try o.props.put("readAsDataURL", .{ .obj = try e.makeNative("readAsDataURL", 1, fileReaderMethod) });
    try o.props.put("readAsBinaryString", .{ .obj = try e.makeNative("readAsBinaryString", 1, fileReaderMethod) });
    try o.props.put("abort", .{ .obj = try e.makeNative("abort", 0, fileReaderMethod) });
    try o.props.put("addEventListener", .{ .obj = try e.makeNative("addEventListener", 2, noopPageNative) });
    try o.props.put("removeEventListener", .{ .obj = try e.makeNative("removeEventListener", 2, noopPageNative) });
    return .{ .obj = o };
}
fn fireFileReader(page: *Page, e: *js.Engine, obj: *js.Object, type_name: []const u8) void {
    const handler_name = std.fmt.allocPrint(page.alloc, "on{s}", .{type_name}) catch return;
    const hv = js.getProperty(e, .{ .obj = obj }, handler_name) catch return;
    if (hv == .obj and hv.obj.func != null) {
        const ev = page.makeEvent(type_name, false) catch .undefined;
        if (ev == .obj) ev.obj.props.put("target", .{ .obj = obj }) catch {};
        _ = js.callValue(e, hv, .{ .obj = obj }, &.{ev}) catch |err| page.reportScriptError(err);
    }
}
fn fileReaderMethod(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const name = func.func.?.name;
    const page = active_page orelse return .undefined;
    page.activate();
    if (this != .obj) return .undefined;
    const obj = this.obj;
    if (std.mem.eql(u8, name, "abort")) {
        try obj.props.put("readyState", .{ .num = 2 });
        try obj.props.put("result", .null);
        fireFileReader(page, e, obj, "abort");
        fireFileReader(page, e, obj, "loadend");
        return .undefined;
    }
    const blob_val = argOr(args, 0);
    var body_str: []const u8 = "";
    var type_str: []const u8 = "";
    if (blob_val == .obj) {
        if (blob_val.obj.props.get("__body")) |b| body_str = try js.toStringE(e, b);
        if (blob_val.obj.props.get("type")) |t| type_str = try js.toStringE(e, t);
    } else {
        body_str = try js.toStringE(e, blob_val);
    }
    try obj.props.put("readyState", .{ .num = 2 });
    fireFileReader(page, e, obj, "loadstart");
    if (std.mem.eql(u8, name, "readAsText") or std.mem.eql(u8, name, "readAsBinaryString")) {
        try obj.props.put("result", .{ .str = body_str });
    } else if (std.mem.eql(u8, name, "readAsArrayBuffer")) {
        var items: std.ArrayList(js.Value) = .empty;
        defer items.deinit(page.alloc);
        for (body_str) |b| try items.append(page.alloc, .{ .num = @floatFromInt(b) });
        const arr = try e.makeArray(items.items);
        arr.kind_tag = "ArrayBuffer";
        try obj.props.put("result", .{ .obj = arr });
    } else if (std.mem.eql(u8, name, "readAsDataURL")) {
        const encoded = try b64Encode(page.alloc, body_str);
        const mime = if (type_str.len > 0) type_str else "application/octet-stream";
        try obj.props.put("result", .{ .str = try std.mem.concat(page.alloc, u8, &.{ "data:", mime, ";base64,", encoded }) });
    }
    fireFileReader(page, e, obj, "load");
    fireFileReader(page, e, obj, "loadend");
    return .undefined;
}
fn domParserCtorNative(e: *js.Engine, func: *js.Object, this: js.Value, _: []const js.Value) !js.Value {
    var o: *js.Object = undefined;
    if (this == .obj and this.obj.kind_tag.len == 0) {
        o = this.obj;
    } else {
        o = try e.makeObject(ctorPrototypePub(func) orelse e.obj_proto);
    }
    o.kind_tag = "DOMParser";
    try o.props.put("parseFromString", .{ .obj = try e.makeNative("parseFromString", 2, domParserMethod) });
    return .{ .obj = o };
}
fn domParserMethod(e: *js.Engine, _: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .undefined;
    const html = try js.toStringE(e, argOr(args, 0));
    const doc = try dom.parse(page.alloc, html);
    return page.wrapNode(doc);
}
fn xmlSerializerCtorNative(e: *js.Engine, func: *js.Object, this: js.Value, _: []const js.Value) !js.Value {
    var o: *js.Object = undefined;
    if (this == .obj and this.obj.kind_tag.len == 0) {
        o = this.obj;
    } else {
        o = try e.makeObject(ctorPrototypePub(func) orelse e.obj_proto);
    }
    o.kind_tag = "XMLSerializer";
    try o.props.put("serializeToString", .{ .obj = try e.makeNative("serializeToString", 1, xmlSerializerMethod) });
    return .{ .obj = o };
}
fn xmlSerializerMethod(e: *js.Engine, _: *js.Object, _: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .{ .str = "" };
    const node = nodeOfValue(argOr(args, 0)) orelse return .{ .str = try js.toStringE(e, argOr(args, 0)) };
    return .{ .str = try dom.outerHtml(page.alloc, node) };
}
fn abortSignalObject(e: *js.Engine) !js.Value {
    const sig = try e.makeObject(e.obj_proto);
    sig.kind_tag = "AbortSignal";
    try sig.props.put("aborted", .{ .bool = false });
    try sig.props.put("reason", .undefined);
    try sig.props.put("throwIfAborted", .{ .obj = try e.makeNative("throwIfAborted", 0, abortSignalMethod) });
    try sig.props.put("addEventListener", .{ .obj = try e.makeNative("addEventListener", 2, abortSignalMethod) });
    try sig.props.put("removeEventListener", .{ .obj = try e.makeNative("removeEventListener", 2, abortSignalMethod) });
    try sig.props.put("onabort", .null);
    const l = try e.alloc.create(std.ArrayList(js.Value));
    l.* = .empty;
    sig.list = l;
    return .{ .obj = sig };
}
fn abortSignalCtorNative(e: *js.Engine, func: *js.Object, this: js.Value, _: []const js.Value) !js.Value {
    _ = func;
    if (this == .obj and this.obj.kind_tag.len == 0) {
        const sig = try abortSignalObject(e);
        if (sig == .obj) {
            this.obj.kind_tag = "AbortSignal";
            this.obj.props = sig.obj.props;
            this.obj.list = sig.obj.list;
            this.obj.proto = sig.obj.proto;
        }
        return this;
    }
    return abortSignalObject(e);
}
fn abortSignalMethod(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const name = func.func.?.name;
    if (this != .obj) return .undefined;
    if (std.mem.eql(u8, name, "throwIfAborted")) {
        const aborted = try js.getProperty(e, this, "aborted");
        if (aborted == .bool and aborted.bool) {
            const reason = try js.getProperty(e, this, "reason");
            e.throw_value = reason;
            return error.Throw;
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "addEventListener")) {
        const page = active_page orelse return .undefined;
        const list = this.obj.list orelse return .undefined;
        try list.append(page.alloc, .{ .str = try js.toStringE(e, argOr(args, 0)) });
        try list.append(page.alloc, argOr(args, 1));
        return .undefined;
    }
    return .undefined;
}
fn abortControllerCtorNative(e: *js.Engine, func: *js.Object, this: js.Value, _: []const js.Value) !js.Value {
    var o: *js.Object = undefined;
    if (this == .obj and this.obj.kind_tag.len == 0) {
        o = this.obj;
    } else {
        o = try e.makeObject(ctorPrototypePub(func) orelse e.obj_proto);
    }
    o.kind_tag = "AbortController";
    const sig = try abortSignalObject(e);
    try o.props.put("signal", sig);
    try o.props.put("abort", .{ .obj = try e.makeNative("abort", 1, abortMethod) });
    return .{ .obj = o };
}
fn abortMethod(e: *js.Engine, _: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .undefined;
    if (this != .obj) return .undefined;
    const sig_val = try js.getProperty(e, this, "signal");
    if (sig_val != .obj) return .undefined;
    try sig_val.obj.props.put("aborted", .{ .bool = true });
    const reason = argOr(args, 0);
    if (reason != .undefined) {
        try sig_val.obj.props.put("reason", reason);
    } else {
        const err_obj = makePageError(e, "AbortError", "The operation was aborted");
        try sig_val.obj.props.put("reason", err_obj);
    }
    const onabort = try js.getProperty(e, sig_val, "onabort");
    if (onabort == .obj and onabort.obj.func != null) {
        const ev = try page.makeEvent("abort", false);
        _ = js.callValue(e, onabort, sig_val, &.{ev}) catch |err| page.reportScriptError(err);
    }
    if (sig_val.obj.list) |list| {
        var i: usize = 0;
        while (i + 1 < list.items.len) : (i += 2) {
            const tn = try js.toStringE(e, list.items[i]);
            if (std.mem.eql(u8, tn, "abort") and list.items[i + 1] == .obj and list.items[i + 1].obj.func != null) {
                const ev = try page.makeEvent("abort", false);
                _ = js.callValue(e, list.items[i + 1], sig_val, &.{ev}) catch |err| page.reportScriptError(err);
            }
        }
    }
    return .undefined;
}
fn eventSourceCtorNative(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    var o: *js.Object = undefined;
    if (this == .obj and this.obj.kind_tag.len == 0) {
        o = this.obj;
    } else {
        o = try e.makeObject(ctorPrototypePub(func) orelse e.obj_proto);
    }
    o.kind_tag = "EventSource";
    try o.props.put("url", .{ .str = try js.toStringE(e, argOr(args, 0)) });
    try o.props.put("readyState", .{ .num = 0 });
    try o.props.put("withCredentials", .{ .bool = false });
    try o.props.put("onopen", .null);
    try o.props.put("onmessage", .null);
    try o.props.put("onerror", .null);
    try o.props.put("close", .{ .obj = try e.makeNative("close", 0, noopPageNative) });
    try o.props.put("addEventListener", .{ .obj = try e.makeNative("addEventListener", 2, noopPageNative) });
    try o.props.put("removeEventListener", .{ .obj = try e.makeNative("removeEventListener", 2, noopPageNative) });
    try o.props.put("dispatchEvent", .{ .obj = try e.makeNative("dispatchEvent", 1, noopPageNative) });
    return .{ .obj = o };
}
fn webSocketCtorNative(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) js.Error!js.Value {
    var o: *js.Object = undefined;
    if (this == .obj and this.obj.kind_tag.len == 0) {
        o = this.obj;
    } else {
        o = try e.makeObject(ctorPrototypePub(func) orelse e.obj_proto);
    }
    o.kind_tag = "WebSocket";
    const page = active_page orelse {
        try o.props.put("url", .{ .str = try js.toStringE(e, argOr(args, 0)) });
        try o.props.put("readyState", .{ .num = 3 });
        try o.props.put("binaryType", .{ .str = "blob" });
        try o.props.put("bufferedAmount", .{ .num = 0 });
        try o.props.put("extensions", .{ .str = "" });
        try o.props.put("protocol", .{ .str = "" });
        try o.props.put("onopen", .null);
        try o.props.put("onclose", .null);
        try o.props.put("onerror", .null);
        try o.props.put("onmessage", .null);
        try o.props.put("send", .{ .obj = try e.makeNative("send", 1, webSocketMethod) });
        try o.props.put("close", .{ .obj = try e.makeNative("close", 2, webSocketMethod) });
        try o.props.put("addEventListener", .{ .obj = try e.makeNative("addEventListener", 2, webSocketMethod) });
        try o.props.put("removeEventListener", .{ .obj = try e.makeNative("removeEventListener", 2, webSocketMethod) });
        try o.props.put("dispatchEvent", .{ .obj = try e.makeNative("dispatchEvent", 1, webSocketMethod) });
        return .{ .obj = o };
    };
    page.activate();
    const url_str = try js.toStringE(e, argOr(args, 0));
    const parts = splitUrl(url_str);
    const is_wss = std.mem.eql(u8, parts.scheme, "wss");
    if (!std.mem.eql(u8, parts.scheme, "ws") and !is_wss) return e.typeError("Invalid WebSocket URL");
    const default_port: u16 = if (is_wss) 443 else 80;
    const port: u16 = if (parts.port) |ps| std.fmt.parseInt(u16, ps, 10) catch default_port else default_port;
    const state = try e.makeObject(e.obj_proto);
    state.kind_tag = "WsState";
    const listeners_arr = try e.makeArray(&.{});
    try state.props.put("__listeners", .{ .obj = listeners_arr });
    try o.props.put("__state", .{ .obj = state });
    try o.props.put("url", .{ .str = url_str });
    try o.props.put("readyState", .{ .num = 0 });
    try o.props.put("binaryType", .{ .str = "blob" });
    try o.props.put("bufferedAmount", .{ .num = 0 });
    try o.props.put("extensions", .{ .str = "" });
    try o.props.put("protocol", .{ .str = "" });
    try o.props.put("onopen", .null);
    try o.props.put("onclose", .null);
    try o.props.put("onerror", .null);
    try o.props.put("onmessage", .null);
    try o.props.put("send", .{ .obj = try e.makeNative("send", 1, webSocketMethod) });
    try o.props.put("close", .{ .obj = try e.makeNative("close", 2, webSocketMethod) });
    try o.props.put("addEventListener", .{ .obj = try e.makeNative("addEventListener", 2, webSocketMethod) });
    try o.props.put("removeEventListener", .{ .obj = try e.makeNative("removeEventListener", 2, webSocketMethod) });
    try o.props.put("dispatchEvent", .{ .obj = try e.makeNative("dispatchEvent", 1, webSocketMethod) });
    var protos: std.ArrayList(u8) = .empty;
    defer protos.deinit(page.alloc);
    if (args.len > 1) {
        const p2 = args[1];
        if (p2 == .str and p2.str.len > 0) {
            try protos.appendSlice(page.alloc, p2.str);
        } else if (p2 == .obj and p2.obj.items != null) {
            for (p2.obj.items.?.items) |it| {
                if (protos.items.len > 0) try protos.appendSlice(page.alloc, ", ");
                try protos.appendSlice(page.alloc, try js.toStringE(e, it));
            }
        }
    }
    const origin = try std.fmt.allocPrint(page.alloc, "{s}://{s}{s}", .{ parts.scheme, parts.host, if (parts.port) |ps| try std.fmt.allocPrint(page.alloc, ":{s}", .{ps}) else "" });
    const conn = try page.alloc.create(WsConn);
    const fail = struct {
        fn f(pg: *Page, cn: *WsConn) !void {
            cn.error_pending = true;
            cn.reader_closed = true;
            cn.obj.props.put("readyState", .{ .num = 2 }) catch {};
            try pg.websockets.append(pg.alloc, cn);
        }
    }.f;
    const stream = tcpConnect(page.ctx, parts.host, port) catch {
        conn.* = .{
            .page = page,
            .obj = o,
            .origin = origin,
            .stream = undefined,
            .tcp_reader = undefined,
            .tcp_writer = undefined,
            .reader = undefined,
            .writer = undefined,
            .has_stream = false,
        };
        try fail(page, conn);
        return .{ .obj = o };
    };
    const read_buf = try page.alloc.alloc(u8, 65536);
    const write_buf = try page.alloc.alloc(u8, 65536);
    var tcp_reader = stream.reader(page.ctx.io, read_buf);
    var tcp_writer = stream.writer(page.ctx.io, write_buf);
    conn.* = .{
        .page = page,
        .obj = o,
        .origin = origin,
        .stream = stream,
        .tcp_reader = tcp_reader,
        .tcp_writer = tcp_writer,
        .reader = undefined,
        .writer = undefined,
    };
    conn.reader = &conn.tcp_reader.interface;
    conn.writer = &conn.tcp_writer.interface;
    if (is_wss) {
        page.ctx.ensureCa() catch {
            stream.socket.close(page.ctx.io);
            try fail(page, conn);
            return .{ .obj = o };
        };
        var entropy: [tls_client.Client.Options.entropy_len]u8 = undefined;
        std.Io.random(page.ctx.io, &entropy);
        const tls_read = try page.alloc.alloc(u8, 32768);
        const tls_write = try page.alloc.alloc(u8, 32768);
        var alert_val: std.crypto.tls.Alert = undefined;
        var prof_use = tls_client.Profile.sleepycat;
        prof_use.alpn = &.{"http/1.1"};
        const tls_c = try page.alloc.create(tls_client.Client);
        tls_c.* = tls_client.Client.init(&tcp_reader.interface, &tcp_writer.interface, .{
            .host = .{ .explicit = parts.host },
            .ca = .{ .bundle = .{ .gpa = page.alloc, .io = page.ctx.io, .lock = &page.ctx.ca_lock, .bundle = &page.ctx.ca_bundle } },
            .write_buffer = tls_write,
            .read_buffer = tls_read,
            .entropy = &entropy,
            .realtime_now = std.Io.Clock.real.now(page.ctx.io),
            .profile = prof_use,
            .allow_truncation_attacks = true,
            .alert = &alert_val,
        }) catch {
            stream.socket.close(page.ctx.io);
            try fail(page, conn);
            return .{ .obj = o };
        };
        if (std.mem.eql(u8, tls_c.negotiated_alpn orelse "", "h2")) {
            stream.socket.close(page.ctx.io);
            try fail(page, conn);
            return .{ .obj = o };
        }
        conn.tls = tls_c;
        conn.reader = &tls_c.reader;
        conn.writer = &tls_c.writer;
    }
    var key_bytes: [16]u8 = undefined;
    std.Io.random(page.ctx.io, &key_bytes);
    const key_b64 = try b64Encode(page.alloc, &key_bytes);
    const path_q = blk: {
        var aw: std.Io.Writer.Allocating = .init(page.alloc);
        try aw.writer.writeAll(if (parts.path.len == 0) "/" else parts.path);
        if (parts.query) |q| {
            try aw.writer.writeByte('?');
            try aw.writer.writeAll(q);
        }
        break :blk try aw.toOwnedSlice();
    };
    const authority = if (parts.port) |pt| try std.fmt.allocPrint(page.alloc, "{s}:{s}", .{ parts.host, pt }) else parts.host;
    {
        var req: std.Io.Writer.Allocating = .init(page.alloc);
        defer req.deinit();
        try req.writer.print("GET {s} HTTP/1.1\r\nHost: {s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n", .{ path_q, authority, key_b64 });
        if (protos.items.len > 0) try req.writer.print("Sec-WebSocket-Protocol: {s}\r\n", .{protos.items});
        const po = splitUrl(page.url);
        if (std.mem.eql(u8, po.scheme, "http") or std.mem.eql(u8, po.scheme, "https")) {
            try req.writer.print("Origin: {s}://{s}\r\n", .{ po.scheme, po.host });
        }
        try req.writer.writeAll("\r\n");
        conn.writer.writeAll(req.writer.buffered()) catch {
            stream.socket.close(page.ctx.io);
            try fail(page, conn);
            return .{ .obj = o };
        };
        conn.writer.flush() catch {
            stream.socket.close(page.ctx.io);
            try fail(page, conn);
            return .{ .obj = o };
        };
    }
    const status_line = readLineAlloc(conn.reader, page.alloc, 8192) catch {
        stream.socket.close(page.ctx.io);
        try fail(page, conn);
        return .{ .obj = o };
    };
    if (status_line.len == 0 or !std.mem.containsAtLeast(u8, status_line, 1, " 101")) {
        stream.socket.close(page.ctx.io);
        try fail(page, conn);
        return .{ .obj = o };
    }
    var accept_hdr: ?[]const u8 = null;
    var proto_hdr: ?[]const u8 = null;
    while (true) {
        const line = readLineAlloc(conn.reader, page.alloc, 8192) catch break;
        if (line.len <= 2) break;
        const trimmed = std.mem.trim(u8, line, "\r\n");
        if (std.ascii.startsWithIgnoreCase(trimmed, "sec-websocket-accept:")) {
            accept_hdr = std.mem.trim(u8, trimmed[21..], " \t");
        } else if (std.ascii.startsWithIgnoreCase(trimmed, "sec-websocket-protocol:")) {
            proto_hdr = std.mem.trim(u8, trimmed[23..], " \t");
        }
    }
    if (proto_hdr) |ph| try o.props.put("protocol", .{ .str = ph });
    if (accept_hdr) |ah| {
        var hash_in: std.ArrayList(u8) = .empty;
        defer hash_in.deinit(page.alloc);
        try hash_in.appendSlice(page.alloc, key_b64);
        try hash_in.appendSlice(page.alloc, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(hash_in.items, &digest, .{});
        const expect = try b64Encode(page.alloc, &digest);
        if (!std.mem.eql(u8, std.mem.trim(u8, ah, " \t"), expect)) {
            stream.socket.close(page.ctx.io);
            try fail(page, conn);
            return .{ .obj = o };
        }
    }
    conn.thread = std.Thread.spawn(.{ .allocator = page.alloc }, wsReaderMain, .{conn}) catch {
        stream.socket.close(page.ctx.io);
        try fail(page, conn);
        return .{ .obj = o };
    };
    try page.websockets.append(page.alloc, conn);
    return .{ .obj = o };
}
fn webSocketMethod(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) js.Error!js.Value {
    const name = func.func.?.name;
    const page = active_page orelse return .undefined;
    page.activate();
    if (this != .obj) return e.typeError("WebSocket method called on non-object");
    const obj = this.obj;
    if (std.mem.eql(u8, name, "addEventListener")) {
        if (obj.props.get("__state")) |sv| {
            if (sv == .obj) {
                if (sv.obj.props.get("__listeners")) |lv| {
                    if (lv == .obj and lv.obj.items != null) {
                        const list = lv.obj.items.?;
                        try list.append(page.alloc, .{ .str = try js.toStringE(e, argOr(args, 0)) });
                        try list.append(page.alloc, argOr(args, 1));
                    }
                }
            }
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "removeEventListener") or std.mem.eql(u8, name, "dispatchEvent")) return .undefined;
    const conn = page.wsConnFor(obj) orelse return .undefined;
    if (std.mem.eql(u8, name, "send")) {
        const rs = obj.props.get("readyState") orelse js.Value{ .num = 3 };
        if (rs != .num or rs.num != 1) return e.typeError("WebSocket is not open");
        const data = argOr(args, 0);
        if (data == .str) {
            wsWriteFrame(conn, 1, data.str) catch return e.typeError("WebSocket send failed");
        } else {
            const bytes = (try bodyBytesFromValue(page, e, data)) orelse "";
            wsWriteFrame(conn, 2, bytes) catch return e.typeError("WebSocket send failed");
        }
        return .undefined;
    }
    if (std.mem.eql(u8, name, "close")) {
        const rs = obj.props.get("readyState") orelse js.Value{ .num = 3 };
        if (rs == .num and rs.num == 3) return .undefined;
        var code: u16 = 1000;
        if (args.len > 0 and args[0] == .num) code = @intFromFloat(@max(0, @min(4999, args[0].num)));
        const reason = if (args.len > 1) try js.toStringE(e, args[1]) else "";
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(page.alloc);
        var cb: [2]u8 = undefined;
        std.mem.writeInt(u16, &cb, code, .big);
        try payload.appendSlice(page.alloc, &cb);
        try payload.appendSlice(page.alloc, reason[0..@min(reason.len, 123)]);
        wsWriteFrame(conn, 8, payload.items) catch {};
        conn.queue_lock.lock(conn.page.ctx.io) catch {};
        conn.close_code = code;
        conn.close_reason = reason;
        conn.queue_lock.unlock(conn.page.ctx.io);
        try obj.props.put("readyState", .{ .num = 2 });
        if (conn.has_stream) conn.stream.shutdown(page.ctx.io, .both) catch {};
        return .undefined;
    }
    return .undefined;
}
fn fileCtorNative(e: *js.Engine, func: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const page = active_page orelse return .{ .obj = try e.makeObject(e.obj_proto) };
    const body = try bodyBytesFromValue(page, e, argOr(args, 0)) orelse "";
    var type_str: []const u8 = "";
    if (args.len > 2 and args[2] == .obj) {
        const tv = try js.getProperty(e, args[2], "type");
        if (tv == .str) type_str = tv.str;
    }
    const v = try page.makeBlob(body, type_str);
    if (v == .obj) {
        v.obj.kind_tag = "File";
        v.obj.proto = ctorPrototypePub(func) orelse e.obj_proto;
        try v.obj.props.put("name", .{ .str = try js.toStringE(e, argOr(args, 1)) });
        try v.obj.props.put("lastModified", .{ .num = e.nowMs() });
        if (this == .obj and this.obj.kind_tag.len == 0) {
            this.obj.kind_tag = "File";
            this.obj.proto = v.obj.proto;
            this.obj.props = v.obj.props;
            return this;
        }
    }
    return v;
}
fn domRectCtorNative(e: *js.Engine, _: *js.Object, this: js.Value, args: []const js.Value) !js.Value {
    const x = if (args.len > 0) try js.toNumber(e, args[0]) else 0;
    const y = if (args.len > 1) try js.toNumber(e, args[1]) else 0;
    const wdt = if (args.len > 2) try js.toNumber(e, args[2]) else 0;
    const hgt = if (args.len > 3) try js.toNumber(e, args[3]) else 0;
    if (this == .obj and this.obj.kind_tag.len == 0) {
        try this.obj.props.put("x", .{ .num = x });
        try this.obj.props.put("y", .{ .num = y });
        try this.obj.props.put("width", .{ .num = wdt });
        try this.obj.props.put("height", .{ .num = hgt });
        try this.obj.props.put("top", .{ .num = y });
        try this.obj.props.put("right", .{ .num = x + wdt });
        try this.obj.props.put("bottom", .{ .num = y + hgt });
        try this.obj.props.put("left", .{ .num = x });
        return this;
    }
    return makeRect(e, x, y, wdt, hgt);
}

test "script mutates DOM and storage persists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    var ctx = try Context.init(a, io);
    var pg = try Page.init(a, &ctx, "http://example.test/");
    try pg.loadHtml("<title>old</title><div id=app>hi</div><script>document.title='new'; const d=document.createElement('p'); d.textContent='added'; d.className='x'; document.getElementById('app').appendChild(d); localStorage.setItem('k','v1');</script>", "http://example.test/");
    const doc = pg.doc.?;
    const title_node = findFirst(doc, "title").?;
    try std.testing.expectEqualStrings("new", try title_node.textContent(a));
    const added = try pg.query("div#app > p.x");
    try std.testing.expect(added != null);
    try std.testing.expectEqualStrings("added", try added.?.textContent(a));
    var pg2 = try Page.init(a, &ctx, "http://example.test/");
    try pg2.loadHtml("<script>document.title = localStorage.getItem('k');</script>", "http://example.test/");
    const t2 = findFirst(pg2.doc.?, "title");
    try std.testing.expect(t2 != null);
    try std.testing.expectEqualStrings("v1", try t2.?.textContent(a));
}

test "timers and click events" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    var ctx = try Context.init(a, io);
    var pg = try Page.init(a, &ctx, "http://example.test/");
    try pg.loadHtml("<button id=b>go</button><div id=out></div><script>let n=0; document.getElementById('b').addEventListener('click',()=>{n++;document.getElementById('out').textContent='clicked'+n}); setTimeout(()=>{document.getElementById('out').dataset.state='timed'}, 1);</script>", "http://example.test/");
    const btn = (try pg.query("#b")).?;
    pg.clickNode(btn);
    try std.testing.expectEqualStrings("clicked1", try (try pg.query("#out")).?.textContent(a));
    try std.testing.expectEqualStrings("timed", (try pg.query("#out")).?.getAttr("data-state") orelse "");
}

test "fetch hook serves goto" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    var ctx = try Context.init(a, io);
    var pg = try Page.init(a, &ctx, "about:blank");
    const Fixture = struct {
        fn fetch(_ctx: *anyopaque, c: *Context, url: []const u8, _: []const u8, _: []const Header, _: ?[]const u8) !Response {
            _ = _ctx;
            return .{
                .status = 200,
                .url = try c.alloc.dupe(u8, url),
                .body = "<title>fixture</title><script>fetch('/api').then(r=>r.text()).then(t=>{document.title=t})</script>",
                .headers = &.{},
            };
        }
    };
    const ApiFixture = struct {
        fn fetch(_ctx: *anyopaque, c: *Context, url: []const u8, _: []const u8, _: []const Header, _: ?[]const u8) !Response {
            _ = _ctx;
            if (std.mem.endsWith(u8, url, "/api")) {
                return .{ .status = 200, .url = try c.alloc.dupe(u8, url), .body = "from-api", .headers = &.{.{ .name = "content-type", .value = "text/plain" }} };
            }
            return .{ .status = 200, .url = try c.alloc.dupe(u8, url), .body = "<title>fixture</title><script>fetch('/api').then(r=>r.text()).then(t=>{document.title=t})</script>", .headers = &.{} };
        }
    };
    _ = Fixture;
    pg.fetch_hook = ApiFixture.fetch;
    pg.fetch_hook_ctx = undefined;
    try pg.goto("http://fixture.test/");
    const t = findFirst(pg.doc.?, "title").?;
    try std.testing.expectEqualStrings("from-api", try t.textContent(a));
}
test "wasm module from JS" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    var ctx = try Context.init(a, io);
    var pg = try Page.init(a, &ctx, "http://example.test/");
    try pg.loadHtml("<title>w</title>", "http://example.test/");
    const bytes = [_]u8{ 0, 97, 115, 109, 1, 0, 0, 0, 1, 7, 1, 96, 2, 127, 127, 1, 127, 3, 2, 1, 0, 7, 7, 1, 3, 97, 100, 100, 0, 0, 10, 9, 1, 7, 0, 32, 0, 32, 1, 106, 11 };
    var arr_items: std.ArrayList(js.Value) = .empty;
    defer arr_items.deinit(a);
    for (bytes) |b| try arr_items.append(a, .{ .num = @floatFromInt(b) });
    const e = try pg.ensureEngine();
    const arr = try e.makeArray(arr_items.items);
    try js.setProperty(e, .{ .obj = e.global }, "__wasm_bytes", .{ .obj = arr });
    const v = try pg.eval("(() => { const i = new WebAssembly.Instance(new WebAssembly.Module(new Uint8Array(__wasm_bytes))); return i.exports.add(20, 22); })()");
    try std.testing.expectEqual(@as(f64, 42), v.num);
    const v2 = try pg.eval("WebAssembly.validate(new Uint8Array(__wasm_bytes))");
    try std.testing.expectEqual(true, v2.bool);
}





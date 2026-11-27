//! Minimal HTTP/1.1 server for the helper protocol.
//!
//! Deliberately small: one connection at a time, `Connection: close`, no
//! chunked bodies, no keep-alive. The client is a single webview on the same
//! machine, so a full HTTP stack would only add attack surface.
//!
//! Sockets go through `std.c` rather than `std.Io.net`: on macOS 14 x86_64 the
//! `Io.net` write path reported a successful send while `curl`, `node` and
//! WKWebView received nothing. The raw libc calls work with every client.

const std = @import("std");
const http = @import("http.zig");
const jsonw = @import("jsonw.zig");
const ops = @import("ops.zig");
const protocol = @import("protocol.zig");
const sys = @import("sys.zig");

pub const Context = struct {
    alloc: std.mem.Allocator,
    token: []const u8,
    port: u16,
    started_ms: i64,
    body: []u8,
    response: jsonw.Buf,
};

pub const Listener = struct {
    fd: std.c.fd_t,
    bound_port: u16,

    /// Ephemeral port assigned by the kernel when the requested port was 0.
    pub fn port(self: *const Listener) u16 {
        return self.bound_port;
    }

    pub fn close(self: *Listener) void {
        _ = std.c.close(self.fd);
    }
};

fn makeSockAddr(port: u16) std.c.sockaddr.in {
    var address: std.c.sockaddr.in = std.mem.zeroes(std.c.sockaddr.in);
    if (@hasField(std.c.sockaddr.in, "len")) {
        address.len = @sizeOf(std.c.sockaddr.in);
    }
    address.family = std.c.AF.INET;
    address.port = std.mem.nativeToBig(u16, port);
    address.addr = std.mem.nativeToBig(u32, 0x7f000001);
    return address;
}

pub fn listen(port: u16) !Listener {
    const fd = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = std.c.close(fd);

    const enable: c_int = 1;
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.REUSEADDR, &enable, @sizeOf(c_int));

    var address = makeSockAddr(port);
    if (std.c.bind(fd, @ptrCast(&address), @sizeOf(std.c.sockaddr.in)) != 0) {
        return error.BindFailed;
    }
    if (std.c.listen(fd, 64) != 0) return error.ListenFailed;

    var bound: std.c.sockaddr.in = std.mem.zeroes(std.c.sockaddr.in);
    var bound_len: std.c.socklen_t = @sizeOf(std.c.sockaddr.in);
    if (std.c.getsockname(fd, @ptrCast(&bound), &bound_len) != 0) {
        return error.SocketFailed;
    }

    return .{ .fd = fd, .bound_port = std.mem.bigToNative(u16, bound.port) };
}

/// Milliseconds since the last request, updated cooperatively. The idle
/// watchdog in `main` reads it from another thread.
var last_activity_ms: std.atomic.Value(i64) = .init(0);

pub fn touch() void {
    last_activity_ms.store(sys.nowMs(), .monotonic);
}

pub fn idleMs() i64 {
    return sys.nowMs() - last_activity_ms.load(.monotonic);
}

/// Serves until `shutdown` is requested or the process is stopped by the idle
/// watchdog.
pub fn serve(ctx: *Context, listener: *Listener) !void {
    touch();

    while (true) {
        var peer: std.c.sockaddr.storage = undefined;
        var peer_len: std.c.socklen_t = @sizeOf(std.c.sockaddr.storage);
        const client = std.c.accept(listener.fd, @ptrCast(&peer), &peer_len);
        if (client < 0) continue;

        const shutdown = handleConnection(ctx, client);
        _ = std.c.close(client);

        touch();
        if (shutdown) return;
    }
}

fn handleConnection(ctx: *Context, fd: std.c.fd_t) bool {
    setClientOptions(fd);

    var head: [protocol.max_head_bytes + 4]u8 = undefined;
    var filled: usize = 0;

    while (filled < head.len) {
        const n = std.c.recv(fd, head[filled..].ptr, head[filled..].len, 0);
        if (n <= 0) return false;
        filled += @intCast(n);

        if (http.headEnd(head[0..filled])) |head_len| {
            return route(ctx, fd, head[0..filled], head_len);
        }
    }

    sendJson(fd, 431, "Request Header Fields Too Large", "{\"ok\":false,\"error\":{\"code\":\"too_large\",\"message\":\"request head\"}}", null);
    return false;
}

fn route(ctx: *Context, fd: std.c.fd_t, raw: []const u8, head_len: usize) bool {
    const head = http.parseHead(raw[0..head_len]) catch {
        sendJson(fd, 400, "Bad Request", "{\"ok\":false,\"error\":{\"code\":\"bad_request\",\"message\":\"malformed request\"}}", null);
        return false;
    };

    // Read the body before any check that may answer early: bytes that arrived
    // together with the head are already in `raw`, and closing a socket with
    // unread data makes macOS send RST, which can discard the response.
    var body_len: usize = 0;
    if (head.content_length > 0) {
        if (head.content_length > ctx.body.len) {
            sendJson(fd, 413, "Payload Too Large", "{\"ok\":false,\"error\":{\"code\":\"too_large\",\"message\":\"body\"}}", head.origin);
            return false;
        }
        if (!readBody(fd, raw[head_len..], ctx.body, head.content_length)) {
            sendJson(fd, 400, "Bad Request", "{\"ok\":false,\"error\":{\"code\":\"bad_request\",\"message\":\"incomplete body\"}}", head.origin);
            return false;
        }
        body_len = head.content_length;
    }

    if (!hostAllowed(head.host, ctx.port)) {
        sendJson(fd, 403, "Forbidden", "{\"ok\":false,\"error\":{\"code\":\"forbidden\",\"message\":\"unexpected host\"}}", null);
        return false;
    }

    if (!originAllowed(head.origin)) {
        sendJson(fd, 403, "Forbidden", "{\"ok\":false,\"error\":{\"code\":\"forbidden\",\"message\":\"unexpected origin\"}}", null);
        return false;
    }

    if (std.mem.eql(u8, head.method, "OPTIONS")) {
        sendPreflight(fd, head.origin);
        return false;
    }

    if (std.mem.eql(u8, head.method, "GET") and std.mem.eql(u8, head.target, "/v1/health")) {
        ctx.response.reset();
        ctx.response.ok();
        ctx.response.raw("{\"version\":");
        ctx.response.str(protocol.version);
        ctx.response.raw(",\"protocol\":");
        ctx.response.int(protocol.protocol);
        ctx.response.raw(",\"port\":");
        ctx.response.int(ctx.port);
        ctx.response.raw(",\"pid\":");
        ctx.response.int(sys.pid());
        ctx.response.raw(",\"uptimeMs\":");
        ctx.response.int(sys.nowMs() - ctx.started_ms);
        ctx.response.raw("}");
        ctx.response.endOk();

        sendJson(fd, 200, "OK", ctx.response.slice(), head.origin);
        return false;
    }

    if (!std.mem.eql(u8, head.method, "POST") or !std.mem.eql(u8, head.target, "/v1/op")) {
        sendJson(fd, 404, "Not Found", "{\"ok\":false,\"error\":{\"code\":\"not_found\",\"message\":\"unknown endpoint\"}}", head.origin);
        return false;
    }

    if (body_len == 0) {
        sendJson(fd, 400, "Bad Request", "{\"ok\":false,\"error\":{\"code\":\"bad_request\",\"message\":\"empty body\"}}", head.origin);
        return false;
    }

    return execute(ctx, fd, ctx.body[0..body_len], head.origin);
}

/// Reads exactly `expected` body bytes, consuming any bytes that were already
/// buffered together with the request head.
fn readBody(fd: std.c.fd_t, initial: []const u8, dest: []u8, expected: usize) bool {
    const copied = @min(initial.len, expected);
    @memcpy(dest[0..copied], initial[0..copied]);

    var filled = copied;
    while (filled < expected) {
        const n = std.c.recv(fd, dest[filled..].ptr, expected - filled, 0);
        if (n <= 0) return false;
        filled += @intCast(n);
    }

    return true;
}

fn execute(ctx: *Context, fd: std.c.fd_t, body: []const u8, origin: ?[]const u8) bool {
    // Per-request arena: parsing and directory listings are freed as soon as
    // the response is sent. A process-lifetime arena would grow with every
    // request in a long-running `brew services` install.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch {
        sendJson(fd, 400, "Bad Request", "{\"ok\":false,\"error\":{\"code\":\"bad_request\",\"message\":\"invalid json\"}}", origin);
        return false;
    };
    defer parsed.deinit();

    const object = switch (parsed.value) {
        .object => |value| value,
        else => {
            sendJson(fd, 400, "Bad Request", "{\"ok\":false,\"error\":{\"code\":\"bad_request\",\"message\":\"invalid json\"}}", origin);
            return false;
        },
    };

    const token = switch (object.get("token") orelse std.json.Value{ .null = {} }) {
        .string => |value| value,
        else => "",
    };

    if (!std.mem.eql(u8, token, ctx.token)) {
        sendJson(fd, 401, "Unauthorized", "{\"ok\":false,\"error\":{\"code\":\"unauthorized\",\"message\":\"invalid token\"}}", origin);
        return false;
    }

    const op = switch (object.get("op") orelse std.json.Value{ .null = {} }) {
        .string => |value| value,
        else => "",
    };

    if (op.len == 0) {
        sendJson(fd, 400, "Bad Request", "{\"ok\":false,\"error\":{\"code\":\"bad_request\",\"message\":\"missing op\"}}", origin);
        return false;
    }

    const args = switch (object.get("args") orelse std.json.Value{ .null = {} }) {
        .object => |value| value,
        else => null,
    };

    ctx.response.reset();
    const result = ops.dispatch(alloc, op, args, &ctx.response);

    if (ctx.response.overflow) {
        sendJson(fd, 500, "Internal Server Error", "{\"ok\":false,\"error\":{\"code\":\"too_large\",\"message\":\"response\"}}", origin);
        return result.shutdown;
    }

    sendJson(fd, 200, "OK", ctx.response.slice(), origin);
    return result.shutdown;
}

fn setClientOptions(fd: std.c.fd_t) void {
    const enable: c_int = 1;
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, &enable, @sizeOf(c_int));

    var timeout: std.c.timeval = undefined;
    if (@hasField(std.c.timeval, "sec")) {
        timeout = .{ .sec = protocol.client_timeout_s, .usec = 0 };
    } else {
        timeout = .{ .tv_sec = protocol.client_timeout_s, .tv_usec = 0 };
    }
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.RCVTIMEO, &timeout, @sizeOf(std.c.timeval));
}

fn hostAllowed(host: ?[]const u8, port: u16) bool {
    const value = host orelse return false;
    if (std.mem.eql(u8, value, "127.0.0.1")) return true;

    var buffer: [32]u8 = undefined;
    const expected = std.fmt.bufPrint(&buffer, "127.0.0.1:{d}", .{port}) catch return false;
    return std.mem.eql(u8, value, expected);
}

fn originAllowed(origin: ?[]const u8) bool {
    const value = origin orelse return true;

    // Never echo control characters back in a header.
    for (value) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }

    if (std.mem.eql(u8, value, "null")) return true;
    // Some WebKit versions report the file:// origin in full instead of `null`.
    return std.mem.startsWith(u8, value, "file://");
}

fn sendAll(fd: std.c.fd_t, bytes: []const u8) bool {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const n = std.c.send(fd, bytes[sent..].ptr, bytes.len - sent, std.c.MSG.NOSIGNAL);
        if (n <= 0) return false;
        sent += @intCast(n);
    }
    return true;
}

fn sendJson(
    fd: std.c.fd_t,
    status: u16,
    reason: []const u8,
    body: []const u8,
    origin: ?[]const u8,
) void {
    var head: [640]u8 = undefined;
    const head_text = std.fmt.bufPrint(
        &head,
        "HTTP/1.1 {d} {s}\r\n" ++
            "Content-Type: application/json; charset=utf-8\r\n" ++
            "Content-Length: {d}\r\n" ++
            "Cache-Control: no-store\r\n" ++
            "Connection: close\r\n" ++
            "Access-Control-Allow-Origin: {s}\r\n" ++
            "\r\n",
        .{ status, reason, body.len, origin orelse "null" },
    ) catch return;

    if (!sendAll(fd, head_text)) return;
    _ = sendAll(fd, body);
}

/// Answers a CORS preflight. The plugin sends simple requests only, so this is
/// a safety net for future clients rather than part of the normal flow.
fn sendPreflight(fd: std.c.fd_t, origin: ?[]const u8) void {
    var head: [640]u8 = undefined;
    const head_text = std.fmt.bufPrint(
        &head,
        "HTTP/1.1 204 No Content\r\n" ++
            "Access-Control-Allow-Origin: {s}\r\n" ++
            "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n" ++
            "Access-Control-Allow-Headers: content-type\r\n" ++
            "Access-Control-Max-Age: 600\r\n" ++
            "Content-Length: 0\r\n" ++
            "Connection: close\r\n" ++
            "\r\n",
        .{origin orelse "null"},
    ) catch return;

    _ = sendAll(fd, head_text);
}

test "rejects hosts other than loopback" {
    try std.testing.expect(hostAllowed("127.0.0.1:5000", 5000));
    try std.testing.expect(hostAllowed("127.0.0.1", 5000));
    try std.testing.expect(!hostAllowed("localhost:5000", 5000));
    try std.testing.expect(!hostAllowed("127.0.0.1:5001", 5000));
    try std.testing.expect(!hostAllowed(null, 5000));
}

test "only accepts a file:// origin" {
    try std.testing.expect(originAllowed(null));
    try std.testing.expect(originAllowed("null"));
    try std.testing.expect(originAllowed("file://"));
    try std.testing.expect(originAllowed("file:///Users/me/typora.html"));
    try std.testing.expect(!originAllowed("http://evil.example"));
    try std.testing.expect(!originAllowed("https://127.0.0.1:5000"));
}

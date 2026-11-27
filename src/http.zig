const std = @import("std");

pub const Head = struct {
    method: []const u8,
    target: []const u8,
    host: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    content_length: usize = 0,
};

pub const ParseError = error{
    MalformedRequestLine,
    MalformedHeader,
    InvalidContentLength,
    BodyTooLarge,
    UnsupportedVersion,
};

/// Returns the index just past the `\r\n\r\n` terminator, or null.
pub fn headEnd(bytes: []const u8) ?usize {
    const idx = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse return null;
    return idx + 4;
}

/// Parses the request line and the few headers the helper cares about.
///
/// Everything else is ignored: the protocol is fixed and clients are trusted
/// only after the token check, so a full header parser buys nothing.
pub fn parseHead(raw: []const u8) ParseError!Head {
    var lines = std.mem.splitSequence(u8, std.mem.trimEnd(u8, raw, "\r\n"), "\r\n");

    const request_line = lines.next() orelse return error.MalformedRequestLine;
    var parts = std.mem.splitScalar(u8, request_line, ' ');

    const method = parts.next() orelse return error.MalformedRequestLine;
    const target = parts.next() orelse return error.MalformedRequestLine;
    const version = parts.next() orelse return error.MalformedRequestLine;

    if (method.len == 0 or target.len == 0) return error.MalformedRequestLine;
    if (parts.next() != null) return error.MalformedRequestLine;
    if (!std.mem.eql(u8, version, "HTTP/1.1") and !std.mem.eql(u8, version, "HTTP/1.0")) {
        return error.UnsupportedVersion;
    }

    var head: Head = .{ .method = method, .target = target };

    while (lines.next()) |line| {
        if (line.len == 0) continue;

        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.MalformedHeader;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");

        if (std.ascii.eqlIgnoreCase(name, "host")) {
            head.host = value;
        } else if (std.ascii.eqlIgnoreCase(name, "origin")) {
            head.origin = value;
        } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            head.content_length = std.fmt.parseInt(usize, value, 10) catch
                return error.InvalidContentLength;
        }
    }

    return head;
}

test "parses the request line and relevant headers" {
    const raw =
        "POST /v1/op HTTP/1.1\r\n" ++
        "Host: 127.0.0.1:51234\r\n" ++
        "Origin: null\r\n" ++
        "Content-Length: 42\r\n" ++
        "Content-Type: text/plain\r\n";

    const head = try parseHead(raw);

    try std.testing.expectEqualStrings("POST", head.method);
    try std.testing.expectEqualStrings("/v1/op", head.target);
    try std.testing.expectEqualStrings("127.0.0.1:51234", head.host.?);
    try std.testing.expectEqualStrings("null", head.origin.?);
    try std.testing.expectEqual(@as(usize, 42), head.content_length);
}

test "rejects a malformed request line" {
    try std.testing.expectError(error.MalformedRequestLine, parseHead("GET\r\n\r\n"));
    try std.testing.expectError(error.MalformedRequestLine, parseHead("GET /a b HTTP/1.1\r\n"));
}

test "rejects http/2 preface" {
    try std.testing.expectError(error.UnsupportedVersion, parseHead("PRI * HTTP/2.0\r\n"));
}

test "finds the end of the head" {
    try std.testing.expectEqual(@as(?usize, null), headEnd("GET / HTTP/1.1\r\nHost: x\r\n"));
    try std.testing.expectEqual(@as(?usize, 27), headEnd("GET / HTTP/1.1\r\nHost: x\r\n\r\n"));
}

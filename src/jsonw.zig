const std = @import("std");

/// Tiny JSON writer over a fixed buffer.
///
/// Responses are built in a preallocated buffer so that the `Content-Length`
/// header can be sent before the body without a second allocation pass.
pub const Buf = struct {
    buf: []u8,
    len: usize = 0,
    overflow: bool = false,

    pub fn reset(self: *Buf) void {
        self.len = 0;
        self.overflow = false;
    }

    pub fn slice(self: *const Buf) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn raw(self: *Buf, text: []const u8) void {
        if (self.overflow) return;
        if (self.len + text.len > self.buf.len) {
            self.overflow = true;
            return;
        }
        @memcpy(self.buf[self.len..][0..text.len], text);
        self.len += text.len;
    }

    pub fn byte(self: *Buf, c: u8) void {
        if (self.overflow) return;
        if (self.len + 1 > self.buf.len) {
            self.overflow = true;
            return;
        }
        self.buf[self.len] = c;
        self.len += 1;
    }

    /// Writes a JSON string, escaping quotes, backslashes and control chars.
    pub fn str(self: *Buf, text: []const u8) void {
        self.byte('"');
        for (text) |c| {
            switch (c) {
                '"' => self.raw("\\\""),
                '\\' => self.raw("\\\\"),
                '\n' => self.raw("\\n"),
                '\r' => self.raw("\\r"),
                '\t' => self.raw("\\t"),
                0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => {
                    self.raw("\\u00");
                    self.hex(c);
                },
                else => self.byte(c),
            }
        }
        self.byte('"');
    }

    fn hex(self: *Buf, c: u8) void {
        const digits = "0123456789abcdef";
        self.byte(digits[c >> 4]);
        self.byte(digits[c & 0x0f]);
    }

    pub fn int(self: *Buf, value: anytype) void {
        var tmp: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&tmp, "{d}", .{value}) catch {
            self.overflow = true;
            return;
        };
        self.raw(text);
    }

    pub fn boolean(self: *Buf, value: bool) void {
        self.raw(if (value) "true" else "false");
    }

    /// Starts a success envelope: `{"ok":true,"data":`
    pub fn ok(self: *Buf) void {
        self.raw("{\"ok\":true,\"data\":");
    }

    /// Closes a success envelope.
    pub fn endOk(self: *Buf) void {
        self.raw("}");
    }

    /// Writes a complete failure envelope.
    pub fn fail(self: *Buf, code: []const u8, message: []const u8) void {
        self.reset();
        self.raw("{\"ok\":false,\"error\":{\"code\":");
        self.str(code);
        self.raw(",\"message\":");
        self.str(message);
        self.raw("}}");
    }
};

test "escapes quotes, backslashes and control characters" {
    var storage: [128]u8 = undefined;
    var out: Buf = .{ .buf = &storage };

    out.str("a\"b\\c\nd\u{0001}");

    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\\u0001\"", out.slice());
}

test "reports overflow instead of writing past the buffer" {
    var storage: [4]u8 = undefined;
    var out: Buf = .{ .buf = &storage };

    out.raw("abcdef");

    try std.testing.expect(out.overflow);
    try std.testing.expectEqual(@as(usize, 0), out.len);
}

//! Request dispatch.
//!
//! Every op is a direct filesystem operation. There is deliberately no `exec`
//! op: the helper replaces shell commands, it does not become a shell.

const std = @import("std");
const sys = @import("sys.zig");
const jsonw = @import("jsonw.zig");

pub const Result = struct {
    shutdown: bool = false,
};

/// Executes `op` and writes the response envelope into `out`.
/// Failures are reported in the envelope, not as Zig errors, so the client
/// always receives a readable code.
pub fn dispatch(alloc: std.mem.Allocator, op: []const u8, args: ?std.json.ObjectMap, out: *jsonw.Buf) Result {
    if (std.mem.eql(u8, op, "ping")) {
        out.ok();
        out.raw("{\"ts\":");
        out.int(sys.nowMs());
        out.raw("}");
        out.endOk();
        return .{};
    }

    if (std.mem.eql(u8, op, "shutdown")) {
        out.ok();
        out.raw("{}");
        out.endOk();
        return .{ .shutdown = true };
    }

    if (std.mem.eql(u8, op, "stat")) {
        return withString(arg(args, "path"), out, .stat) catch |err| fail(out, "io_error", @errorName(err));
    }

    if (std.mem.eql(u8, op, "list") or std.mem.eql(u8, op, "listDirs")) {
        return list(alloc, op, args, out) catch |err| fail(out, "io_error", @errorName(err));
    }

    if (std.mem.eql(u8, op, "mkdir")) {
        return withString(arg(args, "path"), out, .mkdir) catch |err| fail(out, "io_error", @errorName(err));
    }

    if (std.mem.eql(u8, op, "copy")) {
        return twoStrings(args, out, .copy) catch |err| fail(out, "io_error", @errorName(err));
    }

    if (std.mem.eql(u8, op, "move")) {
        return twoStrings(args, out, .move) catch |err| fail(out, "io_error", @errorName(err));
    }

    if (std.mem.eql(u8, op, "remove")) {
        return withString(arg(args, "path"), out, .remove) catch |err| fail(out, "io_error", @errorName(err));
    }

    if (std.mem.eql(u8, op, "writeText")) {
        return writeText(args, out, false) catch |err| fail(out, "io_error", @errorName(err));
    }

    if (std.mem.eql(u8, op, "appendText")) {
        return writeText(args, out, true) catch |err| fail(out, "io_error", @errorName(err));
    }

    _ = fail(out, "unsupported", op);
    return .{};
}

const Unary = enum { stat, mkdir, remove };

fn withString(arg_value: ?[]const u8, out: *jsonw.Buf, kind: Unary) !Result {
    const path = arg_value orelse {
        _ = fail(out, "bad_request", "missing path");
        return .{};
    };

    switch (kind) {
        .stat => {
            const st = try sys.stat(path);
            out.ok();
            out.raw("{\"exists\":");
            out.boolean(st.exists);
            out.raw(",\"isDir\":");
            out.boolean(st.is_dir);
            out.raw(",\"isFile\":");
            out.boolean(st.is_file);
            out.raw(",\"size\":");
            out.int(st.size);
            out.raw(",\"mtimeMs\":");
            out.int(st.mtime_ms);
            out.raw("}");
            out.endOk();
        },
        .mkdir => {
            try sys.makePath(path);
            out.ok();
            out.raw("{}");
            out.endOk();
        },
        .remove => {
            try sys.removeTree(std.heap.page_allocator, path);
            out.ok();
            out.raw("{}");
            out.endOk();
        },
    }

    return .{};
}

const Binary = enum { copy, move };

fn twoStrings(args: ?std.json.ObjectMap, out: *jsonw.Buf, kind: Binary) !Result {
    const src = arg(args, "src") orelse {
        _ = fail(out, "bad_request", "missing src");
        return .{};
    };
    const dest = arg(args, "dest") orelse {
        _ = fail(out, "bad_request", "missing dest");
        return .{};
    };

    const alloc = std.heap.page_allocator;
    switch (kind) {
        .copy => try sys.copyTree(alloc, src, dest),
        .move => try sys.movePath(alloc, src, dest),
    }

    out.ok();
    out.raw("{}");
    out.endOk();
    return .{};
}

fn list(alloc: std.mem.Allocator, op: []const u8, args: ?std.json.ObjectMap, out: *jsonw.Buf) !Result {
    const path = arg(args, "path") orelse {
        _ = fail(out, "bad_request", "missing path");
        return .{};
    };

    var names = try sys.listNames(alloc, path, std.mem.eql(u8, op, "listDirs"));
    defer names.deinit();

    out.ok();
    out.raw("{\"names\":[");
    for (names.slice(), 0..) |name, index| {
        if (index > 0) out.raw(",");
        out.str(name);
    }
    out.raw("]}");
    out.endOk();
    return .{};
}

fn writeText(args: ?std.json.ObjectMap, out: *jsonw.Buf, append: bool) !Result {
    const path = arg(args, "path") orelse {
        _ = fail(out, "bad_request", "missing path");
        return .{};
    };
    const text = arg(args, "text") orelse {
        _ = fail(out, "bad_request", "missing text");
        return .{};
    };

    try sys.writeFile(path, text, append);

    out.ok();
    out.raw("{}");
    out.endOk();
    return .{};
}

fn fail(out: *jsonw.Buf, code: []const u8, message: []const u8) Result {
    out.fail(code, message);
    return .{};
}

fn arg(args: ?std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const object = args orelse return null;
    const value = object.get(name) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

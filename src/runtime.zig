const std = @import("std");
const sys = @import("sys.zig");

pub const Runtime = struct {
    port: u16,
    pid: i32,
    token: []const u8,
    started_ms: i64,
};

fn join(alloc: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    return std.fs.path.join(alloc, &.{ dir, name });
}

/// Serializes the runtime description so core can find the helper without
/// running a shell command. The file holds the session token, so it is written
/// with mode 0600 into a 0700 directory.
pub fn write(alloc: std.mem.Allocator, dir: []const u8, info: Runtime) !void {
    const io = sys.io();

    try sys.makePath(dir);
    sys.restrictToOwner(dir);

    const temporary_path = try join(alloc, dir, "runtime.json.tmp");
    defer alloc.free(temporary_path);

    const final_path = try join(alloc, dir, "runtime.json");
    defer alloc.free(final_path);

    var text_buffer: [512]u8 = undefined;
    const text = try std.fmt.bufPrint(&text_buffer,
        \\{{"protocol":{d},"version":"{s}","port":{d},"pid":{d},"token":"{s}","startedMs":{d}}}
    , .{ protocol, version, info.port, info.pid, info.token, info.started_ms });

    try sys.writeFilePrivate(temporary_path, text);
    try std.Io.Dir.renameAbsolute(temporary_path, final_path, io);
}

pub fn read(alloc: std.mem.Allocator, dir: []const u8) ?Runtime {
    const path = join(alloc, dir, "runtime.json") catch return null;
    defer alloc.free(path);

    const text = sys.readFileAlloc(alloc, path, 64 * 1024) catch return null;
    defer alloc.free(text);

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, text, .{}) catch return null;
    defer parsed.deinit();

    const object = switch (parsed.value) {
        .object => |value| value,
        else => return null,
    };

    const port_value = object.get("port") orelse return null;
    const pid_value = object.get("pid") orelse return null;
    const token_value = object.get("token") orelse return null;
    const started_value = object.get("startedMs");

    return .{
        .port = switch (port_value) {
            .integer => |value| std.math.cast(u16, value) orelse return null,
            else => return null,
        },
        .pid = switch (pid_value) {
            .integer => |value| std.math.cast(i32, value) orelse return null,
            else => return null,
        },
        .token = switch (token_value) {
            .string => |value| alloc.dupe(u8, value) catch return null,
            else => return null,
        },
        .started_ms = switch (started_value orelse std.json.Value{ .null = {} }) {
            .integer => |value| value,
            else => 0,
        },
    };
}

pub fn remove(alloc: std.mem.Allocator, dir: []const u8) void {
    const path = join(alloc, dir, "runtime.json") catch return;
    defer alloc.free(path);
    std.Io.Dir.deleteFileAbsolute(sys.io(), path) catch {};
}

/// Takes an exclusive, non-blocking lock so only one helper serves a data dir.
///
/// Returns null when another helper already holds it. The returned file must be
/// kept open for as long as the helper runs: closing it releases the lock.
pub fn acquireLock(alloc: std.mem.Allocator, dir: []const u8) ?std.Io.File {
    const io = sys.io();

    const path = join(alloc, dir, "helper.lock") catch return null;
    defer alloc.free(path);

    var file = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false }) catch return null;

    const locked = file.tryLock(io, .exclusive) catch {
        file.close(io);
        return null;
    };

    if (!locked) {
        file.close(io);
        return null;
    }

    file.setPermissions(io, std.Io.File.Permissions.fromMode(0o600)) catch {};
    return file;
}

const protocol = @import("protocol.zig").protocol;
const version = @import("protocol.zig").version;

//! Thin filesystem layer.
//!
//! Zig 0.16 routes filesystem access through `std.Io`, so every `io`-taking
//! call lives here and nowhere else. Keeping the surface small makes the
//! helper easy to port if the `Io` API changes again.

const std = @import("std");

var g_io: std.Io = undefined;

pub fn init(new_io: std.Io) void {
    g_io = new_io;
}

pub fn io() std.Io {
    return g_io;
}

/// Wall-clock milliseconds since the Unix epoch.
pub fn nowMs() i64 {
    return std.Io.Timestamp.now(g_io, .real).toMilliseconds();
}

pub fn pid() i32 {
    return std.c.getpid();
}

pub const Stat = struct {
    exists: bool = false,
    is_dir: bool = false,
    is_file: bool = false,
    size: u64 = 0,
    mtime_ms: i64 = 0,
};

pub const PathError = error{
    InvalidPath,
    NameTooLong,
};

fn cwd() std.Io.Dir {
    return std.Io.Dir.cwd();
}

pub fn stat(path: []const u8) !Stat {
    const info = cwd().statFile(g_io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };

    return .{
        .exists = true,
        .is_dir = info.kind == .directory,
        .is_file = info.kind == .file,
        .size = info.size,
        .mtime_ms = info.mtime.toMilliseconds(),
    };
}

/// Owned list of directory entry names, sorted, without `.` and `..`.
pub const NameList = struct {
    alloc: std.mem.Allocator,
    items: [][]u8 = &.{},
    len: usize = 0,

    pub fn deinit(self: *NameList) void {
        for (self.items[0..self.len]) |name| {
            self.alloc.free(name);
        }
        if (self.items.len > 0) {
            self.alloc.free(self.items);
        }
        self.* = .{ .alloc = self.alloc };
    }

    fn push(self: *NameList, name: []u8) !void {
        if (self.len == self.items.len) {
            const new_cap = if (self.items.len == 0) 8 else self.items.len * 2;
            self.items = try self.alloc.realloc(self.items, new_cap);
        }
        self.items[self.len] = name;
        self.len += 1;
    }

    pub fn slice(self: *const NameList) [][]u8 {
        return self.items[0..self.len];
    }
};

pub fn listNames(alloc: std.mem.Allocator, path: []const u8, dirs_only: bool) !NameList {
    var result: NameList = .{ .alloc = alloc };
    errdefer result.deinit();

    var dir = cwd().openDir(g_io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return result,
        else => return err,
    };
    defer dir.close(g_io);

    var iterator = dir.iterate();
    while (try iterator.next(g_io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        if (dirs_only and entry.kind != .directory) continue;

        const name = try alloc.dupe(u8, entry.name);
        result.push(name) catch |err| {
            alloc.free(name);
            return err;
        };
    }

    sortNames(result.slice());
    return result;
}

fn sortNames(names: [][]u8) void {
    // Insertion sort: directory listings are small and this avoids depending on
    // the exact `std.mem.sort*` signature.
    var index: usize = 1;
    while (index < names.len) : (index += 1) {
        var current = index;
        while (current > 0 and std.mem.order(u8, names[current - 1], names[current]) == .gt) : (current -= 1) {
            std.mem.swap([]u8, &names[current - 1], &names[current]);
        }
    }
}

fn checkPath(path: []const u8) PathError!void {
    if (path.len == 0) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    if (path.len >= std.Io.Dir.max_path_bytes) return error.NameTooLong;
}

/// `mkdir -p`
pub fn makePath(path: []const u8) !void {
    try checkPath(path);
    try cwd().createDirPath(g_io, path);
}

pub fn writeFile(path: []const u8, bytes: []const u8, append: bool) !void {
    try checkPath(path);

    if (append) {
        var file = try cwd().openFile(g_io, path, .{ .mode = .write_only });
        defer file.close(g_io);

        const info = try file.stat(g_io);
        try file.writePositionalAll(g_io, bytes, info.size);
        return;
    }

    var file = try cwd().createFile(g_io, path, .{ .truncate = true });
    defer file.close(g_io);
    try file.writeStreamingAll(g_io, bytes);
}

/// Writes a file only the current user can read, for the session token.
pub fn writeFilePrivate(path: []const u8, bytes: []const u8) !void {
    try checkPath(path);

    var file = try cwd().createFile(g_io, path, .{ .truncate = true });
    defer file.close(g_io);

    try file.writeStreamingAll(g_io, bytes);
    try file.setPermissions(g_io, std.Io.File.Permissions.fromMode(0o600));
}

pub fn restrictToOwner(path: []const u8) void {
    var dir = cwd().openDir(g_io, path, .{}) catch return;
    defer dir.close(g_io);
    dir.setPermissions(g_io, std.Io.File.Permissions.fromMode(0o700)) catch {};
}

pub fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    try checkPath(path);

    var file = try cwd().openFile(g_io, path, .{});
    defer file.close(g_io);

    const info = try file.stat(g_io);
    if (info.size > max_bytes) return error.FileTooBig;

    const buffer = try alloc.alloc(u8, @intCast(info.size));
    errdefer alloc.free(buffer);

    const read = try file.readPositionalAll(g_io, buffer, 0);
    return buffer[0..read];
}

fn copyFile(src: []const u8, dest: []const u8) !void {
    var source = try cwd().openFile(g_io, src, .{});
    defer source.close(g_io);

    var target = try cwd().createFile(g_io, dest, .{ .truncate = true });
    defer target.close(g_io);

    var read_buffer: [64 * 1024]u8 = undefined;
    var write_buffer: [64 * 1024]u8 = undefined;

    var reader = source.readerStreaming(g_io, &read_buffer);
    var writer = target.writerStreaming(g_io, &write_buffer);

    _ = try reader.interface.streamRemaining(&writer.interface);
    try writer.interface.flush();
}

/// `cp -r`: copies files and directory trees.
pub fn copyTree(alloc: std.mem.Allocator, src: []const u8, dest: []const u8) !void {
    const info = try stat(src);
    if (!info.exists) return error.FileNotFound;

    if (!info.is_dir) {
        try copyFile(src, dest);
        return;
    }

    try makePath(dest);

    var names = try listNames(alloc, src, false);
    defer names.deinit();

    for (names.slice()) |name| {
        const child_src = try std.fs.path.join(alloc, &.{ src, name });
        defer alloc.free(child_src);
        const child_dest = try std.fs.path.join(alloc, &.{ dest, name });
        defer alloc.free(child_dest);
        try copyTree(alloc, child_src, child_dest);
    }
}

/// `deleteFileAbsolute`/`deleteDirAbsolute`/`renameAbsolute` assert that the
/// path is absolute. The helper only passes absolute paths, but tests and
/// future callers may pass relative ones, so pick the matching API.
fn deleteFileAt(path: []const u8) !void {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.deleteFileAbsolute(g_io, path);
    }
    return cwd().deleteFile(g_io, path);
}

fn deleteDirAt(path: []const u8) !void {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.deleteDirAbsolute(g_io, path);
    }
    return cwd().deleteDir(g_io, path);
}

fn renameAt(src: []const u8, dest: []const u8) !void {
    if (std.fs.path.isAbsolute(src) and std.fs.path.isAbsolute(dest)) {
        return std.Io.Dir.renameAbsolute(src, dest, g_io);
    }
    const dir = cwd();
    return std.Io.Dir.rename(dir, src, dir, dest, g_io);
}

/// `rm -rf` for directories, `unlink` for everything else.
pub fn removeTree(alloc: std.mem.Allocator, path: []const u8) !void {
    const info = try stat(path);
    if (!info.exists) return;

    if (!info.is_dir) {
        deleteFileAt(path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        return;
    }

    var names = try listNames(alloc, path, false);
    defer names.deinit();

    for (names.slice()) |name| {
        const child = try std.fs.path.join(alloc, &.{ path, name });
        defer alloc.free(child);
        try removeTree(alloc, child);
    }

    deleteDirAt(path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// `mv -f`, falling back to copy + delete across filesystems.
pub fn movePath(alloc: std.mem.Allocator, src: []const u8, dest: []const u8) !void {
    renameAt(src, dest) catch |err| switch (err) {
        error.CrossDevice => {
            try copyTree(alloc, src, dest);
            try removeTree(alloc, src);
        },
        else => return err,
    };
}

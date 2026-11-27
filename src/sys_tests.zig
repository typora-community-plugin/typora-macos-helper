const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");

test "makePath, writeFile, read, stat, list and remove" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;

    sys.init(std.testing.io);

    const alloc = std.testing.allocator;
    const base = "zig-out/sys-test-tree";

    sys.removeTree(alloc, base) catch {};
    defer sys.removeTree(alloc, base) catch {};

    try sys.makePath("zig-out/sys-test-tree/nested/deep");
    try sys.writeFile("zig-out/sys-test-tree/a.txt", "hello", false);
    try sys.writeFile("zig-out/sys-test-tree/a.txt", "-world", true);

    const text = try sys.readFileAlloc(alloc, "zig-out/sys-test-tree/a.txt", 1024);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("hello-world", text);

    const info = try sys.stat("zig-out/sys-test-tree/a.txt");
    try std.testing.expect(info.exists);
    try std.testing.expect(info.is_file);
    try std.testing.expect(!info.is_dir);
    try std.testing.expectEqual(@as(u64, 11), info.size);

    try std.testing.expect(!(try sys.stat("zig-out/sys-test-tree/missing")).exists);

    var names = try sys.listNames(alloc, "zig-out/sys-test-tree", false);
    defer names.deinit();
    try std.testing.expectEqual(@as(usize, 2), names.slice().len);
    try std.testing.expectEqualStrings("a.txt", names.slice()[0]);
    try std.testing.expectEqualStrings("nested", names.slice()[1]);

    var dirs = try sys.listNames(alloc, "zig-out/sys-test-tree", true);
    defer dirs.deinit();
    try std.testing.expectEqual(@as(usize, 1), dirs.slice().len);

    try sys.copyTree(alloc, "zig-out/sys-test-tree/nested", "zig-out/sys-test-tree/copied");
    try std.testing.expect((try sys.stat("zig-out/sys-test-tree/copied/deep")).is_dir);

    try sys.movePath(alloc, "zig-out/sys-test-tree/copied", "zig-out/sys-test-tree/moved");
    try std.testing.expect((try sys.stat("zig-out/sys-test-tree/moved/deep")).is_dir);
    try std.testing.expect(!(try sys.stat("zig-out/sys-test-tree/copied")).exists);

    try sys.removeTree(alloc, "zig-out/sys-test-tree/nested");
    try std.testing.expect(!(try sys.stat("zig-out/sys-test-tree/nested")).exists);
    try std.testing.expect((try sys.stat("zig-out/sys-test-tree/moved/deep")).is_dir);
}

test "makePath is idempotent" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;

    sys.init(std.testing.io);

    defer sys.removeTree(std.testing.allocator, "zig-out/sys-test-idem") catch {};

    try sys.makePath("zig-out/sys-test-idem/a/b");
    try sys.makePath("zig-out/sys-test-idem/a/b");
}

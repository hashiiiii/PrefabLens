const std = @import("std");
const merge_io = @import("merge_io.zig");
const testing = std.testing;
const File = std.Io.File;
const Dir = std.Io.Dir;

pub const Snapshot = struct {
    stat: File.Stat,
    bytes: []const u8,

    // A rename is atomic, but checking the snapshot and renaming are not.
    // All writers must hold this lock on the original file through publication.
    fn lock(self: Snapshot, io: std.Io, arena: std.mem.Allocator, dir: Dir, name: []const u8) !File {
        const target = try dir.openFile(io, name, .{ .follow_symlinks = false });
        errdefer target.close(io);
        if (!try target.tryLock(io, .exclusive)) return error.SourceChanged;
        if ((try target.stat(io)).inode != self.stat.inode) return error.SourceChanged;
        var reader = target.reader(io, &.{});
        const current = reader.interface.allocRemaining(arena, .limited(self.bytes.len + 1)) catch |err| switch (err) {
            error.ReadFailed => return reader.err.?,
            error.StreamTooLong => return error.SourceChanged,
            else => return err,
        };
        if (!std.mem.eql(u8, current, self.bytes)) return error.SourceChanged;
        // A competing rename can leave the locked handle pointing at an old inode.
        const latest = try dir.statFile(io, name, .{ .follow_symlinks = false });
        if (latest.kind != .file or latest.inode != self.stat.inode or latest.size != self.bytes.len or
            latest.permissions != self.stat.permissions or latest.mtime.nanoseconds != self.stat.mtime.nanoseconds) return error.SourceChanged;
        return target;
    }

    pub fn remove(self: Snapshot, io: std.Io, arena: std.mem.Allocator, dir: Dir, name: []const u8) !void {
        const target = try self.lock(io, arena, dir, name);
        defer target.close(io);
        try dir.deleteFile(io, name);
    }
};

pub fn replace(
    io: std.Io,
    arena: std.mem.Allocator,
    path: []const u8,
    expected: ?[]const u8,
    replacement: []const u8,
) !void {
    const dir = try Dir.cwd().openDir(io, std.fs.path.dirname(path) orelse ".", .{});
    defer dir.close(io);
    const name = std.fs.path.basename(path);
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (stat) |existing| if (existing.kind != .file) return error.NotRegularFile;
    if ((stat == null) != (expected == null)) return error.SourceChanged;
    const before: ?Snapshot = if (stat) |s| .{ .stat = s, .bytes = expected.? } else null;
    _ = try write(io, arena, dir, name, before, replacement, if (stat) |s| s.permissions else .default_file, stat != null);
}

pub fn write(
    io: std.Io,
    arena: std.mem.Allocator,
    dir: Dir,
    name: []const u8,
    before: ?Snapshot,
    replacement: []const u8,
    permissions: File.Permissions,
    exact_mode: bool,
) !File.Permissions {
    var atomic = try dir.createFileAtomic(io, name, .{ .replace = before != null, .permissions = permissions });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, replacement);
    // A new asset respects the umask. Replacements and rollbacks preserve exact modes.
    if (exact_mode) try atomic.file.setPermissions(io, permissions);
    try atomic.file.sync(io);
    // Only a new POSIX file can have its mode masked by umask. Windows
    // denies stat on the write-only handle returned by createFileAtomic.
    const mode = if (File.Permissions.has_executable_bit and !exact_mode)
        (try atomic.file.stat(io)).permissions
    else
        permissions;
    if (before) |original| {
        const target = try original.lock(io, arena, dir, name);
        defer target.close(io);
        try atomic.replace(io);
    } else {
        // Publishing a new file must not replace a concurrent creation.
        atomic.link(io) catch |err| switch (err) {
            error.PathAlreadyExists => return error.SourceChanged,
            else => return err,
        };
    }
    return mode;
}

test "atomic file: replaces only the expected target bytes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "merged.prefab", .data = "before\n" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ root, "merged.prefab" });

    try replace(testing.io, arena, path, "before\n", "after\n");
    try testing.expectEqualStrings(
        "after\n",
        try std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(64)),
    );
}

test "atomic file: preserves a target changed by another process" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Linux requires an iterable directory handle before the test can scan for leaked files.
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "merged.prefab", .data = "external\n" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ root, "merged.prefab" });

    try testing.expectError(
        error.SourceChanged,
        replace(testing.io, arena, path, "before\n", "result\n"),
    );
    try testing.expectEqualStrings(
        "external\n",
        try std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(64)),
    );
    var iterator = tmp.dir.iterate();
    var entries: usize = 0;
    while (try iterator.next(testing.io)) |entry| {
        entries += 1;
        try testing.expectEqualStrings("merged.prefab", entry.name);
    }
    try testing.expectEqual(@as(usize, 1), entries);
}

test "atomic file: retains executable permission during resolution" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "asset", .data = "before\n" });
    try tmp.dir.setFilePermissions(testing.io, "asset", .executable_file, .{});
    const before = try tmp.dir.statFile(testing.io, "asset", .{});
    const path = try tmp.dir.realPathFileAlloc(testing.io, "asset", arena);
    try replace(testing.io, arena, path, "before\n", "after\n");
    const after = try tmp.dir.statFile(testing.io, "asset", .{});
    // A content decision must not also change Git's executable mode.
    try testing.expectEqual(before.permissions, after.permissions);
}

test "atomic file: resolves marker output larger than one source input" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const markers = try arena.alloc(u8, merge_io.max_input_bytes + 1);
    @memset(markers, 'x');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "merged.prefab", .data = markers });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "merged.prefab", arena);
    // diff3 can include all three source files, so its snapshot needs a separate output limit.
    const snapshot = try merge_io.readOutputLimited(testing.io, arena, path);
    try replace(testing.io, arena, path, snapshot, "resolved\n");
    try testing.expectEqualStrings("resolved\n", try merge_io.readLimited(testing.io, arena, path));
}

test "atomic file: two writers cannot both commit against one snapshot" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ root, "merged.prefab" });
    try tmp.dir.writeFile(io, .{ .sub_path = "merged.prefab", .data = "before\n" });
    const original: Snapshot = .{ .bytes = "before\n", .stat = try tmp.dir.statFile(io, "merged.prefab", .{}) };
    {
        // Both callers can see identical bytes until the first rename completes.
        const first = try tmp.dir.openFile(io, "merged.prefab", .{ .lock = .exclusive });
        defer first.close(io);
        try testing.expectError(error.SourceChanged, original.remove(io, arena, tmp.dir, "merged.prefab"));
        try testing.expectError(error.SourceChanged, replace(io, arena, path, "before\n", "other\n"));
    }
    try replace(io, arena, path, "before\n", "result\n");
    // A deletion prepared before the rename cannot remove the new result.
    try testing.expectError(error.SourceChanged, original.remove(io, arena, tmp.dir, "merged.prefab"));
    try testing.expectEqualStrings("result\n", try tmp.dir.readFileAlloc(io, "merged.prefab", arena, .limited(64)));
}

test "atomic file: a missing snapshot does not allow overwriting a new file" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ root, "context" });
    // An empty file still belongs to the process that created it first.
    try replace(io, arena, path, null, "");
    try testing.expectError(error.SourceChanged, replace(io, arena, path, null, "other"));
    try replace(io, arena, path, "", "expected");
    try testing.expectEqualStrings("expected", try tmp.dir.readFileAlloc(io, "context", arena, .limited(64)));
}

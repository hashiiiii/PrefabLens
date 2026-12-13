const std = @import("std");
const core = @import("core");
const package_cache = @import("package_cache.zig");
const testing = std.testing;

/// Maps GUIDs to project-relative asset paths, such as "Assets/...", matching Unity and extension displays.
/// This is core.json.Resolver, so callers can pass it directly. Join paths with the project root to open files.
pub const Index = core.json.Resolver;

/// Unity puts "guid:" on the second line of each .meta file. Reading the first 4 KiB covers importer headers without loading entire files.
const meta_head_bytes = 4096;

/// On a 50,000-file .meta tree on macOS/ARM, 2-4 readers took about 350 ms; serial reads took about 700 ms.
/// Eight or more readers were slower than serial reads on APFS, so concurrency is capped rather than scaled to CPU count.
const max_readers = 4;

// Batching lets readers share work without retaining a path list or a result slot for every file in the tree.
const batch_size = 256;

pub const Search = struct {
    pub const Mode = enum { explicit, git_default };
    const Stage = enum { assets, packages, standalone, cache, done };

    io: std.Io,
    arena: std.mem.Allocator,
    project: std.Io.Dir,
    mode: Mode,
    index: Index,
    stage: Stage = .assets,
    had_assets: bool = false,
    cache_roots: ?[]const []const u8 = null,
    tree: ?Tree = null,
    // After an early hit, lookup resumes at the first unread path in this batch, then resumes the walker.
    paths: [batch_size][]const u8 = undefined,
    read: usize = 0,
    end: usize = 0,

    pub fn init(io: std.Io, arena: std.mem.Allocator, project_root: []const u8, mode: Mode) !Search {
        return .{
            .io = io,
            .arena = arena,
            // Validate read access even if the diff never asks for a GUID, without listing the directory.
            .project = try std.Io.Dir.cwd().openDir(io, project_root, .{ .iterate = true }),
            .mode = mode,
            .index = Index.init(arena),
        };
    }

    pub fn deinit(self: *Search) void {
        if (self.tree) |*tree| tree.deinit(self.io);
        self.project.close(self.io);
        self.index.deinit();
    }

    pub fn lookup(self: *Search, wanted: []const []const u8) !void {
        if (wanted.len == 0) return;
        var scan: Scan = .{ .io = self.io, .project = self.project };
        defer scan.wanted.deinit(self.arena);
        for (wanted) |guid| {
            if (!self.index.contains(guid)) try scan.wanted.put(self.arena, guid, .init(false));
        }
        scan.remaining.store(scan.wanted.count(), .monotonic);
        while (scan.remaining.load(.monotonic) != 0 and try self.morePaths()) {
            const paths = self.paths[self.read..self.end];
            const n = try scan.readBatch(paths);
            for (paths[0..n], scan.results[0..n]) |path, found| {
                if (found.len == 0) continue;
                const guid = found.buf[0..found.len];
                // Nested lookups also need incidental matches; a duplicate in a later stage must not replace the first path.
                if (!self.index.contains(guid)) {
                    try self.index.put(try self.arena.dupe(u8, guid), path[0 .. path.len - ".meta".len]);
                }
            }
            self.read += n;
        }
    }

    fn morePaths(self: *Search) !bool {
        while (self.read == self.end) {
            self.read = 0;
            self.end = 0;
            if (self.tree == null) self.tree = try self.nextTree() orelse return false;
            const tree = &self.tree.?;
            while (self.end < self.paths.len) {
                self.paths[self.end] = try tree.nextMeta(self.io, self.arena) orelse {
                    tree.deinit(self.io);
                    self.tree = null;
                    break;
                };
                self.end += 1;
            }
        }
        return true;
    }

    fn nextTree(self: *Search) !?Tree {
        while (true) switch (self.stage) {
            .assets => {
                self.stage = .packages;
                if (try self.openTree("Assets")) |tree| {
                    self.had_assets = true;
                    return tree;
                }
            },
            .packages => {
                const tree = try self.openTree("Packages");
                self.stage = if (self.mode == .git_default) .done else if (self.had_assets or tree != null) .cache else .standalone;
                if (tree != null) return tree;
            },
            .standalone => {
                self.stage = .done;
                // A missing or symlinked tree in a partial Unity project must not turn the whole project into a search root.
                for ([_][]const u8{ "Assets", "Packages", "ProjectSettings" }) |name| {
                    const stat = self.project.statFile(self.io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                        error.FileNotFound => continue,
                        else => return err,
                    };
                    if (stat.kind == .directory or stat.kind == .sym_link) return null;
                }
                return self.openTree("");
            },
            .cache => {
                const roots = self.cache_roots orelse try package_cache.roots(self.io, self.arena, self.project);
                if (roots.len == 0) {
                    self.stage = .done;
                    return null;
                }
                self.cache_roots = roots[1..];
                if (try self.openTree(roots[0])) |tree| return tree;
            },
            .done => return null,
        };
    }

    fn openTree(self: *Search, prefix: []const u8) !?Tree {
        const dir = if (prefix.len == 0) self.project else self.project.openDir(self.io, prefix, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => return null,
            else => return err,
        };
        errdefer if (prefix.len != 0) dir.close(self.io);
        return .{ .prefix = prefix, .dir = dir, .walker = try dir.walkSelectively(self.arena) };
    }
};

const Tree = struct {
    prefix: []const u8,
    dir: std.Io.Dir,
    walker: std.Io.Dir.SelectiveWalker,

    fn deinit(self: *Tree, io: std.Io) void {
        // On early exit the walker can still own nested directory handles. Its deinit only frees the stack.
        while (self.walker.stack.items.len != 0) self.walker.leave(io);
        self.walker.deinit();
        if (self.prefix.len != 0) self.dir.close(io);
    }

    fn nextMeta(self: *Tree, io: std.Io, arena: std.mem.Allocator) !?[]const u8 {
        while (try self.walker.next(io)) |entry| switch (entry.kind) {
            .directory => {
                if (std.ascii.eqlIgnoreCase(entry.basename, ".git")) continue;
                if (self.prefix.len == 0 and entry.depth() == 1 and isGeneratedDir(entry.basename)) continue;
                try self.walker.enter(io, entry);
            },
            .file => if (std.mem.endsWith(u8, entry.basename, ".meta")) {
                return try std.fs.path.join(arena, &.{ self.prefix, entry.path });
            },
            else => {},
        };
        return null;
    }

    fn isGeneratedDir(name: []const u8) bool {
        for ([_][]const u8{ "Library", "Temp", "Logs", "obj", "Build", "Builds", "UserSettings", "ProjectSettings", "MemoryCaptures", "Recordings" }) |excluded| {
            if (std.ascii.eqlIgnoreCase(name, excluded)) return true;
        }
        return false;
    }
};

const Scan = struct {
    io: std.Io,
    project: std.Io.Dir,
    wanted: std.StringHashMapUnmanaged(std.atomic.Value(bool)) = .empty,
    remaining: std.atomic.Value(usize) = .init(0),
    paths: []const []const u8 = &.{},
    cursor: std.atomic.Value(usize) = .init(0),
    // Readers never allocate from the shared arena. Each owns the result slot for the path it claimed.
    results: [batch_size]struct { buf: [64]u8, len: u8 } = undefined,

    fn readBatch(self: *Scan, paths: []const []const u8) !usize {
        self.paths = paths;
        self.cursor.store(0, .monotonic);
        var group: std.Io.Group = .init;
        for (1..@min(max_readers, paths.len)) |_| group.async(self.io, worker, .{self});
        self.worker();
        try group.await(self.io);
        return @min(self.cursor.load(.monotonic), paths.len);
    }

    fn worker(self: *Scan) void {
        var buf: [meta_head_bytes]u8 = undefined;
        while (self.remaining.load(.monotonic) != 0) {
            const i = self.cursor.fetchAdd(1, .monotonic);
            if (i >= self.paths.len) return;
            const result = &self.results[i];
            result.len = 0;
            // An unreadable .meta leaves only its own GUID unresolved.
            const head = self.project.readFile(self.io, self.paths[i], &buf) catch continue;
            const guid = parseGuid(head) orelse continue;
            if (guid.len == 0 or guid.len > result.buf.len) continue;
            @memcpy(result.buf[0..guid.len], guid);
            result.len = @intCast(guid.len);
            if (self.wanted.getPtr(guid)) |claimed| {
                if (!claimed.swap(true, .monotonic)) _ = self.remaining.fetchSub(1, .monotonic);
            }
        }
    }
};

fn parseGuid(meta: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, meta, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r");
        if (std.mem.startsWith(u8, trimmed, "guid:")) {
            return std.mem.trim(u8, trimmed["guid:".len..], " \r");
        }
    }
    return null;
}

test "Search validates an explicit root before receiving any GUIDs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const missing = try std.fs.path.join(arena, &.{ root, "missing" });
    try testing.expectError(error.FileNotFound, Search.init(testing.io, arena, missing, .explicit));
}

test "Search waits for requested GUIDs and resumes without rereading assets or replacing their paths" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var search = try Search.init(testing.io, arena, root, .explicit);
    defer search.deinit();
    try search.lookup(&.{});

    // Creating each stage after the preceding lookup exposes any premature enumeration.
    try tmp.dir.createDirPath(testing.io, "Assets/Scripts");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Assets/Scripts/Player.cs.meta", .data = "fileFormatVersion: 2\nguid: aaa111\n" });
    try search.lookup(&.{ "aaa111", "aaa111" });
    const player = try std.fs.path.join(arena, &.{ "Assets", "Scripts", "Player.cs" });
    try testing.expectEqualStrings(player, search.index.get("aaa111").?);

    // Loading a prefab can reveal a second GUID. The modified header must not be read again to resolve it.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Assets/Scripts/Player.cs.meta", .data = "guid: changed\n" });
    try tmp.dir.createDirPath(testing.io, "Packages/com.example.game");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Packages/com.example.game/Copy.cs.meta", .data = "guid: aaa111\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Packages/com.example.game/Nested.prefab.meta", .data = "guid: bbb222\n" });
    try tmp.dir.createDirPath(testing.io, "Unrelated");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Unrelated/Stray.asset.meta", .data = "guid: stray\n" });

    try search.lookup(&.{ "bbb222", "changed", "stray" });
    const nested = try std.fs.path.join(arena, &.{ "Packages", "com.example.game", "Nested.prefab" });
    try testing.expectEqualStrings(nested, search.index.get("bbb222").?);
    try testing.expectEqualStrings(player, search.index.get("aaa111").?);
    try testing.expect(!search.index.contains("changed"));
    try testing.expect(!search.index.contains("stray"));
}

test "Search resumes unread headers in the same tree after an early match" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const assets = try tmp.dir.createDirPathOpen(testing.io, "Assets", .{});
    defer assets.close(testing.io);
    // Every file matches, so the first lookup must stop with unread headers regardless of directory order.
    const names = [_][]const u8{ "A.meta", "B.meta", "C.meta", "D.meta", "E.meta", "F.meta" };
    for (names) |name| try assets.writeFile(testing.io, .{ .sub_path = name, .data = "guid: shared\n" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var search = try Search.init(testing.io, arena, root, .explicit);
    defer search.deinit();
    try search.lookup(&.{"shared"});

    for (names) |name| try assets.writeFile(testing.io, .{ .sub_path = name, .data = "guid: later\n" });
    const matched = try std.fmt.allocPrint(arena, "{s}.meta", .{search.index.get("shared").?});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = matched, .data = "guid: reread\n" });
    try search.lookup(&.{ "later", "reread" });
    try testing.expect(search.index.contains("later"));
    try testing.expect(!search.index.contains("reread"));
}

test "Search treats an explicitly selected asset tree as its own root and excludes generated directories" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A nested asset folder named Build is not the project's build output.
    try tmp.dir.createDirPath(testing.io, "Assets/Models/Build");
    try tmp.dir.createDirPath(testing.io, "Assets/.git/objects");
    try tmp.dir.createDirPath(testing.io, "Assets/Library/PackageCache");
    try tmp.dir.createDirPath(testing.io, "Assets/Temp");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Assets/Models/Build/Robot.prefab.meta", .data = "guid: robot\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Assets/.git/objects/Old.meta", .data = "guid: git\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Assets/Library/PackageCache/Old.meta", .data = "guid: library\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Assets/Temp/Old.meta", .data = "guid: temp\n" });

    const root = try tmp.dir.realPathFileAlloc(testing.io, "Assets", arena);
    var search = try Search.init(testing.io, arena, root, .explicit);
    defer search.deinit();
    try search.lookup(&.{ "robot", "git", "library", "temp" });
    const path = try std.fs.path.join(arena, &.{ "Models", "Build", "Robot.prefab" });
    try testing.expectEqualStrings(path, search.index.get("robot").?);
    try testing.expectEqual(1, search.index.count());

    // Git's implicit lookup has no standalone fallback, even on the same directory.
    var implicit = try Search.init(testing.io, arena, root, .git_default);
    defer implicit.deinit();
    try implicit.lookup(&.{"robot"});
    try testing.expectEqual(0, implicit.index.count());
}

test "Search does not follow a linked Assets tree or fall back to unrelated project files" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "Elsewhere");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Elsewhere/Stray.prefab.meta", .data = "guid: elsewhere\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Unrelated.cs.meta", .data = "guid: unrelated\n" });
    tmp.dir.symLink(testing.io, "Elsewhere", "Assets", .{ .is_directory = true }) catch |err| switch (err) {
        error.PermissionDenied, error.AccessDenied => if (@import("builtin").os.tag == .windows) return error.SkipZigTest else return err,
        else => return err,
    };

    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var search = try Search.init(testing.io, arena, root, .explicit);
    defer search.deinit();
    try search.lookup(&.{ "elsewhere", "unrelated" });
    try testing.expectEqual(0, search.index.count());
}

test "Search checks active cache roots only after embedded packages and only for an explicit project" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "Packages/embedded");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Packages/embedded/Game.cs.meta", .data = "guid: game\n" });

    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var search = try Search.init(testing.io, arena, root, .explicit);
    defer search.deinit();
    try search.lookup(&.{"game"});
    try testing.expectEqualStrings(try std.fs.path.join(arena, &.{ "Packages", "embedded", "Game.cs" }), search.index.get("game").?);

    // Package selection itself must wait until an embedded package fails to satisfy a lookup.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Packages/packages-lock.json", .data =
        \\{"dependencies":{"com.example.lib":{"source":"registry","version":"1.0.0"}}}
    });
    try tmp.dir.createDirPath(testing.io, "Library/PackageCache/com.example.lib@1.0.0");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Library/PackageCache/com.example.lib@1.0.0/package.json", .data =
        \\{"name":"com.example.lib","version":"1.0.0"}
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Library/PackageCache/com.example.lib@1.0.0/Item.asset.meta", .data = "guid: item\n" });
    try search.lookup(&.{"item"});
    const path = try std.fs.path.join(arena, &.{ "Library", "PackageCache", "com.example.lib@1.0.0", "Item.asset" });
    try testing.expectEqualStrings(path, search.index.get("item").?);

    var implicit = try Search.init(testing.io, arena, root, .git_default);
    defer implicit.deinit();
    try implicit.lookup(&.{"item"});
    try testing.expect(!implicit.index.contains("item"));
}

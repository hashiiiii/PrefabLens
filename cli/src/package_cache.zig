const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const path = std.fs.path;

const Dependency = struct { source: []const u8, version: []const u8, hash: ?[]const u8 = null };
const Lock = struct { dependencies: std.json.ArrayHashMap(Dependency) };
const Output = struct {
    name: []const u8,
    source: []const u8,
    version: []const u8,
    resolvedPath: []const u8,
    fingerprint: ?[]const u8 = null,
    errors: []const std.json.Value = &.{},
};
const Resolution = struct { outputs: std.json.ArrayHashMap(Output) };
const Manifest = struct { name: []const u8, version: []const u8, _fingerprint: ?[]const u8 = null };
const Source = enum { registry, builtin, git, @"local-tarball" };
const Candidate = struct { leaf: []const u8, version: ?[]const u8, fingerprint: ?[]const u8 = null };

/// Returns active cache roots with uGUI first and the rest in lock order.
pub fn roots(io: Io, arena: Allocator, project: Io.Dir) ![]const []const u8 {
    return select(io, arena, project) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        // An unopened project or incomplete Unity import need not have usable package metadata.
        else => &.{},
    };
}

fn select(io: Io, arena: Allocator, project: Io.Dir) ![]const []const u8 {
    const packages = try openLocalDir(io, project, "Packages");
    defer packages.close(io);
    const lock = try readJson(Lock, io, arena, packages, "packages-lock.json", 8 << 20);
    const library = try openLocalDir(io, project, "Library");
    defer library.close(io);
    const cache = try openLocalDir(io, library, "PackageCache");
    defer cache.close(io);

    const resolution = readResolution(io, arena, library) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    var cache_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cache_path = if (resolution != null) cache_buf[0..try cache.realPath(io, &cache_buf)] else "";

    var result: std.ArrayList([]const u8) = .empty;
    var checked_legacy = false;
    var dependencies = lock.dependencies.map.iterator();
    while (dependencies.next()) |entry| {
        const name = entry.key_ptr.*;
        if (!validName(name)) continue;
        const dep = entry.value_ptr.*;
        const source = std.meta.stringToEnum(Source, dep.source) orelse continue;
        const candidate = (try locate(arena, resolution, cache_path, name, source, dep)) orelse continue;
        if (resolution == null and !checked_legacy) {
            if (!try allowsVersionedCache(io, arena, project)) return &.{};
            checked_legacy = true;
        }
        const manifest = readManifest(io, arena, cache, candidate.leaf) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => continue,
        };
        if (!std.mem.eql(u8, name, manifest.name)) continue;
        if (candidate.version) |version| if (!std.mem.eql(u8, version, manifest.version)) continue;
        if (candidate.fingerprint) |fp| if (!std.mem.eql(u8, fp, manifest._fingerprint orelse continue)) continue;
        const root = try path.join(arena, &.{ "Library", "PackageCache", candidate.leaf });
        // UI reports often need Image or Button. In lock order, both come after large rendering packages.
        if (std.mem.eql(u8, name, "com.unity.ugui")) {
            try result.insert(arena, 0, root);
        } else {
            try result.append(arena, root);
        }
    }
    return result.items;
}

fn locate(arena: Allocator, resolution: ?Resolution, cache_path: []const u8, name: []const u8, source: Source, dep: Dependency) !?Candidate {
    const version: ?[]const u8 = switch (source) {
        .registry, .builtin => blk: {
            _ = std.SemanticVersion.parse(dep.version) catch return null;
            break :blk dep.version;
        },
        .git, .@"local-tarball" => null,
    };
    var git_buf: [40]u8 = undefined;
    const commit = if (source == .git) gitFingerprint(dep, &git_buf) orelse return null else null;
    const snapshot = resolution orelse {
        // Unity 2022 names registry directories by version. A Git checkout can declare the
        // same name and version, so a hashed sibling is not a safe substitute for this path.
        if (source == .registry) return .{ .leaf = try qualified(arena, name, dep.version), .version = version };
        return null;
    };

    // UPM records a local tarball's absolute path in the output key even when the lock
    // uses a path relative to Packages. This is a string comparison, not an archive read.
    const locator = if (source == .@"local-tarball") blk: {
        if (!std.mem.startsWith(u8, dep.version, "file:")) return null;
        const absolute = try path.resolveAlloc(arena, &.{ cache_path, "..", "..", "Packages", dep.version[5..] });
        break :blk try std.mem.concat(arena, u8, &.{ "file:", absolute });
    } else dep.version;
    const output = snapshot.outputs.map.get(try qualified(arena, name, locator)) orelse return null;
    if (output.errors.len != 0 or !std.mem.eql(u8, name, output.name) or !std.mem.eql(u8, dep.source, output.source)) return null;
    if (version) |v| if (!std.mem.eql(u8, v, output.version)) return null;
    if (commit) |fp| if (!std.mem.eql(u8, fp, output.fingerprint orelse return null)) return null;

    const leaf = if (output.fingerprint) |fp| blk: {
        if ((fp.len != 40 and fp.len != 32) or !isHex(fp)) return null;
        break :blk try qualified(arena, name, fp[0..12]);
    } else switch (source) {
        .builtin => name,
        .registry => try qualified(arena, name, dep.version),
        else => return null,
    };
    // Never open resolvedPath: it may name an editor installation, another project, or a
    // directory outside the cache. Only a validated single component reaches openDir.
    if (!pathEqual(cache_path, path.dirname(output.resolvedPath) orelse return null) or
        !std.mem.eql(u8, leaf, path.basename(output.resolvedPath))) return null;
    return .{ .leaf = leaf, .version = output.version, .fingerprint = output.fingerprint };
}

fn gitFingerprint(dep: Dependency, buf: *[40]u8) ?[]const u8 {
    const hash = dep.hash orelse return null;
    if (hash.len != 40 or !isHex(hash)) return null;
    const url = dep.version[0 .. std.mem.findScalar(u8, dep.version, '#') orelse dep.version.len];
    const query = std.mem.findScalar(u8, url, '?') orelse return hash;
    if (!std.mem.startsWith(u8, url[query..], "?path=")) return null;
    const subpath = std.mem.trimStart(u8, url[query + "?path=".len ..], "/");
    if (subpath.len == 0) return hash;
    // UPM hashes the commit plus the normalized package subdirectory. Do not guess
    // how to normalize encoded paths or multiple query parameters.
    if (std.mem.findAny(u8, subpath, "%+&\\") != null) return null;
    var components = std.mem.splitScalar(u8, subpath, '/');
    while (components.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return null;
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(hash);
    sha.update(subpath);
    buf.* = std.fmt.bytesToHex(sha.finalResult(), .lower);
    return buf;
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 214 or !std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '.' and c != '-' and c != '_') return false;
    return true;
}

fn isHex(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn qualified(arena: Allocator, name: []const u8, suffix: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ name, "@", suffix });
}

fn pathEqual(a: []const u8, b: []const u8) bool {
    if (@import("builtin").os.tag != .windows) return std.mem.eql(u8, a, b);
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (path.isSep(x) and path.isSep(y)) continue;
        if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    }
    return true;
}

fn openLocalDir(io: Io, parent: Io.Dir, leaf: []const u8) !Io.Dir {
    const dir = try parent.openDir(io, leaf, .{ .follow_symlinks = false });
    errdefer dir.close(io);
    // Windows can return a handle to the reparse point itself rather than an error.
    if (@import("builtin").os.tag == .windows and (try dir.stat(io)).kind != .directory) return error.NotDir;
    return dir;
}

fn readResolution(io: Io, arena: Allocator, library: Io.Dir) !Resolution {
    const manager = try openLocalDir(io, library, "PackageManager");
    defer manager.close(io);
    return readJson(Resolution, io, arena, manager, "projectResolution.json", 8 << 20);
}

fn readManifest(io: Io, arena: Allocator, cache: Io.Dir, leaf: []const u8) !Manifest {
    const dir = try openLocalDir(io, cache, leaf);
    defer dir.close(io);
    return readJson(Manifest, io, arena, dir, "package.json", 1 << 20);
}

fn allowsVersionedCache(io: Io, arena: Allocator, project: Io.Dir) !bool {
    // A Unity 6 upgrade can leave versioned directories behind. Only consult the
    // project version when a missing resolution would otherwise trigger that fallback.
    const settings = openLocalDir(io, project, "ProjectSettings") catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    defer settings.close(io);
    const text = readMetadata(io, arena, settings, "ProjectVersion.txt", 4096) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    var lines = std.mem.splitScalar(u8, text, '\n');
    var allowed: ?bool = null;
    while (lines.next()) |line| {
        const prefix = "m_EditorVersion:";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        if (allowed != null) return false;
        const value = std.mem.trim(u8, line[prefix.len..], " \t\r");
        const end = std.mem.findAny(u8, value, "abfp") orelse value.len;
        for (value[0..end]) |c| if (c != '.' and !std.ascii.isDigit(c)) return false;
        const version = std.SemanticVersion.parse(value[0..end]) catch return false;
        if (end < value.len) {
            if (end + 1 == value.len) return false;
            for (value[end + 1 ..]) |c| if (!std.ascii.isDigit(c)) return false;
        }
        allowed = version.major < 6000;
    }
    return allowed orelse false;
}

fn readJson(comptime T: type, io: Io, arena: Allocator, dir: Io.Dir, file_name: []const u8, limit: usize) !T {
    const bytes = try readMetadata(io, arena, dir, file_name, limit);
    return std.json.parseFromSliceLeaky(T, arena, bytes, .{ .ignore_unknown_fields = true });
}

fn readMetadata(io: Io, arena: Allocator, dir: Io.Dir, file_name: []const u8, limit: usize) ![]const u8 {
    const stat = try dir.statFile(io, file_name, .{ .follow_symlinks = false });
    if (stat.kind != .file or stat.size > limit) return error.InvalidMetadata;
    const file = try dir.openFile(io, file_name, .{ .follow_symlinks = false });
    defer file.close(io);
    var reader = file.reader(io, &.{});
    return reader.interface.allocRemaining(arena, .limited(limit)) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => return err,
    };
}

fn writeTestFile(dir: Io.Dir, sub_path: []const u8, data: []const u8) !void {
    try dir.createDirPath(std.testing.io, path.dirname(sub_path).?);
    try dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = data });
}

fn writeTestOutput(arena: Allocator, project: Io.Dir, id: []const u8, output: Output) !void {
    var resolution: Resolution = .{ .outputs = .{} };
    try resolution.outputs.map.put(arena, id, output);
    try writeTestFile(project, "Library/PackageManager/projectResolution.json", try std.json.Stringify.valueAlloc(arena, resolution, .{}));
}

test "a versioned cache includes locked transitive packages but excludes stale and missing versions" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    // A project manifest lists only direct requests. The lock also pins dependencies
    // of those requests, and a cache can retain an older install of either one.
    try writeTestFile(tmp.dir, "Packages/packages-lock.json",
        \\{"dependencies":{
        \\  "com.example.direct":{"source":"registry","version":"2.0.0","depth":0,"dependencies":{"com.example.indirect":"1.0.0"}},
        \\  "com.example.indirect":{"source":"registry","version":"1.0.0","depth":1},
        \\  "com.example.missing":{"source":"registry","version":"3.0.0","depth":0},
        \\  "com.unity.ugui":{"source":"registry","version":"1.0.0","depth":0}
        \\}}
    );
    try writeTestFile(tmp.dir, "Library/PackageCache/com.example.direct@2.0.0/package.json",
        \\{"name":"com.example.direct","version":"2.0.0"}
    );
    try writeTestFile(tmp.dir, "Library/PackageCache/com.example.direct@1.0.0/package.json",
        \\{"name":"com.example.direct","version":"1.0.0"}
    );
    try writeTestFile(tmp.dir, "Library/PackageCache/com.example.indirect@1.0.0/package.json",
        \\{"name":"com.example.indirect","version":"1.0.0"}
    );
    try writeTestFile(tmp.dir, "Library/PackageCache/com.example.missing@2.0.0/package.json",
        \\{"name":"com.example.missing","version":"2.0.0"}
    );

    // Only uGUI moves ahead of the dependencies that precede it in the lock.
    try writeTestFile(tmp.dir, "Library/PackageCache/com.unity.ugui@1.0.0/package.json",
        \\{"name":"com.unity.ugui","version":"1.0.0"}
    );
    const selected = try roots(io, arena, tmp.dir);
    try std.testing.expectEqual(3, selected.len);
    try std.testing.expectEqualStrings(try path.join(arena, &.{ "Library", "PackageCache", "com.unity.ugui@1.0.0" }), selected[0]);
    try std.testing.expectEqualStrings(try path.join(arena, &.{ "Library", "PackageCache", "com.example.direct@2.0.0" }), selected[1]);
    try std.testing.expectEqualStrings(try path.join(arena, &.{ "Library", "PackageCache", "com.example.indirect@1.0.0" }), selected[2]);
}

test "an upgraded project without a resolution cannot reuse its old versioned cache" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    // The lock and package manifest can still agree even after the editor switches
    // cache layouts. A missing resolution must not turn that stale directory into a hit.
    try writeTestFile(tmp.dir, "Packages/packages-lock.json",
        \\{"dependencies":{"com.example.widgets":{"source":"registry","version":"1.0.0"}}}
    );
    try writeTestFile(tmp.dir, "Library/PackageCache/com.example.widgets@1.0.0/package.json",
        \\{"name":"com.example.widgets","version":"1.0.0"}
    );
    try writeTestFile(tmp.dir, "ProjectSettings/ProjectVersion.txt", "m_EditorVersion: 2022.3.62f1\r\n");
    try std.testing.expectEqual(1, (try roots(io, arena, tmp.dir)).len);
    try writeTestFile(tmp.dir, "ProjectSettings/ProjectVersion.txt", "m_EditorVersion: 6000.0.71f1\n");
    try std.testing.expectEqual(0, (try roots(io, arena, tmp.dir)).len);
    try writeTestFile(tmp.dir, "ProjectSettings/ProjectVersion.txt", "m_EditorVersion: 7000.0.0a12\n");
    try std.testing.expectEqual(0, (try roots(io, arena, tmp.dir)).len);
    try writeTestFile(tmp.dir, "ProjectSettings/ProjectVersion.txt", "m_EditorVersion: 2022.3.62-unknown\n");
    try std.testing.expectEqual(0, (try roots(io, arena, tmp.dir)).len);
}

test "a hashed registry install requires a matching resolution in this project" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    // A cached Git checkout can declare the same package name and version as the
    // registry install. Unity's resolution identifies which directory it actually uses.
    try writeTestFile(tmp.dir, "Packages/packages-lock.json",
        \\{"dependencies":{"com.example.widgets":{"source":"registry","version":"1.0.0"}}}
    );
    const active = "Library/PackageCache/com.example.widgets@7d48783e7b8c";
    try writeTestFile(tmp.dir, active ++ "/package.json",
        \\{"name":"com.example.widgets","version":"1.0.0","_fingerprint":"7d48783e7b8cfcee5f8ef9ba787ed0d9dad4ebca"}
    );
    try writeTestFile(tmp.dir, "Library/PackageCache/com.example.widgets@1ed7161fa923/package.json",
        \\{"name":"com.example.widgets","version":"1.0.0","_fingerprint":"1ed7161fa923837e22c4e6907cdd46df90f1fb8f"}
    );
    try std.testing.expectEqual(0, (try roots(io, arena, tmp.dir)).len);

    var output: Output = .{
        .name = "com.example.widgets",
        .source = "registry",
        .version = "1.0.0",
        .resolvedPath = try tmp.dir.realPathFileAlloc(io, active, arena),
        .fingerprint = "7d48783e7b8cfcee5f8ef9ba787ed0d9dad4ebca",
    };
    try writeTestOutput(arena, tmp.dir, "com.example.widgets@1.0.0", output);
    const selected = try roots(io, arena, tmp.dir);
    try std.testing.expectEqual(1, selected.len);
    try std.testing.expectEqualStrings(try path.join(arena, &.{ "Library", "PackageCache", "com.example.widgets@7d48783e7b8c" }), selected[0]);

    // A copied resolution with the same basename does not prove a local install.
    output.resolvedPath = try path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "other", active });
    try writeTestOutput(arena, tmp.dir, "com.example.widgets@1.0.0", output);
    try std.testing.expectEqual(0, (try roots(io, arena, tmp.dir)).len);
}

test "a Git subdirectory follows the locked commit even when the requested branch has not changed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    // Unity 6 fingerprints a package subdirectory separately from the repository root.
    const request = "https://example.invalid/packages.git?path=/src/UniTask/Assets/Plugins/UniTask#main";
    const active = "Library/PackageCache/com.cysharp.unitask@bf35135da627";
    try writeTestFile(tmp.dir, active ++ "/package.json",
        \\{"name":"com.cysharp.unitask","version":"2.5.11","_fingerprint":"bf35135da62750c7f9ebbe83d45b9becc154624c"}
    );
    try writeTestOutput(arena, tmp.dir, "com.cysharp.unitask@" ++ request, .{
        .name = "com.cysharp.unitask",
        .source = "git",
        .version = "2.5.11",
        .resolvedPath = try tmp.dir.realPathFileAlloc(io, active, arena),
        .fingerprint = "bf35135da62750c7f9ebbe83d45b9becc154624c",
    });
    const prefix = "{\"dependencies\":{\"com.cysharp.unitask\":{\"source\":\"git\",\"version\":\"" ++ request ++ "\",\"hash\":\"";
    try writeTestFile(tmp.dir, "Packages/packages-lock.json", prefix ++ "a77a1b4a89824fb6df293099de3060daf2a432c1\"}}}");
    try std.testing.expectEqual(1, (try roots(io, arena, tmp.dir)).len);

    // Switching branches in the project can leave an older installation on disk.
    try writeTestFile(tmp.dir, "Packages/packages-lock.json", prefix ++ "0000000000000000000000000000000000000001\"}}}");
    try std.testing.expectEqual(0, (try roots(io, arena, tmp.dir)).len);
}

test "a lock cannot select directories outside the project through paths or links" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();

    const project = try tmp.dir.createDirPathOpen(io, "Project", .{});
    defer project.close(io);
    try writeTestFile(project, "Packages/packages-lock.json",
        \\{"dependencies":{
        \\  "../../../Outside/escape":{"source":"registry","version":"1.0.0"},
        \\  "com.example.link":{"source":"registry","version":"1.0.0"},
        \\  "com.example.file":{"source":"registry","version":"1.0.0"}
        \\}}
    );
    try writeTestFile(tmp.dir, "Outside/escape@1.0.0/package.json",
        \\{"name":"../../../Outside/escape","version":"1.0.0"}
    );
    try writeTestFile(tmp.dir, "Outside/linked/package.json",
        \\{"name":"com.example.link","version":"1.0.0"}
    );
    try writeTestFile(tmp.dir, "Outside/manifest.json",
        \\{"name":"com.example.file","version":"1.0.0"}
    );
    try project.createDirPath(io, "Library/PackageCache/com.example.file@1.0.0");
    // Both a package directory and its manifest can be a symlink in a copied project.
    project.symLink(io, "../../../Outside/linked", "Library/PackageCache/com.example.link@1.0.0", .{ .is_directory = true }) catch |err| switch (err) {
        error.PermissionDenied, error.AccessDenied => if (@import("builtin").os.tag == .windows) return error.SkipZigTest else return err,
        else => return err,
    };
    try project.symLink(io, "../../../../Outside/manifest.json", "Library/PackageCache/com.example.file@1.0.0/package.json", .{});
    try std.testing.expectEqual(0, (try roots(io, memory.allocator(), project)).len);
}

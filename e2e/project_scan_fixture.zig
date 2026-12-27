const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const path = std.fs.path;

const embedded = "com.example.embedded";
const active = "com.example.active";
const cache = "Library/PackageCache/";
const embedded_root = "Packages/" ++ embedded;
const active_root = cache ++ active ++ "@1.2.3";
const stale_root = cache ++ active ++ "@1.0.0";
const ugui = "com.unity.ugui";
const ugui_root = cache ++ ugui;
const button_source = "Runtime/UGUI/UI/Core/Button.cs";
const button_guid = "4e29b1a8efbd4b44bb3f3716e73f07ff";
pub const button_script = ugui_root ++ "/" ++ button_source;

pub const Layout = enum { mixed, @"all-eligible" };
const Target = struct { guid: []const u8, script: ?[]const u8 };
const asset: Target = .{ .guid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .script = "Assets/BenchmarkAsset.cs" };
const package: Target = .{ .guid = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", .script = embedded_root ++ "/Runtime/BenchmarkEmbedded.cs" };
const cached: Target = .{ .guid = "cccccccccccccccccccccccccccccccc", .script = active_root ++ "/Runtime/BenchmarkCache.cs" };
const missing: Target = .{ .guid = "dddddddddddddddddddddddddddddddd", .script = null };

pub const Case = enum {
    @"no-ref",
    @"asset-hit",
    @"cache-hit",
    @"full-miss",
    @"missing-only",
    @"button-position",
    @"button-interactable",

    pub fn isButton(self: Case) bool {
        return self == .@"button-position" or self == .@"button-interactable";
    }

    pub fn targets(self: Case) []const Target {
        return switch (self) {
            .@"no-ref" => &.{},
            .@"asset-hit" => &.{asset},
            .@"cache-hit" => &.{cached},
            // The three hits distinguish a full miss from a run that skipped a search root.
            .@"full-miss" => &.{ asset, package, cached, missing },
            .@"missing-only" => &.{missing},
            .@"button-position", .@"button-interactable" => unreachable,
        };
    }
};

pub fn sha256(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn writeJson(io: Io, arena: Allocator, dir: Io.Dir, name: []const u8, value: anytype) !void {
    const json = std.json.fmt(value, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
    try dir.writeFile(io, .{ .sub_path = name, .data = try std.fmt.allocPrint(arena, "{f}\n", .{json}) });
}

pub fn prepare(io: Io, arena: Allocator, out: *Io.Writer, directory: []const u8, total: usize, layout: Layout, ugui_package: ?[]const u8) !void {
    // A benchmark must never populate or remove an existing directory.
    try Io.Dir.cwd().createDir(io, directory, if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700));
    const root = try Io.Dir.cwd().openDir(io, directory, .{});
    defer root.close(io);
    const project = try root.createDirPathOpen(io, "project", .{});
    defer project.close(io);

    const packages = total * 3 / 100;
    const current = total * 7 / 100;
    const stale = if (layout == .mixed) total * 25 / 100 else 0;
    const artifacts = if (layout == .mixed) total * 10 / 100 else 0;
    const Group = struct { name: []const u8, dir: []const u8, count: usize, has_target: bool = false };
    const groups = [_]Group{
        .{ .name = "assets", .dir = "Assets", .count = total - packages - current - stale - artifacts, .has_target = true },
        .{ .name = "packages", .dir = embedded_root, .count = packages, .has_target = true },
        .{ .name = "active", .dir = active_root, .count = current, .has_target = true },
        .{ .name = "stale", .dir = stale_root, .count = stale },
        .{ .name = "artifacts", .dir = "Library/Artifacts", .count = artifacts },
    };
    var counts: std.json.ArrayHashMap(usize) = .{};
    for (groups) |group| {
        try counts.map.put(arena, group.name, group.count);
        if (group.count != 0) try project.createDirPath(io, group.dir);
    }
    try writeJson(io, arena, project, embedded_root ++ "/package.json", .{ .name = embedded, .version = "1.0.0" });
    try writeJson(io, arena, project, active_root ++ "/package.json", .{ .name = active, .version = "1.2.3" });
    if (stale != 0) try writeJson(io, arena, project, stale_root ++ "/package.json", .{ .name = active, .version = "1.0.0" });
    for ([_]Target{ asset, package, cached }) |target| {
        const script = target.script.?;
        try project.createDirPath(io, path.dirname(script).?);
        const source = try std.fmt.allocPrint(arena, "public class {s} : UnityEngine.MonoBehaviour {{ public int value; }}\n", .{path.stem(script)});
        try project.writeFile(io, .{ .sub_path = script, .data = source });
        try project.writeFile(io, .{
            .sub_path = try std.fmt.allocPrint(arena, "{s}.meta", .{script}),
            .data = try std.fmt.allocPrint(arena, "fileFormatVersion: 2\nguid: {s}\n", .{target.guid}),
        });
    }

    const button = if (ugui_package) |source| try copyButton(io, arena, project, source) else null;
    try writeJson(io, arena, project, "Packages/manifest.json", .{ .dependencies = .{
        .@"com.example.active" = "1.2.3",
        .@"com.unity.ugui" = if (button != null) "2.0.0" else null,
    } });
    // Keeping uGUI last in lock order tests whether the CLI can skip the other active package.
    try writeJson(io, arena, project, "Packages/packages-lock.json", .{ .dependencies = .{
        .@"com.example.active" = .{ .version = "1.2.3", .depth = 0, .source = "registry", .dependencies = struct {}{}, .url = "https://packages.unity.com" },
        .@"com.example.embedded" = .{ .version = "file:" ++ embedded, .depth = 0, .source = "embedded", .dependencies = struct {}{} },
        .@"com.unity.ugui" = if (button) |b| .{ .version = "2.0.0", .depth = 0, .source = "builtin", .dependencies = b.dependencies } else null,
    } });
    for (std.enums.values(Case)) |case| {
        if (case.isButton() and button == null) continue;
        const inputs = try root.createDirPathOpen(io, try path.join(arena, &.{ "inputs", @tagName(case) }), .{});
        defer inputs.close(io);
        try inputs.writeFile(io, .{ .sub_path = "before.prefab", .data = try prefab(arena, case, false) });
        try inputs.writeFile(io, .{ .sub_path = "after.prefab", .data = try prefab(arena, case, true) });
    }

    var number: usize = 0;
    for (groups) |group| {
        const slots = group.count - @intFromBool(group.has_target);
        // Button.cs takes the last active slot without shifting GUIDs in later groups.
        const reserved = button != null and std.mem.eql(u8, group.dir, active_root);
        try writeFillers(io, project, group.dir, number, slots - @intFromBool(reserved));
        number += slots;
        try out.print("{s}: {d} .meta\n", .{ group.name, group.count });
        try out.flush();
    }
    // Only complete fixtures are available to the measure command.
    try writeJson(io, arena, root, "fixture.json", .{ .layout = layout, .meta_counts = counts, .button = if (button) |b| b.info else null });
}

fn writeFillers(io: Io, project: Io.Dir, dir: []const u8, start: usize, count: usize) !void {
    // Separate payloads and metadata exercise traversal without sharing cached file contents.
    var i: usize = 0;
    while (i < count) : (i += 128) {
        var buf: [128]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "{s}/Content/Group{d:0>3}/Set{d:0>2}", .{ dir, i / 4096, i / 128 % 32 });
        const set = try project.createDirPathOpen(io, name, .{});
        defer set.close(io);
        for (0..@min(128, count - i)) |j| {
            var file_buf: [32]u8 = undefined;
            const meta = try std.fmt.bufPrint(&file_buf, "Item{d:0>3}.txt.meta", .{j});
            try set.writeFile(io, .{ .sub_path = meta[0 .. meta.len - ".meta".len], .data = "benchmark text asset\n" });
            const data = try std.fmt.bufPrint(&buf, "fileFormatVersion: 2\nguid: {x:0>32}\n", .{start + i + j + 1});
            try set.writeFile(io, .{ .sub_path = meta, .data = data });
        }
    }
}

const Button = struct {
    dependencies: std.json.Value,
    info: struct {
        package: []const u8 = ugui,
        version: []const u8 = "2.0.0",
        source_package: []const u8,
        script_path: []const u8 = button_script,
        guid: []const u8 = button_guid,
        script_sha256: [64]u8,
        meta_sha256: [64]u8,
    },
};

fn copyButton(io: Io, arena: Allocator, project: Io.Dir, source: []const u8) !Button {
    const dir = try Io.Dir.cwd().openDir(io, source, .{});
    defer dir.close(io);
    const manifest = try dir.readFileAlloc(io, "package.json", arena, .limited(1 << 20));
    const Package = struct { name: []const u8, version: []const u8, dependencies: std.json.Value };
    const info = try std.json.parseFromSliceLeaky(Package, arena, manifest, .{ .ignore_unknown_fields = true });
    if (!std.mem.eql(u8, info.name, ugui) or !std.mem.eql(u8, info.version, "2.0.0")) return error.ExpectedUnityUI_2_0_0;
    const script = try dir.readFileAlloc(io, button_source, arena, .limited(1 << 20));
    const meta = try dir.readFileAlloc(io, button_source ++ ".meta", arena, .limited(1 << 20));
    var lines = std.mem.tokenizeAny(u8, meta, "\r\n");
    var found = false;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "guid: ")) continue;
        if (found or !std.mem.eql(u8, line, "guid: " ++ button_guid)) return error.UnexpectedButtonGuid;
        found = true;
    }
    if (!found) return error.UnexpectedButtonGuid;
    try project.createDirPath(io, path.dirname(button_script).?);
    try project.writeFile(io, .{ .sub_path = button_script, .data = script });
    try project.writeFile(io, .{ .sub_path = button_script ++ ".meta", .data = meta });
    try project.writeFile(io, .{ .sub_path = ugui_root ++ "/package.json", .data = manifest });

    // The lookup must resolve the project cache, not the editor installation.
    try project.createDirPath(io, "Library/PackageManager");
    try writeJson(io, arena, project, "Library/PackageManager/projectResolution.json", .{ .outputs = .{
        .@"com.example.active@1.2.3" = .{ .name = active, .version = "1.2.3", .source = "registry", .resolvedPath = try project.realPathFileAlloc(io, active_root, arena) },
        .@"com.unity.ugui@2.0.0" = .{ .name = ugui, .version = "2.0.0", .source = "builtin", .resolvedPath = try project.realPathFileAlloc(io, ugui_root, arena) },
    } });
    return .{ .dependencies = info.dependencies, .info = .{
        .source_package = try Io.Dir.cwd().realPathFileAlloc(io, source, arena),
        .script_sha256 = sha256(script),
        .meta_sha256 = sha256(meta),
    } };
}

fn prefab(arena: Allocator, case: Case, after: bool) ![]const u8 {
    const header = "%YAML 1.1\n%TAG !u! tag:unity3d.com,2011:\n--- !u!1 &1\nGameObject:\n";
    if (case.isButton()) {
        // A blank class identifier forces script lookup. Only one scalar changes in each pair.
        return std.fmt.allocPrint(arena, header ++
            \\  serializedVersion: 6
            \\  m_Component:
            \\  - component: {{fileID: 224}}
            \\  - component: {{fileID: 114}}
            \\  m_Layer: 5
            \\  m_Name: Benchmark
            \\  m_IsActive: 1
            \\--- !u!224 &224
            \\RectTransform:
            \\  m_GameObject: {{fileID: 1}}
            \\  m_Father: {{fileID: 0}}
            \\  m_Children: []
            \\  m_LocalPosition: {{x: {d}, y: 0, z: 0}}
            \\--- !u!114 &114
            \\MonoBehaviour:
            \\  m_GameObject: {{fileID: 1}}
            \\  m_Enabled: 1
            \\  m_Script: {{fileID: 11500000, guid: {s}, type: 3}}
            \\  m_EditorClassIdentifier:
            \\  m_Interactable: {d}
            \\  m_TargetGraphic: {{fileID: 0}}
            \\  m_OnClick:
            \\    m_PersistentCalls:
            \\      m_Calls: []
            \\
        , .{ @intFromBool(after and case == .@"button-position"), button_guid, @intFromBool(!after or case != .@"button-interactable") });
    }
    const value = @intFromBool(after);
    var data: Io.Writer.Allocating = .init(arena);
    const w = &data.writer;
    try w.writeAll(header ++ "  m_Name: Benchmark\n  m_Component:\n  - component: {fileID: 4}\n");
    for (0..case.targets().len) |i| try w.print("  - component: {{fileID: {d}}}\n", .{100 + i});
    try w.print(
        \\--- !u!4 &4
        \\Transform:
        \\  m_GameObject: {{fileID: 1}}
        \\  m_Father: {{fileID: 0}}
        \\  m_Children: []
        \\  m_LocalPosition: {{x: {d}, y: 0, z: 0}}
        \\
    , .{value});
    for (case.targets(), 0..) |target, i| try w.print(
        \\--- !u!114 &{d}
        \\MonoBehaviour:
        \\  m_GameObject: {{fileID: 1}}
        \\  m_Script: {{fileID: 11500000, guid: {s}, type: 3}}
        \\  value: {d}
        \\
    , .{ 100 + i, target.guid, value });
    return data.written();
}

//! Shared display-name resolution for render_tree / render_html.
const std = @import("std");
const core = @import("core");
const model = core.model;

pub fn objectName(o: model.ObjectDiff, resolved: ?*const core.json.Resolver) []const u8 {
    if (o.name.len != 0) return o.name;
    if (o.kind == .prefab_instance) {
        if (o.source_guid) |g| if (resolved) |r| if (r.get(g)) |p| {
            return std.fs.path.stem(p);
        };
        return "Prefab Instance";
    }
    return "(GameObject)";
}

/// Priority: guid-resolved script name > m_EditorClassIdentifier class name > type name.
pub fn componentName(c: model.ComponentDiff, resolved: ?*const core.json.Resolver) []const u8 {
    if (c.script_guid) |g| if (resolved) |r| if (r.get(g)) |p| {
        return std.fs.path.stem(p);
    };
    return c.class_name orelse c.type_name;
}

/// How a reference value reads. Renderers switch on this and keep only their
/// own escaping and decoration (e.g. the "(built-in)" suffix).
pub const RefDisplay = union(enum) {
    /// External ref resolved through the .meta index; reads as the asset path.
    path: []const u8,
    /// Ref into Unity's built-in resource files; reads as the object name.
    builtin: []const u8,
    /// Unresolved external ref; reads as "guid:<guid>".
    guid: []const u8,
    /// fileID 0, Unity's null reference; the Inspector shows it as None.
    none,
    /// Any other local ref; reads as "#<fileID>".
    file_id: i64,
};

/// Resolution ladder for reference values: resolved asset path > built-in
/// object name > raw guid > None for fileID 0 > local fileID. Single Zig
/// source of truth for both CLI renderers; the extension's formatValue
/// mirrors the same ladder (guarded by its parity tests).
pub fn refDisplay(r: model.Ref, resolved: ?*const core.json.Resolver) RefDisplay {
    if (r.guid) |g| {
        if (resolved) |rr| if (rr.get(g)) |p| return .{ .path = p };
        if (builtin_refs.name(g, r.file_id)) |n| return .{ .builtin = n };
        return .{ .guid = g };
    }
    if (r.file_id == 0) return .none;
    return .{ .file_id = r.file_id };
}

// A GUID identifies a file, not the individual sprites or meshes inside it.
// Only numeric details are written here, so HTML and text can share this suffix.
pub fn writeRefDetail(w: *std.Io.Writer, node: *const model.Node, other: ?*const model.Node, resolved: ?*const core.json.Resolver) !void {
    const a = model.Node.asRef(node) orelse return;
    const b = model.Node.asRef(other) orelse return;
    if (a.guid) |guid| {
        if (!std.mem.eql(u8, guid, b.guid orelse return)) return;
        if (a.file_id != b.file_id and refDisplay(a, resolved) != .builtin) try w.print(" #{d}", .{a.file_id});
    } else if (b.guid != null) return;
    if (a.type_id != b.type_id) {
        if (a.type_id) |id| try w.print(" (type {d})", .{id}) else try w.writeAll(" (type —)");
    }
}

/// The tree and HTML reports show only the pruned tree. In particular, an
/// unchanged script elsewhere on the same GameObject never gets a heading.
pub fn reportGuids(arena: std.mem.Allocator, res: model.DiffResult) ![][]const u8 {
    var refs: ReportRefs = .{ .arena = arena };
    for (res.roots) |o| try refs.object(o);
    for (res.loose) |c| try refs.component(c);
    return refs.guids.keys();
}

const ReportRefs = struct {
    arena: std.mem.Allocator,
    guids: std.StringArrayHashMapUnmanaged(void) = .empty,

    fn add(self: *ReportRefs, guid: ?[]const u8) !void {
        if (guid) |g| try self.guids.put(self.arena, g, {});
    }

    fn object(self: *ReportRefs, o: model.ObjectDiff) std.mem.Allocator.Error!void {
        if (o.kind == .prefab_instance) try self.add(o.source_guid);
        for (o.overrides) |ov| try self.field(ov.status, ov.before, ov.after);
        for (o.components) |c| try self.component(c);
        for (o.children) |child| try self.object(child);
    }

    fn component(self: *ReportRefs, c: model.ComponentDiff) !void {
        try self.add(c.script_guid);
        for (c.fields) |f| try self.field(f.status, f.before, f.after);
    }

    fn field(self: *ReportRefs, status: model.Status, before: ?*const model.Node, after: ?*const model.Node) !void {
        // Composite values render as placeholders, not as their nested references.
        if (status == .removed or status == .modified) {
            if (model.Node.asRef(before)) |r| try self.add(r.guid);
        }
        if (status == .added or status == .modified) {
            if (model.Node.asRef(after)) |r| try self.add(r.guid);
        }
    }
};

/// Iterator over the consecutive same-group runs of an override list; each
/// run renders as one card. The single place that derives group boundaries
/// from `.group`, relying on the core invariant that same-group rows are
/// contiguous (pinned by a test in core/src/diff_overrides.zig).
pub const OverrideGroups = struct {
    rest: []const model.OverrideDiff,

    /// Rows of the next group, or null when exhausted. Never empty:
    /// `group[0].group` is the group's heading name.
    pub fn next(it: *OverrideGroups) ?[]const model.OverrideDiff {
        if (it.rest.len == 0) return null;
        var end: usize = 1;
        while (end < it.rest.len and std.mem.eql(u8, it.rest[end].group, it.rest[0].group)) end += 1;
        const group = it.rest[0..end];
        it.rest = it.rest[end..];
        return group;
    }
};

pub fn overrideGroups(overrides: []const model.OverrideDiff) OverrideGroups {
    return .{ .rest = overrides };
}

/// Heading status for one group slice yielded by `overrideGroups`: the rows'
/// shared status if uniform, modified if mixed.
pub fn groupHeadingStatus(group: []const model.OverrideDiff) model.Status {
    const first = group[0].status;
    for (group[1..]) |ov| {
        if (ov.status != first) return .modified;
    }
    return first;
}

/// Number of consecutive-group cards the overrides collapse into.
pub fn overrideGroupCount(overrides: []const model.OverrideDiff) usize {
    var groups = overrideGroups(overrides);
    var n: usize = 0;
    while (groups.next() != null) n += 1;
    return n;
}

/// Unresolved references worth advertising --project for. Built-ins are
/// excluded: they display by name, and no .meta on disk could resolve them.
pub fn unresolvedCount(res: model.DiffResult) usize {
    var n: usize = 0;
    for (res.unresolved_guids) |g| {
        if (!builtin_refs.isBuiltinGuid(g)) n += 1;
    }
    return n;
}

const builtin_refs = @import("builtin_refs.zig");

test "overrideGroups splits contiguous rows at each group-name change" {
    const rows = [_]model.OverrideDiff{
        .{ .group = "Transform", .label = "m_LocalPosition.x", .status = .modified, .before = null, .after = null },
        .{ .group = "Transform", .label = "m_LocalPosition.y", .status = .added, .before = null, .after = null },
        .{ .group = "Overrides", .label = "maxHp", .status = .added, .before = null, .after = null },
    };
    var groups = overrideGroups(&rows);

    // First run: both Transform rows in input order.
    const transform = groups.next().?;
    try std.testing.expectEqual(@as(usize, 2), transform.len);
    try std.testing.expectEqualStrings("m_LocalPosition.x", transform[0].label);
    try std.testing.expectEqualStrings("m_LocalPosition.y", transform[1].label);
    // Mixed statuses within the group read as modified on the heading.
    try std.testing.expectEqual(model.Status.modified, groupHeadingStatus(transform));

    // Second run: the single Overrides row; a uniform group keeps its status.
    const overrides = groups.next().?;
    try std.testing.expectEqual(@as(usize, 1), overrides.len);
    try std.testing.expectEqualStrings("Overrides", overrides[0].group);
    try std.testing.expectEqual(model.Status.added, groupHeadingStatus(overrides));

    try std.testing.expectEqual(@as(?[]const model.OverrideDiff, null), groups.next());
    // The card count is exactly the number of runs the iterator yields.
    try std.testing.expectEqual(@as(usize, 2), overrideGroupCount(&rows));
}

test "unresolvedCount ignores built-in guids" {
    var guids = [_][]const u8{ "abc123", builtin_refs.builtin_extra_guid };
    const res: model.DiffResult = .{
        .roots = &.{},
        .loose = &.{},
        .unresolved_guids = &guids,
        .needed_sources = &.{},
    };
    try std.testing.expectEqual(@as(usize, 1), unresolvedCount(res));
}

// refDisplay decision table, shared by render_tree's writeValueText and
// render_html's writeValue (and mirrored by the extension's formatValue).

test "refDisplay: formats resolved, built-in, local, and null refs" {
    var resolver = core.json.Resolver.init(std.testing.allocator);
    defer resolver.deinit();
    try resolver.put("abc123", "Assets/Materials/Fixture.mat");
    try std.testing.expectEqualStrings(
        "Assets/Materials/Fixture.mat",
        refDisplay(.{ .file_id = 2100000, .guid = "abc123", .type_id = 2 }, &resolver).path,
    );
    try std.testing.expectEqualStrings(
        "Cube",
        refDisplay(.{ .file_id = 10202, .guid = builtin_refs.default_resources_guid, .type_id = 0 }, null).builtin,
    );
    try std.testing.expectEqualStrings(
        builtin_refs.default_resources_guid,
        refDisplay(.{ .file_id = 424242, .guid = builtin_refs.default_resources_guid, .type_id = 0 }, null).guid,
    );
    var unresolved = core.json.Resolver.init(std.testing.allocator);
    defer unresolved.deinit();
    try std.testing.expectEqualStrings(
        "abc123",
        refDisplay(.{ .file_id = 2100000, .guid = "abc123", .type_id = 2 }, &unresolved).guid,
    );
    try std.testing.expectEqual(RefDisplay.none, refDisplay(.{ .file_id = 0 }, null));
    try std.testing.expectEqual(@as(i64, 42), refDisplay(.{ .file_id = 42 }, null).file_id);
}

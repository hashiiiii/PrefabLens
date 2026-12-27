// PrefabInstance override diff: m_Modifications rows keyed by target+propertyPath,
// plus placement/structural summaries for instances present on only one side.
const std = @import("std");
const model = @import("model.zig");
const inspector = @import("inspector.zig");
const prefab = @import("prefab.zig");
const testing = std.testing;

const Node = model.Node;
const Status = model.Status;

test "diff: modified instance overrides are sorted group-contiguous, Transform first" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before =
        \\--- !u!1001 &1001
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications:
        \\    - target: {fileID: 7, guid: aaa, type: 3}
        \\      propertyPath: rangeMin
        \\      value: 1
        \\      objectReference: {fileID: 0}
        \\    - target: {fileID: 7, guid: aaa, type: 3}
        \\      propertyPath: m_LocalPosition.x
        \\      value: 0
        \\      objectReference: {fileID: 0}
        \\    - target: {fileID: 7, guid: aaa, type: 3}
        \\      propertyPath: maxHp
        \\      value: 100
        \\      objectReference: {fileID: 0}
        \\  m_SourcePrefab: {fileID: 100100000, guid: aaa, type: 3}
    ;
    // Raw YAML order is Overrides, Transform, Overrides: input with non-contiguous groups.
    const after =
        \\--- !u!1001 &1001
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications:
        \\    - target: {fileID: 7, guid: aaa, type: 3}
        \\      propertyPath: rangeMin
        \\      value: 2
        \\      objectReference: {fileID: 0}
        \\    - target: {fileID: 7, guid: aaa, type: 3}
        \\      propertyPath: m_LocalPosition.x
        \\      value: 5
        \\      objectReference: {fileID: 0}
        \\    - target: {fileID: 7, guid: aaa, type: 3}
        \\      propertyPath: maxHp
        \\      value: 150
        \\      objectReference: {fileID: 0}
        \\  m_SourcePrefab: {fileID: 100100000, guid: aaa, type: 3}
    ;
    const diffmod = @import("diff.zig");
    const fd = try diffmod.compute(arena, before, after);
    const d = diffmod.findDoc(fd, 1001).?;
    try testing.expectEqual(model.Status.modified, d.component.status);
    try testing.expectEqual(@as(usize, 3), d.overrides.len);
    try testing.expectEqualStrings("Transform", d.overrides[0].group);
    try testing.expectEqualStrings("Overrides", d.overrides[1].group);
    try testing.expectEqualStrings("Overrides", d.overrides[2].group);
    // Within Overrides, keep the original relative order (rangeMin before maxHp).
    try testing.expectEqualStrings("Range Min", d.overrides[1].label);
    try testing.expectEqualStrings("Max Hp", d.overrides[2].label);
}

test "diff: duplicate sole-side modifications keep the last value" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try @import("parser.zig").parse(arena,
        \\--- !u!1001 &1001
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications:
        \\    - target: {fileID: 7, guid: aaa, type: 3}
        \\      propertyPath: maxHp
        \\      value: 100
        \\    - target: {fileID: 7, guid: aaa, type: 3}
        \\      propertyPath: maxHp
        \\      value: 200
    );

    const overrides = try soleInstanceOverrides(arena, &docs[0], .added);
    try testing.expectEqual(@as(usize, 1), overrides.len);
    try testing.expectEqualStrings("200", overrides[0].after.?.scalar);
}

const Mod = prefab.Modification;

fn collectMods(arena: std.mem.Allocator, doc: *const model.Document) ![]Mod {
    // Nested instances append the outer modification last. Both the original
    // and the expanded view must compare the effective value of each property.
    var mods: std.StringArrayHashMapUnmanaged(Mod) = .empty;
    var iterator = prefab.modifications(doc);
    while (iterator.next()) |modification| try mods.put(arena, try modification.key(arena), modification);
    return mods.values();
}

fn nodeEqlOpt(a: ?*const Node, b: ?*const Node) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return Node.eql(a.?, b.?);
}

fn makeOverride(arena: std.mem.Allocator, property_path: []const u8, status: Status, before: ?*const Node, after: ?*const Node) !model.OverrideDiff {
    return .{
        .group = inspector.groupOf(property_path),
        .label = try inspector.displayPath(arena, property_path),
        .status = status,
        .before = before,
        .after = after,
    };
}

pub fn sourceChanged(before: *const model.Document, after: *const model.Document) bool {
    return !nodeEqlOpt(before.body.get("m_SourcePrefab"), after.body.get("m_SourcePrefab"));
}

pub fn diffOverrides(arena: std.mem.Allocator, before_doc: ?*const model.Document, after_doc: *const model.Document) ![]model.OverrideDiff {
    var out: std.ArrayList(model.OverrideDiff) = .empty;
    if (before_doc) |before| {
        if (sourceChanged(before, after_doc)) {
            const old_source = before.body.get("m_SourcePrefab");
            const new_source = after_doc.body.get("m_SourcePrefab");
            const status: Status = if (old_source == null) .added else if (new_source == null) .removed else .modified;
            try out.append(arena, try makeOverride(arena, "m_SourcePrefab", status, old_source, new_source));
        }
    }
    const after_mods = try collectMods(arena, after_doc);
    const before_mods: []Mod = if (before_doc) |bd| try collectMods(arena, bd) else &.{};

    var before_map = std.StringHashMap(Mod).init(arena);
    for (before_mods) |m| try before_map.put(try m.key(arena), m);

    var seen = std.StringHashMap(void).init(arena);
    for (after_mods) |am| {
        const key = try am.key(arena);
        try seen.put(key, {});
        if (inspector.isHidden(am.property_path)) continue;
        const av: ?*const Node = am.effectiveValue();
        if (before_map.get(key)) |bm| {
            const bv: ?*const Node = bm.effectiveValue();
            if (nodeEqlOpt(bv, av)) continue;
            if (std.mem.eql(u8, am.property_path, "m_Name") and !inspector.shouldEmitNameOverride(.modified, bv, av)) continue;
            try out.append(arena, try makeOverride(arena, am.property_path, .modified, bv, av));
        } else {
            if (std.mem.eql(u8, am.property_path, "m_Name") and !inspector.shouldEmitNameOverride(.added, null, av)) continue;
            try out.append(arena, try makeOverride(arena, am.property_path, .added, null, av));
        }
    }
    // removed: deterministic in before-side order.
    for (before_mods) |bm| {
        if (seen.contains(try bm.key(arena))) continue;
        if (inspector.isHidden(bm.property_path)) continue;
        const bv = bm.effectiveValue();
        if (std.mem.eql(u8, bm.property_path, "m_Name") and !inspector.shouldEmitNameOverride(.removed, bv, null)) continue;
        try out.append(arena, try makeOverride(arena, bm.property_path, .removed, bv, null));
    }
    try appendStructuralSummaries(arena, &out, before_doc, after_doc);
    sortByGroup(out.items);
    return out.toOwnedSlice(arena);
}

// Stable sort by group (Transform → GameObject → Overrides).
// The renderer emits headings assuming rows of the same group are contiguous, so
// rebundle the raw m_Modifications order by group.
fn groupRank(group: []const u8) u2 {
    if (std.mem.eql(u8, group, "Transform")) return 0;
    if (std.mem.eql(u8, group, "GameObject")) return 1;
    return 2;
}

fn sortByGroup(overrides: []model.OverrideDiff) void {
    const Ctx = struct {
        fn lessThan(_: void, a: model.OverrideDiff, b: model.OverrideDiff) bool {
            const ra = groupRank(a.group);
            const rb = groupRank(b.group);
            if (ra != rb) return ra < rb;
            // Equal rank (catch-all) tie-breaks by group name, keeping same-group
            // contiguity even as groupOf gains unknown group names.
            return std.mem.order(u8, a.group, b.group) == .lt;
        }
    };
    std.sort.block(model.OverrideDiff, overrides, {}, Ctx.lessThan);
}

const Placement = struct { prefix: []const u8, label: []const u8, comps: []const []const u8 };
const placements = [_]Placement{
    .{ .prefix = "m_LocalPosition", .label = "Position", .comps = &.{ "x", "y", "z" } },
    .{ .prefix = "m_LocalRotation", .label = "Rotation", .comps = &.{ "x", "y", "z", "w" } },
    .{ .prefix = "m_LocalScale", .label = "Scale", .comps = &.{ "x", "y", "z" } },
};

fn placementAxis(p: Placement, path: []const u8) ?usize {
    const suffix = std.mem.cutPrefix(u8, path, p.prefix) orelse return null;
    const name = std.mem.cutPrefix(u8, suffix, ".") orelse return null;
    for (p.comps, 0..) |axis, i| if (std.mem.eql(u8, axis, name)) return i;
    return null;
}

// Full override enumeration for an instance present on only one side (added/removed).
// Values go on after if added, on before if removed.
pub fn soleInstanceOverrides(arena: std.mem.Allocator, doc: *const model.Document, status: Status) ![]model.OverrideDiff {
    return soleOverridesFromMods(arena, doc, try collectMods(arena, doc), status, null);
}

// Leftover rows of an expanded instance (for instantiate): drop mods applied to the
// synthesis, keep only the unapplied ones in the usual degraded view (don't drop silently).
pub fn leftoverOverrides(arena: std.mem.Allocator, doc: *const model.Document, status: Status, previous: ?*const model.Document, applied: *const std.StringHashMapUnmanaged(void)) ![]model.OverrideDiff {
    const all = try collectMods(arena, doc);
    var kept: std.ArrayList(Mod) = .empty;
    for (all) |m| {
        if (applied.contains(try m.key(arena))) continue;
        try kept.append(arena, m);
    }
    return soleOverridesFromMods(arena, doc, kept.items, status, previous);
}

fn soleOverridesFromMods(arena: std.mem.Allocator, doc: *const model.Document, mods: []Mod, status: Status, previous: ?*const model.Document) ![]model.OverrideDiff {
    var out: std.ArrayList(model.OverrideDiff) = .empty;

    // Placement summary: a single synthesized row if all components are present.
    var consumed: [placements.len]bool = @splat(false);
    for (placements, 0..) |p, pi| {
        var vals: [4][]const u8 = undefined;
        // Deduplication guarantees at most one value per axis on one target.
        // If several targets contribute, preserve their individual rows.
        var first: ?Mod = null;
        var count: usize = 0;
        for (mods) |m| {
            const axis = placementAxis(p, m.property_path) orelse continue;
            if (first == null) first = m;
            if (!m.sameTarget(first.?)) break;
            vals[axis] = Node.asScalar(m.effectiveValue()) orelse break;
            count += 1;
        } else {
            if (count != p.comps.len) continue;
            consumed[pi] = true;
            const n = try inspector.joinedScalarNode(arena, vals[0..p.comps.len]);
            try out.append(arena, .{
                .group = "Transform",
                .label = p.label,
                .status = status,
                .before = if (status == .removed) n else null,
                .after = if (status == .added) n else null,
            });
        }
    }

    for (mods) |m| {
        if (inspector.isHidden(m.property_path)) continue;
        const v = m.effectiveValue();
        if (std.mem.eql(u8, m.property_path, "m_Name") and !inspector.shouldEmitNameOverride(
            status,
            if (status == .removed) v else null,
            if (status == .added) v else null,
        )) continue;
        const in_consumed = blk: {
            for (placements, 0..) |p, pi| {
                if (consumed[pi] and placementAxis(p, m.property_path) != null) break :blk true;
            }
            break :blk false;
        };
        if (in_consumed) continue;
        try out.append(arena, try makeOverride(
            arena,
            m.property_path,
            status,
            if (status == .removed) v else null,
            if (status == .added) v else null,
        ));
    }
    if (status == .added) {
        try appendStructuralSummaries(arena, &out, previous, doc);
    } else {
        try appendStructuralSummaries(arena, &out, doc, null);
    }
    sortByGroup(out.items);
    return out.toOwnedSlice(arena);
}

fn modificationSeq(doc: ?*const model.Document, key: []const u8) []*Node {
    const owner = doc orelse return &.{};
    const list = Node.get(owner.body.get("m_Modification"), key) orelse return &.{};
    return if (list.* == .seq) list.seq else &.{};
}

fn structuralLabel(arena: std.mem.Allocator, field: model.FieldDiff) ![]const u8 {
    const path = try inspector.displayPath(arena, field.path);
    const before = Node.asRef(field.before) orelse return path;
    const after = Node.asRef(field.after) orelse return path;
    // The human-readable renderers normally show only the asset path for an
    // external reference. Two subobjects of that asset would look identical.
    if (before.file_id != after.file_id and before.guid != null and after.guid != null and
        std.mem.eql(u8, before.guid.?, after.guid.?))
        return std.fmt.allocPrint(arena, "{s} (#{d} → #{d})", .{ path, before.file_id, after.file_id });
    return path;
}

fn appendStructuralSummaries(arena: std.mem.Allocator, out: *std.ArrayList(model.OverrideDiff), before_doc: ?*const model.Document, after_doc: ?*const model.Document) !void {
    const keys = [_]struct { key: []const u8, label: []const u8 }{
        .{ .key = "m_AddedGameObjects", .label = "Added GameObjects" },
        .{ .key = "m_AddedComponents", .label = "Added Components" },
        .{ .key = "m_RemovedComponents", .label = "Removed Components" },
        .{ .key = "m_RemovedGameObjects", .label = "Removed GameObjects" },
    };
    for (keys) |e| {
        const before = modificationSeq(before_doc, e.key);
        const after = modificationSeq(after_doc, e.key);
        if (before.len == after.len) {
            // Counts cannot distinguish a replaced reference, a new owner or
            // an insertion-index change. Preserve the actual leaf values.
            var fields: std.ArrayList(model.FieldDiff) = .empty;
            try @import("diff.zig").diffSeq(arena, &fields, e.label, before, after);
            for (fields.items) |field| try out.append(arena, .{
                .group = "Overrides",
                .label = try structuralLabel(arena, field),
                .status = field.status,
                .before = field.before,
                .after = field.after,
            });
            continue;
        }
        // Count from the surviving side: if the whole instance is removed, emit the before count.
        const count = if (after_doc != null) after.len else before.len;
        try out.append(arena, .{
            .group = "Overrides",
            .label = try std.fmt.allocPrint(arena, "{s} ({d})", .{ e.label, count }),
            .status = if (after.len > before.len) .added else .removed,
            .before = null,
            .after = null,
        });
    }
}

test "diff: placement axes from separate targets cannot form a vector" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    // Grouping only by path used to invent a position that belonged to neither target.
    const docs = try @import("parser.zig").parse(arena,
        \\--- !u!1001 &1
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications:
        \\    - target: {fileID: 7, guid: aaa, type: 3}
        \\      propertyPath: m_LocalPosition.x
        \\      value: 1
        \\    - target: {fileID: 7, guid: bbb, type: 3}
        \\      propertyPath: m_LocalPosition.y
        \\      value: 2
        \\    - target: {fileID: 7, guid: aaa, type: 3}
        \\      propertyPath: m_LocalPosition.z
        \\      value: 3
    );
    const overrides = try soleInstanceOverrides(arena, &docs[0], .added);
    try testing.expectEqual(3, overrides.len);
    try testing.expectEqualStrings("1", overrides[0].after.?.scalar);
    try testing.expectEqualStrings("2", overrides[1].after.?.scalar);
    try testing.expectEqualStrings("3", overrides[2].after.?.scalar);
}

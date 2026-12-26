const std = @import("std");
const model = @import("model.zig");
const prefab = @import("prefab.zig");
const chain = @import("tree_chain.zig");
const order = @import("tree_order.zig");
const FlatDiff = @import("diff.zig").FlatDiff;
const Index = chain.Index;
const Objects = std.AutoHashMap(i64, model.ObjectDiff);

// The Inspector hides the serialization links. Compare them before pruning the
// tree, while both versions of a moved object's parent are still available.
pub fn addChanges(arena: std.mem.Allocator, fd: FlatDiff, current: *Index, objects: *Objects) !void {
    var previous = Index{ .doc_by_id = fd.before_by_id };
    var roots: std.ArrayList(i64) = .empty;
    const legacy = order.sceneRootsDoc(fd) == null;
    for (fd.after) |*doc| {
        if (doc.stripped) continue;
        const instance = doc.class_id == 1001;
        if (!instance and doc.class_id != 1 and !prefab.isTransformClass(doc.class_id)) continue;
        const old = previous.structuralDoc(doc.file_id) orelse continue;
        if (old.stripped or old.class_id != doc.class_id) continue;
        if (doc.class_id == 1) {
            try listChanges(arena, current, objects, old, doc, .components);
            continue;
        }
        if (!instance) try listChanges(arena, current, objects, old, doc, .children);

        const from = parentId(old) orelse continue;
        const to = parentId(doc) orelse continue;
        const id = if (instance) doc.file_id else chain.gameObjectIdOfComponent(doc) orelse continue;
        if (from == to) {
            // Only roots with an explicit position in both versions have a
            // comparable order. Newly added roots and reparenting shift indices.
            if (legacy and from == 0 and order.rootOrderOf(current, id) != null and order.rootOrderOf(&previous, id) != null)
                try roots.append(arena, id);
            continue;
        }
        const object = objects.getPtr(id) orelse continue;
        var before = try parentName(arena, &previous, from);
        var after = try parentName(arena, current, to);
        // Identically named objects (or two descendants of one prefab) are distinct parents.
        if (std.mem.eql(u8, before, after)) {
            before = try std.fmt.allocPrint(arena, "{s} (#{d})", .{ before, from });
            after = try std.fmt.allocPrint(arena, "{s} (#{d})", .{ after, to });
        }
        try record(arena, object, "Parent", before, after);
    }
    if (roots.items.len < 2) return;
    var old_roots = try roots.clone(arena);
    try order.orderRoots(arena, &previous, fd, &old_roots);
    try order.orderRoots(arena, current, fd, &roots);
    for (old_roots.items, roots.items) |prior_id, id| {
        if (prior_id == id) continue;
        const object = objects.getPtr(id) orelse continue;
        const from = order.rootOrderOf(&previous, id) orelse continue;
        const to = order.rootOrderOf(current, id) orelse continue;
        if (from != to) try recordIndex(arena, object, "Sibling Index", from, to);
    }
}

fn parentId(doc: *model.Document) ?i64 {
    if (doc.class_id == 1001) return chain.refFileId(model.Node.get(doc.body.get("m_Modification"), "m_TransformParent"));
    return chain.refFileId(doc.body.get("m_Father"));
}

fn parentName(arena: std.mem.Allocator, idx: *Index, transform: i64) ![]const u8 {
    if (transform == 0) return "(Root)";
    if (chain.ownerNodeIdOfTransform(idx, transform)) |id| {
        if (idx.structuralDoc(id)) |owner| {
            const name = if (owner.class_id == 1001)
                chain.modificationValue(idx, id, "m_Name")
            else
                model.Node.asScalar(owner.body.get("m_Name"));
            if (name) |value| if (value.len != 0) return value;
        }
    }
    return std.fmt.allocPrint(arena, "Transform #{d}", .{transform});
}

const ListKind = enum {
    children,
    components,

    fn id(kind: ListKind, item: *model.Node) ?i64 {
        return chain.refFileId(if (kind == .components) item.get("component") else item);
    }
};

fn listChanges(arena: std.mem.Allocator, idx: *Index, objects: *Objects, old: *model.Document, doc: *model.Document, kind: ListKind) !void {
    const key: []const u8 = if (kind == .components) "m_Component" else "m_Children";
    const before = old.body.get(key) orelse return;
    const after = doc.body.get(key) orelse return;
    if (before.* != .seq or after.* != .seq) return;
    if (before.seq.len < 2 or after.seq.len < 2 or model.Node.eql(before, after)) return;

    // Rank only common entries so insertions, removals and reparenting cannot
    // create a cascade of false moves. Display actual Unity indices.
    const Position = struct { index: usize = 0, rank: ?usize = null };
    var positions: std.AutoHashMapUnmanaged(i64, Position) = .empty;
    for (after.seq) |child| {
        const id = kind.id(child) orelse continue;
        try positions.put(arena, id, .{});
    }
    var rank: usize = 0;
    for (before.seq, 0..) |child, i| {
        const id = kind.id(child) orelse continue;
        const pos = positions.getPtr(id) orelse continue;
        pos.* = .{ .index = i, .rank = rank };
        rank += 1;
    }
    rank = 0;
    for (after.seq, 0..) |child, i| {
        const id = kind.id(child) orelse continue;
        const pos = positions.get(id) orelse continue;
        const old_rank = pos.rank orelse continue;
        defer rank += 1;
        if (old_rank == rank or pos.index == i) continue;
        const owner = if (kind == .components) doc.file_id else chain.ownerNodeIdOfTransform(idx, id) orelse continue;
        const object = objects.getPtr(owner) orelse continue;
        const label = if (kind == .components) blk: {
            const component = idx.structuralDoc(id) orelse continue;
            break :blk try std.fmt.allocPrint(arena, "Component Index ({s} #{d})", .{ component.type_name, id });
        } else "Sibling Index";
        try recordIndex(arena, object, label, pos.index, i);
    }
}

fn recordIndex(arena: std.mem.Allocator, object: *model.ObjectDiff, label: []const u8, from: anytype, to: @TypeOf(from)) !void {
    const before = try std.fmt.allocPrint(arena, "{d}", .{from});
    const after = try std.fmt.allocPrint(arena, "{d}", .{to});
    try record(arena, object, label, before, after);
}

pub fn placementRows(rows: []model.OverrideDiff) []model.OverrideDiff {
    for (rows, 0..) |row, i| if (!std.mem.eql(u8, row.group, "Hierarchy")) return rows[0..i];
    return rows;
}

fn record(arena: std.mem.Allocator, object: *model.ObjectDiff, label: []const u8, before: []const u8, after: []const u8) !void {
    if (object.status == .added or object.status == .removed) return;
    const values = try arena.alloc(model.Node, 2);
    values[0] = .{ .scalar = before };
    values[1] = .{ .scalar = after };
    const rows = try arena.alloc(model.OverrideDiff, object.overrides.len + 1);
    rows[0] = .{ .group = "Hierarchy", .label = label, .status = .modified, .before = &values[0], .after = &values[1] };
    @memcpy(rows[1..], object.overrides);
    object.overrides = rows;
    object.status = .modified;
}

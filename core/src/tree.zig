// Builds ObjectDiff trees with components under their owning GameObject or PrefabInstance.
// Reference traversal and Hierarchy ordering stay in tree_chain.zig and tree_order.zig so structural lookup rules are shared.
const std = @import("std");
const model = @import("model.zig");
const root = @import("root.zig");
const testing = std.testing;

const diffmod = @import("diff.zig");
const inspector = @import("inspector.zig");
const prefab = @import("prefab.zig");
const tree_chain = @import("tree_chain.zig");
const tree_order = @import("tree_order.zig");

const ComponentDiff = model.ComponentDiff;
const ObjectDiff = model.ObjectDiff;
const Index = tree_chain.Index;

// Later passes render this tree recursively, including any grafted source prefabs.
pub const max_hierarchy_depth = 256;

// Pick up the m_Name override as the instance name.
fn instanceName(idx: *Index, pi_id: i64) []const u8 {
    return tree_chain.modificationValue(idx, pi_id, "m_Name") orelse "";
}

fn goName(idx: *Index, go_id: i64) []const u8 {
    const go = idx.structuralDoc(go_id) orelse return "";
    return model.Node.asScalar(go.body.get("m_Name")) orelse "";
}

fn goFieldsToOverrides(arena: std.mem.Allocator, fields: []const model.FieldDiff) ![]model.OverrideDiff {
    var out: std.ArrayList(model.OverrideDiff) = .empty;
    for (fields) |f| {
        if (std.mem.eql(u8, f.path, "Name") and !inspector.shouldEmitNameOverride(f.status, f.before, f.after))
            continue;
        try out.append(arena, .{
            .group = "GameObject",
            .label = f.path,
            .status = f.status,
            .before = f.before,
            .after = f.after,
        });
    }
    return out.toOwnedSlice(arena);
}

pub fn build(arena: std.mem.Allocator, fd: diffmod.FlatDiff) !model.DiffResult {
    var idx = Index{
        .doc_by_id = std.AutoHashMap(i64, *model.Document).init(arena),
    };
    // Arena allocations retain old tables until the diff ends. Reserving known
    // document counts avoids copying and rehashing those tables as they grow.
    try idx.doc_by_id.ensureTotalCapacity(@intCast(@max(fd.before.len, fd.after.len)));
    // Structural-resolution docs: after preferred, removed objects fall back to before.
    for (fd.before) |*d| try idx.doc_by_id.put(d.file_id, d);
    for (fd.after) |*d| try idx.doc_by_id.put(d.file_id, d); // overwrite makes after win

    // A stripped placeholder can reuse a removed document's ID. Its links and
    // name belong to the new scene, not to the removed object.
    var previous = Index{ .doc_by_id = fd.before_by_id };

    // A component may precede its owner. Index only the documents that can
    // become tree nodes and group changed components directly with their owners.
    const Owner = struct {
        diff: *const diffmod.DocDiff,
        index: *Index,
        components: std.ArrayList(ComponentDiff) = .empty,
    };
    var owners = std.AutoHashMap(i64, Owner).init(arena);
    var go_ids: std.ArrayList(i64) = .empty;
    var pi_ids: std.ArrayList(i64) = .empty;
    for (fd.docs) |*document| {
        const d = document.component;
        switch (d.class_id) {
            1 => try go_ids.append(arena, d.file_id),
            1001 => try pi_ids.append(arena, d.file_id),
            else => continue,
        }
        try owners.put(d.file_id, .{ .diff = document, .index = if (d.status == .removed) &previous else &idx });
    }

    var loose: std.ArrayList(ComponentDiff) = .empty;
    for (fd.docs) |document| {
        const d = document.component;
        if (d.status == .unchanged or d.class_id == 1 or d.class_id == 1001) continue;
        const owner = blk: {
            const index = if (d.status == .removed) &previous else &idx;
            const doc = index.structuralDoc(d.file_id) orelse break :blk null;
            const go_id = tree_chain.gameObjectIdOfComponent(doc) orelse break :blk null;
            // An owner must resolve to a GameObject. A null or dangling reference would hide the component under a nonexistent node.
            const go_doc = index.structuralDoc(go_id) orelse break :blk null;
            if (go_doc.class_id != 1) break :blk null;
            // Stripped GameObjects do not become nodes, so their components need an owning PrefabInstance.
            // Nested instances can also be stripped. Follow the chain to the nearest instance that appears in the tree.
            const owner_id = if (go_doc.stripped) inner: {
                const pi_id = tree_chain.refFileId(go_doc.body.get("m_PrefabInstance")) orelse break :blk null;
                break :inner tree_chain.resolveInstanceChain(index, pi_id) orelse break :blk null;
            } else go_id;
            break :blk owners.getPtr(owner_id);
        };
        if (owner) |node| {
            try node.components.append(arena, d);
        } else {
            // No owning GameObject/PrefabInstance -> loose (ScriptableObject etc.).
            try loose.append(arena, d);
        }
    }

    // Build an ObjectDiff per GameObject (children still empty).
    var obj_by_id = std.AutoHashMap(i64, ObjectDiff).init(arena);
    try obj_by_id.ensureTotalCapacity(@intCast(go_ids.items.len + pi_ids.items.len));
    for (go_ids.items) |go_id| {
        const owner = owners.getPtr(go_id).?;
        try obj_by_id.put(go_id, .{
            .file_id = go_id,
            .name = goName(owner.index, go_id),
            .status = owner.diff.component.status,
            .overrides = try goFieldsToOverrides(arena, owner.diff.component.fields),
            .components = owner.components.items,
            .children = &.{},
        });
    }
    for (pi_ids.items) |pi_id| {
        const owner = owners.getPtr(pi_id).?;
        const doc = owner.index.structuralDoc(pi_id);
        try obj_by_id.put(pi_id, .{
            .kind = .prefab_instance,
            .file_id = pi_id,
            .name = instanceName(owner.index, pi_id),
            .source_guid = if (doc) |value| prefab.sourceGuid(value) else null,
            .status = owner.diff.component.status,
            .overrides = owner.diff.overrides,
            .components = owner.components.items,
            .children = &.{},
        });
    }

    try @import("tree_hierarchy.zig").addChanges(arena, fd, &idx, &obj_by_id);

    // Assemble parent-child links.
    var children_of = std.AutoHashMap(i64, std.ArrayList(i64)).init(arena);
    var roots_ids: std.ArrayList(i64) = .empty;
    for (go_ids.items) |go_id|
        try linkToParent(arena, &obj_by_id, &children_of, &roots_ids, tree_chain.parentGoId(owners.get(go_id).?.index, go_id), go_id);
    for (pi_ids.items) |pi_id|
        try linkToParent(arena, &obj_by_id, &children_of, &roots_ids, tree_chain.instanceParentId(owners.get(pi_id).?.index, pi_id), pi_id);

    // Reorder siblings and roots to Unity's Hierarchy order; document order in the
    // file is unrelated to it (often exactly reversed).
    var cit = children_of.iterator();
    while (cit.next()) |e| try tree_order.orderChildren(arena, &idx, e.key_ptr.*, e.value_ptr);
    try tree_order.orderRoots(arena, &idx, fd, &roots_ids);

    // Materialize recursively, pruning unchanged subtrees with no changed descendants.
    var roots: std.ArrayList(ObjectDiff) = .empty;
    var visited: usize = 0;
    for (roots_ids.items) |rid| {
        if (try materialize(arena, &obj_by_id, &children_of, rid, 0, &visited)) |node| {
            try roots.append(arena, node);
        }
    }

    // Each unique object has at most one parent. A component with a cycle
    // has no root, so pruning it would hide every change in that component.
    if (visited != obj_by_id.count()) return error.CyclicHierarchy;

    return .{
        .roots = try roots.toOwnedSlice(arena),
        .loose = try loose.toOwnedSlice(arena),
        .unresolved_guids = fd.unresolved_guids,
    };
}

// If the parent is a real node, route to children_of; otherwise to the roots.
fn linkToParent(
    arena: std.mem.Allocator,
    obj_by_id: *std.AutoHashMap(i64, ObjectDiff),
    children_of: *std.AutoHashMap(i64, std.ArrayList(i64)),
    roots_ids: *std.ArrayList(i64),
    parent_id: ?i64,
    id: i64,
) !void {
    if (parent_id) |pid| {
        if (obj_by_id.contains(pid)) {
            const e = try children_of.getOrPut(pid);
            if (!e.found_existing) e.value_ptr.* = .empty;
            try e.value_ptr.append(arena, id);
            return;
        }
    }
    try roots_ids.append(arena, id);
}

// Build the ObjectDiff for `go_id` together with its surviving children. Returns null
// if the node and its whole subtree are unchanged with no components to keep.
fn materialize(
    arena: std.mem.Allocator,
    obj_by_id: *std.AutoHashMap(i64, ObjectDiff),
    children_of: *std.AutoHashMap(i64, std.ArrayList(i64)),
    go_id: i64,
    depth: usize,
    visited: *usize,
) !?ObjectDiff {
    if (depth >= max_hierarchy_depth) return error.NestingTooDeep;
    visited.* += 1;
    var self = obj_by_id.get(go_id).?;
    var kept_children: std.ArrayList(ObjectDiff) = .empty;
    if (children_of.get(go_id)) |kids| {
        for (kids.items) |cid| {
            if (try materialize(arena, obj_by_id, children_of, cid, depth + 1, visited)) |child| {
                try kept_children.append(arena, child);
            }
        }
    }
    self.children = try kept_children.toOwnedSlice(arena);
    const has_change = self.status != .unchanged or self.components.len != 0 or
        self.children.len != 0 or self.overrides.len != 0;
    if (!has_change) return null;
    return self;
}

// pub: tree_chain's and tree_order's tests use it too.
pub fn findRoot(res: model.DiffResult, file_id: i64) ?model.ObjectDiff {
    for (res.roots) |o| if (o.file_id == file_id) return o;
    return null;
}

test "tree: GameObject Active change is an override; added GO includes Name and Active" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before_active =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: Lamp
        \\  m_IsActive: 1
        \\  m_Component:
        \\  - component: {fileID: 4}
        \\--- !u!4 &4
        \\Transform:
        \\  m_GameObject: {fileID: 1}
        \\  m_Father: {fileID: 0}
    ;
    const after_active =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: Lamp
        \\  m_IsActive: 0
        \\  m_Component:
        \\  - component: {fileID: 4}
        \\--- !u!4 &4
        \\Transform:
        \\  m_GameObject: {fileID: 1}
        \\  m_Father: {fileID: 0}
    ;
    const res_active = try root.diffBytes(arena, before_active, after_active);
    const go_active = res_active.roots[0];
    try testing.expectEqual(@as(usize, 1), go_active.overrides.len);
    try testing.expectEqualStrings("Active", go_active.overrides[0].label);
    try testing.expectEqualStrings("1", go_active.overrides[0].before.?.scalar);
    try testing.expectEqualStrings("0", go_active.overrides[0].after.?.scalar);

    const after_added =
        \\--- !u!1 &2
        \\GameObject:
        \\  m_Name: Widget
        \\  m_IsActive: 1
        \\  m_Component:
        \\  - component: {fileID: 5}
        \\--- !u!4 &5
        \\Transform:
        \\  m_GameObject: {fileID: 2}
        \\  m_Father: {fileID: 0}
    ;
    const res_added = try root.diffBytes(arena, "", after_added);
    const go_added = res_added.roots[0];
    try testing.expectEqualStrings("Widget", go_added.name);
    try testing.expectEqual(model.Status.added, go_added.status);
    // Added GameObjects emit all visible presentFields (not only Name/Active); spot-check the two we care about here.
    var saw_name = false;
    var saw_active = false;
    for (go_added.overrides) |o| {
        if (std.mem.eql(u8, o.label, "Name")) {
            saw_name = true;
            try testing.expectEqualStrings("GameObject", o.group);
            try testing.expectEqualStrings("Widget", o.after.?.scalar);
        }
        if (std.mem.eql(u8, o.label, "Active")) {
            saw_active = true;
            try testing.expectEqualStrings("GameObject", o.group);
            try testing.expectEqualStrings("1", o.after.?.scalar);
        }
    }
    try testing.expect(saw_name and saw_active);
}

test "tree: GameObject groups its components; modified component bubbles up" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: Player
        \\  m_Component:
        \\  - component: {fileID: 4}
        \\  - component: {fileID: 5}
        \\--- !u!4 &4
        \\Transform:
        \\  m_GameObject: {fileID: 1}
        \\  m_Father: {fileID: 0}
        \\--- !u!114 &5
        \\MonoBehaviour:
        \\  m_GameObject: {fileID: 1}
        \\  m_Script: {fileID: 0, guid: abc, type: 3}
        \\  hp: 100
    ;
    const after =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: Player
        \\  m_Component:
        \\  - component: {fileID: 4}
        \\  - component: {fileID: 5}
        \\--- !u!4 &4
        \\Transform:
        \\  m_GameObject: {fileID: 1}
        \\  m_Father: {fileID: 0}
        \\--- !u!114 &5
        \\MonoBehaviour:
        \\  m_GameObject: {fileID: 1}
        \\  m_Script: {fileID: 0, guid: abc, type: 3}
        \\  hp: 250
    ;
    const res = try root.diffBytes(arena, before, after);
    const go = findRoot(res, 1).?;
    try testing.expectEqualStrings("Player", go.name);
    // Player itself is unchanged but survives because a child component changed.
    try testing.expectEqual(model.Status.unchanged, go.status);
    // Components: the unchanged, field-less Transform is collapsed; the MonoBehaviour remains.
    var saw_modified_mb = false;
    for (go.components) |c| {
        if (c.file_id == 5) {
            saw_modified_mb = true;
            try testing.expectEqual(model.Status.modified, c.status);
            try testing.expectEqualStrings("MonoBehaviour", c.type_name);
        }
    }
    try testing.expect(saw_modified_mb);
}

test "tree: removed GameObject surfaces as a removed root with its name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: Player
        \\  m_Component:
        \\  - component: {fileID: 4}
        \\--- !u!4 &4
        \\Transform:
        \\  m_GameObject: {fileID: 1}
        \\  m_Father: {fileID: 0}
    ;
    // Even with no doc on the after side, structural resolution falls back to before, so
    // name resolution and component ownership work (they don't leak into loose).
    const res = try root.diffBytes(arena, before, "");
    try testing.expectEqual(@as(usize, 1), res.roots.len);
    try testing.expectEqual(@as(usize, 0), res.loose.len);
    try testing.expectEqualStrings("Player", res.roots[0].name);
    try testing.expectEqual(model.Status.removed, res.roots[0].status);
}

test "tree: component with unresolvable m_GameObject ref becomes loose, not dropped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before =
        \\--- !u!114 &7
        \\MonoBehaviour:
        \\  m_GameObject: {fileID: 0}
        \\  m_Script: {fileID: 0, guid: ghi, type: 3}
        \\  speed: 1
    ;
    const after =
        \\--- !u!114 &7
        \\MonoBehaviour:
        \\  m_GameObject: {fileID: 0}
        \\  m_Script: {fileID: 0, guid: ghi, type: 3}
        \\  speed: 2
    ;
    const res = try root.diffBytes(arena, before, after);
    try testing.expectEqual(@as(usize, 0), res.roots.len);
    try testing.expectEqual(@as(usize, 1), res.loose.len);
    try testing.expectEqual(@as(i64, 7), res.loose[0].file_id);
    try testing.expectEqual(model.Status.modified, res.loose[0].status);
}

test "tree: duplicate prefab instance names use the effective override value" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const after =
        \\--- !u!1001 &1001
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications:
        \\    - target: {fileID: 1, guid: 0123456789abcdef0123456789abcdef, type: 3}
        \\      propertyPath: m_Name
        \\      value: First
        \\      objectReference: {fileID: 0}
        \\    - target: {fileID: 1, guid: 0123456789abcdef0123456789abcdef, type: 3}
        \\      propertyPath: m_Name
        \\      value: Last
        \\      objectReference: {fileID: 0}
        \\  m_SourcePrefab: {fileID: 100100000, guid: 0123456789abcdef0123456789abcdef, type: 3}
    ;

    const res = try root.diffBytes(arena, "", after);
    try testing.expectEqual(@as(usize, 1), res.roots.len);
    const instance = res.roots[0];
    try testing.expectEqualStrings("Last", instance.name);
    try testing.expectEqual(@as(usize, 1), instance.overrides.len);
    try testing.expectEqualStrings("Name", instance.overrides[0].label);
    try testing.expectEqualStrings("Last", instance.overrides[0].after.?.scalar);
}

test "tree: component whose m_GameObject resolves to a non-GameObject document becomes loose, not dropped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // fileID 999 exists but is a MonoBehaviour, not a GameObject. A different kind of
    // effectively dangling reference from fileID: 0 (there's no GameObject there).
    const before =
        \\--- !u!114 &7
        \\MonoBehaviour:
        \\  m_GameObject: {fileID: 999}
        \\  speed: 1
        \\--- !u!114 &999
        \\MonoBehaviour:
        \\  hp: 1
    ;
    const after =
        \\--- !u!114 &7
        \\MonoBehaviour:
        \\  m_GameObject: {fileID: 999}
        \\  speed: 2
        \\--- !u!114 &999
        \\MonoBehaviour:
        \\  hp: 1
    ;
    const res = try root.diffBytes(arena, before, after);
    try testing.expectEqual(@as(usize, 0), res.roots.len);
    // Component 999 is collapsed as unchanged; 7 goes to loose instead of vanishing.
    try testing.expectEqual(@as(usize, 1), res.loose.len);
    try testing.expectEqual(@as(i64, 7), res.loose[0].file_id);
    try testing.expectEqual(model.Status.modified, res.loose[0].status);
}

test "diff: a parent cycle cannot make a changed object disappear" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    // Neither object can be reached from a root, even when the name changes.
    const pair =
        "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 2}\n" ++
        "--- !u!4 &2\nTransform:\n  m_GameObject: {fileID: 1}\n  m_Father: {fileID: 4}\n" ++
        "--- !u!224 &4\nRectTransform:\n  m_GameObject: {fileID: 3}\n  m_Father: {fileID: 2}\n" ++
        "--- !u!1 &3\nGameObject:\n  m_Component:\n  - component: {fileID: 4}\n  m_Name: ";
    try testing.expectError(error.CyclicHierarchy, root.diffBytes(memory.allocator(), pair ++ "A\n", pair ++ "B\n"));
}

test "diff: a deep transform chain fails before recursive rendering" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    // A flat YAML file can describe a hierarchy far deeper than its indentation.
    var scene = std.Io.Writer.Allocating.init(memory.allocator());
    for (0..512) |i| {
        try scene.writer.print("--- !u!1 &{d}\nGameObject:\n  m_Component:\n  - component: {{fileID: {d}}}\n", .{ i * 2 + 1, i * 2 + 2 });
        try scene.writer.print("--- !u!4 &{d}\nTransform:\n  m_GameObject: {{fileID: {d}}}\n  m_Father: {{fileID: {d}}}\n", .{ i * 2 + 2, i * 2 + 1, i * 2 });
    }
    try testing.expectError(error.NestingTooDeep, root.diffBytes(memory.allocator(), "", scene.written()));
}

test "tree: moving a component without changing its fields shows both owners" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    // A move changes only the links that the Inspector normally hides.
    const before =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: A
        \\  m_Component:
        \\  - component: {fileID: 5}
        \\--- !u!1 &2
        \\GameObject:
        \\  m_Name: B
        \\  m_Component: []
        \\--- !u!54 &5
        \\Rigidbody:
        \\  m_GameObject: {fileID: 1}
        \\  m_Mass: 1
    ;
    const after =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: A
        \\  m_Component: []
        \\--- !u!1 &2
        \\GameObject:
        \\  m_Name: B
        \\  m_Component:
        \\  - component: {fileID: 5}
        \\--- !u!54 &5
        \\Rigidbody:
        \\  m_GameObject: {fileID: 2}
        \\  m_Mass: 1
    ;
    const result = try root.diffBytes(arena_state.allocator(), before, after);
    try testing.expectEqual(1, result.roots.len);
    try testing.expectEqualStrings("B", result.roots[0].name);
    try testing.expectEqual(1, result.roots[0].components.len);
    const body = result.roots[0].components[0];
    try testing.expectEqual(model.Status.modified, body.status);
    try testing.expectEqual(1, body.fields.len);
    try testing.expectEqualStrings("Game Object", body.fields[0].path);
    try testing.expectEqual(1, body.fields[0].before.?.ref.file_id);
    try testing.expectEqual(2, body.fields[0].after.?.ref.file_id);

    // Adding a serialized null does not move an unattached asset.
    const unchanged = try root.diffBytes(arena_state.allocator(),
        \\--- !u!114 &6
        \\MonoBehaviour:
        \\  m_Name: Item
    ,
        \\--- !u!114 &6
        \\MonoBehaviour:
        \\  m_Name: Item
        \\  m_GameObject: {fileID: 0}
    );
    try testing.expectEqual(0, unchanged.loose.len);
}

test "tree: changing a component type with the same file ID is visible" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    // Matching field values do not make two kinds of collider interchangeable.
    const result = try root.diffBytes(arena_state.allocator(),
        \\--- !u!65 &5
        \\BoxCollider:
        \\  m_Enabled: 1
    ,
        \\--- !u!135 &5
        \\SphereCollider:
        \\  m_Enabled: 1
    );
    try testing.expectEqual(1, result.loose.len);
    const component = result.loose[0];
    try testing.expectEqual(model.Status.modified, component.status);
    try testing.expectEqual(1, component.fields.len);
    try testing.expectEqualStrings("Unity Type", component.fields[0].path);
    try testing.expectEqualStrings("BoxCollider", component.fields[0].before.?.scalar);
    try testing.expectEqualStrings("SphereCollider", component.fields[0].after.?.scalar);
}

test "tree: a stripped reference cannot mask a removed or added component" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Only the concrete side identifies the owner. Looking up the stripped
    // placeholder would move the removed component out of the hierarchy.
    const concrete =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: Player
        \\--- !u!54 &5
        \\Rigidbody:
        \\  m_GameObject: {fileID: 1}
        \\  m_Mass: 1
    ;
    const stripped =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: Player
        \\--- !u!54 &5 stripped
        \\Rigidbody:
        \\  m_PrefabInstance: {fileID: 7}
    ;
    const removed = try root.diffBytes(arena, concrete, stripped);
    try testing.expectEqual(1, removed.roots.len);
    try testing.expectEqual(model.Status.removed, removed.roots[0].components[0].status);
    const added = try root.diffBytes(arena, stripped, concrete);
    try testing.expectEqual(1, added.roots.len);
    try testing.expectEqual(model.Status.added, added.roots[0].components[0].status);
}

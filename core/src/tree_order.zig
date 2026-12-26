// Hierarchy ordering: reorder siblings and scene roots to Unity's Hierarchy order
// (m_Children / SceneRoots.m_Roots / m_RootOrder). Document order in the file is
// unrelated to it (often exactly reversed).
const std = @import("std");
const model = @import("model.zig");
const root = @import("root.zig");
const testing = std.testing;

const diffmod = @import("diff.zig");
const tree_chain = @import("tree_chain.zig");
const treemod = @import("tree.zig");

const Index = tree_chain.Index;

// Unity 2022.2+ scenes list root transforms in Hierarchy order in a SceneRoots document.
const scene_roots_class_id = 1660057539;

pub fn sceneRootsDoc(fd: diffmod.FlatDiff) ?*model.Document {
    // After side preferred: it reflects the current Hierarchy.
    for (fd.after) |*d| if (d.class_id == scene_roots_class_id) return d;
    for (fd.before) |*d| if (d.class_id == scene_roots_class_id) return d;
    return null;
}

// Referenced nodes follow m_Children or m_Roots order. Unreferenced nodes retain insertion order at the end.
// Removed objects need this fallback because they have no position in the after-side Hierarchy.
fn orderByTransformRefs(arena: std.mem.Allocator, idx: *Index, refs: []*model.Node, list: *std.ArrayList(i64)) !void {
    var members = std.AutoHashMap(i64, void).init(arena);
    for (list.items) |id| try members.put(id, {});
    var picked = std.AutoHashMap(i64, void).init(arena);
    var out: std.ArrayList(i64) = .empty;
    try out.ensureTotalCapacity(arena, list.items.len);
    for (refs) |r| {
        const tid = tree_chain.refFileId(r) orelse continue;
        const owner = tree_chain.ownerNodeIdOfTransform(idx, tid) orelse continue;
        if (!members.contains(owner) or picked.contains(owner)) continue;
        try picked.put(owner, {});
        out.appendAssumeCapacity(owner);
    }
    for (list.items) |id| {
        if (!picked.contains(id)) out.appendAssumeCapacity(id);
    }
    list.* = out;
}

// Children follow the parent Transform's m_Children order.
// A PrefabInstance keeps insertion order because its source prefab, rather than the outer document, stores the inner transforms' order.
pub fn orderChildren(arena: std.mem.Allocator, idx: *Index, parent_id: i64, list: *std.ArrayList(i64)) !void {
    const parent = idx.structuralDoc(parent_id) orelse return;
    if (parent.class_id != 1) return;
    const tr = tree_chain.transformOf(idx, parent_id) orelse return;
    const kids = tr.body.get("m_Children") orelse return;
    if (kids.* != .seq) return;
    try orderByTransformRefs(arena, idx, kids.seq, list);
}

pub fn rootOrderOf(idx: *Index, id: i64) ?i64 {
    const doc = idx.structuralDoc(id) orelse return null;
    if (doc.class_id == 1001) {
        const s = tree_chain.modificationValue(idx, id, "m_RootOrder") orelse return null;
        return std.fmt.parseInt(i64, s, 10) catch null;
    }
    const tr = tree_chain.transformOf(idx, id) orelse return null;
    const value = model.Node.asScalar(tr.body.get("m_RootOrder")) orelse return null;
    return std.fmt.parseInt(i64, value, 10) catch null;
}

// Scene root order: SceneRoots.m_Roots when present, else the per-transform
// m_RootOrder of older scene formats. Prefabs and .asset files carry neither,
// so they fall through untouched.
pub fn orderRoots(arena: std.mem.Allocator, idx: *Index, fd: diffmod.FlatDiff, roots_ids: *std.ArrayList(i64)) !void {
    if (sceneRootsDoc(fd)) |doc| {
        const roots = doc.body.get("m_Roots") orelse return;
        if (roots.* != .seq) return;
        try orderByTransformRefs(arena, idx, roots.seq, roots_ids);
        return;
    }
    const Keyed = struct { key: i64, pos: usize, id: i64 };
    const keyed = try arena.alloc(Keyed, roots_ids.items.len);
    var any_key = false;
    for (roots_ids.items, 0..) |id, i| {
        const key = rootOrderOf(idx, id);
        if (key != null) any_key = true;
        keyed[i] = .{ .key = key orelse std.math.maxInt(i64), .pos = i, .id = id };
    }
    if (!any_key) return;
    std.mem.sort(Keyed, keyed, {}, struct {
        fn lessThan(_: void, a: Keyed, b: Keyed) bool {
            if (a.key != b.key) return a.key < b.key;
            return a.pos < b.pos;
        }
    }.lessThan);
    for (keyed, 0..) |k, i| roots_ids.items[i] = k.id;
}

test "tree: siblings follow the parent transform's m_Children order, not document order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The file lists B before A, but the parent's m_Children puts A first (Unity Hierarchy order).
    const before =
        \\--- !u!1 &3
        \\GameObject:
        \\  m_Name: B
        \\  m_Component:
        \\  - component: {fileID: 6}
        \\--- !u!4 &6
        \\Transform:
        \\  m_GameObject: {fileID: 3}
        \\  m_Father: {fileID: 4}
        \\--- !u!1 &2
        \\GameObject:
        \\  m_Name: A
        \\  m_Component:
        \\  - component: {fileID: 5}
        \\--- !u!4 &5
        \\Transform:
        \\  m_GameObject: {fileID: 2}
        \\  m_Father: {fileID: 4}
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: Parent
        \\  m_Component:
        \\  - component: {fileID: 4}
        \\--- !u!4 &4
        \\Transform:
        \\  m_GameObject: {fileID: 1}
        \\  m_Father: {fileID: 0}
        \\  m_Children:
        \\  - {fileID: 5}
        \\  - {fileID: 6}
    ;
    const after =
        \\--- !u!1 &3
        \\GameObject:
        \\  m_Name: B2
        \\  m_Component:
        \\  - component: {fileID: 6}
        \\--- !u!4 &6
        \\Transform:
        \\  m_GameObject: {fileID: 3}
        \\  m_Father: {fileID: 4}
        \\--- !u!1 &2
        \\GameObject:
        \\  m_Name: A2
        \\  m_Component:
        \\  - component: {fileID: 5}
        \\--- !u!4 &5
        \\Transform:
        \\  m_GameObject: {fileID: 2}
        \\  m_Father: {fileID: 4}
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: Parent
        \\  m_Component:
        \\  - component: {fileID: 4}
        \\--- !u!4 &4
        \\Transform:
        \\  m_GameObject: {fileID: 1}
        \\  m_Father: {fileID: 0}
        \\  m_Children:
        \\  - {fileID: 5}
        \\  - {fileID: 6}
    ;
    const res = try root.diffBytes(arena, before, after);
    const parent = treemod.findRoot(res, 1).?;
    try testing.expectEqual(@as(usize, 2), parent.children.len);
    try testing.expectEqual(@as(i64, 2), parent.children[0].file_id);
    try testing.expectEqual(@as(i64, 3), parent.children[1].file_id);
}

test "tree: scene roots follow SceneRoots m_Roots order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Document order is Floor, Crate, Sun; the Hierarchy order in SceneRoots is the reverse.
    const before =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: Floor
        \\  m_Component:
        \\  - component: {fileID: 4}
        \\--- !u!4 &4
        \\Transform:
        \\  m_GameObject: {fileID: 1}
        \\  m_Father: {fileID: 0}
        \\--- !u!1 &2
        \\GameObject:
        \\  m_Name: Crate
        \\  m_Component:
        \\  - component: {fileID: 5}
        \\--- !u!4 &5
        \\Transform:
        \\  m_GameObject: {fileID: 2}
        \\  m_Father: {fileID: 0}
        \\--- !u!1 &3
        \\GameObject:
        \\  m_Name: Sun
        \\  m_Component:
        \\  - component: {fileID: 6}
        \\--- !u!4 &6
        \\Transform:
        \\  m_GameObject: {fileID: 3}
        \\  m_Father: {fileID: 0}
        \\--- !u!1660057539 &9223372036854775807
        \\SceneRoots:
        \\  m_Roots:
        \\  - {fileID: 6}
        \\  - {fileID: 5}
        \\  - {fileID: 4}
    ;
    const after =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: Floor2
        \\  m_Component:
        \\  - component: {fileID: 4}
        \\--- !u!4 &4
        \\Transform:
        \\  m_GameObject: {fileID: 1}
        \\  m_Father: {fileID: 0}
        \\--- !u!1 &2
        \\GameObject:
        \\  m_Name: Crate2
        \\  m_Component:
        \\  - component: {fileID: 5}
        \\--- !u!4 &5
        \\Transform:
        \\  m_GameObject: {fileID: 2}
        \\  m_Father: {fileID: 0}
        \\--- !u!1 &3
        \\GameObject:
        \\  m_Name: Sun2
        \\  m_Component:
        \\  - component: {fileID: 6}
        \\--- !u!4 &6
        \\Transform:
        \\  m_GameObject: {fileID: 3}
        \\  m_Father: {fileID: 0}
        \\--- !u!1660057539 &9223372036854775807
        \\SceneRoots:
        \\  m_Roots:
        \\  - {fileID: 6}
        \\  - {fileID: 5}
        \\  - {fileID: 4}
    ;
    const res = try root.diffBytes(arena, before, after);
    try testing.expectEqual(@as(usize, 3), res.roots.len);
    try testing.expectEqual(@as(i64, 3), res.roots[0].file_id);
    try testing.expectEqual(@as(i64, 2), res.roots[1].file_id);
    try testing.expectEqual(@as(i64, 1), res.roots[2].file_id);
    // The unchanged SceneRoots document itself stays invisible.
    try testing.expectEqual(@as(usize, 0), res.loose.len);
}

test "tree: roots follow m_RootOrder when SceneRoots is absent" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Old scene format: no SceneRoots document, each root transform carries m_RootOrder.
    const before =
        \\--- !u!1 &2
        \\GameObject:
        \\  m_Name: Y
        \\  m_Component:
        \\  - component: {fileID: 5}
        \\--- !u!4 &5
        \\Transform:
        \\  m_GameObject: {fileID: 2}
        \\  m_Father: {fileID: 0}
        \\  m_RootOrder: 1
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: X
        \\  m_Component:
        \\  - component: {fileID: 4}
        \\--- !u!4 &4
        \\Transform:
        \\  m_GameObject: {fileID: 1}
        \\  m_Father: {fileID: 0}
        \\  m_RootOrder: 0
    ;
    const after =
        \\--- !u!1 &2
        \\GameObject:
        \\  m_Name: Y2
        \\  m_Component:
        \\  - component: {fileID: 5}
        \\--- !u!4 &5
        \\Transform:
        \\  m_GameObject: {fileID: 2}
        \\  m_Father: {fileID: 0}
        \\  m_RootOrder: 1
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: X2
        \\  m_Component:
        \\  - component: {fileID: 4}
        \\--- !u!4 &4
        \\Transform:
        \\  m_GameObject: {fileID: 1}
        \\  m_Father: {fileID: 0}
        \\  m_RootOrder: 0
    ;
    const res = try root.diffBytes(arena, before, after);
    try testing.expectEqual(@as(usize, 2), res.roots.len);
    try testing.expectEqual(@as(i64, 1), res.roots[0].file_id);
    try testing.expectEqual(@as(i64, 2), res.roots[1].file_id);
}

test "tree: prefab instance ranks among siblings via its stripped transform" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // m_Children lists the instance's stripped transform (42) before the plain child (5).
    const after =
        \\--- !u!1 &2
        \\GameObject:
        \\  m_Name: C
        \\  m_Component:
        \\  - component: {fileID: 5}
        \\--- !u!4 &5
        \\Transform:
        \\  m_GameObject: {fileID: 2}
        \\  m_Father: {fileID: 4}
        \\--- !u!1001 &1001
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_TransformParent: {fileID: 4}
        \\    m_Modifications:
        \\    - target: {fileID: 8, guid: aaa, type: 3}
        \\      propertyPath: m_Name
        \\      value: Inst
        \\  m_SourcePrefab: {fileID: 100100000, guid: aaa, type: 3}
        \\--- !u!4 &42 stripped
        \\Transform:
        \\  m_PrefabInstance: {fileID: 1001}
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: Parent
        \\  m_Component:
        \\  - component: {fileID: 4}
        \\--- !u!4 &4
        \\Transform:
        \\  m_GameObject: {fileID: 1}
        \\  m_Father: {fileID: 0}
        \\  m_Children:
        \\  - {fileID: 42}
        \\  - {fileID: 5}
    ;
    const res = try root.diffBytes(arena, "", after);
    const parent = treemod.findRoot(res, 1).?;
    try testing.expectEqual(@as(usize, 2), parent.children.len);
    try testing.expectEqual(@as(i64, 1001), parent.children[0].file_id);
    try testing.expectEqual(@as(i64, 2), parent.children[1].file_id);
}

test "tree: removed child sorts after siblings present in m_Children" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // R only exists on the before side; the after-side m_Children ranks A before B,
    // and the deleted R has no Hierarchy position anymore so it goes last.
    const before =
        \\--- !u!1 &9
        \\GameObject:
        \\  m_Name: R
        \\  m_Component:
        \\  - component: {fileID: 7}
        \\--- !u!4 &7
        \\Transform:
        \\  m_GameObject: {fileID: 9}
        \\  m_Father: {fileID: 4}
        \\--- !u!1 &3
        \\GameObject:
        \\  m_Name: B
        \\  m_Component:
        \\  - component: {fileID: 6}
        \\--- !u!4 &6
        \\Transform:
        \\  m_GameObject: {fileID: 3}
        \\  m_Father: {fileID: 4}
        \\--- !u!1 &2
        \\GameObject:
        \\  m_Name: A
        \\  m_Component:
        \\  - component: {fileID: 5}
        \\--- !u!4 &5
        \\Transform:
        \\  m_GameObject: {fileID: 2}
        \\  m_Father: {fileID: 4}
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: Parent
        \\  m_Component:
        \\  - component: {fileID: 4}
        \\--- !u!4 &4
        \\Transform:
        \\  m_GameObject: {fileID: 1}
        \\  m_Father: {fileID: 0}
        \\  m_Children:
        \\  - {fileID: 5}
        \\  - {fileID: 7}
        \\  - {fileID: 6}
    ;
    const after =
        \\--- !u!1 &3
        \\GameObject:
        \\  m_Name: B2
        \\  m_Component:
        \\  - component: {fileID: 6}
        \\--- !u!4 &6
        \\Transform:
        \\  m_GameObject: {fileID: 3}
        \\  m_Father: {fileID: 4}
        \\--- !u!1 &2
        \\GameObject:
        \\  m_Name: A2
        \\  m_Component:
        \\  - component: {fileID: 5}
        \\--- !u!4 &5
        \\Transform:
        \\  m_GameObject: {fileID: 2}
        \\  m_Father: {fileID: 4}
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: Parent
        \\  m_Component:
        \\  - component: {fileID: 4}
        \\--- !u!4 &4
        \\Transform:
        \\  m_GameObject: {fileID: 1}
        \\  m_Father: {fileID: 0}
        \\  m_Children:
        \\  - {fileID: 5}
        \\  - {fileID: 6}
    ;
    const res = try root.diffBytes(arena, before, after);
    const parent = treemod.findRoot(res, 1).?;
    try testing.expectEqual(@as(usize, 3), parent.children.len);
    try testing.expectEqual(@as(i64, 2), parent.children[0].file_id);
    try testing.expectEqual(@as(i64, 3), parent.children[1].file_id);
    try testing.expectEqual(@as(i64, 9), parent.children[2].file_id);
    try testing.expectEqual(model.Status.removed, parent.children[2].status);
}

test "tree: component order distinguishes duplicate types and ignores a new neighbor" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const head = "--- !u!1 &1\nGameObject:\n  m_Name: Player\n  m_Component:\n  - component: {fileID: 4}\n";
    const a = "  - component: {fileID: 21}\n";
    const b = "  - component: {fileID: 22}\n";
    const docs = "--- !u!4 &4\nTransform:\n  m_GameObject: {fileID: 1}\n  m_Father: {fileID: 0}\n" ++
        "--- !u!114 &21\nMonoBehaviour:\n  m_GameObject: {fileID: 1}\n" ++
        "--- !u!114 &22\nMonoBehaviour:\n  m_GameObject: {fileID: 1}\n";
    // A lookup by type cannot tell these two components apart. Their IDs can.
    const before = head ++ a ++ b ++ docs;
    const moved = try root.diffBytes(arena, before, head ++ b ++ a ++ docs);
    try testing.expectEqual(@as(usize, 1), moved.roots.len);
    const rows = moved.roots[0].overrides;
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expect(!std.mem.eql(u8, rows[0].label, rows[1].label));
    for (rows) |row| {
        const first = std.mem.indexOf(u8, row.label, "#21") != null;
        try testing.expectEqualStrings(if (first) "1" else "2", row.before.?.scalar);
        try testing.expectEqualStrings(if (first) "2" else "1", row.after.?.scalar);
    }
    const added = try root.diffBytes(arena, before, head ++ "  - component: {fileID: 23}\n" ++ a ++ b ++ docs ++
        "--- !u!114 &23\nMonoBehaviour:\n  m_GameObject: {fileID: 1}\n");
    try testing.expectEqual(@as(usize, 0), added.roots[0].overrides.len);
    try testing.expectEqual(@as(usize, 1), added.roots[0].components.len);
}

test "tree: legacy root moves use relative Unity order, not document order or membership shifts" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const x = "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 4}\n" ++
        "--- !u!4 &4\nTransform:\n  m_GameObject: {fileID: 1}\n  m_Father: {fileID: 0}\n  m_RootOrder: ";
    const y = "--- !u!1 &2\nGameObject:\n  m_Component:\n  - component: {fileID: 5}\n" ++
        "--- !u!4 &5\nTransform:\n  m_GameObject: {fileID: 2}\n  m_Father: {fileID: 0}\n  m_RootOrder: ";
    const before = x ++ "0\n" ++ y ++ "1\n";
    const moved = try root.diffBytes(arena, before, x ++ "1\n" ++ y ++ "0\n");
    try testing.expectEqual(@as(usize, 2), moved.roots.len);
    try testing.expectEqual(@as(i64, 2), moved.roots[0].file_id);
    const change = moved.roots[0].overrides[0];
    try testing.expectEqualStrings("Sibling Index", change.label);
    try testing.expectEqualStrings("1", change.before.?.scalar);
    try testing.expectEqualStrings("0", change.after.?.scalar);
    // No relative move when Unity rewrites document order or deletes the first root.
    const shuffled = try root.diffBytes(arena, before, y ++ "1\n" ++ x ++ "0\n");
    try testing.expectEqual(@as(usize, 0), shuffled.roots.len);
    const removed = try root.diffBytes(arena, before, y ++ "0\n");
    try testing.expectEqual(@as(usize, 1), removed.roots.len);
    try testing.expectEqual(@as(i64, 1), removed.roots[0].file_id);
}

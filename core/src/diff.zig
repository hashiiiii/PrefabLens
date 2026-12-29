const std = @import("std");
const model = @import("model.zig");
const testing = std.testing;

// Public because diff_overrides tests also need to inspect a document's diff by fileID.
pub fn findDoc(fd: FlatDiff, file_id: i64) ?DocDiff {
    for (fd.docs) |d| if (d.component.file_id == file_id) return d;
    return null;
}

test "diff: modified scalar field is detected old->new" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before =
        \\--- !u!114 &5
        \\MonoBehaviour:
        \\  m_Script: {fileID: 11500000, guid: abc, type: 3}
        \\  maxHp: 100
    ;
    const after =
        \\--- !u!114 &5
        \\MonoBehaviour:
        \\  m_Script: {fileID: 11500000, guid: abc, type: 3}
        \\  maxHp: 150
    ;
    const fd = try compute(arena, before, after);
    const d = findDoc(fd, 5).?;
    try testing.expectEqual(model.Status.modified, d.component.status);
    try testing.expectEqualStrings("abc", d.component.script_guid.?);
    try testing.expectEqual(@as(usize, 1), d.component.fields.len);
    try testing.expectEqualStrings("Max Hp", d.component.fields[0].path);
    try testing.expectEqual(model.Status.modified, d.component.fields[0].status);
    try testing.expectEqualStrings("100", d.component.fields[0].before.?.scalar);
    try testing.expectEqualStrings("150", d.component.fields[0].after.?.scalar);
}

test "diff: unknown classID falls back to the document top-level key" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 999999 is an ID absent from ClassIDReference. A document that cannot be
    // resolved via the table is named by its top-level key.
    const before =
        \\--- !u!999999 &7
        \\MyCustomThing:
        \\  value: 1
    ;
    const after =
        \\--- !u!999999 &7
        \\MyCustomThing:
        \\  value: 2
    ;
    const fd = try compute(arena, before, after);
    const d = findDoc(fd, 7).?;
    try testing.expectEqualStrings("MyCustomThing", d.component.type_name);
    try testing.expectEqual(model.Status.modified, d.component.status);
}

test "diff: added and removed documents" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: A
    ;
    const after =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: A
        \\--- !u!1 &2
        \\GameObject:
        \\  m_Name: B
    ;
    const fd = try compute(arena, before, after);
    try testing.expectEqual(model.Status.unchanged, findDoc(fd, 1).?.component.status);
    try testing.expectEqual(model.Status.added, findDoc(fd, 2).?.component.status);

    const fd2 = try compute(arena, after, before);
    const removed = findDoc(fd2, 2).?;
    try testing.expectEqual(model.Status.removed, removed.component.status);
    // Removed side enumerates fully too: the Name visible in the hierarchy remains with its before value.
    try testing.expectEqual(@as(usize, 1), removed.component.fields.len);
    try testing.expectEqualStrings("Name", removed.component.fields[0].path);
    try testing.expectEqualStrings("B", removed.component.fields[0].before.?.scalar);
}

test "diff: nested field path and added field" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before =
        \\--- !u!4 &4
        \\Transform:
        \\  m_LocalPosition: {x: 0, y: 0, z: 0}
    ;
    const after =
        \\--- !u!4 &4
        \\Transform:
        \\  m_LocalPosition: {x: 0, y: 5, z: 0}
        \\  m_LocalScale: {x: 1, y: 1, z: 1}
    ;
    const fd = try compute(arena, before, after);
    const d = findDoc(fd, 4).?;
    try testing.expectEqual(model.Status.modified, d.component.status);
    // Expect: the modified leaf (m_LocalPosition.y) plus the added m_LocalScale
    // collapsed as a vector into a single "Scale" row.
    var saw_y = false;
    var saw_added_scale = false;
    for (d.component.fields) |f| {
        if (std.mem.eql(u8, f.path, "Position.y")) {
            saw_y = true;
            try testing.expectEqual(model.Status.modified, f.status);
            try testing.expectEqualStrings("0", f.before.?.scalar);
            try testing.expectEqualStrings("5", f.after.?.scalar);
        }
        if (std.mem.eql(u8, f.path, "Scale")) {
            saw_added_scale = true;
            try testing.expectEqual(model.Status.added, f.status);
            try testing.expectEqualStrings("(1, 1, 1)", f.after.?.scalar);
        }
    }
    try testing.expect(saw_y and saw_added_scale);
}

test "diff: duplicate file IDs cannot hide a change on either side" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Picking one duplicate would let the hierarchy and field indexes disagree.
    const before =
        \\--- !u!114 &5
        \\MonoBehaviour:
        \\  hp: 100
        \\--- !u!114 &5
        \\MonoBehaviour:
        \\  hp: 999
    ;
    const after =
        \\--- !u!114 &5
        \\MonoBehaviour:
        \\  hp: 150
    ;
    try testing.expectError(error.DuplicateFileId, compute(arena, before, after));
    try testing.expectError(error.DuplicateFileId, compute(arena, after, before));
}

test "diff: stripped documents are excluded from docs but kept in before/after" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: A
    ;
    const after =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: A
        \\--- !u!4 &42 stripped
        \\Transform:
        \\  m_PrefabInstance: {fileID: 99}
    ;
    const fd = try compute(arena, before, after);
    try testing.expect(findDoc(fd, 42) == null);
    // Retained in the after array for structural resolution.
    var found = false;
    for (fd.after) |d| if (d.file_id == 42) {
        found = true;
        try testing.expect(d.stripped);
    };
    try testing.expect(found);
}

test "diff: removed stripped documents are skipped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: A
        \\--- !u!4 &42 stripped
        \\Transform:
        \\  m_PrefabInstance: {fileID: 99}
    ;
    const after =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: A
    ;
    const fd = try compute(arena, before, after);
    // A stripped doc is a shadow of the instance's real object, so its removal is not a removed row.
    try testing.expect(findDoc(fd, 42) == null);
}

test "diff: hidden-only changes leave the document unchanged" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before =
        \\--- !u!4 &4
        \\Transform:
        \\  m_LocalEulerAnglesHint: {x: 0, y: 0, z: 0}
    ;
    const after =
        \\--- !u!4 &4
        \\Transform:
        \\  m_LocalEulerAnglesHint: {x: 0, y: 90, z: 0}
    ;
    const fd = try compute(arena, before, after);
    try testing.expectEqual(model.Status.unchanged, findDoc(fd, 4).?.component.status);
}

test "diff: dictionary pairs and parallel keys match by key not index" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before =
        \\--- !u!114 &5
        \\MonoBehaviour:
        \\  stats:
        \\  - key: Goblin
        \\    value: 10
        \\  - key: Slime
        \\    value: 3
        \\  named:
        \\    m_Keys:
        \\    - Fire
        \\    m_Values:
        \\    - 1
    ;
    const after =
        \\--- !u!114 &5
        \\MonoBehaviour:
        \\  stats:
        \\  - key: Dragon
        \\    value: 50
        \\  - key: Goblin
        \\    value: 12
        \\  - key: Slime
        \\    value: 3
        \\  named:
        \\    m_Keys:
        \\    - Ice
        \\    - Fire
        \\    m_Values:
        \\    - 2
        \\    - 1
    ;
    const fd = try compute(arena, before, after);
    const d = findDoc(fd, 5).?;
    var saw_dragon = false;
    var saw_goblin = false;
    var saw_ice = false;
    var saw_index = false;
    for (d.component.fields) |f| {
        if (std.mem.indexOf(u8, f.path, "[0]") != null or std.mem.indexOf(u8, f.path, "[1]") != null) saw_index = true;
        if (std.mem.eql(u8, f.path, "Stats[Dragon]")) {
            saw_dragon = true;
            try testing.expectEqual(model.Status.added, f.status);
        }
        if (std.mem.eql(u8, f.path, "Stats[Goblin]")) {
            saw_goblin = true;
            try testing.expectEqual(model.Status.modified, f.status);
            try testing.expectEqualStrings("10", f.before.?.scalar);
            try testing.expectEqualStrings("12", f.after.?.scalar);
        }
        if (std.mem.eql(u8, f.path, "Named[Ice]")) {
            saw_ice = true;
            try testing.expectEqual(model.Status.added, f.status);
        }
    }
    try testing.expect(saw_dragon);
    try testing.expect(saw_goblin);
    try testing.expect(saw_ice);
    try testing.expect(!saw_index);
}

test "diff: dictionary fields outside the key and value survive comparison and enumeration" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const before =
        \\--- !u!114 &5
        \\MonoBehaviour:
        \\  list:
        \\  - key: Potion
        \\    value: 10
        \\    heal: 5
        \\  stats:
        \\    m_Keys: [HP, MP]
        \\    m_Values: [100, 20]
        \\    version: 1
    ;
    const after =
        \\--- !u!114 &5
        \\MonoBehaviour:
        \\  list:
        \\  - key: Potion
        \\    value: 10
        \\    heal: 1000
        \\  stats:
        \\    m_Keys: [MP, HP]
        \\    m_Values: [20, 100]
        \\    version: 2
    ;
    // Array indexes would create four spurious edits; a value-only projection hides both real edits.
    const fields = findDoc(try compute(arena, before, after), 5).?.component.fields;
    try testing.expectEqual(@as(usize, 2), fields.len);
    try testing.expectEqualStrings("List[Potion].Heal", fields[0].path);
    try testing.expectEqualStrings("5", fields[0].before.?.scalar);
    try testing.expectEqualStrings("1000", fields[0].after.?.scalar);
    try testing.expectEqualStrings("Stats.Version", fields[1].path);
    try testing.expectEqualStrings("2", fields[1].after.?.scalar);
    // Added and removed documents use a separate traversal from modified pairs.
    inline for (.{ .{ "", after }, .{ before, "" } }) |sides| {
        const all = findDoc(try compute(arena, sides[0], sides[1]), 5).?.component.fields;
        try testing.expectEqual(@as(usize, 5), all.len);
        try testing.expectEqualStrings("List[Potion].Heal", all[1].path);
        try testing.expectEqualStrings("Stats.Version", all[4].path);
    }
}

test "diff: added and removed entries with only empty collections remain visible" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const before =
        \\--- !u!114 &1
        \\MonoBehaviour:
        \\  rows: []
        \\  items:
        \\  - first: Enemy
        \\    second: {}
    ;
    const after =
        \\--- !u!114 &1
        \\MonoBehaviour:
        \\  rows:
        \\  - tags: []
        \\  items: []
        \\  stats: {m_Keys: [], m_Values: []}
    ;

    // A row with no tags still occupies a slot, and an empty value still belongs to its key.
    const fields = findDoc(try compute(arena, before, after), 1).?.component.fields;
    try testing.expectEqual(3, fields.len);
    try testing.expectEqualStrings("Rows[0].Tags", fields[0].path);
    try testing.expectEqual(model.Status.added, fields[0].status);
    try testing.expectEqualStrings("[]", fields[0].after.?.scalar);
    try testing.expectEqualStrings("Items[Enemy]", fields[1].path);
    try testing.expectEqual(model.Status.removed, fields[1].status);
    try testing.expectEqualStrings("{}", fields[1].before.?.scalar);
    try testing.expectEqualStrings("Stats", fields[2].path);
    try testing.expectEqualStrings("{}", fields[2].after.?.scalar);
    try testing.expectEqual(model.Status.unchanged, findDoc(try compute(arena, after, after), 1).?.component.status);
}

test "diff: dictionary reorder without value change is hidden" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before =
        \\--- !u!114 &5
        \\MonoBehaviour:
        \\  stats:
        \\  - key: Goblin
        \\    value: 10
        \\  - key: Slime
        \\    value: 3
    ;
    const after =
        \\--- !u!114 &5
        \\MonoBehaviour:
        \\  stats:
        \\  - key: Slime
        \\    value: 3
        \\  - key: Goblin
        \\    value: 10
    ;
    const fd = try compute(arena, before, after);
    const d = findDoc(fd, 5).?;
    // Index matching would mark every moved pair modified. A pure key shuffle
    // is not a content change.
    try testing.expectEqual(model.Status.unchanged, d.component.status);
    try testing.expectEqual(@as(usize, 0), d.component.fields.len);
}

test "diff: unresolved guids are deduplicated in first-reference order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const after =
        \\--- !u!114 &5
        \\MonoBehaviour:
        \\  m_Script: {fileID: 1, guid: bbb, type: 3}
        \\--- !u!114 &6
        \\MonoBehaviour:
        \\  m_Script: {fileID: 1, guid: aaa, type: 3}
        \\--- !u!114 &7
        \\MonoBehaviour:
        \\  m_Script: {fileID: 1, guid: bbb, type: 3}
    ;
    const fd = try compute(arena, "", after);
    // Duplicate bbb appears once, in first-reference order (bbb, aaa).
    // The deterministic order of JSON unresolvedGuids/resolved depends on this.
    try testing.expectEqual(@as(usize, 2), fd.unresolved_guids.len);
    try testing.expectEqualStrings("bbb", fd.unresolved_guids[0]);
    try testing.expectEqualStrings("aaa", fd.unresolved_guids[1]);
}

test "diff: removed document enumerates fields with vector collapse" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before =
        \\--- !u!4 &4
        \\Transform:
        \\  m_GameObject: {fileID: 1}
        \\  m_LocalPosition: {x: 4, y: 0, z: 0}
        \\  maxHp: 100
    ;
    const fd = try compute(arena, before, "");
    const d = findDoc(fd, 4).?;
    try testing.expectEqual(model.Status.removed, d.component.status);
    // Symmetric with the added side: m_GameObject hidden, Position a single vector row, values on before.
    try testing.expectEqual(@as(usize, 2), d.component.fields.len);
    try testing.expectEqualStrings("Position", d.component.fields[0].path);
    try testing.expectEqual(model.Status.removed, d.component.fields[0].status);
    try testing.expectEqualStrings("(4, 0, 0)", d.component.fields[0].before.?.scalar);
    try testing.expect(d.component.fields[0].after == null);
    try testing.expectEqualStrings("Max Hp", d.component.fields[1].path);
    try testing.expectEqualStrings("100", d.component.fields[1].before.?.scalar);
}

const parser = @import("parser.zig");
const classid = @import("classid.zig");
const inspector = @import("inspector.zig");
const dictionary = @import("merge_dictionary.zig");
const diff_overrides = @import("diff_overrides.zig");
const Node = model.Node;
const Status = model.Status;
const FieldDiff = model.FieldDiff;

pub const DocDiff = struct {
    component: model.ComponentDiff,
    overrides: []model.OverrideDiff = &.{},
};

pub const FlatDiff = struct {
    docs: []DocDiff,
    unresolved_guids: [][]const u8,
    before: []model.Document,
    after: []model.Document,
    before_by_id: std.AutoHashMap(i64, *model.Document),
};

fn buildIndex(arena: std.mem.Allocator, docs: []model.Document) !std.AutoHashMap(i64, *model.Document) {
    var idx = std.AutoHashMap(i64, *model.Document).init(arena);
    try idx.ensureTotalCapacity(@intCast(docs.len));
    for (docs) |*d| {
        const gop = idx.getOrPutAssumeCapacity(d.file_id);
        if (gop.found_existing) return error.DuplicateFileId;
        gop.value_ptr.* = d;
    }
    return idx;
}

fn scriptGuid(doc: *const model.Document) ?[]const u8 {
    const script = Node.asRef(doc.body.get("m_Script")) orelse return null;
    return script.guid;
}

// "Assembly-CSharp::Cylinder1" -> "Cylinder1" (after the last ':').
fn editorClassName(doc: *const model.Document) ?[]const u8 {
    const s = Node.asScalar(doc.body.get("m_EditorClassIdentifier")) orelse return null;
    const tail = if (std.mem.lastIndexOfScalar(u8, s, ':')) |idx| s[idx + 1 ..] else s;
    return if (tail.len != 0) tail else null;
}

// Drop Inspector-hidden entries from the raw field diff and replace path with the display name.
fn presentFields(arena: std.mem.Allocator, raw: []FieldDiff, matched: bool) ![]FieldDiff {
    var kept: usize = 0;
    for (raw) |f| {
        if (inspector.isHidden(f.path)) {
            // An absent owner and fileID 0 both mean the component is unattached.
            if (!matched or !std.mem.eql(u8, f.path, "m_GameObject")) continue;
            const from = if (Node.asRef(f.before)) |r| r.file_id else 0;
            const to = if (Node.asRef(f.after)) |r| r.file_id else 0;
            if (from == to) continue;
        }
        raw[kept] = f;
        raw[kept].path = try inspector.displayPath(arena, f.path);
        kept += 1;
    }
    return raw[0..kept];
}

fn resolvedTypeName(doc: *const model.Document) []const u8 {
    if (classid.typeName(doc.class_id)) |n| return n;
    // Unknown classID falls back to the document's own top-level key.
    return doc.type_name;
}

fn typeChange(arena: std.mem.Allocator, before: *const model.Document, after: *const model.Document) !?FieldDiff {
    const from = resolvedTypeName(before);
    const to = resolvedTypeName(after);
    const same_name = std.mem.eql(u8, from, to);
    if (same_name and before.class_id == after.class_id) return null;
    // Unknown classes can use the same top-level key for different class IDs.
    const values = try arena.alloc(Node, 2);
    values[0] = .{ .scalar = if (same_name) try std.fmt.allocPrint(arena, "{s} (#{d})", .{ from, before.class_id }) else from };
    values[1] = .{ .scalar = if (same_name) try std.fmt.allocPrint(arena, "{s} (#{d})", .{ to, after.class_id }) else to };
    return .{ .path = "Unity Type", .status = .modified, .before = &values[0], .after = &values[1] };
}

// Stripped documents bridge references to a prefab, but have no component data of their own.
fn concrete(doc: ?*model.Document) ?*model.Document {
    const value = doc orelse return null;
    return if (value.stripped) null else value;
}

pub fn compute(arena: std.mem.Allocator, before_src: []const u8, after_src: []const u8) !FlatDiff {
    const before = try parser.parse(arena, before_src);
    const after = try parser.parse(arena, after_src);
    return computeParsed(arena, before, after);
}

// Diff an already-parsed document list (instantiate feeds in mutated docs).
pub fn computeParsed(arena: std.mem.Allocator, before: []model.Document, after: []model.Document) !FlatDiff {
    // Most fileIDs survive an edit. The arena retains each old buffer if the list grows.
    var docs = try std.ArrayList(DocDiff).initCapacity(arena, @max(before.len, after.len));
    // The array hash map preserves first-insertion order, so unresolvedGuids
    // serializes deterministically in reference order.
    var guids: std.StringArrayHashMapUnmanaged(void) = .empty;

    // fileID -> *Document index. Makes the subsequent union walk O(n) instead of
    // an O(n^2) linear scan (matters at scene scale of tens of thousands of docs).
    var before_idx = try buildIndex(arena, before);
    var after_idx = try buildIndex(arena, after);

    // Walk the union of file_ids: first `after` in order (preserving after's order),
    // then process documents that exist only in `before`.
    for (after) |*ad| {
        if (ad.stripped) continue;
        try collectGuids(arena, &guids, ad.body);
        const bd = concrete(before_idx.get(ad.file_id));
        if (bd) |b| try collectGuids(arena, &guids, b.body);
        try docs.append(arena, try diffDocument(arena, bd, ad));
    }
    for (before) |*bd| {
        if (bd.stripped) continue;
        if (concrete(after_idx.get(bd.file_id)) != null) continue;
        try collectGuids(arena, &guids, bd.body);
        try docs.append(arena, try diffDocument(arena, bd, null));
    }

    return .{
        .docs = try docs.toOwnedSlice(arena),
        .unresolved_guids = guids.keys(),
        .before_by_id = before_idx,
        .before = before,
        .after = after,
    };
}

fn diffDocument(arena: std.mem.Allocator, before: ?*const model.Document, after: ?*const model.Document) !DocDiff {
    const doc = after orelse before.?;
    const status: Status = if (before == null) .added else if (after == null) .removed else .unchanged;
    var result = DocDiff{ .component = .{
        .file_id = doc.file_id,
        .class_id = doc.class_id,
        .type_name = resolvedTypeName(doc),
        .script_guid = scriptGuid(doc),
        .class_name = if (doc.class_id != 1001 or after == null) editorClassName(doc) else null,
        .status = status,
        .fields = &.{},
    } };
    const change = if (status == .unchanged) try typeChange(arena, before.?, doc) else null;
    if (doc.class_id == 1001) {
        result.overrides = if (status == .unchanged)
            try diff_overrides.diffOverrides(arena, before.?, after.?)
        else
            try diff_overrides.soleInstanceOverrides(arena, doc, status);
        if (change) |field| {
            const rows = try arena.alloc(model.OverrideDiff, result.overrides.len + 1);
            rows[0] = .{ .group = "Hierarchy", .label = field.path, .status = field.status, .before = field.before, .after = field.after };
            @memcpy(rows[1..], result.overrides);
            result.overrides = rows;
        }
        if (status == .unchanged and result.overrides.len != 0) result.component.status = .modified;
    } else {
        var raw: std.ArrayList(FieldDiff) = .empty;
        if (status == .unchanged) {
            if (change) |field| try raw.append(arena, field);
            try diffNode(arena, &raw, "", before.?.body, after.?.body);
        } else {
            for (doc.body.map) |entry| try flattenSubtree(arena, &raw, entry.key, entry.value, status);
        }
        result.component.fields = try presentFields(arena, raw.items, status == .unchanged);
        if (status == .unchanged and result.component.fields.len != 0) result.component.status = .modified;
    }
    return result;
}

// Recursive field diff. `prefix` is the dot/index-separated path into `a`/`b`.
fn diffNode(
    arena: std.mem.Allocator,
    out: *std.ArrayList(FieldDiff),
    prefix: []const u8,
    a: *const Node,
    b: *const Node,
) std.mem.Allocator.Error!void {
    const both_maps = a.* == .map and b.* == .map;
    const both_seqs = a.* == .seq and b.* == .seq;
    if (both_maps or both_seqs) {
        // Visibility depends only on the first segment. Hidden collections still
        // participate in GUID and hierarchy resolution, but need no field paths.
        if (prefix.len != 0 and inspector.isHidden(prefix)) return;
        if (try diffDictionary(arena, out, prefix, a, b)) return;
        if (both_maps) return diffMap(arena, out, prefix, a.map, b.map, null);
        return diffSeq(arena, out, prefix, a.seq, b.seq);
    }
    // Leaf (scalar/ref) or a change of kind.
    if (!Node.eql(a, b)) {
        try out.append(arena, .{ .path = prefix, .status = .modified, .before = a, .after = b });
    }
}

const parallel_fields: dictionary.PairFields = .{ .key = "m_Keys", .value = "m_Values" };

fn alreadyCompared(fields: ?dictionary.PairFields, key: []const u8) bool {
    const pair = fields orelse return false;
    return std.mem.eql(u8, key, pair.key) or std.mem.eql(u8, key, pair.value);
}

fn diffMap(
    arena: std.mem.Allocator,
    out: *std.ArrayList(FieldDiff),
    prefix: []const u8,
    a: []model.Entry,
    b: []model.Entry,
    projected: ?dictionary.PairFields,
) std.mem.Allocator.Error!void {
    // Keys in a: modified/removed or recurse
    for (a) |ea| {
        if (alreadyCompared(projected, ea.key)) continue;
        const path = try joinKey(arena, prefix, ea.key);
        if (model.findValue(b, ea.key)) |bv| {
            try diffNode(arena, out, path, ea.value, bv);
        } else {
            try flattenSubtree(arena, out, path, ea.value, .removed);
        }
    }
    // Keys only in b: added
    for (b) |eb| {
        if (alreadyCompared(projected, eb.key)) continue;
        if (model.findValue(a, eb.key) == null) {
            const path = try joinKey(arena, prefix, eb.key);
            try flattenSubtree(arena, out, path, eb.value, .added);
        }
    }
}

pub fn diffSeq(
    arena: std.mem.Allocator,
    out: *std.ArrayList(FieldDiff),
    prefix: []const u8,
    a: []*Node,
    b: []*Node,
) std.mem.Allocator.Error!void {
    const n = @min(a.len, b.len);
    for (a[0..n], b[0..n], 0..) |ea, eb, i| {
        const path = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ prefix, i });
        try diffNode(arena, out, path, ea, eb);
    }
    for (a[n..], n..) |ea, i| {
        const path = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ prefix, i });
        try flattenSubtree(arena, out, path, ea, .removed);
    }
    for (b[n..], n..) |eb, i| {
        const path = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ prefix, i });
        try flattenSubtree(arena, out, path, eb, .added);
    }
}

// Keyed matching accounts for only the key and value. Other fields belong
// to the matched item for pair sequences, or to the wrapper for parallel arrays.
fn flattenSiblings(
    arena: std.mem.Allocator,
    out: *std.ArrayList(FieldDiff),
    prefix: []const u8,
    entries: []model.Entry,
    projected: dictionary.PairFields,
    status: Status,
) std.mem.Allocator.Error!void {
    for (entries) |field| {
        if (alreadyCompared(projected, field.key)) continue;
        try flattenSubtree(arena, out, try joinKey(arena, prefix, field.key), field.value, status);
    }
}

fn flattenEntry(
    arena: std.mem.Allocator,
    out: *std.ArrayList(FieldDiff),
    path: []const u8,
    entry: dictionary.Entry,
    shape: dictionary.Shape,
    status: Status,
) std.mem.Allocator.Error!void {
    try flattenSubtree(arena, out, path, entry.value, status);
    if (dictionary.pairFields(shape)) |fields| {
        try flattenSiblings(arena, out, path, entry.item.map, fields, status);
    }
}

fn diffDictionary(
    arena: std.mem.Allocator,
    out: *std.ArrayList(FieldDiff),
    prefix: []const u8,
    a: *const Node,
    b: *const Node,
) std.mem.Allocator.Error!bool {
    switch (dictionary.detect(a, b, null)) {
        .none, .malformed => return false,
        .shape => |shape| {
            const before = (try dictionary.entries(arena, a, shape)) orelse return false;
            const after = (try dictionary.entries(arena, b, shape)) orelse return false;
            for (before) |entry| {
                const path = try dictionary.keyPath(arena, prefix, entry.key);
                if (dictionary.find(after, entry.key)) |matched| {
                    try diffNode(arena, out, path, entry.value, matched.value);
                    if (dictionary.pairFields(shape)) |fields| {
                        try diffMap(arena, out, path, entry.item.map, matched.item.map, fields);
                    }
                } else {
                    try flattenEntry(arena, out, path, entry, shape, .removed);
                }
            }
            for (after) |entry| {
                if (dictionary.contains(before, entry.key)) continue;
                try flattenEntry(arena, out, try dictionary.keyPath(arena, prefix, entry.key), entry, shape, .added);
            }
            if (shape == .parallel) try diffMap(arena, out, prefix, a.map, b.map, parallel_fields);
            return true;
        },
    }
}

fn joinKey(arena: std.mem.Allocator, prefix: []const u8, key: []const u8) ![]const u8 {
    if (prefix.len == 0) return key;
    return std.fmt.allocPrint(arena, "{s}.{s}", .{ prefix, key });
}

fn isVectorMap(entries: []model.Entry) bool {
    if (entries.len < 2 or entries.len > 4) return false;
    for (entries) |e| {
        if (e.value.* != .scalar) return false;
        if (e.key.len != 1) return false;
        if (std.mem.indexOfScalar(u8, "xyzwrgba", e.key[0]) == null) return false;
    }
    return true;
}

fn vectorNode(arena: std.mem.Allocator, entries: []model.Entry) !*Node {
    var vals: [4][]const u8 = undefined;
    for (entries, 0..) |e, i| vals[i] = e.value.scalar;
    return inspector.joinedScalarNode(arena, vals[0..entries.len]);
}

fn appendLeaf(arena: std.mem.Allocator, out: *std.ArrayList(FieldDiff), path: []const u8, status: Status, node: *const Node) !void {
    try out.append(arena, switch (status) {
        .added => .{ .path = path, .status = .added, .before = null, .after = node },
        .removed => .{ .path = path, .status = .removed, .before = node, .after = null },
        else => unreachable,
    });
}

// Empty collections have no child to carry the addition or removal into a report.
const empty_map = Node{ .scalar = "{}" };
const empty_sequence = Node{ .scalar = "[]" };

// Expand an added/removed subtree into leaves. A vector-like map collapses to one row.
fn flattenSubtree(
    arena: std.mem.Allocator,
    out: *std.ArrayList(FieldDiff),
    prefix: []const u8,
    node: *const Node,
    status: Status,
) std.mem.Allocator.Error!void {
    switch (dictionary.detect(node, node, node)) {
        .shape => |shape| {
            if ((try dictionary.entries(arena, node, shape))) |list| {
                if (list.len == 0) try appendLeaf(arena, out, prefix, status, &empty_map);
                for (list) |entry| {
                    try flattenEntry(arena, out, try dictionary.keyPath(arena, prefix, entry.key), entry, shape, status);
                }
                if (shape == .parallel) try flattenSiblings(arena, out, prefix, node.map, parallel_fields, status);
                return;
            }
        },
        else => {},
    }
    switch (node.*) {
        .map => |entries| {
            if (entries.len == 0) return appendLeaf(arena, out, prefix, status, &empty_map);
            if (isVectorMap(entries)) {
                try appendLeaf(arena, out, prefix, status, try vectorNode(arena, entries));
                return;
            }
            for (entries) |e| try flattenSubtree(arena, out, try joinKey(arena, prefix, e.key), e.value, status);
        },
        .seq => |items| {
            if (items.len == 0) return appendLeaf(arena, out, prefix, status, &empty_sequence);
            for (items, 0..) |it, i| {
                const path = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ prefix, i });
                try flattenSubtree(arena, out, path, it, status);
            }
        },
        else => try appendLeaf(arena, out, prefix, status, node),
    }
}

// ---- guid collection ----

fn collectGuids(arena: std.mem.Allocator, set: *std.StringArrayHashMapUnmanaged(void), node: *const Node) std.mem.Allocator.Error!void {
    switch (node.*) {
        .ref => |r| if (r.guid) |g| try set.put(arena, g, {}),
        .map => |entries| for (entries) |e| try collectGuids(arena, set, e.value),
        .seq => |items| for (items) |it| try collectGuids(arena, set, it),
        .scalar => {},
    }
}

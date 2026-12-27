const std = @import("std");
const merge_model = @import("merge_model.zig");
const model = @import("model.zig");
const prefab = @import("prefab.zig");
const source = @import("source.zig");

const testing = std.testing;

pub const Index = struct {
    documents: std.AutoHashMapUnmanaged(merge_model.DocumentId, *const model.Document) = .empty,
    // A local link stores no class ID. Two documents with the same file ID
    // can be offered for conflict resolution but cannot prove a link's type.
    targets: std.AutoHashMapUnmanaged(i64, ?*const model.Document) = .empty,

    pub fn init(arena: std.mem.Allocator, parsed: source.ParsedFile) merge_model.Error!Index {
        var result: Index = .{};
        for (parsed.documents) |*doc| {
            const entry = try result.documents.getOrPut(arena, documentId(doc.*));
            if (entry.found_existing) return error.MalformedInput;
            entry.value_ptr.* = doc;
            const target = try result.targets.getOrPut(arena, doc.file_id);
            target.value_ptr.* = if (target.found_existing) null else doc;
        }
        return result;
    }

    pub fn document(self: *const Index, id: merge_model.DocumentId) ?*const model.Document {
        return self.documents.get(id);
    }

    pub fn hasReplacements(self: *const Index, other: *const Index) bool {
        var entries = self.targets.iterator();
        while (entries.next()) |entry| {
            const target = other.targets.get(entry.key_ptr.*) orelse continue;
            if (!sameTargetType(entry.value_ptr.* orelse return true, target orelse return true)) return true;
        }
        return false;
    }
};

pub fn sameTargetType(a: *const model.Document, b: *const model.Document) bool {
    if (a.class_id != b.class_id or !std.mem.eql(u8, a.type_name, b.type_name)) return false;
    if (a.class_id != 114) return true;
    const left = a.body.get("m_Script");
    const right = b.body.get("m_Script");
    if (left == null or right == null) return left == right;
    return model.Node.eql(left.?, right.?);
}

pub fn documentId(document: model.Document) merge_model.DocumentId {
    return .{ .class_id = document.class_id, .file_id = document.file_id };
}

pub fn refEql(a: merge_model.RefId, b: merge_model.RefId) bool {
    if (a.file_id != b.file_id or a.type_id != b.type_id) return false;
    if (a.guid == null or b.guid == null) return a.guid == null and b.guid == null;
    return std.mem.eql(u8, a.guid.?, b.guid.?);
}

pub fn rejectDuplicateDocuments(
    arena: std.mem.Allocator,
    documents: []const model.Document,
) merge_model.Error!void {
    var identifiers: std.AutoHashMapUnmanaged(merge_model.DocumentId, void) = .empty;
    for (documents) |document| {
        const result = try identifiers.getOrPut(arena, documentId(document));
        if (result.found_existing) return error.MalformedInput;
    }
}

pub const ComponentOwnerIndex = std.AutoHashMapUnmanaged(i64, i64);

// ScriptableObjects share class ID 114 with attached MonoBehaviours, but
// their explicitly null GameObject does not name a component owner.
pub fn standaloneScript(document: model.Document) bool {
    if (document.class_id != 114) return false;
    const owner = model.Node.asRef(document.body.get("m_GameObject")) orelse return false;
    return owner.guid == null and owner.file_id == 0;
}

pub fn managedId(node: *const model.Node) ?i64 {
    const value = model.Node.asScalar(node.get("rid")) orelse return null;
    return std.fmt.parseInt(i64, value, 10) catch null;
}

pub fn registryEntry(registry: *const model.Node, id: i64) ?*const model.Node {
    if (registry.* == .seq) for (registry.seq) |item| {
        if (managedId(item) == id) return item;
    };
    return null;
}

// A nested field belongs to the registered instance, not its array slot.
// A replacement class may give a field of the same name a different type.
pub fn managedOrigin(registry: *const model.Node, item: *const model.Node) ?*const model.Node {
    const original = registryEntry(registry, managedId(item) orelse return null) orelse return null;
    const previous = original.get("type") orelse return null;
    const current = item.get("type") orelse return null;
    return if (model.Node.eql(previous, current)) original else null;
}

pub fn isManagedLink(node: *const model.Node) bool {
    return node.* == .map and node.map.len == 1 and std.mem.eql(u8, node.map[0].key, "rid");
}

pub fn managedRefIds(document: model.Document) ?*const model.Node {
    const registry = document.body.get("references") orelse return null;
    const version = model.Node.asScalar(registry.get("version")) orelse return null;
    if (!std.mem.eql(u8, version, "2")) return null;
    return registry.get("RefIds");
}

pub fn componentOwners(
    arena: std.mem.Allocator,
    documents: []const model.Document,
) merge_model.Error!ComponentOwnerIndex {
    var owners: ComponentOwnerIndex = .empty;
    for (documents) |document| {
        if (document.class_id != 1) continue;
        const components = document.body.get("m_Component") orelse continue;
        if (components.* != .seq) return error.UnsupportedStructure;
        for (components.seq) |item| {
            if (item.* != .map) return error.UnsupportedStructure;
            const component = model.Node.asRef(item.get("component")) orelse
                return error.UnsupportedStructure;
            const result = try owners.getOrPut(arena, component.file_id);
            if (result.found_existing) return error.InvalidMerge;
            result.value_ptr.* = document.file_id;
        }
    }
    return owners;
}

pub const SequenceKind = enum {
    components,
    children,
    prefab_properties,
    prefab_added_components,
    prefab_removed_components,
    prefab_added_game_objects,
    prefab_removed_game_objects,
};

pub fn sequenceKind(class_id: u32, property_path: []const u8) ?SequenceKind {
    if (class_id == 1 and std.mem.eql(u8, property_path, "m_Component")) return .components;
    if ((class_id == 4 or class_id == 224) and std.mem.eql(u8, property_path, "m_Children")) return .children;
    if (class_id != 1001) return null;
    if (std.mem.eql(u8, property_path, "m_Modification.m_Modifications")) return .prefab_properties;
    if (std.mem.eql(u8, property_path, "m_Modification.m_AddedComponents")) return .prefab_added_components;
    if (std.mem.eql(u8, property_path, "m_Modification.m_RemovedComponents")) return .prefab_removed_components;
    if (std.mem.eql(u8, property_path, "m_Modification.m_AddedGameObjects")) return .prefab_added_game_objects;
    if (std.mem.eql(u8, property_path, "m_Modification.m_RemovedGameObjects")) return .prefab_removed_game_objects;
    return null;
}

pub const SequenceItemId = struct {
    target: merge_model.RefId,
    property_path: ?[]const u8 = null,
    added_object: ?merge_model.RefId = null,
    override_kind: ?merge_model.PrefabOverrideKind = null,

    pub fn key(identity: SequenceItemId, arena: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
        return std.fmt.allocPrint(
            arena,
            "{d}|{s}|{?d}|{s}|{?d}|{s}|{?d}|{?d}",
            .{
                identity.target.file_id,
                identity.target.guid orelse "",
                identity.target.type_id,
                identity.property_path orelse "",
                if (identity.added_object) |added| added.file_id else null,
                if (identity.added_object) |added| added.guid orelse "" else "",
                if (identity.added_object) |added| added.type_id else null,
                if (identity.override_kind) |override_kind| @backingInt(override_kind) else null,
            },
        );
    }
};

pub fn sequenceItemId(kind: SequenceKind, item: *const model.Node) ?SequenceItemId {
    return switch (kind) {
        .components => itemFileIdField(item, "component"),
        .children => directFileId(item),
        .prefab_properties => prefabOverride(item, .property),
        .prefab_added_components => prefabOverride(item, .added_component),
        .prefab_removed_components => prefabOverride(item, .removed_component),
        .prefab_added_game_objects => prefabOverride(item, .added_game_object),
        .prefab_removed_game_objects => prefabOverride(item, .removed_game_object),
    };
}

fn itemFileIdField(item: *const model.Node, field: []const u8) ?SequenceItemId {
    if (item.* != .map) return null;
    return directFileId(item.get(field) orelse return null);
}

fn directFileId(item: *const model.Node) ?SequenceItemId {
    const target = model.Node.asRef(item) orelse return null;
    return .{ .target = .{ .file_id = target.file_id, .guid = null, .type_id = null } };
}

fn prefabOverride(
    item: *const model.Node,
    kind: merge_model.PrefabOverrideKind,
) ?SequenceItemId {
    const override = prefab.overrideItem(kind, item);
    const target = refId(override.target orelse return null);
    if (kind == .property and override.property_path.len == 0) return null;
    return .{
        .target = target,
        .property_path = if (kind == .property) override.property_path else null,
        .added_object = switch (kind) {
            .added_component, .added_game_object => refId(override.object orelse return null),
            .property, .removed_component, .removed_game_object => null,
        },
        .override_kind = kind,
    };
}

fn refId(value: model.Ref) merge_model.RefId {
    return .{ .file_id = value.file_id, .guid = value.guid, .type_id = value.type_id };
}

test "merge identity: document and references use stable Unity identifiers" {
    const id = documentId(.{ .class_id = 4, .file_id = 900, .type_name = "Transform", .body = undefined });
    try testing.expectEqual(@as(u32, 4), id.class_id);
    try testing.expectEqual(@as(i64, 900), id.file_id);

    const cases = [_]struct {
        left: merge_model.RefId,
        right: merge_model.RefId,
        equal: bool,
    }{
        .{
            .left = .{ .file_id = 7, .guid = "aaa", .type_id = 3 },
            .right = .{ .file_id = 8, .guid = "aaa", .type_id = 3 },
            .equal = false,
        },
        .{
            .left = .{ .file_id = 7, .guid = "aaa", .type_id = 3 },
            .right = .{ .file_id = 7, .guid = "bbb", .type_id = 3 },
            .equal = false,
        },
        .{
            .left = .{ .file_id = 7, .guid = "aaa", .type_id = 3 },
            .right = .{ .file_id = 7, .guid = "aaa", .type_id = 4 },
            .equal = false,
        },
        .{
            .left = .{ .file_id = 7, .guid = null, .type_id = null },
            .right = .{ .file_id = 7, .guid = null, .type_id = null },
            .equal = true,
        },
        .{
            .left = .{ .file_id = 7, .guid = null, .type_id = null },
            .right = .{ .file_id = 7, .guid = "aaa", .type_id = null },
            .equal = false,
        },
        .{
            .left = .{ .file_id = 7, .guid = null, .type_id = 3 },
            .right = .{ .file_id = 7, .guid = null, .type_id = null },
            .equal = false,
        },
    };
    for (cases) |case| {
        try testing.expectEqual(case.equal, refEql(case.left, case.right));
    }
}

test "merge identity: component owners use component and GameObject identifiers" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const documents = try @import("parser.zig").parse(
        arena,
        "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 4}\n  - component: {fileID: 54}\n",
    );

    const owners = try componentOwners(arena, documents);

    try testing.expectEqual(@as(i64, 1), owners.get(4).?);
    try testing.expectEqual(@as(i64, 1), owners.get(54).?);
}

test "merge identity: component owners reject one component with two owners" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const documents = try @import("parser.zig").parse(
        arena,
        "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 54}\n" ++
            "--- !u!1 &2\nGameObject:\n  m_Component:\n  - component: {fileID: 54}\n",
    );

    try testing.expectError(error.InvalidMerge, componentOwners(arena, documents));
}

test "merge identity: every Prefab sequence uses its semantic fields" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const documents = try @import("parser.zig").parse(arena,
        \\--- !u!1001 &1001
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications:
        \\    - target: {fileID: 1, guid: aaa, type: 3}
        \\      propertyPath: m_Name
        \\      value: Player
        \\    m_AddedComponents:
        \\    - targetCorrespondingSourceObject: {fileID: 2, guid: aaa, type: 3}
        \\      addedObject: {fileID: 3, guid: bbb, type: 4}
        \\    m_RemovedComponents:
        \\    - {fileID: 4, guid: aaa, type: 3}
        \\    m_AddedGameObjects:
        \\    - targetCorrespondingSourceObject: {fileID: 5, guid: aaa, type: 3}
        \\      addedObject: {fileID: 6, guid: bbb, type: 4}
        \\    m_RemovedGameObjects:
        \\    - {fileID: 7, guid: aaa, type: 3}
    );
    const modification = model.findValue(documents[0].body.map, "m_Modification").?.map;

    const property = sequenceItemId(
        .prefab_properties,
        model.findValue(modification, "m_Modifications").?.seq[0],
    ).?;
    try testing.expectEqualStrings("m_Name", property.property_path.?);
    try testing.expectEqual(merge_model.PrefabOverrideKind.property, property.override_kind.?);
    try testing.expectEqual(@as(i64, 1), property.target.file_id);
    try testing.expectEqualStrings("aaa", property.target.guid.?);
    try testing.expectEqual(@as(?i64, 3), property.target.type_id);

    const cases = [_]struct {
        field: []const u8,
        kind: SequenceKind,
        target: i64,
        added_object: ?i64,
        override_kind: merge_model.PrefabOverrideKind,
    }{
        .{ .field = "m_AddedComponents", .kind = .prefab_added_components, .target = 2, .added_object = 3, .override_kind = .added_component },
        .{ .field = "m_RemovedComponents", .kind = .prefab_removed_components, .target = 4, .added_object = null, .override_kind = .removed_component },
        .{ .field = "m_AddedGameObjects", .kind = .prefab_added_game_objects, .target = 5, .added_object = 6, .override_kind = .added_game_object },
        .{ .field = "m_RemovedGameObjects", .kind = .prefab_removed_game_objects, .target = 7, .added_object = null, .override_kind = .removed_game_object },
    };
    for (cases) |case| {
        const item = model.findValue(modification, case.field).?.seq[0];
        const identity = sequenceItemId(case.kind, item).?;
        try testing.expectEqual(case.target, identity.target.file_id);
        try testing.expectEqualStrings("aaa", identity.target.guid.?);
        try testing.expectEqual(@as(?i64, 3), identity.target.type_id);
        try testing.expectEqual(case.added_object, if (identity.added_object) |added_object| added_object.file_id else null);
        if (identity.added_object) |added_object| {
            try testing.expectEqualStrings("bbb", added_object.guid.?);
            try testing.expectEqual(@as(?i64, 4), added_object.type_id);
        }
        try testing.expectEqual(case.override_kind, identity.override_kind.?);
    }

    var child = model.Node{ .ref = .{ .file_id = 8, .guid = "child-guid", .type_id = 224 } };
    const child_id = sequenceItemId(.children, &child).?.target;
    try testing.expectEqual(@as(i64, 8), child_id.file_id);
    try testing.expect(child_id.guid == null);
    try testing.expect(child_id.type_id == null);
}

test "merge identity: sequence classification uses class and property path" {
    const cases = [_]struct {
        class_id: u32,
        property_path: []const u8,
        kind: SequenceKind,
    }{
        .{ .class_id = 1, .property_path = "m_Component", .kind = .components },
        .{ .class_id = 4, .property_path = "m_Children", .kind = .children },
        .{ .class_id = 224, .property_path = "m_Children", .kind = .children },
        .{ .class_id = 1001, .property_path = "m_Modification.m_Modifications", .kind = .prefab_properties },
        .{ .class_id = 1001, .property_path = "m_Modification.m_AddedComponents", .kind = .prefab_added_components },
        .{ .class_id = 1001, .property_path = "m_Modification.m_RemovedComponents", .kind = .prefab_removed_components },
        .{ .class_id = 1001, .property_path = "m_Modification.m_AddedGameObjects", .kind = .prefab_added_game_objects },
        .{ .class_id = 1001, .property_path = "m_Modification.m_RemovedGameObjects", .kind = .prefab_removed_game_objects },
    };
    for (cases) |case| {
        try testing.expectEqual(case.kind, sequenceKind(case.class_id, case.property_path).?);
    }
    try testing.expect(sequenceKind(114, "m_Component") == null);
    try testing.expect(sequenceKind(1001, "m_Unknown") == null);
}

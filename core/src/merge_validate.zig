const std = @import("std");
const merge = @import("merge.zig");
const merge_identity = @import("merge_identity.zig");
const merge_model = @import("merge_model.zig");
const merge_test_support = @import("merge_test_support.zig");
const model = @import("model.zig");
const parser = @import("parser.zig");

const merge_validate = @This();
const testing = std.testing;

pub const Diagnostic = struct {
    message: []const u8 = "Result is not valid Unity YAML.",
    file_id: ?i64 = null,
    property_path: []const u8 = "",
    related_id: ?i64 = null,

    pub fn text(self: Diagnostic, arena: std.mem.Allocator) ![]const u8 {
        const location = if (self.file_id) |id| try std.fmt.allocPrint(arena, "#{d}{s}{s}: ", .{
            id, if (self.property_path.len == 0) "" else ".", self.property_path,
        }) else "";
        const target = if (self.related_id) |id| try std.fmt.allocPrint(arena, " (#{d})", .{id}) else "";
        return std.fmt.allocPrint(arena, "{s}{s}{s}", .{ location, self.message, target });
    }
};

// Unity checks the physics family per GameObject, not per scene or fileID.
// Compound colliders are legal; even two different body classes are not.
const Physics = struct {
    const Dimension = enum { d2, d3 };
    dimension: ?Dimension = null,
    body: bool = false,
    controller: bool = false,

    fn add(self: *Physics, class_id: u32) ?[]const u8 {
        const dimension: Dimension = switch (class_id) {
            50 => .d2, // Rigidbody2D
            54, 171741748 => .d3, // Rigidbody, ArticulationBody
            // Collider2D and Collider subclasses from Unity's ClassID Reference.
            53, 58, 60, 61, 66, 68, 70, 19719996, 893571522 => .d2,
            56, 64, 65, 135, 136, 143, 146, 154 => .d3,
            else => return null,
        };
        if (self.dimension != null and self.dimension != dimension)
            return "Cannot mix 2D and 3D physics bodies or colliders on one GameObject.";
        self.dimension = dimension;
        switch (class_id) {
            50, 54, 171741748 => {
                if (self.body) return "Multiple physics bodies on one GameObject.";
                self.body = true;
            },
            143 => {
                if (self.controller) return "Multiple CharacterControllers on one GameObject.";
                self.controller = true;
            },
            else => {},
        }
        return null;
    }
};

const Index = struct {
    arena: std.mem.Allocator,
    documents: std.AutoHashMapUnmanaged(i64, *const model.Document),
    all_documents: []const model.Document,
    diagnostic: ?*Diagnostic = null,

    fn init(
        arena: std.mem.Allocator,
        documents: []const model.Document,
    ) merge_model.Error!Index {
        var by_file_id: std.AutoHashMapUnmanaged(i64, *const model.Document) = .empty;
        for (documents) |*document| try by_file_id.put(arena, document.file_id, document);
        return .{ .arena = arena, .documents = by_file_id, .all_documents = documents };
    }

    fn subject(self: *const Index, file_id: i64, path: []const u8) void {
        if (self.diagnostic) |diagnostic| {
            diagnostic.file_id = file_id;
            diagnostic.property_path = path;
            diagnostic.related_id = null;
        }
    }

    fn invalid(self: *const Index, message: []const u8) merge_model.Error {
        if (self.diagnostic) |diagnostic| diagnostic.message = message;
        return error.InvalidMerge;
    }

    fn requireUniqueFileIds(self: *const Index) merge_model.Error!void {
        var identifiers: std.AutoHashMapUnmanaged(i64, void) = .empty;
        for (self.all_documents) |document| {
            self.subject(document.file_id, "");
            const entry = try identifiers.getOrPut(self.arena, document.file_id);
            if (entry.found_existing) return self.invalid("Duplicate fileID.");
        }
    }

    fn requireInternalReferences(self: *const Index) merge_model.Error!void {
        for (self.all_documents) |document| {
            self.subject(document.file_id, "");
            try self.requireNodeReferences(document.body, "");
        }
    }

    fn requireNodeReferences(
        self: *const Index,
        node: *const model.Node,
        path: []const u8,
    ) merge_model.Error!void {
        switch (node.*) {
            .ref => |reference| {
                if (reference.guid == null and reference.file_id != 0 and
                    !self.documents.contains(reference.file_id))
                {
                    if (self.diagnostic) |diagnostic| {
                        diagnostic.property_path = path;
                        diagnostic.related_id = reference.file_id;
                    }
                    return self.invalid("Reference target is missing.");
                }
            },
            .map => |entries| for (entries) |entry| try self.requireNodeReferences(entry.value, if (self.diagnostic == null) "" else try std.fmt.allocPrint(self.arena, "{s}{s}{s}", .{ path, if (path.len == 0) "" else ".", entry.key })),
            .seq => |items| for (items, 0..) |item, index| try self.requireNodeReferences(item, if (self.diagnostic == null) "" else try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ path, index })),
            .scalar => {},
        }
    }

    // Only a linked stripped document can inherit missing fields from a source prefab.
    fn strippedInstance(self: *const Index, document: model.Document) ?*const model.Document {
        if (!document.stripped) return null;
        const source = model.Node.asRef(document.body.get("m_CorrespondingSourceObject")) orelse return null;
        const link = model.Node.asRef(document.body.get("m_PrefabInstance")) orelse return null;
        if (source.guid == null or source.file_id == 0 or link.guid != null or link.file_id == 0) return null;
        const instance = self.documents.get(link.file_id) orelse return null;
        return if (instance.class_id == 1001) instance else null;
    }

    fn requireComponentOwnership(self: *const Index) merge_model.Error!void {
        var owners: std.AutoHashMapUnmanaged(i64, i64) = .empty;
        for (self.all_documents) |document| {
            self.subject(document.file_id, "");
            if (document.class_id != 1) continue;
            const components = document.body.get("m_Component") orelse {
                if (self.strippedInstance(document) != null) continue;
                return self.invalid("Component membership and owner reference disagree.");
            };
            if (components.* != .seq) return self.invalid("Component membership and owner reference disagree.");
            var transform_count: usize = 0;
            var physics: Physics = .{};
            for (components.seq) |item| {
                if (item.* != .map) return self.invalid("Component membership and owner reference disagree.");
                const component_node = item.get("component") orelse
                    return self.invalid("Component membership and owner reference disagree.");
                if (component_node.* != .ref or component_node.ref.guid != null or
                    component_node.ref.file_id == 0) return self.invalid("Component membership and owner reference disagree.");
                const component = self.documents.get(component_node.ref.file_id) orelse
                    return self.invalid("Component membership and owner reference disagree.");
                if (component.class_id == 4 or component.class_id == 224) transform_count += 1;
                if (physics.add(component.class_id)) |message| {
                    self.subject(document.file_id, "m_Component");
                    if (self.diagnostic) |diagnostic| diagnostic.related_id = component.file_id;
                    return self.invalid(message);
                }
                const owner = try owners.getOrPut(self.arena, component.file_id);
                if (owner.found_existing) return self.invalid("Component membership and owner reference disagree.");
                owner.value_ptr.* = document.file_id;
                const back_reference = component.body.get("m_GameObject") orelse
                    return self.invalid("Component membership and owner reference disagree.");
                if (back_reference.* != .ref or back_reference.ref.guid != null or
                    back_reference.ref.file_id != document.file_id) return self.invalid("Component membership and owner reference disagree.");
            }
            if (transform_count != 1) return self.invalid("GameObject must contain exactly one Transform.");
        }
        for (self.all_documents) |document| {
            self.subject(document.file_id, "");
            if (merge_identity.standaloneScript(document) and !owners.contains(document.file_id)) continue;
            const game_object = document.body.get("m_GameObject") orelse {
                if (self.strippedInstance(document) != null) continue;
                if (document.class_id == 4 or document.class_id == 224) return self.invalid("Component membership and owner reference disagree.");
                continue;
            };
            if (game_object.* != .ref or game_object.ref.guid != null or
                game_object.ref.file_id == 0) return self.invalid("Component membership and owner reference disagree.");
            const owner = owners.get(document.file_id) orelse return self.invalid("Component membership and owner reference disagree.");
            if (owner != game_object.ref.file_id) return self.invalid("Component membership and owner reference disagree.");
        }
    }

    fn requireBidirectionalHierarchy(self: *const Index) merge_model.Error!void {
        var parents: std.AutoHashMapUnmanaged(i64, i64) = .empty;
        for (self.all_documents) |document| {
            self.subject(document.file_id, "");
            if (document.class_id != 4 and document.class_id != 224) continue;
            const children = document.body.get("m_Children") orelse {
                if (self.strippedInstance(document) != null) continue;
                return self.invalid("Parent and child lists disagree or reference an invalid Transform.");
            };
            if (children.* != .seq) return self.invalid("Parent and child lists disagree or reference an invalid Transform.");
            for (children.seq) |item| {
                if (item.* != .ref or item.ref.guid != null or item.ref.file_id == 0)
                    return self.invalid("Parent and child lists disagree or reference an invalid Transform.");
                const child = self.documents.get(item.ref.file_id) orelse return self.invalid("Parent and child lists disagree or reference an invalid Transform.");
                if (child.class_id != 4 and child.class_id != 224) return self.invalid("Parent and child lists disagree or reference an invalid Transform.");
                const parent = try parents.getOrPut(self.arena, child.file_id);
                if (parent.found_existing) return self.invalid("Parent and child lists disagree or reference an invalid Transform.");
                parent.value_ptr.* = document.file_id;
            }
        }
        for (self.all_documents) |document| {
            self.subject(document.file_id, "");
            if (document.class_id != 4 and document.class_id != 224) continue;
            // Only a locally listed stripped root must appear in its parent's child list.
            // An unlisted descendant still shares the instance's ancestry for cycle detection.
            if (!parents.contains(document.file_id) and document.body.get("m_Father") == null and
                self.strippedInstance(document) != null) continue;
            const father = try self.hierarchyParent(document);
            if (father.* != .ref or father.ref.guid != null) return self.invalid("Parent and child lists disagree or reference an invalid Transform.");
            if (father.ref.file_id == 0) {
                if (parents.contains(document.file_id)) return self.invalid("Parent and child lists disagree or reference an invalid Transform.");
                continue;
            }
            const parent = self.documents.get(father.ref.file_id) orelse return self.invalid("Parent and child lists disagree or reference an invalid Transform.");
            if (parent.class_id != 4 and parent.class_id != 224) return self.invalid("Parent and child lists disagree or reference an invalid Transform.");
            if (parents.get(document.file_id) != father.ref.file_id) return self.invalid("Parent and child lists disagree or reference an invalid Transform.");
        }
    }

    fn requireSinglePrefabRoot(self: *const Index) merge_model.Error!void {
        var root: ?i64 = null;
        for (self.all_documents) |document| {
            // A variant inherits its root through the instance. Its stripped
            // Transform records are references, not additional local roots.
            if (document.stripped) continue;
            const transform = document.class_id == 4 or document.class_id == 224;
            const parent = if (transform)
                document.body.get("m_Father")
            else if (document.class_id == 1001)
                (document.body.get("m_Modification") orelse continue).get("m_TransformParent")
            else
                continue;
            const reference = model.Node.asRef(parent) orelse continue;
            if (reference.file_id != 0 or reference.guid != null) continue;
            if (root) |previous| {
                self.subject(document.file_id, if (transform) "m_Father" else "m_Modification.m_TransformParent");
                if (self.diagnostic) |diagnostic| diagnostic.related_id = previous;
                return self.invalid("Multiple roots in a prefab.");
            }
            root = document.file_id;
        }
    }

    fn hierarchyParent(self: *const Index, transform: model.Document) merge_model.Error!*const model.Node {
        self.subject(transform.file_id, "m_Father");
        if (transform.body.get("m_Father")) |father| return father;
        const instance = self.strippedInstance(transform) orelse return self.invalid("Missing parent reference.");
        self.subject(instance.file_id, "m_Modification.m_TransformParent");
        const modification = instance.body.get("m_Modification") orelse return self.invalid("Missing prefab modification.");
        return modification.get("m_TransformParent") orelse self.invalid("Missing prefab parent reference.");
    }

    fn requireAcyclicHierarchy(self: *const Index) merge_model.Error!void {
        var complete: std.AutoHashMapUnmanaged(i64, void) = .empty;
        var iterator = self.documents.iterator();
        while (iterator.next()) |entry| {
            const document = entry.value_ptr.*;
            if (document.class_id != 4 and document.class_id != 224) continue;
            if (complete.contains(document.file_id)) continue;
            var path: std.AutoHashMapUnmanaged(i64, void) = .empty;
            var current: ?*const model.Document = document;
            while (current) |transform| {
                if (complete.contains(transform.file_id)) break;
                const father = try self.hierarchyParent(transform.*);
                const visited = try path.getOrPut(self.arena, transform.file_id);
                if (visited.found_existing) return self.invalid("Parent hierarchy contains a cycle.");
                if (father.* != .ref or father.ref.guid != null) return self.invalid("Invalid parent reference.");
                if (father.ref.file_id == 0) break;
                const parent = self.documents.get(father.ref.file_id) orelse break;
                if (parent.class_id != 4 and parent.class_id != 224) break;
                current = parent;
            }
            var path_iterator = path.iterator();
            while (path_iterator.next()) |path_entry| try complete.put(self.arena, path_entry.key_ptr.*, {});
        }
    }
};

pub fn validate(arena: std.mem.Allocator, bytes: []const u8) merge_model.Error!void {
    try validateForPath(arena, bytes, "");
}

pub fn validateForPath(arena: std.mem.Allocator, bytes: []const u8, path: []const u8) merge_model.Error!void {
    try check(arena, bytes, path, null);
}

pub fn validateParsed(arena: std.mem.Allocator, parsed: @import("source.zig").ParsedFile) merge_model.Error!void {
    try checkParsed(arena, parsed, "", null);
}

pub fn diagnose(arena: std.mem.Allocator, bytes: []const u8, path: []const u8) std.mem.Allocator.Error!?Diagnostic {
    var diagnostic: Diagnostic = .{};
    check(arena, bytes, path, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return diagnostic,
    };
    return null;
}

fn check(arena: std.mem.Allocator, bytes: []const u8, path: []const u8, diagnostic: ?*Diagnostic) merge_model.Error!void {
    const parsed = try parser.parseSpanned(arena, bytes);
    try checkParsed(arena, parsed, path, diagnostic);
}

fn checkParsed(arena: std.mem.Allocator, parsed: @import("source.zig").ParsedFile, path: []const u8, diagnostic: ?*Diagnostic) merge_model.Error!void {
    if (parsed.diagnostics.len != 0) return error.InvalidMerge;
    var index = try Index.init(arena, parsed.documents);
    index.diagnostic = diagnostic;
    try index.requireUniqueFileIds();
    try index.requireComponentOwnership();
    try index.requireBidirectionalHierarchy();
    if (std.ascii.endsWithIgnoreCase(path, ".prefab")) try index.requireSinglePrefabRoot();
    try index.requireAcyclicHierarchy();
    try index.requireInternalReferences();
}

test "merge validation: a missing reference identifies its editable property" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    // The TUI must point to the value that needs repair instead of closing on a generic failure.
    const diagnostic = (try diagnose(arena, "--- !u!114 &1\nMonoBehaviour:\n  target: {fileID: 99}\n", "")).?;
    try testing.expectEqual(@as(?i64, 1), diagnostic.file_id);
    try testing.expectEqual(@as(?i64, 99), diagnostic.related_id);
    try testing.expectEqualStrings("target", diagnostic.property_path);
    try testing.expect(try diagnose(arena, "--- !u!114 &1\nMonoBehaviour:\n  target: {fileID: 0}\n", "") == null);
}

test "merge planner: groups both parent lists with the child father" {
    const fixture = merge_test_support.load("reparent-one-side", false);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var built = try merge.build(arena_state.allocator(), fixture.base, fixture.ours, fixture.theirs);
    const atomic = merge_test_support.findAtomicByKind(&built.plan, .reparent).?;
    try testing.expectEqual(@as(usize, 3), atomic.operation_ids.len);
    try testing.expectEqualStrings(fixture.expected, built.partial);
}

test "merge planner: resolves a reparent conflict with the selected hierarchy" {
    const fixture = merge_test_support.load("reparent-conflict", true);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var built = try merge.build(arena, fixture.base, fixture.ours, fixture.theirs);
    const operation = merge_test_support.findOperationByKind(&built.plan, .reparent).?;

    try merge.resolve(arena, &built.plan, operation.id, .{ .take = .ours });

    try testing.expectEqualStrings(fixture.expected, try merge.finish(arena, &built.plan));
}

test "merge planner: moves a Transform between a parent and the root" {
    const fixture = merge_test_support.load("reparent-one-side", false);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const without_parent_child = try std.mem.replaceOwned(
        u8,
        arena,
        fixture.base,
        "  m_Children:\n  - {fileID: 42}\n  m_Father: {fileID: 4}",
        "  m_Children: []\n  m_Father: {fileID: 4}",
    );
    const root = try std.mem.replaceOwned(
        u8,
        arena,
        without_parent_child,
        "  m_Father: {fileID: 40}",
        "  m_Father: {fileID: 0}",
    );

    var to_root = try merge.build(arena, fixture.base, fixture.base, root);
    var from_root = try merge.build(arena, root, root, fixture.base);

    try testing.expectEqualStrings(root, try merge.finish(arena, &to_root.plan));
    try testing.expectEqualStrings(fixture.base, try merge.finish(arena, &from_root.plan));
}

test "merge resolve: a hierarchy cycle remains a take-side choice" {
    const fixture = merge_test_support.load("reparent-cycle", true);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var built = try merge.build(arena, fixture.base, fixture.ours, fixture.theirs);
    const operation = merge_test_support.findOperationByKind(&built.plan, .reparent).?;
    try merge.resolve(arena, &built.plan, operation.id, .{ .take = .theirs });
    try testing.expectEqualStrings(fixture.theirs, try merge.finish(arena, &built.plan));
}

test "merge validation: rejects duplicate file identifiers" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    try testing.expectError(
        error.InvalidMerge,
        validate(
            arena_state.allocator(),
            "--- !u!1 &7\nGameObject:\n  m_Name: First\n" ++
                "--- !u!4 &7\nTransform:\n  m_Father: {fileID: 0}\n",
        ),
    );
}

test "merge validation: rejects a dangling internal reference" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    try testing.expectError(
        error.InvalidMerge,
        validate(
            arena_state.allocator(),
            "--- !u!114 &7\nMonoBehaviour:\n  m_Target: {fileID: 99}\n",
        ),
    );
}

test "merge validation: rejects mismatched component ownership" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const bytes =
        "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 4}\n" ++
        "--- !u!4 &4\nTransform:\n  m_GameObject: {fileID: 2}\n  m_Children: []\n  m_Father: {fileID: 0}\n" ++
        "--- !u!1 &2\nGameObject:\n  m_Component:\n  - component: {fileID: 40}\n" ++
        "--- !u!4 &40\nTransform:\n  m_GameObject: {fileID: 2}\n  m_Children: []\n  m_Father: {fileID: 0}\n";

    try testing.expectError(error.InvalidMerge, validate(arena_state.allocator(), bytes));
}

test "merge validation: rejects two Transforms in one Component list" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const bytes =
        "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 4}\n  - component: {fileID: 40}\n" ++
        "--- !u!4 &4\nTransform:\n  m_GameObject: {fileID: 1}\n  m_Children: []\n  m_Father: {fileID: 0}\n" ++
        "--- !u!4 &40\nTransform:\n  m_GameObject: {fileID: 1}\n  m_Children: []\n  m_Father: {fileID: 0}\n";

    try testing.expectError(error.InvalidMerge, validate(arena_state.allocator(), bytes));
}

test "merge validation: rejects a listed child without a father" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const bytes =
        "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 4}\n" ++
        "--- !u!4 &4\nTransform:\n  m_GameObject: {fileID: 1}\n  m_Children:\n  - {fileID: 42}\n  m_Father: {fileID: 0}\n" ++
        "--- !u!1 &20\nGameObject:\n  m_Component:\n  - component: {fileID: 42}\n" ++
        "--- !u!4 &42\nTransform:\n  m_GameObject: {fileID: 20}\n  m_Children: []\n";

    try testing.expectError(error.InvalidMerge, validate(arena_state.allocator(), bytes));
}

test "merge validation: rejects duplicate parent membership" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const bytes =
        "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 4}\n" ++
        "--- !u!4 &4\nTransform:\n  m_GameObject: {fileID: 1}\n  m_Children:\n  - {fileID: 42}\n  m_Father: {fileID: 0}\n" ++
        "--- !u!1 &10\nGameObject:\n  m_Component:\n  - component: {fileID: 40}\n" ++
        "--- !u!4 &40\nTransform:\n  m_GameObject: {fileID: 10}\n  m_Children:\n  - {fileID: 42}\n  m_Father: {fileID: 0}\n" ++
        "--- !u!1 &20\nGameObject:\n  m_Component:\n  - component: {fileID: 42}\n" ++
        "--- !u!4 &42\nTransform:\n  m_GameObject: {fileID: 20}\n  m_Children: []\n  m_Father: {fileID: 4}\n";

    try testing.expectError(error.InvalidMerge, validate(arena_state.allocator(), bytes));
}

test "merge validation: rejects mismatched parent references" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const bytes =
        "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 4}\n" ++
        "--- !u!4 &4\nTransform:\n  m_GameObject: {fileID: 1}\n  m_Children:\n  - {fileID: 42}\n  m_Father: {fileID: 0}\n" ++
        "--- !u!1 &20\nGameObject:\n  m_Component:\n  - component: {fileID: 42}\n" ++
        "--- !u!4 &42\nTransform:\n  m_GameObject: {fileID: 20}\n  m_Children: []\n  m_Father: {fileID: 0}\n";

    try testing.expectError(error.InvalidMerge, validate(arena_state.allocator(), bytes));
}

test "merge validation: accepts external and built-in references" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const bytes =
        "--- !u!114 &7\nMonoBehaviour:\n" ++
        "  m_External: {fileID: 99, guid: abcdef0123456789abcdef0123456789, type: 3}\n" ++
        "  m_BuiltIn: {fileID: 10001, guid: 0000000000000000f000000000000000, type: 0}\n";

    try validate(arena_state.allocator(), bytes);
}

test "merge validation: accepts every valid hierarchy fixture" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const game_object_add = merge_test_support.load("game-object-add", false);
    const game_object_delete = merge_test_support.load("game-object-delete", false);
    const game_object_delete_edit = merge_test_support.load("game-object-delete-edit", true);
    const reparent_one_side = merge_test_support.load("reparent-one-side", false);
    const reparent_same_parent = merge_test_support.load("reparent-same-parent", false);
    const reparent_conflict = merge_test_support.load("reparent-conflict", true);
    const reparent_cycle = merge_test_support.load("reparent-cycle", true);

    inline for (.{
        game_object_add.expected,
        game_object_delete.expected,
        game_object_delete_edit.expected,
        game_object_delete_edit.partial.?,
        reparent_one_side.expected,
        reparent_same_parent.expected,
        reparent_conflict.expected,
        reparent_conflict.partial.?,
        reparent_cycle.expected,
        reparent_cycle.partial.?,
    }) |bytes| try validate(arena, bytes);
}

test "merge planner: groups a nested GameObject subtree" {
    const base =
        "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 4}\n" ++
        "--- !u!4 &4\nTransform:\n  m_GameObject: {fileID: 1}\n  m_Children: []\n  m_Father: {fileID: 0}\n";
    const theirs =
        "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 4}\n" ++
        "--- !u!4 &4\nTransform:\n  m_GameObject: {fileID: 1}\n  m_Children:\n  - {fileID: 42}\n  m_Father: {fileID: 0}\n" ++
        "--- !u!1 &20\nGameObject:\n  m_Component:\n  - component: {fileID: 42}\n" ++
        "--- !u!4 &42\nTransform:\n  m_GameObject: {fileID: 20}\n  m_Children:\n  - {fileID: 43}\n  m_Father: {fileID: 4}\n" ++
        "--- !u!1 &30\nGameObject:\n  m_Component:\n  - component: {fileID: 43}\n" ++
        "--- !u!4 &43\nTransform:\n  m_GameObject: {fileID: 30}\n  m_Children: []\n  m_Father: {fileID: 42}\n";
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const built = try merge.build(arena_state.allocator(), base, base, theirs);
    var count: usize = 0;
    for (built.plan.atomic_operations) |atomic| if (atomic.kind == .game_object) {
        count += 1;
    };

    try testing.expectEqual(@as(usize, 1), count);
    try testing.expectEqualStrings(theirs, built.partial);
}

test "merge validator: holds a GameObject addition with a duplicate file identifier" {
    const base =
        "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 4}\n" ++
        "--- !u!4 &4\nTransform:\n  m_GameObject: {fileID: 1}\n  m_Children: []\n  m_Father: {fileID: 0}\n" ++
        "--- !u!114 &20\nMonoBehaviour:\n  m_Value: 1\n";
    const theirs =
        "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 4}\n" ++
        "--- !u!4 &4\nTransform:\n  m_GameObject: {fileID: 1}\n  m_Children:\n  - {fileID: 42}\n  m_Father: {fileID: 0}\n" ++
        "--- !u!114 &20\nMonoBehaviour:\n  m_Value: 1\n" ++
        "--- !u!1 &20\nGameObject:\n  m_Component:\n  - component: {fileID: 42}\n" ++
        "--- !u!4 &42\nTransform:\n  m_GameObject: {fileID: 20}\n  m_Children: []\n  m_Father: {fileID: 4}\n";
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const planner = @import("merge_planner.zig");
    const parsed_base = try planner.parseMergeSide(arena, base);
    const parsed_theirs = try planner.parseMergeSide(arena, theirs);
    var plan = try planner.buildSemantic(arena, parsed_base, parsed_base, parsed_theirs);

    try testing.expectEqual(@as(usize, 1), plan.unresolvedCount());
    const partial = try @import("merge_apply.zig").applyResolved(arena, &plan, false);
    try testing.expectEqualStrings(base, partial);
    try validate(arena, partial);

    // Coverage cannot accept an unresolved Base-to-Theirs replay.
    try testing.expectError(error.UnsupportedStructure, merge.build(arena, base, base, theirs));
}

test "semantic recheck: standalone script assets may have a null GameObject" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const asset = "--- !u!114 &11400000\nMonoBehaviour:\n  m_GameObject: {fileID: 0}\n  m_Script: {fileID: 11500000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n  weights: [1, 2]\n";
    // A schema edit elsewhere can bring all three identical blobs into the strategy.
    try testing.expect(try merge.needsSemanticReview(arena, asset));
    const built = try merge.buildWithContext(arena, asset, asset, asset, .{ .require_script_schema = true });
    try testing.expectEqualStrings(asset, try merge.finish(arena, &built.plan));
    try testing.expectError(error.InvalidMerge, validate(arena, "--- !u!54 &1\nRigidbody:\n  m_GameObject: {fileID: 0}\n"));
}

test "semantic recheck: stripped transforms inherit fields from their source prefab" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefab = @embedFile("testdata/plane_before.prefab");
    // The stripped child is listed by a local parent but has no local owner or father fields.
    try testing.expect(try merge.needsSemanticReview(arena, prefab));
    const built = try merge.buildWithContext(arena, prefab, prefab, prefab, .{ .require_script_schema = true });
    try testing.expectEqualStrings(prefab, try merge.finish(arena, &built.plan));
    const detached = try std.mem.replaceOwned(u8, arena, prefab, "m_PrefabInstance: {fileID: 4266200641933383501}", "m_PrefabInstance: {fileID: 0}");
    try testing.expectError(error.InvalidMerge, validate(arena, detached));
}

test "merge validation: stripped transforms cannot parent their own prefab instance indirectly" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const a = "--- !u!1001 &101\nPrefabInstance:\n  m_Modification:\n    m_TransformParent: ";
    const b = "--- !u!1001 &102\nPrefabInstance:\n  m_Modification:\n    m_TransformParent: ";
    const transforms =
        "--- !u!4 &41 stripped\nTransform:\n" ++
        "  m_CorrespondingSourceObject: {fileID: 4, guid: 11111111111111111111111111111111, type: 3}\n" ++
        "  m_PrefabInstance: {fileID: 101}\n" ++
        "--- !u!224 &42 stripped\nRectTransform:\n" ++
        "  m_CorrespondingSourceObject: {fileID: 4, guid: 22222222222222222222222222222222, type: 3}\n" ++
        "  m_PrefabInstance: {fileID: 102}\n";
    const root = "{fileID: 0}\n";
    const under_a = "{fileID: 41}\n";
    const under_b = "{fileID: 42}\n";
    const base = a ++ root ++ b ++ root ++ transforms;
    const ours = a ++ under_b ++ b ++ root ++ transforms;
    const theirs = a ++ root ++ b ++ under_a ++ transforms;
    // Neither stripped transform is listed locally. Each branch is a legal nesting,
    // but combining the two independent edits would leave neither instance at the root.
    try validate(arena, ours);
    try validate(arena, theirs);
    try testing.expectError(error.InvalidMerge, merge.build(arena, base, ours, theirs));
    const diagnostic = (try diagnose(arena, a ++ under_b ++ b ++ under_a ++ transforms, "")).?;
    try testing.expectEqualStrings("Parent hierarchy contains a cycle.", diagnostic.message);
    try testing.expectEqualStrings("m_Modification.m_TransformParent", diagnostic.property_path);
}

test "prefab roots include variants but not stripped proxies or nested instances" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = @embedFile("testdata/merge/component-add/base.prefab");
    const instance = "--- !u!1001 &8\nPrefabInstance:\n  m_Modification:\n    m_TransformParent: ";
    const variant = instance ++ "{fileID: 0}\n";
    // A scene may contain the exact same two roots that invalidate a prefab.
    try validateForPath(arena, root ++ variant, "Multi.unity");
    try testing.expectError(error.InvalidMerge, validateForPath(arena, root ++ variant, "Multi.PREFAB"));
    try validateForPath(arena, root ++ instance ++ "{fileID: 4}\n", "Nested.prefab");
    try validateForPath(arena, variant ++ "--- !u!4 &20 stripped\nTransform:\n  m_CorrespondingSourceObject: {fileID: 4100, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n  m_PrefabInstance: {fileID: 8}\n", "Variant.prefab");
}

test "one GameObject can combine colliders but cannot mix physics families or bodies" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const owner = "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 4}\n  - component: {fileID: 5}\n  - component: {fileID: 6}\n--- !u!4 &4\nTransform:\n  m_GameObject: {fileID: 1}\n  m_Children: []\n  m_Father: {fileID: 0}\n";
    const body = "--- !u!54 &5\nRigidbody:\n  m_GameObject: {fileID: 1}\n";
    const body2d = "--- !u!50 &6\nRigidbody2D:\n  m_GameObject: {fileID: 1}\n";
    const box = "--- !u!65 &5\nBoxCollider:\n  m_GameObject: {fileID: 1}\n";
    const other_box = "--- !u!65 &6\nBoxCollider:\n  m_GameObject: {fileID: 1}\n";
    const box2d = "--- !u!61 &5\nBoxCollider2D:\n  m_GameObject: {fileID: 1}\n";
    // These combinations match Unity's AddComponent rules even when the two
    // branches allocated independent IDs and each branch is valid alone.
    try validate(arena, owner ++ box ++ other_box);
    try validate(arena, owner ++ body ++ other_box);
    try validate(arena, owner ++ box2d ++ body2d);
    try testing.expectError(error.InvalidMerge, validate(arena, owner ++ "--- !u!50 &5\nRigidbody2D:\n  m_GameObject: {fileID: 1}\n" ++ body2d));
    try testing.expectError(error.InvalidMerge, validate(arena, owner ++ body ++ body2d));
    try testing.expectError(error.InvalidMerge, validate(arena, owner ++ body ++ "--- !u!171741748 &6\nArticulationBody:\n  m_GameObject: {fileID: 1}\n"));
    try testing.expectError(error.InvalidMerge, validate(arena, owner ++ box ++ body2d));
    try testing.expectError(error.InvalidMerge, validate(arena, owner ++ box2d ++ other_box));
    try testing.expectError(error.InvalidMerge, validate(arena, owner ++ "--- !u!143 &5\nCharacterController:\n  m_GameObject: {fileID: 1}\n--- !u!143 &6\nCharacterController:\n  m_GameObject: {fileID: 1}\n"));
}

const std = @import("std");
const fields = @import("merge_fields.zig");
const dictionary = @import("merge_dictionary.zig");
const Range = fields.Range;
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

const IdSet = std.AutoHashMapUnmanaged(i64, void);

const Index = struct {
    arena: std.mem.Allocator,
    documents: std.AutoHashMapUnmanaged(i64, *const model.Document),
    all_documents: []const model.Document,
    diagnostic: ?*Diagnostic = null,
    reference_inputs: ?*const [2]merge_identity.Index = null,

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
            // IDs belong to the host, not the file. Collect them first because
            // serialized objects can refer to later entries or to themselves.
            var ids: IdSet = .empty;
            const registry = merge_identity.managedRefIds(document);
            if (registry) |entries| {
                self.subject(document.file_id, "references.RefIds");
                if (entries.* != .seq) return self.invalid("Invalid managed reference registry.");
                for (entries.seq) |item| {
                    const id = merge_identity.managedId(item) orelse return self.invalid("Invalid managed reference ID.");
                    if ((try ids.getOrPut(self.arena, id)).found_existing) {
                        if (self.diagnostic) |diagnostic| diagnostic.related_id = id;
                        return self.invalid("Duplicate managed reference ID.");
                    }
                }
            }
            var origins: Origins = @splat(null);
            if (self.reference_inputs) |inputs| {
                for (inputs, &origins) |*input, *origin| {
                    if (input.document(merge_identity.documentId(document))) |host| origin.* = host.body;
                }
            }
            try self.requireNodeReferences(document.class_id, document.body, "", if (registry != null) &ids else null, origins);
        }
    }

    const Origins = [2]?*const model.Node;

    // A link can resolve in YAML yet become null on import if the target's
    // class or script changed without changing its file ID.
    fn compatibleLink(self: *const Index, target: *const model.Document, node: *const model.Node, origins: Origins) bool {
        const inputs = self.reference_inputs orelse return true;
        const ours = (inputs[0].targets.get(target.file_id) orelse return true) orelse return false;
        const theirs = (inputs[1].targets.get(target.file_id) orelse return true) orelse return false;
        if (merge_identity.sameTargetType(ours, theirs)) return true;
        for ([_]*const model.Document{ ours, theirs }, origins) |source, origin| {
            if (merge_identity.sameTargetType(source, target) and model.Node.eql(origin orelse continue, node)) return true;
        }
        return false;
    }

    // Unity can reorder components and sparse overrides without changing the
    // binding. Use the planner's keys, keeping every part of a listener together.
    const Binding = struct {
        indices: std.ArrayList(usize) = .empty,
        counts: [2]usize = .{ 0, 0 },

        fn key(arena: std.mem.Allocator, kind: merge_identity.SequenceKind, item: *const model.Node) merge_model.Error![]const u8 {
            var id = merge_identity.sequenceItemId(kind, item) orelse return error.InvalidMerge;
            if (id.property_path) |path| {
                if (fields.Group.override(path)) |group| {
                    if (group == .listener) id.property_path = group.listener;
                }
            }
            return id.key(arena);
        }

        fn matchOrigins(arena: std.mem.Allocator, kind: merge_identity.SequenceKind, items: []const *model.Node, inputs: Origins) merge_model.Error![]Origins {
            var bindings: std.StringHashMapUnmanaged(Binding) = .empty;
            const aligned = try arena.alloc(Origins, items.len);
            @memset(aligned, @splat(null));
            for (items, 0..) |item, i| {
                const entry = try bindings.getOrPut(arena, try key(arena, kind, item));
                if (!entry.found_existing) entry.value_ptr.* = .{};
                try entry.value_ptr.indices.append(arena, i);
            }
            for (inputs, 0..) |input, side| {
                const list = input orelse continue;
                if (list.* != .seq) continue;
                for (list.seq) |source| {
                    const binding = bindings.getPtr(try key(arena, kind, source)) orelse continue;
                    binding.counts[side] += 1;
                    for (binding.indices.items) |i| {
                        if (aligned[i][side] != null or !model.Node.eql(items[i], source)) continue;
                        aligned[i][side] = source;
                        break;
                    }
                }
                // A method override can disappear while the target stays the same.
                var groups = bindings.valueIterator();
                while (groups.next()) |binding| {
                    const indices = binding.indices.items;
                    if (binding.counts[side] == indices.len) {
                        for (indices) |i| {
                            if (aligned[i][side] == null) break;
                        } else continue;
                    }
                    for (indices) |i| aligned[i][side] = null;
                }
            }
            return aligned;
        }
    };

    // The planner binds dictionary values by key. Looking up a link by its
    // output slot would let a different key vouch for a replacement script.
    fn requireDictionaryReferences(
        self: *const Index,
        class_id: u32,
        node: *const model.Node,
        path: []const u8,
        managed: ?*const IdSet,
        origins: Origins,
    ) merge_model.Error!bool {
        const shape = switch (dictionary.detect(null, null, node)) {
            .shape => |shape| shape,
            else => return false,
        };
        const entries = try dictionary.entries(self.arena, node, shape) orelse return error.InvalidMerge;
        var sources: [2][]const dictionary.Entry = @splat(&.{});
        for (origins, &sources) |origin, *source| {
            const input = origin orelse continue;
            if (!dictionary.validResult(input, shape)) continue;
            source.* = try dictionary.entries(self.arena, input, shape) orelse continue;
        }
        for (entries, 0..) |entry, i| {
            var keys: Origins = @splat(null);
            var items: Origins = @splat(null);
            for (sources, &keys, &items) |source, *key, *item| {
                const matching = dictionary.find(source, entry.key) orelse continue;
                key.* = matching.key;
                item.* = matching.item;
            }
            // A pair's item already contains its key. Parallel arrays store it separately.
            if (shape == .parallel) {
                const child = if (self.diagnostic == null) "" else try std.fmt.allocPrint(self.arena, "{s}.m_Keys[{d}]", .{ path, i });
                try self.requireNodeReferences(class_id, entry.key, child, managed, keys);
            }
            const child = if (self.diagnostic == null) "" else try std.fmt.allocPrint(self.arena, "{s}{s}[{d}]", .{ path, if (shape == .parallel) ".m_Values" else "", i });
            try self.requireNodeReferences(class_id, entry.item, child, managed, items);
        }
        return true;
    }

    fn requireNodeReferences(
        self: *const Index,
        class_id: u32,
        node: *const model.Node,
        path: []const u8,
        managed: ?*const IdSet,
        origins: Origins,
    ) merge_model.Error!void {
        switch (node.*) {
            .ref => |reference| {
                if (reference.guid != null or reference.file_id == 0) return;
                const target = self.documents.get(reference.file_id);
                if (target != null and self.compatibleLink(target.?, node, origins)) return;
                if (self.diagnostic) |diagnostic| {
                    diagnostic.property_path = path;
                    diagnostic.related_id = reference.file_id;
                }
                return self.invalid(if (target == null) "Reference target is missing." else "The reference and target type must come from the same input.");
            },
            .map => |entries| {
                // Only singleton rid mappings are links. Unity reserves -2 for
                // null and -1 for unknown; zero is a valid object ID.
                if (managed != null and merge_identity.isManagedLink(node)) {
                    const id = merge_identity.managedId(node) orelse return self.invalid("Invalid managed reference ID.");
                    if (id != -2 and id != -1 and !managed.?.contains(id)) {
                        if (self.diagnostic) |diagnostic| {
                            diagnostic.property_path = path;
                            diagnostic.related_id = id;
                        }
                        return self.invalid("Managed reference target is missing.");
                    }
                }
                // An unchanged target alone cannot justify a different method or argument.
                var parents = origins;
                if (self.reference_inputs != null and fields.isListener(node)) {
                    for (&parents) |*parent| {
                        if (!model.Node.eql(node, parent.* orelse continue)) parent.* = null;
                    }
                }
                const parallel = self.reference_inputs != null and dictionary.hasParallelFields(node) and
                    try self.requireDictionaryReferences(class_id, node, path, managed, parents);
                for (entries) |entry| {
                    if (parallel and (std.mem.eql(u8, entry.key, "m_Keys") or std.mem.eql(u8, entry.key, "m_Values"))) continue;
                    const child = if (self.diagnostic == null and self.reference_inputs == null) "" else try std.fmt.allocPrint(self.arena, "{s}{s}{s}", .{ path, if (path.len == 0) "" else ".", entry.key });
                    try self.requireNodeReferences(class_id, entry.value, child, managed, .{ model.Node.get(parents[0], entry.key), model.Node.get(parents[1], entry.key) });
                }
            },
            .seq => |items| {
                const kind = if (self.reference_inputs != null) merge_identity.sequenceKind(class_id, path) else null;
                if (self.reference_inputs != null and kind == null and
                    try self.requireDictionaryReferences(class_id, node, path, managed, origins)) return;
                const aligned = if (kind) |k| try Binding.matchOrigins(self.arena, k, items, origins) else null;
                for (items, 0..) |item, index| {
                    const child = if (self.diagnostic == null) "" else try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ path, index });
                    var children: Origins = @splat(null);
                    if (aligned) |matches| {
                        children = matches[index];
                    } else {
                        for (origins, &children) |origin, *element| {
                            const source = origin orelse continue;
                            if (source.* == .seq and index < source.seq.len) element.* = source.seq[index];
                        }
                    }
                    try self.requireNodeReferences(class_id, item, child, managed, children);
                }
            },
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

    // A prefab instance owns its root. Stripped transforms are proxies for
    // objects in the source prefab, not independent roots of this file.
    fn rootProperty(document: model.Document) ?[]const u8 {
        if (document.stripped) return null;
        const parent = switch (document.class_id) {
            4, 224 => document.body.get("m_Father"),
            1001 => model.Node.get(document.body.get("m_Modification"), "m_TransformParent"),
            else => return null,
        };
        const reference = model.Node.asRef(parent) orelse return null;
        if (reference.file_id != 0 or reference.guid != null) return null;
        return if (document.class_id == 1001) "m_Modification.m_TransformParent" else "m_Father";
    }

    fn requireSinglePrefabRoot(self: *const Index) merge_model.Error!void {
        var root: ?i64 = null;
        for (self.all_documents) |document| {
            const property = rootProperty(document) orelse continue;
            if (root) |previous| {
                self.subject(document.file_id, property);
                if (self.diagnostic) |diagnostic| diagnostic.related_id = previous;
                return self.invalid("Multiple roots in a prefab.");
            }
            root = document.file_id;
        }
    }

    fn requireSceneRoots(self: *const Index) merge_model.Error!void {
        var roots: ?*const model.Node = null;
        for (self.all_documents) |document| {
            if (document.class_id != 1660057539) continue;
            self.subject(document.file_id, "m_Roots");
            if (roots != null) return self.invalid("Multiple SceneRoots documents.");
            roots = document.body.get("m_Roots") orelse return self.invalid("Missing scene root list.");
        }
        // Older scenes store the order on each transform instead.
        const list = roots orelse return;
        if (list.* != .seq) return self.invalid("Invalid scene root list.");
        var listed: IdSet = .empty;
        for (list.seq) |item| {
            const reference = model.Node.asRef(item) orelse return self.invalid("Invalid scene root reference.");
            const id = reference.file_id;
            if (self.diagnostic) |diagnostic| diagnostic.related_id = id;
            if (reference.guid != null or id == 0) return self.invalid("Invalid scene root reference.");
            const root = self.documents.get(id) orelse return self.invalid("Missing scene root.");
            if (rootProperty(root.*) == null) return self.invalid("Scene root list contains a non-root object.");
            if ((try listed.getOrPut(self.arena, id)).found_existing) return self.invalid("Duplicate scene root.");
        }
        for (self.all_documents) |document| {
            if (rootProperty(document) == null or listed.contains(document.file_id)) continue;
            if (self.diagnostic) |diagnostic| diagnostic.related_id = document.file_id;
            return self.invalid("Scene root is missing from the root list.");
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

pub fn validateParsed(arena: std.mem.Allocator, parsed: @import("source.zig").ParsedFile, path: []const u8) merge_model.Error!void {
    try checkParsed(arena, parsed, path, null);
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

pub fn checkParsed(arena: std.mem.Allocator, parsed: @import("source.zig").ParsedFile, path: []const u8, diagnostic: ?*Diagnostic) merge_model.Error!void {
    return checkResult(arena, parsed, path, diagnostic, null);
}

pub fn checkResult(arena: std.mem.Allocator, parsed: @import("source.zig").ParsedFile, path: []const u8, diagnostic: ?*Diagnostic, reference_inputs: ?[2]merge_identity.Index) merge_model.Error!void {
    if (parsed.diagnostics.len != 0) return error.InvalidMerge;
    var index = try Index.init(arena, parsed.documents);
    index.diagnostic = diagnostic;
    if (reference_inputs) |*inputs| index.reference_inputs = inputs;
    try index.requireUniqueFileIds();
    for (parsed.documents) |doc| {
        const range = Range.forClass(doc.class_id) orelse continue;
        var values: [3]?*const model.Node = @splat(null);
        for (range.keys(), &values) |key, *value| value.* = doc.body.get(key orelse continue);
        if (!range.valid(values)) {
            index.subject(doc.file_id, range.low);
            return index.invalid("Unity would change this range on import.");
        }
    }
    try index.requireComponentOwnership();
    try index.requireBidirectionalHierarchy();
    if (std.ascii.endsWithIgnoreCase(path, ".prefab")) try index.requireSinglePrefabRoot();
    try index.requireSceneRoots();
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

test "managed references cannot outlive a registry entry or the registry itself" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const host = "--- !u!114 &1\nMonoBehaviour:\n  m_Name: Host\n";
    const registry = "  references:\n    version: 2\n    RefIds:\n    - rid: -2\n      type: {class: , ns: , asm: }\n";
    const item = "    - rid: 123\n      type: {class: Item, ns: , asm: Assembly-CSharp}\n      data:\n        value: 1\n";
    const base = host ++ "  first: {rid: 123}\n  second: {rid: -2}\n" ++ registry ++ item;
    const cleared = host ++ "  first: {rid: -2}\n  second: {rid: -2}\n" ++ registry;
    const shared = host ++ "  first: {rid: 123}\n  second: {rid: 123}\n" ++ registry ++ item;
    const extra = host ++ "  alias: {rid: 123}\n  first: {rid: 123}\n  second: {rid: -2}\n" ++ registry ++ item;

    // Unity loads the new alias as null if the other branch deletes the last copy of its data.
    try validate(arena, cleared);
    try validate(arena, shared);
    try testing.expectError(error.InvalidMerge, merge.build(arena, base, cleared, shared));
    try testing.expectError(error.InvalidMerge, merge.build(arena, base, shared, cleared));
    const conflict = try merge.build(arena, base, host, extra);
    try testing.expectEqual(@as(usize, 1), conflict.plan.unresolvedCount());
    const clean = try merge.build(arena, base, base, host);
    try testing.expectEqualStrings(host, try merge.finishForPath(arena, &clean.plan, "Host.asset"));

    const renamed = "--- !u!114 &1\nMonoBehaviour:\n  m_Name: Renamed\n";
    const added = try merge.build(arena, host, renamed, base);
    try testing.expectEqualStrings(renamed ++ "  first: {rid: 123}\n  second: {rid: -2}\n" ++ registry ++ item, try merge.finish(arena, &added.plan));
}

test "managed references resolve within one host, including links in registry data" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const registry = "  references:\n    version: 2\n    RefIds:\n";
    const a = "--- !u!114 &1\nMonoBehaviour:\n  items: [{rid: 0}, {rid: -2}]\n" ++ registry;
    const b = "--- !u!114 &2\nMonoBehaviour:\n  item: {rid: 9}\n" ++ registry;
    const first = "    - rid: 0\n      data:\n        next: {rid: 9}\n";
    const last = "    - rid: 9\n      data:\n        next: {rid: 9}\n";

    // Forward links and cycles are legal. A second host cannot supply a missing target.
    try validate(arena, a ++ first ++ last ++ b ++ last);
    try validate(arena, "--- !u!114 &3\nMonoBehaviour:\n  custom: {rid: 9}\n");
    try testing.expectError(error.InvalidMerge, validate(arena, a ++ first ++ last ++ last));
    const diagnostic = (try diagnose(arena, a ++ first ++ b ++ last, "")).?;
    try testing.expectEqual(@as(?i64, 1), diagnostic.file_id);
    try testing.expectEqual(@as(?i64, 9), diagnostic.related_id);
    try testing.expectEqualStrings("references.RefIds[0].data.next", diagnostic.property_path);
}

test "a scene cannot place a promoted child at both ends of the root list" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const parent = "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 4}\n" ++
        "--- !u!4 &4\nTransform:\n  m_GameObject: {fileID: 1}\n  m_Father: {fileID: 0}\n  m_Children:";
    const child = "--- !u!1 &2\nGameObject:\n  m_Component:\n  - component: {fileID: 5}\n" ++
        "--- !u!224 &5\nRectTransform:\n  m_GameObject: {fileID: 2}\n  m_Children: []\n  m_Father: ";
    const roots = "--- !u!1660057539 &9223372036854775807\nSceneRoots:\n  m_Roots:\n";
    const a = "  - {fileID: 4}\n";
    const b = "  - {fileID: 5}\n";
    const nested = parent ++ "\n" ++ b ++ child ++ "{fileID: 4}\n" ++ roots;
    const promoted = parent ++ " []\n" ++ child ++ "{fileID: 0}\n" ++ roots;
    const base = nested ++ a;
    const first = promoted ++ b ++ a;
    const last = promoted ++ a ++ b;

    // Both branches agree on the parent, but the array insertions disagree on placement.
    try validate(arena, base);
    try validate(arena, first);
    try validate(arena, last);
    try testing.expectError(error.InvalidMerge, merge.build(arena, base, first, last));
    try testing.expectError(error.InvalidMerge, validate(arena, nested ++ a ++ b));
    try testing.expectError(error.InvalidMerge, validate(arena, promoted ++ a));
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

test "merge resolve: a hierarchy cycle can be selected but not finalized" {
    const fixture = merge_test_support.load("reparent-cycle", true);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var built = try merge.build(arena, fixture.base, fixture.ours, fixture.theirs);
    const operation = merge_test_support.findOperationByKind(&built.plan, .reparent).?;
    try merge.resolve(arena, &built.plan, operation.id, .{ .take = .theirs });
    try testing.expectError(error.InvalidMerge, merge.finish(arena, &built.plan));
    try merge.resolve(arena, &built.plan, operation.id, .{ .take = .ours });
    try testing.expectEqualStrings(fixture.ours, try merge.finish(arena, &built.plan));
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
    const proxy = "--- !u!4 &20 stripped\nTransform:\n  m_CorrespondingSourceObject: {fileID: 4100, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n  m_PrefabInstance: {fileID: 8}\n";
    try validateForPath(arena, variant ++ proxy, "Variant.prefab");
    // Unity lists the instance, not a separate root for each proxy.
    const roots = "--- !u!1660057539 &9223372036854775807\nSceneRoots:\n  m_Roots:\n  - {fileID: 4}\n  - {fileID: 8}\n";
    try validateForPath(arena, root ++ variant ++ proxy ++ roots, "Multi.unity");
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

test "camera validation checks Unity's minimum clip distance without rejecting orthographic depth" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!20 &1\nCamera:\n  near clip plane: ";
    // Orthographic cameras can look behind the origin but still require a 0.01 gap.
    try validate(arena, prefix ++ "-10\n  far clip plane: -2\n  orthographic: 1\n");
    try testing.expectError(error.InvalidMerge, validate(arena, prefix ++ "-10\n  far clip plane: 200\n  orthographic: 0\n"));
    try testing.expectError(error.InvalidMerge, validate(arena, prefix ++ "50\n  far clip plane: 50.001\n  orthographic: 1\n"));
    try validate(arena, prefix ++ "50\n  far clip plane: 50.01\n");
}

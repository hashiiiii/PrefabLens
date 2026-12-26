const std = @import("std");
const model = @import("model.zig");
const source = @import("source.zig");

pub const OperationId = u32;
pub const AtomicId = u32;
pub const Error = @import("parser.zig").Error || error{
    MalformedInput,
    UnsupportedStructure,
    InvalidResolution,
    InvalidMerge,
};
pub const Side = enum { base, ours, theirs };
pub const OperationKind = enum {
    document,
    field,
    sequence_membership,
    sequence_content,
    sequence_order,
    component,
    game_object,
    reparent,
    prefab_override,
};

pub const DocumentId = struct { class_id: u32, file_id: i64 };
pub const RefId = struct { file_id: i64, guid: ?[]const u8, type_id: ?i64 };

pub const SemanticId = struct {
    document: DocumentId,
    property_path: []const u8,
    item_ref: ?RefId = null,
    override_kind: ?PrefabOverrideKind = null,
};

pub const PrefabOverrideKind = enum {
    property,
    added_component,
    removed_component,
    added_game_object,
    removed_game_object,
};

pub const SideValue = struct {
    node: ?*const model.Node,
    bytes: []const u8,
    span: ?source.Span,
};

// Review paths are structural references within a collection item. Keeping
// keys and indexes typed prevents consumers from recovering correspondence
// from a rendered path string.
pub const Segment = union(enum) { key: []const u8, index: usize };

pub const ReviewMetadata = struct {
    preview: ?SideValue = null,
    required_paths: []const []const Segment = &.{},
};

pub const Values = struct {
    base: ?SideValue,
    ours: ?SideValue,
    theirs: ?SideValue,

    pub fn get(self: Values, side: Side) ?SideValue {
        return switch (side) {
            .base => self.base,
            .ours => self.ours,
            .theirs => self.theirs,
        };
    }
};

pub const Resolution = union(enum) {
    unresolved,
    take: Side,
    remove,
    custom: []const u8,
};

pub const CollectionRef = struct { binding: usize, conflict: usize };

pub const Operation = struct {
    // Bindings read this operation resolution on each composition, including abort.
    collection: ?CollectionRef = null,
    id: OperationId,
    atomic_id: AtomicId,
    kind: OperationKind,
    identity: SemanticId,
    hierarchy_path: []const u8,
    property_path: []const u8,
    item_id: ?[]const u8 = null,
    item_path: ?[]const u8 = null,
    values: Values,
    resolution: Resolution,
    dependencies: []const AtomicId = &.{},
    review: ?ReviewMetadata = null,

    pub fn isRotation(self: Operation) bool {
        const id = self.identity;
        if (self.kind == .field) return isTransformRotation(id.document, id.property_path);
        if (self.kind != .prefab_override or id.override_kind != .property) return false;
        const path = id.property_path;
        const name = if (std.mem.indexOfScalar(u8, path, '.')) |end| path[0..end] else path;
        return isRotationName(name);
    }
};

pub fn isTransformRotation(doc: DocumentId, path: []const u8) bool {
    return (doc.class_id == 4 or doc.class_id == 224) and isRotationName(path);
}

fn isRotationName(path: []const u8) bool {
    return std.mem.eql(u8, path, "m_LocalRotation") or std.mem.eql(u8, path, "m_LocalEulerAnglesHint");
}

pub const AtomicOperation = struct {
    id: AtomicId,
    kind: OperationKind,
    operation_ids: []const OperationId,
    dependencies: []const AtomicId = &.{},
};

pub const MergePlan = struct {
    base: source.ParsedFile,
    ours: source.ParsedFile,
    theirs: source.ParsedFile,
    operations: []Operation,
    atomic_operations: []AtomicOperation,
    collections: []const @import("merge_binding.zig").Binding = &.{},
    review: bool = false,

    pub fn file(self: MergePlan, side: Side) source.ParsedFile {
        return switch (side) {
            .base => self.base,
            .ours => self.ours,
            .theirs => self.theirs,
        };
    }

    pub fn unresolvedCount(self: MergePlan) usize {
        var count: usize = 0;
        for (self.atomic_operations) |atomic| {
            for (atomic.operation_ids) |id| {
                const operation = operationByIdConst(&self, id) orelse unreachable;
                if (operation.resolution == .unresolved) {
                    count += 1;
                    break;
                }
            }
        }
        return count;
    }
};

pub fn operationById(plan: *MergePlan, id: OperationId) ?*Operation {
    for (plan.operations) |*operation| {
        if (operation.id == id) return operation;
    }
    return null;
}

pub fn operationByIdConst(plan: *const MergePlan, id: OperationId) ?*const Operation {
    for (plan.operations) |*operation| {
        if (operation.id == id) return operation;
    }
    return null;
}

pub fn atomicById(plan: *MergePlan, id: AtomicId) ?*AtomicOperation {
    for (plan.atomic_operations) |*operation| {
        if (operation.id == id) return operation;
    }
    return null;
}

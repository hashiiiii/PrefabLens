const std = @import("std");
const merge_identity = @import("merge_identity.zig");
const merge_model = @import("merge_model.zig");
const model = @import("model.zig");
const parser = @import("parser.zig");
const source = @import("source.zig");
const merge_yaml = @import("merge_yaml.zig");
const merge_validate = @import("merge_validate.zig");

const testing = std.testing;

const ItemEdit = struct { root: *const model.Node, path: []const u8, expected: ?*const model.Node };
const Field = struct {
    document: merge_model.DocumentId,
    path: []const u8,
    expected: ?*const model.Node = null,
    item_edits: []const ItemEdit = &.{},
};

pub const Patch = struct {
    span: source.Span,
    replacement: []const u8,
    atomic_id: merge_model.AtomicId,
    order: usize = 0,
    change: union(enum) {
        none,
        insert_field: Field,
        replace_field: Field,
        remove_field: Field,
        insert_document,
        replace_document,
        remove_document: i64,
        header: *const model.Document,
    } = .none,
    line_ending: ?[]const u8 = null,
};

pub const ResolutionValue = union(enum) {
    yaml_empty,
    scalar: []const u8,
    object_reference: model.Ref,
};

pub fn applyPatches(
    arena: std.mem.Allocator,
    original: []const u8,
    input: []const Patch,
) merge_model.Error![]const u8 {
    const patches = try arena.dupe(Patch, input);
    std.mem.sort(Patch, patches, {}, struct {
        fn lessThan(_: void, a: Patch, b: Patch) bool {
            if (a.span.start != b.span.start) return a.span.start < b.span.start;
            if (a.span.end != b.span.end) return a.span.end < b.span.end;
            if (a.span.start == a.span.end) {
                // Close the current mapping before starting another document. Field byte
                // offsets and document indices are only comparable within their own group.
                if ((a.change == .insert_document) != (b.change == .insert_document)) return a.change != .insert_document;
                if (a.order != b.order) return a.order < b.order;
            }
            if (a.atomic_id != b.atomic_id) return a.atomic_id < b.atomic_id;
            return a.order < b.order;
        }
    }.lessThan);
    var cursor: usize = 0;
    var output = try std.ArrayList(u8).initCapacity(arena, original.len);
    for (patches) |patch| {
        if (patch.span.start > patch.span.end or
            patch.span.start < cursor or
            patch.span.end > original.len) return error.InvalidMerge;
        try output.appendSlice(arena, original[cursor..patch.span.start]);
        // Several entries can share an offset. Only the emitted prefix tells us
        // whether the preceding entry (possibly another patch) ended its line.
        if (patch.line_ending) |ending| {
            if (output.items.len != 0 and output.items[output.items.len - 1] != '\n' and
                !std.mem.eql(u8, output.items, source.bom)) try output.appendSlice(arena, ending);
        }
        try output.appendSlice(arena, patch.replacement);
        cursor = patch.span.end;
        if (cursor < original.len and patch.replacement.len != 0 and !std.mem.endsWith(u8, patch.replacement, "\n")) {
            if (patch.line_ending) |ending| {
                try output.appendSlice(arena, ending);
            } else if (cursor > patch.span.start and original[cursor - 1] == '\n') {
                // Replacing the last line of one input can consume a separator
                // that still protects a sibling or another document in Ours.
                try output.appendSlice(arena, trailingLineEnding(patch.span.bytes(original)).?);
            }
        }
    }
    try output.appendSlice(arena, original[cursor..]);
    if (std.mem.eql(u8, output.items, source.bom)) return "";
    return output.toOwnedSlice(arena);
}

pub fn applyResolved(
    arena: std.mem.Allocator,
    plan: *const merge_model.MergePlan,
    require_all: bool,
) merge_model.Error![]const u8 {
    const patches = try resolvedPatches(arena, plan, require_all);
    return applyPatches(arena, plan.ours.bytes, patches);
}

// A preview may have pending choices. The result for a destination path may not.
pub fn applyValidated(arena: std.mem.Allocator, plan: *const merge_model.MergePlan, path: ?[]const u8, diagnostic: ?*merge_validate.Diagnostic) merge_model.Error![]const u8 {
    const patches = try resolvedPatches(arena, plan, path != null);
    const output = try applyPatches(arena, plan.ours.bytes, patches);
    const parsed = try parser.parseSpanned(arena, output);
    // The preview can still show the base document until the user chooses
    // a replacement. Only a complete result has a final target type.
    const inputs = if (plan.reference_inputs != null and path == null and plan.unresolvedCount() != 0) null else plan.reference_inputs;
    try merge_validate.checkResult(arena, parsed, path orelse "", diagnostic, inputs);
    if (diagnostic) |d| d.* = .{ .message = "The output does not match the selected changes." };
    try Projection.verify(arena, plan.ours, patches, parsed);
    return output;
}

// The YAML parser and Unity validation cannot tell whether valid data went
// missing. Compare the complete result with Ours plus the selected edits,
// independently of byte offsets, indentation, and mapping order.
const Projection = struct {
    const Fields = std.StringHashMapUnmanaged(*const model.Node);
    documents: std.AutoHashMapUnmanaged(i64, model.Document) = .empty,
    changed: std.AutoHashMapUnmanaged(*const model.Node, Fields) = .empty,

    fn edit(self: *Projection, arena: std.mem.Allocator, root: *const model.Node, path: []const u8, value: ?*const model.Node) merge_model.Error!void {
        const parent = try fieldParent(root, path);
        if (parent.* != .map) return error.InvalidMerge;
        const fields = try self.changed.getOrPut(arena, parent);
        if (!fields.found_existing) {
            fields.value_ptr.* = .empty;
            for (parent.map) |entry| try fields.value_ptr.put(arena, entry.key, entry.value);
        }
        const name = fieldName(path);
        if (value) |expected| {
            try fields.value_ptr.put(arena, name, expected);
        } else if (!fields.value_ptr.remove(name)) return error.InvalidMerge;
    }

    fn matches(self: *const Projection, expected: *const model.Node, actual: *const model.Node) bool {
        if (std.meta.activeTag(expected.*) != std.meta.activeTag(actual.*)) return false;
        switch (expected.*) {
            .scalar, .ref => return model.Node.eql(expected, actual),
            .seq => |items| {
                if (items.len != actual.seq.len) return false;
                for (items, actual.seq) |item, other| if (!self.matches(item, other)) return false;
            },
            .map => |entries| {
                if (self.changed.get(expected)) |fields| {
                    if (fields.count() != actual.map.len) return false;
                    for (actual.map) |entry| if (!self.matches(fields.get(entry.key) orelse return false, entry.value)) return false;
                } else {
                    if (entries.len != actual.map.len) return false;
                    for (entries, actual.map) |entry, other| {
                        const value = if (std.mem.eql(u8, entry.key, other.key)) other.value else actual.get(entry.key) orelse return false;
                        if (!self.matches(entry.value, value)) return false;
                    }
                }
            },
        }
        return true;
    }

    fn verify(arena: std.mem.Allocator, original: source.ParsedFile, patches: []const Patch, parsed: source.ParsedFile) merge_model.Error!void {
        var result: Projection = .{};
        for (original.documents) |doc| try result.documents.put(arena, doc.file_id, doc);
        for (patches) |patch| switch (patch.change) {
            .none => {},
            .remove_document => |id| if (!result.documents.remove(id)) return error.InvalidMerge,
            .insert_document, .replace_document => {
                // A single insertion can carry both a GameObject and its Transform.
                const selected = try parser.parseSpanned(arena, patch.replacement);
                if (selected.diagnostics.len != 0 or selected.documents.len == 0) return error.InvalidMerge;
                for (selected.documents) |doc| {
                    const slot = try result.documents.getOrPut(arena, doc.file_id);
                    if (slot.found_existing != (patch.change == .replace_document)) return error.InvalidMerge;
                    slot.value_ptr.* = doc;
                }
            },
            .header => |header| {
                const doc = result.documents.getPtr(header.file_id) orelse return error.InvalidMerge;
                doc.stripped = header.stripped;
            },
            .insert_field, .replace_field, .remove_field => |field| {
                const doc = result.documents.get(field.document.file_id) orelse return error.InvalidMerge;
                if (doc.class_id != field.document.class_id or (field.expected == null) != (patch.change == .remove_field)) return error.InvalidMerge;
                try result.edit(arena, doc.body, field.path, field.expected);
                for (field.item_edits) |item| try result.edit(arena, item.root, item.path, item.expected);
            },
        };
        if (result.documents.count() != parsed.documents.len) return error.InvalidMerge;
        for (parsed.documents) |doc| {
            const expected = result.documents.get(doc.file_id) orelse return error.InvalidMerge;
            if (doc.class_id != expected.class_id or doc.stripped != expected.stripped or
                !std.mem.eql(u8, doc.type_name, expected.type_name) or !result.matches(expected.body, doc.body)) return error.InvalidMerge;
        }
    }
};

fn resolvedPatches(
    arena: std.mem.Allocator,
    plan: *const merge_model.MergePlan,
    require_all: bool,
) merge_model.Error![]const Patch {
    var patches: std.ArrayList(Patch) = .empty;
    var dependency_path: std.ArrayList(merge_model.AtomicId) = .empty;
    for (plan.atomic_operations) |atomic| {
        dependency_path.clearRetainingCapacity();
        if (!try atomicIsReady(arena, plan, atomic, &dependency_path)) {
            if (require_all) return error.InvalidResolution;
            if (atomic.kind == .document or atomic.kind == .component or atomic.kind == .game_object) {
                for (atomic.operation_ids) |operation_id| {
                    const stored = merge_model.operationByIdConst(plan, operation_id) orelse return error.InvalidMerge;
                    var operation = stored.*;
                    operation.resolution = if (operation.values.base == null) .remove else .{ .take = .base };
                    try appendPatch(arena, &patches, plan, &operation);
                }
            }
            continue;
        }
        for (atomic.operation_ids) |operation_id| {
            const operation = merge_model.operationByIdConst(plan, operation_id) orelse return error.InvalidMerge;
            try appendPatch(arena, &patches, plan, operation);
        }
    }
    for (plan.operations) |*operation| {
        if (isComponentSequenceOrder(plan, operation)) {
            try appendComposedComponentSequencePatch(arena, &patches, plan, operation);
        } else if (isHierarchySequenceOrder(plan, operation)) {
            try appendComposedHierarchySequencePatch(arena, &patches, plan, operation);
        } else if (isPrefabSequenceOrder(operation)) {
            try appendComposedPrefabSequencePatch(arena, &patches, plan, operation);
        }
    }
    collection_loop: for (plan.collections) |collection| {
        const review_preview = plan.review and reviewCollectionPreview(plan, collection);
        for (collection.operation_ids) |id| {
            const operation = merge_model.operationByIdConst(plan, id) orelse return error.InvalidMerge;
            const atomic = atomicByIdConst(plan, operation.atomic_id) orelse return error.InvalidMerge;
            dependency_path.clearRetainingCapacity();
            if (!try atomicIsReady(arena, plan, atomic.*, &dependency_path)) {
                if (review_preview and operation.review != null and
                    operation.dependencies.len == 0 and atomic.dependencies.len == 0) continue;
                if (require_all) return error.InvalidResolution;
                continue :collection_loop;
            }
        }
        if (try @import("merge_binding.zig").replacement(arena, plan, collection, require_all)) |replacement| {
            const field = Field{ .document = collection.identity.document, .path = collection.identity.property_path, .expected = replacement.expected };
            try patches.append(arena, .{
                .span = replacement.span,
                .replacement = replacement.bytes,
                .atomic_id = 0,
                .order = @import("merge_binding.zig").patchOrder(plan, collection),
                .change = if (collection.original == null)
                    .{ .insert_field = field }
                else if (replacement.expected == null)
                    .{ .remove_field = field }
                else
                    .{ .replace_field = field },
                .line_ending = if (collection.original == null) plan.ours.lineEndingAt(replacement.span.start) else null,
            });
        }
    }
    try preserveEmptyMappings(arena, plan.ours, &patches);
    return patches.items;
}

// Count only applied changes, including collection bindings. A bare parent key
// means YAML null, but writing {} too early would hide a concurrent insertion.
fn preserveEmptyMappings(arena: std.mem.Allocator, file: source.ParsedFile, patches: *std.ArrayList(Patch)) merge_model.Error!void {
    var sizes: std.AutoHashMapUnmanaged(*const model.Node, usize) = .empty;
    for (patches.items) |patch| {
        const field = switch (patch.change) {
            .insert_field, .remove_field => |field| field,
            else => continue,
        };
        if (std.mem.indexOfScalar(u8, field.path, '.') == null) continue;
        const doc = findDocument(file, field.document) orelse return error.InvalidMerge;
        const parent = try fieldParent(doc.body, field.path);
        if (parent.* != .map) return error.InvalidMerge;
        const size = try sizes.getOrPut(arena, parent);
        if (!size.found_existing) size.value_ptr.* = parent.map.len;
        if (patch.change == .insert_field) {
            size.value_ptr.* += 1;
        } else {
            if (size.value_ptr.* == 0) return error.InvalidMerge;
            size.value_ptr.* -= 1;
        }
    }
    var it = sizes.iterator();
    while (it.next()) |size| {
        if (size.value_ptr.* != 0) continue;
        const entry = file.entry_spans.get(size.key_ptr.*) orelse return error.UnsupportedStructure;
        const colon = std.mem.indexOfScalarPos(u8, file.bytes[0..entry.whole.end], entry.key.end, ':') orelse return error.InvalidMerge;
        try patches.append(arena, .{
            .span = .{ .start = colon + 1, .end = colon + 1 },
            .replacement = " {}",
            .atomic_id = 0,
        });
    }
}

fn reviewCollectionPreview(
    plan: *const merge_model.MergePlan,
    collection: @import("merge_binding.zig").Binding,
) bool {
    var saw_review_group = false;
    for (collection.operation_ids) |operation_id| {
        const operation = merge_model.operationByIdConst(plan, operation_id) orelse return false;
        if (operation.review != null) {
            saw_review_group = true;
        } else if (operation.resolution == .unresolved) {
            return false;
        }
    }
    return saw_review_group;
}

fn atomicIsReady(
    arena: std.mem.Allocator,
    plan: *const merge_model.MergePlan,
    atomic: merge_model.AtomicOperation,
    path: *std.ArrayList(merge_model.AtomicId),
) merge_model.Error!bool {
    for (path.items) |ancestor_id| {
        if (ancestor_id == atomic.id) return error.InvalidMerge;
    }
    try path.append(arena, atomic.id);
    defer _ = path.pop();

    if (atomic.operation_ids.len == 0) return error.InvalidMerge;
    var ready = true;
    for (atomic.dependencies) |dependency_id| {
        const dependency = atomicByIdConst(plan, dependency_id) orelse return error.InvalidMerge;
        if (!try atomicIsReady(arena, plan, dependency.*, path)) ready = false;
    }
    for (atomic.operation_ids) |operation_id| {
        const operation = merge_model.operationByIdConst(plan, operation_id) orelse return error.InvalidMerge;
        if (operation.atomic_id != atomic.id) return error.InvalidMerge;
        if (operation.resolution == .unresolved) ready = false;
        for (operation.dependencies) |dependency_id| {
            const dependency = atomicByIdConst(plan, dependency_id) orelse return error.InvalidMerge;
            if (!try atomicIsReady(arena, plan, dependency.*, path)) ready = false;
        }
    }
    return ready;
}

fn useSourceEntry(plan: *const merge_model.MergePlan, operation: *const merge_model.Operation, ours: *const model.Node) bool {
    const selected = selectedValue(operation) orelse return false;
    // A computed order belongs to no source entry, even when its bytes happen
    // to match one of the original sequences.
    if (selected.value.span == null) return false;
    if (ours.* == .map or ours.* == .seq) return true;
    if (!std.mem.eql(u8, plan.ours.entryComment(ours), plan.file(selected.side).entryComment(selected.value.node))) return true;
    // An unchanged line can be taken verbatim, including its EOF and comments.
    // If Ours edited the surrounding text, replace only the value token.
    const base = operation.values.base orelse return false;
    const original = plan.base.completeEntrySpan(base.node orelse return false) orelse return false;
    const current = plan.ours.completeEntrySpan(ours) orelse return false;
    return std.mem.eql(u8, original.bytes(plan.base.bytes), current.bytes(plan.ours.bytes));
}

fn appendPatch(
    arena: std.mem.Allocator,
    patches: *std.ArrayList(Patch),
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
) merge_model.Error!void {
    if (operation.collection != null) return;
    if (operation.kind == .sequence_membership) return;
    if (operation.kind == .sequence_content) return;
    if (operation.kind == .prefab_override) return;
    if (isComponentSequenceOrder(plan, operation) or
        isHierarchySequenceOrder(plan, operation) or
        isPrefabSequenceOrder(operation)) return;
    if (operation.kind == .document or operation.kind == .component or operation.kind == .game_object) {
        return appendDocumentPatch(arena, patches, plan, operation);
    }
    if (operation.resolution == .remove) {
        const ours = operation.values.ours orelse return;
        const node = ours.node orelse return error.InvalidMerge;
        return patches.append(arena, .{
            .span = plan.ours.completeEntrySpan(node) orelse return error.UnsupportedStructure,
            .change = .{ .remove_field = .{ .document = operation.identity.document, .path = operation.property_path } },
            .replacement = "",
            .atomic_id = operation.atomic_id,
            .order = operation.id,
        });
    }

    const replacement = switch (operation.resolution) {
        .unresolved, .remove => return error.InvalidResolution,
        .take => |side| (operation.values.get(side) orelse return error.InvalidResolution).bytes,
        .custom => |input| input,
    };
    const field = Field{
        .document = operation.identity.document,
        .path = operation.property_path,
        .expected = if (operation.resolution == .take) operation.values.get(operation.resolution.take).?.node else try customNode(arena, replacement),
    };
    if (operation.values.ours) |ours| {
        if (ours.node) |ours_node| {
            if (useSourceEntry(plan, operation, ours_node)) {
                const selected = selectedValue(operation) orelse return error.InvalidResolution;
                const selected_node = selected.value.node orelse return error.InvalidMerge;
                const selected_file = plan.file(selected.side);
                const ours_span = plan.ours.completeEntrySpan(ours_node) orelse
                    return error.UnsupportedStructure;
                const selected_span = selected_file.completeEntrySpan(selected_node) orelse
                    return error.UnsupportedStructure;
                const selected_bytes = selected_span.bytes(selected_file.bytes);
                if (std.mem.eql(u8, ours_span.bytes(plan.ours.bytes), selected_bytes)) return;
                return patches.append(arena, .{
                    .span = ours_span,
                    .replacement = selected_bytes,
                    .change = .{ .replace_field = field },
                    .atomic_id = operation.atomic_id,
                    .order = operation.id,
                });
            }
        }
        const span = ours.span orelse return error.UnsupportedStructure;
        if (std.mem.eql(u8, span.bytes(plan.ours.bytes), replacement)) return;
        return patches.append(arena, .{
            .span = span,
            .replacement = try plan.ours.tokenReplacement(arena, span, replacement),
            .change = if (field.expected != null) .{ .replace_field = field } else .{
                .header = findDocument(plan.file(operation.resolution.take), field.document) orelse return error.InvalidMerge,
            },
            .atomic_id = operation.atomic_id,
            .order = operation.id,
        });
    }

    const template = insertionTemplate(operation) orelse return error.InvalidResolution;
    const node = template.value.node orelse return error.InvalidMerge;
    const template_file = plan.file(template.side);
    const entry = template_file.entry_spans.get(node) orelse return error.UnsupportedStructure;
    const inserted = switch (operation.resolution) {
        .take => if (node.* == .map or node.* == .seq)
            (template_file.completeEntrySpan(node) orelse return error.UnsupportedStructure).bytes(template_file.bytes)
        else
            entry.whole.bytes(template_file.bytes),
        .custom => try entryWithValue(arena, template_file, entry, template.value, replacement),
        .unresolved, .remove => return error.InvalidResolution,
    };
    const insert_at = try insertionOffset(plan, operation);
    try patches.append(arena, .{
        .span = .{ .start = insert_at, .end = insert_at },
        .line_ending = plan.ours.lineEndingAt(insert_at),
        .replacement = inserted,
        .atomic_id = operation.atomic_id,
        .order = entry.whole.start,
        .change = .{ .insert_field = field },
    });
}

fn isComponentSequenceOrder(
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
) bool {
    if (operation.kind != .sequence_order or
        !std.mem.eql(u8, operation.property_path, "m_Component")) return false;
    const atomic = atomicByIdConst(plan, operation.atomic_id) orelse return false;
    for (atomic.dependencies) |dependency_id| {
        const dependency = atomicByIdConst(plan, dependency_id) orelse return false;
        if (dependency.kind == .component) return true;
    }
    return false;
}

fn isHierarchySequenceOrder(
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
) bool {
    if (operation.kind != .sequence_order or
        !std.mem.eql(u8, operation.property_path, "m_Children")) return false;
    const atomic = atomicByIdConst(plan, operation.atomic_id) orelse return false;
    for (atomic.dependencies) |dependency_id| {
        const dependency = atomicByIdConst(plan, dependency_id) orelse return false;
        if (dependency.kind == .game_object or dependency.kind == .reparent) return true;
    }
    return false;
}

fn isPrefabSequenceOrder(operation: *const merge_model.Operation) bool {
    if (operation.kind != .sequence_order or operation.identity.document.class_id != 1001) return false;
    const kind = merge_identity.sequenceKind(
        operation.identity.document.class_id,
        operation.property_path,
    ) orelse return false;
    return switch (kind) {
        .prefab_properties,
        .prefab_added_components,
        .prefab_removed_components,
        .prefab_added_game_objects,
        .prefab_removed_game_objects,
        => true,
        .components, .children => false,
    };
}

fn appendComposedHierarchySequencePatch(
    arena: std.mem.Allocator,
    patches: *std.ArrayList(Patch),
    plan: *const merge_model.MergePlan,
    order_operation: *const merge_model.Operation,
) merge_model.Error!void {
    const ours_sequence = findSequence(plan.ours, order_operation) orelse return error.UnsupportedStructure;
    if (ours_sequence.* != .seq) return error.UnsupportedStructure;
    const selected_order = switch (order_operation.resolution) {
        .unresolved => if (order_operation.values.ours) |value|
            SelectedValue{ .side = .ours, .value = value }
        else
            return error.InvalidResolution,
        .take => |side| SelectedValue{
            .side = side,
            .value = order_operation.values.get(side) orelse return error.InvalidResolution,
        },
        .remove, .custom => return error.InvalidResolution,
    };
    var order: std.ArrayList(i64) = .empty;
    try order.appendSlice(arena, try hierarchyOrder(arena, selected_order.value));
    var choices: std.ArrayList(SequenceChoice) = .empty;
    for (plan.operations) |*operation| {
        if (operation.kind != .sequence_membership or
            operation.identity.document.class_id != order_operation.identity.document.class_id or
            operation.identity.document.file_id != order_operation.identity.document.file_id or
            !std.mem.eql(u8, operation.property_path, order_operation.property_path)) continue;
        const atomic = atomicByIdConst(plan, operation.atomic_id) orelse return error.InvalidMerge;
        if (atomic.kind != .game_object and atomic.kind != .reparent) continue;
        const file_id = (operation.identity.item_ref orelse return error.InvalidMerge).file_id;
        const selected = try effectiveHierarchyChoice(operation, atomic.kind);
        try choices.append(arena, .{ .file_id = file_id, .selected = selected });
        if (selected == null) {
            removeComponentId(&order, file_id);
        } else if (!containsComponentId(order.items, file_id)) {
            try insertHierarchyId(arena, &order, plan, order_operation, selected.?.side, file_id);
        }
    }

    const destination_indent = merge_yaml.sequenceIndent(plan.ours, ours_sequence) orelse
        (merge_yaml.sequenceFieldIndent(plan.ours, ours_sequence) orelse return error.UnsupportedStructure);
    const merged = try renderHierarchySequence(
        arena,
        plan,
        order_operation,
        ours_sequence,
        order.items,
        choices.items,
        destination_indent,
    );
    try merged.appendPatch(arena, patches, plan.ours, ours_sequence, order_operation);
}

fn effectiveHierarchyChoice(
    operation: *const merge_model.Operation,
    atomic_kind: merge_model.OperationKind,
) merge_model.Error!?SelectedValue {
    return switch (operation.resolution) {
        .unresolved => switch (atomic_kind) {
            .game_object => if (operation.values.base) |value| .{ .side = .base, .value = value } else null,
            .reparent => if (operation.values.ours) |value| .{ .side = .ours, .value = value } else null,
            else => return error.InvalidMerge,
        },
        .remove => null,
        .take => |side| if (operation.values.get(side)) |value|
            .{ .side = side, .value = value }
        else
            null,
        .custom => error.InvalidResolution,
    };
}

fn hierarchyOrder(arena: std.mem.Allocator, value: merge_model.SideValue) merge_model.Error![]const i64 {
    const sequence = value.node orelse return error.InvalidMerge;
    if (sequence.* != .seq) return error.UnsupportedStructure;
    var result: std.ArrayList(i64) = .empty;
    for (sequence.seq) |item| {
        const file_id = hierarchyFileId(item) orelse return error.UnsupportedStructure;
        if (containsComponentId(result.items, file_id)) return error.InvalidMerge;
        try result.append(arena, file_id);
    }
    return result.toOwnedSlice(arena);
}

fn insertHierarchyId(
    arena: std.mem.Allocator,
    order: *std.ArrayList(i64),
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
    selected_side: merge_model.Side,
    file_id: i64,
) merge_model.Error!void {
    const selected_file = plan.file(selected_side);
    const selected_sequence = findSequence(selected_file, operation) orelse return error.UnsupportedStructure;
    if (selected_sequence.* != .seq) return error.UnsupportedStructure;
    const selected_index = for (selected_sequence.seq, 0..) |item, index| {
        if (hierarchyFileId(item) == file_id) break index;
    } else return error.UnsupportedStructure;
    for (selected_sequence.seq[selected_index + 1 ..]) |next| {
        const next_id = hierarchyFileId(next) orelse return error.UnsupportedStructure;
        if (componentIndex(order.items, next_id)) |index| {
            try order.insert(arena, index, file_id);
            return;
        }
    }
    try order.append(arena, file_id);
}

fn renderHierarchySequence(
    arena: std.mem.Allocator,
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
    ours_sequence: *const model.Node,
    order: []const i64,
    choices: []const SequenceChoice,
    destination_indent: usize,
) merge_model.Error!Sequence {
    var result: Sequence = .{};
    const output = &result.bytes;
    for (order) |file_id| {
        const selected = hierarchyItem(plan, operation, choices, file_id) orelse
            return error.UnsupportedStructure;
        try result.add(arena, selected, plan.ours);
        if (selected.side == .ours) {
            try output.appendSlice(arena, selected.value.bytes);
            try appendOursHierarchyGap(arena, output, plan.ours, ours_sequence, file_id);
        } else {
            try output.appendSlice(arena, try merge_yaml.reindentSequenceItem(
                arena,
                selected.value.bytes,
                destination_indent,
                plan.ours.lineEndingAt((operation.values.ours orelse return error.UnsupportedStructure).span.?.start),
            ));
        }
    }
    return result;
}

fn hierarchyItem(
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
    choices: []const SequenceChoice,
    file_id: i64,
) ?SelectedValue {
    for (choices) |choice| if (choice.file_id == file_id) return choice.selected;
    for ([_]merge_model.Side{ .ours, .base, .theirs }) |side| {
        const file = plan.file(side);
        const sequence = findSequence(file, operation) orelse continue;
        if (sequence.* != .seq) continue;
        const item = findHierarchyItem(sequence.seq, file_id) orelse continue;
        const span = file.sequence_item_spans.get(item) orelse continue;
        return .{
            .side = side,
            .value = .{ .node = item, .bytes = span.bytes(file.bytes), .span = span },
        };
    }
    return null;
}

fn hierarchyFileId(item: *const model.Node) ?i64 {
    if (item.* != .ref or item.ref.guid != null) return null;
    return item.ref.file_id;
}

fn findHierarchyItem(items: []const *model.Node, file_id: i64) ?*const model.Node {
    for (items) |item| if (hierarchyFileId(item) == file_id) return item;
    return null;
}

fn appendOursHierarchyGap(
    arena: std.mem.Allocator,
    output: *std.ArrayList(u8),
    file: source.ParsedFile,
    sequence: *const model.Node,
    file_id: i64,
) merge_model.Error!void {
    const ours_index = for (sequence.seq, 0..) |item, index| {
        if (hierarchyFileId(item) == file_id) break index;
    } else return;
    if (ours_index + 1 == sequence.seq.len) return;
    const current_span = file.sequence_item_spans.get(sequence.seq[ours_index]) orelse
        return error.UnsupportedStructure;
    const next_item = sequence.seq[ours_index + 1];
    const next_span = file.sequence_item_spans.get(next_item) orelse return error.UnsupportedStructure;
    if (next_span.start < current_span.end) return error.UnsupportedStructure;
    try output.appendSlice(arena, file.bytes[current_span.end..next_span.start]);
}

const Sequence = struct {
    bytes: std.ArrayList(u8) = .empty,
    items: std.ArrayList(*model.Node) = .empty,
    edits: std.ArrayList(ItemEdit) = .empty,

    fn add(self: *Sequence, arena: std.mem.Allocator, selected: SelectedValue, file: source.ParsedFile) merge_model.Error!void {
        if (self.bytes.items.len != 0 and self.bytes.items[self.bytes.items.len - 1] != '\n') {
            try self.bytes.appendSlice(arena, file.lineEndingAt(file.bytes.len));
        }
        try self.items.append(arena, @constCast(selected.value.node orelse return error.InvalidMerge));
    }

    fn appendPatch(self: Sequence, arena: std.mem.Allocator, patches: *std.ArrayList(Patch), file: source.ParsedFile, original: *const model.Node, operation: *const merge_model.Operation) merge_model.Error!void {
        const replacement = try merge_yaml.sequenceReplacement(arena, file, original, self.bytes.items);
        const ours = operation.values.ours orelse return error.UnsupportedStructure;
        var span = ours.span orelse return error.UnsupportedStructure;
        if (self.items.items.len == 0 and original.seq.len != 0) {
            const entry = file.entry_spans.get(original) orelse return error.UnsupportedStructure;
            span.start = entry.value.start;
        }
        const expected = try arena.create(model.Node);
        expected.* = .{ .seq = self.items.items };
        if (std.mem.eql(u8, span.bytes(file.bytes), replacement) and self.edits.items.len == 0 and model.Node.eql(expected, original)) return;
        try patches.append(arena, .{
            .span = span,
            .replacement = replacement,
            .atomic_id = operation.atomic_id,
            .order = operation.id,
            .change = .{ .replace_field = .{ .document = operation.identity.document, .path = operation.property_path, .expected = expected, .item_edits = self.edits.items } },
        });
    }
};

const SequenceChoice = struct {
    file_id: i64,
    selected: ?SelectedValue,
};

const PrefabChoice = struct {
    id: []const u8,
    selected: ?SelectedValue,
};

fn appendComposedPrefabSequencePatch(
    arena: std.mem.Allocator,
    patches: *std.ArrayList(Patch),
    plan: *const merge_model.MergePlan,
    order_operation: *const merge_model.Operation,
) merge_model.Error!void {
    const kind = merge_identity.sequenceKind(
        order_operation.identity.document.class_id,
        order_operation.property_path,
    ) orelse return error.UnsupportedStructure;
    const ours_sequence = findSequence(plan.ours, order_operation) orelse
        return error.UnsupportedStructure;
    if (ours_sequence.* != .seq) return error.UnsupportedStructure;
    const selected_order = switch (order_operation.resolution) {
        .unresolved => if (order_operation.values.ours) |value|
            SelectedValue{ .side = .ours, .value = value }
        else
            return error.InvalidResolution,
        .take => |side| SelectedValue{
            .side = side,
            .value = order_operation.values.get(side) orelse return error.InvalidResolution,
        },
        .remove, .custom => return error.InvalidResolution,
    };
    var order: std.ArrayList([]const u8) = .empty;
    try order.appendSlice(arena, try prefabOrder(arena, selected_order.value, kind));
    var choices: std.ArrayList(PrefabChoice) = .empty;
    for (plan.operations) |*operation| {
        if (operation.kind != .prefab_override or
            operation.item_path != null or
            operation.identity.document.class_id != order_operation.identity.document.class_id or
            operation.identity.document.file_id != order_operation.identity.document.file_id or
            !std.mem.eql(u8, operation.property_path, order_operation.property_path)) continue;
        const id = try prefabOperationId(arena, operation, kind);
        const selected = try effectivePrefabChoice(operation);
        try choices.append(arena, .{ .id = id, .selected = selected });
        if (selected == null) {
            removePrefabId(&order, id);
        } else if (!containsPrefabId(order.items, id)) {
            try insertPrefabId(
                arena,
                &order,
                plan,
                order_operation,
                selected.?.side,
                id,
                kind,
            );
        }
    }

    const destination_indent = merge_yaml.sequenceIndent(plan.ours, ours_sequence) orelse
        (merge_yaml.sequenceFieldIndent(plan.ours, ours_sequence) orelse return error.UnsupportedStructure);
    const merged = try renderPrefabSequence(
        arena,
        plan,
        order_operation,
        ours_sequence,
        order.items,
        choices.items,
        destination_indent,
        kind,
    );
    try merged.appendPatch(arena, patches, plan.ours, ours_sequence, order_operation);
}

fn effectivePrefabChoice(operation: *const merge_model.Operation) merge_model.Error!?SelectedValue {
    return switch (operation.resolution) {
        .unresolved => if (operation.values.base) |value| .{ .side = .base, .value = value } else null,
        .remove => null,
        .take => |side| if (operation.values.get(side)) |value|
            .{ .side = side, .value = value }
        else
            null,
        .custom => error.InvalidResolution,
    };
}

fn prefabOrder(arena: std.mem.Allocator, value: merge_model.SideValue, kind: merge_identity.SequenceKind) merge_model.Error![]const []const u8 {
    const sequence = value.node orelse return error.InvalidMerge;
    if (sequence.* != .seq) return error.UnsupportedStructure;
    var result: std.ArrayList([]const u8) = .empty;
    for (sequence.seq) |item| {
        const id = try prefabItemId(arena, kind, item);
        if (containsPrefabId(result.items, id)) return error.InvalidMerge;
        try result.append(arena, id);
    }
    return result.toOwnedSlice(arena);
}

fn prefabOperationId(
    arena: std.mem.Allocator,
    operation: *const merge_model.Operation,
    kind: merge_identity.SequenceKind,
) merge_model.Error![]const u8 {
    if (operation.item_id) |item_id| return item_id;
    for ([_]?merge_model.SideValue{
        operation.values.base,
        operation.values.ours,
        operation.values.theirs,
    }) |value| {
        const present = value orelse continue;
        const item = present.node orelse continue;
        return prefabItemId(arena, kind, item);
    }
    return error.InvalidMerge;
}

fn prefabItemId(
    arena: std.mem.Allocator,
    kind: merge_identity.SequenceKind,
    item: *const model.Node,
) merge_model.Error![]const u8 {
    const identity = merge_identity.sequenceItemId(kind, item) orelse
        return error.UnsupportedStructure;
    return identity.key(arena);
}

fn removePrefabId(order: *std.ArrayList([]const u8), id: []const u8) void {
    for (order.items, 0..) |candidate, index| {
        if (!std.mem.eql(u8, candidate, id)) continue;
        _ = order.orderedRemove(index);
        return;
    }
}

fn containsPrefabId(order: []const []const u8, id: []const u8) bool {
    for (order) |candidate| if (std.mem.eql(u8, candidate, id)) return true;
    return false;
}

fn prefabIndex(order: []const []const u8, id: []const u8) ?usize {
    for (order, 0..) |candidate, index| {
        if (std.mem.eql(u8, candidate, id)) return index;
    }
    return null;
}

fn insertPrefabId(
    arena: std.mem.Allocator,
    order: *std.ArrayList([]const u8),
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
    selected_side: merge_model.Side,
    id: []const u8,
    kind: merge_identity.SequenceKind,
) merge_model.Error!void {
    const selected_file = plan.file(selected_side);
    const selected_sequence = findSequence(selected_file, operation) orelse
        return error.UnsupportedStructure;
    if (selected_sequence.* != .seq) return error.UnsupportedStructure;
    const selected_index = for (selected_sequence.seq, 0..) |item, index| {
        const candidate = try prefabItemId(arena, kind, item);
        if (std.mem.eql(u8, candidate, id)) break index;
    } else return error.UnsupportedStructure;
    for (selected_sequence.seq[selected_index + 1 ..]) |next| {
        const next_id = try prefabItemId(arena, kind, next);
        if (prefabIndex(order.items, next_id)) |index| {
            try order.insert(arena, index, id);
            return;
        }
    }
    try order.append(arena, id);
}

fn renderPrefabSequence(
    arena: std.mem.Allocator,
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
    ours_sequence: *const model.Node,
    order: []const []const u8,
    choices: []const PrefabChoice,
    destination_indent: usize,
    kind: merge_identity.SequenceKind,
) merge_model.Error!Sequence {
    var result: Sequence = .{};
    const output = &result.bytes;
    for (order) |id| {
        const selected = try prefabItem(arena, plan, operation, choices, id, kind) orelse
            return error.UnsupportedStructure;
        try result.add(arena, selected, plan.ours);
        if (selected.side == .ours) {
            try output.appendSlice(
                arena,
                try applyPrefabItemFields(arena, plan, operation, id, selected, &result.edits),
            );
        } else {
            if (hasPrefabItemFields(plan, operation, id)) return error.UnsupportedStructure;
            try output.appendSlice(arena, try merge_yaml.reindentSequenceItem(
                arena,
                selected.value.bytes,
                destination_indent,
                plan.ours.lineEndingAt(
                    (operation.values.ours orelse return error.UnsupportedStructure).span.?.start,
                ),
            ));
        }
        try appendOursPrefabGap(arena, output, plan.ours, ours_sequence, id, kind);
    }
    return result;
}

fn hasPrefabItemFields(
    plan: *const merge_model.MergePlan,
    order_operation: *const merge_model.Operation,
    item_id: []const u8,
) bool {
    for (plan.operations) |field| {
        if (field.kind == .prefab_override and
            field.item_path != null and
            field.item_id != null and
            std.meta.eql(field.identity.document, order_operation.identity.document) and
            std.mem.eql(u8, field.property_path, order_operation.property_path) and
            std.mem.eql(u8, field.item_id.?, item_id)) return true;
    }
    return false;
}

fn applyPrefabItemFields(
    arena: std.mem.Allocator,
    plan: *const merge_model.MergePlan,
    order_operation: *const merge_model.Operation,
    item_id: []const u8,
    selected_item: SelectedValue,
    edits: *std.ArrayList(ItemEdit),
) merge_model.Error![]const u8 {
    const item_span = selected_item.value.span orelse return error.UnsupportedStructure;
    var patches: std.ArrayList(Patch) = .empty;
    for (plan.operations) |*field| {
        if (field.kind != .prefab_override or
            field.item_path == null or
            field.item_id == null or
            !std.meta.eql(field.identity.document, order_operation.identity.document) or
            !std.mem.eql(u8, field.property_path, order_operation.property_path) or
            !std.mem.eql(u8, field.item_id.?, item_id)) continue;
        try appendPrefabItemFieldPatch(arena, &patches, plan, field, item_span, selected_item.value.node orelse return error.InvalidMerge, edits);
    }
    return applyPatches(arena, selected_item.value.bytes, patches.items);
}

fn appendPrefabItemFieldPatch(
    arena: std.mem.Allocator,
    patches: *std.ArrayList(Patch),
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
    item_span: source.Span,
    root: *const model.Node,
    edits: *std.ArrayList(ItemEdit),
) merge_model.Error!void {
    const selected = switch (operation.resolution) {
        .unresolved => if (operation.values.base) |value|
            SelectedValue{ .side = .base, .value = value }
        else
            null,
        .remove => null,
        .take => |side| if (operation.values.get(side)) |value|
            SelectedValue{ .side = side, .value = value }
        else
            null,
        .custom => null,
    };
    const expected = if (selected) |value| value.value.node else if (operation.resolution == .custom) try customNode(arena, operation.resolution.custom) else null;
    if (expected == null and operation.values.ours == null) return;
    try edits.append(arena, .{ .root = root, .path = operation.item_path.?, .expected = expected });
    if (operation.values.ours) |ours| {
        const ours_node = ours.node orelse return error.InvalidMerge;
        const absolute_span = if (expected == null or
            ours_node.* == .map or ours_node.* == .seq)
            plan.ours.completeEntrySpan(ours_node) orelse return error.UnsupportedStructure
        else
            ours.span orelse return error.UnsupportedStructure;
        const replacement = switch (operation.resolution) {
            .unresolved, .take => if (selected) |value| blk: {
                if (ours_node.* == .map or ours_node.* == .seq) {
                    const selected_node = value.value.node orelse return error.InvalidMerge;
                    const selected_file = plan.file(value.side);
                    const span = selected_file.completeEntrySpan(selected_node) orelse
                        return error.UnsupportedStructure;
                    break :blk span.bytes(selected_file.bytes);
                }
                break :blk value.value.bytes;
            } else "",
            .remove => "",
            .custom => |input| input,
        };
        const token = try plan.ours.tokenReplacement(arena, absolute_span, replacement);
        return appendRelativePatch(arena, patches, operation, item_span, absolute_span, token, null);
    }

    const selected_value = selected orelse switch (operation.resolution) {
        .custom => insertionTemplate(operation) orelse return error.InvalidResolution,
        else => return,
    };
    const template_node = selected_value.value.node orelse return error.InvalidMerge;
    const template_file = plan.file(selected_value.side);
    const template_entry = template_file.entry_spans.get(template_node) orelse
        return error.UnsupportedStructure;
    const template_span = if (template_node.* == .map or template_node.* == .seq)
        template_file.completeEntrySpan(template_node) orelse return error.UnsupportedStructure
    else
        template_entry.whole;
    const inserted = switch (operation.resolution) {
        .custom => |input| try entryWithValue(
            arena,
            template_file,
            template_entry,
            selected_value.value,
            input,
        ),
        else => template_span.bytes(template_file.bytes),
    };
    const insert_at = try prefabItemFieldInsertionOffset(
        arena,
        plan,
        operation,
        selected_value.side,
    );
    try appendRelativePatch(
        arena,
        patches,
        operation,
        item_span,
        .{ .start = insert_at, .end = insert_at },
        inserted,
        plan.ours.lineEndingAt(insert_at),
    );
}

fn appendRelativePatch(
    arena: std.mem.Allocator,
    patches: *std.ArrayList(Patch),
    operation: *const merge_model.Operation,
    item_span: source.Span,
    absolute_span: source.Span,
    replacement: []const u8,
    line_ending: ?[]const u8,
) merge_model.Error!void {
    if (absolute_span.start < item_span.start or absolute_span.end > item_span.end)
        return error.UnsupportedStructure;
    try patches.append(arena, .{
        .span = .{
            .start = absolute_span.start - item_span.start,
            .end = absolute_span.end - item_span.start,
        },
        .line_ending = line_ending,
        .replacement = replacement,
        .atomic_id = operation.atomic_id,
        .order = operation.id,
    });
}

fn prefabItemFieldInsertionOffset(
    arena: std.mem.Allocator,
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
    template_side: merge_model.Side,
) merge_model.Error!usize {
    const item_id = operation.item_id orelse return error.InvalidMerge;
    const item_path = operation.item_path orelse return error.InvalidMerge;
    const kind = merge_identity.sequenceKind(
        operation.identity.document.class_id,
        operation.property_path,
    ) orelse return error.UnsupportedStructure;
    const ours_item = try findPrefabItemNode(arena, plan.ours, operation, item_id, kind);
    const template_file = plan.file(template_side);
    const template_item = try findPrefabItemNode(arena, template_file, operation, item_id, kind);
    const ours_parent = try fieldParent(ours_item, item_path);
    const template_parent = try fieldParent(template_item, item_path);
    if (ours_parent.* != .map or template_parent.* != .map) return error.UnsupportedStructure;
    const key = fieldName(item_path);
    const template_index = for (template_parent.map, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.key, key)) break index;
    } else return error.UnsupportedStructure;
    var next_index = template_index + 1;
    while (next_index < template_parent.map.len) : (next_index += 1) {
        const ours_next = ours_parent.get(template_parent.map[next_index].key) orelse continue;
        const entry = plan.ours.entry_spans.get(ours_next) orelse return error.UnsupportedStructure;
        return entry.whole.start;
    }
    var previous_index = template_index;
    while (previous_index > 0) {
        previous_index -= 1;
        const ours_previous = ours_parent.get(template_parent.map[previous_index].key) orelse continue;
        const span = plan.ours.completeEntrySpan(ours_previous) orelse return error.UnsupportedStructure;
        return span.end;
    }
    if (plan.ours.node_spans.get(ours_parent)) |span| return span.end;
    return error.UnsupportedStructure;
}

fn findPrefabItemNode(
    arena: std.mem.Allocator,
    file: source.ParsedFile,
    operation: *const merge_model.Operation,
    item_id: []const u8,
    kind: merge_identity.SequenceKind,
) merge_model.Error!*const model.Node {
    const sequence = findSequence(file, operation) orelse return error.UnsupportedStructure;
    if (sequence.* != .seq) return error.UnsupportedStructure;
    for (sequence.seq) |item| {
        const candidate = try prefabItemId(arena, kind, item);
        if (std.mem.eql(u8, candidate, item_id)) return item;
    }
    return error.UnsupportedStructure;
}

fn prefabItem(
    arena: std.mem.Allocator,
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
    choices: []const PrefabChoice,
    id: []const u8,
    kind: merge_identity.SequenceKind,
) merge_model.Error!?SelectedValue {
    for (choices) |choice| {
        if (std.mem.eql(u8, choice.id, id)) return choice.selected;
    }
    for ([_]merge_model.Side{ .ours, .base, .theirs }) |side| {
        const file = plan.file(side);
        const sequence = findSequence(file, operation) orelse continue;
        if (sequence.* != .seq) continue;
        for (sequence.seq) |item| {
            const candidate = try prefabItemId(arena, kind, item);
            if (!std.mem.eql(u8, candidate, id)) continue;
            const span = file.sequence_item_spans.get(item) orelse
                return error.UnsupportedStructure;
            return .{
                .side = side,
                .value = .{ .node = item, .bytes = span.bytes(file.bytes), .span = span },
            };
        }
    }
    return null;
}

fn appendOursPrefabGap(
    arena: std.mem.Allocator,
    output: *std.ArrayList(u8),
    file: source.ParsedFile,
    sequence: *const model.Node,
    id: []const u8,
    kind: merge_identity.SequenceKind,
) merge_model.Error!void {
    const ours_index = for (sequence.seq, 0..) |item, index| {
        const candidate = try prefabItemId(arena, kind, item);
        if (std.mem.eql(u8, candidate, id)) break index;
    } else return;
    if (ours_index + 1 == sequence.seq.len) return;
    const current_span = file.sequence_item_spans.get(sequence.seq[ours_index]) orelse
        return error.UnsupportedStructure;
    const next_item = sequence.seq[ours_index + 1];
    const next_span = file.sequence_item_spans.get(next_item) orelse
        return error.UnsupportedStructure;
    if (next_span.start < current_span.end) return error.UnsupportedStructure;
    try output.appendSlice(arena, file.bytes[current_span.end..next_span.start]);
}

fn appendComposedComponentSequencePatch(
    arena: std.mem.Allocator,
    patches: *std.ArrayList(Patch),
    plan: *const merge_model.MergePlan,
    order_operation: *const merge_model.Operation,
) merge_model.Error!void {
    const ours_sequence = findSequence(plan.ours, order_operation) orelse return error.UnsupportedStructure;
    if (ours_sequence.* != .seq) return error.UnsupportedStructure;
    const selected_order = switch (order_operation.resolution) {
        .unresolved => if (order_operation.values.ours) |value|
            SelectedValue{ .side = .ours, .value = value }
        else
            return error.InvalidResolution,
        .take => |side| SelectedValue{
            .side = side,
            .value = order_operation.values.get(side) orelse return error.InvalidResolution,
        },
        .remove => return error.InvalidResolution,
        .custom => return error.InvalidResolution,
    };
    var order: std.ArrayList(i64) = .empty;
    try order.appendSlice(arena, try componentOrder(arena, selected_order.value));
    var choices: std.ArrayList(SequenceChoice) = .empty;
    for (plan.operations) |*operation| {
        if (operation.kind != .sequence_membership or
            operation.identity.document.class_id != order_operation.identity.document.class_id or
            operation.identity.document.file_id != order_operation.identity.document.file_id or
            !std.mem.eql(u8, operation.property_path, order_operation.property_path)) continue;
        const atomic = atomicByIdConst(plan, operation.atomic_id) orelse return error.InvalidMerge;
        if (atomic.kind != .component) continue;
        const file_id = (operation.identity.item_ref orelse return error.InvalidMerge).file_id;
        const selected = try effectiveComponentChoice(operation);
        try choices.append(arena, .{ .file_id = file_id, .selected = selected });
        if (selected == null) {
            removeComponentId(&order, file_id);
        } else if (!containsComponentId(order.items, file_id)) {
            try insertComponentId(arena, &order, plan, order_operation, selected.?.side, file_id);
        }
    }

    const destination_indent = merge_yaml.sequenceIndent(plan.ours, ours_sequence) orelse
        (merge_yaml.sequenceFieldIndent(plan.ours, ours_sequence) orelse return error.UnsupportedStructure);
    const merged = try renderComponentSequence(
        arena,
        plan,
        order_operation,
        ours_sequence,
        order.items,
        choices.items,
        destination_indent,
    );
    try merged.appendPatch(arena, patches, plan.ours, ours_sequence, order_operation);
}

fn effectiveComponentChoice(operation: *const merge_model.Operation) merge_model.Error!?SelectedValue {
    return switch (operation.resolution) {
        .unresolved => if (operation.values.base) |value| .{ .side = .base, .value = value } else null,
        .remove => null,
        .take => |side| if (operation.values.get(side)) |value|
            .{ .side = side, .value = value }
        else
            null,
        .custom => error.InvalidResolution,
    };
}

fn componentOrder(arena: std.mem.Allocator, value: merge_model.SideValue) merge_model.Error![]const i64 {
    const sequence = value.node orelse return error.InvalidMerge;
    if (sequence.* != .seq) return error.UnsupportedStructure;
    var result: std.ArrayList(i64) = .empty;
    for (sequence.seq) |item| {
        const file_id = componentFileId(item) orelse return error.UnsupportedStructure;
        if (containsComponentId(result.items, file_id)) return error.InvalidMerge;
        try result.append(arena, file_id);
    }
    return result.toOwnedSlice(arena);
}

fn removeComponentId(order: *std.ArrayList(i64), file_id: i64) void {
    for (order.items, 0..) |candidate, index| {
        if (candidate != file_id) continue;
        _ = order.orderedRemove(index);
        return;
    }
}

fn containsComponentId(order: []const i64, file_id: i64) bool {
    for (order) |candidate| if (candidate == file_id) return true;
    return false;
}

fn componentIndex(order: []const i64, file_id: i64) ?usize {
    for (order, 0..) |candidate, index| if (candidate == file_id) return index;
    return null;
}

fn insertComponentId(
    arena: std.mem.Allocator,
    order: *std.ArrayList(i64),
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
    selected_side: merge_model.Side,
    file_id: i64,
) merge_model.Error!void {
    const selected_file = plan.file(selected_side);
    const selected_sequence = findSequence(selected_file, operation) orelse return error.UnsupportedStructure;
    if (selected_sequence.* != .seq) return error.UnsupportedStructure;
    const selected_index = for (selected_sequence.seq, 0..) |item, index| {
        if (componentFileId(item) == file_id) break index;
    } else return error.UnsupportedStructure;
    for (selected_sequence.seq[selected_index + 1 ..]) |next| {
        const next_id = componentFileId(next) orelse return error.UnsupportedStructure;
        if (componentIndex(order.items, next_id)) |index| {
            try order.insert(arena, index, file_id);
            return;
        }
    }
    try order.append(arena, file_id);
}

fn renderComponentSequence(
    arena: std.mem.Allocator,
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
    ours_sequence: *const model.Node,
    order: []const i64,
    choices: []const SequenceChoice,
    destination_indent: usize,
) merge_model.Error!Sequence {
    var result: Sequence = .{};
    const output = &result.bytes;
    for (order) |file_id| {
        const selected = componentItem(plan, operation, choices, file_id) orelse
            return error.UnsupportedStructure;
        try result.add(arena, selected, plan.ours);
        if (selected.side == .ours) {
            try output.appendSlice(arena, selected.value.bytes);
            try appendOursComponentGap(arena, output, plan.ours, ours_sequence, file_id);
        } else {
            try output.appendSlice(arena, try merge_yaml.reindentSequenceItem(
                arena,
                selected.value.bytes,
                destination_indent,
                plan.ours.lineEndingAt((operation.values.ours orelse return error.UnsupportedStructure).span.?.start),
            ));
        }
    }
    return result;
}

fn componentItem(
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
    choices: []const SequenceChoice,
    file_id: i64,
) ?SelectedValue {
    for (choices) |choice| {
        if (choice.file_id == file_id) return choice.selected;
    }
    for ([_]merge_model.Side{ .ours, .base, .theirs }) |side| {
        const file = plan.file(side);
        const sequence = findSequence(file, operation) orelse continue;
        if (sequence.* != .seq) continue;
        const item = findComponentItem(sequence.seq, file_id) orelse continue;
        const span = file.sequence_item_spans.get(item) orelse continue;
        return .{
            .side = side,
            .value = .{ .node = item, .bytes = span.bytes(file.bytes), .span = span },
        };
    }
    return null;
}

fn appendOursComponentGap(
    arena: std.mem.Allocator,
    output: *std.ArrayList(u8),
    file: source.ParsedFile,
    sequence: *const model.Node,
    file_id: i64,
) merge_model.Error!void {
    const ours_index = for (sequence.seq, 0..) |item, index| {
        if (componentFileId(item) == file_id) break index;
    } else return;
    if (ours_index + 1 == sequence.seq.len) return;
    const current_span = file.sequence_item_spans.get(sequence.seq[ours_index]) orelse
        return error.UnsupportedStructure;
    const next_item = sequence.seq[ours_index + 1];
    const next_span = file.sequence_item_spans.get(next_item) orelse return error.UnsupportedStructure;
    if (next_span.start < current_span.end) return error.UnsupportedStructure;
    const gap = file.bytes[current_span.end..next_span.start];
    try output.appendSlice(arena, gap);
}

fn findSequence(file: source.ParsedFile, operation: *const merge_model.Operation) ?*const model.Node {
    for (file.documents) |*document| {
        if (document.class_id != operation.identity.document.class_id or
            document.file_id != operation.identity.document.file_id) continue;
        var node = document.body;
        var path = std.mem.splitScalar(u8, operation.property_path, '.');
        while (path.next()) |field| {
            if (node.* != .map) return null;
            node = node.get(field) orelse return null;
        }
        return node;
    }
    return null;
}

fn componentFileId(item: *const model.Node) ?i64 {
    if (item.* != .map) return null;
    const component = item.get("component") orelse return null;
    if (component.* != .ref) return null;
    return component.ref.file_id;
}

fn findComponentItem(items: []const *model.Node, file_id: i64) ?*const model.Node {
    for (items) |item| if (componentFileId(item) == file_id) return item;
    return null;
}

fn appendDocumentPatch(
    arena: std.mem.Allocator,
    patches: *std.ArrayList(Patch),
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
) merge_model.Error!void {
    const custom = switch (operation.resolution) {
        .custom => |value| if (operation.kind == .component or operation.kind == .game_object) value else return error.InvalidResolution,
        else => null,
    };
    const custom_bytes = if (custom) |value|
        try completeCustomDocument(arena, plan, operation, value)
    else
        null;
    const selected = switch (operation.resolution) {
        .unresolved => return error.InvalidResolution,
        .remove => null,
        .take => |side| operation.values.get(side),
        .custom => null,
    };
    if (operation.values.ours) |ours| {
        const span = ours.span orelse return error.UnsupportedStructure;
        const replacement = if (custom_bytes) |value| value else if (selected) |value| value.bytes else "";
        if (std.mem.eql(u8, span.bytes(plan.ours.bytes), replacement)) return;
        return patches.append(arena, .{
            .span = span,
            .replacement = replacement,
            .atomic_id = operation.atomic_id,
            .order = operation.id,
            .change = if (replacement.len == 0) .{ .remove_document = operation.identity.document.file_id } else .replace_document,
        });
    }
    const inserted = custom_bytes orelse if (selected) |value| value.bytes else return;
    const selected_side = switch (operation.resolution) {
        .take => |side| side,
        .custom => customComponentInsertionSide(plan, operation) orelse return error.InvalidMerge,
        .unresolved, .remove => return error.InvalidResolution,
    };
    // A partial merge can insert Base bytes beside Theirs additions, so use one document order.
    const insertion_side: merge_model.Side = if (selected_side == .base and
        operation.values.ours == null and operation.values.theirs != null)
        .theirs
    else
        selected_side;
    // Components can precede the next GameObject or SceneRoots. The same
    // anchor is required for replay, a selected side and a custom edit.
    const insert_at = documentInsertionOffset(plan, operation, insertion_side);
    try patches.append(arena, .{
        .span = .{ .start = insert_at, .end = insert_at },
        .line_ending = plan.ours.lineEndingAt(insert_at),
        .replacement = inserted,
        .atomic_id = operation.atomic_id,
        .change = .insert_document,
        .order = documentInsertionOrder(plan, operation, insertion_side),
    });
}

fn completeCustomDocument(
    arena: std.mem.Allocator,
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
    value: []const u8,
) merge_model.Error![]const u8 {
    const destination_ending = documentLineEnding(plan, operation);
    const normalized = try normalizeCustomDocument(arena, value, destination_ending);
    // Only applyPatches knows the actual prefix at the insertion point.
    if (trailingLineEnding(normalized) != null or !customDocumentHasBoundary(plan, operation)) return normalized;
    return std.mem.concat(arena, u8, &.{ normalized, destination_ending });
}

fn normalizeCustomDocument(
    arena: std.mem.Allocator,
    value: []const u8,
    destination_ending: []const u8,
) merge_model.Error![]const u8 {
    if (std.mem.eql(u8, destination_ending, "\r\n")) {
        const lf = try std.mem.replaceOwned(u8, arena, value, "\r\n", "\n");
        return std.mem.replaceOwned(u8, arena, lf, "\n", "\r\n");
    }
    if (std.mem.eql(u8, destination_ending, "\n"))
        return std.mem.replaceOwned(u8, arena, value, "\r\n", "\n");
    return value;
}

fn customDocumentHasBoundary(
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
) bool {
    if (operation.values.ours) |ours| {
        if (ours.span) |span| return trailingLineEnding(span.bytes(plan.ours.bytes)) != null;
    }
    if (trailingLineEnding(plan.ours.bytes) != null) return true;
    inline for (.{ operation.values.theirs, operation.values.base }) |value| {
        if (value) |present| if (trailingLineEnding(present.bytes) != null) return true;
    }
    return false;
}

fn documentLineEnding(
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
) []const u8 {
    if (operation.values.ours) |ours| {
        if (ours.span) |span| {
            if (trailingLineEnding(span.bytes(plan.ours.bytes))) |ending| return ending;
        }
    }
    if (trailingLineEnding(plan.ours.bytes)) |ending| return ending;
    inline for (.{ operation.values.theirs, operation.values.base }) |value| {
        if (value) |present| {
            if (trailingLineEnding(present.bytes)) |ending| return ending;
        }
    }
    return plan.ours.lineEndingAt(plan.ours.bytes.len);
}

fn trailingLineEnding(bytes: []const u8) ?[]const u8 {
    if (std.mem.endsWith(u8, bytes, "\r\n")) return "\r\n";
    if (std.mem.endsWith(u8, bytes, "\n")) return "\n";
    return null;
}

fn documentInsertionOrder(
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
    selected_side: merge_model.Side,
) usize {
    const selected_file = plan.file(selected_side);
    return for (selected_file.documents, 0..) |document, index| {
        if (document.class_id == operation.identity.document.class_id and
            document.file_id == operation.identity.document.file_id) break index;
    } else selected_file.documents.len;
}

fn customComponentInsertionSide(
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
) ?merge_model.Side {
    const atomic = atomicByIdConst(plan, operation.atomic_id) orelse return null;
    for (atomic.operation_ids) |member_id| {
        const member = merge_model.operationByIdConst(plan, member_id) orelse return null;
        if (member.kind != .sequence_membership) continue;
        return switch (member.resolution) {
            .take => |side| if (member.values.get(side) != null) side else null,
            else => null,
        };
    }
    return null;
}

fn documentInsertionOffset(
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
    selected_side: merge_model.Side,
) usize {
    const selected_file = plan.file(selected_side);
    const selected_index = for (selected_file.documents, 0..) |document, index| {
        if (document.class_id == operation.identity.document.class_id and
            document.file_id == operation.identity.document.file_id) break index;
    } else return plan.ours.bytes.len;
    for (selected_file.documents[selected_index + 1 ..]) |next| {
        for (plan.ours.documents, plan.ours.document_spans) |ours_document, ours_span| {
            if (ours_document.class_id == next.class_id and ours_document.file_id == next.file_id) {
                return ours_span.whole.start;
            }
        }
    }
    return plan.ours.bytes.len;
}

const SelectedValue = struct { side: merge_model.Side, value: merge_model.SideValue };

fn selectedValue(operation: *const merge_model.Operation) ?SelectedValue {
    return switch (operation.resolution) {
        .take => |side| if (operation.values.get(side)) |value| .{ .side = side, .value = value } else null,
        else => null,
    };
}

fn insertionTemplate(operation: *const merge_model.Operation) ?SelectedValue {
    if (selectedValue(operation)) |selected| return selected;
    if (operation.resolution != .custom) return null;
    if (operation.values.theirs) |value| return .{ .side = .theirs, .value = value };
    if (operation.values.base) |value| return .{ .side = .base, .value = value };
    return null;
}

fn entryWithValue(
    arena: std.mem.Allocator,
    file: source.ParsedFile,
    entry: source.EntrySpan,
    value: merge_model.SideValue,
    replacement: []const u8,
) merge_model.Error![]const u8 {
    const value_span = value.span orelse return error.UnsupportedStructure;
    if (value_span.start < entry.whole.start or value_span.end > entry.whole.end) return error.UnsupportedStructure;
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendSlice(arena, file.bytes[entry.whole.start..value_span.start]);
    try bytes.appendSlice(arena, try file.tokenReplacement(arena, value_span, replacement));
    try bytes.appendSlice(arena, file.bytes[value_span.end..entry.whole.end]);
    return bytes.toOwnedSlice(arena);
}

pub fn insertionOffset(
    plan: *const merge_model.MergePlan,
    operation: *const merge_model.Operation,
) merge_model.Error!usize {
    for (plan.ours.documents, plan.ours.document_spans) |document, document_span| {
        if (document.class_id != operation.identity.document.class_id or
            document.file_id != operation.identity.document.file_id) continue;

        const parent = try fieldParent(document.body, operation.property_path);
        if (insertionTemplate(operation)) |template| {
            const template_file = plan.file(template.side);
            const template_document = findDocument(template_file, operation.identity.document) orelse
                return error.UnsupportedStructure;
            const template_parent = try fieldParent(template_document.body, operation.property_path);
            if (parent.* != .map or template_parent.* != .map) return error.UnsupportedStructure;
            const key = fieldName(operation.property_path);
            const template_index = for (template_parent.map, 0..) |entry, index| {
                if (std.mem.eql(u8, entry.key, key)) break index;
            } else return error.UnsupportedStructure;
            var next_index = template_index + 1;
            while (next_index < template_parent.map.len) : (next_index += 1) {
                const ours_next = parent.get(template_parent.map[next_index].key) orelse continue;
                const entry = plan.ours.entry_spans.get(ours_next) orelse return error.UnsupportedStructure;
                return entry.whole.start;
            }
            var previous_index = template_index;
            while (previous_index > 0) {
                previous_index -= 1;
                const ours_previous = parent.get(template_parent.map[previous_index].key) orelse continue;
                const span = plan.ours.completeEntrySpan(ours_previous) orelse return error.UnsupportedStructure;
                return span.end;
            }
        }
        if (plan.ours.node_spans.get(parent)) |span| return span.end;
        if (plan.ours.entry_spans.get(parent)) |entry| return entry.whole.end;
        if (parent == document.body) return document_span.whole.end;
        return error.UnsupportedStructure;
    }
    return error.UnsupportedStructure;
}

fn findDocument(file: source.ParsedFile, id: merge_model.DocumentId) ?*const model.Document {
    for (file.documents) |*document| {
        if (document.class_id == id.class_id and document.file_id == id.file_id) return document;
    }
    return null;
}

fn fieldParent(root: *const model.Node, property_path: []const u8) merge_model.Error!*const model.Node {
    var parent = root;
    if (std.mem.lastIndexOfScalar(u8, property_path, '.')) |last_dot| {
        var components = std.mem.splitScalar(u8, property_path[0..last_dot], '.');
        while (components.next()) |component| {
            parent = switch (parent.*) {
                .map => |entries| model.findValue(entries, component) orelse return error.UnsupportedStructure,
                else => return error.UnsupportedStructure,
            };
        }
    }
    return parent;
}

fn fieldName(property_path: []const u8) []const u8 {
    const start = if (std.mem.lastIndexOfScalar(u8, property_path, '.')) |last_dot| last_dot + 1 else 0;
    return property_path[start..];
}

fn atomicByIdConst(
    plan: *const merge_model.MergePlan,
    id: merge_model.AtomicId,
) ?*const merge_model.AtomicOperation {
    for (plan.atomic_operations) |*atomic| {
        if (atomic.id == id) return atomic;
    }
    return null;
}

pub fn parseCustomValue(arena: std.mem.Allocator, input: []const u8) merge_model.Error!ResolutionValue {
    if (input.len == 0) return .yaml_empty;
    const value = try customNode(arena, input);
    return switch (value.*) {
        .scalar => .{ .scalar = input },
        .ref => |ref_value| .{ .object_reference = ref_value },
        else => unreachable,
    };
}

fn customNode(arena: std.mem.Allocator, input: []const u8) merge_model.Error!*const model.Node {
    if (input.len == 0) return &.{ .scalar = "" };
    if (std.mem.indexOfAny(u8, input, "\r\n") != null) return error.InvalidResolution;
    try validateCustomToken(input);
    const wrapper = try std.fmt.allocPrint(
        arena,
        "--- !u!114 &1\nMonoBehaviour:\n  value: {s}\n",
        .{input},
    );
    const parsed = try parser.parseSpanned(arena, wrapper);
    if (parsed.diagnostics.len != 0 or parsed.documents.len != 1) return error.InvalidResolution;
    if (parsed.documents[0].body.map.len != 1) return error.InvalidResolution;
    const value = model.findValue(parsed.documents[0].body.map, "value") orelse return error.InvalidResolution;
    if (value.* != .scalar and value.* != .ref) return error.InvalidResolution;
    return value;
}

fn validateCustomToken(input: []const u8) merge_model.Error!void {
    if (!std.mem.eql(u8, input, std.mem.trim(u8, input, " \t"))) return error.InvalidResolution;
    for (input) |byte| {
        if (byte == '\t' or byte < 0x20 or byte == 0x7f) return error.InvalidResolution;
    }
    if (hasYamlComment(input)) return error.InvalidResolution;
    if (input[0] == '\'' or input[0] == '"' or input[0] == '{') return;

    if (std.mem.indexOfScalar(u8, "[]},&*!|>'%@`", input[0]) != null)
        return error.InvalidResolution;
    if ((input[0] == '-' or input[0] == '?' or input[0] == ':') and
        (input.len == 1 or input[1] == ' ')) return error.InvalidResolution;
    for (input, 0..) |byte, index| {
        if (byte == ':' and (index + 1 == input.len or input[index + 1] == ' '))
            return error.InvalidResolution;
    }
}

fn hasYamlComment(input: []const u8) bool {
    var quote: ?u8 = null;
    var index: usize = 0;
    while (index < input.len) : (index += 1) {
        const byte = input[index];
        if (quote) |active| {
            if (active == '"' and byte == '\\') {
                index += 1;
                continue;
            }
            if (byte == active) {
                if (active == '\'' and index + 1 < input.len and input[index + 1] == '\'') {
                    index += 1;
                } else {
                    quote = null;
                }
            }
            continue;
        }
        if (byte == '\'' or byte == '"') {
            quote = byte;
        } else if (byte == '#' and (index == 0 or input[index - 1] == ' ')) {
            return true;
        }
    }
    return false;
}

test "merge apply: reuses selected token bytes and keeps untouched bytes" {
    const merge_planner = @import("merge_planner.zig");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = "--- !u!54 &54\r\nRigidbody:\r\n  m_Mass: 5\r\n  m_Drag: 0 # keep\r\n";
    const ours = "--- !u!54 &54\r\nRigidbody:\r\n  m_Mass: 12\r\n  m_Drag: 0 # keep\r\n";
    const theirs = "--- !u!54 &54\r\nRigidbody:\r\n  m_Mass: 5\r\n  m_Drag: 01 # keep\r\n";
    var plan = try merge_planner.build(
        arena,
        try merge_planner.parseMergeSide(arena, base),
        try merge_planner.parseMergeSide(arena, ours),
        try merge_planner.parseMergeSide(arena, theirs),
    );
    try testing.expectEqualStrings(
        "--- !u!54 &54\r\nRigidbody:\r\n  m_Mass: 12\r\n  m_Drag: 01 # keep\r\n",
        try applyResolved(arena, &plan, false),
    );
}

test "merge apply: distinguishes YAML empty from an empty string" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const yaml_empty = try parseCustomValue(arena, "");
    const empty_string = try parseCustomValue(arena, "\"\"");
    try testing.expect(yaml_empty == .yaml_empty);
    try testing.expect(empty_string == .scalar);
}

test "merge apply: parses an object reference custom value" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const value = try parseCustomValue(
        arena_state.allocator(),
        "{fileID: 7, guid: 0123456789abcdef0123456789abcdef, type: 3}",
    );
    try testing.expectEqual(@as(i64, 7), value.object_reference.file_id);
    try testing.expectEqualStrings("0123456789abcdef0123456789abcdef", value.object_reference.guid.?);
    try testing.expectEqual(@as(i64, 3), value.object_reference.type_id.?);
}

test "merge apply: rejects invalid object references" {
    const invalid_values = [_][]const u8{
        "{fileID: 0, bogus: value}",
        "{fileID: 0, guid: bad, type: 3}",
        "{fileID: 0, guid: 0123456789abcdef0123456789abcdef}",
        "{fileID: 0, type: nope}",
        "{guid: 0123456789abcdef0123456789abcdef, type: 3}",
        "{fileID: 0, guid: 0123456789abcdef0123456789abcdef, type: nope}",
        "{fileID: nope}",
        "{fileID: 0, fileID: 1}",
    };
    for (invalid_values) |invalid| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();

        try testing.expectError(
            error.InvalidResolution,
            parseCustomValue(arena_state.allocator(), invalid),
        );
    }
}

test "merge apply: rejects nested object reference members" {
    const nested_values = [_][]const u8{
        "{fileID: 1, extra: {value: 2}}",
        "{fileID: 1, extra: [2]}",
    };
    for (nested_values) |nested| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();

        try testing.expectError(
            error.InvalidResolution,
            parseCustomValue(arena_state.allocator(), nested),
        );
    }
}

test "merge apply: rejects invalid double-quoted escapes" {
    const invalid_values = [_][]const u8{
        "\"bad\\q\"",
        "\"bad\\x1\"",
        "{fileID: 0, guid: \"bad\\q\", type: 3}",
        "{fileID: 0, guid: \"bad\\u12\", type: 3}",
    };
    for (invalid_values) |invalid| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();

        try testing.expectError(
            error.InvalidResolution,
            parseCustomValue(arena_state.allocator(), invalid),
        );
    }
}

test "merge apply: rejects a multiline custom value" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectError(
        error.InvalidResolution,
        parseCustomValue(arena_state.allocator(), "first\nsecond"),
    );
}

test "merge apply: rejects overlapping patches" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const patches = [_]Patch{
        .{ .span = .{ .start = 2, .end = 5 }, .replacement = "a", .atomic_id = 1 },
        .{ .span = .{ .start = 4, .end = 7 }, .replacement = "b", .atomic_id = 2 },
    };
    try testing.expectError(error.InvalidMerge, applyPatches(arena_state.allocator(), "0123456789", &patches));
}

test "merge apply: keeps the declared order of inserts at one offset" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const patches = [_]Patch{
        .{ .span = .{ .start = 0, .end = 0 }, .replacement = "a", .atomic_id = 1, .order = 1 },
        .{ .span = .{ .start = 0, .end = 0 }, .replacement = "b", .atomic_id = 1, .order = 2 },
    };

    try testing.expectEqualStrings("ab", try applyPatches(arena_state.allocator(), "", &patches));
}

fn threeFieldPlan(arena: std.mem.Allocator) !merge_model.MergePlan {
    const merge_planner = @import("merge_planner.zig");
    const base = "--- !u!114 &1\nMonoBehaviour:\n  first: 0\n  second: 0\n  third: 0\n";
    const ours = "--- !u!114 &1\nMonoBehaviour:\n  first: 1\n  second: 1\n  third: 1\n";
    const theirs = "--- !u!114 &1\nMonoBehaviour:\n  first: 2\n  second: 2\n  third: 2\n";
    return merge_planner.build(
        arena,
        try merge_planner.parseMergeSide(arena, base),
        try merge_planner.parseMergeSide(arena, ours),
        try merge_planner.parseMergeSide(arena, theirs),
    );
}

test "merge apply: follows a two-hop dependency in partial and final modes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var plan = try threeFieldPlan(arena);
    plan.operations[0].resolution = .{ .take = .theirs };
    plan.operations[1].resolution = .{ .take = .theirs };
    plan.atomic_operations[0].dependencies = try arena.dupe(merge_model.AtomicId, &.{1});
    plan.operations[1].dependencies = try arena.dupe(merge_model.AtomicId, &.{2});

    try testing.expectEqualStrings(plan.ours.bytes, try applyResolved(arena, &plan, false));
    try testing.expectError(error.InvalidResolution, applyResolved(arena, &plan, true));
}

test "merge apply: rejects a missing dependency identifier" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var plan = try threeFieldPlan(arena);
    plan.atomic_operations[0].dependencies = try arena.dupe(merge_model.AtomicId, &.{99});

    try testing.expectError(error.InvalidMerge, applyResolved(arena, &plan, false));
}

test "merge apply: rejects a dependency cycle" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var plan = try threeFieldPlan(arena);
    plan.operations[0].resolution = .{ .take = .theirs };
    plan.operations[1].resolution = .{ .take = .theirs };
    plan.atomic_operations[0].dependencies = try arena.dupe(merge_model.AtomicId, &.{1});
    plan.atomic_operations[1].dependencies = try arena.dupe(merge_model.AtomicId, &.{0});

    try testing.expectError(error.InvalidMerge, applyResolved(arena, &plan, false));
}

test "merge apply: field insertions separate an unterminated last line exactly once" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const merge = @import("merge.zig");
    inline for (.{ "\n", "\r\n" }) |eol| {
        const prefix = "--- !u!21 &1" ++ eol ++ "Material:" ++ eol ++ "  m_CustomRenderQueue: ";
        const base = prefix ++ "-1" ++ eol;
        const ours = prefix ++ "2000";
        // Both insertions share an offset, even though the collection uses a separate planner.
        const added = "  m_EnableInstancingVariants: 1" ++ eol ++ "  m_ValidKeywords: []";
        const built = try merge.build(arena, base, ours, base ++ added);
        try testing.expectEqualStrings(ours ++ eol ++ added, try merge.finish(arena, &built.plan));
    }
}

test "merge validation rejects a second mapping separator in a plain scalar" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const validate = @import("merge_validate.zig").validate;
    const prefix = "--- !u!21 &1\nMaterial:\n  m_CustomRenderQueue: ";
    // Concatenated fields must not pass final validation as a single, different value.
    try testing.expectError(error.InvalidMerge, validate(memory.allocator(), prefix ++ "2000  m_EnableInstancingVariants: 1\n"));
    try validate(memory.allocator(), prefix ++ "\"label: value\"\n  url: https://example.com\n");
}

test "merge apply: field insertions stay in their document at a shared boundary" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const merge = @import("merge.zig");
    const main = "--- !u!114 &1\nMonoBehaviour:\n  startLives: 3\n";
    const legacy = "  legacyMode: 0\n";
    const fields = "  initialScore: 100\n  levels: [1, 2]\n";
    const sound = "--- !u!114 &2\nMonoBehaviour:\n  volume: 1\n";
    // Dropping the last field puts both new entries and the next header at the same
    // offset. The result is valid YAML even if those entries end up on SoundSettings.
    inline for (.{ "", "--- !u!114 &3\nMonoBehaviour:\n  speed: 3\n" }) |tail| {
        const base = main ++ legacy ++ tail;
        const removed = main ++ tail;
        const added = main ++ fields ++ legacy ++ sound ++ tail;
        const expected = main ++ fields ++ sound ++ tail;
        for ([_][2][]const u8{ .{ removed, added }, .{ added, removed } }) |sides| {
            const built = try merge.build(arena, base, sides[0], sides[1]);
            try testing.expectEqualStrings(expected, built.partial);
            try testing.expectEqualStrings(expected, try merge.finish(arena, &built.plan));
        }
    }
}

test "a valid Unity document with a missing unrelated field cannot satisfy the selected edits" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const head = "--- !u!114 &1\nMonoBehaviour:\n  bounds: ";
    const base = head ++ "{x: 0, y: 0} # old\n";
    const added = "  extra: 9\n";
    const changed = head ++ "{x: 1, y: 0} # new";
    const result = try @import("merge.zig").build(arena, base, base ++ added, changed);
    const patches = try resolvedPatches(arena, &result.plan, true);
    // Both outputs have the requested bounds and pass the Unity reference checks.
    // Only the second preserves the independent insertion in Ours.
    const lost = try parser.parseSpanned(arena, changed ++ added);
    try merge_validate.validateParsed(arena, lost, "Stats.asset");
    try testing.expectError(error.InvalidMerge, Projection.verify(arena, result.plan.ours, patches, lost));
    try Projection.verify(arena, result.plan.ours, patches, try parser.parseSpanned(arena, changed ++ "\n" ++ added));
}

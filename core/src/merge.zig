const std = @import("std");
const merge_apply = @import("merge_apply.zig");
const merge_model = @import("merge_model.zig");
const merge_planner = @import("merge_planner.zig");
const merge_validate = @import("merge_validate.zig");
const model = @import("model.zig");
const source = @import("source.zig");

const testing = std.testing;

pub const Error = merge_model.Error;
pub const MergePlan = merge_model.MergePlan;
pub const Operation = merge_model.Operation;
pub const OperationId = merge_model.OperationId;
pub const Resolution = merge_model.Resolution;
pub const Side = merge_model.Side;
pub const SideValue = merge_model.SideValue;
pub const ReviewMetadata = merge_model.ReviewMetadata;
pub const properties = @import("merge_properties.zig");
pub const validation = merge_validate;

pub const BuildResult = struct {
    plan: MergePlan,
    partial: []const u8,
};

test "semantic classification keeps scalar assets outside schema review" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    // A script edit must not turn unrelated large scalar assets into full merge plans.
    try testing.expect(!try needsSemanticReview(memory.allocator(), "--- !u!114 &1\nMonoBehaviour:\n  value: 1\n"));
}

test "semantic classification retains collections script bindings and prefab instances" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    // Packed arrays can look scalar; their script binding still needs historical type evidence.
    try testing.expect(try needsSemanticReview(memory.allocator(), "--- !u!114 &1\nMonoBehaviour:\n  m_Script: {fileID: 11500000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n  values: 01000000i\n"));
    try testing.expect(try needsSemanticReview(memory.allocator(), "--- !u!114 &1\nMonoBehaviour:\n  values: [a, b]\n"));
    try testing.expect(try needsSemanticReview(memory.allocator(), "--- !u!1001 &1\nPrefabInstance:\n  value: 1\n"));
}

test "semantic classification rejects malformed and structurally invalid assets" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    // Classification failures must retain the full strategy's existing conservative review path.
    try testing.expectError(error.MalformedInput, needsSemanticReview(memory.allocator(), "--- !u!114 &1\nMonoBehaviour:\n  value: 1\n  value: 2\n"));
    try testing.expectError(error.InvalidMerge, needsSemanticReview(memory.allocator(), "--- !u!114 &1\nMonoBehaviour:\n  target: {fileID: 99}\n"));
}

pub const ReviewKind = enum { scalar, structured, schema };

pub fn needsSemanticReview(arena: std.mem.Allocator, bytes: []const u8) Error!bool {
    return try reviewKind(arena, bytes) == .schema;
}

pub fn reviewKind(arena: std.mem.Allocator, bytes: []const u8) Error!ReviewKind {
    const parsed = try merge_planner.parseMergeSide(arena, bytes);
    try merge_validate.validateParsed(arena, parsed, "");
    var kind: ReviewKind = .scalar;
    for (parsed.documents) |document| {
        if (document.class_id == 1001 or containsCollection(document.body)) return .schema;
        // Even without a collection or script, nested values and references
        // can bind edits on separate lines into one decision.
        for (document.body.map) |entry| if (entry.value.* != .scalar) {
            kind = .structured;
            break;
        };
    }
    return kind;
}

fn containsCollection(node: *const model.Node) bool {
    return switch (node.*) {
        .seq => true,
        .map => |entries| for (entries) |entry| {
            if (std.mem.eql(u8, entry.key, "m_Script") or containsCollection(entry.value)) break true;
        } else false,
        .scalar, .ref => false,
    };
}

pub fn build(
    arena: std.mem.Allocator,
    base: []const u8,
    ours: []const u8,
    theirs: []const u8,
) Error!BuildResult {
    return buildWithContext(arena, base, ours, theirs, .{});
}

pub fn buildWithContext(arena: std.mem.Allocator, base: []const u8, ours: []const u8, theirs: []const u8, context: @import("merge_context.zig").Context) Error!BuildResult {
    return buildWithOptions(arena, base, ours, theirs, context, false);
}

pub fn buildForReview(
    arena: std.mem.Allocator,
    base: []const u8,
    ours: []const u8,
    theirs: []const u8,
    context: @import("merge_context.zig").Context,
) Error!BuildResult {
    return buildWithOptions(arena, base, ours, theirs, context, true);
}

fn buildWithOptions(
    arena: std.mem.Allocator,
    base: []const u8,
    ours: []const u8,
    theirs: []const u8,
    context: @import("merge_context.zig").Context,
    review: bool,
) Error!BuildResult {
    const ending = uniformLineEnding(ours);
    const parsed_base = try merge_planner.parseMergeSide(arena, try matchLineEnding(arena, base, ending));
    const parsed_ours = try merge_planner.parseMergeSide(arena, ours);
    const parsed_theirs = try merge_planner.parseMergeSide(arena, try matchLineEnding(arena, theirs, ending));
    if (ours.len != 0) {
        // A direct header can share the first line with the file signature.
        // Patches may replace or move the document, but not the signature.
        for ([_]source.ParsedFile{ parsed_base, parsed_ours, parsed_theirs }) |file| {
            if (file.document_spans.len == 0 or file.document_spans[0].whole.start != 0) continue;
            if (std.mem.startsWith(u8, file.bytes, source.bom)) file.document_spans[0].whole.start = source.bom.len;
        }
    }
    var plan = if (review)
        try merge_planner.buildSemanticForReview(arena, parsed_base, parsed_ours, parsed_theirs, context)
    else
        try merge_planner.buildSemanticWithContext(arena, parsed_base, parsed_ours, parsed_theirs, context);
    if (!std.mem.eql(u8, parsed_ours.bytes, parsed_theirs.bytes)) {
        try verifyCoverage(arena, parsed_base, parsed_theirs, context.base, context.theirs, context.require_script_schema, .incoming);
        // Unresolved inputs may need a manual repair before replay is possible.
        if (plan.unresolvedCount() == 0)
            try verifyCoverage(arena, parsed_base, parsed_ours, context.base, context.ours, context.require_script_schema, .local);
    }
    try verifyOursDocumentCoverage(&plan);
    const partial = try merge_apply.applyValidated(arena, &plan, null, null);
    return .{
        .plan = plan,
        .partial = partial,
    };
}

// Match the working file before parsing so that spans and replacement text
// always use the same offsets. Mixed endings and bare CRs stay byte-exact.
fn uniformLineEnding(bytes: []const u8) ?[]const u8 {
    const lf = std.mem.countScalar(u8, bytes, '\n');
    if (lf == 0) return null;
    const cr = std.mem.countScalar(u8, bytes, '\r');
    if (cr == 0) return "\n";
    if (cr == lf and std.mem.count(u8, bytes, "\r\n") == lf) return "\r\n";
    return null;
}

fn matchLineEnding(arena: std.mem.Allocator, bytes: []const u8, ending: ?[]const u8) ![]const u8 {
    const dest = ending orelse return bytes;
    const original = uniformLineEnding(bytes) orelse return bytes;
    if (std.mem.eql(u8, original, dest)) return bytes;
    return std.mem.replaceOwned(u8, arena, bytes, original, dest);
}

fn fileContent(bytes: []const u8) []const u8 {
    // A final terminator is optional. Additional blank lines, comments and
    // directives must still match the replay exactly.
    const body = std.mem.cutPrefix(u8, bytes, source.bom) orelse bytes;
    return std.mem.cutSuffix(u8, body, "\r\n") orelse std.mem.cutSuffix(u8, body, "\n") orelse body;
}

fn verifyCoverage(
    arena: std.mem.Allocator,
    base: source.ParsedFile,
    side: source.ParsedFile,
    base_context: @import("merge_context.zig").Snapshot,
    side_context: @import("merge_context.zig").Snapshot,
    require_script_schema: bool,
    mode: enum { local, incoming },
) Error!void {
    if (std.mem.eql(u8, base.bytes, side.bytes)) return;
    var replay = try merge_planner.buildSemanticWithContext(arena, base, base, side, .{
        .base = base_context,
        .ours = base_context,
        .theirs = side_context,
        .output = side_context,
        .require_script_schema = require_script_schema,
    });
    for (replay.operations) |*operation| {
        if (operation.collection != null and operation.resolution == .unresolved) operation.resolution = .{ .take = .theirs };
    }
    if (replay.unresolvedCount() != 0) return error.UnsupportedStructure;
    const replayed = try merge_apply.applyResolved(arena, &replay, false);
    if (std.mem.eql(u8, fileContent(replayed), fileContent(side.bytes))) return;
    // Incoming text has to be carried across by the patch. Local comments and
    // gaps already live in the destination, so compare actual document values.
    if (mode == .incoming) return error.UnsupportedStructure;
    const parsed = try merge_planner.parseMergeSide(arena, replayed);
    if (parsed.documents.len != side.documents.len) return error.UnsupportedStructure;
    const identity = @import("merge_identity.zig");
    const index = try identity.Index.init(arena, parsed);
    for (side.documents) |doc| {
        const other = index.document(identity.documentId(doc)) orelse return error.UnsupportedStructure;
        if (doc.stripped != other.stripped or
            !std.mem.eql(u8, doc.type_name, other.type_name) or !model.Node.eql(doc.body, other.body)) return error.UnsupportedStructure;
    }
}

fn verifyOursDocumentCoverage(plan: *const MergePlan) Error!void {
    for (plan.operations) |*operation| {
        switch (operation.kind) {
            .document, .component, .game_object => {},
            else => continue,
        }
        const ours = operation.values.ours orelse continue;
        const selected = switch (operation.resolution) {
            .unresolved => continue,
            .remove => null,
            .take => |side| operation.values.get(side),
            .custom => return error.InvalidMerge,
        };
        if (selected) |value| {
            if (std.mem.eql(u8, ours.bytes, value.bytes)) continue;
        }
        const base = operation.values.base orelse return error.UnsupportedStructure;
        if (!std.mem.eql(u8, ours.bytes, base.bytes)) return error.UnsupportedStructure;
    }
}

pub fn resolve(
    arena: std.mem.Allocator,
    plan: *MergePlan,
    operation_id: OperationId,
    resolution: Resolution,
) Error!void {
    const operation = merge_model.operationById(plan, operation_id) orelse
        return error.InvalidResolution;
    const atomic = merge_model.atomicById(plan, operation.atomic_id) orelse
        return error.InvalidResolution;
    var stored_resolution = resolution;
    var component_custom: ?ComponentCustom = null;
    var document_custom: ?OperationId = null;
    switch (resolution) {
        .unresolved => return error.InvalidResolution,
        .take => |side| if (side == .base or (operation.values.get(side) == null and operation.group == null))
            return error.InvalidResolution,
        .custom => |value| {
            if (operation.group != null) return error.InvalidResolution;
            if (atomic.kind == .component and
                (operation.kind == .sequence_membership or operation.kind == .component))
            {
                component_custom = try validateComponentCustom(arena, plan, operation, atomic, value);
            } else if (atomic.kind == .game_object and operation.kind == .game_object) {
                document_custom = operation.id;
                _ = try validateCustomDocument(arena, plan, operation, customKeepSide(operation), value);
            } else if (operation.collection == null) {
                if (atomic.operation_ids.len != 1 or !supportsCustomResolution(plan, operation_id)) return error.InvalidResolution;
                _ = try merge_apply.parseCustomValue(arena, value);
            }
            stored_resolution = .{ .custom = try arena.dupe(u8, value) };
        },
        .remove => {},
    }
    const previous = try arena.alloc(merge_model.Resolution, atomic.operation_ids.len);
    for (atomic.operation_ids, previous) |id, *old_resolution| {
        const member = merge_model.operationById(plan, id) orelse return error.InvalidResolution;
        if (member.atomic_id != atomic.id) return error.InvalidResolution;
        old_resolution.* = member.resolution;
    }
    // A failed edit must leave the previous choice intact for every member.
    errdefer for (atomic.operation_ids, previous) |id, old_resolution| {
        merge_model.operationById(plan, id).?.resolution = old_resolution;
    };
    const keep_side = customKeepSide(operation);
    for (atomic.operation_ids) |id| {
        const member = merge_model.operationById(plan, id).?;
        // A sparse override can be absent on the chosen side. Remove only
        // the missing member, not the entire group.
        if (stored_resolution == .take and member.group != null and member.values.get(stored_resolution.take) == null) {
            member.resolution = .remove;
        } else if (component_custom) |custom| {
            if (member.id == custom.membership_id) {
                member.resolution = .{ .take = custom.membership_side };
            } else if (member.id == custom.document_id) {
                member.resolution = stored_resolution;
            } else {
                return error.InvalidResolution;
            }
        } else if (document_custom) |custom_id| {
            if (member.id == custom_id) {
                member.resolution = stored_resolution;
            } else if (member.values.get(keep_side) != null) {
                member.resolution = .{ .take = keep_side };
            } else {
                member.resolution = .remove;
            }
        } else {
            member.resolution = stored_resolution;
        }
    }
    // A valid local choice may still need another choice to restore a reference.
    // Check cross-document constraints only when the complete result is available.
    if (operation.collection) |reference| try @import("merge_binding.zig").validateSelection(arena, plan, reference);
}

const ComponentCustom = struct {
    membership_id: OperationId,
    document_id: OperationId,
    membership_side: Side,
};

fn validateComponentCustom(
    arena: std.mem.Allocator,
    plan: *const MergePlan,
    operation: *const Operation,
    atomic: *const merge_model.AtomicOperation,
    value: []const u8,
) Error!ComponentCustom {
    var membership: ?*const Operation = null;
    var document: ?*const Operation = null;
    for (atomic.operation_ids) |member_id| {
        const member = merge_model.operationByIdConst(plan, member_id) orelse
            return error.InvalidResolution;
        switch (member.kind) {
            .sequence_membership => {
                if (membership != null) return error.InvalidResolution;
                membership = member;
            },
            .component => {
                if (document != null) return error.InvalidResolution;
                document = member;
            },
            else => return error.InvalidResolution,
        }
    }
    const membership_operation = membership orelse return error.InvalidResolution;
    const document_operation = document orelse return error.InvalidResolution;
    if (atomic.operation_ids.len != 2) return error.InvalidResolution;
    if (operation.id != membership_operation.id and operation.id != document_operation.id)
        return error.InvalidResolution;
    const membership_side = componentMembershipSide(membership_operation);
    if (membership_operation.values.get(membership_side) == null or
        document_operation.values.get(membership_side) == null)
        return error.InvalidResolution;
    const custom_document = try validateCustomDocument(arena, plan, document_operation, membership_side, value);
    const owner = custom_document.body.get("m_GameObject") orelse
        return error.InvalidResolution;
    if (owner.* != .ref or owner.ref.guid != null or
        owner.ref.file_id != membership_operation.identity.document.file_id)
        return error.InvalidResolution;

    return .{
        .membership_id = membership_operation.id,
        .document_id = document_operation.id,
        .membership_side = membership_side,
    };
}

fn validateCustomDocument(arena: std.mem.Allocator, plan: *const MergePlan, operation: *const Operation, side: Side, value: []const u8) Error!model.Document {
    const selected = componentDocument(plan, operation, side) orelse return error.InvalidResolution;
    const parsed = merge_planner.parseMergeSide(arena, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResolution,
    };
    if (parsed.documents.len != 1) return error.InvalidResolution;
    const custom = parsed.documents[0];
    if (custom.class_id != selected.class_id or custom.file_id != selected.file_id or
        !std.mem.eql(u8, custom.type_name, selected.type_name) or custom.stripped != selected.stripped)
        return error.InvalidResolution;
    return custom;
}

fn componentDocument(
    plan: *const MergePlan,
    operation: *const Operation,
    side: Side,
) ?*const model.Document {
    const id = operation.identity.document;
    for (plan.file(side).documents) |*document| {
        if (document.class_id == id.class_id and document.file_id == id.file_id) return document;
    }
    return null;
}

fn customKeepSide(operation: *const Operation) Side {
    if (operation.values.theirs != null) return .theirs;
    if (operation.values.ours != null) return .ours;
    return .base;
}

fn componentMembershipSide(operation: *const Operation) Side {
    switch (operation.resolution) {
        .take => |side| if (operation.values.get(side) != null) return side,
        else => {},
    }
    if (operation.values.ours != null) return .ours;
    if (operation.values.theirs != null) return .theirs;
    return .base;
}

pub const CollectionConflict = struct { reason: @import("merge_value.zig").Reason, both_orders: bool };
pub fn collectionConflict(plan: *const MergePlan, operation_id: OperationId) ?CollectionConflict {
    const operation = merge_model.operationByIdConst(plan, operation_id) orelse return null;
    const ref = operation.collection orelse return null;
    const collection = plan.collections[ref.binding];
    const conflict = collection.plan.conflicts[ref.conflict];
    return .{ .reason = conflict.reason, .both_orders = offersBothOrders(collection.plan, conflict) };
}
fn offersBothOrders(plan: @import("merge_value.zig").Plan, conflict: @import("merge_value.zig").Conflict) bool {
    if (conflict.reason != .insertion_order) return false;
    if (plan.input.schema) |schema| return schema.kind != .dictionary;
    return switch (@import("merge_dictionary.zig").detect(conflict.nodes.base, conflict.nodes.ours, conflict.nodes.theirs)) {
        .shape => false,
        else => true,
    };
}
pub fn combinedCollectionValue(arena: std.mem.Allocator, plan: *const MergePlan, operation_id: OperationId, order: @import("merge_value.zig").Order) Error![]const u8 {
    const operation = merge_model.operationByIdConst(plan, operation_id) orelse return error.InvalidResolution;
    const ref = operation.collection orelse return error.InvalidResolution;
    const collection = plan.collections[ref.binding].plan;
    const conflict = collection.conflicts[ref.conflict];
    if (!offersBothOrders(collection, conflict)) return error.InvalidResolution;
    const combined = @import("merge_value.zig").combined(arena, conflict, order) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResolution,
    };
    return @import("merge_yaml.zig").flow(arena, combined) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResolution,
    };
}
pub fn supportsCustomResolution(plan: *const MergePlan, operation_id: OperationId) bool {
    const operation = merge_model.operationByIdConst(plan, operation_id) orelse return false;
    if (operation.group != null) return false;
    if (operation.collection != null) return true;
    const atomic = for (plan.atomic_operations) |*candidate| {
        if (candidate.id == operation.atomic_id) break candidate;
    } else return false;
    if (atomic.kind == .component and
        (operation.kind == .sequence_membership or operation.kind == .component))
        return true;
    if (atomic.kind == .game_object and operation.kind == .game_object) return true;
    return (operation.kind == .field or (operation.kind == .prefab_override and operation.item_path != null)) and
        supportsCustomValue(operation) and (plan.review or wasConflict(operation));
}

fn supportsCustomValue(operation: *const Operation) bool {
    inline for (.{ operation.values.base, operation.values.ours, operation.values.theirs }) |value| {
        if (value) |present| {
            const node = present.node orelse return false;
            if (node.* != .scalar and node.* != .ref) return false;
        }
    }
    return true;
}

fn wasConflict(operation: *const Operation) bool {
    return !equalOptionalValues(operation.values.ours, operation.values.base) and
        !equalOptionalValues(operation.values.theirs, operation.values.base) and
        !equalOptionalValues(operation.values.ours, operation.values.theirs);
}

fn equalOptionalValues(a: ?SideValue, b: ?SideValue) bool {
    if (a == null or b == null) return a == null and b == null;
    const a_node = a.?.node orelse return false;
    const b_node = b.?.node orelse return false;
    return model.Node.eql(a_node, b_node);
}

// The destination, not a temporary Git input name, determines whether a
// multi-root hierarchy is a valid scene or an invalid prefab.
pub fn finishForPath(arena: std.mem.Allocator, plan: *const MergePlan, path: []const u8) Error![]const u8 {
    return merge_apply.applyValidated(arena, plan, path, null);
}

pub fn diagnoseResult(arena: std.mem.Allocator, plan: *const MergePlan, path: []const u8) std.mem.Allocator.Error!?validation.Diagnostic {
    var diagnostic: validation.Diagnostic = .{};
    _ = merge_apply.applyValidated(arena, plan, path, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return diagnostic,
    };
    return null;
}

pub fn finish(arena: std.mem.Allocator, plan: *const MergePlan) Error![]const u8 {
    return finishForPath(arena, plan, "");
}

test "review collection group previews automatic fields and accepts whole item edits" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  values: ";
    var built = try buildForReview(
        arena,
        prefix ++ "[{left: 1, right: 1}]\n",
        prefix ++ "[{left: 2, right: 1}]\n",
        prefix ++ "[{left: 3, right: 4}]\n",
        .{},
    );

    try testing.expect(built.plan.review);
    try testing.expectEqualStrings(
        prefix ++ "[{left: 2, right: 4}]\n",
        built.partial,
    );
    const group = &built.plan.operations[0];
    try testing.expect(group.review != null);
    try testing.expectEqual(@as(usize, 1), group.review.?.required_paths.len);
    try testing.expectEqual(@as(usize, 1), group.review.?.required_paths[0].len);
    try testing.expectEqualStrings("left", group.review.?.required_paths[0][0].key);
    try testing.expect(group.values.base.?.node.?.* == .map);
    try testing.expect(group.values.ours.?.node.?.* == .map);
    try testing.expect(group.values.theirs.?.node.?.* == .map);
    try testing.expect(group.review.?.preview.?.node.?.* == .map);

    try resolve(arena, &built.plan, group.id, .{ .take = .ours });
    try testing.expectEqualStrings(
        prefix ++ "[{left: 2, right: 1}]\n",
        try finish(arena, &built.plan),
    );

    var custom = try buildForReview(
        arena,
        prefix ++ "[{left: 1, right: 1}]\n",
        prefix ++ "[{left: 2, right: 1}]\n",
        prefix ++ "[{left: 3, right: 4}]\n",
        .{},
    );
    try resolve(arena, &custom.plan, custom.plan.operations[0].id, .{ .custom = "{left: 2, right: 5}" });
    try testing.expectEqualStrings(
        prefix ++ "[{left: 2, right: 5}]\n",
        try finish(arena, &custom.plan),
    );
}

test "review collection groups keep item identity across an independent insertion" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  values: ";
    const base = prefix ++ "[{name: anchor, left: 1, right: 1}, {name: target, left: 1, right: 1}]\n";
    const ours = prefix ++ "[{name: anchor, left: 1, right: 1}, {name: target, left: 2, right: 1}]\n";
    const theirs = prefix ++ "[{name: inserted, left: 9, right: 9}, {name: anchor, left: 1, right: 1}, {name: target, left: 3, right: 4}]\n";
    var built = try buildForReview(arena, base, ours, theirs, .{});

    var target_operation: ?*Operation = null;
    for (built.plan.operations) |*operation| {
        if (operation.review != null) {
            target_operation = operation;
            break;
        }
    }
    const operation = target_operation orelse return error.TestExpectedEqual;
    try testing.expectEqualStrings("[1]", operation.item_path.?);
    try testing.expectEqualStrings(
        "{name: target, left: 2, right: 4}",
        operation.review.?.preview.?.bytes,
    );

    try resolve(arena, &built.plan, operation.id, .{ .custom = "{name: target, left: 2, right: 5}" });
    try testing.expectEqualStrings(
        prefix ++ "[{name: inserted, left: 9, right: 9}, {name: anchor, left: 1, right: 1}, {name: target, left: 2, right: 5}]\n",
        try finish(arena, &built.plan),
    );
}

test "review collection groups keep item identity after an independent deletion" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  values: ";
    const base = prefix ++ "[{name: removed, left: 8, right: 8}, {name: anchor, left: 1, right: 1}, {name: target, left: 1, right: 1}]\n";
    const ours = prefix ++ "[{name: removed, left: 8, right: 8}, {name: anchor, left: 1, right: 1}, {name: target, left: 2, right: 1}]\n";
    const theirs = prefix ++ "[{name: anchor, left: 1, right: 1}, {name: target, left: 3, right: 4}]\n";
    var built = try buildForReview(arena, base, ours, theirs, .{});

    var target_operation: ?*Operation = null;
    for (built.plan.operations) |*operation| {
        if (operation.review != null) {
            target_operation = operation;
            break;
        }
    }
    const operation = target_operation orelse return error.TestExpectedEqual;
    try testing.expectEqualStrings("[2]", operation.item_path.?);
    try resolve(arena, &built.plan, operation.id, .{ .custom = "{name: target, left: 2, right: 5}" });
    try testing.expectEqualStrings(
        prefix ++ "[{name: anchor, left: 1, right: 1}, {name: target, left: 2, right: 5}]\n",
        try finish(arena, &built.plan),
    );
}

test "review required paths preserve literal map keys" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  values: ";
    const built = try buildForReview(
        arena,
        prefix ++ "[{left: 1, 'literal.a[0]': 1}]\n",
        prefix ++ "[{left: 2, 'literal.a[0]': 2}]\n",
        prefix ++ "[{left: 3, 'literal.a[0]': 4}]\n",
        .{},
    );
    const operation = for (built.plan.operations) |*candidate| {
        if (candidate.review != null) break candidate;
    } else return error.TestExpectedEqual;
    // The quotes belong to the YAML token. Dots and brackets belong to one key.
    var found_literal = false;
    for (operation.review.?.required_paths) |path| {
        if (path.len == 1 and path[0] == .key and std.mem.eql(u8, path[0].key, "literal.a[0]")) found_literal = true;
    }
    try testing.expect(found_literal);
}

test "review keyed collection exposes the original item map" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  values: ";
    const base = prefix ++ "[{key: a, value: 1}, {key: b, value: 1}]\n";
    const ours = prefix ++ "[{key: a, value: 2}, {key: b, value: 1}]\n";
    const theirs = prefix ++ "[{key: a, value: 3}, {key: b, value: 4}]\n";
    var built = try buildForReview(arena, base, ours, theirs, .{});
    const operation = for (built.plan.operations) |*candidate| {
        if (candidate.review != null) break candidate;
    } else return error.TestExpectedEqual;
    try testing.expectEqual(@as(usize, 2), built.plan.operations.len);
    try testing.expectEqual(@as(usize, 1), for (built.plan.operations) |candidate| {
        if (candidate.review != null and candidate.review.?.required_paths.len == 0) break @as(usize, 1);
    } else 0);
    try testing.expectEqualStrings("[a]", operation.item_path.?);
    try testing.expectEqual(@as(usize, 1), operation.review.?.required_paths.len);
    try testing.expectEqual(@as(usize, 0), operation.review.?.required_paths[0].len);
    try testing.expectEqualStrings("{key: a, value: 2}", operation.review.?.preview.?.bytes);
    // Duplicate keys would make the independent edit to b ambiguous.
    try testing.expectError(error.InvalidResolution, resolve(arena, &built.plan, operation.id, .{ .custom = "{key: b, value: 5}" }));
    try testing.expectEqual(@as(usize, 1), built.plan.unresolvedCount());
    try resolve(arena, &built.plan, operation.id, .{ .custom = "{key: a, value: 5}" });
    try testing.expectEqualStrings(
        prefix ++ "[{key: a, value: 5}, {key: b, value: 4}]\n",
        try finish(arena, &built.plan),
    );
}

test "review automatic matched items retain item metadata" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  values: ";
    var built = try buildForReview(
        arena,
        prefix ++ "[{left: 1, right: 1}]\n",
        prefix ++ "[{left: 2, right: 1}]\n",
        prefix ++ "[{left: 1, right: 4}]\n",
        .{},
    );
    try testing.expectEqual(@as(usize, 1), built.plan.operations.len);
    const operation = &built.plan.operations[0];
    try testing.expectEqualStrings("[0]", operation.item_path.?);
    try testing.expect(operation.review != null);
    try testing.expectEqual(@as(usize, 0), operation.review.?.required_paths.len);
    try testing.expectEqualStrings("{left: 2, right: 4}", operation.review.?.preview.?.bytes);
    try resolve(arena, &built.plan, operation.id, .{ .custom = "{left: 2, right: 5}" });
    try testing.expectEqualStrings(prefix ++ "[{left: 2, right: 5}]\n", try finish(arena, &built.plan));
}

test "review exposes an automatic collection change as a resolved operation" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  values: ";
    const base = prefix ++ "[{name: anchor}]\n";
    const ours = base;
    const theirs = prefix ++ "[{name: anchor}, {name: inserted}]\n";
    var built = try buildForReview(arena, base, ours, theirs, .{});
    try testing.expectEqual(@as(usize, 1), built.plan.operations.len);
    const operation = &built.plan.operations[0];
    try testing.expect(operation.review == null);
    try testing.expect(operation.resolution == .custom);
    try testing.expectEqualStrings(theirs, try finish(arena, &built.plan));
    try resolve(arena, &built.plan, operation.id, .{ .take = .ours });
    try testing.expectEqualStrings(ours, try finish(arena, &built.plan));
}

test "review keeps a collection deletion while resolving an unrelated conflict" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  count: ";
    const values = "  values: [1, 2]\n";
    const base = prefix ++ "1\n" ++ values;
    const kept = prefix ++ "2\n" ++ values;
    const deleted = prefix ++ "3\n";
    // Choosing count from the branch that still has values must not restore that field.
    for ([_]Side{ .ours, .theirs }) |keep_side| {
        const ours = if (keep_side == .ours) kept else deleted;
        const theirs = if (keep_side == .theirs) kept else deleted;
        var built = try buildForReview(arena, base, ours, theirs, .{});
        try testing.expectEqual(@as(usize, 1), built.plan.unresolvedCount());
        const count = for (built.plan.operations) |op| {
            if (std.mem.eql(u8, op.property_path, "count")) break op.id;
        } else return error.MissingConflict;
        try resolve(arena, &built.plan, count, .{ .take = keep_side });
        try testing.expectEqualStrings(prefix ++ "2\n", try finish(arena, &built.plan));
    }
}

test "review automatic parallel dictionary stays collection scoped" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix =
        "--- !u!114 &1\nMonoBehaviour:\n" ++
        "  m_Script: {fileID: 11500000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n" ++
        "  values: ";
    const context = try collectionTestContext(.{ .path = "values", .kind = .dictionary }, arena);
    var built = try buildForReview(
        arena,
        prefix ++ "{m_Keys: [a], m_Values: [1]}\n",
        prefix ++ "{m_Keys: [a], m_Values: [1]}\n",
        prefix ++ "{m_Keys: [a, b], m_Values: [1, 2]}\n",
        context,
    );
    try testing.expectEqual(@as(usize, 1), built.plan.operations.len);
    const operation = &built.plan.operations[0];
    try testing.expect(operation.review == null);
    try testing.expect(operation.item_path == null);
    try testing.expect(operation.values.ours.?.node.?.* == .map);
    try testing.expectEqualStrings(prefix ++ "{m_Keys: [a, b], m_Values: [1, 2]}\n", try finish(arena, &built.plan));
}

test {
    _ = merge_apply;
    _ = merge_validate;
}

test "partial merge holds all members of an unresolved atomic operation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = "--- !u!114 &1\nMonoBehaviour:\n  first: 1\n  second: 1\n";
    const ours = "--- !u!114 &1\nMonoBehaviour:\n  first: 1\n  second: 2\n";
    const theirs = "--- !u!114 &1\nMonoBehaviour:\n  first: 3\n  second: 3\n";
    var built = try build(arena, base, ours, theirs);
    const operation_ids = try arena.dupe(OperationId, &.{ 0, 1 });
    built.plan.operations[1].atomic_id = 0;
    built.plan.atomic_operations[0].operation_ids = operation_ids;
    built.plan.atomic_operations = built.plan.atomic_operations[0..1];

    const partial = try merge_apply.applyResolved(arena, &built.plan, false);

    try std.testing.expectEqualStrings(ours, partial);
}

test "custom value inserts a field that is absent from ours" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = "--- !u!114 &1\nMonoBehaviour:\n  m_Value: 1\n";
    const ours = "--- !u!114 &1\nMonoBehaviour:\n";
    const theirs = "--- !u!114 &1\nMonoBehaviour:\n  m_Value: 2\n";
    var built = try build(arena, base, ours, theirs);

    try resolve(arena, &built.plan, 0, .{ .custom = "3" });
    const result = try finish(arena, &built.plan);

    try std.testing.expectEqualStrings(
        "--- !u!114 &1\nMonoBehaviour:\n  m_Value: 3\n",
        result,
    );
}

test "empty scalar stays present for take and custom resolutions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = "--- !u!114 &1\nMonoBehaviour:\n  m_Value: {x: 1}\n";
    const ours = "--- !u!114 &1\nMonoBehaviour:\n  m_Value: {x: 2}\n";
    const theirs = "--- !u!114 &1\nMonoBehaviour:\n  m_Value: {x: }\n";

    var taken = try build(arena, base, ours, theirs);
    try resolve(arena, &taken.plan, 0, .{ .take = .theirs });
    try std.testing.expectEqualStrings(theirs, try finish(arena, &taken.plan));

    var custom = try build(arena, base, ours, theirs);
    try resolve(arena, &custom.plan, 0, .{ .custom = "" });
    try std.testing.expectEqualStrings(theirs, try finish(arena, &custom.plan));
}

test "merge facade: rejects deletion of changed Ours document bytes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base =
        "--- !u!114 &1\n" ++
        "MonoBehaviour:\n" ++
        "  # Base comment.\n" ++
        "  m_Value: 1\n";
    const ours =
        "--- !u!114 &1\n" ++
        "MonoBehaviour:\n" ++
        "  # Ours comment.\n" ++
        "  m_Value: 1\n";

    // The deletion operation covers this document, so it must account for its Ours bytes.
    try testing.expectError(error.UnsupportedStructure, build(arena, base, ours, ""));
}

test "merge facade: keeps Ours bytes for equal document additions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ours =
        "--- !u!114 &1\n" ++
        "MonoBehaviour:\n" ++
        "  # Ours comment.\n" ++
        "  m_Value: 1\n";
    const theirs =
        "--- !u!114 &1\n" ++
        "MonoBehaviour:\n" ++
        "  # Theirs comment.\n" ++
        "  m_Value: 1\n";

    var built = try build(arena, "", ours, theirs);
    try testing.expectEqual(@as(usize, 0), built.plan.unresolvedCount());
    try testing.expectEqualStrings(ours, built.partial);
    try testing.expectEqualStrings(ours, try finish(arena, &built.plan));
}

test "map container delete and edit resolves symmetrically" {
    const base =
        "--- !u!114 &1\n" ++
        "MonoBehaviour:\n" ++
        "  m_Config:\n" ++
        "    left: 1\n" ++
        "    right: 1\n" ++
        "  m_After: keep\n";
    const deleted =
        "--- !u!114 &1\n" ++
        "MonoBehaviour:\n" ++
        "  m_After: keep\n";
    const edited =
        "--- !u!114 &1\n" ++
        "MonoBehaviour:\n" ++
        "  m_Config:\n" ++
        "    left: 2\n" ++
        "    right: 1\n" ++
        "  m_After: keep\n";

    inline for (.{
        .{ .ours = deleted, .theirs = edited },
        .{ .ours = edited, .theirs = deleted },
    }) |case| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var take_deleted = try build(arena, base, case.ours, case.theirs);
        try std.testing.expectEqual(@as(usize, 1), take_deleted.plan.unresolvedCount());
        const operation = &take_deleted.plan.operations[0];
        try std.testing.expectEqualStrings("m_Config", operation.property_path);
        try resolve(arena, &take_deleted.plan, operation.id, .remove);
        try std.testing.expectEqualStrings(deleted, try finish(arena, &take_deleted.plan));

        var take_edited = try build(arena, base, case.ours, case.theirs);
        const edited_operation = &take_edited.plan.operations[0];
        const edited_resolution: Resolution = if (edited_operation.values.ours != null)
            .{ .take = .ours }
        else
            .{ .take = .theirs };
        try resolve(arena, &take_edited.plan, edited_operation.id, edited_resolution);
        try std.testing.expectEqualStrings(edited, try finish(arena, &take_edited.plan));
    }
}

test "source replacement cannot inherit edits to the previous script or prefab" {
    const script = "--- !u!114 &1\nMonoBehaviour:\n  m_Script: ";
    const original = script ++ "{fileID: 1, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n";
    // Different types in the same assembly share a GUID but have distinct file IDs.
    const replacement = script ++ "{fileID: 2, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n";
    const instance = "--- !u!1001 &1\nPrefabInstance:\n  m_Modification:\n    m_Modifications:";
    const old_source = "  m_SourcePrefab: {fileID: 100100000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n";
    const new_source = "  m_SourcePrefab: {fileID: 100100000, guid: bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb, type: 3}\n";
    const override = "\n    - target: {fileID: 400000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n" ++
        "      propertyPath: m_LocalPosition.x\n      value: 7\n      objectReference: {fileID: 0}\n";

    inline for (.{
        .{ original, replacement, original ++ "  oldOnlyBonus: 80\n" },
        .{ instance ++ " []\n" ++ old_source, instance ++ " []\n" ++ new_source, instance ++ override ++ old_source },
    }) |inputs| {
        var memory = std.heap.ArenaAllocator.init(testing.allocator);
        defer memory.deinit();
        const arena = memory.allocator();
        const base, const replaced, const edited = inputs;
        inline for (.{ .{ replaced, edited }, .{ edited, replaced } }) |sides| {
            const ours, const theirs = sides;
            var built = try buildForReview(arena, base, ours, theirs, .{});
            try testing.expectEqual(@as(usize, 1), built.plan.unresolvedCount());
            try testing.expectEqual(@as(usize, 1), built.plan.operations.len);
            try testing.expectEqual(merge_model.OperationKind.document, built.plan.operations[0].kind);
            // A choice must not leave even a single automatic child patch from the other source.
            try resolve(arena, &built.plan, 0, .{ .take = .ours });
            try testing.expectEqualStrings(ours, try finish(arena, &built.plan));
            try resolve(arena, &built.plan, 0, .{ .take = .theirs });
            try testing.expectEqualStrings(theirs, try finish(arena, &built.plan));
        }

        // Independent changes elsewhere in the file are still safe to combine.
        const before = "--- !u!21 &2\nMaterial:\n  m_Name: Blue\n";
        const after = "--- !u!21 &2\nMaterial:\n  m_Name: Green\n";
        const clean = try build(arena, base ++ before, base ++ after, replaced ++ before);
        try testing.expectEqualStrings(replaced ++ after, try finish(arena, &clean.plan));
    }
}

test "component additions keep their source position before another owner or SceneRoots" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const first = @embedFile("testdata/merge/component-add/base.prefab");
    const first_added = @embedFile("testdata/merge/component-add/theirs.prefab");
    const second = "--- !u!1 &2\nGameObject:\n  m_Component:\n  - component: {fileID: 5}\n";
    const transform = "--- !u!4 &5\nTransform:\n  m_GameObject: {fileID: 2}\n  m_Children: []\n  m_Father: {fileID: 0}\n";
    const second_added = second ++ "  - component: {fileID: 50}\n" ++ transform ++ "--- !u!50 &50\nRigidbody2D:\n  m_GameObject: {fileID: 2}\n";
    const roots = "--- !u!1660057539 &9223372036854775807\nSceneRoots:\n  m_Roots:\n  - {fileID: 4}\n  - {fileID: 5}\n";
    const base = first ++ second ++ transform ++ roots;
    const a = first_added ++ second ++ transform ++ roots;
    const b = first ++ second_added ++ roots;
    // Unity serializes components next to their owner. Appending them at EOF
    // breaks byte-for-byte replay even when no two edits share an owner.
    for ([_][]const u8{ a, b }, [_][]const u8{ b, a }) |ours, theirs| {
        const built = try build(arena, base, ours, theirs);
        try testing.expectEqualStrings(first_added ++ second_added ++ roots, try finishForPath(arena, &built.plan, "Owners.unity"));
    }
}

test "component document custom resolution keeps its owner membership" {
    const support = @import("merge_test_support.zig");
    const fixture = comptime support.load("component-delete-edit", true);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var built = try build(arena, fixture.base, fixture.ours, fixture.theirs);
    const atomic = support.findAtomicByKind(&built.plan, .component).?;
    const membership = merge_model.operationById(&built.plan, atomic.operation_ids[0]).?;
    const component = for (atomic.operation_ids) |operation_id| {
        const candidate = merge_model.operationById(&built.plan, operation_id).?;
        if (candidate.kind == .component) break candidate;
    } else return error.TestUnexpectedResult;
    const corrected = "--- !u!54 &54\n" ++
        "Rigidbody:\n" ++
        "  m_GameObject: {fileID: 1}\n" ++
        "  m_Mass: 3";
    const expected = try std.mem.replaceOwned(u8, arena, fixture.expected, "m_Mass: 2\n", "m_Mass: 3\n");

    try testing.expectEqual(merge_model.OperationKind.sequence_membership, membership.kind);
    try testing.expect(supportsCustomResolution(&built.plan, membership.id));
    try testing.expect(supportsCustomResolution(&built.plan, component.id));
    try resolve(arena, &built.plan, component.id, .{ .custom = corrected });
    try testing.expectEqualStrings(expected, try finish(arena, &built.plan));

    // The last line has no newline, but the insertion is *before* SceneRoots.
    // Inferring the prefix from EOF would introduce a stray blank line here.
    const roots = "--- !u!1660057539 &9223372036854775807\nSceneRoots:\n  m_Roots:\n  - {fileID: 4}";
    var scene = try build(arena, fixture.base ++ roots, fixture.ours ++ roots, fixture.theirs ++ roots);
    const body = support.findOperationByKind(&scene.plan, .component).?;
    try resolve(arena, &scene.plan, body.id, .{ .custom = corrected });
    try testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ expected, roots }), try finishForPath(arena, &scene.plan, "Owner.unity"));
}

test "component document custom resolution can be edited again and reversed" {
    const support = @import("merge_test_support.zig");
    const fixture = support.load("component-delete-edit", true);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var built = try build(arena, fixture.base, fixture.ours, fixture.theirs);
    const atomic = support.findAtomicByKind(&built.plan, .component).?;
    const membership = merge_model.operationById(&built.plan, atomic.operation_ids[0]).?;
    const corrected_three =
        "--- !u!54 &54\n" ++
        "Rigidbody:\n" ++
        "  m_GameObject: {fileID: 1}\n" ++
        "  m_Mass: 3\n";
    const corrected_four =
        "--- !u!54 &54\n" ++
        "Rigidbody:\n" ++
        "  m_GameObject: {fileID: 1}\n" ++
        "  m_Mass: 4\n";

    try resolve(arena, &built.plan, membership.id, .{ .custom = corrected_three });
    try testing.expect(std.mem.indexOf(u8, try finish(arena, &built.plan), "m_Mass: 3") != null);
    try resolve(arena, &built.plan, membership.id, .{ .custom = corrected_four });
    try testing.expect(std.mem.indexOf(u8, try finish(arena, &built.plan), "m_Mass: 4") != null);
    try resolve(arena, &built.plan, membership.id, .{ .take = .theirs });
    try testing.expectEqualStrings(fixture.theirs, try finish(arena, &built.plan));
    try resolve(arena, &built.plan, membership.id, .remove);
    try testing.expectEqualStrings(fixture.ours, try finish(arena, &built.plan));
}

test "collection public resolves local insertion orders and abort restores ours" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  values: ";
    var built = try build(arena, prefix ++ "[a, b]\n", prefix ++ "[x, a, b]\n", prefix ++ "[y, a, b, z]\n");
    try testing.expectEqual(@as(usize, 1), built.plan.unresolvedCount());
    try testing.expectEqualStrings(prefix ++ "[x, a, b]\n", built.partial);
    const id = built.plan.operations[0].id;
    try testing.expect(supportsCustomResolution(&built.plan, id));
    try testing.expect(collectionConflict(&built.plan, id).?.both_orders);
    try resolve(arena, &built.plan, id, .{ .custom = try combinedCollectionValue(arena, &built.plan, id, .ours_first) });
    try testing.expectEqualStrings(prefix ++ "[x, y, a, b, z]\n", try finish(arena, &built.plan));
    built.plan.operations[0].resolution = .unresolved;
    try testing.expectEqualStrings(prefix ++ "[x, a, b]\n", try merge_apply.applyResolved(arena, &built.plan, false));
    try resolve(arena, &built.plan, id, .{ .custom = try combinedCollectionValue(arena, &built.plan, id, .theirs_first) });
    try testing.expectEqualStrings(prefix ++ "[y, x, a, b, z]\n", try finish(arena, &built.plan));
}

test "collection public accepts pasted block YAML without changing surrounding source" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\r\nMonoBehaviour:\r\n  values:\r\n  - A\r\n";
    const suffix = "  after: keep # comment\r\n";
    var built = try build(arena, prefix ++ suffix, prefix ++ "  - Ours\r\n" ++ suffix, prefix ++ "  - Theirs\r\n" ++ suffix);

    // A pasted block replaces only the conflicting interval and retains the file's CRLF layout.
    try resolve(arena, &built.plan, built.plan.operations[0].id, .{ .custom = "  - One\n  - Two\n" });
    try testing.expectEqualStrings(prefix ++ "  - One\r\n  - Two\r\n" ++ suffix, try finish(arena, &built.plan));
}

test "collection public accepts line breaks while editing a flow value" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  values: ";
    var built = try build(arena, prefix ++ "[A]\n", prefix ++ "[A, Ours]\n", prefix ++ "[A, Theirs]\n");
    // Existing previews use flow YAML, so adding a line break must keep the same collection shape.
    try resolve(arena, &built.plan, built.plan.operations[0].id, .{ .custom = "[\n  One,\n  {name: \"two words\", count: 2}\n]\n" });
    try testing.expectEqualStrings(prefix ++ "[A, One, {name: two words, count: 2}]\n", try finish(arena, &built.plan));
    // Apostrophes inside a plain scalar do not open a quoted YAML token.
    try resolve(arena, &built.plan, built.plan.operations[0].id, .{ .custom = "[O'Reilly,\n 'Two',\n \"#Three\"]" });
    try testing.expectEqualStrings(prefix ++ "[A, O'Reilly, Two, \"#Three\"]\n", try finish(arena, &built.plan));
}

test "collection public item field conflict retains independent changes" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  values: ";
    var built = try build(arena, prefix ++ "[{left: 1, right: 1}]\n", prefix ++ "[{left: 2, right: 1}]\n", prefix ++ "[{left: 3, right: 4}]\n");
    try testing.expectEqual(@as(usize, 1), built.plan.unresolvedCount());
    try testing.expectEqualStrings("[0].left", built.plan.operations[0].item_path.?);
    try resolve(arena, &built.plan, built.plan.operations[0].id, .{ .take = .ours });
    try testing.expectEqualStrings(prefix ++ "[{left: 2, right: 4}]\n", try finish(arena, &built.plan));
}

fn collectionTestContext(field: @import("merge_context.zig").Field, arena: std.mem.Allocator) !@import("merge_context.zig").Context {
    const ctx = @import("merge_context.zig");
    const fields = try arena.dupe(ctx.Field, &.{field});
    const scripts = try arena.dupe(ctx.Script, &.{.{ .guid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .fields = fields }});
    const snapshot: ctx.Snapshot = .{ .scripts = scripts };
    return .{ .base = snapshot, .ours = snapshot, .theirs = snapshot, .output = snapshot };
}

test "collection public key value arrays keep block YAML after taking one side" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix =
        "--- !u!114 &1\n" ++
        "MonoBehaviour:\n" ++
        "  m_Script: {fileID: 11500000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n" ++
        "  m_Stats:\n";
    const base = prefix ++
        "  - key: Goblin\n" ++
        "    value: 1\n";
    const ours = prefix ++
        "  - key: Goblin\n" ++
        "    value: 2\n" ++
        "  - key: Dragon\n" ++
        "    value: 9\n";
    const theirs = prefix ++
        "  - key: Goblin\n" ++
        "    value: 3\n" ++
        "  - key: Slime\n" ++
        "    value: 2\n";
    var merged = try build(arena, base, ours, theirs);
    try testing.expectEqual(@as(usize, 1), merged.plan.unresolvedCount());
    try resolve(arena, &merged.plan, merged.plan.operations[0].id, .{ .take = .theirs });
    // Independent keys must keep their source pair layout. A reconstructed flow map
    // is not the same YAML Unity wrote for the chosen side.
    try testing.expectEqualStrings(
        prefix ++
            "  - key: Goblin\n" ++
            "    value: 3\n" ++
            "  - key: Dragon\n" ++
            "    value: 9\n" ++
            "  - key: Slime\n" ++
            "    value: 2\n",
        try finish(arena, &merged.plan),
    );
}

test "collection public key value arrays accept a custom scalar pair value" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  m_Stats:\n";
    var merged = try build(
        arena,
        prefix ++ "  - key: Goblin\n    value: 1\n",
        prefix ++ "  - key: Goblin\n    value: 2\n  - key: Dragon\n    value: 9\n",
        prefix ++ "  - key: Goblin\n    value: 3\n  - key: Slime\n    value: 2\n",
    );
    // Semantic Result edits send the Value cell, not a reconstructed pair. That
    // scalar must still keep Goblin's key and the independent Dragon / Slime items.
    try resolve(arena, &merged.plan, merged.plan.operations[0].id, .{ .custom = "4" });
    try testing.expectEqualStrings(
        prefix ++ "  - key: Goblin\n    value: 4\n  - key: Dragon\n    value: 9\n  - key: Slime\n    value: 2\n",
        try finish(arena, &merged.plan),
    );
}

test "collection public key value arrays merge by key without a schema" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  m_Script: {fileID: 11500000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n  values: ";
    const base = prefix ++ "[]\n";
    const ours = prefix ++ "[{key: a, value: 1}]\n";
    const theirs = prefix ++ "[{key: b, value: 2}]\n";
    var unknown = try build(arena, base, ours, theirs);
    try testing.expectEqual(@as(usize, 0), unknown.plan.unresolvedCount());
    try testing.expectEqualStrings(prefix ++ "[{key: a, value: 1}, {key: b, value: 2}]\n", unknown.partial);
    const ordered_context = try collectionTestContext(.{ .path = "values", .kind = .ordered }, arena);
    var ordered = try buildWithContext(arena, base, ours, theirs, ordered_context);
    try testing.expect(collectionConflict(&ordered.plan, ordered.plan.operations[0].id).?.both_orders);

    // Git's driver can have no revision identities during native replay. It
    // must preserve an explicit choice rather than infer the script field type.
    var strict = try buildWithContext(arena, base, ours, theirs, .{ .require_script_schema = true });
    try testing.expectEqual(@as(usize, 1), strict.plan.unresolvedCount());
    try testing.expectEqual(@import("merge_value.zig").Reason.context_required, collectionConflict(&strict.plan, strict.plan.operations[0].id).?.reason);
    // Taking one unchanged source side needs no inferred collection semantics.
    var one_side = try buildWithContext(arena, base, ours, base, .{ .require_script_schema = true });
    try testing.expectEqual(@as(usize, 0), one_side.plan.unresolvedCount());
    try testing.expectEqualStrings(ours, try finish(arena, &one_side.plan));
}

test "collection public dictionary reorder conflict does not offer both orders" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  m_Stats:\n";
    var merged = try build(
        arena,
        prefix ++ "  - key: a\n    value: 1\n  - key: b\n    value: 2\n  - key: c\n    value: 3\n",
        prefix ++ "  - key: c\n    value: 3\n  - key: b\n    value: 2\n  - key: a\n    value: 1\n",
        prefix ++ "  - key: b\n    value: 2\n  - key: a\n    value: 1\n  - key: c\n    value: 3\n",
    );
    try testing.expectEqual(@as(usize, 1), merged.plan.unresolvedCount());
    const conflict = collectionConflict(&merged.plan, merged.plan.operations[0].id).?;
    // Concatenating pair sequences would duplicate keys. Dictionaries only
    // accept one side's order, unlike ordered arrays.
    try testing.expectEqual(@import("merge_value.zig").Reason.insertion_order, conflict.reason);
    try testing.expect(!conflict.both_orders);
}

test "collection public keyed delete/edit can take theirs after ours emptied the list" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  m_Stats:\n";
    const ours = "--- !u!114 &1\nMonoBehaviour:\n  m_Stats: []\n";
    const theirs = prefix ++ "  - key: Goblin\n    value: 2\n";
    var built = try build(
        arena,
        prefix ++ "  - key: Goblin\n    value: 1\n",
        ours,
        theirs,
    );
    try testing.expectEqual(@as(usize, 1), built.plan.unresolvedCount());
    try resolve(arena, &built.plan, built.plan.operations[0].id, .{ .take = .theirs });
    try testing.expectEqualStrings(theirs, try finish(arena, &built.plan));
}

test "collection public packed integer insertion order still offers both orders" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const context = try collectionTestContext(.{ .path = "values", .kind = .int32_array }, arena);
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  m_Script: {fileID: 11500000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n  values: ";
    var built = try buildWithContext(arena, prefix ++ "01000000\n", prefix ++ "0100000002000000\n", prefix ++ "0100000003000000\n", context);
    // Packed int[] uses the same Both sides insertion-order choice as ordered arrays.
    try testing.expect(collectionConflict(&built.plan, built.plan.operations[0].id).?.both_orders);
}

test "collection public missing array type evidence stays editable" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const ctx = @import("merge_context.zig");
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  m_Script: {fileID: 11500000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n  values: ";
    const known = try collectionTestContext(.{ .path = "values", .kind = .ordered }, arena);
    // Missing revision evidence must keep a manual choice available instead of
    // applying a type inferred from only the remaining scripts.
    const cases = [_]ctx.Context{
        .{ .base = known.base, .ours = known.ours, .theirs = .{} },
        .{ .base = known.base, .ours = known.ours, .theirs = known.theirs, .output = .{ .revision = "known-output", .scripts = &.{} } },
    };
    for (cases) |context| {
        var built = try buildWithContext(arena, prefix ++ "[]\n", prefix ++ "[a]\n", prefix ++ "[b]\n", context);
        try testing.expectEqual(@as(usize, 1), built.plan.unresolvedCount());
        try testing.expectEqual(@import("merge_value.zig").Reason.context_required, collectionConflict(&built.plan, built.plan.operations[0].id).?.reason);
        try resolve(arena, &built.plan, built.plan.operations[0].id, .{ .custom = "[a, b]" });
        try testing.expectEqualStrings(prefix ++ "[a, b]\n", try finish(arena, &built.plan));
    }
}

test "collection public malformed packed encoding needs valid typed repair" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const context = try collectionTestContext(.{ .path = "values", .kind = .int32_array }, arena);
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  m_Script: {fileID: 11500000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n  values: ";
    var built = try buildWithContext(arena, prefix ++ "01000000\n", prefix ++ "broken\n", prefix ++ "02000000\n", context);
    const id = built.plan.operations[0].id;
    try resolve(arena, &built.plan, id, .{ .custom = "[1, -1]" });
    try testing.expectEqualStrings(prefix ++ "01000000ffffffff\n", try finish(arena, &built.plan));
}

test "collection public deleted field supports explicit array repair" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n";
    var built = try build(arena, prefix ++ "  values: [a]\n  after: keep\n", prefix ++ "  after: keep\n", prefix ++ "  values: [b]\n  after: keep\n");
    const id = built.plan.operations[0].id;
    try testing.expect(supportsCustomResolution(&built.plan, id));
    try resolve(arena, &built.plan, id, .{ .custom = "[a, b]" });
    try testing.expectEqualStrings(prefix ++ "  values: [a, b]\n  after: keep\n", try finish(arena, &built.plan));
}

test "collection public whole selected sequence retains its exact source entry" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n";
    const base = prefix ++ "  values:\n  - a\n";
    const theirs = prefix ++ "  values: # new header\n  - a\n  - b\n";
    var built = try build(arena, base, base, theirs);
    try testing.expectEqualStrings(theirs, try finish(arena, &built.plan));
}

test "collection public conflicting comments are explicit and take preserves selected bytes" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  values:\n";
    const ours = prefix ++ "  - a # ours\n";
    const theirs = prefix ++ "  - a # theirs\n";
    var built = try build(arena, prefix ++ "  - a # base\n", ours, theirs);
    try testing.expectEqual(@as(usize, 1), built.plan.unresolvedCount());
    try testing.expectEqualStrings(ours, built.partial);
    try resolve(arena, &built.plan, built.plan.operations[0].id, .{ .take = .theirs });
    try testing.expectEqualStrings(theirs, try finish(arena, &built.plan));
}

test "collection public schema change permits an explicit selected scalar side" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const before = try collectionTestContext(.{ .path = "values", .kind = .ordered }, arena);
    const after = try collectionTestContext(.{ .path = "values", .kind = .int32_array }, arena);
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  m_Script: {fileID: 11500000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n  values: ";
    const theirs = prefix ++ "01000000i\n";
    var built = try buildWithContext(arena, prefix ++ "[a]\n", prefix ++ "[b]\n", theirs, .{ .base = before.base, .ours = before.ours, .theirs = after.theirs, .output = after.output });
    const id = built.plan.operations[0].id;
    try testing.expectEqual(@import("merge_value.zig").Reason.context_required, collectionConflict(&built.plan, id).?.reason);
    try resolve(arena, &built.plan, id, .{ .take = .theirs });
    try testing.expectEqualStrings(theirs, try finish(arena, &built.plan));
}

test "parallel dictionary reorder cannot redirect a value edit" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  m_Script: {fileID: 11500000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n  Stats:\n    m_Keys:\n";
    // Equal initial values make a reorder invisible to an independent array merge.
    const base = prefix ++ "    - HP\n    - MP\n    m_Values:\n    - Normal\n    - Normal\n";
    const ours = prefix ++ "    - MP\n    - HP\n    m_Values:\n    - Normal\n    - Normal\n";
    const theirs = prefix ++ "    - HP\n    - MP\n    m_Values:\n    - High\n    - Normal\n";
    var strict = try buildWithContext(arena, base, ours, theirs, .{ .require_script_schema = true });
    try testing.expectEqual(@as(usize, 1), strict.plan.unresolvedCount());
    try testing.expectEqualStrings("Stats", strict.plan.operations[0].property_path);
    try resolve(arena, &strict.plan, strict.plan.operations[0].id, .{ .take = .theirs });
    try testing.expectEqualStrings(theirs, try finish(arena, &strict.plan));

    const typed = try collectionTestContext(.{ .path = "Stats", .kind = .dictionary }, arena);
    for ([_]@import("merge_context.zig").Context{ .{}, typed }) |context| {
        const merged = try buildWithContext(arena, base, ours, theirs, context);
        const parsed = try merge_planner.parseMergeSide(arena, try finish(arena, &merged.plan));
        const stats = parsed.documents[0].body.get("Stats").?;
        try testing.expectEqualStrings("MP", stats.get("m_Keys").?.seq[0].scalar);
        try testing.expectEqualStrings("Normal", stats.get("m_Values").?.seq[0].scalar);
        try testing.expectEqualStrings("HP", stats.get("m_Keys").?.seq[1].scalar);
        try testing.expectEqualStrings("High", stats.get("m_Values").?.seq[1].scalar);
    }
}

test "document-level parallel fields reject independent edits to the same dictionary" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  m_Keys: ";
    const base = prefix ++ "[HP, MP]\n  m_Values: [Normal, Normal]\n";
    const ours = prefix ++ "[MP, HP]\n  m_Values: [Normal, Normal]\n";
    const theirs = prefix ++ "[HP, MP]\n  m_Values: [High, Normal]\n";
    // A document body has no parent entry span to replace as a keyed collection.
    try testing.expectError(error.UnsupportedStructure, build(arena, base, ours, theirs));
    const unrelated = try build(arena, base, ours, base ++ "  version: 2\n");
    try testing.expectEqualStrings(ours ++ "  version: 2\n", try finish(arena, &unrelated.plan));
}

test "joint deletions preserve the last block mapping rather than emitting YAML null" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const head = "--- !u!21 &21\r\nMaterial:\r\n  m_Name: Sample\r\n  stringTagMap:";
    const comment = " # keep\r\n";
    const a = "    RenderType: Opaque\r\n";
    const b = "    Queue: Geometry\r\n";
    const tail = "  m_ShaderKeywords:\r\n";
    const base = head ++ comment ++ a ++ b ++ tail;
    const ours = head ++ comment ++ a ++ tail;
    const theirs = head ++ comment ++ b ++ tail;
    // The explicit mapping must survive without turning the adjacent blank scalar into a map.
    inline for (.{ .{ ours, theirs }, .{ theirs, ours } }) |sides| {
        const built = try build(arena, base, sides[0], sides[1]);
        try testing.expectEqualStrings(head ++ " {}" ++ comment ++ tail, try finish(arena, &built.plan));
    }

    // An insertion can share the removed entry's boundary without emptying the map.
    const added = "    Custom: Hello\r\n";
    const retained = try build(arena, base, ours, head ++ comment ++ b ++ added ++ tail);
    try testing.expectEqualStrings(head ++ comment ++ added ++ tail, try finish(arena, &retained.plan));
}

test "the last field in a nested mapping may be removed by a collection binding" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const parent = "--- !u!114 &1\nMonoBehaviour:\n  stats:\n    config:";
    const a = "      values: [1, 2]\n";
    const b = "      score: 4\n";
    // Collection removals are materialized after ordinary fields, including in review mode.
    const built = try buildForReview(arena, parent ++ "\n" ++ a ++ b, parent ++ "\n" ++ a, parent ++ "\n" ++ b, .{});
    try testing.expectEqualStrings(parent ++ " {}\n", try finish(arena, &built.plan));
}

test "transform rotation and inspector hint resolve together without combining axes" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = @embedFile("testdata/merge/component-add/base.prefab");
    const base = prefix ++ "  m_LocalRotation: {x: 0, y: 0, z: 0, w: 1}\n  m_LocalEulerAnglesHint: {x: 0, y: 0, z: 0}\n";
    const ours = prefix ++ "  m_LocalRotation: {x: 0.7071068, y: 0, z: 0, w: 0.7071068}\n  m_LocalEulerAnglesHint: {x: 90, y: 0, z: 0}\n";
    const theirs = prefix ++ "  m_LocalRotation: {x: 0, y: 0.7071068, z: 0, w: 0.7071068}\n  m_LocalEulerAnglesHint: {x: 0, y: 90, z: 0}\n";
    // The two rotations share w. Independent axis decisions would produce a non-unit quaternion.
    var built = try build(arena, base, ours, theirs);
    try testing.expectError(error.InvalidResolution, finish(arena, &built.plan));
    try resolve(arena, &built.plan, built.plan.operations[0].id, .{ .take = .theirs });
    try testing.expectEqualStrings(theirs, try finishForPath(arena, &built.plan, "Object.prefab"));
    try resolve(arena, &built.plan, built.plan.operations[0].id, .{ .take = .ours });
    try testing.expectEqualStrings(ours, try finish(arena, &built.plan));
    var one_side = try build(arena, base, base, theirs);
    try testing.expectEqualStrings(theirs, try finish(arena, &one_side.plan));
}

test "sparse rotation overrides keep the chosen axes and changes to other targets" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!1001 &1\nPrefabInstance:\n  m_Modification:\n    m_Modifications:";
    const x = "    - target: {fileID: 4, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n      propertyPath: m_LocalRotation.x\n      value: 1\n      objectReference: {fileID: 0}\n";
    const y = "    - target: {fileID: 4, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n      propertyPath: m_LocalRotation.y\n      value: 1\n      objectReference: {fileID: 0}\n";
    const other = "    - target: {fileID: 8, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n      propertyPath: m_LocalRotation.x\n      value: 1\n      objectReference: {fileID: 0}\n";
    const suffix = "  m_SourcePrefab: {fileID: 100100000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n";
    // Unity may omit zero axes entirely. Choosing a side must remove only the opposing axis.
    var built = try buildForReview(arena, prefix ++ " []\n" ++ suffix, prefix ++ "\n" ++ x ++ other ++ suffix, prefix ++ "\n" ++ y ++ suffix, .{});
    const id = for (built.plan.operations) |op| {
        if (op.resolution == .unresolved) break op.id;
    } else return error.TestUnexpectedResult;
    try resolve(arena, &built.plan, id, .{ .take = .theirs });
    const result = try finish(arena, &built.plan);
    try testing.expect(std.mem.indexOf(u8, result, x) == null);
    try testing.expect(std.mem.indexOf(u8, result, y) != null);
    try testing.expect(std.mem.indexOf(u8, result, other) != null);
}

test "a compound field is a single choice regardless of its name or component type" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    // Unity serializes both quaternions and Vector4 fields this way. The driver
    // cannot prove that the four components are independent without type data.
    const joint = "--- !u!153 &1\nConfigurableJoint:\n  m_TargetRotation: ";
    const script = "--- !u!114 &2\nMonoBehaviour:\n  spawn: ";
    const base = "{x: 0, y: 0, z: 0, w: 1}\n";
    const x = "{x: 0.70710677, y: 0, z: 0, w: 0.70710677}\n";
    const y = "{x: 0, y: 0.70710677, z: 0, w: 0.70710677}\n";
    var built = try build(arena, joint ++ base ++ script ++ base, joint ++ x ++ script ++ y, joint ++ y ++ script ++ x);
    try testing.expectEqual(2, built.plan.unresolvedCount());
    try testing.expectError(error.InvalidResolution, finish(arena, &built.plan));
    try resolve(arena, &built.plan, built.plan.operations[0].id, .{ .take = .theirs });
    try resolve(arena, &built.plan, built.plan.operations[1].id, .{ .take = .ours });
    try testing.expectEqualStrings(joint ++ y ++ script ++ y, try finish(arena, &built.plan));
}

test "unknown compound fields require a choice but an independent edit survives" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    // Two different keys do not establish that the resulting interval makes sense.
    const prefix = "--- !u!114 &2\nMonoBehaviour:\n  interval:\n";
    const base = prefix ++ "    start: 0\n    end: 100\n  count: 1\n";
    const ours = prefix ++ "    start: 50\n    end: 100\n  count: 2\n";
    const theirs = prefix ++ "    start: 0\n    end: 10\n  count: 1\n";
    var built = try buildForReview(arena, base, ours, theirs, .{});
    try testing.expectEqual(1, built.plan.unresolvedCount());
    try resolve(arena, &built.plan, built.plan.operations[0].id, .{ .take = .theirs });
    try testing.expectEqualStrings(prefix ++ "    start: 0\n    end: 10\n  count: 2\n", try finish(arena, &built.plan));
    const one_side = try build(arena, base, base, theirs);
    try testing.expectEqualStrings(theirs, try finish(arena, &one_side.plan));
}

test "collection items cannot synthesize a rotation from two branches" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    // An array anchor identifies the item, not the meaning of its axes.
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  rotations: [";
    const base = prefix ++ "{x: 0, y: 0, z: 0, w: 1}]\n";
    const ours = prefix ++ "{x: 1, y: 0, z: 0, w: 0}]\n";
    const theirs = prefix ++ "{x: 0, y: 1, z: 0, w: 0}]\n";
    var built = try build(arena, base, ours, theirs);
    try testing.expectEqual(1, built.plan.unresolvedCount());
    try resolve(arena, &built.plan, built.plan.operations[0].id, .{ .take = .theirs });
    try testing.expectEqualStrings(theirs, try finish(arena, &built.plan));
}

test "sparse axes on the same prefab target stay scoped to their full property path" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!1001 &1\nPrefabInstance:\n  m_Modification:\n    m_Modifications:";
    const entry = "\n    - target: {fileID: 7, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n      propertyPath: poses.Array.data";
    const value = "\n      value: 1\n      objectReference: {fileID: 0}";
    const x = entry ++ "[0].aim.x" ++ value;
    const y = entry ++ "[0].aim.y" ++ value;
    const other = entry ++ "[1].aim.x" ++ value;
    const suffix = "\n  m_SourcePrefab: {fileID: 100100000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n";
    // The other array item has the same field name but represents another rotation.
    var built = try buildForReview(arena, prefix ++ " []" ++ suffix, prefix ++ x ++ other ++ suffix, prefix ++ y ++ suffix, .{});
    try testing.expectEqual(1, built.plan.unresolvedCount());
    const id = for (built.plan.operations) |op| {
        if (op.resolution == .unresolved) break op.id;
    } else return error.TestUnexpectedResult;
    try resolve(arena, &built.plan, id, .{ .take = .theirs });
    const result = try finish(arena, &built.plan);
    try testing.expect(std.mem.indexOf(u8, result, x) == null);
    try testing.expect(std.mem.indexOf(u8, result, y) != null);
    try testing.expect(std.mem.indexOf(u8, result, other) != null);
}

test "camera edits require one choice only when their combination would change on import" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!20 &1\nCamera:\n  near clip plane: ";
    const base = prefix ++ "0.3\n  far clip plane: 1000\n";
    const ours = prefix ++ "50\n  far clip plane: 1000\n";
    const theirs = prefix ++ "0.3\n  far clip plane: 10\n";
    // Import would overwrite the selected far plane with 50.01 despite a clean YAML merge.
    var built = try build(arena, base, ours, theirs);
    try testing.expectEqual(1, built.plan.unresolvedCount());
    try testing.expectEqualStrings(ours, built.partial);
    try resolve(arena, &built.plan, built.plan.operations[0].id, .{ .take = .theirs });
    try testing.expectEqualStrings(theirs, try finishForPath(arena, &built.plan, "Camera.asset"));
    const compatible = try build(arena, base, theirs, prefix ++ "2\n  far clip plane: 1000\n");
    try testing.expectEqualStrings(prefix ++ "2\n  far clip plane: 10\n", try finish(arena, &compatible.plan));
}

test "all final results reject dangling references, even without a destination path" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  target: ";
    var built = try build(arena, prefix ++ "{fileID: 0}\n", prefix ++ "{fileID: 1}\n", prefix ++ "{fileID: 0, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n");
    // A different choice may restore the target, so validation belongs at completion.
    try resolve(arena, &built.plan, 0, .{ .custom = "{fileID: 99}" });
    try testing.expectError(error.InvalidMerge, finish(arena, &built.plan));
    try testing.expectError(error.InvalidMerge, finishForPath(arena, &built.plan, "Object.asset"));
    try resolve(arena, &built.plan, 0, .{ .take = .ours });
    try testing.expectEqualStrings(prefix ++ "{fileID: 1}\n", try finish(arena, &built.plan));
}

test "a change to a managed reference ID or type cannot inherit edits to the old payload" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const host = "--- !u!114 &1\nMonoBehaviour:\n  entry: {rid: ";
    const registry = "}\n  references:\n    version: 2\n    RefIds:\n    - rid: ";
    const original = host ++ "42" ++ registry ++ "42\n";
    const red = "      type: {class: Red, ns: N, asm: Project}\n";
    const blue = "      type: {class: Blue, ns: N, asm: Project}\n";
    const payload = "      data: {damage: 4}\n";
    const base = original ++ red ++ payload;
    const edited = original ++ red ++ "      data: {damage: 8}\n";
    // Both branches are internally valid. Checking only for dangling links misses a wrong recipient.
    const replacements = [_][]const u8{ original ++ blue ++ payload, host ++ "99" ++ registry ++ "99\n" ++ red ++ payload };
    for (replacements) |replacement| {
        var result = try build(arena, base, replacement, edited);
        try testing.expectEqual(@as(usize, 1), result.plan.unresolvedCount());
        try resolve(arena, &result.plan, 0, .{ .take = .ours });
        try testing.expectEqualStrings(replacement, try finish(arena, &result.plan));
        try resolve(arena, &result.plan, 0, .{ .take = .theirs });
        try testing.expectEqualStrings(edited, try finish(arena, &result.plan));
        const reversed = try buildForReview(arena, base, edited, replacement, .{});
        try testing.expectEqual(@as(usize, 1), reversed.plan.unresolvedCount());
    }
}

test "a managed reference follows its dictionary key when the registry type changes" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const head = "--- !u!114 &1\nMonoBehaviour:\n  items:\n";
    const registry = "  references:\n    version: 2\n    RefIds:\n    - rid: 0\n";
    const red = registry ++ "      type: {class: Red, ns: N, asm: Game}\n";
    const blue = registry ++ "      type: {class: Blue, ns: N, asm: Game}\n";
    const initial = head ++ "    m_Keys: [a, b]\n    m_Values: [{rid: 0}, {rid: -2}]\n";
    const moved = head ++ "    m_Keys: [b, a]\n    m_Values: [{rid: 0}, {rid: -2}]\n";
    const reordered = head ++ "    m_Keys: [b, a]\n    m_Values: [{rid: -2}, {rid: 0}]\n";
    // b acquired a link to Red, so choosing Blue requires reviewing the links too.
    const conflict = try build(arena, initial ++ red, initial ++ blue, moved ++ red);
    try testing.expectEqual(@as(usize, 1), conflict.plan.unresolvedCount());
    const independent = try build(arena, initial ++ red, reordered ++ red, initial ++ blue);
    try testing.expectEqualStrings(reordered ++ blue, try finish(arena, &independent.plan));
}

test "a new managed link cannot bind to a replacement type with the same ID" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const head = "--- !u!114 &1\nMonoBehaviour:\n  links: ";
    const registry = "\n  references:\n    version: 2\n    RefIds:\n    - rid: 0\n";
    const old = "      type: {class: Red, ns: N, asm: Game}\n";
    const new = "      type: {class: Blue, ns: N, asm: Game}\n";
    const original = head ++ "[{rid: 0}, {rid: -2}]" ++ registry;
    const alias = head ++ "[{rid: 0}, {rid: 0}]" ++ registry ++ old;
    // The ID exists on both branches, so a missing-target check alone would pass.
    const forward = try build(arena, original ++ old, original ++ new, alias);
    const reverse = try buildForReview(arena, original ++ old, alias, original ++ new, .{});
    try testing.expectEqual(@as(usize, 1), forward.plan.unresolvedCount());
    try testing.expectEqual(@as(usize, 1), reverse.plan.unresolvedCount());
    const independent = try build(arena, original ++ old, original ++ new, original ++ old ++ "  score: 1\n");
    try testing.expectEqualStrings(original ++ new ++ "  score: 1\n", try finish(arena, &independent.plan));
}

test "a replacement at EOF cannot swallow a sibling in the destination" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!114 &1\r\nMonoBehaviour:\r\n";
    const base = header ++ "  bounds: {x: 0, y: 0} # old\r\n";
    const added = "  added: 9\r\n";
    // The parser would accept a joined line because everything after the hash is a comment.
    const changed = header ++ "  bounds: {x: 1, y: 0} # new";
    const result = try build(arena, base, base ++ added, changed);
    try testing.expectEqualStrings(changed ++ "\r\n" ++ added, try finish(arena, &result.plan));
    const reversed = try build(arena, base, changed, base ++ added);
    try testing.expectEqualStrings(changed ++ "\r\n" ++ added, try finish(arena, &reversed.plan));
}

test "a prepended key stays before the edited entry on either side" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  data: ";
    const base = prefix ++ "[{key: a, value: 1}]\n";
    const added = prefix ++ "[{key: x, value: 3}, {key: a, value: 1}]\n";
    const edited = prefix ++ "[{key: a, value: 2}]\n";
    const expected = prefix ++ "[{key: x, value: 3}, {key: a, value: 2}]\n";
    // Git can supply either branch as Ours without changing the insertion point.
    const forward = try build(arena, base, edited, added);
    try testing.expectEqualStrings(expected, try finish(arena, &forward.plan));
    const reverse = try build(arena, base, added, edited);
    try testing.expectEqualStrings(expected, try finish(arena, &reverse.plan));
}

test "resolving a parallel dictionary deletion keeps the following value with its key" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  data: ";
    const base = prefix ++ "{m_Keys: [a, b], m_Values: [1, 2]}\n";
    const removed = prefix ++ "{m_Keys: [b], m_Values: [2]}\n";
    const edited = prefix ++ "{m_Keys: [a, b], m_Values: [3, 4]}\n";
    var result = try buildForReview(arena, base, removed, edited, .{});
    // The change to b must survive either decision about a.
    try testing.expectEqual(@as(usize, 1), result.plan.unresolvedCount());
    try resolve(arena, &result.plan, 0, .remove);
    try testing.expectEqualStrings(prefix ++ "{m_Keys: [b], m_Values: [4]}\n", try finish(arena, &result.plan));
    try resolve(arena, &result.plan, 0, .{ .take = .theirs });
    try testing.expectEqualStrings(edited, try finish(arena, &result.plan));
}

test "blank Unity fields merge as scalars without consuming the next field or a comment" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const head = "--- !u!114 &1\nMonoBehaviour:\n  m_Name:";
    const base = head ++ " \n  independent: 0\n";
    const renamed = head ++ " Named\n  independent: 0\n";
    const edited = head ++ " \n  independent: 2\n";
    const expected = head ++ " Named\n  independent: 2\n";
    const named = try build(arena, base, edited, renamed);
    try testing.expectEqualStrings(expected, try finish(arena, &named.plan));
    const cleared = try build(arena, renamed, expected, base);
    try testing.expectEqualStrings(edited, try finish(arena, &cleared.plan));

    // With an empty token the only space also separates the comment from the key.
    const comment = " # keep\n";
    var manual = try build(arena, head ++ " Old" ++ comment, head ++ comment, head ++ " New" ++ comment);
    try resolve(arena, &manual.plan, 0, .{ .custom = "Chosen" });
    try testing.expectEqualStrings(head ++ " Chosen" ++ comment, try finish(arena, &manual.plan));
}

test "disjoint component moves retain both order constraints in either direction" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 2}\n";
    const a = "  - component: {fileID: 3}\n";
    const b = "  - component: {fileID: 4}\n";
    const c = "  - component: {fileID: 5}\n";
    const d = "  - component: {fileID: 6}\n";
    const components = "--- !u!4 &2\nTransform:\n  m_GameObject: {fileID: 1}\n  m_Children: []\n  m_Father: {fileID: 0}\n" ++
        "--- !u!114 &3\nMonoBehaviour:\n  m_GameObject: {fileID: 1}\n" ++
        "--- !u!114 &4\nMonoBehaviour:\n  m_GameObject: {fileID: 1}\n" ++
        "--- !u!114 &5\nMonoBehaviour:\n  m_GameObject: {fileID: 1}\n" ++
        "--- !u!114 &6\nMonoBehaviour:\n  m_GameObject: {fileID: 1}\n";
    const base = header ++ a ++ b ++ c ++ d ++ components;
    const first = header ++ b ++ a ++ c ++ d ++ components;
    const last = header ++ a ++ b ++ d ++ c ++ components;
    // Neither original sequence is the merged order, even though both are valid YAML.
    const expected = header ++ b ++ a ++ d ++ c ++ components;
    const forward = try build(arena, base, first, last);
    try testing.expectEqualStrings(expected, forward.partial);
    try testing.expectEqualStrings(expected, try finishForPath(arena, &forward.plan, "Actor.prefab"));
    const reverse = try buildForReview(arena, base, last, first, .{});
    try testing.expectEqualStrings(expected, try finish(arena, &reverse.plan));
}

test "a scalar at EOF preserves the selected line without joining the next document" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!114 &1\nMonoBehaviour:\n";
    const base = header ++ "  label: Old # label\n";
    const changed = header ++ "  label: # label";
    const added = "--- !u!114 &2\nMonoBehaviour:\n  score: 5\n";
    // Replaying the single edit must reproduce its missing final newline.
    try testing.expectEqualStrings(changed, (try build(arena, base, base, changed)).partial);
    const result = try build(arena, base, base ++ added, changed);
    try testing.expectEqualStrings(changed ++ "\n" ++ added, try finish(arena, &result.plan));
}

test "dictionary insertions at the same position keep a stable key order" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  items: ";
    const base = prefix ++ "[{key: z, value: 0}]\n";
    const a = prefix ++ "[{key: z, value: 0}, {key: a, value: 1}]\n";
    const b = prefix ++ "[{key: z, value: 0}, {key: b, value: 2}]\n";
    // Only the new keys tie. Their position after z must take precedence over key order.
    for ([_][]const u8{ a, b }, [_][]const u8{ b, a }) |ours, theirs| {
        const result = try build(arena, base, ours, theirs);
        const parsed = try merge_planner.parseMergeSide(arena, try finish(arena, &result.plan));
        const items = parsed.documents[0].body.get("items").?.seq;
        try testing.expectEqual(@as(usize, 3), items.len);
        try testing.expectEqualStrings("z", items[0].get("key").?.scalar);
        try testing.expectEqualStrings("a", items[1].get("key").?.scalar);
        try testing.expectEqualStrings("b", items[2].get("key").?.scalar);
    }
}

test "a shared dictionary insertion cannot silently move across its anchor" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  items: ";
    const base = prefix ++ "[{key: a, value: 1}]\n";
    const appended = prefix ++ "[{key: a, value: 1}, {key: x, value: 1}]\n";
    const prepended = prefix ++ "[{key: x, value: 1}, {key: a, value: 1}]\n";
    // Neither keeping the first branch nor concatenating both arrays is safe.
    var result = try build(arena, base, appended, prepended);
    try testing.expectEqual(@as(usize, 1), result.plan.unresolvedCount());
    try testing.expectError(error.InvalidResolution, combinedCollectionValue(arena, &result.plan, 0, .ours_first));
    try resolve(arena, &result.plan, 0, .{ .take = .theirs });
    try testing.expectEqualStrings(prepended, try finish(arena, &result.plan));
}

test "conflicting inline comments stay with the chosen scalar in either direction" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  label: ";
    const base = prefix ++ "'label #0'\n";
    const edited = prefix ++ "'label #1' # revised\n";
    const annotated = prefix ++ "'label #0' # note\n";
    // A comment-only edit still competes with a different comment on the new value.
    var result = try build(arena, base, annotated, edited);
    try testing.expectEqual(@as(usize, 1), result.plan.unresolvedCount());
    try resolve(arena, &result.plan, 0, .{ .take = .theirs });
    try testing.expectEqualStrings(edited, try finish(arena, &result.plan));
    var reverse = try buildForReview(arena, base, edited, annotated, .{});
    try testing.expectEqual(@as(usize, 1), reverse.plan.unresolvedCount());
    try resolve(arena, &reverse.plan, 0, .{ .take = .theirs });
    try testing.expectEqualStrings(annotated, try finish(arena, &reverse.plan));
}

test "two components inserted at the same position follow one stable order" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 2}\n";
    const transform = "--- !u!4 &2\nTransform:\n  m_GameObject: {fileID: 1}\n  m_Children: []\n  m_Father: {fileID: 0}\n";
    const light = "  - component: {fileID: 3}\n";
    const sphere = "  - component: {fileID: 4}\n";
    const a = header ++ light ++ transform ++ "--- !u!108 &3\nLight:\n  m_GameObject: {fileID: 1}\n";
    const b = header ++ sphere ++ transform ++ "--- !u!135 &4\nSphereCollider:\n  m_GameObject: {fileID: 1}\n";
    // Unity uses the membership list, not the order of YAML documents, for GetComponents.
    for ([_][]const u8{ a, b }, [_][]const u8{ b, a }) |ours, theirs| {
        const built = try build(arena, header ++ transform, ours, theirs);
        const result = try finishForPath(arena, &built.plan, "Actor.prefab");
        try testing.expect(std.mem.startsWith(u8, result, header ++ light ++ sphere));
    }
}

test "Unity import cannot silently raise the maximum sound distance" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!82 &1\nAudioSource:\n  MinDistance: ";
    const base = header ++ "1\n  MaxDistance: 500\n";
    const a = header ++ "50\n  MaxDistance: 500\n";
    const b = header ++ "1\n  MaxDistance: 10\n";
    // Unity 6000.5.6f1 read back 50 instead of the selected 10.
    for ([_][]const u8{ a, b }, [_][]const u8{ b, a }) |ours, theirs| {
        var built = try build(arena, base, ours, theirs);
        try testing.expectEqual(1, built.plan.unresolvedCount());
        try resolve(arena, &built.plan, built.plan.operations[0].id, .{ .take = .theirs });
        try testing.expectEqualStrings(theirs, try finish(arena, &built.plan));
    }
    const safe = try build(arena, base, header ++ "2\n  MaxDistance: 500\n", b);
    try testing.expectEqualStrings(header ++ "2\n  MaxDistance: 10\n", try finish(arena, &safe.plan));
}

test "separate joint limit maps cannot form an inverted range" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!153 &1\nConfigurableJoint:\n  m_LowAngularXLimit:\n    limit: ";
    const high = "\n    bounciness: 0\n  m_HighAngularXLimit:\n    limit: ";
    const base = header ++ "-50" ++ high ++ "50\n";
    const ours = header ++ "30" ++ high ++ "50\n";
    const theirs = header ++ "-50" ++ high ++ "-20\n";
    // The two limit maps have different keys, but Unity clamps the lower angle to the upper one.
    var built = try buildForReview(arena, base, ours, theirs, .{});
    try testing.expectEqual(1, built.plan.unresolvedCount());
    try resolve(arena, &built.plan, built.plan.operations[0].id, .{ .take = .theirs });
    try testing.expectEqualStrings(theirs, try finish(arena, &built.plan));
}

test "sparse distance overrides on one prefab target need a single choice" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!1001 &1\nPrefabInstance:\n  m_Modification:\n    m_Modifications:";
    const target = "\n    - target: {fileID: 7, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n      propertyPath: ";
    const suffix = "\n      objectReference: {fileID: 0}\n  m_SourcePrefab: {fileID: 100100000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n";
    const base = header ++ " []\n  m_SourcePrefab: {fileID: 100100000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n";
    const ours = header ++ target ++ "MinDistance\n      value: 50" ++ suffix;
    const theirs = header ++ target ++ "MaxDistance\n      value: 10" ++ suffix;
    // Neither side overrides both values. The other endpoint comes from the source prefab.
    var built = try buildForReview(arena, base, ours, theirs, .{});
    try testing.expectEqual(1, built.plan.unresolvedCount());
    const id = for (built.plan.operations) |op| {
        if (op.resolution == .unresolved) break op.id;
    } else return error.TestUnexpectedResult;
    try resolve(arena, &built.plan, id, .{ .take = .theirs });
    try testing.expectEqualStrings(theirs, try finish(arena, &built.plan));
}

test "a persistent listener cannot take its target and method from different branches" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    // An anchor identifies the listener, not a compatible method on the new receiver.
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  onAction:\n    m_PersistentCalls:\n      m_Calls:\n      - m_Target: {fileID: ";
    const suffix = "\n        m_Mode: 1\n--- !u!114 &2\nMonoBehaviour:\n  m_Enabled: 1\n";
    const base = prefix ++ "1}\n        m_MethodName: Original" ++ suffix;
    const target = prefix ++ "2}\n        m_MethodName: Original" ++ suffix;
    const method = prefix ++ "1}\n        m_MethodName: Changed" ++ suffix;
    var built = try build(arena, base, target, method);
    try testing.expectEqual(1, built.plan.unresolvedCount());
    try resolve(arena, &built.plan, built.plan.operations[0].id, .{ .take = .theirs });
    try testing.expectEqualStrings(method, try finish(arena, &built.plan));
}

test "scene overrides keep one listener together without reverting its neighbor" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!1001 &1\nPrefabInstance:\n  m_Modification:\n    m_Modifications:";
    const entry = "\n    - target: {fileID: 7, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n      propertyPath: onAction.m_PersistentCalls.m_Calls.Array.data";
    const method = entry ++ "[0].m_MethodName\n      value: Changed\n      objectReference: {fileID: 0}";
    const neighbor = entry ++ "[1].m_MethodName\n      value: Keep\n      objectReference: {fileID: 0}";
    const target = entry ++ "[0].m_Target\n      value: \n      objectReference: {fileID: 1}";
    const argument = entry ++ "[0].m_Arguments.m_IntArgument\n      value: 5\n      objectReference: {fileID: 0}";
    const suffix = "\n  m_SourcePrefab: {fileID: 100100000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n";
    // Unity silently skips a method absent from the selected receiver.
    var built = try buildForReview(arena, prefix ++ " []" ++ suffix, prefix ++ method ++ neighbor ++ suffix, prefix ++ target ++ argument ++ suffix, .{});
    try testing.expectEqual(1, built.plan.unresolvedCount());
    const id = for (built.plan.operations) |op| {
        if (op.resolution == .unresolved) break op.id;
    } else return error.TestUnexpectedResult;
    try resolve(arena, &built.plan, id, .{ .take = .theirs });
    const result = try finishForPath(arena, &built.plan, "Scene.unity");
    try testing.expect(std.mem.indexOf(u8, result, method) == null);
    try testing.expect(std.mem.indexOf(u8, result, neighbor) != null);
    try testing.expect(std.mem.indexOf(u8, result, target) != null);
    try testing.expect(std.mem.indexOf(u8, result, argument) != null);
}

test "a local link cannot acquire a different script at the same file ID" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!114 &1\nMonoBehaviour:\n  m_Script: {fileID: 11500000, guid: ";
    const host = ", type: 3}\n--- !u!114 &2\nMonoBehaviour:\n";
    const original = header ++ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++ host;
    const replacement = header ++ "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ++ host;
    const fields = "  choice: {fileID: 0}\n  name: Receiver\n  calls: [{m_Target: {fileID: 1}, m_MethodName: Original}]\n";
    const base = original ++ fields;
    const swap = replacement ++ fields;
    // A typed field becomes null on import. A listener can stop firing even if its file ID never changed.
    const link = original ++ "  choice: {fileID: 1}\n  name: Receiver\n  calls: [{m_Target: {fileID: 1}, m_MethodName: Original}]\n";
    const method = original ++ "  choice: {fileID: 0}\n  name: Receiver\n  calls: [{m_Target: {fileID: 1}, m_MethodName: Changed}]\n";
    try testing.expectError(error.InvalidMerge, build(arena, base, swap, link));
    try testing.expectError(error.InvalidMerge, build(arena, base, method, swap));
    const renamed = "  choice: {fileID: 0}\n  name: New\n  calls: [{m_Target: {fileID: 1}, m_MethodName: Original}]\n";
    const safe = try build(arena, base, swap, original ++ renamed);
    try testing.expectEqualStrings(replacement ++ renamed, try finish(arena, &safe.plan));
}

test "a local link requires compatible scripts at both ends" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!114 &1\nMonoBehaviour:\n  m_Script: {fileID: 11500000, guid: ";
    const host = ", type: 3}\n--- !u!114 &2\nMonoBehaviour:\n  m_Script: {fileID: 11500000, guid: ";
    const receiver = header ++ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++ host;
    const other = header ++ "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ++ host;
    const broad = "cccccccccccccccccccccccccccccccc, type: 3}\n";
    const narrow = "dddddddddddddddddddddddddddddddd, type: 3}\n";
    const link = "  choice: {fileID: 1}\n";
    // The new host accepts only Receiver, while the old one accepted any Component.
    const base = receiver ++ broad ++ link;
    try testing.expectError(error.InvalidMerge, build(arena, base, other ++ broad ++ link, receiver ++ narrow ++ link));
    const cleared = narrow ++ "  choice: {fileID: 0}\n";
    const independent = try build(arena, base, receiver ++ cleared, other ++ broad ++ link);
    try testing.expectEqualStrings(other ++ cleared, try finish(arena, &independent.plan));
}

test "saving a script choice rechecks the property that refers to it" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!114 &1\nMonoBehaviour:\n  m_Script: {fileID: 11500000, guid: ";
    const host = ", type: 3}\n--- !u!114 &2\nMonoBehaviour:\n  choice: {fileID: ";
    const base = header ++ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++ host ++ "0}\n";
    const ours = header ++ "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ++ host ++ "1}\n";
    const theirs = header ++ "cccccccccccccccccccccccccccccccc" ++ host ++ "0}\n";
    // The partial result is safe, but changing the selected script invalidates the automatic link.
    var built = try buildForReview(arena, base, ours, theirs, .{});
    const id = for (built.plan.operations) |op| {
        if (op.resolution == .unresolved) break op.id;
    } else return error.TestUnexpectedResult;
    try resolve(arena, &built.plan, id, .{ .take = .theirs });
    try testing.expectError(error.InvalidMerge, finish(arena, &built.plan));
    const diagnostic = (try diagnoseResult(arena, &built.plan, "Example.asset")) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(i64, 2), diagnostic.file_id.?);
    try testing.expectEqualStrings("choice", diagnostic.property_path);
    try testing.expectEqual(@as(i64, 1), diagnostic.related_id.?);
    try resolve(arena, &built.plan, id, .{ .take = .ours });
    try testing.expectEqualStrings(ours, try finish(arena, &built.plan));
}

test "scene overrides bind a method to the local script even when the target override did not change" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!1001 &1\nPrefabInstance:\n  m_Modification:\n    m_Modifications:";
    const entry = "\n    - target: {fileID: 7, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n      propertyPath: ";
    const listener = entry ++ "onAction.m_PersistentCalls.m_Calls.Array.data[0].";
    const target = listener ++ "m_Target\n      value: \n      objectReference: {fileID: 2}";
    const method = listener ++ "m_MethodName\n      value: Changed\n      objectReference: {fileID: 0}";
    const off = entry ++ "m_Enabled\n      value: 0\n      objectReference: {fileID: 0}";
    const suffix = "\n  m_SourcePrefab: {fileID: 100100000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n--- !u!114 &2\nMonoBehaviour:\n  m_Script: {fileID: 11500000, guid: ";
    const original = suffix ++ "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb, type: 3}\n";
    const replacement = suffix ++ "cccccccccccccccccccccccccccccccc, type: 3}\n";
    const base = prefix ++ target ++ original;
    const swap = prefix ++ target ++ replacement;
    // An override after the target can change its meaning. An unrelated override before it only changes its position.
    try testing.expectError(error.InvalidMerge, build(arena, base, swap, prefix ++ target ++ method ++ original));
    const safe = try build(arena, base, prefix ++ off ++ target ++ original, swap);
    try testing.expectEqualStrings(prefix ++ off ++ target ++ replacement, try finishForPath(arena, &safe.plan, "Local.unity"));
}

test "reordering a component does not bind a typed field to its replacement script" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = "--- !u!1 &1\nGameObject:\n  m_Component:\n  - component: {fileID: 4}\n";
    const first = "  - component: {fileID: 5}\n";
    const second = "  - component: {fileID: 6}\n";
    const components = "--- !u!4 &4\nTransform:\n  m_GameObject: {fileID: 1}\n  m_Father: {fileID: 0}\n  m_Children: []\n" ++
        "--- !u!65 &5\nBoxCollider:\n  m_GameObject: {fileID: 1}\n--- !u!114 &6\nMonoBehaviour:\n  m_GameObject: {fileID: 1}\n  m_Script: {fileID: 11500000, guid: ";
    const original = components ++ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n";
    const replacement = components ++ "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb, type: 3}\n";
    // The GameObject still owns the same component, just in a different slot.
    const result = try build(arena, root ++ first ++ second ++ original, root ++ second ++ first ++ original, root ++ first ++ second ++ replacement);
    try testing.expectEqualStrings(root ++ second ++ first ++ replacement, try finishForPath(arena, &result.plan, "Owner.prefab"));
}

test "a local reference inside a managed object follows its ID and type" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!114 &1\nMonoBehaviour:\n  m_Script: {fileID: 11500000, guid: ";
    const host = ", type: 3}\n--- !u!114 &2\nMonoBehaviour:\n  a: {rid: 0}\n  b: {rid: 1}\n  references:\n    version: 2\n    RefIds:\n";
    const original = header ++ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++ host;
    const replacement = header ++ "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ++ host;
    const a = "    - rid: 0\n      type: {class: Entry, ns: N, asm: Game}\n";
    const b = "    - rid: 1\n      type: {class: Entry, ns: N, asm: Game}\n";
    const changed = "    - rid: 0\n      type: {class: Other, ns: N, asm: Game}\n";
    const linked = "      data: {receiver: {fileID: 1}}\n";
    const empty = "      data: {receiver: {fileID: 0}}\n";
    const entries = a ++ linked ++ b ++ empty;
    // Slot zero can belong to a different object or a new class with a different receiver field.
    try testing.expectError(error.InvalidMerge, build(arena, original ++ entries, replacement ++ entries, original ++ b ++ linked ++ a ++ empty));
    try testing.expectError(error.InvalidMerge, build(arena, original ++ entries, original ++ changed ++ linked ++ b ++ empty, replacement ++ entries));
    const reordered = b ++ empty ++ a ++ linked;
    const safe = try build(arena, original ++ entries, original ++ reordered, replacement ++ entries);
    try testing.expectEqualStrings(replacement ++ reordered, try finish(arena, &safe.plan));
}

test "a reference belongs to its dictionary key even when the value stays in the same slot" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!114 &1\nMonoBehaviour:\n  m_Script: {fileID: 11500000, guid: ";
    const host = ", type: 3}\n--- !u!114 &2\nMonoBehaviour:\n  items:\n";
    const original = header ++ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++ host;
    const replacement = header ++ "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ++ host;
    const entries = "    m_Keys: [a, b]\n    m_Values: [{fileID: 1}, {fileID: 0}]\n";
    const moved = "    m_Keys: [b, a]\n    m_Values: [{fileID: 1}, {fileID: 0}]\n";
    const reordered = "    m_Keys: [b, a]\n    m_Values: [{fileID: 0}, {fileID: 1}]\n";
    // Moving the link to b binds it to a script that b never referenced.
    try testing.expectError(error.InvalidMerge, build(arena, original ++ entries, replacement ++ entries, original ++ moved));
    const safe = try build(arena, original ++ entries, original ++ reordered, replacement ++ entries);
    try testing.expectEqualStrings(replacement ++ reordered, try finish(arena, &safe.plan));
}

test "dictionary pairs cannot borrow a different key's reference to a replacement script" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!114 &1\nMonoBehaviour:\n  m_Script: {fileID: 11500000, guid: ";
    const host = ", type: 3}\n--- !u!114 &2\nMonoBehaviour:\n  items: ";
    const original = header ++ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++ host;
    const replacement = header ++ "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ++ host;
    const entries = "[{key: a, value: {fileID: 1}}, {key: b, value: {fileID: 0}}]\n";
    const moved = "[{key: b, value: {fileID: 1}}, {key: a, value: {fileID: 0}}]\n";
    const reordered = "[{key: b, value: {fileID: 0}}, {key: a, value: {fileID: 1}}]\n";
    // Pair sequences have no separate key array, but the binding rule is the same.
    try testing.expectError(error.InvalidMerge, build(arena, original ++ entries, original ++ moved, replacement ++ entries));
    const safe = try build(arena, original ++ entries, replacement ++ entries, original ++ reordered);
    try testing.expectEqualStrings(replacement ++ reordered, try finish(arena, &safe.plan));
}

test "a new local reference cannot follow a file ID to a different component class" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const receiver = "--- !u!114 &1\nMonoBehaviour:\n  m_Script: {fileID: 11500000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}\n";
    const collider = "--- !u!65 &1\nBoxCollider:\n  m_IsTrigger: 0\n";
    const host = "--- !u!114 &2\nMonoBehaviour:\n  choice: {fileID: ";
    const empty = host ++ "0}\n  name: Original\n";
    const linked = host ++ "1}\n  name: Original\n";
    // Unity can display the collider in serialized data while the typed field is null at runtime.
    try testing.expectError(error.InvalidMerge, build(arena, receiver ++ empty, collider ++ empty, receiver ++ linked));
    try testing.expectError(error.InvalidMerge, build(arena, receiver ++ empty, receiver ++ linked, collider ++ empty));
    const renamed = host ++ "0}\n  name: Changed\n";
    const safe = try build(arena, receiver ++ empty, collider ++ empty, receiver ++ renamed);
    try testing.expectEqualStrings(collider ++ renamed, try finish(arena, &safe.plan));
}

test "merge keeps the local file format across independent edits" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const base = "--- !u!114 &1\nMonoBehaviour:\n  score: 1\n  label: old";
    const windows = "\xEF\xBB\xBF--- !u!114 &1\r\nMonoBehaviour:\r\n  score: 1\r\n  label: new\r\n";
    const unix = "--- !u!114 &1\nMonoBehaviour:\n  score: 2 # keep\n  label: old\n";
    // Git can convert line endings without changing either author's intent.
    const left = try build(arena, base, windows, unix);
    try testing.expectEqualStrings("\xEF\xBB\xBF--- !u!114 &1\r\nMonoBehaviour:\r\n  score: 2 # keep\r\n  label: new\r\n", try finish(arena, &left.plan));
    const right = try build(arena, base, unix, windows);
    try testing.expectEqualStrings("--- !u!114 &1\nMonoBehaviour:\n  score: 2 # keep\n  label: new\n", try finish(arena, &right.plan));
    // A missing standalone comment is still a failed replay.
    const commented = "\xEF\xBB\xBF--- !u!114 &1\r\nMonoBehaviour:\r\n  # important\r\n  score: 1\r\n  label: new\r\n";
    try testing.expectError(error.UnsupportedStructure, build(arena, base, unix, commented));
}

test "merge keeps a single BOM when the first document changes" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const bom = "\xEF\xBB\xBF";
    const first = "--- !u!114 &1\nMonoBehaviour:\n  score: 1\n";
    const old = "--- !u!114 &2\nMonoBehaviour:\n  label: old\n";
    const new = "--- !u!114 &2\nMonoBehaviour:\n  label: new\n";
    // Moving a document boundary must not move the file signature with it.
    const added = try build(arena, bom ++ old, bom ++ new, bom ++ first ++ old);
    try testing.expectEqualStrings(bom ++ first ++ new, try finish(arena, &added.plan));
    const removed = try build(arena, bom ++ first ++ old, bom ++ first ++ new, bom ++ old);
    try testing.expectEqualStrings(bom ++ new, try finish(arena, &removed.plan));
}

test "quoted Unity keys and block references cannot bypass local target checks" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!114 &1\nMonoBehaviour:\n  target: ";
    const child = "--- !u!114 &2\nMonoBehaviour:\n  name: Target\n";
    // The new link and the deletion are valid separately, but not in the same file.
    const escaped = header ++ "{\"file\\u0049D\": 0}\n";
    try testing.expectError(error.InvalidMerge, build(arena, escaped ++ child, header ++ "{\"file\\u0049D\": 2}\n" ++ child, escaped));
    const block = header ++ "\n    fileID: 0\n";
    try testing.expectError(error.InvalidMerge, build(arena, block ++ child, header ++ "\n    fileID: 2\n" ++ child, block));
    const list = header ++ "\n  - 'fileID': 0\n";
    try testing.expectError(error.InvalidMerge, build(arena, list ++ child, header ++ "\n  - 'fileID': 2\n" ++ child, list));
    const base = header ++ "{fileID: 0}\n";
    try validation.validate(arena, header ++ "{fileID: 0, guid: 00000000000000000000000000000000, type: 3}\n");
    try testing.expectError(error.InvalidMerge, validation.validate(arena, header ++ "{fileID: 0_0}\n"));
    try testing.expectError(error.InvalidMerge, validation.validate(arena, header ++ "\n    fileID: 0_0\n"));
    const unknown = header ++ "{fileID: 2, guid: 00000000000000000000000000000000, type: 3}\n";
    try testing.expectError(error.MalformedInput, build(arena, unknown ++ child, unknown ++ child, unknown));
    // A different spelling must not create a second slot for a single field.
    const repeated = header ++ "{fileID: 0}\n  'target': {fileID: 2}\n";
    try testing.expectError(error.MalformedInput, build(arena, base, repeated, base));
}

test "a merge cannot publish binary or invalid UTF-8 data under a text header" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    // The Git binary probe only inspects the first 8000 bytes. Manual edits can
    // also introduce invalid bytes after the initial merge plan has been built.
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  value: " ++ @as([8100]u8, @splat('a'));
    const binary = prefix ++ "\x00\n";
    const invalid = prefix ++ "\xff\n";
    try testing.expectError(error.MalformedInput, buildForReview(arena, binary, binary, binary, .{}));
    try testing.expectError(error.MalformedInput, build(arena, invalid, invalid, invalid));
    try testing.expect(try validation.diagnose(arena, binary, "A.asset") != null);
    try testing.expect(try validation.diagnose(arena, invalid, "A.asset") != null);
}

test "automatic and manual merges reject ambiguous document ownership" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    // Two anchors cannot identify one document. The class tag and the root
    // name must also agree before a property can be assigned to that class.
    const original = "--- !u!114 &1\nMonoBehaviour:\n  name: Hero\n";
    const anchors = "--- !u!114 &1 &2\nMonoBehaviour:\n  name: Hero\n";
    const mismatch = "--- !u!114 &1\nTransform:\n  name: Hero\n";
    try testing.expectError(error.MalformedInput, build(arena, original, anchors, original));
    try testing.expectError(error.MalformedInput, buildForReview(arena, original, original, mismatch, .{}));
    try testing.expectError(error.InvalidMerge, validation.validate(arena, mismatch));
    // Unsupported YAML aliases cannot be treated as ordinary string values.
    try testing.expectError(error.InvalidMerge, validation.validate(arena, original ++ "  link: *1\n"));
    try testing.expectError(error.InvalidMerge, validation.validate(arena, original ++ "  a: old\r  b: 4\n"));
    try testing.expectError(error.InvalidMerge, validation.validate(arena, original ++ "%  target: {fileID: 2}\n"));
    try testing.expectError(error.InvalidMerge, validation.validate(arena, original ++ "  target:{fileID: 2}\n"));
    try validation.validate(arena, original ++ "  label: '*1'\n");
}

test "a format-only array edit survives an independent field edit in either direction" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!114 &1\nMonoBehaviour:\n  values: ";
    const base = prefix ++ "[1, 2, 3]\n  name: Old\n";
    const compact = prefix ++ "[1,2,3]\n  name: Old\n";
    const renamed = prefix ++ "[1, 2, 3]\n  name: New\n";
    // The items are equal, but rebuilding them would discard the edited separators.
    const expected = prefix ++ "[1,2,3]\n  name: New\n";
    const forward = try build(arena, base, compact, renamed);
    try testing.expectEqualStrings(expected, try finish(arena, &forward.plan));
    const reverse = try build(arena, base, renamed, compact);
    try testing.expectEqualStrings(expected, try finish(arena, &reverse.plan));
}

test "a reference and a compound value keep the spelling from the edited side" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!114 &1\nMonoBehaviour:\n";
    const original = header ++ "  object: {fileID: 0}\n  point: {x: 1, y: 2}\n";
    const compact = header ++ "  object: {fileID: 0 }\n  point: {x: 1,y: 2}\n";
    // Parsed values alone cannot distinguish the edited input from the base.
    const base = original ++ "  speed: 1\n";
    const ours = compact ++ "  speed: 1\n";
    const theirs = original ++ "  speed: 2\n";
    const built = try build(arena, base, ours, theirs);
    try testing.expectEqualStrings(compact ++ "  speed: 2\n", try finish(arena, &built.plan));
}

test "independent scalar edits either preserve every value or block saving" {
    // Each digit is one field. Three values allow both sides to diverge from
    // the base and each other. This oracle reads neither plans nor YAML nodes.
    const Input = struct {
        fn document(arena: std.mem.Allocator, values: [3]u8) ![]const u8 {
            return std.fmt.allocPrint(arena, "--- !u!114 &1\nMonoBehaviour:\n  score: {d}\n  rank: {d}\n  speed: {d}\n", .{ values[0], values[1], values[2] });
        }

        fn select(base: u8, ours: u8, theirs: u8) ?u8 {
            if (ours == base) return theirs;
            if (theirs == base or ours == theirs) return ours;
            return null;
        }
    };
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var inputs: [27][3]u8 = undefined;
    for (&inputs, 0..) |*input, i| {
        const n: u8 = @intCast(i);
        input.* = .{ n / 9, n / 3 % 3, n % 3 };
    }
    for (inputs) |base| {
        for (inputs) |ours| {
            for (inputs) |theirs| {
                defer _ = memory.reset(.retain_capacity);
                const built = try build(arena, try Input.document(arena, base), try Input.document(arena, ours), try Input.document(arena, theirs));
                var expected: [3]u8 = undefined;
                for (base, ours, theirs, &expected) |old, left, right, *value| {
                    value.* = Input.select(old, left, right) orelse {
                        try testing.expect(built.plan.unresolvedCount() > 0);
                        try testing.expectError(error.InvalidResolution, finish(arena, &built.plan));
                        break;
                    };
                } else try testing.expectEqualStrings(try Input.document(arena, expected), try finish(arena, &built.plan));
            }
        }
    }
}

test "merge does not turn a separator tab into a literal tab" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!114 &1\nMonoBehaviour:\n  items: ";
    // Rebuilding the sequence must not quote the first item as "x\t".
    const base = header ++ "[x, y, z]\n";
    const shorter = header ++ "[x, y z]\n";
    const spaced = header ++ "[x\t, y, z]\n";
    const built = try build(arena, base, shorter, spaced);
    try testing.expectEqualStrings(shorter, try finish(arena, &built.plan));
}

test "merge rejects ambiguous YAML separators before applying either side" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!114 &1\nMonoBehaviour:\n";
    const base = header ++ "  items: [a, b]\n";
    // These indicators introduce YAML syntax, not values that can be copied verbatim.
    try testing.expectError(error.MalformedInput, build(arena, base, header ++ "  items: [a, :b]\n", base));
    try testing.expectError(error.MalformedInput, buildForReview(arena, base, base, header ++ "  items: [#a, b]\n", .{}));
    try testing.expectError(error.InvalidMerge, validation.validate(arena, header ++ "  value: ,\n"));
    try testing.expectError(error.InvalidMerge, validation.validate(arena, header ++ "  items: {a?: 1}\n"));
    try testing.expectError(error.InvalidMerge, validation.validate(arena, header ++ "  items: {fil:ID: 0}\n"));
    try testing.expectError(error.InvalidMerge, validation.validate(arena, "--- !u!112 &1\n'Example:\n  a: 1\n"));
    // Unity emits a space even for empty strings. Without it, a comma
    // immediately after the colon is ambiguous to other YAML readers.
    try testing.expectError(error.InvalidMerge, validation.validate(arena, header ++ "  offset: {x: 1, y:, z: 3}\n"));
    try validation.validate(arena, header ++ "  type: {class: Item, ns: , asm: Assembly-CSharp}\n");
    // A continuation belongs to the key's column, not a fixed distance from the dash.
    try testing.expectError(error.InvalidMerge, validation.validate(arena, header ++ "  items:\n  -  key: 1\n    value: 2\n"));
    try validation.validate(arena, header ++ "  items:\n  -  key: 1\n     value: [':b', '#a', ',', 'x? y']\n");
}

test "clearing a dictionary keeps independent insertions in either direction" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const header = "--- !u!114 &1\nMonoBehaviour:\n  items:";
    const original = "\n  - key: A\n    value: 1\n";
    const added = "  - key: B\n    value: 2\n";
    const empty = header ++ " []\n";
    const extended = header ++ original ++ added;
    // The space before [] separates the value from the key. Unlike a comment,
    // it cannot express an independent change to the collection header.
    const forward = try build(arena, header ++ original, extended, empty);
    const reverse = try build(arena, header ++ original, empty, extended);
    try testing.expectEqualStrings(header ++ "\n" ++ added, try finish(arena, &forward.plan));
    try testing.expectEqualStrings(header ++ " [{key: B, value: 2}]\n", try finish(arena, &reverse.plan));
    const commented = try build(arena, header ++ original, extended, header ++ " [] # reset\n");
    try testing.expectError(error.InvalidResolution, finish(arena, &commented.plan));
}

test "a merge rejects headers that make Unity drop a component" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const body = "\nMonoBehaviour:\n  score: 3\n";
    const original = "--- !u!114 &1" ++ body;
    // Unity accepts negative anchors, but its header reader does not accept
    // a leading plus or extra spaces between tokens, even for the same IDs.
    try validation.validate(arena, "--- !u!114 &-1" ++ body);
    try testing.expectError(error.MalformedInput, build(arena, original, "--- !u!114 &+1" ++ body, original));
    try testing.expectError(error.MalformedInput, buildForReview(arena, original, original, "--- !u!+114 &1" ++ body, .{}));
    try testing.expectError(error.InvalidMerge, validation.validate(arena, "---  !u!114 &1" ++ body));
    try testing.expectError(error.InvalidMerge, validation.validate(arena, "--- !u!114  &1" ++ body));
}

const std = @import("std");
const model = @import("model.zig");
const dictionary = @import("merge_dictionary.zig");
const mm = @import("merge_model.zig");
const value = @import("merge_value.zig");
const yaml = @import("merge_yaml.zig");
const source = @import("source.zig");
pub const Binding = struct { plan: value.Plan, source_nodes: value.Nodes, original: ?*const model.Node, identity: mm.SemanticId, operation_ids: []const mm.OperationId };
pub const State = struct {
    bindings: std.ArrayList(Binding) = .empty,
    context: @import("merge_context.zig").Context = .{},
    review: bool = false,
};
pub fn collect(arena: std.mem.Allocator, state: *State, operations: *std.ArrayList(mm.Operation), atomics: *std.ArrayList(mm.AtomicOperation), document: mm.DocumentId, path: []const u8, hierarchy: []const u8, nodes: value.Nodes, files: [3]source.ParsedFile) mm.Error!void {
    const original = nodes.ours;
    var evidence = schema(state.context, document, path, files);
    // A script can serialize ordered data in dictionary-shaped fields. Shape alone
    // cannot authorize dictionary semantics when combining independent edits.
    if (state.context.require_script_schema and evidence.field == null and
        !same(nodes.base, nodes.ours) and !same(nodes.base, nodes.theirs) and !same(nodes.ours, nodes.theirs) and
        scriptCollection(document, nodes, files)) evidence.conflict = true;
    var plan = value.build(arena, .{ .nodes = nodes, .schema = evidence.field, .context_conflict = evidence.conflict, .review = state.review }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResolution,
    };
    const probe_choices = try arena.alloc(value.Choice, plan.conflicts.len);
    @memset(probe_choices, .{ .take = .ours });
    if (state.review) {
        for (plan.review_groups) |group| probe_choices[group.conflict_id] = .unresolved;
    }
    const probe = value.materialize(arena, plan, probe_choices) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    if (probe) |result| {
        _ = preserveItems(arena, result, nodes, files) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                plan = value.conflicted(arena, plan.input, .source_bytes) catch |failure| switch (failure) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.InvalidResolution,
                };
            },
        };
    }
    const binding_id = state.bindings.items.len;
    var ids: std.ArrayList(mm.OperationId) = .empty;
    for (plan.conflicts, 0..) |c, conflict_id| {
        if (state.review and isReviewChild(plan.review_groups, conflict_id)) continue;
        const review_group = if (state.review) reviewGroup(plan.review_groups, conflict_id) else null;
        const id: mm.OperationId = @intCast(operations.items.len);
        const atomic_id: mm.AtomicId = @intCast(atomics.items.len);
        // A preview is a YAML value. Source item bytes may include a sequence dash.
        const preview_value: ?mm.SideValue = if (review_group) |group| if (group.preview) |node|
            .{ .node = node, .bytes = yaml.flow(arena, node) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidResolution,
            }, .span = null }
        else
            null else null;
        const operation_review = if (review_group) |group| if (group.scope == .item) try makeReviewMetadata(arena, group, preview_value) else null else null;
        const operation_path = if (review_group) |group| group.path else c.path;
        const operation_nodes = if (review_group) |group| group.nodes else c.nodes;
        var operation_resolution: mm.Resolution = .unresolved;
        if (review_group) |group| {
            // A deleted collection has no preview node, unlike a retained empty array.
            if (group.automatic) operation_resolution = if (preview_value) |preview| .{ .custom = preview.bytes } else .remove;
        }
        try operations.append(arena, .{
            .id = id,
            .atomic_id = atomic_id,
            .kind = .field,
            .identity = .{ .document = document, .property_path = path },
            .hierarchy_path = hierarchy,
            .property_path = path,
            .item_path = if (operation_path.len > 0) operation_path else null,
            .values = .{
                .base = try side(arena, operation_nodes.base, files),
                .ours = try side(arena, operation_nodes.ours, files),
                .theirs = try side(arena, operation_nodes.theirs, files),
            },
            .resolution = operation_resolution,
            .collection = .{ .binding = binding_id, .conflict = conflict_id },
            .review = operation_review,
        });
        const members = try arena.dupe(mm.OperationId, &.{id});
        try atomics.append(arena, .{ .id = atomic_id, .kind = .field, .operation_ids = members });
        try ids.append(arena, id);
    }
    try state.bindings.append(arena, .{ .plan = plan, .source_nodes = nodes, .original = original, .identity = .{ .document = document, .property_path = path }, .operation_ids = try ids.toOwnedSlice(arena) });
}

fn same(a: ?*const model.Node, b: ?*const model.Node) bool {
    if (a == null or b == null) return a == null and b == null;
    return model.Node.eql(a.?, b.?);
}

fn scriptCollection(document: mm.DocumentId, nodes: value.Nodes, files: [3]source.ParsedFile) bool {
    const collection = for ([_]?*const model.Node{ nodes.base, nodes.ours, nodes.theirs }) |entry| {
        if (entry) |n| if (n.* == .seq or dictionary.hasParallelFields(n)) break true;
    } else false;
    if (!collection) return false;
    for (files) |file| for (file.documents) |doc| {
        if (doc.class_id == document.class_id and doc.file_id == document.file_id and doc.body.get("m_Script") != null) return true;
    };
    return false;
}

fn reviewGroup(groups: []const value.ReviewGroup, conflict_id: usize) ?value.ReviewGroup {
    for (groups) |group| if (group.conflict_id == conflict_id) return group;
    return null;
}

fn isReviewChild(groups: []const value.ReviewGroup, conflict_id: usize) bool {
    for (groups) |group| for (group.child_conflicts) |child| if (child == conflict_id) return true;
    return false;
}

fn makeReviewMetadata(arena: std.mem.Allocator, group: value.ReviewGroup, preview: ?mm.SideValue) mm.Error!mm.ReviewMetadata {
    const paths = try arena.alloc([]const mm.Segment, group.required_paths.len);
    for (group.required_paths, paths) |source_path, *target_path| {
        const target = try arena.alloc(mm.Segment, source_path.len);
        for (source_path, target) |segment, *copy| copy.* = switch (segment) {
            .key => |key| .{ .key = key },
            .index => |index| .{ .index = index },
        };
        target_path.* = target;
    }
    return .{
        .preview = preview,
        .required_paths = paths,
    };
}
fn side(arena: std.mem.Allocator, n: ?*const model.Node, files: [3]source.ParsedFile) mm.Error!?mm.SideValue {
    const v = n orelse return null;
    const bytes = blk: {
        for (files) |file| {
            if (file.sequenceItemBytes(v)) |raw| break :blk std.mem.trim(u8, raw, "\r\n");
        }
        break :blk yaml.flow(arena, v) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidResolution,
        };
    };
    return .{ .node = v, .span = null, .bytes = bytes };
}
pub fn choices(arena: std.mem.Allocator, plan: *const mm.MergePlan, binding: Binding) mm.Error![]value.Choice {
    const result = try arena.alloc(value.Choice, binding.plan.conflicts.len);
    @memset(result, .{ .take = .ours });
    for (binding.operation_ids) |id| {
        const op = mm.operationByIdConst(plan, id) orelse return error.InvalidMerge;
        const reference = op.collection orelse return error.InvalidMerge;
        if (reference.binding >= plan.collections.len or reference.conflict >= result.len) return error.InvalidMerge;
        result[reference.conflict] = switch (op.resolution) {
            .unresolved => .unresolved,
            .remove => .remove,
            .take => |s| .{ .take = @fromBackingInt(@intCast(@backingInt(s))) },
            .custom => |text| blk: {
                const parsed = yaml.parseValue(arena, text) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.InvalidResolution,
                };
                break :blk .{ .custom = try pairCustom(arena, binding.plan.conflicts[reference.conflict], parsed) };
            },
        };
    }
    return result;
}
pub fn replacement(arena: std.mem.Allocator, plan: *const mm.MergePlan, binding: Binding, require_all: bool) mm.Error!?yaml.Replacement {
    const selected = try choices(arena, plan, binding);
    const result = value.materialize(arena, binding.plan, selected) catch |err| switch (err) {
        error.UnresolvedConflict => {
            if (require_all) return error.InvalidResolution;
            return null;
        },
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResolution,
    };
    if (result == null) {
        const original = binding.original orelse return null;
        return .{ .span = plan.ours.completeEntrySpan(original) orelse return error.InvalidMerge, .bytes = "", .expected = null };
    }
    var final = result.?;
    const borrowed = final == binding.plan.input.nodes.ours or final == binding.plan.input.nodes.theirs or final == binding.plan.input.nodes.base;
    if (!borrowed) inline for (.{ binding.plan.input.nodes.ours, binding.plan.input.nodes.theirs, binding.plan.input.nodes.base }) |n| {
        if (n) |v| {
            if (model.Node.eql(final, v)) {
                final = v;
                break;
            }
        }
    };
    const from_source = final == binding.plan.input.nodes.ours or
        final == binding.plan.input.nodes.theirs or
        final == binding.plan.input.nodes.base or
        final == binding.source_nodes.ours or
        final == binding.source_nodes.theirs or
        final == binding.source_nodes.base;
    const explicit_source = for (binding.plan.conflicts) |conflict| {
        if (conflict.reason == .source_bytes) break true;
    } else false;
    if (!explicit_source) {
        final = preserveItems(arena, final, binding.source_nodes, .{ plan.base, plan.ours, plan.theirs }) catch |err| switch (err) {
            error.UnsupportedStructure => if (from_source) final else return err,
            else => return err,
        };
    }
    const original = binding.original orelse return try insertReplacement(arena, plan, binding, final);
    if (binding.plan.input.schema) |descriptor| {
        if (descriptor.kind == .int32_array and final.* == .scalar and final.scalar.len == 0) {
            const entry = plan.ours.entry_spans.get(original) orelse return error.InvalidMerge;
            const span = plan.ours.completeEntrySpan(original) orelse return error.InvalidMerge;
            return .{ .span = span, .expected = final, .bytes = try std.mem.concat(arena, u8, &.{ plan.ours.bytes[span.start..entry.value.start], plan.ours.bytes[entry.value.end..span.end] }) };
        }
    }
    return yaml.replaceEntry(arena, plan.ours, original, final, &.{ plan.ours, plan.theirs, plan.base }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResolution,
    };
}

const ctx = @import("merge_context.zig");
const Evidence = struct { field: ?ctx.Field = null, conflict: bool = false };
fn field(snapshot: ctx.Snapshot, file: source.ParsedFile, document: mm.DocumentId, path: []const u8) ?ctx.Field {
    for (file.documents) |doc| {
        if (doc.class_id != document.class_id or doc.file_id != document.file_id) continue;
        const script = doc.body.get("m_Script") orelse return null;
        if (script.* != .ref) return null;
        return snapshot.field(script.ref.guid orelse return null, path);
    }
    return null;
}
pub fn schema(context: ctx.Context, document: mm.DocumentId, path: []const u8, files: [3]source.ParsedFile) Evidence {
    const b = field(context.base, files[0], document, path);
    const o = field(context.ours, files[1], document, path);
    const t = field(context.theirs, files[2], document, path);
    if (b == null and o == null and t == null) return .{};
    if (b == null or o == null or t == null) return .{ .conflict = true };
    if (!b.?.sameType(o.?) or !b.?.sameType(t.?)) return .{ .conflict = true };
    // Output evidence can reject a schema selected by an independently merged script.
    const output_field = field(context.output, files[1], document, path);
    if (output_field == null and (context.output.revision.len > 0 or context.output.scripts.len > 0)) return .{ .conflict = true };
    if (output_field) |output| {
        if (!b.?.sameType(output)) return .{ .conflict = true };
    }
    return .{ .field = b };
}

pub fn validateSelection(arena: std.mem.Allocator, plan: *const mm.MergePlan, reference: mm.CollectionRef) mm.Error!void {
    const binding = plan.collections[reference.binding];
    const selected = try choices(arena, plan, binding);
    // Validate a local edit immediately, even when another conflict keeps the
    // collection compositor on the original Ours bytes.
    for (selected) |*choice| {
        if (choice.* == .unresolved) choice.* = .{ .take = .ours };
    }
    _ = value.materialize(arena, binding.plan, selected) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResolution,
    };
}

fn pairCustom(arena: std.mem.Allocator, conflict: value.Conflict, parsed: *const model.Node) mm.Error!*const model.Node {
    if (conflict.sequence) {
        if (parsed.* != .seq) return error.InvalidResolution;
        return parsed;
    }
    if (parsed.* == .map or parsed.* == .seq) return parsed;
    const template = conflict.nodes.ours orelse conflict.nodes.theirs orelse conflict.nodes.base orelse
        return error.InvalidResolution;
    if (template.* != .map) return parsed;
    var value_key: ?[]const u8 = null;
    for (template.map) |entry| {
        if (std.mem.eql(u8, entry.key, "value") or std.mem.eql(u8, entry.key, "second")) {
            value_key = entry.key;
            break;
        }
    }
    const value_field = value_key orelse return parsed;
    const entries = try arena.dupe(model.Entry, template.map);
    for (entries) |*entry| {
        if (std.mem.eql(u8, entry.key, value_field)) entry.value = @constCast(parsed);
    }
    return value.node(arena, .{ .map = entries });
}

fn uniqueItem(sequence: *const model.Node, target: *const model.Node) ?*const model.Node {
    var found: ?*const model.Node = null;
    for (sequence.seq) |item| {
        if (model.Node.eql(item, target)) {
            if (found != null) return null;
            found = item;
        }
    }
    return found;
}
fn entryBytes(file: source.ParsedFile, node: *const model.Node) ?[]const u8 {
    const span = file.completeEntrySpan(node) orelse return null;
    return span.bytes(file.bytes);
}
fn itemBytes(file: source.ParsedFile, item: *const model.Node) ?[]const u8 {
    return file.sequenceItemBytes(item);
}
fn preserveItems(arena: std.mem.Allocator, result: *const model.Node, n: value.Nodes, files: [3]source.ParsedFile) mm.Error!*const model.Node {
    if (result.* != .seq or n.base == null or n.ours == null or n.theirs == null or n.base.?.* != .seq or n.ours.?.* != .seq or n.theirs.?.* != .seq) return result;
    // A flow sequence owns its separators. Equal items alone cannot tell us
    // which spelling to keep when only one branch reformatted the entry.
    if (same(result, n.base) and same(result, n.ours) and same(result, n.theirs)) {
        const base = entryBytes(files[0], n.base.?) orelse return result;
        const ours = entryBytes(files[1], n.ours.?) orelse return result;
        const theirs = entryBytes(files[2], n.theirs.?) orelse return result;
        if (std.mem.eql(u8, base, theirs) or std.mem.eql(u8, ours, theirs)) return n.ours.?;
        if (std.mem.eql(u8, base, ours)) return n.theirs.?;
    }
    if (try headerBytes(arena, files[0], n.base.?)) |base_header| {
        if (try headerBytes(arena, files[1], n.ours.?)) |ours_header| {
            if (try headerBytes(arena, files[2], n.theirs.?)) |theirs_header| {
                const selected_header = if (result == n.theirs.?) theirs_header else ours_header;
                if ((!std.mem.eql(u8, base_header, ours_header) and !std.mem.eql(u8, selected_header, ours_header)) or
                    (!std.mem.eql(u8, base_header, theirs_header) and !std.mem.eql(u8, selected_header, theirs_header))) return error.UnsupportedStructure;
            }
        }
    }
    for (n.base.?.seq) |base_item| {
        if (uniqueItem(n.base.?, base_item) != null) continue;
        const raw = itemBytes(files[0], base_item) orelse continue;
        var base_raw_count: usize = 0;
        for (n.base.?.seq) |item| {
            if (!model.Node.eql(base_item, item)) continue;
            if (itemBytes(files[0], item)) |candidate| {
                if (std.mem.eql(u8, raw, candidate)) base_raw_count += 1;
            }
        }
        for ([_]struct { sequence: *const model.Node, file: source.ParsedFile }{ .{ .sequence = n.ours.?, .file = files[1] }, .{ .sequence = n.theirs.?, .file = files[2] } }) |side_source| {
            var equal_count: usize = 0;
            var raw_count: usize = 0;
            for (side_source.sequence.seq) |item| {
                if (!model.Node.eql(base_item, item)) continue;
                equal_count += 1;
                if (itemBytes(side_source.file, item)) |candidate| {
                    if (std.mem.eql(u8, raw, candidate)) raw_count += 1;
                }
            }
            // One surviving raw span cannot account for several equal Base
            // occurrences. A deficit may hide an edited occurrence's bytes.
            if (raw_count < @min(base_raw_count, equal_count)) return error.UnsupportedStructure;
        }
    }
    const items = try arena.dupe(*model.Node, result.seq);
    var changed = false;
    for (items) |*item| {
        const b = uniqueItem(n.base.?, item.*) orelse continue;
        const o = uniqueItem(n.ours.?, item.*) orelse continue;
        const t = uniqueItem(n.theirs.?, item.*) orelse continue;
        const b_bytes = itemBytes(files[0], b) orelse continue;
        const o_bytes = itemBytes(files[1], o) orelse continue;
        const t_bytes = itemBytes(files[2], t) orelse continue;
        const selected = if (std.mem.eql(u8, o_bytes, t_bytes) or std.mem.eql(u8, b_bytes, t_bytes)) o else if (std.mem.eql(u8, b_bytes, o_bytes)) t else return error.UnsupportedStructure;
        const selected_bytes = if (selected == o) o_bytes else t_bytes;
        const current_bytes = for (files) |file| {
            if (itemBytes(file, item.*)) |bytes| break bytes;
        } else null;
        if (current_bytes) |bytes| {
            if (std.mem.eql(u8, bytes, selected_bytes)) continue;
        }
        if (item.* != selected) {
            item.* = @constCast(selected);
            changed = true;
        }
    }
    for (items) |*item| {
        const has_bytes = for (files) |file| {
            if (itemBytes(file, item.*) != null) break true;
        } else false;
        if (has_bytes) continue;
        const selected = uniqueItem(n.theirs.?, item.*) orelse uniqueItem(n.ours.?, item.*) orelse uniqueItem(n.base.?, item.*) orelse continue;
        if (item.* == selected) continue;
        for (files) |file| {
            if (itemBytes(file, selected) == null) continue;
            item.* = @constCast(selected);
            changed = true;
            break;
        }
    }
    return if (changed) try value.node(arena, .{ .seq = items }) else result;
}

fn insertReplacement(arena: std.mem.Allocator, plan: *const mm.MergePlan, binding: Binding, final: *const model.Node) mm.Error!yaml.Replacement {
    const template_side: mm.Side = if (binding.source_nodes.theirs != null) .theirs else .base;
    const template = if (template_side == .theirs) binding.source_nodes.theirs.? else binding.source_nodes.base.?;
    const file = if (template_side == .theirs) plan.theirs else plan.base;
    const rendered = yaml.replaceEntry(arena, file, template, final, &.{ plan.ours, plan.theirs, plan.base }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResolution,
    };
    const operation: mm.Operation = .{ .id = 0, .atomic_id = 0, .kind = .field, .identity = binding.identity, .hierarchy_path = "", .property_path = binding.identity.property_path, .values = .{ .base = try side(arena, binding.source_nodes.base, .{ plan.base, plan.ours, plan.theirs }), .ours = null, .theirs = try side(arena, binding.source_nodes.theirs, .{ plan.base, plan.ours, plan.theirs }) }, .resolution = .{ .take = template_side } };
    const offset = try @import("merge_apply.zig").insertionOffset(plan, &operation);
    return .{ .span = .{ .start = offset, .end = offset }, .bytes = rendered.bytes, .expected = final };
}

pub fn patchOrder(plan: *const mm.MergePlan, binding: Binding) usize {
    if (binding.original != null) return 0;
    const template = binding.source_nodes.theirs orelse binding.source_nodes.base orelse return 0;
    const file = if (binding.source_nodes.theirs != null) plan.theirs else plan.base;
    return if (file.entry_spans.get(template)) |entry| entry.whole.start else 0;
}

fn headerBytes(arena: std.mem.Allocator, file: source.ParsedFile, n: *const model.Node) std.mem.Allocator.Error!?[]const u8 {
    const entry = file.entry_spans.get(n) orelse return null;
    const end = if (std.mem.indexOfScalarPos(u8, file.bytes, entry.key.start, '\n')) |index| index + 1 else file.bytes.len;
    if (entry.value.end > end) return null;
    // Compare the same header that survives a block replacement. Only an
    // inline empty sequence owns the space before its opening bracket.
    const span = if (n.* == .seq and n.seq.len == 0) yaml.sequenceSpan(file, n) orelse entry.value else entry.value;
    return try std.mem.concat(arena, u8, &.{ file.bytes[entry.whole.start..span.start], file.bytes[span.end..end] });
}

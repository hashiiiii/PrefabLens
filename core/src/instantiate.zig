// Expands PrefabInstance sources by parsing source documents and applying m_Modifications.
// The existing one-sided diff and tree builder then attach the result to the instance node.
// The host supplies source bytes through Assets because core performs no I/O. Missing sources appear in needed_sources.
const std = @import("std");
const model = @import("model.zig");
const parser = @import("parser.zig");
const diffmod = @import("diff.zig");
const diff_overrides = @import("diff_overrides.zig");
const prefab = @import("prefab.zig");
const tree = @import("tree.zig");

const Assets = prefab.Assets;

const Ctx = struct {
    arena: std.mem.Allocator,
    assets: *const Assets,
    // guids that need supplying -> side (first-seen order kept to make decisions deterministic).
    needed: std.StringArrayHashMapUnmanaged(model.SourceSide) = .empty,
    // Full set of referenced guids (for merging into unresolvedGuids, first-seen order).
    guids: std.StringArrayHashMapUnmanaged(void) = .empty,
    // guids of the ancestor chain (cycle guard). Reusing the same source among siblings is allowed.
    chain: std.ArrayList([]const u8) = .empty,
    fd: diffmod.FlatDiff = undefined,
};

pub fn expand(arena: std.mem.Allocator, res: *model.DiffResult, fd: diffmod.FlatDiff, assets: *const Assets) !void {
    // Without PrefabInstance documents, source expansion cannot use a document
    // index. Avoid duplicating the whole scene's index for this common case.
    for (fd.docs) |doc| {
        if (doc.component.class_id == 1001) break;
    } else return;

    var ctx = Ctx{ .arena = arena, .assets = assets, .fd = fd };
    // Merge source-derived external references (scripts/materials etc.) into the
    // top-level unresolvedGuids so they too become subject to host resolution.
    for (res.unresolved_guids) |g| try ctx.guids.put(arena, g, {});

    var docs = std.AutoHashMap(i64, *model.Document).init(arena);
    // Raw docs of sole-status instances (for reading m_Modifications). added exists only
    // on after, removed only on before, so inserting both lets either side be looked up.
    for (fd.before) |*d| try docs.put(d.file_id, d);
    for (fd.after) |*d| try docs.put(d.file_id, d);

    for (res.roots) |*node| try expandNode(&ctx, node, &docs, 0);

    res.unresolved_guids = ctx.guids.keys();
    res.needed_sources = try neededSlice(&ctx);
}

fn neededSlice(ctx: *Ctx) ![]model.NeededSource {
    var out: std.ArrayList(model.NeededSource) = .empty;
    var it = ctx.needed.iterator();
    while (it.next()) |e| try out.append(ctx.arena, .{ .guid = e.key_ptr.*, .side = e.value_ptr.* });
    return out.toOwnedSlice(ctx.arena);
}

fn expandNode(ctx: *Ctx, node: *model.ObjectDiff, docs: *std.AutoHashMap(i64, *model.Document), depth: usize) !void {
    for (node.children) |*child| try expandNode(ctx, child, docs, depth);
    if (node.kind != .prefab_instance) return;
    if (node.status == .modified) {
        try expandModified(ctx, node, depth);
        return;
    }
    if (node.status != .added and node.status != .removed) return;
    const guid = node.source_guid orelse return;
    if (depth >= model.max_prefab_nesting or inChain(ctx, guid)) return;
    const side: model.SourceSide = if (node.status == .added) .after else .before;
    const bytes = ctx.assets.get(guid) orelse {
        try ctx.needed.put(ctx.arena, guid, side);
        return;
    };
    const inst_doc = docs.get(node.file_id) orelse return;

    // Keep the degraded instance only when source nesting is unsafe.
    const src_docs = parser.parse(ctx.arena, bytes) catch |err| switch (err) {
        error.NestingTooDeep => return,
        error.OutOfMemory => return error.OutOfMemory,
    };
    applyRemovedComponents(inst_doc, src_docs);
    var applied = try applyModifications(ctx.arena, inst_doc, src_docs, guid);

    // Enumerate fully as a one-sided diff and turn it into an ObjectDiff via the existing pipeline.
    const none = try parser.parse(ctx.arena, "");
    const sub_fd = if (node.status == .added)
        try diffmod.computeParsed(ctx.arena, none, src_docs)
    else
        try diffmod.computeParsed(ctx.arena, src_docs, none);
    const sub = try tree.build(ctx.arena, sub_fd);
    for (sub_fd.unresolved_guids) |g| try ctx.guids.put(ctx.arena, g, {});

    // Recursively expand nested instances (push our own guid onto the ancestor chain).
    try ctx.chain.append(ctx.arena, guid);
    defer _ = ctx.chain.pop();
    var sub_docs = std.AutoHashMap(i64, *model.Document).init(ctx.arena);
    for (sub_fd.before) |*d| try sub_docs.put(d.file_id, d);
    for (sub_fd.after) |*d| try sub_docs.put(d.file_id, d);
    for (sub.roots) |*r| try expandNode(ctx, r, &sub_docs, depth + 1);

    // Graft: for a single root, lift its contents up into the instance node (same as Unity's
    // hierarchy display: instance = merge of the source root). A variant file's root is a
    // PrefabInstance, so carry over its leftover overrides too and collapse the duplicate node.
    var inner_overrides: []model.OverrideDiff = &.{};
    if (sub.roots.len == 1) {
        node.components = try concatComponents(ctx.arena, node.components, sub.roots[0].components, sub.loose);
        node.children = try concatObjects(ctx.arena, node.children, sub.roots[0].children);
        // Variant PrefabInstance roots may carry nested override rows; GameObject roots must not.
        inner_overrides = if (sub.roots[0].kind == .prefab_instance) sub.roots[0].overrides else &.{};
    } else {
        node.components = try concatComponents(ctx.arena, node.components, &.{}, sub.loose);
        node.children = try concatObjects(ctx.arena, node.children, sub.roots);
    }
    // Keep unapplied mods as rows (don't drop them silently).
    const leftover = try diff_overrides.leftoverOverrides(ctx.arena, inst_doc, node.status, null, &applied);
    node.overrides = try concatOverrides(ctx.arena, leftover, inner_overrides);
}

fn expandModified(ctx: *Ctx, node: *model.ObjectDiff, depth: usize) !void {
    const guid = node.source_guid orelse return;
    if (depth >= model.max_prefab_nesting or inChain(ctx, guid)) return;
    // Hierarchy changes belong to the containing scene, not the source prefab.
    const placement = @import("tree_hierarchy.zig").placementRows(node.overrides);
    if (placement.len == node.overrides.len) return;
    const before_inst = documentById(ctx.fd.before, node.file_id) orelse return;
    const after_inst = documentById(ctx.fd.after, node.file_id) orelse return;
    // Expansion applies both sets of overrides to a single source. For a
    // replacement, keep the reference change and the original override rows.
    if (diff_overrides.sourceChanged(before_inst, after_inst)) return;
    const bytes = ctx.assets.get(guid) orelse {
        try ctx.needed.put(ctx.arena, guid, .after);
        return;
    };
    const src_before = parser.parse(ctx.arena, bytes) catch |err| switch (err) {
        error.NestingTooDeep => return,
        error.OutOfMemory => return error.OutOfMemory,
    };
    const src_after = parser.parse(ctx.arena, bytes) catch |err| switch (err) {
        error.NestingTooDeep => return,
        error.OutOfMemory => return error.OutOfMemory,
    };
    applyRemovedComponents(before_inst, src_before);
    applyRemovedComponents(after_inst, src_after);
    var applied = try applyModifications(ctx.arena, after_inst, src_after, guid);
    _ = try applyModifications(ctx.arena, before_inst, src_before, guid);
    const sub_fd = try diffmod.computeParsed(ctx.arena, src_before, src_after);
    for (sub_fd.unresolved_guids) |g| try ctx.guids.put(ctx.arena, g, {});
    node.overrides = try concatOverrides(ctx.arena, placement, try overridesFromResolved(ctx.arena, sub_fd));
    const leftover = try diff_overrides.leftoverOverrides(ctx.arena, after_inst, .added, before_inst, &applied);
    node.overrides = try concatOverrides(ctx.arena, node.overrides, leftover);
}

fn documentById(documents: []model.Document, file_id: i64) ?*model.Document {
    for (documents) |*document| {
        if (document.file_id == file_id) return document;
    }
    return null;
}

fn overridesFromResolved(arena: std.mem.Allocator, fd: diffmod.FlatDiff) ![]model.OverrideDiff {
    var out: std.ArrayList(model.OverrideDiff) = .empty;
    for (fd.docs) |doc| {
        for (doc.component.fields) |field| {
            try out.append(arena, .{
                .group = doc.component.type_name,
                .label = field.path,
                .status = field.status,
                .before = field.before,
                .after = field.after,
            });
        }
    }
    return out.toOwnedSlice(arena);
}

fn concatOverrides(arena: std.mem.Allocator, a: []model.OverrideDiff, b: []model.OverrideDiff) ![]model.OverrideDiff {
    if (b.len == 0) return a;
    var out: std.ArrayList(model.OverrideDiff) = .empty;
    try out.appendSlice(arena, a);
    try out.appendSlice(arena, b);
    return out.toOwnedSlice(arena);
}

fn inChain(ctx: *Ctx, guid: []const u8) bool {
    for (ctx.chain.items) |g| if (std.mem.eql(u8, g, guid)) return true;
    return false;
}

fn concatComponents(arena: std.mem.Allocator, a: []model.ComponentDiff, b: []model.ComponentDiff, c: []model.ComponentDiff) ![]model.ComponentDiff {
    var out: std.ArrayList(model.ComponentDiff) = .empty;
    try out.appendSlice(arena, a);
    try out.appendSlice(arena, b);
    try out.appendSlice(arena, c);
    return out.toOwnedSlice(arena);
}

fn concatObjects(arena: std.mem.Allocator, a: []model.ObjectDiff, b: []model.ObjectDiff) ![]model.ObjectDiff {
    var out: std.ArrayList(model.ObjectDiff) = .empty;
    try out.appendSlice(arena, a);
    try out.appendSlice(arena, b);
    return out.toOwnedSlice(arena);
}

// Mark the referents of m_RemovedComponents (source-internal fileIDs) as stripped
// (computeParsed excludes stripped docs).
fn applyRemovedComponents(inst_doc: *const model.Document, src_docs: []model.Document) void {
    const m = inst_doc.body.get("m_Modification") orelse return;
    if (m.* != .map) return;
    const list = m.get("m_RemovedComponents") orelse return;
    if (list.* != .seq) return;
    for (list.seq) |item| {
        if (item.* != .ref) continue;
        for (src_docs) |*d| {
            if (d.file_id == item.ref.file_id) d.stripped = true;
        }
    }
}

const AppliedSet = std.StringHashMapUnmanaged(void);

// Apply m_Modifications to the source Document (those whose target.guid is the source guid).
// A fileID that doesn't match directly belongs to a nested instance's namespace: Unity's nested
// fileID is "instance fileID XOR source-internal fileID", so append the XOR-transformed mod to the
// instance's m_Modifications tail to push it down (tail = outer wins last, same as the Inspector).
// Returns the key set of mods that were applied or pushed down (for the leftover degraded view).
fn applyModifications(arena: std.mem.Allocator, inst_doc: *const model.Document, src_docs: []model.Document, source_guid: []const u8) !AppliedSet {
    var applied: AppliedSet = .empty;
    var mods: std.ArrayList(prefab.Modification) = .empty;
    var iterator = prefab.modifications(inst_doc);
    while (iterator.next()) |modification| try mods.append(arena, modification);
    // Array.size must run before Array.data[i] so later indices exist.
    for ([_]bool{ true, false }) |sizes_only| {
        for (mods.items) |modification| {
            const is_size = std.mem.endsWith(u8, modification.property_path, ".Array.size");
            if (is_size != sizes_only) continue;
            const target = modification.target orelse continue;
            const target_guid = target.guid orelse continue;
            if (!std.mem.eql(u8, target_guid, source_guid)) continue;
            const effective_value = modification.effectiveValue() orelse continue;
            var handled = false;
            for (src_docs) |*doc| {
                if (doc.file_id != target.file_id) continue;
                try setByPropertyPath(arena, doc.body, modification.property_path, effective_value);
                handled = true;
                break;
            }
            if (!handled) {
                handled = try pushDown(
                    arena,
                    src_docs,
                    target.file_id,
                    modification.property_path,
                    modification.value,
                    modification.object_reference,
                );
            }
            if (handled) try applied.put(arena, try modification.key(arena), {});
        }
    }
    return applied;
}

// XOR-transformed modifications match only the correct instance's internal fileID.
// Other instances pass them down recursively or retain them as unapplied rows.
// Sources with multiple instances may show extra rows, but retaining those rows avoids losing modification data.
fn pushDown(arena: std.mem.Allocator, src_docs: []model.Document, target_id: i64, property_path: []const u8, value: ?*model.Node, obj_ref: ?*model.Node) !bool {
    var pushed = false;
    for (src_docs) |*d| {
        if (d.class_id != 1001 or d.stripped) continue;
        const pguid = prefab.sourceGuid(d) orelse continue;
        if (try appendMod(arena, d, target_id ^ d.file_id, pguid, property_path, value, obj_ref)) pushed = true;
    }
    return pushed;
}

fn appendMod(arena: std.mem.Allocator, pi_doc: *model.Document, inner_id: i64, pguid: []const u8, property_path: []const u8, value: ?*model.Node, obj_ref: ?*model.Node) !bool {
    const m = pi_doc.body.get("m_Modification") orelse return false;
    if (m.* != .map) return false;
    const list = m.get("m_Modifications") orelse return false;
    if (list.* != .seq) return false;
    const target = try arena.create(model.Node);
    target.* = .{ .ref = .{ .file_id = inner_id, .guid = pguid, .type_id = 3 } };
    const property_path_node = try arena.create(model.Node);
    property_path_node.* = .{ .scalar = property_path };
    var entries: std.ArrayList(model.Entry) = .empty;
    try entries.append(arena, .{ .key = "target", .value = target });
    try entries.append(arena, .{ .key = "propertyPath", .value = property_path_node });
    if (value) |v| try entries.append(arena, .{ .key = "value", .value = v });
    if (obj_ref) |o| try entries.append(arena, .{ .key = "objectReference", .value = o });
    const item = try arena.create(model.Node);
    item.* = .{ .map = try entries.toOwnedSlice(arena) };
    const new_seq = try arena.alloc(*model.Node, list.seq.len + 1);
    @memcpy(new_seq[0..list.seq.len], list.seq);
    new_seq[list.seq.len] = item;
    list.seq = new_seq;
    return true;
}

// Replace a leaf via a path like "m_LocalScale.y" / "m_Materials.Array.data[0]".
// Paths with a missing intermediate or a type mismatch are silently dropped (safe side, since this is display merging).
fn setByPropertyPath(arena: std.mem.Allocator, body: *model.Node, path: []const u8, value: *model.Node) !void {
    var cur: *model.Node = body;
    var it = std.mem.splitScalar(u8, path, '.');
    var pending: ?[]const u8 = it.next();
    while (pending) |seg| {
        const next = it.next();
        if (std.mem.eql(u8, seg, "Array")) {
            pending = next;
            continue; // Unity's virtual segment
        }
        if (std.mem.eql(u8, seg, "size") and next == null) {
            if (cur.* != .seq or value.* != .scalar) return;
            const count = std.fmt.parseInt(usize, value.scalar, 10) catch return;
            try resizeSequence(arena, cur, count);
            return;
        }
        if (std.mem.startsWith(u8, seg, "data[")) {
            const close = std.mem.indexOfScalar(u8, seg, ']') orelse return;
            const idx = std.fmt.parseInt(usize, seg["data[".len..close], 10) catch return;
            if (cur.* != .seq or idx >= cur.seq.len) return;
            if (next == null) {
                cur.seq[idx] = value;
                return;
            }
            cur = cur.seq[idx];
            pending = next;
            continue;
        }
        if (cur.* != .map) return;
        var found: ?*model.Node = null;
        for (cur.map) |*e| {
            if (!std.mem.eql(u8, e.key, seg)) continue;
            found = e.value;
            break;
        }
        if (found == null) {
            const created = try arena.create(model.Node);
            created.* = if (next == null) value.* else .{ .map = &.{} };
            const grown = try arena.alloc(model.Entry, cur.map.len + 1);
            @memcpy(grown[0..cur.map.len], cur.map);
            grown[cur.map.len] = .{ .key = seg, .value = created };
            cur.map = grown;
            if (next == null) return;
            found = created;
        } else if (next == null) {
            found.?.* = value.*;
            return;
        }
        cur = found.?;
        pending = next;
    }
}

fn resizeSequence(arena: std.mem.Allocator, sequence: *model.Node, count: usize) !void {
    if (sequence.* != .seq) return;
    if (count == sequence.seq.len) return;
    if (count < sequence.seq.len) {
        sequence.seq = sequence.seq[0..count];
        return;
    }
    const grown = try arena.alloc(*model.Node, count);
    @memcpy(grown[0..sequence.seq.len], sequence.seq);
    for (grown[sequence.seq.len..]) |*item| {
        const empty = try arena.create(model.Node);
        empty.* = .{ .map = &.{} };
        item.* = empty;
    }
    sequence.seq = grown;
}

const testing = std.testing;
const root = @import("root.zig");

const test_source =
    \\--- !u!1 &10
    \\GameObject:
    \\  m_Name: Cyl
    \\  m_Component:
    \\  - component: {fileID: 40}
    \\--- !u!4 &40
    \\Transform:
    \\  m_GameObject: {fileID: 10}
    \\  m_LocalScale: {x: 1, y: 1, z: 1}
;

const test_variant =
    \\--- !u!1001 &1001
    \\PrefabInstance:
    \\  m_Modification:
    \\    m_Modifications:
    \\    - target: {fileID: 40, guid: srcguid, type: 3}
    \\      propertyPath: m_LocalScale.y
    \\      value: 2
    \\    - target: {fileID: 10, guid: srcguid, type: 3}
    \\      propertyPath: m_Name
    \\      value: Cyl Variant
    \\  m_SourcePrefab: {fileID: 100100000, guid: srcguid, type: 3}
;

test "instantiate: missing asset degrades and reports neededSources with side" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const empty: Assets = .empty;

    // added direction: stays in the degraded view (full override enumeration), side is after.
    const added = try root.diffBytesWithAssets(arena, "", test_variant, &empty);
    try testing.expectEqual(@as(usize, 1), added.needed_sources.len);
    try testing.expectEqualStrings("srcguid", added.needed_sources[0].guid);
    try testing.expectEqual(model.SourceSide.after, added.needed_sources[0].side);
    try testing.expect(added.roots[0].overrides.len != 0);

    // removed direction: side is before.
    const removed = try root.diffBytesWithAssets(arena, test_variant, "", &empty);
    try testing.expectEqual(@as(usize, 1), removed.needed_sources.len);
    try testing.expectEqual(model.SourceSide.before, removed.needed_sources[0].side);
}

test "instantiate: cyclic source reference terminates" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The source itself contains a PrefabInstance of the same guid (corrupt data).
    // The cycle must terminate without requesting the same source again.
    const cyclic_source =
        \\--- !u!1001 &7
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications: []
        \\  m_SourcePrefab: {fileID: 100100000, guid: loopguid, type: 3}
    ;
    const variant =
        \\--- !u!1001 &1001
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications: []
        \\  m_SourcePrefab: {fileID: 100100000, guid: loopguid, type: 3}
    ;
    var assets: Assets = .empty;
    try assets.put(arena, "loopguid", cyclic_source);
    const res = try root.diffBytesWithAssets(arena, "", variant, &assets);
    try testing.expectEqual(@as(usize, 1), res.roots.len);
    try testing.expectEqual(@as(usize, 0), res.needed_sources.len);
}

test "instantiate: unparseable source degrades to the override view" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A broken source that reliably exceeds the parser's max_nesting_depth (128).
    var hostile: std.ArrayList(u8) = .empty;
    try hostile.appendSlice(arena, "--- !u!1 &1\nGameObject:\n");
    for (1..200) |depth| {
        try hostile.appendNTimes(arena, ' ', depth * 2);
        try hostile.appendSlice(arena, "a:\n");
    }
    var assets: Assets = .empty;
    try assets.put(arena, "srcguid", hostile.items);
    // The whole diff succeeds and the instance stays in the degraded view (overrides remain).
    const res = try root.diffBytesWithAssets(arena, "", test_variant, &assets);
    try testing.expectEqual(@as(usize, 1), res.roots.len);
    try testing.expect(res.roots[0].overrides.len != 0);
    try testing.expectEqual(@as(usize, 0), res.needed_sources.len);
}

test "instantiate: source allocation failure reaches the caller" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const after =
        \\--- !u!1001 &1001
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications: []
        \\  m_SourcePrefab: {fileID: 100100000, guid: srcguid, type: 3}
    ;
    const fd = try diffmod.compute(arena, "", after);
    var result = try tree.build(arena, fd);

    var source: std.ArrayList(u8) = .empty;
    for (0..2048) |index| {
        const document = try std.fmt.allocPrint(
            arena,
            "--- !u!1 &{d}\nGameObject:\n  m_Name: Object{d}\n",
            .{ index + 1, index + 1 },
        );
        try source.appendSlice(arena, document);
    }
    var assets: Assets = .empty;
    try assets.put(arena, "srcguid", source.items);

    var buffer: [64 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    try testing.expectError(
        error.OutOfMemory,
        expand(fixed.allocator(), &result, fd, &assets),
    );
}

test "instantiate: removed components are dropped from the merged tree" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        \\--- !u!1 &10
        \\GameObject:
        \\  m_Name: Cyl
        \\  m_Component:
        \\  - component: {fileID: 40}
        \\  - component: {fileID: 50}
        \\--- !u!4 &40
        \\Transform:
        \\  m_GameObject: {fileID: 10}
        \\--- !u!65 &50
        \\BoxCollider:
        \\  m_GameObject: {fileID: 10}
        \\  m_IsTrigger: 0
    ;
    const variant =
        \\--- !u!1001 &1001
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications: []
        \\    m_RemovedComponents:
        \\    - {fileID: 50, guid: srcguid, type: 3}
        \\  m_SourcePrefab: {fileID: 100100000, guid: srcguid, type: 3}
    ;
    var assets: Assets = .empty;
    try assets.put(arena, "srcguid", source);
    const res = try root.diffBytesWithAssets(arena, "", variant, &assets);
    const inst = res.roots[0];
    // BoxCollider (fileID 50) is removed: only the Transform remains.
    for (inst.components) |c| try testing.expect(c.class_id != 65);
}

test "instantiate: outer name wins after pushing into a nested instance" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base =
        \\--- !u!1 &10
        \\GameObject:
        \\  m_Name: Base
    ;
    const variant =
        \\--- !u!1001 &100
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications:
        \\    - target: {fileID: 10, guid: baseguid, type: 3}
        \\      propertyPath: m_Name
        \\      value: Inner
        \\  m_SourcePrefab: {fileID: 100100000, guid: baseguid, type: 3}
        \\--- !u!1 &20
        \\GameObject:
        \\  m_Name: Sibling
    ;
    const outer =
        \\--- !u!1001 &1001
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications:
        \\    - target: {fileID: 110, guid: varguid, type: 3}
        \\      propertyPath: m_Name
        \\      value: Outer
        \\  m_SourcePrefab: {fileID: 100100000, guid: varguid, type: 3}
    ;
    var assets: Assets = .empty;
    try assets.put(arena, "varguid", variant);
    try assets.put(arena, "baseguid", base);

    // 110 XOR nested instance 100 targets base object 10, appending Outer after Inner.
    const res = try root.diffBytesWithAssets(arena, "", outer, &assets);
    try testing.expectEqual(@as(usize, 1), res.roots.len);
    try testing.expectEqualStrings("Outer", res.roots[0].name);
    var saw_nested = false;
    for (res.roots[0].children) |child| {
        if (child.file_id != 100) continue;
        saw_nested = true;
        try testing.expectEqualStrings("Outer", child.name);
    }
    try testing.expect(saw_nested);
}

test "instantiate: pushed-down overrides win in the degraded view" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Same 3-level structure as the push-down test, but the base-side asset is not supplied.
    // The inner instance falls into the degraded view, and the pushed-down outer value (9)
    // wins last over the variant's own value (1) and appears as a row.
    const variant =
        \\--- !u!1001 &100
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications:
        \\    - target: {fileID: 40, guid: baseguid, type: 3}
        \\      propertyPath: m_LocalPosition.x
        \\      value: 1
        \\  m_SourcePrefab: {fileID: 100100000, guid: baseguid, type: 3}
    ;
    const outer =
        \\--- !u!1001 &1001
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications:
        \\    - target: {fileID: 76, guid: varguid, type: 3}
        \\      propertyPath: m_LocalPosition.x
        \\      value: 9
        \\  m_SourcePrefab: {fileID: 100100000, guid: varguid, type: 3}
    ;
    var assets: Assets = .empty;
    try assets.put(arena, "varguid", variant);
    const res = try root.diffBytesWithAssets(arena, "", outer, &assets);
    try testing.expectEqual(@as(usize, 1), res.needed_sources.len);
    try testing.expectEqualStrings("baseguid", res.needed_sources[0].guid);
    const inst = res.roots[0];
    try testing.expectEqual(@as(usize, 1), inst.overrides.len);
    try testing.expectEqualStrings("Position.x", inst.overrides[0].label);
    try testing.expectEqualStrings("9", inst.overrides[0].after.?.scalar);
}

test "instantiate: unappliable overrides stay visible as rows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const variant =
        \\--- !u!1001 &1001
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications:
        \\    - target: {fileID: 40, guid: srcguid, type: 3}
        \\      propertyPath: m_LocalScale.y
        \\      value: 2
        \\    - target: {fileID: 999, guid: otherguid, type: 3}
        \\      propertyPath: m_LocalPosition.x
        \\      value: 5
        \\  m_SourcePrefab: {fileID: 100100000, guid: srcguid, type: 3}
    ;
    var assets: Assets = .empty;
    try assets.put(arena, "srcguid", test_source);
    const res = try root.diffBytesWithAssets(arena, "", variant, &assets);
    const inst = res.roots[0];
    // Scale.y applies to the source. The unmatched otherguid row must remain visible so its modification is not lost.
    try testing.expectEqual(@as(usize, 1), inst.components.len);
    try testing.expectEqualStrings("(1, 2, 1)", inst.components[0].fields[0].after.?.scalar);
    try testing.expectEqual(@as(usize, 1), inst.overrides.len);
    try testing.expectEqualStrings("Position.x", inst.overrides[0].label);
    try testing.expectEqualStrings("5", inst.overrides[0].after.?.scalar);
}

test "instantiate: setByPropertyPath handles nested and array paths" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try parser.parse(arena,
        \\--- !u!23 &5
        \\MeshRenderer:
        \\  m_Materials:
        \\  - {fileID: 2100000, guid: mat0, type: 2}
        \\  - {fileID: 2100000, guid: mat1, type: 2}
        \\  m_LocalScale: {x: 1, y: 1, z: 1}
    );
    var value = model.Node{ .scalar = "9" };

    // Nested path.
    try setByPropertyPath(arena, docs[0].body, "m_LocalScale.y", &value);
    const scale = model.findValue(docs[0].body.map, "m_LocalScale").?;
    try testing.expectEqualStrings("9", scale.get("y").?.scalar);

    // Array.data[i] path (leaf replacement).
    try setByPropertyPath(arena, docs[0].body, "m_Materials.Array.data[1]", &value);
    const mats = model.findValue(docs[0].body.map, "m_Materials").?;
    try testing.expectEqualStrings("9", mats.seq[1].scalar);

    // A missing path and an out-of-range index are no-ops (no panic).
    try setByPropertyPath(arena, docs[0].body, "m_Missing.x", &value);
    try setByPropertyPath(arena, docs[0].body, "m_Materials.Array.data[99]", &value);

    var size = model.Node{ .scalar = "3" };
    try setByPropertyPath(arena, docs[0].body, "m_Materials.Array.size", &size);
    try testing.expectEqual(@as(usize, 3), model.findValue(docs[0].body.map, "m_Materials").?.seq.len);

    var speed = model.Node{ .scalar = "9" };
    try setByPropertyPath(arena, docs[0].body, "m_Materials.Array.data[2].speed", &speed);
    try testing.expectEqualStrings("9", model.findValue(docs[0].body.map, "m_Materials").?.seq[2].get("speed").?.scalar);
}

test "instantiate: modified variant collection overrides show resolved item paths" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        \\--- !u!1 &10
        \\GameObject:
        \\  m_Name: Enemy
        \\  m_Component:
        \\  - component: {fileID: 50}
        \\--- !u!114 &50
        \\MonoBehaviour:
        \\  m_GameObject: {fileID: 10}
        \\  m_Script: {fileID: 11500000, guid: scriptguid, type: 3}
        \\  items:
        \\  - speed: 1
        \\  - speed: 2
    ;
    const before =
        \\--- !u!1001 &1001
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications: []
        \\  m_SourcePrefab: {fileID: 100100000, guid: srcguid, type: 3}
    ;
    const after =
        \\--- !u!1001 &1001
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications:
        \\    - target: {fileID: 50, guid: srcguid, type: 3}
        \\      propertyPath: items.Array.size
        \\      value: 3
        \\    - target: {fileID: 50, guid: srcguid, type: 3}
        \\      propertyPath: items.Array.data[2].speed
        \\      value: 9
        \\  m_SourcePrefab: {fileID: 100100000, guid: srcguid, type: 3}
    ;
    var assets: Assets = .empty;
    try assets.put(arena, "srcguid", source);
    const res = try root.diffBytesWithAssets(arena, before, after, &assets);
    var saw = false;
    for (res.roots[0].overrides) |row| {
        if (!std.mem.eql(u8, row.label, "Items[2].Speed")) continue;
        saw = true;
        try testing.expectEqual(model.Status.added, row.status);
        try testing.expectEqualStrings("9", row.after.?.scalar);
    }
    try testing.expect(saw);
}

test "instantiate: structural override replacements survive expansion without extra count summaries" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "--- !u!1001 &1\nPrefabInstance:\n  m_Modification:\n    m_Modifications: []\n    ";
    const suffix = "\n  m_SourcePrefab: {fileID: 100100000, guid: srcguid, type: 3}\n";
    var assets: Assets = .empty;
    try assets.put(arena, "srcguid", @embedFile("testdata/cylinder_before.prefab"));
    // Count-only summaries used to hide changes to both references and the
    // insertion metadata of an added component or GameObject.
    inline for (.{ "m_RemovedComponents", "m_RemovedGameObjects", "m_AddedComponents", "m_AddedGameObjects" }) |key| {
        const removed = comptime std.mem.startsWith(u8, key, "m_Removed");
        const item = prefix ++ key ++ ":\n    - " ++ if (removed) "" else "targetCorrespondingSourceObject: {fileID: 123, guid: srcguid, type: 3}\n      addedObject: {fileID: 40}\n      insertIndex: ";
        const before = item ++ (if (removed) "{fileID: 10, guid: srcguid, type: 3}" else "0") ++ suffix;
        const after = item ++ (if (removed) "{fileID: 20, guid: srcguid, type: 3}" else "1") ++ suffix;
        const same = try root.diffBytesWithAssets(arena, before, before, &assets);
        try testing.expectEqual(@as(usize, 0), same.roots.len);
        for ([_]Assets{ .empty, assets }) |sources| {
            const result = try root.diffBytesWithAssets(arena, before, after, &sources);
            try testing.expectEqual(@as(usize, 1), result.roots.len);
            const rows = result.roots[0].overrides;
            try testing.expectEqual(@as(usize, 1), rows.len);
            try testing.expectEqual(model.Status.modified, rows[0].status);
            if (removed) {
                try testing.expect(std.mem.indexOf(u8, rows[0].label, "#10 → #20") != null);
                try testing.expectEqual(@as(i64, 10), rows[0].before.?.ref.file_id);
                try testing.expectEqual(@as(i64, 20), rows[0].after.?.ref.file_id);
            } else {
                try testing.expectEqualStrings("0", rows[0].before.?.scalar);
                try testing.expectEqualStrings("1", rows[0].after.?.scalar);
            }
        }
    }
}

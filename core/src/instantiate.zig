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
    fd: diffmod.FlatDiff,
    // The arena retains each grown map and array, including its copied slots.
    remaining_slots: usize = 65536,
    // Depth alone cannot bound the product of the sibling counts. Charge each
    // parse, including repeated GUIDs and both sides of a modified instance.
    remaining_bytes: usize = 16 * 1024 * 1024,
    remaining_documents: usize = 32768,

    fn sourceBytes(self: *Ctx, guid: []const u8, side: model.SourceSide) !?[]const u8 {
        if (self.chain.items.len >= model.max_prefab_nesting or inChain(self, guid)) return null;
        if (self.assets.get(guid)) |bytes| return bytes;
        // A nested source may be absent from the original documents. The
        // extension needs its GUID to resolve the path before fetching it.
        try self.guids.put(self.arena, guid, {});
        try self.needed.put(self.arena, guid, side);
        return null;
    }

    fn parseSource(self: *Ctx, bytes: []const u8) !?[]model.Document {
        if (bytes.len > self.remaining_bytes) return error.ExpansionTooLarge;
        self.remaining_bytes -= bytes.len;
        // An unreadable optional source must not hide the original override rows.
        const documents = parser.parse(self.arena, bytes) catch |err| switch (err) {
            error.NestingTooDeep, error.InvalidText, error.DuplicateKey => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (documents.len > self.remaining_documents) return error.ExpansionTooLarge;
        self.remaining_documents -= documents.len;
        return documents;
    }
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
    // Count object edges across source boundaries as well as within one file.
    if (depth >= tree.max_hierarchy_depth) return error.NestingTooDeep;
    for (node.children) |*child| try expandNode(ctx, child, docs, depth + 1);
    if (node.kind != .prefab_instance) return;
    if (node.status == .modified) {
        try expandModified(ctx, node);
        return;
    }
    if (node.status != .added and node.status != .removed) return;
    const guid = node.source_guid orelse return;
    const side: model.SourceSide = if (node.status == .added) .after else .before;
    const bytes = try ctx.sourceBytes(guid, side) orelse return;
    const inst_doc = docs.get(node.file_id) orelse return;

    const src_docs = try ctx.parseSource(bytes) orelse return;
    applyRemovedComponents(inst_doc, src_docs);
    var applied = try applyModifications(ctx, inst_doc, src_docs, guid, .sole);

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
    for (sub.roots) |*r| try expandNode(ctx, r, &sub_docs, if (sub.roots.len == 1) depth else depth + 1);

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

fn expandModified(ctx: *Ctx, node: *model.ObjectDiff) !void {
    const guid = node.source_guid orelse return;
    // Hierarchy changes belong to the containing scene, not the source prefab.
    const placement = @import("tree_hierarchy.zig").placementRows(node.overrides);
    if (placement.len == node.overrides.len) return;
    const before_inst = documentById(ctx.fd.before, node.file_id) orelse return;
    const after_inst = documentById(ctx.fd.after, node.file_id) orelse return;
    // Expansion applies both sets of overrides to a single source. For a
    // replacement, keep the reference change and the original override rows.
    if (diff_overrides.sourceChanged(before_inst, after_inst)) return;
    const bytes = try ctx.sourceBytes(guid, .after) orelse return;
    const src_before = try ctx.parseSource(bytes) orelse return;
    const src_after = try ctx.parseSource(bytes) orelse return;
    applyRemovedComponents(before_inst, src_before);
    applyRemovedComponents(after_inst, src_after);
    const applied = try applyModifications(ctx, after_inst, src_after, guid, .modified);
    const previous = try applyModifications(ctx, before_inst, src_before, guid, .modified);
    // A partial projection could turn a removal into an addition or erase it.
    // The original rows already compare both sides and include structural changes.
    if (applied.count() != prefab.modifications(after_inst).items.len or
        previous.count() != prefab.modifications(before_inst).items.len) return;
    const sub_fd = try diffmod.computeParsed(ctx.arena, src_before, src_after);
    for (sub_fd.unresolved_guids) |g| try ctx.guids.put(ctx.arena, g, {});
    const resolved = try overridesFromResolved(ctx.arena, sub_fd);
    if (resolved.len == 0) return;
    const structural = try diff_overrides.leftoverOverrides(ctx.arena, after_inst, .added, before_inst, &applied);
    node.overrides = try concatOverrides(ctx.arena, placement, try concatOverrides(ctx.arena, resolved, structural));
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
        if (item.ref.guid) |guid| if (!std.mem.eql(u8, guid, prefab.sourceGuid(inst_doc) orelse continue)) continue;
        for (src_docs) |*d| {
            if (d.file_id == item.ref.file_id) d.stripped = true;
        }
    }
}

const AppliedSet = std.StringHashMapUnmanaged(void);
const Projection = enum { sole, modified };

// Apply m_Modifications to the source Document (those whose target.guid is the source guid).
// A fileID that doesn't match directly belongs to a nested instance's namespace: Unity's nested
// fileID is "instance fileID XOR source-internal fileID", so append the XOR-transformed mod to the
// instance's m_Modifications tail to push it down (tail = outer wins last, same as the Inspector).
// A key belongs in the result only if the expanded view can replace the original row.
fn applyModifications(
    ctx: *Ctx,
    inst_doc: *const model.Document,
    src_docs: []model.Document,
    source_guid: []const u8,
    mode: Projection,
) (std.mem.Allocator.Error || error{ExpansionTooLarge})!AppliedSet {
    const arena = ctx.arena;
    var applied: AppliedSet = .empty;
    var nested: std.ArrayList(prefab.Modification) = .empty;
    // Array.size must run before Array.data[i] so later indices exist.
    for ([_]bool{ true, false }) |sizes_only| {
        var iterator = prefab.modifications(inst_doc);
        while (iterator.next()) |modification| {
            const is_size = std.mem.endsWith(u8, modification.property_path, ".Array.size");
            if (is_size != sizes_only) continue;
            const target = modification.target orelse continue;
            const target_guid = target.guid orelse continue;
            if (!std.mem.eql(u8, target_guid, source_guid)) continue;
            var handled = false;
            for (src_docs) |*doc| {
                if (doc.file_id != target.file_id) continue;
                if (!doc.stripped and doc.class_id != 1001) {
                    handled = try setByPropertyPath(arena, doc.body, modification, &ctx.remaining_slots, mode);
                }
                break;
            } else if (modification.effectiveValue() != null) {
                if (mode == .sole or modification.possibleNullReference() != null) try nested.append(arena, modification);
            }
            if (handled) try applied.put(arena, try modification.key(arena), {});
        }
    }
    if (nested.items.len == 0) return applied;
    const instance = try pushDown(arena, src_docs, nested.items) orelse return applied;
    if (mode == .sole) {
        for (nested.items) |modification| try applied.put(arena, try modification.key(arena), {});
    } else {
        // Only the base may know the field type. Keep the outer rows because
        // projecting part of a modified instance could hide a removed override.
        try ctx.chain.append(arena, source_guid);
        defer _ = ctx.chain.pop();
        const guid = prefab.sourceGuid(instance) orelse return applied;
        const bytes = try ctx.sourceBytes(guid, .after) orelse return applied;
        const docs = try ctx.parseSource(bytes) orelse return applied;
        applyRemovedComponents(instance, docs);
        _ = try applyModifications(ctx, instance, docs, guid, .modified);
    }
    return applied;
}

fn pushDown(arena: std.mem.Allocator, src_docs: []model.Document, mods: []const prefab.Modification) !?*const model.Document {
    // XOR converts an ID into a child's namespace, but cannot select the child.
    // Keep ambiguous rows on the parent instead of multiplying them at each level.
    var candidate: ?*model.Document = null;
    for (src_docs) |*doc| {
        if (doc.class_id != 1001 or doc.stripped) continue;
        if (candidate != null) return null;
        candidate = doc;
    }
    const instance = candidate orelse return null;
    const guid = prefab.sourceGuid(instance) orelse return null;
    const list = model.Node.get(instance.body.get("m_Modification"), "m_Modifications") orelse return null;
    if (list.* != .seq) return null;
    // Copy the inherited prefix once. Appending the outer rows last preserves
    // Unity's precedence without retaining a full copy for every override.
    const combined = try arena.alloc(*model.Node, list.seq.len + mods.len);
    @memcpy(combined[0..list.seq.len], list.seq);
    for (combined[list.seq.len..], mods) |*slot, mod| {
        slot.* = try nestedRow(arena, mod.targetFileId() ^ instance.file_id, guid, mod);
    }
    list.seq = combined;
    return instance;
}

fn nestedRow(arena: std.mem.Allocator, inner_id: i64, guid: []const u8, mod: prefab.Modification) !*model.Node {
    const target = try arena.create(model.Node);
    target.* = .{ .ref = .{ .file_id = inner_id, .guid = guid, .type_id = 3 } };
    const property_path_node = try arena.create(model.Node);
    property_path_node.* = .{ .scalar = mod.property_path };
    var entries: std.ArrayList(model.Entry) = .empty;
    try entries.append(arena, .{ .key = "target", .value = target });
    try entries.append(arena, .{ .key = "propertyPath", .value = property_path_node });
    if (mod.value) |v| try entries.append(arena, .{ .key = "value", .value = v });
    if (mod.object_reference) |o| try entries.append(arena, .{ .key = "objectReference", .value = o });
    const item = try arena.create(model.Node);
    item.* = .{ .map = try entries.toOwnedSlice(arena) };
    return item;
}

// Only a successful write can replace the raw override row. Missing intermediate
// fields must not turn an unbounded property path into a synthetic tree.
fn setByPropertyPath(arena: std.mem.Allocator, body: *model.Node, modification: prefab.Modification, remaining_slots: *usize, mode: Projection) !bool {
    const value = modification.effectiveValue() orelse return false;
    if (value.* != .scalar and value.* != .ref) return false;
    var cur = body;
    var it = std.mem.splitScalar(u8, modification.property_path, '.');
    while (it.next()) |seg| {
        if (seg.len == 0) return false;
        if (cur.* == .seq and std.mem.eql(u8, seg, "Array")) {
            const part = it.next() orelse return false;
            if (std.mem.eql(u8, part, "size") and it.peek() == null) {
                const count = std.fmt.parseInt(usize, value.asScalar() orelse return false, 10) catch return false;
                if (count == cur.seq.len) return mode == .sole;
                if (count > cur.seq.len) {
                    if (count > remaining_slots.*) return false;
                    remaining_slots.* -= count;
                }
                try resizeSequence(arena, cur, count);
                return true;
            }
            const indexed = std.mem.cutPrefix(u8, part, "data[") orelse return false;
            const index = std.mem.cutSuffix(u8, indexed, "]") orelse return false;
            const idx = std.fmt.parseInt(usize, index, 10) catch return false;
            if (idx >= cur.seq.len) return false;
            cur = cur.seq[idx];
        } else {
            if (cur.* != .map) return false;
            if (cur.get(seg)) |field| {
                cur = field;
            } else {
                if (it.peek() != null or cur.map.len >= remaining_slots.*) return false;
                remaining_slots.* -= cur.map.len + 1;
                const grown = try arena.alloc(model.Entry, cur.map.len + 1);
                @memcpy(grown[0..cur.map.len], cur.map);
                grown[cur.map.len] = .{ .key = seg, .value = value };
                cur.map = grown;
                return true;
            }
        }
        if (it.peek() == null) {
            // The original rows share this node if full expansion is impossible.
            if (cur.* == .ref) {
                if (modification.possibleNullReference()) |ref| value.* = .{ .ref = ref };
            }
            // Projected values cannot show that inheritance was switched off.
            // Keep the original override when it equals the source value.
            if (mode == .modified and model.Node.eql(cur, value)) return false;
            cur.* = value.*;
            return true;
        }
    }
    return false;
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

    var remaining_slots: usize = 4;
    try testing.expect(try setByPropertyPath(arena, docs[0].body, .init(null, "m_LocalScale.y", &value, null), &remaining_slots, .sole));
    const scale = model.findValue(docs[0].body.map, "m_LocalScale").?;
    try testing.expectEqualStrings("9", scale.get("y").?.scalar);

    // Array.data[i] path (leaf replacement).
    try testing.expect(try setByPropertyPath(arena, docs[0].body, .init(null, "m_Materials.Array.data[1]", &value, null), &remaining_slots, .sole));
    const mats = model.findValue(docs[0].body.map, "m_Materials").?;
    try testing.expectEqualStrings("9", mats.seq[1].scalar);

    // A missing path and an out-of-range index are no-ops (no panic).
    try testing.expect(!try setByPropertyPath(arena, docs[0].body, .init(null, "m_Missing.x", &value, null), &remaining_slots, .sole));
    try testing.expect(!try setByPropertyPath(arena, docs[0].body, .init(null, "m_Materials.Array.data[99]", &value, null), &remaining_slots, .sole));

    var size = model.Node{ .scalar = "3" };
    try testing.expect(try setByPropertyPath(arena, docs[0].body, .init(null, "m_Materials.Array.size", &size, null), &remaining_slots, .sole));
    try testing.expectEqual(@as(usize, 3), model.findValue(docs[0].body.map, "m_Materials").?.seq.len);

    var speed = model.Node{ .scalar = "9" };
    try testing.expect(try setByPropertyPath(arena, docs[0].body, .init(null, "m_Materials.Array.data[2].speed", &speed, null), &remaining_slots, .sole));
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

test "instantiate: cleared references and empty strings keep their source types" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var assets: Assets = .empty;
    try assets.put(arena, "src", "--- !u!114 &5\nMonoBehaviour:\n  targets:\n  - {fileID: 5}\n  note: ready\n  priority: 2\n");
    const header = "--- !u!1001 &1\nPrefabInstance:\n  m_SourcePrefab: {fileID: 100100000, guid: src, type: 3}\n  m_Modification:\n    m_Modifications:";
    const target = "\n    - target: {fileID: 5, guid: src, type: 3}\n      propertyPath: ";
    // Unity writes the same pair for both edits. Only the source can tell them apart.
    const clear = "\n      value:\n      objectReference: {fileID: 0}";
    const before = header ++ " []\n";
    const changes = header ++ target ++ "targets.Array.data[0]" ++ clear ++ target ++ "note" ++ clear;
    const after = changes ++ "\n";
    const diff = try root.diffBytesWithAssets(arena, before, after, &assets);
    const rows = diff.roots[0].overrides;
    try testing.expectEqual(2, rows.len);
    try testing.expectEqualStrings("Targets[0]", rows[0].label);
    try testing.expectEqual(model.Ref{ .file_id = 0 }, model.Node.asRef(rows[0].after));
    try testing.expectEqualStrings("", rows[1].after.?.scalar);

    // An explicit override equal to its source keeps the original override rows.
    const explicit = changes ++ target ++ "priority\n      value: 2\n";
    const reverse = try root.diffBytesWithAssets(arena, explicit, before, &assets);
    const removed = reverse.roots[0].overrides;
    try testing.expectEqual(model.Status.removed, removed[0].status);
    try testing.expectEqual(model.Ref{ .file_id = 0 }, model.Node.asRef(removed[0].before));
    const unresolved = try root.diffBytes(arena, before, after);
    try testing.expectEqualStrings("", unresolved.roots[0].overrides[0].after.?.scalar);
}

test "instantiate: a modified variant can clear a reference inherited through another variant" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var assets: Assets = .empty;
    try assets.put(arena, "middle", "--- !u!1001 &100\nPrefabInstance:\n  m_SourcePrefab: {fileID: 100100000, guid: base, type: 3}\n  m_Modification:\n    m_Modifications: []\n");
    const header = "--- !u!1001 &1\nPrefabInstance:\n  m_SourcePrefab: {fileID: 100100000, guid: middle, type: 3}\n  m_Modification:\n    m_Modifications:";
    const before = header ++ " []\n";
    // Only the base knows that the target (100 XOR 5) holds a reference.
    const after = header ++ "\n    - target: {fileID: 97, guid: middle, type: 3}\n      propertyPath: asset\n      value:\n      objectReference: {fileID: 0}\n";
    const partial = try root.diffBytesWithAssets(arena, before, after, &assets);
    try testing.expectEqualStrings("", partial.roots[0].overrides[0].after.?.scalar);
    try testing.expectEqual(1, partial.needed_sources.len);
    try testing.expectEqualStrings("base", partial.needed_sources[0].guid);
    try testing.expectEqual(model.SourceSide.after, partial.needed_sources[0].side);
    try testing.expectEqualStrings("base", partial.unresolved_guids[partial.unresolved_guids.len - 1]);

    try assets.put(arena, "base", "--- !u!114 &5\nMonoBehaviour:\n  asset: {fileID: 5}\n");
    const diff = try root.diffBytesWithAssets(arena, before, after, &assets);
    try testing.expectEqual(0, diff.needed_sources.len);
    try testing.expectEqual(1, diff.roots[0].overrides.len);
    try testing.expectEqual(model.Ref{ .file_id = 0 }, model.Node.asRef(diff.roots[0].overrides[0].after));
}

test "instantiate: resolving a source cannot hide changes to an out-of-range item" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var assets: Assets = .empty;
    try assets.put(arena, "src", "--- !u!114 &5\nMonoBehaviour:\n  items: []\n");
    // A different revision of the source may no longer contain the overridden item.
    const header = "--- !u!1001 &1\nPrefabInstance:\n  m_SourcePrefab: {fileID: 100100000, guid: src, type: 3}\n  m_Modification:\n";
    const item = header ++ "    m_Modifications:\n    - target: {fileID: 5, guid: src, type: 3}\n      propertyPath: items.Array.data[3]\n      value: ";
    const before = item ++ "7\n";
    const changed = try root.diffBytesWithAssets(arena, before, item ++ "8\n", &assets);
    try testing.expectEqual(1, changed.roots[0].overrides.len);
    const row = changed.roots[0].overrides[0];
    try testing.expectEqual(model.Status.modified, row.status);
    try testing.expectEqualStrings("7", row.before.?.scalar);
    try testing.expectEqualStrings("8", row.after.?.scalar);
    const removed = try root.diffBytesWithAssets(arena, before, header ++ "    m_Modifications: []\n", &assets);
    try testing.expectEqual(1, removed.roots[0].overrides.len);
    try testing.expectEqual(model.Status.removed, removed.roots[0].overrides[0].status);
    const added = try root.diffBytesWithAssets(arena, "", before, &assets);
    try testing.expectEqual(1, added.roots[0].overrides.len);
    try testing.expectEqualStrings("7", added.roots[0].overrides[0].after.?.scalar);
}

test "instantiate: large array sizes remain visible without allocating the requested array" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var assets: Assets = .empty;
    try assets.put(arena, "src", "--- !u!114 &5\nMonoBehaviour:\n  items: []\n");
    const variant = "--- !u!1001 &1\nPrefabInstance:\n  m_SourcePrefab: {fileID: 100100000, guid: src, type: 3}\n  m_Modification:\n    m_Modifications:\n    - target: {fileID: 5, guid: src, type: 3}\n      propertyPath: items.Array.size\n      value: 2147483647\n";
    // An integer in a small input must not reserve gigabytes for the Inspector.
    var buffer: [65536]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const result = try root.diffBytesWithAssets(fixed.allocator(), "", variant, &assets);
    try testing.expectEqual(1, result.roots[0].overrides.len);
    try testing.expectEqualStrings("2147483647", result.roots[0].overrides[0].after.?.scalar);
}

test "instantiate: file IDs belong to their source asset" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    // Assets from different projects or nested prefabs can reuse a file ID.
    const before = "--- !u!1001 &1\nPrefabInstance:\n  m_SourcePrefab: {fileID: 100100000, guid: src, type: 3}\n  m_Modification:\n    m_Modifications:\n    - target: {fileID: 5, guid: src, type: 3}\n      propertyPath: size\n      value: 8\n";
    const after = before ++ "    - target: {fileID: 5, guid: other, type: 3}\n      propertyPath: size\n      value: 8\n";
    var assets: Assets = .empty;
    try assets.put(arena, "src", "--- !u!114 &5\nMonoBehaviour:\n  size: 4\n");
    const result = try root.diffBytesWithAssets(arena, before, after, &assets);
    try testing.expectEqual(1, result.roots.len);
    try testing.expectEqual(1, result.roots[0].overrides.len);
    try testing.expectEqual(model.Status.added, result.roots[0].overrides[0].status);
    // Even equal values belong to separate targets: only the local one can
    // become a component field. The other must remain an override row.
    const single = try root.diffBytesWithAssets(arena, "", after, &assets);
    try testing.expectEqual(1, single.roots[0].components.len);
    try testing.expectEqualStrings("8", single.roots[0].components[0].fields[0].after.?.scalar);
    try testing.expectEqual(1, single.roots[0].overrides.len);
    try testing.expectEqualStrings("8", single.roots[0].overrides[0].after.?.scalar);
}

test "an explicit override of the inherited value stays visible next to another edit" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var assets: Assets = .empty;
    try assets.put(arena, "src", "--- !u!114 &5\nMonoBehaviour:\n  size: 4\n  speed: 7\n");
    const header = "--- !u!1001 &1\nPrefabInstance:\n  m_SourcePrefab: {fileID: 100100000, guid: src, type: 3}\n  m_Modification:\n    m_Modifications:";
    const target = "\n    - target: {fileID: 5, guid: src, type: 3}\n      propertyPath: ";
    const before = header ++ " []\n";
    const after = header ++ target ++ "size\n      value: 4" ++ target ++ "speed\n      value: 9\n";
    // A future edit to the source changes an inherited value but not an explicit override.
    const added = try root.diffBytesWithAssets(arena, before, after, &assets);
    try testing.expectEqual(2, added.roots[0].overrides.len);
    try testing.expectEqual(model.Status.added, added.roots[0].overrides[0].status);
    try testing.expectEqualStrings("4", added.roots[0].overrides[0].after.?.scalar);
    const removed = try root.diffBytesWithAssets(arena, after, before, &assets);
    try testing.expectEqual(2, removed.roots[0].overrides.len);
    try testing.expectEqual(model.Status.removed, removed.roots[0].overrides[0].status);
}

test "expansion counts each use of the same prefab against the diff budget" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    // Siblings share the source bytes, but each needs its own mutable documents.
    const source = try arena.alloc(u8, 1024 * 1024);
    @memset(source, ' ');
    const header = "--- !u!1 &1\nGameObject:\n  m_Name: Child\n#";
    @memcpy(source[0..header.len], header);
    var assets: Assets = .empty;
    try assets.put(arena, "src", source);
    var scene = std.Io.Writer.Allocating.init(arena);
    for (1..18) |id| try scene.writer.print("--- !u!1001 &{d}\nPrefabInstance:\n  m_SourcePrefab: {{fileID: 100100000, guid: src, type: 3}}\n", .{id});
    try testing.expectError(error.ExpansionTooLarge, root.diffBytesWithAssets(arena, "", scene.written(), &assets));
}

test "instantiate: an ambiguous override stays on the parent instead of appearing on every child" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    // An XOR-derived ID alone cannot identify which child owns the property.
    const outer =
        \\--- !u!1001 &1
        \\PrefabInstance:
        \\  m_SourcePrefab: {fileID: 100100000, guid: parent, type: 3}
        \\  m_Modification:
        \\    m_Modifications:
        \\    - target: {fileID: 76, guid: parent, type: 3}
        \\      propertyPath: score
        \\      value: 9
    ;
    const children =
        \\--- !u!1001 &100
        \\PrefabInstance:
        \\  m_SourcePrefab: {fileID: 100100000, guid: first, type: 3}
        \\  m_Modification:
        \\    m_Modifications: []
        \\--- !u!1001 &200
        \\PrefabInstance:
        \\  m_SourcePrefab: {fileID: 100100000, guid: second, type: 3}
        \\  m_Modification:
        \\    m_Modifications: []
    ;
    var assets: Assets = .empty;
    try assets.put(arena, "parent", children);
    const result = try root.diffBytesWithAssets(arena, "", outer, &assets);
    const parent = result.roots[0];
    try testing.expectEqual(1, parent.overrides.len);
    try testing.expectEqualStrings("9", parent.overrides[0].after.?.scalar);
    try testing.expectEqual(2, parent.children.len);
    for (parent.children) |child| try testing.expectEqual(0, child.overrides.len);
}

test "instantiate: projecting many overrides keeps each value within a bounded workspace" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var outer = std.Io.Writer.Allocating.init(arena);
    try outer.writer.writeAll("--- !u!1001 &1\nPrefabInstance:\n  m_SourcePrefab: {fileID: 100100000, guid: parent, type: 3}\n  m_Modification:\n    m_Modifications:\n");
    for (0..2048) |i| try outer.writer.print("    - target: {{fileID: 76, guid: parent, type: 3}}\n      propertyPath: score{d}\n      value: {d}\n", .{ i, i });
    var assets: Assets = .empty;
    try assets.put(arena, "parent", "--- !u!1001 &100\nPrefabInstance:\n  m_SourcePrefab: {fileID: 100100000, guid: base, type: 3}\n  m_Modification:\n    m_Modifications: []\n");
    try assets.put(arena, "base", "--- !u!114 &40\nMonoBehaviour:\n  score0: -1\n");
    // Reallocating the entire list and map for every property retains over
    // 60 MiB in the arena for less than 200 KiB of input.
    const storage = try testing.allocator.alloc(u8, 16 * 1024 * 1024);
    defer testing.allocator.free(storage);
    var fixed = std.heap.FixedBufferAllocator.init(storage);
    const result = try root.diffBytesWithAssets(fixed.allocator(), "", outer.written(), &assets);
    const instance = result.roots[0];
    try testing.expectEqual(1, instance.components.len);
    const fields = instance.components[0].fields;
    try testing.expectEqual(2048, fields.len + instance.overrides.len);
    for (fields, 0..) |field, i| {
        try testing.expectEqual(i, try std.fmt.parseInt(usize, field.after.?.scalar, 10));
    }
    for (instance.overrides, fields.len..) |row, i| {
        try testing.expectEqual(i, try std.fmt.parseInt(usize, row.after.?.scalar, 10));
    }
}

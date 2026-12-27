const std = @import("std");
pub const model = @import("model.zig");
pub const source = @import("source.zig");
pub const json = @import("json.zig");
pub const merge = @import("merge.zig");
pub const merge_value = @import("merge_value.zig");
pub const merge_context = @import("merge_context.zig");

const assets_tlv = @import("assets_tlv.zig");
const classid = @import("classid.zig");
const parser = @import("parser.zig");
const diff = @import("diff.zig");
const diff_overrides = @import("diff_overrides.zig");
const tree = @import("tree.zig");
const tree_chain = @import("tree_chain.zig");
const tree_order = @import("tree_order.zig");
const inspector = @import("inspector.zig");
const perf = @import("perf.zig");
const instantiate = @import("instantiate.zig");
const prefab = @import("prefab.zig");

pub const Assets = prefab.Assets;
pub const displayPropertyPath = inspector.displayPath;
pub const isHiddenPropertyPath = inspector.isHidden;
pub const isUnityYaml = parser.isUnityYaml;
pub const DiffError = parser.ReadError || error{ DuplicateFileId, CyclicHierarchy, ExpansionTooLarge };
pub const JsonError = DiffError || std.Io.Writer.Error;
const no_assets: Assets = .empty;

pub fn diffBytes(
    arena: std.mem.Allocator,
    before_src: []const u8,
    after_src: []const u8,
) DiffError!model.DiffResult {
    return diffBytesWithAssets(arena, before_src, after_src, &no_assets);
}

// Supplied source bytes expand prefab instance contents in the diff tree.
// Missing source GUIDs appear in needed_sources so the host can load them.
pub fn diffBytesWithAssets(
    arena: std.mem.Allocator,
    before_src: []const u8,
    after_src: []const u8,
    assets: *const Assets,
) DiffError!model.DiffResult {
    const fd = try diff.compute(arena, before_src, after_src);
    var res = try tree.build(arena, fd);
    try instantiate.expand(arena, &res, fd, assets);
    return res;
}

pub fn diffToJson(
    arena: std.mem.Allocator,
    before_src: []const u8,
    after_src: []const u8,
) JsonError![]u8 {
    return diffToJsonWithAssets(arena, before_src, after_src, &no_assets);
}

pub fn diffToJsonWithAssets(
    arena: std.mem.Allocator,
    before_src: []const u8,
    after_src: []const u8,
    assets: *const Assets,
) JsonError![]u8 {
    const res = try diffBytesWithAssets(arena, before_src, after_src, assets);
    return json.serialize(arena, res, null);
}

test {
    std.testing.refAllDecls(@This());
    // refAllDecls only references pub decls; reference the internal modules
    // explicitly so their tests are still discovered.
    _ = assets_tlv;
    _ = classid;
    _ = parser;
    _ = diff;
    _ = diff_overrides;
    _ = tree;
    _ = tree_chain;
    _ = tree_order;
    _ = inspector;
    _ = perf;
    _ = instantiate;
    _ = prefab;
    _ = @import("source.zig");
    _ = @import("merge_model.zig");
    _ = @import("merge_properties.zig");
    _ = @import("merge_identity.zig");
    _ = @import("merge_order.zig");
    _ = @import("merge_planner.zig");
    _ = @import("merge_apply.zig");
    _ = @import("merge_validate.zig");
    _ = @import("merge_fixture_test.zig");
    _ = @import("fixture_test.zig");
    _ = @import("yaml_scalar.zig");
    _ = @import("merge_dictionary.zig");
}

test "a diff cannot emit invalid JSON text from a changed asset" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const header = "--- !u!114 &1\nMonoBehaviour:\n  field: ";
    // Consumers cannot distinguish an unreadable report from a missing change.
    try std.testing.expectError(error.InvalidText, diffToJson(memory.allocator(), header ++ "before\n", header ++ "bad\xff\n"));
    try std.testing.expectError(error.InvalidText, diffToJson(memory.allocator(), header ++ "bad\x00\n", header ++ "after\n"));
}

test "a second spelling of a field cannot disappear from the JSON diff" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const before = "--- !u!114 &1\nMonoBehaviour:\n  score: 1\n";
    // Matching only the first score would incorrectly report an empty diff.
    try std.testing.expectError(error.DuplicateKey, diffToJson(memory.allocator(), before, before ++ "  'score': 2\n"));
}

test "a user record with a fileID field still shows its other changes" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    // A serialized record can use the same name as a Unity reference. Treating
    // the entire record as a pointer would silently discard the score field.
    const header = "--- !u!114 &1\nMonoBehaviour:\n  record:\n    fileID: 2\n    score: ";
    const result = try diffBytes(memory.allocator(), header ++ "1\n", header ++ "2\n");
    try std.testing.expectEqual(1, result.loose.len);
    try std.testing.expectEqualStrings("Record.Score", result.loose[0].fields[0].path);
    try std.testing.expectEqualStrings("2", result.loose[0].fields[0].after.?.scalar);
}

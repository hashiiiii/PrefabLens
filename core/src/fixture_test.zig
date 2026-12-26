// Integration tests against real data from the verification PR (hashiiiii/unity-yaml-playground#1).
// Expected values are the approved reference mocks for the inspector diff model.
const std = @import("std");
const root = @import("root.zig");
const model = @import("model.zig");
const testing = std.testing;

const plane_before = @embedFile("testdata/plane_before.prefab");
const plane_after = @embedFile("testdata/plane_after.prefab");
const cylinder_before = @embedFile("testdata/cylinder_before.prefab");
const cylinder_after = @embedFile("testdata/cylinder_after.prefab");
const cylinder_variant_after = @embedFile("testdata/cylinder_variant_after.prefab");

fn childByName(o: model.ObjectDiff, name: []const u8) ?model.ObjectDiff {
    for (o.children) |c| if (std.mem.eql(u8, c.name, name)) return c;
    return null;
}

test "fixture: Plane.prefab shows both cylinder instances under Plane" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const res = try root.diffBytes(arena, plane_before, plane_after);

    // stripped Transform and PrefabInstance do not leak into loose.
    try testing.expectEqual(@as(usize, 0), res.loose.len);
    try testing.expectEqual(@as(usize, 1), res.roots.len);
    const plane = res.roots[0];
    try testing.expectEqualStrings("Plane", plane.name);

    // Added Cylinder Variant: all recorded placement shown, including defaults.
    const variant = childByName(plane, "Cylinder Variant").?;
    try testing.expectEqual(model.ObjectKind.prefab_instance, variant.kind);
    try testing.expectEqual(model.Status.added, variant.status);
    try testing.expectEqual(@as(usize, 3), variant.overrides.len);
    try testing.expectEqualStrings("Transform", variant.overrides[0].group);
    try testing.expectEqualStrings("Position", variant.overrides[0].label);
    try testing.expectEqualStrings("(2.03, 3.63, 1.11797)", variant.overrides[0].after.?.scalar);
    try testing.expectEqualStrings("Rotation", variant.overrides[1].label);
    try testing.expectEqualStrings("(0, 0, 0, 1)", variant.overrides[1].after.?.scalar);
    try testing.expectEqualStrings("GameObject", variant.overrides[2].group);
    try testing.expectEqualStrings("Name", variant.overrides[2].label);
    try testing.expectEqualStrings("Cylinder Variant", variant.overrides[2].after.?.scalar);

    // Modified Cylinder: only the single Position.x override.
    const cylinder = childByName(plane, "Cylinder").?;
    try testing.expectEqual(model.ObjectKind.prefab_instance, cylinder.kind);
    try testing.expectEqual(model.Status.modified, cylinder.status);
    try testing.expectEqual(@as(usize, 1), cylinder.overrides.len);
    try testing.expectEqualStrings("Transform", cylinder.overrides[0].group);
    try testing.expectEqualStrings("Position.x", cylinder.overrides[0].label);
    try testing.expectEqualStrings("0.41646004", cylinder.overrides[0].before.?.scalar);
    try testing.expectEqualStrings("1", cylinder.overrides[0].after.?.scalar);
}

test "fixture: Cylinder.prefab shows added script and transform change" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const res = try root.diffBytes(arena, cylinder_before, cylinder_after);
    try testing.expectEqual(@as(usize, 1), res.roots.len);
    const go = res.roots[0];
    try testing.expectEqualStrings("Cylinder", go.name);

    var saw_script = false;
    var saw_transform = false;
    for (go.components) |c| {
        if (c.class_id == 114) {
            saw_script = true;
            try testing.expectEqual(model.Status.added, c.status);
            try testing.expectEqualStrings("Cylinder1", c.class_name.?);
            // The added component enumerates its initial values in full (not empty).
            try testing.expect(c.fields.len != 0);
        }
        if (c.class_id == 4) {
            saw_transform = true;
            try testing.expectEqual(@as(usize, 1), c.fields.len);
            try testing.expectEqualStrings("Position.x", c.fields[0].path);
            try testing.expectEqualStrings("0.64596", c.fields[0].before.?.scalar);
            try testing.expectEqualStrings("1", c.fields[0].after.?.scalar);
        }
    }
    try testing.expect(saw_script and saw_transform);
}

test "fixture: new Cylinder Variant.prefab shows all recorded placement values" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const res = try root.diffBytes(arena, "", cylinder_variant_after);
    try testing.expectEqual(@as(usize, 1), res.roots.len);
    const inst = res.roots[0];
    try testing.expectEqual(model.ObjectKind.prefab_instance, inst.kind);
    try testing.expectEqualStrings("Cylinder Variant", inst.name);
    try testing.expectEqual(model.Status.added, inst.status);
    // Placement recorded in the file is all emitted, even at defaults.
    // The only omission is EulerAnglesHint (hidden); m_Name appears as a GameObject row.
    try testing.expectEqual(@as(usize, 4), inst.overrides.len);
    try testing.expectEqualStrings("Position", inst.overrides[0].label);
    try testing.expectEqualStrings("(0, 0, 0)", inst.overrides[0].after.?.scalar);
    try testing.expectEqualStrings("Rotation", inst.overrides[1].label);
    try testing.expectEqualStrings("(0, 0, 0, 1)", inst.overrides[1].after.?.scalar);
    try testing.expectEqualStrings("Scale.y", inst.overrides[2].label);
    try testing.expectEqualStrings("2", inst.overrides[2].after.?.scalar);
    try testing.expectEqualStrings("GameObject", inst.overrides[3].group);
    try testing.expectEqualStrings("Name", inst.overrides[3].label);
    try testing.expectEqualStrings("Cylinder Variant", inst.overrides[3].after.?.scalar);
}

test "fixture: deleted Cylinder Variant.prefab mirrors the added enumeration" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Mirror of added (the previous test) minus the Name row: removed omits Name via shouldEmitNameOverride.
    const res = try root.diffBytes(arena, cylinder_variant_after, "");
    try testing.expectEqual(@as(usize, 1), res.roots.len);
    const inst = res.roots[0];
    try testing.expectEqual(model.ObjectKind.prefab_instance, inst.kind);
    try testing.expectEqualStrings("Cylinder Variant", inst.name);
    try testing.expectEqual(model.Status.removed, inst.status);
    try testing.expectEqual(@as(usize, 3), inst.overrides.len);
    try testing.expectEqualStrings("Position", inst.overrides[0].label);
    try testing.expectEqualStrings("(0, 0, 0)", inst.overrides[0].before.?.scalar);
    try testing.expectEqualStrings("Rotation", inst.overrides[1].label);
    try testing.expectEqualStrings("(0, 0, 0, 1)", inst.overrides[1].before.?.scalar);
    try testing.expectEqualStrings("Scale.y", inst.overrides[2].label);
    try testing.expectEqualStrings("2", inst.overrides[2].before.?.scalar);
}

test "fixture: variant merged with source shows Scale (1, 2, 1) and all components" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Supplying the source (equivalent to Cylinder.prefab) yields the same merged state as the Inspector.
    var assets: root.Assets = .empty;
    try assets.put(arena, "05ba59bdbdf954600a21005e3b7bf963", cylinder_after);
    const res = try root.diffBytesWithAssets(arena, "", cylinder_variant_after, &assets);
    try testing.expectEqual(@as(usize, 0), res.needed_sources.len);
    try testing.expectEqual(@as(usize, 1), res.roots.len);
    const inst = res.roots[0];
    try testing.expectEqualStrings("Cylinder Variant", inst.name);
    try testing.expectEqual(model.Status.added, inst.status);
    // Expansion succeeds: overrides vanish, all source components appear as added.
    try testing.expectEqual(@as(usize, 0), inst.overrides.len);
    var saw: [4]bool = @splat(false); // Transform / MeshFilter / MeshRenderer / CapsuleCollider
    for (inst.components) |c| {
        try testing.expectEqual(model.Status.added, c.status);
        switch (c.class_id) {
            4 => {
                saw[0] = true;
                // Overrides applied: Scale.y=2 becomes (1, 2, 1), Position is (0, 0, 0).
                var saw_scale = false;
                var saw_pos = false;
                for (c.fields) |f| {
                    if (std.mem.eql(u8, f.path, "Scale")) {
                        saw_scale = true;
                        try testing.expectEqualStrings("(1, 2, 1)", f.after.?.scalar);
                    }
                    if (std.mem.eql(u8, f.path, "Position")) {
                        saw_pos = true;
                        try testing.expectEqualStrings("(0, 0, 0)", f.after.?.scalar);
                    }
                }
                try testing.expect(saw_scale and saw_pos);
            },
            33 => saw[1] = true,
            23 => saw[2] = true,
            136 => saw[3] = true,
            else => {},
        }
    }
    for (saw) |s| try testing.expect(s);
}

test "fixture: Plane variant instance merges nested sources with outer placement" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Two-level resolution: Plane -> Cylinder Variant.prefab -> Cylinder.prefab.
    // Plane's placement (2.03, 3.63, 1.11797) reaches the Transform via XOR push-down,
    // and Scale keeps the variant's override (1, 2, 1) = the same merge as the Inspector.
    var assets: root.Assets = .empty;
    try assets.put(arena, "b01772ea746dd4b869440c40c8b1f48e", cylinder_variant_after);
    try assets.put(arena, "05ba59bdbdf954600a21005e3b7bf963", cylinder_after);
    const res = try root.diffBytesWithAssets(arena, plane_before, plane_after, &assets);
    try testing.expectEqual(@as(usize, 0), res.needed_sources.len);
    const plane = res.roots[0];
    const variant = childByName(plane, "Cylinder Variant").?;
    try testing.expectEqual(model.Status.added, variant.status);
    // No duplicate node; all overrides are applied and none remain as rows.
    try testing.expectEqual(@as(usize, 0), variant.children.len);
    try testing.expectEqual(@as(usize, 0), variant.overrides.len);
    var saw_transform = false;
    for (variant.components) |c| {
        if (c.class_id != 4) continue;
        saw_transform = true;
        var saw_pos = false;
        var saw_scale = false;
        for (c.fields) |f| {
            if (std.mem.eql(u8, f.path, "Position")) {
                saw_pos = true;
                try testing.expectEqualStrings("(2.03, 3.63, 1.11797)", f.after.?.scalar);
            }
            if (std.mem.eql(u8, f.path, "Scale")) {
                saw_scale = true;
                try testing.expectEqualStrings("(1, 2, 1)", f.after.?.scalar);
            }
        }
        try testing.expect(saw_pos and saw_scale);
    }
    try testing.expect(saw_transform);
}

// ---- UnityYAML assets other than prefab/scene (.mat / .controller) ----
// core does not look at extensions, so these already diff. This is the regression point that pins that guarantee.

const material_before = @embedFile("testdata/material_before.mat");
const material_after = @embedFile("testdata/material_after.mat");
const animator_before = @embedFile("testdata/animator_before.controller");
const animator_after = @embedFile("testdata/animator_after.controller");

test "fixture: .mat diffs as a loose Material with nested property paths" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const res = try root.diffBytes(arena, material_before, material_after);

    // No GameObject hierarchy, so roots is empty and the Material itself is a single loose entry.
    try testing.expectEqual(@as(usize, 0), res.roots.len);
    try testing.expectEqual(@as(usize, 1), res.loose.len);
    const mat = res.loose[0];
    try testing.expectEqual(@as(u32, 21), mat.class_id);
    try testing.expectEqualStrings("Material", mat.type_name);
    try testing.expectEqual(model.Status.modified, mat.status);

    // Two changes under m_SavedProperties appear with Inspector-style paths.
    try testing.expectEqual(@as(usize, 2), mat.fields.len);
    try testing.expectEqualStrings("Saved Properties.Floats[1]._Metallic", mat.fields[0].path);
    try testing.expectEqualStrings("0", mat.fields[0].before.?.scalar);
    try testing.expectEqualStrings("0.75", mat.fields[0].after.?.scalar);
    try testing.expectEqualStrings("Saved Properties.Colors[0]._Color.r", mat.fields[1].path);
    try testing.expectEqualStrings("1", mat.fields[1].before.?.scalar);
    try testing.expectEqualStrings("0.5", mat.fields[1].after.?.scalar);
}

test "fixture: .controller shows only the changed AnimatorState" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const res = try root.diffBytes(arena, animator_before, animator_after);

    // Of the 3 documents (State / StateMachine / Controller), only State changed.
    try testing.expectEqual(@as(usize, 0), res.roots.len);
    try testing.expectEqual(@as(usize, 1), res.loose.len);
    const state = res.loose[0];
    // 1102 resolves to AnimatorState via the classid.zig table.
    try testing.expectEqual(@as(u32, 1102), state.class_id);
    try testing.expectEqualStrings("AnimatorState", state.type_name);
    try testing.expectEqual(model.Status.modified, state.status);

    try testing.expectEqual(@as(usize, 2), state.fields.len);
    try testing.expectEqualStrings("Name", state.fields[0].path);
    try testing.expectEqualStrings("Idle", state.fields[0].before.?.scalar);
    try testing.expectEqualStrings("Idle Fast", state.fields[0].after.?.scalar);
    try testing.expectEqualStrings("Speed", state.fields[1].path);
    try testing.expectEqualStrings("1", state.fields[1].before.?.scalar);
    try testing.expectEqualStrings("2", state.fields[1].after.?.scalar);
}

// Unity folds a long serialized line onto a following, deeper-indented line (issue #328).
// These pairs came out of Unity 6000.0.82f1; each differs in exactly one value that sits in
// the same document as a folded line, and the diff used to come out empty.

const folded_flow_before = @embedFile("testdata/folded_flow_before.prefab");
const folded_flow_after = @embedFile("testdata/folded_flow_after.prefab");
const folded_string_before = @embedFile("testdata/folded_string_before.prefab");
const folded_string_after = @embedFile("testdata/folded_string_after.prefab");

test "fixture: override whose target flow mapping is folded still diffs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Saved with Serialize Inline Mappings On One Line off: the modification's `target:`
    // folds after the guid, and so does the stripped Transform's source object.
    const res = try root.diffBytes(arena, folded_flow_before, folded_flow_after);

    try testing.expectEqual(@as(usize, 0), res.loose.len);
    try testing.expectEqual(@as(usize, 1), res.roots.len);
    const parent = res.roots[0];
    try testing.expectEqualStrings("Parent", parent.name);
    try testing.expectEqual(@as(usize, 1), parent.children.len);
    const instance = parent.children[0];
    try testing.expectEqual(model.ObjectKind.prefab_instance, instance.kind);
    try testing.expectEqual(model.Status.modified, instance.status);
    try testing.expectEqual(@as(usize, 1), instance.overrides.len);
    try testing.expectEqualStrings("Transform", instance.overrides[0].group);
    try testing.expectEqualStrings("Position.x", instance.overrides[0].label);
    try testing.expectEqualStrings("1", instance.overrides[0].before.?.scalar);
    try testing.expectEqualStrings("2", instance.overrides[0].after.?.scalar);
}

test "fixture: GameObject whose long name is folded still diffs its later fields" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Saved with the project defaults: only the 85-character m_Name folds, between two
    // words. The m_IsActive change below it in the same document is the diff.
    const res = try root.diffBytes(arena, folded_string_before, folded_string_after);

    try testing.expectEqual(@as(usize, 0), res.loose.len);
    try testing.expectEqual(@as(usize, 1), res.roots.len);
    const parent = res.roots[0];
    try testing.expectEqualStrings("Parent", parent.name);
    try testing.expectEqual(@as(usize, 1), parent.children.len);
    const spawner = parent.children[0];
    try testing.expectEqualStrings(
        "Spawner Root For The Long Level Section That Definitely Needs A Very Long Name Indeed",
        spawner.name,
    );
    try testing.expectEqual(model.Status.modified, spawner.status);
    // A GameObject's own field changes surface as its "GameObject" override group.
    try testing.expectEqual(@as(usize, 0), spawner.components.len);
    try testing.expectEqual(@as(usize, 1), spawner.overrides.len);
    try testing.expectEqualStrings("GameObject", spawner.overrides[0].group);
    try testing.expectEqualStrings("Active", spawner.overrides[0].label);
    try testing.expectEqualStrings("1", spawner.overrides[0].before.?.scalar);
    try testing.expectEqualStrings("0", spawner.overrides[0].after.?.scalar);
}

test "fixture: quoted array changes include the entire scalar and folded continuation" {
    // Unity 6000.5.2f1 saved these ScriptableObjects. Only the array element changes;
    // the folded pair changes only on its continuation line, which used to disappear from the diff.
    const cases = [_]struct {
        before: []const u8,
        after: []const u8,
        before_value: []const u8,
        after_value: []const u8,
    }{
        .{
            .before = @embedFile("testdata/quoted_array_before.asset"),
            .after = @embedFile("testdata/quoted_array_after.asset"),
            .before_value = "foo: hoge:bar",
            .after_value = "foo: hoge:BAZ",
        },
        .{
            .before = @embedFile("testdata/folded_quoted_array_before.asset"),
            .after = @embedFile("testdata/folded_quoted_array_after.asset"),
            .before_value = "prefix: A long string that contains several words and reaches the line width limit with enough characters",
            .after_value = "prefix: A long string that contains several words and reaches the line width limit with enough CHARACTERS",
        },
    };
    for (cases) |case| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();

        const res = try root.diffBytes(arena_state.allocator(), case.before, case.after);

        try testing.expectEqual(@as(usize, 0), res.roots.len);
        try testing.expectEqual(@as(usize, 1), res.loose.len);
        try testing.expectEqual(@as(usize, 1), res.loose[0].fields.len);
        const field = res.loose[0].fields[0];
        try testing.expectEqualStrings("Texts[0]", field.path);
        try testing.expectEqual(model.Status.modified, field.status);
        try testing.expectEqualStrings(case.before_value, field.before.?.scalar);
        try testing.expectEqualStrings(case.after_value, field.after.?.scalar);
    }
}

test "fixture: reparenting remains visible under the new parent without child-list noise" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const before = @embedFile("testdata/merge/reparent-one-side/base.prefab");
    const after = @embedFile("testdata/merge/reparent-one-side/theirs.prefab");
    const res = try root.diffBytes(arena, before, after);
    try testing.expectEqual(@as(usize, 1), res.roots.len);
    // Both parent lists changed, but only Child moved.
    try testing.expectEqual(@as(usize, 1), res.roots[0].children.len);
    const parent = res.roots[0].children[0];
    try testing.expectEqualStrings("Parent B", parent.name);
    try testing.expectEqual(model.Status.unchanged, parent.status);
    try testing.expectEqual(@as(usize, 1), parent.children.len);
    const child = parent.children[0];
    try testing.expectEqualStrings("Child", child.name);
    try testing.expectEqual(model.Status.modified, child.status);
    try testing.expectEqual(@as(usize, 1), child.overrides.len);
    const change = child.overrides[0];
    try testing.expectEqualStrings("Parent", change.label);
    try testing.expectEqualStrings("Parent A", change.before.?.scalar);
    try testing.expectEqualStrings("Parent B", change.after.?.scalar);
}

test "fixture: sibling indices reflect swaps but not shifts caused by membership changes" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const before = @embedFile("testdata/merge/sequence-reorder-one-side/base.prefab");
    const after = @embedFile("testdata/merge/sequence-reorder-one-side/ours.prefab");
    const res = try root.diffBytes(arena, before, after);
    try testing.expectEqual(@as(usize, 1), res.roots.len);
    const children = res.roots[0].children;
    // Preserve the new Unity order, pruning C rather than reporting all three children.
    try testing.expectEqual(@as(usize, 2), children.len);
    for (children, [_][]const u8{ "B", "A" }, [_][]const u8{ "1", "0" }, [_][]const u8{ "0", "1" }) |child, name, from, to| {
        try testing.expectEqualStrings(name, child.name);
        try testing.expectEqual(@as(usize, 1), child.overrides.len);
        const change = child.overrides[0];
        try testing.expectEqualStrings("Sibling Index", change.label);
        try testing.expectEqualStrings(from, change.before.?.scalar);
        try testing.expectEqualStrings(to, change.after.?.scalar);
    }
    // Removing A changes B and C's index but not their relative order.
    const start = std.mem.indexOf(u8, before, "--- !u!1 &110").?;
    const end = std.mem.indexOf(u8, before, "--- !u!1 &120").?;
    const removed = try std.mem.concat(arena, u8, &.{ before[0..start], before[end..] });
    const without_a = try std.mem.replaceOwned(u8, arena, removed, "  - {fileID: 410}\n", "");
    const deletion = try root.diffBytes(arena, before, without_a);
    try testing.expectEqual(@as(usize, 1), deletion.roots[0].children.len);
    try testing.expectEqualStrings("A", deletion.roots[0].children[0].name);
}

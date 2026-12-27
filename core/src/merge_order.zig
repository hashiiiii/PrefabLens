const std = @import("std");

const testing = std.testing;

pub const OrderResult = struct {
    items: []const []const u8,
    conflicted: bool,
};

const Item = struct {
    id: []const u8,
    base: ?usize = null,
    ours: ?usize = null,
    theirs: ?usize = null,
    incoming: usize = 0,
    emitted: bool = false,

    // A base item takes priority over an unrelated insertion. Neither side
    // gets priority when both place a new item at the same position.
    fn lessThan(_: void, a: Item, b: Item) bool {
        const last = std.math.maxInt(usize);
        if (a.base != b.base) return (a.base orelse last) < (b.base orelse last);
        const left = @min(a.ours orelse last, a.theirs orelse last);
        const right = @min(b.ours orelse last, b.theirs orelse last);
        if (left != right) return left < right;
        return std.mem.order(u8, a.id, b.id) == .lt;
    }
};

const Relation = enum { before, after, independent, conflict };

fn compare(a: ?usize, b: ?usize) Relation {
    if (a == null or b == null) return .independent;
    return if (a.? < b.?) .before else .after;
}

fn relation(a: Item, b: Item) Relation {
    const base = compare(a.base, b.base);
    const ours = compare(a.ours, b.ours);
    const theirs = compare(a.theirs, b.theirs);
    // An absent item cannot express a reorder. A retained pair keeps its
    // original order unless either side reversed it.
    if (ours == .independent or ours == base) return if (theirs == .independent) base else theirs;
    if (theirs == .independent or theirs == base or theirs == ours) return ours;
    return .conflict;
}

pub fn merge(
    arena: std.mem.Allocator,
    base_ids: []const []const u8,
    ours_ids: []const []const u8,
    theirs_ids: []const []const u8,
) std.mem.Allocator.Error!OrderResult {
    var indices: std.StringHashMapUnmanaged(usize) = .empty;
    var items: std.ArrayList(Item) = .empty;
    for ([_][]const []const u8{ base_ids, ours_ids, theirs_ids }, 0..) |side, index| {
        for (side, 0..) |id, rank| {
            const slot = try indices.getOrPut(arena, id);
            if (!slot.found_existing) {
                slot.value_ptr.* = items.items.len;
                try items.append(arena, .{ .id = id });
            }
            const item = &items.items[slot.value_ptr.*];
            switch (index) {
                0 => item.base = rank,
                1 => item.ours = rank,
                2 => item.theirs = rank,
                else => unreachable,
            }
        }
    }
    if (items.items.len == base_ids.len and sameOrder(base_ids, ours_ids) and sameOrder(base_ids, theirs_ids))
        return .{ .items = base_ids, .conflicted = false };

    const ordered = items.items;
    std.mem.sort(Item, ordered, {}, Item.lessThan);
    const result = try arena.alloc([]const u8, ordered.len);
    // The graph is dense. Recompute each relation when removing its source
    // instead of allocating an edge and a successor list entry for every pair.
    for (ordered, 0..) |*a, i| {
        for (ordered[i + 1 ..]) |*b| {
            switch (relation(a.*, b.*)) {
                .before => b.incoming += 1,
                .after => a.incoming += 1,
                .independent => {},
                .conflict => return conflict(result, ordered),
            }
        }
    }
    for (result) |*slot| {
        for (ordered) |*item| {
            if (item.emitted or item.incoming != 0) continue;
            slot.* = item.id;
            item.emitted = true;
            for (ordered) |*other| {
                if (!other.emitted and relation(item.*, other.*) == .before) other.incoming -= 1;
            }
            break;
        } else return conflict(result, ordered);
    }
    return .{ .items = result, .conflicted = false };
}

fn conflict(result: [][]const u8, ordered: []const Item) OrderResult {
    // A partial preview still needs every item, even when the order has a cycle.
    for (ordered, result) |item, *slot| slot.* = item.id;
    return .{ .items = result, .conflicted = true };
}

fn sameOrder(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (!std.mem.eql(u8, left, right)) return false;
    return true;
}

test "merge order: accepts compatible constraints from both sides" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const result = try merge(
        arena_state.allocator(),
        &.{ "a", "b", "c" },
        &.{ "b", "a", "c", "d" },
        &.{ "a", "b", "e", "c" },
    );
    try testing.expectEqualSlices([]const u8, &.{ "b", "a", "e", "c", "d" }, result.items);
    try testing.expect(!result.conflicted);
}

test "merge order: reports opposite order constraints" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const result = try merge(
        arena_state.allocator(),
        &.{ "a", "b", "c" },
        &.{ "b", "a", "c" },
        &.{ "a", "c", "b" },
    );
    try testing.expect(result.conflicted);
}

test "merge order: conflicting placements of a shared insertion keep the whole preview" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    // Neither branch can overrule the other for a pair absent from the base.
    const result = try merge(memory.allocator(), &.{"a"}, &.{ "a", "b" }, &.{ "b", "a" });
    try testing.expect(result.conflicted);
    try testing.expectEqualSlices([]const u8, &.{ "a", "b" }, result.items);
}

test "merge order: newly unblocked candidates retain their original priority" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    // A plain FIFO would emit c before a because c was eligible from the start.
    const result = try merge(memory.allocator(), &.{"a"}, &.{ "b", "a" }, &.{"c"});
    try testing.expectEqualSlices([]const u8, &.{ "b", "a", "c" }, result.items);
}

test "merge order: disjoint moves in a long list fit in a small workspace" {
    // Keeping every pair as an edge would need over 4 MiB for 512 IDs alone.
    const storage = try testing.allocator.alloc(u8, 512 * 1024);
    defer testing.allocator.free(storage);
    var fixed = std.heap.FixedBufferAllocator.init(storage);
    var base: [512][]const u8 = undefined;
    for (&base, 0..) |*id, i| id.* = try std.fmt.allocPrint(fixed.allocator(), "{d}", .{i});
    var ours = base;
    var theirs = base;
    std.mem.swap([]const u8, &ours[0], &ours[1]);
    std.mem.swap([]const u8, &theirs[510], &theirs[511]);
    const actual = try merge(fixed.allocator(), &base, &ours, &theirs);
    try testing.expect(!actual.conflicted);
    try testing.expectEqual(512, actual.items.len);
    try testing.expectEqualStrings("1", actual.items[0]);
    try testing.expectEqualStrings("510", actual.items[511]);
}

test "merge order: all pairs of four-item permutations satisfy exactly the requested moves" {
    // With no additions or deletions, a pair must reverse if either branch
    // reversed it. Search every possible output rather than sorting a graph.
    const orders = [_]*const [4]u8{
        "abcd", "abdc", "acbd", "acdb", "adbc", "adcb",
        "bacd", "badc", "bcad", "bcda", "bdac", "bdca",
        "cabd", "cadb", "cbad", "cbda", "cdab", "cdba",
        "dabc", "dacb", "dbac", "dbca", "dcab", "dcba",
    };
    const Oracle = struct {
        fn reversed(order: *const [4]u8) u8 {
            var mask: u8 = 0;
            for ("abcd", 0..) |first, i| {
                for ("abcd"[i + 1 ..]) |second| {
                    const a = std.mem.indexOfScalar(u8, order, first).?;
                    const b = std.mem.indexOfScalar(u8, order, second).?;
                    mask = (mask << 1) | @as(u8, @intFromBool(a > b));
                }
            }
            return mask;
        }
        fn ids(order: *const [4]u8) [4][]const u8 {
            return .{ order[0..1], order[1..2], order[2..3], order[3..4] };
        }
    };
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    for (orders) |left| {
        for (orders) |right| {
            defer _ = memory.reset(.retain_capacity);
            const actual = try merge(memory.allocator(), &Oracle.ids("abcd"), &Oracle.ids(left), &Oracle.ids(right));
            const requested = Oracle.reversed(left) | Oracle.reversed(right);
            for (orders) |candidate| {
                if (Oracle.reversed(candidate) != requested) continue;
                try testing.expect(!actual.conflicted);
                try testing.expectEqual(4, actual.items.len);
                for (Oracle.ids(candidate), actual.items) |expected, id| try testing.expectEqualStrings(expected, id);
                break;
            } else try testing.expect(actual.conflicted);
        }
    }
}

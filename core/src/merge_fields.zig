const std = @import("std");
const Node = @import("model.zig").Node;
const eql = std.mem.eql;

pub const Nodes = struct {
    base: ?*const Node,
    ours: ?*const Node,
    theirs: ?*const Node,

    pub fn child(self: Nodes, key: []const u8) Nodes {
        return .{ .base = Node.get(self.base, key), .ours = Node.get(self.ours, key), .theirs = Node.get(self.theirs, key) };
    }

    // Preserve source order across all three inputs, including new keys.
    pub fn keys(self: Nodes, arena: std.mem.Allocator) std.mem.Allocator.Error![]const []const u8 {
        var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
        for ([_]?*const Node{ self.base, self.ours, self.theirs }) |parent| {
            const map = parent orelse continue;
            for (map.map) |entry| try seen.put(arena, entry.key, {});
        }
        return seen.keys();
    }

    // A wrapper may expose a collection to its own planner, but adding an
    // array alongside a compound value must not make its other keys independent.
    pub fn isContainer(self: Nodes) bool {
        var single_key: ?[]const u8 = null;
        for ([_]?*const Node{ self.base, self.ours, self.theirs }) |parent| {
            const map = parent orelse return false;
            for (map.map) |entry| {
                if (entry.value.* == .seq) continue;
                if (single_key) |key| if (!eql(u8, key, entry.key)) return false;
                single_key = entry.key;
            }
        }
        return true;
    }
};

pub fn independentFields(class_id: u32, path: []const u8) bool {
    return switch (class_id) {
        4, 224 => independentAxes(path),
        21 => eql(u8, path, "stringTagMap") or eql(u8, path, "m_SavedProperties"),
        1001 => eql(u8, path, "m_Modification"),
        else => false,
    };
}

fn independentAxes(path: []const u8) bool {
    return eql(u8, path, "m_LocalPosition") or eql(u8, path, "m_LocalScale");
}

fn axis(key: []const u8) bool {
    return key.len == 1 and std.mem.indexOfScalar(u8, "xyzw", key[0]) != null;
}

pub fn isAxisValue(node: *const Node) bool {
    for (node.map) |entry| if (!axis(entry.key)) return false;
    return node.map.len > 0;
}

pub fn localRotation(path: []const u8) bool {
    return eql(u8, path, "m_LocalRotation") or eql(u8, path, "m_LocalEulerAnglesHint");
}

// Prefab overrides serialize components separately, often omitting zero axes.
// The full parent path distinguishes fields and array indices on one target.
pub const Group = union(enum) {
    rotation,
    clipping,
    axes: []const u8,

    pub fn override(path: []const u8) ?Group {
        if (localRotation(path)) return .rotation;
        if (Camera.contains(path)) return .clipping;
        const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return null;
        const parent = path[0..dot];
        if (!axis(path[dot + 1 ..]) or independentAxes(parent)) return null;
        if (localRotation(parent)) return .rotation;
        return .{ .axes = parent };
    }
};

pub const Camera = struct {
    pub const near = "near clip plane";
    pub const far = "far clip plane";
    pub const projection = "orthographic";

    pub fn contains(path: []const u8) bool {
        return eql(u8, path, near) or eql(u8, path, far) or eql(u8, path, projection);
    }

    fn distance(node: ?*const Node) ?f32 {
        const number = std.fmt.parseFloat(f32, Node.asScalar(node) orelse return null) catch return null;
        return if (std.math.isFinite(number)) number else null;
    }

    // Unity clamps these values on import using single-precision arithmetic.
    // Orthographic cameras can place the near plane behind the origin.
    pub fn valid(near_node: ?*const Node, far_node: ?*const Node, projection_node: ?*const Node) bool {
        if (near_node == null and far_node == null) return true;
        const start = distance(near_node) orelse return false;
        const end = distance(far_node) orelse return false;
        const orthographic = eql(u8, Node.asScalar(projection_node) orelse "0", "1");
        return (orthographic or start >= 0.01) and end > start and end >= start + 0.01;
    }
};

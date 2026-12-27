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

pub fn isListener(node: *const Node) bool {
    return node.get("m_Target") != null and node.get("m_MethodName") != null;
}

pub fn localRotation(path: []const u8) bool {
    return eql(u8, path, "m_LocalRotation") or eql(u8, path, "m_LocalEulerAnglesHint");
}

// Prefab overrides serialize components separately, often omitting zero axes.
// The full parent path distinguishes fields and array indices on one target.
pub const Group = union(enum) {
    rotation,
    range: *const Range,
    axes: []const u8,
    listener: []const u8,

    pub fn override(path: []const u8) ?Group {
        if (localRotation(path)) return .rotation;
        // Arguments can be nested several levels below the listener. The last
        // dot alone would separate them from the target and method.
        const calls = "m_PersistentCalls.m_Calls.Array.data[";
        if (std.mem.lastIndexOf(u8, path, calls)) |at| {
            const start = at + calls.len;
            if ((at == 0 or path[at - 1] == '.') and start < path.len) {
                if (std.mem.indexOfPos(u8, path, start, "].")) |end| {
                    return .{ .listener = path[0 .. end + 1] };
                }
            }
        }
        // An override has no local class ID and can omit either inherited endpoint.
        for (&Range.ranges) |*range| {
            if (eql(u8, path, range.low) or eql(u8, path, range.high) or
                (range.rule == .camera and eql(u8, path, Range.projection))) return .{ .range = range };
        }
        const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return null;
        const parent = path[0..dot];
        if (!axis(path[dot + 1 ..]) or independentAxes(parent)) return null;
        if (localRotation(parent)) return .rotation;
        return .{ .axes = parent };
    }
};

// Unity imports these pairs together even though YAML and prefab overrides
// expose separate properties. Keep the import rules shared by planning and saving.
pub const Range = struct {
    class_id: u32,
    label: []const u8,
    low: []const u8,
    high: []const u8,
    rule: enum { camera, audio, spot, twist, ordered },

    const projection = "orthographic";
    const ranges = [_]Range{
        .{ .class_id = 20, .label = "Camera clip planes", .low = "near clip plane", .high = "far clip plane", .rule = .camera },
        .{ .class_id = 82, .label = "Audio distances", .low = "MinDistance", .high = "MaxDistance", .rule = .audio },
        .{ .class_id = 167, .label = "Reverb distances", .low = "m_MinDistance", .high = "m_MaxDistance", .rule = .ordered },
        .{ .class_id = 108, .label = "Spot angles", .low = "m_InnerSpotAngle", .high = "m_SpotAngle", .rule = .spot },
        .{ .class_id = 144, .label = "Twist limits", .low = "m_LowTwistLimit.limit", .high = "m_HighTwistLimit.limit", .rule = .twist },
        .{ .class_id = 153, .label = "Angular X limits", .low = "m_LowAngularXLimit.limit", .high = "m_HighAngularXLimit.limit", .rule = .twist },
        .{ .class_id = 59, .label = "Hinge limits", .low = "m_Limits.min", .high = "m_Limits.max", .rule = .ordered },
        .{ .class_id = 234, .label = "Slider limits", .low = "m_TranslationLimits.m_LowerTranslation", .high = "m_TranslationLimits.m_UpperTranslation", .rule = .ordered },
    };

    pub fn forClass(class_id: u32) ?*const Range {
        for (&ranges) |*range| if (range.class_id == class_id) return range;
        return null;
    }

    pub fn keys(self: Range) [3]?[]const u8 {
        return .{ root(self.low), root(self.high), if (self.rule == .camera) projection else null };
    }

    pub fn contains(self: Range, key: []const u8) bool {
        for (self.keys()) |item| if (item != null and eql(u8, item.?, key)) return true;
        return false;
    }

    fn root(path: []const u8) []const u8 {
        return path[0 .. std.mem.indexOfScalar(u8, path, '.') orelse path.len];
    }

    fn number(node: ?*const Node, path: []const u8) ?f32 {
        const value = if (std.mem.indexOfScalar(u8, path, '.')) |dot| Node.get(node, path[dot + 1 ..]) else node;
        const result = std.fmt.parseFloat(f32, Node.asScalar(value) orelse return null) catch return null;
        return if (std.math.isFinite(result)) result else null;
    }

    pub fn valid(self: Range, values: [3]?*const Node) bool {
        if (values[0] == null and values[1] == null) return true;
        // Older lights did not serialize an inner cone.
        if (self.rule == .spot and values[0] == null) return true;
        const low = number(values[0], self.low) orelse return false;
        const high = number(values[1], self.high) orelse return false;
        // The minimum separation rounds to zero at some distances in Unity's f32 arithmetic.
        return switch (self.rule) {
            .camera => (eql(u8, Node.asScalar(values[2]) orelse "0", "1") or low >= 0.01) and high > low and high >= low + 0.01,
            .audio => low >= 0 and high >= low + 0.000001,
            .spot => low >= 0 and low <= high and high >= 1 and high <= 179,
            .twist => low >= -177 and low <= high and high <= 177,
            .ordered => low <= high,
        };
    }
};

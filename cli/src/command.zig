const std = @import("std");
const testing = std.testing;

// A single attribute must not expand a conflict into gigabytes of markers.
pub const MarkerSize = u16;

pub const MergeDriverArgs = struct {
    base: []const u8,
    ours_output: []const u8,
    theirs: []const u8,
    path: []const u8,
    marker_size: MarkerSize = 7,
    base_label: []const u8 = "base",
    ours_label: []const u8 = "ours",
    theirs_label: []const u8 = "theirs",
};

pub const MergetoolArgs = struct {
    base: []const u8,
    local: []const u8,
    remote: []const u8,
    merged: []const u8,
    terminal: bool = false,
};

pub const Command = union(enum) {
    diff: []const []const u8,
    merge_strategy: []const []const u8,
    merge_driver: MergeDriverArgs,
    mergetool: MergetoolArgs,
    setup_merge: []const []const u8,
    setup_keymap,
};

pub const Error = error{
    InvalidArguments,
    ReservedSubcommand,
};

pub fn parse(args: []const []const u8) Error!Command {
    if (args.len == 0) return .{ .diff = args };
    if (std.mem.eql(u8, args[0], "setup-keymap")) {
        if (args.len != 1) return error.InvalidArguments;
        return .setup_keymap;
    }
    if (std.mem.eql(u8, args[0], "setup-merge")) return .{ .setup_merge = args[1..] };
    if (std.mem.eql(u8, args[0], "merge-strategy")) return .{ .merge_strategy = args[1..] };
    if (std.mem.eql(u8, args[0], "merge-driver")) {
        if (args.len != 5 and args.len != 6 and args.len != 9) return error.InvalidArguments;
        const marker_size = if (args.len >= 6)
            std.fmt.parseInt(MarkerSize, args[5], 10) catch return error.InvalidArguments
        else
            7;
        if (marker_size == 0) return error.InvalidArguments;
        return .{ .merge_driver = .{
            .base = args[1],
            .ours_output = args[2],
            .theirs = args[3],
            .path = args[4],
            .marker_size = marker_size,
            .base_label = if (args.len == 9) args[6] else "base",
            .ours_label = if (args.len == 9) args[7] else "ours",
            .theirs_label = if (args.len == 9) args[8] else "theirs",
        } };
    }
    if (std.mem.eql(u8, args[0], "mergetool")) {
        const terminal = args.len > 1 and std.mem.eql(u8, args[1], "--terminal");
        const offset: usize = if (terminal) 2 else 1;
        if (args.len != offset + 4) return error.InvalidArguments;
        return .{ .mergetool = .{
            .base = args[offset],
            .local = args[offset + 1],
            .remote = args[offset + 2],
            .merged = args[offset + 3],
            .terminal = terminal,
        } };
    }
    if (std.mem.eql(u8, args[0], "diff-driver") or
        std.mem.eql(u8, args[0], "difftool")) return error.ReservedSubcommand;
    return .{ .diff = args };
}

test "command: parses both merge adapters without changing diff arguments" {
    const driver = try parse(&.{ "merge-driver", "base", "ours", "theirs", "Assets/A.prefab" });
    try testing.expectEqualStrings("ours", driver.merge_driver.ours_output);
    const tool = try parse(&.{ "mergetool", "base", "local", "remote", "merged" });
    try testing.expectEqualStrings("merged", tool.mergetool.merged);
    const diff = try parse(&.{ "HEAD", "Assets/A.prefab" });
    try testing.expectEqual(@as(usize, 2), diff.diff.len);
    const setup = try parse(&.{ "setup-merge", "--local" });
    try testing.expectEqual(@as(usize, 1), setup.setup_merge.len);
    const strategy = try parse(&.{ "merge-strategy", "--version" });
    try testing.expectEqual(@as(usize, 1), strategy.merge_strategy.len);
    try testing.expectError(error.ReservedSubcommand, parse(&.{"diff-driver"}));
    try testing.expectError(error.ReservedSubcommand, parse(&.{"difftool"}));
}

test "command: merge adapters reject missing or invalid operands" {
    // Git invokes adapters mechanically, so accepting a shifted operand could overwrite the wrong file.
    try testing.expectError(error.InvalidArguments, parse(&.{ "merge-driver", "base", "ours", "theirs" }));
    try testing.expectError(error.InvalidArguments, parse(&.{ "merge-driver", "base", "ours", "theirs", "path", "extra" }));
    try testing.expectError(error.InvalidArguments, parse(&.{ "mergetool", "base", "local", "remote" }));
    try testing.expectError(error.InvalidArguments, parse(&.{ "mergetool", "base", "local", "remote", "merged", "extra" }));
}

test "command: merge driver accepts a positive marker size operand" {
    const driver = try parse(&.{ "merge-driver", "base", "ours", "theirs", "path", "11" });
    try testing.expectEqualStrings("ours", driver.merge_driver.ours_output);
    try testing.expectError(error.InvalidArguments, parse(&.{ "merge-driver", "base", "ours", "theirs", "path", "0" }));
    try testing.expectError(error.InvalidArguments, parse(&.{ "merge-driver", "base", "ours", "theirs", "path", "2147483647" }));
    try testing.expectError(error.InvalidArguments, parse(&.{ "merge-driver", "base", "ours", "theirs", "path", "-1" }));
    try testing.expectError(error.InvalidArguments, parse(&.{ "merge-driver", "base", "ours", "theirs", "path", "11", "extra" }));
}

test "command: merge driver preserves Git conflict labels as separate operands" {
    // Commit subjects can contain spaces and quotes; shifted labels would misidentify the conflict sides.
    const driver = (try parse(&.{ "merge-driver", "base", "ours", "theirs", "path", "7", "parent", "HEAD", "abc1234 (picked 'change')" })).merge_driver;
    try testing.expectEqualStrings("path", driver.path);
    try testing.expectEqualStrings("parent", driver.base_label);
    try testing.expectEqualStrings("HEAD", driver.ours_label);
    try testing.expectEqualStrings("abc1234 (picked 'change')", driver.theirs_label);
    try testing.expectError(error.InvalidArguments, parse(&.{ "merge-driver", "base", "ours", "theirs", "path", "7", "parent", "HEAD" }));
}

test "command: only the first argument selects a reserved subcommand" {
    // A ref can share a reserved spelling, and existing diff operands must reach parseArgs unchanged.
    const diff = try parse(&.{ "HEAD", "merge-driver" });
    try testing.expectEqual(@as(usize, 2), diff.diff.len);
    try testing.expectEqualStrings("merge-driver", diff.diff[1]);
}

test "command: terminal mergetool keeps all four file operands" {
    // GUI clients pass paths independently; the launch option must not shift the output path.
    const tool = try parse(&.{ "mergetool", "--terminal", "base", "local", "remote", "Assets/My Player.prefab" });
    try testing.expect(tool.mergetool.terminal);
    try testing.expectEqualStrings("base", tool.mergetool.base);
    try testing.expectEqualStrings("Assets/My Player.prefab", tool.mergetool.merged);
    try testing.expectError(error.InvalidArguments, parse(&.{ "mergetool", "--terminal", "base", "local", "remote" }));
}

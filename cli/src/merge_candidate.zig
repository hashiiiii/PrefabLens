const std = @import("std");
const core = @import("core");
const command = @import("command.zig");
const unity_path = @import("unity_path.zig");
const strategy = @import("git_merge_strategy.zig");
const session = @import("merge_session_context.zig");
const revision = @import("merge_revision.zig");
const merge_git = @import("merge_git.zig");
const files = @import("merge_file_conflict.zig");
const Git = merge_git.Git;

const Entry = struct { path: []const u8, mode: []const u8, oid: []const u8 };
const Snapshot = struct {
    tree: []const u8,
    entries: []const Entry,
    paths: std.StringHashMap(usize),

    fn get(self: Snapshot, path: []const u8) ?Entry {
        return self.entries[self.paths.get(path) orelse return null];
    }
};
const Node = struct {
    path: []const u8,
    unity: bool = false,
    relevant: bool = false,
    scalar_only: bool = true,
    changed: bool = false,
    uncertain_identity: bool = false,
};
const Classification = struct { unity: bool, review: core.merge.ReviewKind };
pub const Item = struct {
    paths: []const []const u8,
    conflict: ?strategy.Conflict = null,
    input_paths: ?session.Paths = null,
    done: bool = false,
    attempted: bool = false,
};

// The private index always contains the complete checkout, including presentation
// blobs. Pending groups live outside it and are masked only in source evidence.
pub const Candidate = struct {
    git: Git,
    alternate: Git,
    scratch: []const u8,
    result: strategy.Result,
    store: revision.Store,
    nodes: std.ArrayList(Node) = .empty,
    node_index: std.StringHashMap(usize),
    batch: ?revision.Batch = null,
    classifications: std.StringHashMap(Classification),
    items: std.ArrayList(Item) = .empty,
    snapshots: std.ArrayList(Snapshot) = .empty,
    evidence_paths: []const []const u8 = &.{},

    pub fn init(git: Git, result: strategy.Result) !Candidate {
        const relative = merge_git.trim(try git.output(&.{ "rev-parse", "--git-path", "index" }));
        const index = if (std.fs.path.isAbsolute(relative)) relative else try git.path(relative);
        var random: [16]u8 = undefined;
        git.io.random(&random);
        const scratch = try std.fmt.allocPrint(git.arena, "{s}.prefablens-candidate-{x}", .{ index, random });
        try std.Io.Dir.cwd().createDir(git.io, scratch, .default_dir);
        errdefer std.Io.Dir.cwd().deleteTree(git.io, scratch) catch {};
        const absolute = try std.Io.Dir.cwd().realPathFileAlloc(git.io, scratch, git.arena);
        const env = try git.arena.create(std.process.Environ.Map);
        env.* = try git.env.clone(git.arena);
        try env.put("GIT_INDEX_FILE", try std.fs.path.join(git.arena, &.{ absolute, "index" }));
        var alternate = git;
        alternate.env = env;
        try alternate.ok(&.{ "read-tree", result.tree });
        var self: Candidate = .{ .git = git, .alternate = alternate, .scratch = absolute, .result = result, .store = revision.Store.init(git), .node_index = .init(git.arena), .classifications = .init(git.arena) };
        errdefer if (self.batch) |*batch| batch.child.kill(git.io);
        const sources = result.sources orelse return error.MissingMergeSources;
        for (sources.bases) |base| try self.scan(base);
        try self.scan(sources.ours);
        try self.scan(sources.theirs);
        try self.scan(result.tree);
        try self.seed();
        return self;
    }

    pub fn deinit(self: *Candidate) void {
        if (self.batch) |*batch| batch.child.kill(self.git.io);
        self.store.deinit();
        std.Io.Dir.cwd().deleteTree(self.git.io, self.scratch) catch {};
    }

    fn node(self: *Candidate, path: []const u8) !usize {
        if (self.node_index.get(path)) |index| return index;
        const index = self.nodes.items.len;
        try self.nodes.append(self.git.arena, .{ .path = path });
        try self.node_index.put(path, index);
        return index;
    }

    fn readBlob(self: *Candidate, oid: []const u8, arena: std.mem.Allocator) ![]const u8 {
        if (self.batch == null) self.batch = try revision.Batch.init(self.git);
        var temporary = self.git;
        temporary.arena = arena;
        return self.batch.?.read(temporary, oid, 256 * 1024 * 1024);
    }

    fn classify(self: *Candidate, oid: []const u8) !Classification {
        if (self.classifications.get(oid)) |value| return value;
        // Immutable objects repeat across historical trees; cache facts before
        // reading bytes, without retaining every asset's contents or parse tree.
        var memory = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer memory.deinit();
        const bytes = try self.readBlob(oid, memory.allocator());
        const unity = core.isUnityYaml(bytes);
        const value: Classification = .{
            .unity = unity,
            .review = if (unity) core.merge.reviewKind(memory.allocator(), bytes) catch .schema else .scalar,
        };
        try self.classifications.put(oid, value);
        return value;
    }

    fn scan(self: *Candidate, tree: []const u8) !void {
        const a = self.git.arena;
        const entries = try treeEntries(self.git, tree);
        try self.snapshots.append(a, entries);
        for (entries.entries) |entry| _ = try self.node(entry.path);
    }

    fn inspect(self: *Candidate, n: *Node, metadata: bool) !void {
        for (self.snapshots.items) |entries| {
            const entry = entries.get(n.path) orelse continue;
            if (!regular(entry.mode)) {
                if (metadata) n.uncertain_identity = true;
                continue;
            }
            if (!metadata) {
                const value = try self.classify(entry.oid);
                n.unity = n.unity or value.unity;
                n.relevant = n.relevant or value.review == .schema;
                n.scalar_only = n.scalar_only and value.unity and value.review == .scalar;
                continue;
            }
            // Classification must not retain every asset's bytes or parsed YAML
            // for the lifetime of a replay step.
            var memory = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer memory.deinit();
            const bytes = try self.readBlob(entry.oid, memory.allocator());
            if ((try revision.metadataGuid(memory.allocator(), bytes)) == null) n.uncertain_identity = true;
        }
    }

    fn seed(self: *Candidate) !void {
        const a = self.git.arena;
        // Compare every path across all revisions so deleted and replacement files
        // remain part of the candidate set.
        for (self.nodes.items) |*n| {
            const first = self.snapshots.items[0].get(n.path);
            for (self.snapshots.items[1..]) |entries| if (!equalEntry(first, entries.get(n.path))) {
                n.changed = true;
                break;
            };
        }
        for (self.result.conflicts) |conflict| {
            try self.items.append(a, .{ .paths = conflict.paths, .conflict = conflict });
            for (conflict.paths) |path| {
                const index = try self.node(path);
                self.nodes.items[index].changed = true;
                if (std.ascii.endsWithIgnoreCase(path, ".meta")) self.nodes.items[index].uncertain_identity = true;
            }
        }
        for (self.nodes.items) |*n| {
            if (n.changed and std.ascii.endsWithIgnoreCase(n.path, ".meta") and !n.uncertain_identity) try self.inspect(n, true);
        }
        // Declaration/assembly changes can alter name lookup anywhere. Evidence
        // for semantic work does not prove that unrelated assets conflict.
        var schema_paths: std.ArrayList([]const u8) = .empty;
        for (self.nodes.items) |n| if (n.changed and (schemaPath(n.path) or n.uncertain_identity)) try schema_paths.append(a, n.path);
        self.evidence_paths = schema_paths.items;
        const recheck = schema_paths.items.len != 0 and try self.schemaChanged();
        for (self.nodes.items) |*n| {
            if ((!n.changed and !recheck) or !unity_path.isUnityPath(n.path)) continue;
            try self.inspect(n, false);
            // Git can combine separate lines without invoking the driver. Even
            // scalar changes can require one decision across multiple fields.
            if (n.unity and n.changed and self.needsMergeReview(n.*)) n.relevant = true;
            // Source changes can invalidate even unchanged dependents, so their
            // semantic review must survive the changed-path filter.
            if (n.unity and recheck) n.changed = true;
        }
        for (self.nodes.items) |n| {
            if (!n.unity or !n.relevant or !n.changed or self.covered(n.path)) continue;
            // Deleted paths and structural groups retain Git's own relationship.
            if (self.snapshots.items[self.snapshots.items.len - 1].get(n.path) == null) continue;
            try self.items.append(a, .{ .paths = try a.dupe([]const u8, &.{n.path}) });
        }
        const mapping = try @import("merge_candidate_paths.zig").Map.init(self.git, self.result);
        for (self.items.items) |*item| {
            if (item.paths.len != 1 or (item.conflict != null and !std.mem.eql(u8, item.conflict.?.kind, "CONFLICT (contents)"))) continue;
            item.input_paths = try mapping.resolve(item.paths[0]);
        }
    }

    fn needsMergeReview(self: *const Candidate, candidate: Node) bool {
        const path = candidate.path;
        // Snapshots contain the bases, both heads and Git's tentative result.
        const snapshots = self.snapshots.items;
        const bases = snapshots[0 .. snapshots.len - 3];
        const local = snapshots[bases.len].get(path);
        const remote = snapshots[bases.len + 1].get(path);
        if (local == null or remote == null) {
            // A one-sided addition retains its exact blob. A different result
            // can include edits from a former path, so let the rename map
            // establish the three inputs before accepting it.
            const accepted = snapshots[bases.len + 2].get(path) orelse return false;
            return !equalEntry(accepted, local) and !equalEntry(accepted, remote);
        }
        const ours = local.?;
        const theirs = remote.?;
        if (!regular(ours.mode) or !regular(theirs.mode) or equalEntry(ours, theirs)) return false;
        // Only Git has the virtual ancestor in a criss-cross merge. Keep its
        // validated scalar result, but never treat a format change as scalar.
        if (bases.len != 1) return !candidate.scalar_only;
        const base = bases[0].get(path);
        return !equalEntry(base, ours) and !equalEntry(base, theirs);
    }

    fn covered(self: *const Candidate, path: []const u8) bool {
        for (self.items.items) |item| for (item.paths) |p| if (pathUnder(path, p)) return true;
        return false;
    }

    fn schemaChanged(self: *Candidate) !bool {
        for (self.nodes.items) |n| if (n.changed and n.uncertain_identity) return true;
        for (self.result.conflicts) |conflict| for (conflict.paths) |path| {
            if (schemaPath(path)) return true;
        };
        var first: ?[32]u8 = null;
        for (self.snapshots.items) |snapshot| {
            // Optional schema comparison must not introduce failures when the
            // original candidate discovery could continue conservatively.
            const fingerprint = (self.store.schemaFingerprint(snapshot.tree) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return true,
            }) orelse return true;
            if (first) |known| {
                if (!std.mem.eql(u8, &known, &fingerprint)) return true;
            } else first = fingerprint;
        }
        return false;
    }

    pub fn pendingPaths(self: *Candidate) ![]const []const u8 {
        var paths: std.ArrayList([]const u8) = .empty;
        for (self.items.items) |item| {
            if (item.done) continue;
            try paths.appendSlice(self.git.arena, item.paths);
            // Expand directory groups to expose unresolved schema evidence.
            for (self.nodes.items) |n| for (item.paths) |path| {
                if (!std.mem.eql(u8, n.path, path) and pathUnder(n.path, path)) try paths.append(self.git.arena, n.path);
            };
        }
        return paths.items;
    }

    pub fn ready(self: *Candidate, index: usize) bool {
        const item = self.items.items[index];
        if (item.done or item.attempted) return false;
        if (item.conflict == null or std.mem.eql(u8, item.conflict.?.kind, "CONFLICT (contents)")) {
            const semantic = for (item.paths) |path| {
                if (self.node_index.get(path)) |n| if (self.nodes.items[n].unity) break true;
            } else false;
            if (semantic) for (self.evidence_paths) |evidence| {
                for (self.items.items, 0..) |other, j| {
                    if (index == j or other.done) continue;
                    for (other.paths) |path| if (pathUnder(evidence, path)) return false;
                }
            };
        }
        return true;
    }

    pub fn selected(self: *Candidate) !core.merge_context.Snapshot {
        return session.maskUnresolved(try self.store.snapshot(self.result.tree), try self.pendingPaths());
    }

    pub fn buildForReview(self: *Candidate, index: usize, output: core.merge_context.Snapshot) !?core.merge.BuildResult {
        return self.buildWithMode(index, output, true, self.git.arena);
    }

    fn buildWithMode(self: *Candidate, index: usize, output: core.merge_context.Snapshot, review: bool, arena: std.mem.Allocator) !?core.merge.BuildResult {
        const item = self.items.items[index];
        if (item.paths.len != 1 or (item.conflict != null and !std.mem.eql(u8, item.conflict.?.kind, "CONFLICT (contents)"))) return null;
        const path = item.paths[0];
        const paths = item.input_paths orelse return null;
        const inputs = try self.readInputsWithAllocator(path, arena);
        for ([_][]const u8{ inputs.base, inputs.ours, inputs.theirs }) |bytes| if (bytes.len != 0 and !core.isUnityYaml(bytes)) return null;
        if (inputs.ours.len == 0 and inputs.theirs.len == 0) return null;
        var context: core.merge_context.Context = .{};
        if (self.result.sources.?.known) |known| {
            context = (try session.bind(&self.store, known, paths, inputs)) orelse return null;
        } else return null;
        context.output = output;
        return (if (review) core.merge.buildForReview(arena, inputs.base, inputs.ours, inputs.theirs, context) else core.merge.buildWithContext(arena, inputs.base, inputs.ours, inputs.theirs, context)) catch null;
    }

    fn inputPaths(self: *Candidate, path: []const u8) ?session.Paths {
        for (self.items.items) |item| if (item.paths.len == 1 and std.mem.eql(u8, item.paths[0], path)) return item.input_paths;
        return null;
    }

    pub fn readInputs(self: *Candidate, path: []const u8) !session.Inputs {
        return self.readInputsWithAllocator(path, self.git.arena);
    }

    fn readInputsWithAllocator(self: *Candidate, path: []const u8, arena: std.mem.Allocator) !session.Inputs {
        const entries = try self.inputEntries(path);
        return .{ .base = try self.readStage(entries[0], arena), .ours = try self.readStage(entries[1], arena), .theirs = try self.readStage(entries[2], arena) };
    }

    fn readStage(self: *Candidate, stage: ?strategy.Stage, arena: std.mem.Allocator) ![]const u8 {
        const entry = stage orelse return "";
        if (!regular(entry.mode)) return error.UnsupportedFileMode;
        return self.readBlob(entry.oid, arena);
    }

    fn inputEntries(self: *Candidate, path: []const u8) ![3]?strategy.Stage {
        const sources = self.result.sources.?;
        const paths = self.inputPaths(path);
        return .{
            if (paths) |p| try self.baseEntry(p.base) else null,
            try files.treeEntry(self.git, sources.ours, if (paths) |p| p.ours else path),
            try files.treeEntry(self.git, sources.theirs, if (paths) |p| p.theirs else path),
        };
    }

    fn baseEntry(self: *Candidate, path: []const u8) !?strategy.Stage {
        const bases = self.result.sources.?.bases;
        if (bases.len == 0) return null;
        const first = try files.treeEntry(self.git, bases[0], path);
        for (bases[1..]) |base| {
            const other = try files.treeEntry(self.git, base, path);
            if (first == null or other == null) {
                if (first != null or other != null) return null;
            } else if (!std.mem.eql(u8, first.?.oid, other.?.oid) or !std.mem.eql(u8, first.?.mode, other.?.mode)) return null;
        }
        return first;
    }

    pub fn automatic(self: *Candidate) !void {
        while (true) {
            const index = for (self.items.items, 0..) |_, i| {
                if (self.ready(i)) break i;
            } else break;
            self.items.items[index].attempted = true;
            // Automatic plans are independent. Keeping their parse trees until
            // process exit made a schema-wide replay grow with every asset.
            var memory = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer memory.deinit();
            var built = (try self.buildWithMode(index, try self.selected(), false, memory.allocator())) orelse continue;
            const path = self.items.items[index].paths[0];
            const bytes = core.merge.finishForPath(memory.allocator(), &built.plan, path) catch continue;
            const entry = (try files.treeEntry(self.git, self.result.tree, path)) orelse continue;
            try self.put(path, entry.mode, bytes);
            try self.retire(&.{path});
        }
        // Git may skip the driver for an unchanged dependent or one-sided file.
        // Actual historical stages still make those semantic choices uncommittable.
        for (self.items.items, 0..) |item, index| {
            if (!item.done and item.conflict == null) try self.addConflict(index);
        }
        for (self.items.items) |*item| item.attempted = false;
    }

    fn addConflict(self: *Candidate, index: usize) !void {
        const a = self.git.arena;
        const path = self.items.items[index].paths[0];
        var stages: std.ArrayList(strategy.Stage) = .empty;
        try stages.appendSlice(a, self.result.stages);
        const entries = try self.inputEntries(path);
        for (entries, 1..) |entry, number| if (entry) |value| {
            var stage = value;
            stage.number = @intCast(number);
            stage.path = path;
            stage.record = try std.fmt.allocPrint(a, "{s} {s} {d}\t{s}", .{ value.mode, value.oid, number, path });
            try stages.append(a, stage);
        };
        self.result.stages = stages.items;
        const c: strategy.Conflict = .{ .paths = self.items.items[index].paths, .kind = "CONFLICT (contents)", .message = try std.fmt.allocPrint(a, "CONFLICT (semantic context): {s} {s}.\n", .{ path, if (self.inputPaths(path) == null) "has an unknown historical file relationship" else "needs a semantic review" }) };
        self.items.items[index].conflict = c;
        self.result.conflicts = try std.mem.concat(a, strategy.Conflict, &.{ self.result.conflicts, &.{c} });
        // Keep Git's accepted presentation when the historical relationship is unknown.
        if (self.inputPaths(path) == null) return;
        const inputs = try self.readInputs(path);
        const entry = (try files.treeEntry(self.git, self.result.tree, path)) orelse return;
        const style_result = try self.git.run(&.{ "config", "--get", "merge.conflictStyle" });
        if (merge_git.exitCode(style_result) > 1) return error.GitFailed;
        const style = merge_git.trim(style_result.stdout);
        const attributes = try self.git.output(&.{ "check-attr", "-z", "conflict-marker-size", "--", path });
        var attribute_fields = std.mem.splitScalar(u8, attributes, 0);
        _ = attribute_fields.next();
        _ = attribute_fields.next();
        const marker_size = std.fmt.parseInt(command.MarkerSize, attribute_fields.next() orelse "7", 10) catch 7;
        var presentation: std.Io.Writer.Allocating = .init(a);
        try marker(&presentation.writer, '<', marker_size, "ours", inputs.ours);
        if (std.mem.eql(u8, style, "diff3") or std.mem.eql(u8, style, "zdiff3")) try marker(&presentation.writer, '|', marker_size, "base", inputs.base);
        try marker(&presentation.writer, '=', marker_size, "", inputs.theirs);
        try marker(&presentation.writer, '>', marker_size, "theirs", "");
        try self.put(path, entry.mode, try presentation.toOwnedSlice());
    }

    pub fn put(self: *Candidate, path: []const u8, mode: []const u8, bytes: []const u8) !void {
        const file = try std.fs.path.join(self.git.arena, &.{ self.scratch, "blob" });
        try std.Io.Dir.cwd().writeFile(self.git.io, .{ .sub_path = file, .data = bytes });
        const oid = merge_git.trim(try self.git.output(&.{ "hash-object", "-w", "--no-filters", "--", file }));
        const record = try std.fmt.allocPrint(self.git.arena, "{s} {s}\t{s}\x00", .{ mode, oid, path });
        try self.alternate.input(&.{ "update-index", "-z", "--index-info" }, record);
        self.result.tree = merge_git.trim(try self.alternate.output(&.{"write-tree"}));
    }

    pub fn retire(self: *Candidate, paths: []const []const u8) !void {
        const a = self.git.arena;
        for (self.items.items) |*item| {
            const complete = for (item.paths) |path| {
                if (!contains(paths, path)) break false;
            } else true;
            if (complete) item.done = true;
        }
        var stages: std.ArrayList(strategy.Stage) = .empty;
        for (self.result.stages) |stage| if (!contains(paths, stage.path)) try stages.append(a, stage);
        self.result.stages = stages.items;
        var conflicts: std.ArrayList(strategy.Conflict) = .empty;
        for (self.result.conflicts) |c| {
            const complete = for (c.paths) |path| {
                if (!contains(paths, path)) break false;
            } else true;
            if (!complete) try conflicts.append(a, c);
        }
        self.result.conflicts = conflicts.items;
    }

    // Refresh only committed paths in the complete checkout baseline. readIndex's
    // source tree omits unresolved paths and must never replace this baseline.
    pub fn refresh(self: *Candidate, paths: []const []const u8) !void {
        const a = self.git.arena;
        const zero = try a.alloc(u8, self.result.tree.len);
        @memset(zero, '0');
        var records: std.ArrayList(u8) = .empty;
        for (paths) |path| {
            try records.appendSlice(a, try std.fmt.allocPrint(a, "0 {s}\t{s}\x00", .{ zero, path }));
            const entries = try self.git.output(&.{ "ls-files", "--stage", "-z", "--", path });
            if (entries.len != 0) {
                const tab = std.mem.indexOfScalar(u8, entries, '\t') orelse return error.InvalidIndex;
                if (tab == 0 or entries[tab - 1] != '0' or std.mem.count(u8, entries, "\x00") != 1) return error.IndexChanged;
                try records.appendSlice(a, entries);
            }
        }
        try self.alternate.input(&.{ "update-index", "-z", "--index-info" }, records.items);
        self.result.tree = merge_git.trim(try self.alternate.output(&.{"write-tree"}));
        try self.retire(paths);
    }
};

fn contains(paths: []const []const u8, path: []const u8) bool {
    for (paths) |p| if (std.mem.eql(u8, p, path)) return true;
    return false;
}
fn pathUnder(path: []const u8, parent: []const u8) bool {
    return std.mem.eql(u8, path, parent) or (std.mem.startsWith(u8, path, parent) and path.len > parent.len and path[parent.len] == '/');
}
fn regular(mode: []const u8) bool {
    return std.mem.eql(u8, mode, "100644") or std.mem.eql(u8, mode, "100755");
}
fn schemaPath(path: []const u8) bool {
    for ([_][]const u8{ ".cs", ".cs.meta", ".asmdef", ".asmref", ".dll", ".rsp" }) |suffix| if (std.ascii.endsWithIgnoreCase(path, suffix)) return true;
    return false;
}
fn equalEntry(a: ?Entry, b: ?Entry) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?.oid, b.?.oid) and std.mem.eql(u8, a.?.mode, b.?.mode);
}
fn treeEntries(git: Git, tree: []const u8) !Snapshot {
    const bytes = try git.output(&.{ "ls-tree", "-r", "-z", tree });
    var entries: std.ArrayList(Entry) = .empty;
    var paths = std.StringHashMap(usize).init(git.arena);
    var records = std.mem.splitScalar(u8, bytes, 0);
    while (records.next()) |record| {
        if (record.len == 0) continue;
        const tab = std.mem.indexOfScalar(u8, record, '\t') orelse return error.InvalidTree;
        var fields = std.mem.tokenizeScalar(u8, record[0..tab], ' ');
        const mode = fields.next() orelse return error.InvalidTree;
        _ = fields.next() orelse return error.InvalidTree;
        const oid = fields.next() orelse return error.InvalidTree;
        const path = record[tab + 1 ..];
        try paths.put(path, entries.items.len);
        try entries.append(git.arena, .{ .path = path, .mode = mode, .oid = oid });
    }
    return .{ .tree = tree, .entries = entries.items, .paths = paths };
}

fn marker(writer: *std.Io.Writer, byte: u8, size: command.MarkerSize, label: []const u8, bytes: []const u8) !void {
    try writer.splatByteAll(byte, if (size == 0) 7 else size);
    if (label.len != 0) try writer.print(" {s}", .{label});
    try writer.writeByte('\n');
    try writer.writeAll(bytes);
    if (bytes.len != 0 and bytes[bytes.len - 1] != '\n') try writer.writeByte('\n');
}

test "candidate discovery keeps unchanged asset contents outside the memory budget" {
    // Rebases must not retain every asset blob when only unrelated text files changed.
    const testing = std.testing;
    var setup_memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer setup_memory.deinit();
    const a = setup_memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    var env = try testing.environ.createMap(a);
    const git: Git = .{ .io = testing.io, .arena = a, .env = &env, .cwd = root };
    try git.ok(&.{ "init", "-q", "-b", "base" });
    try @import("testing/git.zig").configureHermeticRepository(testing.io, a, root);
    try git.ok(&.{ "config", "user.name", "Fixture" });
    try git.ok(&.{ "config", "user.email", "fixture@example.invalid" });
    const padding = try a.alloc(u8, 256 * 1024);
    @memset(padding, 'x');
    for (0..32) |i| {
        const path = try std.fmt.allocPrint(a, "A{d}.prefab", .{i});
        const bytes = try std.fmt.allocPrint(a, "--- !u!114 &1\nMonoBehaviour:\n  m_Id: {d}\n  m_Text: {s}\n", .{ i, padding });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = bytes });
    }
    try git.ok(&.{ "add", "." });
    try git.ok(&.{ "commit", "-qm", "assets" });
    try git.ok(&.{ "switch", "-qc", "ours" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ours.txt", .data = "ours\n" });
    try git.ok(&.{ "add", "." });
    try git.ok(&.{ "commit", "-qm", "ours" });
    try git.ok(&.{ "switch", "-qc", "theirs", "base" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "theirs.txt", .data = "theirs\n" });
    try git.ok(&.{ "add", "." });
    try git.ok(&.{ "commit", "-qm", "theirs" });
    const output = try git.output(&.{ "merge-tree", "--write-tree", "-z", "--messages", "ours", "theirs" });
    var result = try strategy.parse(a, output);
    const expected_tree = result.tree;
    result.sources = try @import("merge_strategy_revisions.zig").read(git, "ours", "theirs");

    // Eight MiB of unchanged content must fit without loading it into a four MiB arena.
    const buffer = try testing.allocator.alloc(u8, 4 * 1024 * 1024);
    defer testing.allocator.free(buffer);
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    var memory = std.heap.ArenaAllocator.init(fixed.allocator());
    defer memory.deinit();
    var limited = git;
    limited.arena = memory.allocator();
    var candidate = try Candidate.init(limited, result);
    defer candidate.deinit();
    try candidate.automatic();
    try testing.expectEqualStrings(expected_tree, candidate.result.tree);
    try testing.expectEqual(@as(usize, 0), candidate.result.conflicts.len);
}

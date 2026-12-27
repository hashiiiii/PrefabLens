const std = @import("std");
const builtin = @import("builtin");
const fixture = @import("project_scan_fixture.zig");
const Case = fixture.Case;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Json = std.json.Value;
const Str = []const u8;
const join = std.fs.path.join;
const fmt = std.fmt.allocPrint;

const usage =
    \\zig build benchmark-project-scan -- prepare DIR [--total N] [--layout mixed|all-eligible] [--ugui-package PATH]
    \\zig build benchmark-project-scan -- measure DIR LABEL BINARY [--against LABEL BINARY] [--repeats N] [--cases CASE ...]
    \\zig build benchmark-project-scan -- compare DIR BASELINE CANDIDATE
    \\
    \\Use a new directory. The default creates 1,000,000 .meta files and their assets.
    \\Check free space and inodes first. Use --total 1000 for a smoke test (range: 100 to 1,000,000).
    \\Assets, packages, active cache, stale cache and artifacts: 55/3/7/25/10% (mixed)
    \\or 90/3/7/0/0% (all-eligible). Button cases require Unity UI 2.0.0.
    \\
    \\Default cases: no-ref asset-hit cache-hit full-miss
    \\Other cases: missing-only button-position button-interactable
    \\Use distinct labels (letters, digits, underscores or hyphens) and do not repeat cases.
    \\The first run is followed by at least three repeats (default: 3).
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &buffer);
    for (args[1..]) |arg| {
        if (eql(arg, "--help") or eql(arg, "-h")) {
            try Io.File.stdout().writeStreamingAll(init.io, usage);
            return 0;
        }
    }
    run(init.io, arena, &stdout.interface, args[1..]) catch |err| {
        if (err == error.InvalidArguments) {
            try Io.File.stderr().writeStreamingAll(init.io, usage);
            return 2;
        }
        std.debug.print("Project scan benchmark: {s}\n", .{@errorName(err)});
        return 1;
    };
    try stdout.interface.flush();
    return 0;
}

fn eql(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn label(name: Str) !Str {
    if (name.len == 0) return error.InvalidArguments;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return error.InvalidArguments;
    return name;
}

const Build = struct { label: Str, binary: Str };
const Options = struct {
    repeats: usize = 3,
    cases: []const Case = &.{ .@"no-ref", .@"asset-hit", .@"cache-hit", .@"full-miss" },
};

fn run(io: Io, arena: Allocator, out: *Io.Writer, args: []const Str) !void {
    if (args.len < 2) return error.InvalidArguments;
    const directory = args[1];
    // A missing directory must not turn an option into a million-file project.
    if (directory.len == 0 or directory[0] == '-') return error.InvalidArguments;
    if (eql(args[0], "prepare")) {
        var total: usize = 1_000_000;
        var layout: fixture.Layout = .mixed;
        var ugui: ?Str = null;
        var i: usize = 2;
        while (i < args.len) : (i += 2) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            const value = args[i + 1];
            if (value.len == 0 or std.mem.startsWith(u8, value, "--")) return error.InvalidArguments;
            if (eql(args[i], "--total")) {
                total = std.fmt.parseUnsigned(usize, value, 10) catch return error.InvalidArguments;
            } else if (eql(args[i], "--layout")) {
                layout = std.meta.stringToEnum(fixture.Layout, value) orelse return error.InvalidArguments;
            } else if (eql(args[i], "--ugui-package")) {
                ugui = value;
            } else return error.InvalidArguments;
        }
        if (total < 100 or total > 1_000_000) return error.InvalidArguments;
        return fixture.prepare(io, arena, out, directory, total, layout, ugui);
    }
    if (args.len < 4) return error.InvalidArguments;
    const first = try label(args[2]);
    if (eql(args[0], "compare") and args.len == 4) {
        return compare(io, arena, out, directory, .{ first, try label(args[3]) });
    }
    if (!eql(args[0], "measure")) return error.InvalidArguments;
    var options: Options = .{};
    var builds: [2]Build = .{ .{ .label = first, .binary = args[3] }, undefined };
    var count: usize = 1;
    var i: usize = 4;
    while (i < args.len) {
        const key = args[i];
        i += 1;
        if (i == args.len) return error.InvalidArguments;
        if (eql(key, "--against")) {
            if (i + 1 == args.len or count == 2 or eql(args[i], first)) return error.InvalidArguments;
            builds[1] = .{ .label = try label(args[i]), .binary = args[i + 1] };
            count = 2;
            i += 2;
        } else if (eql(key, "--repeats")) {
            options.repeats = std.fmt.parseUnsigned(usize, args[i], 10) catch return error.InvalidArguments;
            if (options.repeats < 3 or options.repeats == std.math.maxInt(usize)) return error.InvalidArguments;
            i += 1;
        } else if (eql(key, "--cases")) {
            var cases: std.ArrayList(Case) = .empty;
            while (i < args.len and !std.mem.startsWith(u8, args[i], "--")) : (i += 1) {
                const case = std.meta.stringToEnum(Case, args[i]) orelse return error.InvalidArguments;
                if (std.mem.findScalar(Case, cases.items, case) != null) return error.InvalidArguments;
                try cases.append(arena, case);
            }
            if (cases.items.len == 0) return error.InvalidArguments;
            options.cases = cases.items;
        } else return error.InvalidArguments;
    }
    try measure(io, arena, out, directory, builds[0..count], options);
}

const Sample = struct {
    seconds: f64,
    peak_rss_bytes: ?usize,
    case: Case,
    index: usize,
    order: usize,
    command: [6]Str,
    report: Str,
    report_bytes: usize,
    report_sha256: [64]u8,
};

const Stats = struct {
    first_seconds: f64,
    repeat_median_seconds: f64,
    max_peak_rss_bytes: ?usize,
};

const Run = struct {
    dir: Str,
    label: Str,
    binary: Str,
    version: Str,
    sha256: [64]u8,
    samples: std.ArrayList(Sample) = .empty,
    summary: std.json.ArrayHashMap(Stats) = .{},

    fn init(io: Io, arena: Allocator, root: Str, build: Build) !Run {
        const cwd = Io.Dir.cwd();
        const binary = try cwd.realPathFileAlloc(io, build.binary, arena);
        const version = try std.process.run(arena, io, .{ .argv = &.{ binary, "--version" } });
        if (!version.term.success()) return error.VersionCommandFailed;
        const bytes = try cwd.readFileAlloc(io, binary, std.heap.page_allocator, .unlimited);
        defer std.heap.page_allocator.free(bytes);
        const dir = try runPath(arena, root, build.label);
        // New labels keep earlier measurements intact, including interrupted runs.
        try cwd.createDir(io, dir, .default_dir);
        return .{
            .dir = dir,
            .label = build.label,
            .binary = binary,
            .version = std.mem.trim(u8, version.stdout, &std.ascii.whitespace),
            .sha256 = fixture.sha256(bytes),
        };
    }

    fn save(self: *const Run, io: Io, arena: Allocator, metadata: Json, options: Options) !void {
        const file = try Io.Dir.cwd().createFile(io, try join(arena, &.{ self.dir, "summary.json" }), .{});
        defer file.close(io);
        var buf: [4096]u8 = undefined;
        var writer = file.writer(io, &buf);
        try std.json.Stringify.value(.{
            .label = self.label,
            .binary = self.binary,
            .version = self.version,
            .sha256 = self.sha256,
            .platform = @tagName(builtin.os.tag) ++ "-" ++ @tagName(builtin.cpu.arch),
            .cpu_count = std.Thread.getCpuCount() catch null,
            .zig = builtin.zig_version_string,
            .fixture = metadata,
            .repeats = options.repeats,
            .cases = options.cases,
            .samples = self.samples.items,
            .summary = self.summary,
        }, .{ .whitespace = .indent_2 }, &writer.interface);
        try writer.interface.writeByte('\n');
        try writer.interface.flush();
    }
};

fn runPath(arena: Allocator, root: Str, name: Str) !Str {
    return join(arena, &.{ root, try fmt(arena, "run-{s}", .{name}) });
}

fn reportName(arena: Allocator, case: Case, index: usize) !Str {
    return fmt(arena, "{s}-{d}.{s}", .{ @tagName(case), index, if (case.isButton()) "html" else "json" });
}

fn readFile(io: Io, arena: Allocator, dir: Str, name: Str) !Str {
    return Io.Dir.cwd().readFileAlloc(io, try join(arena, &.{ dir, name }), arena, .limited(64 << 20));
}

fn measure(io: Io, arena: Allocator, out: *Io.Writer, directory: Str, builds: []const Build, options: Options) !void {
    const root = try Io.Dir.cwd().realPathFileAlloc(io, directory, arena);
    const metadata = try std.json.parseFromSliceLeaky(Json, arena, try readFile(io, arena, root, "fixture.json"), .{});
    if (metadata != .object) return error.InvalidFixture;
    for (options.cases) |case| {
        if (case.isButton() and !metadata.object.contains("button")) {
            std.debug.print("Prepare the fixture with --ugui-package for Button cases.\n", .{});
            return error.MissingButton;
        }
    }
    const runs = try arena.alloc(Run, builds.len);
    for (runs, builds) |*result, build| result.* = try Run.init(io, arena, root, build);
    const project = try join(arena, &.{ root, "project" });
    var order: usize = 0;
    for (0..options.repeats + 1) |index| {
        for (options.cases, 0..) |case, position| {
            const inputs = try join(arena, &.{ root, "inputs", @tagName(case) });
            const before = try join(arena, &.{ inputs, "before.prefab" });
            const after = try join(arena, &.{ inputs, "after.prefab" });
            // Alternate the first build so neither always benefits from the other's lookups.
            for (0..runs.len) |i| {
                const result = &runs[if ((index + position) % 2 == 0) i else runs.len - 1 - i];
                order += 1;
                const command = [_]Str{ result.binary, if (case.isButton()) "--html" else "--json", "--project", project, before, after };
                const name = try reportName(arena, case, index);
                const output = try join(arena, &.{ result.dir, name });
                const timing = try timedRun(io, arena, &command, output);
                var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer scratch.deinit();
                const bytes = try readFile(io, scratch.allocator(), result.dir, name);
                _ = try checkReport(scratch.allocator(), case, bytes);
                try result.samples.append(arena, .{
                    .seconds = timing.seconds,
                    .peak_rss_bytes = timing.peak,
                    .case = case,
                    .index = index,
                    .order = order,
                    .command = command,
                    .report = name,
                    .report_bytes = bytes.len,
                    .report_sha256 = fixture.sha256(bytes),
                });
                try result.save(io, arena, metadata, options);
                try out.print("{d}: {s} {s} [{d}]: {d:.4} s\n", .{ order, result.label, @tagName(case), index, timing.seconds });
                try out.flush();
            }
        }
    }
    const times = try arena.alloc(f64, options.repeats);
    for (runs) |*result| {
        for (options.cases) |case| {
            const stats = summarize(result.samples.items, case, times);
            try result.summary.map.put(arena, @tagName(case), stats);
            try out.print("{s}: first {d:.4} s, repeat median {d:.4} s\n", .{ @tagName(case), stats.first_seconds, stats.repeat_median_seconds });
        }
        try result.save(io, arena, metadata, options);
        try out.print("{s}\n", .{try join(arena, &.{ result.dir, "summary.json" })});
    }
}

const Timing = struct { seconds: f64, peak: ?usize };

fn timedRun(io: Io, arena: Allocator, command: []const Str, output: Str) !Timing {
    const stdout = try Io.Dir.cwd().createFile(io, output, .{ .exclusive = true });
    defer stdout.close(io);
    const err_path = try fmt(arena, "{s}.stderr", .{output[0 .. output.len - std.fs.path.extension(output).len]});
    const stderr = try Io.Dir.cwd().createFile(io, err_path, .{ .exclusive = true });
    defer stderr.close(io);
    // Measure only the CLI process. Each child has its own peak, independent of prior cases.
    const start = Io.Clock.Timestamp.now(io, .awake);
    var child = try std.process.spawn(io, .{
        .argv = command,
        .stdin = .ignore,
        .stdout = .{ .file = stdout },
        .stderr = .{ .file = stderr },
        .request_resource_usage_statistics = true,
    });
    defer child.kill(io);
    const term = try child.wait(io);
    const end = Io.Clock.Timestamp.now(io, .awake);
    if (!term.success()) {
        std.debug.print("CLI failed ({any}); see {s}\n", .{ term, err_path });
        return error.CliFailed;
    }
    return .{
        .seconds = @as(f64, @floatFromInt(start.durationTo(end).raw.toNanoseconds())) / std.time.ns_per_s,
        .peak = child.resource_usage_statistics.getMaxRss(),
    };
}

fn summarize(samples: []const Sample, case: Case, times: []f64) Stats {
    var first: f64 = 0;
    var peak: ?usize = null;
    for (samples) |sample| {
        if (sample.case != case) continue;
        if (sample.index == 0) first = sample.seconds else times[sample.index - 1] = sample.seconds;
        if (sample.peak_rss_bytes) |rss| peak = @max(peak orelse 0, rss);
    }
    std.mem.sort(f64, times, {}, std.sort.asc(f64));
    return .{
        .first_seconds = first,
        .repeat_median_seconds = (times[(times.len - 1) / 2] + times[times.len / 2]) / 2,
        .max_peak_rss_bytes = peak,
    };
}

fn compare(io: Io, arena: Allocator, out: *Io.Writer, root: Str, labels: [2]Str) !void {
    const Saved = struct { fixture: Json, cases: []const Case, repeats: usize, summary: std.json.ArrayHashMap(Stats) };
    var dirs: [2]Str = undefined;
    var runs: [2]Saved = undefined;
    for (labels, &dirs, &runs) |name, *dir, *result| {
        dir.* = try runPath(arena, root, name);
        const data = try readFile(io, arena, dir.*, "summary.json");
        result.* = try std.json.parseFromSliceLeaky(Saved, arena, data, .{ .ignore_unknown_fields = true });
        if (result.cases.len == 0 or result.repeats == std.math.maxInt(usize)) return error.InvalidSummary;
    }
    if (!jsonEqual(runs[0].fixture, runs[1].fixture) or !std.mem.eql(Case, runs[0].cases, runs[1].cases)) return error.DifferentFixturesOrCases;
    try out.writeAll("case                  first seconds (old/new)   repeat median (old/new)   speedup   max RSS MiB (old/new)\n");
    for (runs[0].cases) |case| {
        const first = try readFile(io, arena, dirs[0], try reportName(arena, case, 0));
        const reference = try checkReport(arena, case, first);
        for (dirs, runs, 0..) |dir, result, build| {
            const start: usize = if (build == 0) 1 else 0;
            for (start..result.repeats + 1) |index| {
                var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer scratch.deinit();
                const a = scratch.allocator();
                const name = try reportName(a, case, index);
                const report = try checkReport(a, case, try readFile(io, a, dir, name));
                if (!jsonEqual(reference, report)) {
                    std.debug.print("{s} differs from the first baseline report for {s}\n", .{ try join(a, &.{ dir, name }), @tagName(case) });
                    return error.ReportMismatch;
                }
            }
        }
        const old = runs[0].summary.map.get(@tagName(case)) orelse return error.MissingSummary;
        const new = runs[1].summary.map.get(@tagName(case)) orelse return error.MissingSummary;
        try out.print("{s:<21} {d:9.4}/{d:<9.4}   {d:9.4}/{d:<9.4}    {d:.2}x   {s}/{s}\n", .{
            @tagName(case),
            old.first_seconds,
            new.first_seconds,
            old.repeat_median_seconds,
            new.repeat_median_seconds,
            old.repeat_median_seconds / new.repeat_median_seconds,
            try rssMiB(arena, old),
            try rssMiB(arena, new),
        });
    }
    try out.writeAll("All reports match the first baseline report for their case (exact HTML bytes or parsed JSON).\n");
}

fn rssMiB(arena: Allocator, stats: Stats) !Str {
    const bytes = stats.max_peak_rss_bytes orelse return "n/a";
    return fmt(arena, "{d:.1}", .{@as(f64, @floatFromInt(bytes)) / (1 << 20)});
}

fn checkReport(arena: Allocator, case: Case, raw: Str) !Json {
    errdefer std.debug.print("Invalid report for {s}\n", .{@tagName(case)});
    if (case.isButton()) {
        try checkHtml(case, raw);
        // Cross-build HTML equality includes the markup as well as the visible rows.
        return .{ .string = raw };
    }
    const json = try std.json.parseFromSliceLeaky(Json, arena, raw, .{});
    const Report = struct {
        schema: Str,
        unresolvedGuids: []const Str,
        resolved: std.json.ArrayHashMap(Str) = .{},
        roots: []const struct { components: []const Component },
    };
    const report = try std.json.parseFromValueLeaky(Report, arena, json, .{ .ignore_unknown_fields = true });
    if (!eql(report.schema, "prefablens.diff.v2") or report.roots.len == 0) return error.InvalidDiff;
    const targets = case.targets();
    const components = report.roots[0].components;
    if (components.len != 1 + targets.len or report.unresolvedGuids.len != targets.len) return error.UnexpectedDiff;
    try checkComponent(components, "", "", "Position.x");
    var hits: usize = 0;
    for (targets) |target| {
        // In diff.v2, unresolvedGuids lists requests before resolution, including hits.
        for (report.unresolvedGuids) |guid| {
            if (eql(guid, target.guid)) break;
        } else return error.MissingGuidRequest;
        if (target.script) |script| {
            const resolved = report.resolved.map.get(target.guid) orelse return error.MissingScript;
            if (!pathEqual(resolved, script)) return error.WrongScriptPath;
            hits += 1;
        }
        try checkComponent(components, target.guid, target.script orelse "", "Value");
    }
    if (report.resolved.map.count() != hits) return error.UnexpectedResolvedGuid;
    return json;
}

const Component = struct {
    scriptGuid: ?Str,
    scriptName: Str = "",
    fields: []const Json,
};

fn checkComponent(components: []const Component, guid: Str, script: Str, field: Str) !void {
    for (components) |component| {
        if (!eql(component.scriptGuid orelse "", guid)) continue;
        if (guid.len != 0 and !pathEqual(component.scriptName, script)) return error.WrongDisplayedScript;
        for (component.fields) |change| {
            if (change != .object or change.object.count() != 4) continue;
            if (hasText(change, "path", field) and hasText(change, "status", "modified") and
                hasText(change, "before", "0") and hasText(change, "after", "1")) return;
        }
        return error.MissingFieldChange;
    }
    return error.MissingComponent;
}

fn hasText(object: Json, key: Str, expected: Str) bool {
    const value = object.object.get(key) orelse return false;
    return value == .string and eql(value.string, expected);
}

fn pathEqual(actual: Str, expected: Str) bool {
    if (actual.len != expected.len) return false;
    for (actual, expected) |a, b| {
        if (a != b and !(a == '\\' and b == '/')) return false;
    }
    return true;
}

fn checkHtml(case: Case, raw: Str) !void {
    // The generated report uses literal UTF-8 text nodes inside <main>. Check every
    // node so extra rows or an unresolved MonoBehaviour cannot pass on field text alone.
    const expected: []const Str = if (case == .@"button-position")
        &.{ "Benchmark", "components (1)", "RectTransform", "~", "Position.x", "0", "→", "1" }
    else
        &.{ "Benchmark", "components (1)", "Button", "‹Script: " ++ fixture.button_script ++ "›", "~", "Interactable", "1", "→", "0" };
    var tags = std.mem.tokenizeScalar(u8, raw, '<');
    var in_main = false;
    var i: usize = 0;
    while (tags.next()) |part| {
        const close = std.mem.findScalar(u8, part, '>') orelse return error.InvalidHtml;
        const tag = part[0..close];
        if (eql(tag, "main") or std.mem.startsWith(u8, tag, "main ")) in_main = true;
        if (eql(tag, "/main")) in_main = false;
        if (!in_main) continue;
        const text = std.mem.trim(u8, part[close + 1 ..], &std.ascii.whitespace);
        if (text.len == 0) continue;
        if (i >= expected.len or !pathEqual(text, expected[i])) return error.UnexpectedHtmlText;
        i += 1;
    }
    if (in_main or i != expected.len) return error.MissingHtmlText;
}

// JSON object order is immaterial, but the order of report rows is significant.
fn jsonEqual(a: Json, b: Json) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    switch (a) {
        .null => return true,
        .bool => return a.bool == b.bool,
        .integer => return a.integer == b.integer,
        .float => return a.float == b.float,
        .number_string => return eql(a.number_string, b.number_string),
        .string => return eql(a.string, b.string),
        .array => |array| {
            if (array.items.len != b.array.items.len) return false;
            for (array.items, b.array.items) |x, y| if (!jsonEqual(x, y)) return false;
        },
        .object => |object| {
            if (object.count() != b.object.count()) return false;
            var it = object.iterator();
            while (it.next()) |entry| {
                if (!jsonEqual(entry.value_ptr.*, b.object.get(entry.key_ptr.*) orelse return false)) return false;
            }
        },
    }
    return true;
}

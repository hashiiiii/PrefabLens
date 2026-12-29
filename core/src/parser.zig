const std = @import("std");
const yaml_scalar = @import("yaml_scalar.zig");
const model = @import("model.zig");
const source_map = @import("source.zig");
const Node = model.Node;
const Entry = model.Entry;
const Document = model.Document;

pub const Error = std.mem.Allocator.Error || error{NestingTooDeep};

const testing = std.testing;

fn parseOne(arena: std.mem.Allocator, src: []const u8) !Document {
    const docs = try parse(arena, src);
    try testing.expectEqual(@as(usize, 1), docs.len);
    return docs[0];
}

test "parseSpanned: retains exact source slices" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const src =
        "%YAML 1.1\r\n" ++
        "%TAG !u! tag:unity3d.com,2011:\r\n" ++
        "--- !u!1 &1\r\n" ++
        "GameObject:\r\n" ++
        "  # Keep this comment.\r\n" ++
        "  m_Name: \"Robot\\\"A\"\r\n" ++
        "  m_Component:\r\n" ++
        "  - component: {fileID: 4}\r\n" ++
        "\r\n" ++
        "--- !u!4 &4\r\n" ++
        "Transform:\r\n" ++
        "  m_GameObject: {fileID: 1}\r\n";

    const parsed = try parseSpanned(arena_state.allocator(), src);
    try testing.expectEqual(source_map.LineEnding.crlf, parsed.line_ending);
    try testing.expectEqual(@as(usize, 2), parsed.documents.len);
    try testing.expectEqualStrings(
        "--- !u!1 &1\r\nGameObject:\r\n  # Keep this comment.\r\n  m_Name: \"Robot\\\"A\"\r\n  m_Component:\r\n  - component: {fileID: 4}\r\n\r\n",
        parsed.documentBytes(0),
    );
    try testing.expectEqualStrings("1", parsed.document_spans[0].class_id.bytes(src));
    try testing.expectEqualStrings("1", parsed.document_spans[0].file_id.bytes(src));
    const components = model.findValue(parsed.documents[0].body.map, "m_Component").?;
    const item = components.seq[0];
    try testing.expectEqualStrings(
        "  - component: {fileID: 4}\r\n",
        parsed.sequenceItemBytes(item).?,
    );
    const component_ref = model.findValue(item.map, "component").?;
    try testing.expectEqualStrings("{fileID: 4}", parsed.nodeBytes(component_ref).?);
    const name = model.findValue(parsed.documents[0].body.map, "m_Name").?;
    try testing.expectEqualStrings("\"Robot\\\"A\"", parsed.nodeBytes(name).?);
}

test "parseSpanned: reports malformed syntax without changing parse" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const src = "--- !u!bad &oops\nGameObject:\n  missing colon\n";

    const parsed = try parseSpanned(arena_state.allocator(), src);
    try testing.expect(parsed.diagnostics.len >= 2);
    const docs = try parse(arena_state.allocator(), src);
    try testing.expectEqual(@as(usize, 1), docs.len);
}

test "parseSpanned: recognizes a direct document header after a UTF-8 BOM" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const src = "\xEF\xBB\xBF--- !u!114 &1\nMonoBehaviour:\n  m_Name: Existing\n";

    const parsed = try parseSpanned(arena_state.allocator(), src);

    try testing.expectEqual(@as(usize, 1), parsed.documents.len);
    try testing.expectEqual(@as(u32, 114), parsed.documents[0].class_id);
    try testing.expectEqual(@as(i64, 1), parsed.documents[0].file_id);
    try testing.expectEqualStrings(src, parsed.documentBytes(0));
    try testing.expectEqualStrings("--- !u!114 &1", parsed.document_spans[0].header.bytes(src));
    const name = model.findValue(parsed.documents[0].body.map, "m_Name").?;
    try testing.expectEqualStrings("Existing", parsed.nodeBytes(name).?);
}

test "parse: multiple documents" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\--- !u!1 &100
        \\GameObject:
        \\  m_Name: A
        \\--- !u!4 &200
        \\Transform:
        \\  m_GameObject: {fileID: 100}
    ;
    const docs = try parse(arena, src);
    try testing.expectEqual(@as(usize, 2), docs.len);
    try testing.expectEqual(@as(i64, 100), docs[0].file_id);
    try testing.expectEqual(@as(u32, 4), docs[1].class_id);
    try testing.expectEqualStrings("Transform", docs[1].type_name);
}

test "parse: stripped flag on PrefabInstance documents" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\--- !u!1 &500 stripped
        \\GameObject:
        \\  m_Name: NestedRoot
    ;
    const doc = try parseOne(arena, src);
    try testing.expect(doc.stripped);
}

test "parse: ref with guid and type, and a non-ref flow map (vector)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\--- !u!114 &114
        \\MonoBehaviour:
        \\  m_Script: {fileID: 11500000, guid: abcdef0123456789, type: 3}
        \\  m_LocalPosition: {x: 1, y: 2, z: 3}
        \\  maxHp: 100
    ;
    const doc = try parseOne(arena, src);
    const script = model.findValue(doc.body.map, "m_Script").?;
    try testing.expectEqual(@as(i64, 11500000), script.ref.file_id);
    try testing.expectEqualStrings("abcdef0123456789", script.ref.guid.?);
    try testing.expectEqual(@as(i64, 3), script.ref.type_id.?);

    const pos = model.findValue(doc.body.map, "m_LocalPosition").?;
    // A flow map without fileID stays a .map, not a .ref.
    const x = model.findValue(pos.map, "x").?;
    try testing.expectEqualStrings("1", x.scalar);

    const hp = model.findValue(doc.body.map, "maxHp").?;
    try testing.expectEqualStrings("100", hp.scalar);
}

test "parse: multi-entry sequence map (modifications)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\--- !u!1001 &1001
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications:
        \\    - target: {fileID: 7, guid: aaa, type: 3}
        \\      propertyPath: m_Name
        \\      value: Renamed
        \\      objectReference: {fileID: 0}
    ;
    const doc = try parseOne(arena, src);
    const mod = model.findValue(doc.body.map, "m_Modification").?;
    const mods = model.findValue(mod.map, "m_Modifications").?;
    try testing.expectEqual(@as(usize, 1), mods.seq.len);
    const item = mods.seq[0];
    try testing.expectEqualStrings("m_Name", model.findValue(item.map, "propertyPath").?.scalar);
    try testing.expectEqualStrings("Renamed", model.findValue(item.map, "value").?.scalar);
    try testing.expectEqual(@as(i64, 7), model.findValue(item.map, "target").?.ref.file_id);
}

test "parse: quoted scalar and empty flow seq" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: "Hello: World"
        \\  m_TagString: []
    ;
    const doc = try parseOne(arena, src);
    try testing.expectEqualStrings("Hello: World", model.findValue(doc.body.map, "m_Name").?.scalar);
    const tags = model.findValue(doc.body.map, "m_TagString").?;
    try testing.expectEqual(@as(usize, 0), tags.seq.len);
}

test "parse: quoted array elements keep colons inside the scalar" {
    const cases = [_]struct { yaml: []const u8, value: []const u8 }{
        .{ .yaml = "'foo:hoge:bar'", .value = "foo:hoge:bar" },
        .{ .yaml = "'foo: hoge:bar'", .value = "foo: hoge:bar" },
        .{ .yaml = "\"foo: hoge:bar\"", .value = "foo: hoge:bar" },
        .{ .yaml = "'it''s: a value'", .value = "it's: a value" },
        .{ .yaml = "\"say \\\"hello: world\\\"\"", .value = "say \"hello: world\"" },
        .{ .yaml = "\"C:\\\\path: value\"", .value = "C:\\path: value" },
    };
    for (cases) |case| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const src = try std.fmt.allocPrint(arena, "--- !u!114 &1\nMonoBehaviour:\n  texts:\n  - {s}\n", .{case.yaml});

        const doc = try parseOne(arena, src);
        const parsed = try parseSpanned(arena, src);

        // Both diff and merge parsing must keep the complete array element and its source span.
        try testing.expectEqual(@as(usize, 1), parsed.documents.len);
        try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);
        for ([_]Document{ doc, parsed.documents[0] }) |document| {
            const items = model.findValue(document.body.map, "texts").?.seq;
            try testing.expectEqual(@as(usize, 1), items.len);
            try testing.expect(items[0].* == .scalar);
            try testing.expectEqualStrings(case.value, items[0].scalar);
        }
        const item = model.findValue(parsed.documents[0].body.map, "texts").?.seq[0];
        try testing.expectEqualStrings(case.yaml, parsed.nodeBytes(item).?);
    }
}

test "parse: folded quoted array elements keep continuations and the next item" {
    for ([_]u8{ '\'', '"' }) |quote| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        // Unity aligns scalar continuations two spaces past the dash, just like later map keys.
        const src = try std.fmt.allocPrint(
            arena,
            "--- !u!114 &1\nMonoBehaviour:\n  texts:\n  - {c}prefix: first\n    second{c}\n  - next\n  m_Enabled: 1\n",
            .{ quote, quote },
        );

        const doc = try parseOne(arena, src);

        const items = model.findValue(doc.body.map, "texts").?.seq;
        try testing.expectEqual(@as(usize, 2), items.len);
        try testing.expect(items[0].* == .scalar);
        try testing.expectEqualStrings("prefix: first second", items[0].scalar);
        try testing.expectEqualStrings("next", items[1].scalar);
        try testing.expectEqualStrings("1", model.findValue(doc.body.map, "m_Enabled").?.scalar);
    }
}

test "parse: quoted keys and apostrophes in plain keys remain map entries" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    // Quotes around a key do not quote the entire mapping; an apostrophe inside a plain key is literal.
    const src =
        \\--- !u!114 &1
        \\MonoBehaviour:
        \\  items:
        \\  - 'key': first
        \\    other: second
        \\  - can't: third
    ;

    const doc = try parseOne(arena_state.allocator(), src);

    const items = model.findValue(doc.body.map, "items").?.seq;
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqualStrings("first", model.findValue(items[0].map, "key").?.scalar);
    try testing.expectEqualStrings("second", model.findValue(items[0].map, "other").?.scalar);
    try testing.expectEqualStrings("third", model.findValue(items[1].map, "can't").?.scalar);
}

test "parse: same-indent sequence inside a sequence map item" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\--- !u!1001 &1001
        \\PrefabInstance:
        \\  m_Modification:
        \\    m_Modifications:
        \\    - target: {fileID: 7}
        \\      addedObjects:
        \\      - {fileID: 1}
        \\      - {fileID: 2}
    ;
    const doc = try parseOne(arena, src);
    const mod = model.findValue(doc.body.map, "m_Modification").?;
    const mods = model.findValue(mod.map, "m_Modifications").?;
    try testing.expectEqual(@as(usize, 1), mods.seq.len);
    const item = mods.seq[0];
    try testing.expectEqual(@as(i64, 7), model.findValue(item.map, "target").?.ref.file_id);
    const added = model.findValue(item.map, "addedObjects").?;
    try testing.expectEqual(@as(usize, 2), added.seq.len);
    try testing.expectEqual(@as(i64, 1), added.seq[0].ref.file_id);
    try testing.expectEqual(@as(i64, 2), added.seq[1].ref.file_id);
}

test "parse: deeply nested flow value is rejected instead of overflowing the stack" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A scale that reproduces the depth that once overflowed the stack (crashed at ~14000 levels).
    // 5000 is far beyond any sane limit yet fits within the 200 KB file budget.
    const depth = 5000;
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(arena, "--- !u!114 &1\nMonoBehaviour:\n  m_Field: ");
    for (0..depth) |_| try src.appendSlice(arena, "{a: ");
    try src.appendSlice(arena, "1");
    for (0..depth) |_| try src.append(arena, '}');

    try testing.expectError(error.NestingTooDeep, parse(arena, src.items));
}

test "parse: allocation failure reaches the caller" {
    var buffer: [1]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);

    try testing.expectError(
        error.OutOfMemory,
        parse(fixed.allocator(), "--- !u!1 &1\nGameObject:\n  m_Name: A\n"),
    );
}

test "parse: sequence document body degrades to an empty map instead of crashing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Unity never writes a sequence as a document body, but hostile input can. Downstream
    // reads body.map unconditionally, so body must always be a map.
    const src =
        \\--- !u!1 &1
        \\GameObject:
        \\  - rogue
    ;
    const doc = try parseOne(arena, src);
    try testing.expectEqual(@as(usize, 0), doc.body.map.len);
}

test "parse: non-scalar guid in a ref degrades to null instead of crashing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\--- !u!114 &1
        \\MonoBehaviour:
        \\  m_Script: {fileID: 1, guid: {x: 1}, type: 3}
    ;
    const doc = try parseOne(arena, src);
    const script = model.findValue(doc.body.map, "m_Script").?;
    try testing.expectEqual(@as(i64, 1), script.ref.file_id);
    try testing.expect(script.ref.guid == null);
}

test "parse: CRLF line endings parse identically to LF" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src = "--- !u!1 &123\r\nGameObject:\r\n  m_Name: Player\r\n  m_IsActive: 1\r\n";
    const doc = try parseOne(arena, src);
    try testing.expectEqual(@as(u32, 1), doc.class_id);
    try testing.expectEqual(@as(i64, 123), doc.file_id);
    try testing.expectEqualStrings("GameObject", doc.type_name);
    try testing.expectEqualStrings("Player", model.findValue(doc.body.map, "m_Name").?.scalar);
    try testing.expectEqualStrings("1", model.findValue(doc.body.map, "m_IsActive").?.scalar);
}

test "parse: comment lines are skipped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\# leading comment before any document
        \\--- !u!1 &1
        \\# a comment at the document's top level
        \\GameObject:
        \\  # a comment among fields
        \\  m_Name: Player
        \\  m_IsActive: 1
    ;
    const doc = try parseOne(arena, src);
    try testing.expectEqualStrings("Player", model.findValue(doc.body.map, "m_Name").?.scalar);
    try testing.expectEqualStrings("1", model.findValue(doc.body.map, "m_IsActive").?.scalar);
}

test "parse: double-quoted scalar resolves backslash escapes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: "a\"b\\c"
    ;
    // scalar holds the literal value, not the source form (\" -> ", \\ -> \).
    const doc = try parseOne(arena, src);
    try testing.expectEqualStrings("a\"b\\c", model.findValue(doc.body.map, "m_Name").?.scalar);
}

test "parse: malformed class id and anchor default to 0" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\--- !u!xx &yy
        \\GameObject:
        \\  m_Name: A
    ;
    // The tolerant reader keeps the document even when it cannot recover its identity.
    const doc = try parseOne(arena, src);
    try testing.expectEqual(@as(u32, 0), doc.class_id);
    try testing.expectEqual(@as(i64, 0), doc.file_id);
}

test "parse: single-quoted scalar is unquoted" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: 'Hello: World'
    ;
    const doc = try parseOne(arena, src);
    try testing.expectEqualStrings("Hello: World", model.findValue(doc.body.map, "m_Name").?.scalar);
}

test "parse: a quoted scalar can span lines, and a blank line in it is a newline" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A blank line, plus a `#` and a `---` that land inside the value.
    const src =
        \\--- !u!1 &1
        \\GameObject:
        \\  m_Name: 'first
        \\
        \\    --- # second'
        \\  m_IsActive: 1
    ;
    const doc = try parseOne(arena, src);
    try testing.expectEqualStrings("first\n--- # second", model.findValue(doc.body.map, "m_Name").?.scalar);
    try testing.expectEqualStrings("1", model.findValue(doc.body.map, "m_IsActive").?.scalar);
}

test "parseSpanned: quoted punctuation stays in one flow entry" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const src =
        \\--- !u!114 &1
        \\MonoBehaviour:
        \\  m_Double: {value: "a,b{c}\"d", type: 3}
        \\  m_Single: {value: 'a,b{c}''d', type: 3}
    ;

    const parsed = try parseSpanned(arena_state.allocator(), src);

    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);
    const double = model.findValue(parsed.documents[0].body.map, "m_Double").?;
    try testing.expectEqualStrings("a,b{c}\"d", model.findValue(double.map, "value").?.scalar);
    const single = model.findValue(parsed.documents[0].body.map, "m_Single").?;
    try testing.expectEqualStrings("a,b{c}'d", model.findValue(single.map, "value").?.scalar);
}

test "parseSpanned: rejects invalid object references" {
    const invalid_values = [_][]const u8{
        "{fileID: 0, bogus: value}",
        "{fileID: 0, guid: bad, type: 3}",
        "{fileID: 0, guid: 0123456789abcdef0123456789abcdef}",
        "{fileID: 0, type: nope}",
        "{fileID: 0, guid: 0123456789abcdef0123456789abcdef, type: nope}",
        "{fileID: nope}",
        "{fileID: 0, fileID: 1}",
    };
    for (invalid_values) |invalid| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const src = try std.fmt.allocPrint(
            arena_state.allocator(),
            "--- !u!114 &1\nMonoBehaviour:\n  value: {s}\n",
            .{invalid},
        );

        const parsed = try parseSpanned(arena_state.allocator(), src);

        try testing.expect(parsed.diagnostics.len != 0);
    }
}

test "parseSpanned: invalid double-quoted escapes produce diagnostics" {
    const invalid_values = [_][]const u8{
        "\"bad\\q\"",
        "\"bad\\x1\"",
        "{fileID: 0, guid: \"bad\\q\", type: 3}",
        "{fileID: 0, guid: \"bad\\u12\", type: 3}",
    };
    for (invalid_values) |invalid| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const src = try std.fmt.allocPrint(
            arena_state.allocator(),
            "--- !u!114 &1\nMonoBehaviour:\n  value: {s}\n",
            .{invalid},
        );

        const parsed = try parseSpanned(arena_state.allocator(), src);

        try testing.expect(parsed.diagnostics.len != 0);
    }
}

test "parseSpanned: quotes inside plain flow scalars stay plain" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const src =
        \\--- !u!114 &1
        \\MonoBehaviour:
        \\  m_Single: {x: can't, y: 2}
        \\  m_Double: {x: a"b, y: 2}
    ;

    const parsed = try parseSpanned(arena_state.allocator(), src);

    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);
    const single = model.findValue(parsed.documents[0].body.map, "m_Single").?;
    try testing.expectEqualStrings("can't", model.findValue(single.map, "x").?.scalar);
    try testing.expectEqualStrings("2", model.findValue(single.map, "y").?.scalar);
    const double = model.findValue(parsed.documents[0].body.map, "m_Double").?;
    try testing.expectEqualStrings("a\"b", model.findValue(double.map, "x").?.scalar);
    try testing.expectEqualStrings("2", model.findValue(double.map, "y").?.scalar);
}

test "parseSpanned: malformed flow values produce diagnostics and valid spans" {
    const malformed_values = [_][]const u8{
        "{fileID: 1, bad}",
        "{fileID: 1",
        "{fileID: 1, guid: \"bad}",
        "[{fileID: 1}",
    };
    for (malformed_values) |malformed| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const src = try std.fmt.allocPrint(
            arena_state.allocator(),
            "--- !u!114 &1\nMonoBehaviour:\n  value: {s}\n",
            .{malformed},
        );

        const parsed = try parseSpanned(arena_state.allocator(), src);

        try testing.expect(parsed.diagnostics.len != 0);
        var spans = parsed.entry_spans.iterator();
        while (spans.next()) |entry| {
            try testing.expect(entry.value_ptr.whole.end <= src.len);
            try testing.expect(entry.value_ptr.key.end <= src.len);
            try testing.expect(entry.value_ptr.value.end <= src.len);
        }
    }
}

test "parseSpanned: malformed document structure produces diagnostics" {
    const malformed = [_][]const u8{
        "--- !u!114 &1\nMonoBehaviour:\n  - rogue\n",
        "--- !u!114 &1\n",
        "rogue: value\n--- !u!114 &1\nMonoBehaviour:\n  m_Value: 2\n",
        "--- !u!114 &1\nMonoBehaviour:\n  m_Value: 2\n  m_Value: duplicate\n",
        "--- !u!114 &1\nMonoBehaviour:\n  m_Items:\n  - target: {fileID: 1}\n    value: first\n    value: duplicate\n",
    };
    for (malformed) |input| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();

        const parsed = try parseSpanned(arena_state.allocator(), input);
        try testing.expect(parsed.diagnostics.len != 0);
    }
}

const Line = struct {
    indent: usize,
    text: []const u8,
    whole: source_map.Span,
    content: source_map.Span,
};

const Parser = struct {
    arena: std.mem.Allocator,
    lines: []const Line,
    source_bytes: []const u8,
    // Two-way diffs do not need source indexes, which require a hash-table write for each node.
    track_source: bool,
    pos: usize = 0,
    node_spans: std.AutoHashMapUnmanaged(*const Node, source_map.Span) = .empty,
    entry_spans: std.AutoHashMapUnmanaged(*const Node, source_map.EntrySpan) = .empty,
    sequence_item_spans: std.AutoHashMapUnmanaged(*const Node, source_map.Span) = .empty,
    document_spans: std.ArrayList(source_map.DocumentSpan) = .empty,
    diagnostics: std.ArrayList(source_map.Diagnostic) = .empty,

    fn peek(self: *const Parser) ?Line {
        return if (self.pos < self.lines.len) self.lines[self.pos] else null;
    }
    fn advance(self: *Parser) ?Line {
        const l = self.peek() orelse return null;
        self.pos += 1;
        return l;
    }
};

// Break into meaningful logical lines (indent + content). Drop blank lines, `%` directives,
// and `#` comments.
fn tokenize(arena: std.mem.Allocator, source_bytes: []const u8, join_folded_lines: bool) std.mem.Allocator.Error![]Line {
    var lines: std.ArrayList(Line) = .empty;
    var folded_text: std.ArrayList(u8) = .empty;
    var blank_lines: usize = 0;
    var start: usize = 0;
    while (start < source_bytes.len) {
        const end = std.mem.indexOfScalarPos(u8, source_bytes, start, '\n') orelse source_bytes.len;
        const whole_end = if (end < source_bytes.len) end + 1 else end;
        defer start = whole_end;
        const raw_end = if (end > start and source_bytes[end - 1] == '\r') end - 1 else end;
        // Treat a leading UTF-8 BOM as metadata. Keep the original line span so
        // source patches still include the BOM and retain all original offsets.
        const bom_len: usize = if (start == 0 and std.mem.startsWith(u8, source_bytes, source_map.bom)) source_map.bom.len else 0;
        const raw_start = start + bom_len;
        const raw = source_bytes[raw_start..raw_end];
        var indent: usize = 0;
        while (indent < raw.len and raw[indent] == ' ') indent += 1;
        const raw_content = raw[indent..];
        if (raw_content.len == 0) {
            blank_lines += 1;
            continue;
        }
        defer blank_lines = 0;
        if (join_folded_lines and lines.items.len > 0 and shouldContinueLine(lines.getLast(), indent)) {
            const prev = &lines.items[lines.items.len - 1];
            if (folded_text.items.len == 0) try folded_text.appendSlice(arena, prev.text);
            try foldBreak(arena, &folded_text, blank_lines);
            try folded_text.appendSlice(arena, raw_content);
            // The opening quote may be on an earlier physical line.
            folded_text.items.len = withoutComment(folded_text.items).len;
            prev.text = folded_text.items;
            continue;
        }
        const content = withoutComment(raw_content);
        // Only leading directives precede the document. Dropping a line that
        // starts with % inside a mapping could hide an unsupported field.
        if (content.len != 0 and content[0] == '%' and lines.items.len == 0 and indent == 0) continue;
        if (content.len != 0 and content[0] != '#') {
            folded_text = .empty;
            try lines.append(arena, .{
                .indent = indent,
                .text = content,
                .whole = .{ .start = start, .end = whole_end },
                .content = .{ .start = raw_start + indent, .end = raw_start + indent + content.len },
            });
        }
    }
    return lines.toOwnedSlice(arena);
}

fn shouldContinueLine(prev: Line, indent: usize) bool {
    // Sibling and parent lines cannot continue the previous scalar.
    if (indent <= prev.indent) return false;
    if (std.mem.startsWith(u8, prev.text, "- ")) {
        const text = std.mem.trimStart(u8, prev.text[1..], " ");
        const kv = splitKeyValue(text);
        const value = if (kv.has_colon) kv.value else text;
        if (value.len == 0) return false;
        if (looksLikeMapEntry(text)) return indent > prev.indent + (prev.text.len - text.len);
        return true;
    }
    const kv = splitKeyValue(prev.text);
    return kv.has_colon and kv.value.len > 0;
}

fn foldBreak(arena: std.mem.Allocator, text: *std.ArrayList(u8), blank_lines: usize) !void {
    const trimmed = std.mem.trimEnd(u8, text.items, " \t");
    const slashes = trimmed.len - std.mem.trimEnd(u8, trimmed, "\\").len;
    const unpaired = slashes % 2 == 1;
    const double_quoted = (unpaired or blank_lines != 0) and scanLine(text.items).quote == '"';
    const escaped = double_quoted and unpaired and trimmed.len == text.items.len;
    // An escape can protect the first trailing space instead of the line break.
    text.items.len = if (escaped) trimmed.len - 1 else if (double_quoted and unpaired) trimmed.len + 1 else trimmed.len;
    if (blank_lines == 0) {
        if (!escaped) try text.append(arena, ' ');
    } else if (double_quoted) {
        // The decoder expects escapes, not raw newlines, inside double quotes.
        for (0..blank_lines) |_| try text.appendSlice(arena, "\\n");
    } else try text.appendNTimes(arena, '\n', blank_lines);
}

fn withoutComment(line: []const u8) []const u8 {
    // Most Unity YAML lines have no comment marker and need no quote-state scan.
    if (std.mem.indexOfScalar(u8, line, '#') == null) return line;
    return scanLine(line).content;
}

fn scanLine(line: []const u8) struct { content: []const u8, quote: ?u8 } {
    var quote: ?u8 = null;
    var scalar_start = true;
    var flow_depth: usize = 0;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        if (quote) |delimiter| {
            if (delimiter == '"' and ch == '\\') {
                i += 1;
            } else if (ch == delimiter) {
                if (delimiter == '\'' and i + 1 < line.len and line[i + 1] == '\'') {
                    i += 1;
                } else quote = null;
            }
            continue;
        }
        if (ch == '#' and (i == 0 or std.ascii.isWhitespace(line[i - 1])))
            return .{ .content = std.mem.trimEnd(u8, line[0..i], " \t"), .quote = null };
        if ((ch == '\'' or ch == '"') and scalar_start) {
            quote = ch;
            scalar_start = false;
        } else if ((ch == '[' or ch == '{') and scalar_start) {
            flow_depth += 1;
            scalar_start = true;
        } else if ((ch == ']' or ch == '}') and flow_depth != 0) {
            flow_depth -= 1;
            scalar_start = false;
        } else if (ch == ',' and flow_depth != 0) {
            scalar_start = true;
        } else if ((ch == ':' or (ch == '-' and scalar_start)) and
            (i + 1 == line.len or std.ascii.isWhitespace(line[i + 1])))
        {
            scalar_start = true;
        } else if (!std.ascii.isWhitespace(ch)) scalar_start = false;
    }
    return .{ .content = line, .quote = quote };
}

fn validText(bytes: []const u8) bool {
    return std.unicode.utf8ValidateSlice(bytes) and std.mem.indexOfScalar(u8, bytes, 0) == null;
}

pub const ReadError = Error || error{ InvalidText, DuplicateKey };

pub fn parse(arena: std.mem.Allocator, source_bytes: []const u8) ReadError![]Document {
    if (!validText(source_bytes)) return error.InvalidText;
    var p = Parser{
        .arena = arena,
        .source_bytes = source_bytes,
        .lines = try tokenize(arena, source_bytes, true),
        .track_source = false,
    };
    const documents = try parseDocuments(&p);
    for (p.diagnostics.items) |diagnostic| if (diagnostic == .duplicate_key) return error.DuplicateKey;
    return documents;
}

pub fn parseSpanned(arena: std.mem.Allocator, source_bytes: []const u8) Error!source_map.ParsedFile {
    var p = Parser{
        .arena = arena,
        .source_bytes = source_bytes,
        // Joined text has no direct source offsets. Keep physical lines so merge
        // callers retain diagnostics for folded input and fall back safely.
        .lines = try tokenize(arena, source_bytes, false),
        .track_source = true,
    };
    // A custom resolution can introduce invalid text after planning. Diagnose it
    // here so both merge inputs and the fully patched result use the same rule.
    if (!validText(source_bytes)) try p.diagnostics.append(arena, .invalid_text);
    // A bare CR is a YAML line break, but the span index splits on LF only.
    var remaining = source_bytes;
    while (std.mem.indexOfScalar(u8, remaining, '\r')) |at| {
        remaining = remaining[at + 1 ..];
        if (remaining.len == 0 or remaining[0] != '\n') {
            try p.diagnostics.append(arena, .invalid_text);
            break;
        }
    }
    const documents = try parseDocuments(&p);
    return .{
        .bytes = source_bytes,
        .documents = documents,
        .document_spans = try p.document_spans.toOwnedSlice(arena),
        .node_spans = p.node_spans,
        .entry_spans = p.entry_spans,
        .sequence_item_spans = p.sequence_item_spans,
        .diagnostics = try p.diagnostics.toOwnedSlice(arena),
        .line_ending = if (std.mem.indexOf(u8, source_bytes, "\r\n") != null) .crlf else .lf,
    };
}

fn parseDocuments(p: *Parser) Error![]Document {
    var docs: std.ArrayList(Document) = .empty;
    while (p.peek()) |line| {
        if (!std.mem.startsWith(u8, line.text, "---")) {
            try p.diagnostics.append(p.arena, .unconsumed_line);
            _ = p.advance();
            continue;
        }
        const doc_start = line.whole.start;
        const header = line;
        try docs.append(p.arena, try parseDocument(p));
        if (p.track_source) {
            const doc_end = if (p.peek()) |next| next.whole.start else p.source_bytes.len;
            try p.document_spans.append(p.arena, .{
                .whole = .{ .start = doc_start, .end = doc_end },
                .header = header.content,
                .class_id = spanToken(p.source_bytes, header.text, header.content.start, "!u!"),
                .file_id = spanToken(p.source_bytes, header.text, header.content.start, "&"),
            });
        }
    }
    return docs.toOwnedSlice(p.arena);
}

fn parseDocument(p: *Parser) Error!Document {
    const header = p.advance().?; // "--- !u!1 &123 [stripped]"
    var toks = std.mem.tokenizeScalar(u8, header.text, ' ');
    const marker = toks.next() orelse "";
    const class = std.mem.cutPrefix(u8, toks.next() orelse "", "!u!") orelse "";
    const anchor = std.mem.cutPrefix(u8, toks.next() orelse "", "&") orelse "";
    const class_id = std.fmt.parseInt(u32, class, 10) catch 0;
    const file_id = std.fmt.parseInt(i64, anchor, 10) catch 0;
    const suffix = toks.next();
    const stripped = suffix != null and std.mem.eql(u8, suffix.?, "stripped");
    // Unity reads the header more strictly than a fileID field. Extra spaces
    // or a leading plus can make it skip the entire component on import.
    if (header.indent != 0 or !std.mem.eql(u8, marker, "---") or class_id == 0 or file_id == 0 or
        std.mem.indexOfAny(u8, class, "_+") != null or std.mem.indexOfAny(u8, anchor, "_+") != null or
        std.mem.indexOf(u8, std.mem.trimEnd(u8, header.text, " "), "  ") != null or
        (suffix != null and !stripped) or toks.next() != null)
        try p.diagnostics.append(p.arena, .invalid_document_header);

    var type_name: []const u8 = "";
    var body: *Node = undefined;
    if (p.peek()) |first| {
        if (!std.mem.startsWith(u8, first.text, "---")) {
            _ = p.advance(); // the "TypeName:" line at indent 0
            if (first.indent != 0 or !std.mem.endsWith(u8, first.text, ":"))
                try p.diagnostics.append(p.arena, .missing_type_name);
            type_name = stripTrailingColon(first.text);
            if (p.track_source) {
                if (@import("classid.zig").typeName(class_id)) |known| {
                    if (!std.mem.eql(u8, known, type_name)) try p.diagnostics.append(p.arena, .invalid_document_header);
                }
                // The root stays a raw Unity type name, never a quoted field key.
                if (!yaml_scalar.validToken(type_name, .block) or type_name[0] == '\'' or type_name[0] == '"')
                    try p.diagnostics.append(p.arena, .missing_type_name);
            }
            body = try parseBlock(p, indentOfNext(p, 2), 0);
            // Downstream reads body.map unconditionally. A malformed body parsed as a
            // sequence must not escape as a non-map node.
            if (body.* != .map) {
                try p.diagnostics.append(p.arena, .non_map_document_body);
                body = try emptyMap(p.arena);
            }
        } else {
            try p.diagnostics.append(p.arena, .missing_type_name);
            body = try emptyMap(p.arena);
        }
    } else {
        try p.diagnostics.append(p.arena, .missing_type_name);
        body = try emptyMap(p.arena);
    }

    return Document{
        .class_id = class_id,
        .file_id = file_id,
        .type_name = type_name,
        .stripped = stripped,
        .body = body,
    };
}

fn spanToken(source_bytes: []const u8, text: []const u8, text_start: usize, marker: []const u8) source_map.Span {
    const at = std.mem.indexOf(u8, text, marker) orelse return .{ .start = text_start, .end = text_start };
    const start = text_start + at + marker.len;
    var end = start;
    while (end < source_bytes.len and source_bytes[end] != ' ' and source_bytes[end] != '\r' and source_bytes[end] != '\n') end += 1;
    return .{ .start = start, .end = end };
}

fn spanForSlice(source_bytes: []const u8, slice: []const u8) ?source_map.Span {
    const source_start = @intFromPtr(source_bytes.ptr);
    const slice_start = @intFromPtr(slice.ptr);
    if (slice_start < source_start) return null;
    const start = slice_start - source_start;
    if (start > source_bytes.len or slice.len > source_bytes.len - start) return null;
    return .{ .start = start, .end = start + slice.len };
}

// Indent of the body's first field (Unity uses 2, handled leniently): peek at the next line,
// use its indent if deeper than 0, otherwise the default.
fn indentOfNext(p: *const Parser, default_indent: usize) usize {
    if (p.peek()) |l| if (l.indent > 0 and !std.mem.startsWith(u8, l.text, "---")) return l.indent;
    return default_indent;
}

// Unity YAML nesting is at most a few levels. A generously margined cap to reject
// hostile input that would overflow the stack up front.
const max_nesting_depth: usize = 128;

// Parse a block (mapping or sequence) whose entries line up exactly at `indent`.
fn parseBlock(p: *Parser, indent: usize, depth: usize) Error!*Node {
    if (depth > max_nesting_depth) return error.NestingTooDeep;
    const first = p.peek() orelse return emptyMap(p.arena);
    if (first.indent < indent or std.mem.startsWith(u8, first.text, "---")) return emptyMap(p.arena);
    if (std.mem.startsWith(u8, first.text, "- ") or std.mem.eql(u8, first.text, "-")) {
        return parseSeq(p, indent, depth);
    }
    return parseMap(p, indent, depth);
}

fn parseMap(p: *Parser, indent: usize, depth: usize) Error!*Node {
    var entries: std.ArrayList(Entry) = .empty;
    const start = if (p.peek()) |first| first.whole.start else 0;
    while (p.peek()) |line| {
        if (line.indent != indent) break;
        if (std.mem.startsWith(u8, line.text, "---")) break;
        if (std.mem.startsWith(u8, line.text, "- ") or std.mem.eql(u8, line.text, "-")) break;
        _ = p.advance();
        const kv = splitKeyValue(line.text);
        if (!kv.has_colon) try p.diagnostics.append(p.arena, .invalid_map_entry);
        const value = if (kv.value.len == 0)
            try parseNestedValue(p, indent, depth)
        else
            try parseValue(p, kv.value, depth, .block);
        if (kv.has_colon) try putEntrySpan(p, value, kv, line.whole, .invalid_map_entry);
        try appendEntry(p, &entries, kv.key, value, .block);
    }
    const node = try mapping(p, &entries, depth != 0);
    const end = if (p.pos > 0) p.lines[p.pos - 1].whole.end else start;
    if (p.track_source) try p.node_spans.put(p.arena, node, .{ .start = start, .end = end });
    return node;
}

// Value of a "key:" line with nothing after the colon: a deeper-indented nested block,
// or a block sequence whose dashes line up at the key's own indent (a Unity convention,
// where `m_Component:` is immediately followed by `- component: {...}` at the same column).
// A blank value is an empty scalar. Only an explicit {} denotes an empty map.
fn parseNestedValue(p: *Parser, key_indent: usize, depth: usize) Error!*Node {
    if (p.peek()) |next| {
        const is_dash = std.mem.startsWith(u8, next.text, "- ") or std.mem.eql(u8, next.text, "-");
        if (next.indent > key_indent or (is_dash and next.indent == key_indent)) {
            return parseBlock(p, next.indent, depth + 1);
        }
    }
    return makeNode(p.arena, .{ .scalar = "" });
}

fn parseSeq(p: *Parser, indent: usize, depth: usize) Error!*Node {
    var items: std.ArrayList(*Node) = .empty;
    const start = if (p.peek()) |first| first.whole.start else 0;
    while (p.peek()) |line| {
        if (line.indent != indent) break;
        if (!(std.mem.startsWith(u8, line.text, "- ") or std.mem.eql(u8, line.text, "-"))) break;
        _ = p.advance();
        const rest = if (line.text.len >= 2) std.mem.trimStart(u8, line.text[1..], " ") else "";
        const item = if (rest.len == 0) blk: {
            // Only a deeper block belongs to this dash. A sibling or a parent
            // field leaves an empty item, just as a blank mapping value does.
            if (p.peek()) |next| {
                if (next.indent > indent) break :blk try parseBlock(p, next.indent, depth + 1);
            }
            break :blk try makeNode(p.arena, .{ .scalar = "" });
        } else if (looksLikeMapEntry(rest)) blk: {
            // Extra spaces after the dash also shift the continuation column.
            const column = indent + (line.text.len - rest.len);
            break :blk try parseSeqMapItem(p, column, rest, depth, line.whole.start);
        } else try parseValue(p, rest, depth, .block);
        if (p.track_source) try p.sequence_item_spans.put(p.arena, item, .{
            .start = line.whole.start,
            .end = p.lines[p.pos - 1].whole.end,
        });
        try items.append(p.arena, item);
    }
    const node = try makeNode(p.arena, .{ .seq = try items.toOwnedSlice(p.arena) });
    const end = if (p.pos > 0) p.lines[p.pos - 1].whole.end else start;
    if (p.track_source) try p.node_spans.put(p.arena, node, .{ .start = start, .end = end });
    return node;
}

// A sequence item that is a mapping. Example:
//   - target: {fileID: 0}
//     propertyPath: m_Name
//     value: Foo
fn parseSeqMapItem(p: *Parser, key_indent: usize, first_line: []const u8, depth: usize, item_start: usize) Error!*Node {
    var entries: std.ArrayList(Entry) = .empty;
    const kv = splitKeyValue(first_line);
    if (!kv.has_colon) try p.diagnostics.append(p.arena, .invalid_map_entry);
    const first_value = if (kv.value.len == 0)
        try parseNestedValue(p, key_indent, depth)
    else
        try parseValue(p, kv.value, depth, .block);
    try appendEntry(p, &entries, kv.key, first_value, .block);
    try putEntrySpan(p, first_value, kv, spanForSlice(p.source_bytes, first_line), .invalid_map_entry);
    while (p.peek()) |line| {
        if (line.indent != key_indent) break;
        if (std.mem.startsWith(u8, line.text, "- ") or std.mem.eql(u8, line.text, "-")) break;
        if (std.mem.startsWith(u8, line.text, "---")) break;
        _ = p.advance();
        const e = splitKeyValue(line.text);
        if (!e.has_colon) try p.diagnostics.append(p.arena, .invalid_map_entry);
        const value = if (e.value.len == 0)
            try parseNestedValue(p, key_indent, depth)
        else
            try parseValue(p, e.value, depth, .block);
        try putEntrySpan(p, value, e, line.whole, .invalid_map_entry);
        try appendEntry(p, &entries, e.key, value, .block);
    }
    const node = try mapping(p, &entries, true);
    const item_end = if (p.pos > 0) p.lines[p.pos - 1].whole.end else item_start;
    if (p.track_source) try p.node_spans.put(p.arena, node, .{ .start = item_start, .end = item_end });
    return node;
}

fn putEntrySpan(
    p: *Parser,
    value: *Node,
    kv: KV,
    whole: ?source_map.Span,
    diagnostic: source_map.Diagnostic,
) !void {
    if (!p.track_source) return;
    const key = spanForSlice(p.source_bytes, kv.key) orelse {
        try p.diagnostics.append(p.arena, diagnostic);
        return;
    };
    const value_span = spanForSlice(p.source_bytes, kv.value) orelse {
        try p.diagnostics.append(p.arena, diagnostic);
        return;
    };
    if (value.* == .scalar and value_span.start == value_span.end) {
        // Empty values still have an editable token position after the separator.
        var position = value_span.start;
        if (position < p.source_bytes.len and p.source_bytes[position] == ' ') position += 1;
        try p.node_spans.put(p.arena, value, .{ .start = position, .end = position });
    }
    try p.entry_spans.put(p.arena, value, .{
        .whole = whole orelse {
            try p.diagnostics.append(p.arena, diagnostic);
            return;
        },
        .key = key,
        .value = value_span,
    });
}

// ---------- helpers ----------

fn makeNode(arena: std.mem.Allocator, value: Node) std.mem.Allocator.Error!*Node {
    const n = try arena.create(Node);
    n.* = value;
    return n;
}

fn emptyMap(arena: std.mem.Allocator) std.mem.Allocator.Error!*Node {
    return makeNode(arena, .{ .map = &[_]Entry{} });
}

fn appendEntry(p: *Parser, entries: *std.ArrayList(Entry), raw_key: []const u8, value: *Node, style: yaml_scalar.Style) Error!void {
    // Entry spans retain the original token. Matching must use its decoded
    // value or quoting can hide a duplicate field or a Unity reference.
    const key = yaml_scalar.decode(p.arena, raw_key) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidValue => blk: {
            try p.diagnostics.append(p.arena, .invalid_map_entry);
            break :blk raw_key;
        },
    };
    if (p.track_source) {
        if (key.len == 0 or !yaml_scalar.validToken(raw_key, style) or
            (raw_key[0] != '\'' and raw_key[0] != '"' and std.mem.indexOfAny(u8, raw_key, "{}\t") != null))
            try p.diagnostics.append(p.arena, .invalid_map_entry);
    }
    try entries.append(p.arena, .{ .key = key, .value = value });
}

fn stripTrailingColon(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " ");
    return if (t.len > 0 and t[t.len - 1] == ':') t[0 .. t.len - 1] else t;
}

const KV = struct { key: []const u8, value: []const u8, has_colon: bool };

// Split "key: value" / "key:" at the first ": " or a trailing ":".
// Don't split inside a flow value (the value starts after the first colon).
fn splitKeyValue(raw: []const u8) KV {
    const line = std.mem.trimStart(u8, raw, " ");
    var i: usize = 0;
    // Only a leading quote can hide separators. Keep quote handling out of the scan for plain keys.
    if (line.len > 0 and (line[0] == '\'' or line[0] == '"')) {
        const delimiter = line[0];
        i = 1;
        while (i < line.len) : (i += 1) {
            if (delimiter == '"' and line[i] == '\\') {
                i += 1;
            } else if (line[i] == delimiter) {
                if (delimiter == '\'' and i + 1 < line.len and line[i + 1] == '\'') {
                    i += 1;
                } else {
                    i += 1;
                    break;
                }
            }
        }
    }
    while (i < line.len) : (i += 1) {
        if (line[i] == ':' and (i + 1 == line.len or line[i + 1] == ' ' or line[i + 1] == '\t')) {
            const key = std.mem.trim(u8, line[0..i], " ");
            const value = std.mem.trim(u8, line[i + 1 ..], " \t");
            return .{ .key = key, .value = value, .has_colon = true };
        }
    }
    return .{ .key = std.mem.trim(u8, line, " "), .value = line[line.len..], .has_colon = false };
}

fn looksLikeMapEntry(s: []const u8) bool {
    if (s.len > 0 and (s[0] == '{' or s[0] == '[')) return false;
    const kv = splitKeyValue(s);
    return kv.has_colon and kv.key.len > 0;
}

fn parseValue(p: *Parser, raw: []const u8, depth: usize, style: yaml_scalar.Style) Error!*Node {
    const arena = p.arena;
    if (depth > max_nesting_depth) return error.NestingTooDeep;
    const s = std.mem.trim(u8, raw, " \t");
    if (s.len == 0) return makeNode(arena, .{ .scalar = "" });
    const n = if (s[0] == '{') blk: {
        if (s.len < 2 or s[s.len - 1] != '}') try p.diagnostics.append(arena, .invalid_flow_value);
        break :blk try parseFlow(p, s, depth);
    } else if (s[0] == '[') blk: {
        if (s.len < 2 or s[s.len - 1] != ']') try p.diagnostics.append(arena, .invalid_flow_value);
        break :blk try parseFlowSeq(p, s, depth);
    } else blk: {
        if (p.track_source and !yaml_scalar.validToken(s, style)) try p.diagnostics.append(arena, .invalid_flow_value);
        const scalar = yaml_scalar.decode(arena, s) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidValue => {
                try p.diagnostics.append(arena, .invalid_flow_value);
                break :blk try makeNode(arena, .{ .scalar = s });
            },
        };
        break :blk try makeNode(arena, .{ .scalar = scalar });
    };
    if (p.track_source) {
        if (spanForSlice(p.source_bytes, s)) |span| {
            try p.node_spans.put(arena, n, span);
        } else {
            try p.diagnostics.append(arena, .invalid_flow_value);
        }
    }
    return n;
}

// Unity emits most references in these two forms. Avoid allocating a map and
// scalar nodes for them, but leave other spellings to the full flow parser.
fn simpleReference(inner: []const u8, track_source: bool) ?model.Ref {
    const value = std.mem.cutPrefix(u8, std.mem.trim(u8, inner, " "), "fileID: ") orelse return null;
    if (referenceInteger(value)) |file_id| return .{ .file_id = file_id };

    // Merge needs the inner entry spans and strict GUID diagnostics. Two-way
    // diffs retain even short GUIDs, just like the general parser.
    if (track_source) return null;
    const file_id, const rest = std.mem.cut(u8, value, ", guid: ") orelse return null;
    const guid, const type_id = std.mem.cut(u8, rest, ", type: ") orelse return null;
    if (guid.len == 0) return null;
    for (guid) |byte| if (!std.ascii.isHex(byte)) return null;
    return .{
        .file_id = referenceInteger(file_id) orelse return null,
        .guid = guid,
        .type_id = referenceInteger(type_id) orelse return null,
    };
}

// Parse a flow mapping `{a: b, c: d}`. Returns a Ref node if it has a `fileID` key.
fn parseFlow(p: *Parser, s: []const u8, depth: usize) Error!*Node {
    const arena = p.arena;
    const inner = stripBrackets(s, '{', '}');
    // The scalar entries would otherwise be parsed one level deeper.
    if (depth < max_nesting_depth and s[s.len - 1] == '}') {
        if (simpleReference(inner, p.track_source)) |ref| return makeNode(arena, .{ .ref = ref });
    }
    var entries: std.ArrayList(Entry) = .empty;
    var it = splitTopLevel(inner);
    var iterator_error_reported = false;
    while (it.next()) |part| {
        if (it.invalid and !iterator_error_reported) {
            try p.diagnostics.append(arena, .invalid_flow_value);
            iterator_error_reported = true;
        }
        const kv = splitKeyValue(part);
        if (!kv.has_colon or kv.key.len == 0) {
            try p.diagnostics.append(arena, .invalid_flow_value);
            continue;
        }
        if (std.mem.endsWith(u8, part, ":")) try p.diagnostics.append(arena, .invalid_flow_value);
        const value = try parseValue(p, kv.value, depth + 1, .flow);
        try putEntrySpan(p, value, kv, spanForSlice(p.source_bytes, part), .invalid_flow_value);
        try appendEntry(p, &entries, kv.key, value, .flow);
    }
    if (it.invalid and !iterator_error_reported) try p.diagnostics.append(arena, .invalid_flow_value);
    return mapping(p, &entries, true);
}

// Block and flow syntax describe the same reference. Only the document body
// itself is always a map, even if the component declares a field named fileID.
fn mapping(p: *Parser, entries: *std.ArrayList(Entry), allow_reference: bool) Error!*Node {
    const arena = p.arena;
    const es = try entries.toOwnedSlice(arena);
    if (try hasDuplicateKey(arena, es)) try p.diagnostics.append(arena, .duplicate_key);
    if (allow_reference) if (model.findValue(es, "fileID")) |fid_node| {
        // A custom record can have a fileID field too. Keep the entire map for
        // diffs and let merge reject the ambiguous shape via diagnostics.
        if (!objectReferenceIsValid(es)) {
            try p.diagnostics.append(arena, .invalid_flow_value);
            for (es) |entry| {
                if (!std.mem.eql(u8, entry.key, "fileID") and !std.mem.eql(u8, entry.key, "guid") and
                    !std.mem.eql(u8, entry.key, "type")) return makeNode(arena, .{ .map = es });
            }
        }
        return makeNode(arena, .{ .ref = .{
            .file_id = scalarToI64(fid_node) orelse 0,
            .guid = if (model.findValue(es, "guid")) |g| scalarString(g) else null,
            .type_id = if (model.findValue(es, "type")) |t| scalarToI64(t) else null,
        } });
    };
    return makeNode(arena, .{ .map = es });
}

fn hasDuplicateKey(arena: std.mem.Allocator, entries: []const Entry) !bool {
    // Small flow maps dominate Unity assets. Large dictionaries need a linear
    // check, but an index per vector would stay allocated in the parse arena.
    if (entries.len <= 16) {
        for (entries, 0..) |entry, i| if (model.findValue(entries[0..i], entry.key) != null) return true;
        return false;
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(arena);
    try seen.ensureTotalCapacity(arena, @intCast(entries.len));
    for (entries) |entry| if (seen.getOrPutAssumeCapacity(entry.key).found_existing) return true;
    return false;
}

fn objectReferenceIsValid(entries: []const Entry) bool {
    var file_id_count: usize = 0;
    var guid_count: usize = 0;
    var type_count: usize = 0;
    for (entries) |entry| {
        if (entry.value.* != .scalar) return false;
        if (std.mem.eql(u8, entry.key, "fileID")) {
            file_id_count += 1;
        } else if (std.mem.eql(u8, entry.key, "guid")) {
            guid_count += 1;
        } else if (std.mem.eql(u8, entry.key, "type")) {
            type_count += 1;
        } else {
            return false;
        }
    }
    if (file_id_count != 1) return false;
    const file_id = scalarToI64(model.findValue(entries, "fileID").?) orelse return false;
    if (guid_count == 0 and type_count == 0) return true;
    if (guid_count != 1 or type_count != 1) return false;
    const guid = scalarString(model.findValue(entries, "guid").?) orelse return false;
    // An empty GUID cannot prove that a non-null target lives in another asset.
    if (!isUnityGuid(guid) or (file_id != 0 and std.mem.allEqual(u8, guid, '0'))) return false;
    return scalarToI64(model.findValue(entries, "type").?) != null;
}

fn isUnityGuid(guid: []const u8) bool {
    if (guid.len != 32) return false;
    for (guid) |byte| {
        if (!std.ascii.isHex(byte)) return false;
    }
    return true;
}

fn scalarString(n: *const Node) ?[]const u8 {
    return switch (n.*) {
        .scalar => |s| s,
        else => null,
    };
}

fn parseFlowSeq(p: *Parser, s: []const u8, depth: usize) Error!*Node {
    const arena = p.arena;
    const inner = std.mem.trim(u8, stripBrackets(s, '[', ']'), " \t");
    var items: std.ArrayList(*Node) = .empty;
    if (inner.len != 0) {
        var it = splitTopLevel(inner);
        var iterator_error_reported = false;
        while (it.next()) |part| {
            if (it.invalid and !iterator_error_reported) {
                try p.diagnostics.append(arena, .invalid_flow_value);
                iterator_error_reported = true;
            }
            const t = std.mem.trim(u8, part, " \t");
            if (t.len == 0) {
                try p.diagnostics.append(arena, .invalid_flow_value);
            } else {
                try items.append(arena, try parseValue(p, t, depth + 1, .flow));
            }
        }
        if (it.invalid and !iterator_error_reported) try p.diagnostics.append(arena, .invalid_flow_value);
    }
    return makeNode(arena, .{ .seq = try items.toOwnedSlice(arena) });
}

fn scalarToI64(n: *const Node) ?i64 {
    return referenceInteger(scalarString(n) orelse return null);
}

fn referenceInteger(s: []const u8) ?i64 {
    // Zig accepts separators in decimal literals. They must not make distinct
    // Unity identifiers alias the same target in either reference parser.
    if (std.mem.indexOfScalar(u8, s, '_') != null) return null;
    return std.fmt.parseInt(i64, std.mem.trim(u8, s, " "), 10) catch null;
}

fn stripBrackets(s: []const u8, open: u8, close: u8) []const u8 {
    var t = std.mem.trim(u8, s, " ");
    if (t.len >= 1 and t[0] == open) t = t[1..];
    if (t.len >= 1 and t[t.len - 1] == close) t = t[0 .. t.len - 1];
    return t;
}

fn supportedDoubleQuoteEscape(byte: u8) bool {
    return std.mem.indexOfScalar(u8, "0abtnvfre \t\"/\\N_LPxuU", byte) != null;
}

// Iterator over comma-separated parts at brace/bracket depth 0.
const TopLevelIter = struct {
    s: []const u8,
    i: usize = 0,
    invalid: bool = false,

    fn next(self: *TopLevelIter) ?[]const u8 {
        if (self.i >= self.s.len) return null;
        var bracket_stack: [max_nesting_depth + 1]u8 = undefined;
        var depth: usize = 0;
        var quote: ?u8 = null;
        var scalar_start = true;
        const start = self.i;
        while (self.i < self.s.len) {
            const c = self.s[self.i];
            if (quote) |delimiter| {
                if (delimiter == '"' and c == '\\') {
                    if (self.i + 1 >= self.s.len) {
                        self.invalid = true;
                        self.i += 1;
                    } else {
                        if (!supportedDoubleQuoteEscape(self.s[self.i + 1])) self.invalid = true;
                        self.i += 2;
                    }
                    continue;
                }
                if (c == delimiter) {
                    if (delimiter == '\'' and self.i + 1 < self.s.len and self.s[self.i + 1] == '\'') {
                        self.i += 2;
                        continue;
                    }
                    quote = null;
                    scalar_start = false;
                }
                self.i += 1;
                continue;
            }
            switch (c) {
                '\'', '"' => if (scalar_start) {
                    quote = c;
                } else {
                    scalar_start = false;
                },
                ':' => scalar_start = true,
                '{' => {
                    if (depth == bracket_stack.len) {
                        self.invalid = true;
                    } else {
                        bracket_stack[depth] = '}';
                        depth += 1;
                    }
                    scalar_start = true;
                },
                '[' => {
                    if (depth == bracket_stack.len) {
                        self.invalid = true;
                    } else {
                        bracket_stack[depth] = ']';
                        depth += 1;
                    }
                    scalar_start = true;
                },
                '}', ']' => {
                    if (depth == 0 or bracket_stack[depth - 1] != c) {
                        self.invalid = true;
                    } else {
                        depth -= 1;
                    }
                    scalar_start = false;
                },
                ',' => if (depth == 0) {
                    const part = self.s[start..self.i];
                    self.i += 1;
                    if (self.i == self.s.len) self.invalid = true;
                    return part;
                } else {
                    scalar_start = true;
                },
                ' ', '\t' => {},
                else => scalar_start = false,
            }
            self.i += 1;
        }
        if (quote != null or depth != 0) self.invalid = true;
        return self.s[start..self.i];
    }
};

fn splitTopLevel(s: []const u8) TopLevelIter {
    return .{ .s = s };
}

/// Content sniff for UnityYAML. The extension allowlists in the products are
/// prefilters only; some .asset files are binary regardless of Force Text
/// (LightingDataAsset etc.), so the leading bytes are the ground truth.
/// Directives (%...) may precede the first document; anything else decides.
pub fn isUnityYaml(src: []const u8) bool {
    // A fixed prefix can end inside a comment and send a Unity file to
    // Git's text merger, which cannot validate the merged references.
    const head = std.mem.cutPrefix(u8, src, source_map.bom) orelse src;
    var lines = std.mem.splitScalar(u8, head, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var tokens = std.mem.tokenizeAny(u8, line, " \t");
        const first = tokens.next() orelse continue;
        if (std.mem.eql(u8, first, "---") or std.mem.eql(u8, first, "%TAG")) {
            if (std.mem.startsWith(u8, tokens.next() orelse "", "!u!")) return true;
        }
        if (line[0] == '%') continue;
        return false;
    }
    return false;
}

test "isUnityYaml: accepts UnityYAML heads, rejects other content" {
    // Full Unity-written header: %YAML directive first, %TAG !u! second.
    try testing.expect(isUnityYaml("%YAML 1.1\n%TAG !u! tag:unity3d.com,2011:\n--- !u!1 &1\nGameObject:\n"));
    // Fixture-style head without directives: the document marker alone decides.
    try testing.expect(isUnityYaml("--- !u!114 &1\nMonoBehaviour:\n  hp: 1\n"));
    // CRLF must not defeat the prefix checks.
    try testing.expect(isUnityYaml("%YAML 1.1\r\n%TAG !u! tag:unity3d.com,2011:\r\n--- !u!1 &1\r\n"));
    // A UTF-8 BOM prepended by an external tool must not defeat the sniff:
    // parse() finds the documents regardless, so the sniff must agree.
    try testing.expect(isUnityYaml("\xEF\xBB\xBF%YAML 1.1\n%TAG !u! tag:unity3d.com,2011:\n--- !u!1 &1\n"));
    // A blank CRLF line before the first document is as skippable as its LF twin.
    try testing.expect(isUnityYaml("%YAML 1.1\r\n\r\n--- !u!1 &1\r\n"));

    // .meta files are YAML but not !u! documents.
    try testing.expect(!isUnityYaml("fileFormatVersion: 2\nguid: 0123456789abcdef0123456789abcdef\n"));
    // Plain YAML with a bare document marker is not UnityYAML.
    try testing.expect(!isUnityYaml("---\nfoo: 1\n"));
    // Binary content (e.g. a binary-serialized .asset) has no UnityYAML head.
    try testing.expect(!isUnityYaml("\x00\x01\x02binary"));
    // Empty input: an absent side is "missing", never "UnityYAML".
    try testing.expect(!isUnityYaml(""));
}

test "an empty list item cannot take the next item or its parent's fields" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const text = "--- !u!114 &1\nMonoBehaviour:\n  items:\n  -\n  -\n    name: child\n  -\n  score: 2\n";
    // A blank item changes neither the index of the next item nor the path to score.
    const parsed = try parseSpanned(arena, text);
    const body = parsed.documents[0].body;
    try testing.expect(body.get("score") != null);
    try testing.expectEqualStrings("2", body.get("score").?.scalar);
    const items = body.get("items").?.seq;
    try testing.expectEqual(3, items.len);
    try testing.expectEqualStrings("", items[0].scalar);
    try testing.expectEqualStrings("child", items[1].get("name").?.scalar);
    try testing.expectEqualStrings("  -\n", parsed.sequenceItemBytes(items[2]).?);
}

test "a flow sequence inside a list keeps its reference items" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    // The colon in a nested reference is not the separator of a block map.
    const doc = try parseOne(memory.allocator(), "--- !u!114 &1\nMonoBehaviour:\n  rows:\n  - [{fileID: 3}]\n");
    const row = doc.body.get("rows").?.seq[0];
    try testing.expect(row.* == .seq);
    try testing.expectEqual(3, row.seq[0].ref.file_id);
}

test "parse: escaped line breaks join double-quoted strings without adding a space" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    // Backslash pairs represent literal text. Only an unpaired backslash in
    // double quotes escapes the line break, not any following blank lines.
    const doc = try parseOne(arena_state.allocator(),
        \\--- !u!114 &1
        \\MonoBehaviour:
        \\  label: "Hel\
        \\    lo"
        \\  items:
        \\  - "a\\
        \\    b"
        \\  - "a\\\
        \\    b"
        \\  - 'a\
        \\    b'
        \\  - "a\
        \\
        \\    #b"
        \\  - next
    );
    try testing.expectEqualStrings("Hello", doc.body.get("label").?.scalar);
    const items = doc.body.get("items").?.seq;
    try testing.expectEqual(5, items.len);
    try testing.expectEqualStrings("a\\ b", items[0].scalar);
    try testing.expectEqualStrings("a\\b", items[1].scalar);
    try testing.expectEqualStrings("a\\ b", items[2].scalar);
    try testing.expectEqualStrings("a\n#b", items[3].scalar);
    try testing.expectEqualStrings("next", items[4].scalar);
}

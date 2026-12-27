const std = @import("std");
const model = @import("model.zig");

pub const bom = "\xEF\xBB\xBF";

pub const Span = struct {
    start: usize,
    end: usize,

    pub fn bytes(self: Span, source_bytes: []const u8) []const u8 {
        return source_bytes[self.start..self.end];
    }
};

pub const EntrySpan = struct { whole: Span, key: Span, value: Span };
pub const DocumentSpan = struct {
    whole: Span,
    header: Span,
    class_id: Span,
    file_id: Span,
};
pub const LineEnding = enum { lf, crlf };
pub const Diagnostic = enum {
    invalid_text,
    invalid_document_header,
    missing_type_name,
    invalid_map_entry,
    invalid_flow_value,
    non_map_document_body,
    duplicate_key,
    unconsumed_line,
};

pub const ParsedFile = struct {
    bytes: []const u8,
    documents: []model.Document,
    document_spans: []DocumentSpan,
    node_spans: std.AutoHashMapUnmanaged(*const model.Node, Span),
    entry_spans: std.AutoHashMapUnmanaged(*const model.Node, EntrySpan),
    sequence_item_spans: std.AutoHashMapUnmanaged(*const model.Node, Span),
    diagnostics: []Diagnostic,
    line_ending: LineEnding,

    pub fn documentBytes(self: ParsedFile, index: usize) []const u8 {
        return self.document_spans[index].whole.bytes(self.bytes);
    }

    pub fn nodeBytes(self: ParsedFile, node: *const model.Node) ?[]const u8 {
        const span = self.node_spans.get(node) orelse return null;
        return span.bytes(self.bytes);
    }

    pub fn entryComment(self: ParsedFile, value: ?*const model.Node) []const u8 {
        const entry = self.entry_spans.get(value orelse return "") orelse return "";
        // Only the suffix lies outside the parsed value. A quoted hash is data.
        const suffix = std.mem.trim(u8, self.bytes[entry.value.end..entry.whole.end], " \t\r\n");
        return if (std.mem.startsWith(u8, suffix, "#")) suffix else "";
    }

    pub fn tokenReplacement(self: ParsedFile, arena: std.mem.Allocator, span: Span, input: []const u8) std.mem.Allocator.Error![]const u8 {
        if (span.start != span.end or input.len == 0) return input;
        // With no old token, the key or a trailing comment may lack a separator.
        const prefix = span.start > 0 and self.bytes[span.start - 1] == ':';
        const suffix = span.end < self.bytes.len and self.bytes[span.end] == '#';
        if (!prefix and !suffix) return input;
        return std.mem.concat(arena, u8, &.{ if (prefix) " " else "", input, if (suffix) " " else "" });
    }

    pub fn completeEntrySpan(self: ParsedFile, node: *const model.Node) ?Span {
        const entry = self.entry_spans.get(node) orelse return null;
        const span = self.node_spans.get(node) orelse return entry.whole;
        return .{
            .start = @min(entry.whole.start, span.start),
            .end = @max(entry.whole.end, span.end),
        };
    }

    pub fn sequenceItemBytes(self: ParsedFile, node: *const model.Node) ?[]const u8 {
        const span = self.sequence_item_spans.get(node) orelse return null;
        return span.bytes(self.bytes);
    }

    pub fn lineEndingAt(self: ParsedFile, offset: usize) []const u8 {
        const next_lf = std.mem.indexOfScalarPos(u8, self.bytes, offset, '\n');
        if (next_lf) |lf| return if (lf != 0 and self.bytes[lf - 1] == '\r') "\r\n" else "\n";
        if (offset > 0 and offset <= self.bytes.len and self.bytes[offset - 1] == '\n') {
            return if (offset > 1 and self.bytes[offset - 2] == '\r') "\r\n" else "\n";
        }
        return if (self.line_ending == .crlf) "\r\n" else "\n";
    }
};

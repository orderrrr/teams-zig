//! A message's link reference definitions, `[label]: address "title"`, for reference links to
//! use, as CommonMark 0.31.2 reads them: from the start of each paragraph, anywhere in the
//! message, the first of a label winning. Each definition's parts are copied out of the text.

const std = @import("std");
const Blocks = @import("Blocks.zig");
const case_fold = @import("case_fold.zig");
const link_syntax = @import("link_syntax.zig");

/// The shortest definition, `[x]:y`, and a line break.
const definition_size_min = "[x]:y\n".len;
/// The most definitions a message holds.
pub const definition_count_max = Blocks.text_size_max / definition_size_min + 1;
/// The longest label, in bytes: 999 characters of at most 4 bytes.
const label_size_max = 999 * 4;
/// The longest label once normalised: case folding makes a text at most 3 times longer.
const label_normal_size_max = case_fold.growth_max * label_size_max;

definitions: [definition_count_max]Definition = undefined,
definition_count: u32 = 0,
/// The definitions' normalised labels, addresses and titles. They are copied from the text's
/// paragraphs, each no longer than its lines, and case folding makes a label at most
/// `case_fold.growth_max` times longer, so they fit in that many times its size.
bytes: [case_fold.growth_max * Blocks.text_size_max]u8 = undefined,
bytes_len: u32 = 0,

const References = @This();

/// A definition: its label, normalised (see `labelNormalize`), and its address and title, `\`
/// escapes and references still in them.
pub const Definition = struct {
    label: []const u8,
    url: []const u8,
    title: ?[]const u8,
};

/// Reads the definitions at the start of `blocks`' paragraphs. `references` must stay where it
/// is while its definitions are used.
pub fn read(references: *References, blocks: *const Blocks) void {
    references.* = .{};
    for (blocks.blocks[0..blocks.block_count]) |block| {
        switch (block.kind) {
            .paragraph => |lines| references.readParagraph(blocks, lines),
            else => {},
        }
    }
}

fn readParagraph(references: *References, blocks: *const Blocks, lines: Blocks.Lines) void {
    var buffer: [Blocks.text_size_max]u8 = undefined;
    const joined = blocks.linesJoin(lines, &buffer);
    var index: u32 = 0;
    while (index < joined.len) {
        const text = joined[index..];
        const definition = link_syntax.definitionAt(text) orelse break;
        index += definition.end;
        const label = references.copyLabel(spanText(text, definition.label));
        if (find(references.definitions[0..references.definition_count], label) != null) {
            continue;
        }
        std.debug.assert(references.definition_count < definition_count_max);
        references.definitions[references.definition_count] = .{
            .label = label,
            .url = references.copy(spanText(text, definition.url)),
            .title = if (definition.title) |title| references.copy(spanText(text, title)) else null,
        };
        references.definition_count += 1;
    }
}

fn spanText(text: []const u8, span: link_syntax.TextSpan) []const u8 {
    return text[span.start..span.end];
}

fn copy(references: *References, text: []const u8) []const u8 {
    std.debug.assert(references.bytes_len + text.len <= references.bytes.len);
    const start = references.bytes_len;
    @memcpy(references.bytes[start..][0..text.len], text);
    references.bytes_len += @intCast(text.len);
    return references.bytes[start..references.bytes_len];
}

fn copyLabel(references: *References, label: []const u8) []const u8 {
    var buffer: [label_normal_size_max]u8 = undefined;
    return references.copy(labelNormalize(label, &buffer));
}

/// The definitions as a list, for `find`.
pub fn list(references: *const References) []const Definition {
    return references.definitions[0..references.definition_count];
}

/// The first of `definitions` whose label is `label` once normalised, or null.
pub fn find(definitions: []const Definition, label: []const u8) ?*const Definition {
    var buffer: [label_normal_size_max]u8 = undefined;
    const normalised = labelNormalize(label, &buffer);
    for (definitions) |*definition| {
        if (std.mem.eql(u8, definition.label, normalised)) return definition;
    }
    return null;
}

/// A label as CommonMark matches it: spaces, tabs and line breaks at its ends dropped and each
/// run of them inside one space, and Unicode case-folded. A byte that starts no valid UTF-8
/// character stays as it is.
fn labelNormalize(label: []const u8, buffer: *[label_normal_size_max]u8) []const u8 {
    std.debug.assert(label.len <= label_size_max);
    var normal = std.Io.Writer.fixed(buffer);
    var space_pending = false;
    var index: u32 = 0;
    while (index < label.len) {
        const byte = label[index];
        if (std.mem.indexOfScalar(u8, " \t\n", byte) != null) {
            space_pending = normal.end > 0;
            index += 1;
            continue;
        }
        if (space_pending) {
            normal.writeByte(' ') catch unreachable;
            space_pending = false;
        }
        const char = labelChar(label[index..]);
        // A folding is at most `growth_max` times its character's length, so all fits.
        normal.writeAll(case_fold.fold(char.code) orelse label[index..][0..char.len]) catch
            unreachable;
        index += char.len;
    }
    return normal.buffered();
}

/// A character in a label and its length in bytes.
const LabelChar = struct {
    code: u21,
    len: u3,
};

/// The character at the start of `text`; a byte that starts no valid UTF-8 character is one
/// whose code point, U+FFFD, no folding maps.
fn labelChar(text: []const u8) LabelChar {
    std.debug.assert(text.len > 0);
    const invalid: LabelChar = .{ .code = std.unicode.replacement_character, .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return invalid;
    if (len > text.len) return invalid;
    const code = std.unicode.utf8Decode(text[0..len]) catch return invalid;
    return .{ .code = code, .len = len };
}

test "find matches a label as CommonMark does, the first definition winning" {
    var blocks: Blocks = undefined;
    blocks.read("[Foo  Bar]: /one 'title'\n[foo bar]: /two\n\n> [baz]:\n> /three\n");
    var references: References = undefined;
    references.read(&blocks);
    const definitions = references.list();
    try std.testing.expectEqual(2, definitions.len);
    const foo = find(definitions, " FOO\n bar ").?;
    try std.testing.expectEqualStrings("/one", foo.url);
    try std.testing.expectEqualStrings("title", foo.title.?);
    try std.testing.expectEqualStrings("/three", find(definitions, "baz").?.url);
    try std.testing.expectEqual(null, find(definitions, "foobar"));
}

test "find matches labels by Unicode case folding" {
    var blocks: Blocks = undefined;
    blocks.read("[\u{0391}\u{0393}\u{03A9}]: /greek\n[\u{1E9E}]: /sharp\n");
    var references: References = undefined;
    references.read(&blocks);
    const definitions = references.list();
    const greek = find(definitions, "\u{03B1}\u{03B3}\u{03C9}").?;
    try std.testing.expectEqualStrings("/greek", greek.url);
    try std.testing.expectEqualStrings("/sharp", find(definitions, "SS").?.url);
}

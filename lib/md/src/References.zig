//! A message's link reference definitions, `[label]: address "title"`, for reference links to
//! use, as CommonMark 0.31.2 reads them: from the start of each paragraph, anywhere in the
//! message, the first of a label winning. Each definition's parts are copied out of the text.

const std = @import("std");
const Blocks = @import("Blocks.zig");
const case_fold = @import("case_fold.zig");
const link_syntax = @import("link_syntax.zig");
const utf8 = @import("utf8.zig");

/// The shortest definition, `[x]:y`, and a line break.
const definition_size_min = "[x]:y\n".len;
/// The most definitions a message holds.
pub const definition_count_max = @divFloor(Blocks.text_size_max, definition_size_min) + 1;
/// The longest label, in bytes: characters of at most 4 bytes.
const label_size_max = link_syntax.label_len_max * 4;
/// The longest label once normalised: case folding makes a text at most 3 times longer.
const label_normal_size_max = case_fold.growth_max * label_size_max;

definitions: [definition_count_max]Definition = undefined,
definition_count: u32 = 0,
/// The definitions' normalised labels, addresses and titles. They are copied from the text's
/// paragraphs, each no longer than its lines, and case folding makes a label at most
/// `case_fold.growth_max` times longer, so they fit in that many times its size.
bytes: [case_fold.growth_max * Blocks.text_size_max]u8 = undefined,
bytes_len: u32 = 0,

/// A definition: its label, normalised (see `labelNormalize`), and its address and title, `\`
/// escapes and references still in them.
pub const Definition = struct {
    label: []const u8,
    url: []const u8,
    title: ?[]const u8,
};

const References = @This();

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
        // Each definition ends past its label, so the loop moves on.
        std.debug.assert(definition.end > 0);
        index += definition.end;
        const label = references.copyLabel(definition.label.slice(text));
        if (references.find(label) != null) continue;
        std.debug.assert(references.definition_count < definition_count_max);
        references.definitions[references.definition_count] = .{
            .label = label,
            .url = references.copy(definition.url.slice(text)),
            .title = if (definition.title) |title| references.copy(title.slice(text)) else null,
        };
        references.definition_count += 1;
    }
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

/// The first definition whose label is `label` once normalised, or null.
pub fn find(references: *const References, label: []const u8) ?*const Definition {
    var buffer: [label_normal_size_max]u8 = undefined;
    const normalised = labelNormalize(label, &buffer);
    for (references.definitions[0..references.definition_count]) |*definition| {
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
            // The space stands for one or more bytes of the label, so it fits.
            normal.writeByte(' ') catch unreachable;
            space_pending = false;
        }
        const char = utf8.charAt(label[index..]);
        const bytes = label[index..][0..char.len];
        // A byte that starts no character folds to nothing, so it matches only itself.
        const folded = if (char.code) |code| case_fold.fold(code) else null;
        // A folding is at most `growth_max` times its character's length, so all fits.
        normal.writeAll(folded orelse bytes) catch unreachable;
        index += char.len;
    }
    return normal.buffered();
}

test "find matches a label as CommonMark does, the first definition winning" {
    var blocks: Blocks = undefined;
    blocks.read("[Foo  Bar]: /one 'title'\n[foo bar]: /two\n\n> [baz]:\n> /three\n");
    var references: References = undefined;
    references.read(&blocks);
    try std.testing.expectEqual(2, references.definition_count);
    const foo = references.find(" FOO\n bar ").?;
    try std.testing.expectEqualStrings("/one", foo.url);
    try std.testing.expectEqualStrings("title", foo.title.?);
    try std.testing.expectEqualStrings("/three", references.find("baz").?.url);
    try std.testing.expectEqual(null, references.find("foobar"));
}

test "find matches labels by Unicode case folding" {
    var blocks: Blocks = undefined;
    blocks.read("[\u{0391}\u{0393}\u{03A9}]: /greek\n[\u{1E9E}]: /sharp\n");
    var references: References = undefined;
    references.read(&blocks);
    const greek = references.find("\u{03B1}\u{03B3}\u{03C9}").?;
    try std.testing.expectEqualStrings("/greek", greek.url);
    try std.testing.expectEqualStrings("/sharp", references.find("SS").?.url);
}

test "find matches a byte that starts no character only to itself" {
    var blocks: Blocks = undefined;
    blocks.read("[\xDF]: /stray\n");
    var references: References = undefined;
    references.read(&blocks);
    try std.testing.expectEqual(null, references.find("ss"));
    try std.testing.expectEqualStrings("/stray", references.find("\xDF").?.url);
}

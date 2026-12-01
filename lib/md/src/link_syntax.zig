//! The parts of a link as CommonMark 0.31.2 reads them, shared by inline links and link
//! reference definitions: a `\` escape, the spaces between parts, an address and a title.

const std = @import("std");

/// Bytes `start` to `end` of a text.
pub const TextSpan = struct {
    start: u32,
    end: u32,

    pub fn slice(span: TextSpan, text: []const u8) []const u8 {
        std.debug.assert(span.start <= span.end);
        return text[span.start..span.end];
    }
};

/// How many bytes a `\` at the start of `text` takes: 2 before punctuation, which it escapes,
/// else 1.
pub fn escapeLen(text: []const u8) u32 {
    std.debug.assert(text[0] == '\\');
    if (text.len < 2) return 1;
    if (std.ascii.isPunctuation(text[1])) return 2;
    return 1;
}

/// Where the spaces and tabs from `text[start]` on end, with at most one line ending among
/// them.
pub fn spacesEnd(text: []const u8, start: u32) u32 {
    std.debug.assert(start <= text.len);
    const end = std.mem.indexOfNonePos(u8, text, start, " \t") orelse text.len;
    if (!std.mem.startsWith(u8, text[end..], "\n")) return @intCast(end);
    const end_next = std.mem.indexOfNonePos(u8, text, end + 1, " \t") orelse text.len;
    return @intCast(end_next);
}

/// An address in a text: where it is, `\` escapes still in it, and where what follows it
/// starts, after the `>` that closes an `<…>` one.
pub const Destination = struct {
    url: TextSpan,
    end: u32,
};

/// The address at `text[start]`: `<…>` up to the first `>` with no `\` before it (no `<` or
/// line break inside), or a bare address with no space or control character whose
/// parentheses pair up or are escaped. A bare address may be empty.
pub fn destinationAt(text: []const u8, start: u32) ?Destination {
    std.debug.assert(start <= text.len);
    if (std.mem.startsWith(u8, text[start..], "<")) return destinationPointy(text, start);
    return destinationBare(text, start);
}

fn destinationPointy(text: []const u8, start: u32) ?Destination {
    std.debug.assert(text[start] == '<');
    var index = start + 1;
    while (index < text.len) {
        switch (text[index]) {
            '>' => return .{ .url = .{ .start = start + 1, .end = index }, .end = index + 1 },
            '<', '\n', '\r' => return null,
            '\\' => index += escapeLen(text[index..]),
            else => index += 1,
        }
    }
    return null;
}

/// Up to a space, a control character, or a `)` that no `(` before it in the address opened.
fn destinationBare(text: []const u8, start: u32) ?Destination {
    std.debug.assert(start <= text.len);
    if (start < text.len) std.debug.assert(text[start] != '<');
    var depth: u32 = 0;
    var index = start;
    while (index < text.len) {
        const byte = text[index];
        if (byte <= ' ') break;
        if (byte == std.ascii.control_code.del) break;
        if (byte == ')') {
            if (depth == 0) break;
            depth -= 1;
        }
        if (byte == '(') depth += 1;
        index += if (byte == '\\') escapeLen(text[index..]) else 1;
    }
    if (depth > 0) return null;
    return .{ .url = .{ .start = start, .end = index }, .end = index };
}

/// Where a title that `text[start]` opens, in `"…"`, `'…'` or `(…)`, ends, just after its
/// closing quote or `)`; null if `text[start]` opens none or nothing closes it. A `\` escapes
/// the closer.
pub fn titleEnd(text: []const u8, start: u32) ?u32 {
    std.debug.assert(start < text.len);
    const closer: u8 = switch (text[start]) {
        '"' => '"',
        '\'' => '\'',
        '(' => ')',
        else => return null,
    };
    var index = start + 1;
    while (index < text.len) {
        const byte = text[index];
        if (byte == closer) return index + 1;
        // A `(…)` title can't hold an unescaped `(`.
        if (closer == ')') {
            if (byte == '(') return null;
        }
        index += if (byte == '\\') escapeLen(text[index..]) else 1;
    }
    return null;
}

/// A link reference definition, `[label]: address "title"`, where CommonMark reads it in a
/// text: its label, inside its brackets; its address and title, `\` escapes still in them; and
/// where the line after it starts.
pub const DefinitionSpans = struct {
    label: TextSpan,
    url: TextSpan,
    title: ?TextSpan,
    end: u32,
};

/// The definition at the start of `text`, a paragraph's lines joined with line breaks, or null.
/// After the label's `:` and spaces comes an address, which a bare one makes non-empty; then,
/// after spaces, a title. Only spaces may follow on the line; if more does, the title is no
/// title, and the definition ends with the address's line, if only spaces follow that.
pub fn definitionAt(text: []const u8) ?DefinitionSpans {
    std.debug.assert(text.len <= std.math.maxInt(u32));
    if (!std.mem.startsWith(u8, text, "[")) return null;
    const label_end = labelEnd(text, 0) orelse return null;
    if (!std.mem.startsWith(u8, text[label_end..], ":")) return null;
    const url_start = spacesEnd(text, label_end + 1);
    const url = destinationAt(text, url_start) orelse return null;
    if (url.end == url_start) return null;
    const label: TextSpan = .{ .start = 1, .end = label_end - 1 };
    if (definitionAtTitle(text, url.end)) |title| {
        return .{ .label = label, .url = url.url, .title = title.span, .end = title.end };
    }
    const end = definitionAtLineEnd(text, url.end) orelse return null;
    return .{ .label = label, .url = url.url, .title = null, .end = end };
}

/// A definition's title and where the line after it starts.
const DefinitionTitle = struct {
    span: TextSpan,
    end: u32,
};

/// The title after an address that ends at `url_end`, if there is one with only spaces after
/// it on its line.
fn definitionAtTitle(text: []const u8, url_end: u32) ?DefinitionTitle {
    const title_start = spacesEnd(text, url_end);
    // A title needs space before it.
    if (title_start == url_end) return null;
    if (title_start == text.len) return null;
    const title_end = titleEnd(text, title_start) orelse return null;
    const end = definitionAtLineEnd(text, title_end) orelse return null;
    return .{ .span = .{ .start = title_start + 1, .end = title_end - 1 }, .end = end };
}

/// Where the next line starts, if only spaces and tabs follow `text[start]` on its line.
fn definitionAtLineEnd(text: []const u8, start: u32) ?u32 {
    std.debug.assert(start <= text.len);
    const end = std.mem.indexOfNonePos(u8, text, start, " \t") orelse return @intCast(text.len);
    if (text[end] != '\n') return null;
    return @intCast(end + 1);
}

/// The most characters a link label holds.
pub const label_len_max = 999;

/// Where a link label that `text[start]`, a `[`, opens ends, just after its `]`, as CommonMark
/// reads one: at most 999 characters, no `[` or `]` but escaped ones, and not only spaces and
/// line breaks. Null if it isn't one. An escape is two characters; a byte that starts no valid
/// UTF-8 character is one.
pub fn labelEnd(text: []const u8, start: u32) ?u32 {
    std.debug.assert(text[start] == '[');
    var index = start + 1;
    var char_count: u32 = 0;
    var blank = true;
    while (index < text.len) {
        const byte = text[index];
        switch (byte) {
            ']' => {
                if (blank) return null;
                return index + 1;
            },
            '[' => return null,
            ' ', '\t', '\n' => {},
            else => blank = false,
        }
        if (byte == '\\') {
            const len = escapeLen(text[index..]);
            char_count += len;
            index += len;
        } else {
            char_count += 1;
            index += charAt(text[index..]).len;
        }
        if (char_count > label_len_max) return null;
    }
    return null;
}

/// A UTF-8 character at the start of a text: how many bytes it takes, and its code point; a
/// byte that starts no valid character is one byte with no code point.
pub const Char = struct {
    len: u3,
    code: ?u21,
};

pub fn charAt(text: []const u8) Char {
    std.debug.assert(text.len > 0);
    const invalid: Char = .{ .len = 1, .code = null };
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return invalid;
    if (len > text.len) return invalid;
    const code = std.unicode.utf8Decode(text[0..len]) catch return invalid;
    return .{ .len = len, .code = code };
}

test "definitionAt reads a link reference definition as CommonMark does" {
    const text = "[Foo bar]:\n<my url>\n'title'\nnext";
    const definition = definitionAt(text).?;
    try std.testing.expectEqualStrings("Foo bar", definition.label.slice(text));
    try std.testing.expectEqualStrings("my url", definition.url.slice(text));
    try std.testing.expectEqualStrings("title", definition.title.?.slice(text));
    try std.testing.expectEqualStrings("next", text[definition.end..]);

    // A title that has more than spaces after it on its line is no title: the definition
    // ends with its address's line.
    const untitled = "[foo]: /url\n\"title\" ok";
    const without_title = definitionAt(untitled).?;
    try std.testing.expectEqual(null, without_title.title);
    try std.testing.expectEqualStrings("\"title\" ok", untitled[without_title.end..]);

    try std.testing.expectEqualStrings("", definitionAt("[foo]: <>").?.url.slice("[foo]: <>"));
    try std.testing.expectEqual(null, definitionAt("[foo]: /url \"title\" ok"));
    try std.testing.expectEqual(null, definitionAt("[foo]: <bar>(baz)"));
    try std.testing.expectEqual(null, definitionAt("[foo]:"));
    try std.testing.expectEqual(null, definitionAt("[foo]:\n"));
    try std.testing.expectEqual(null, definitionAt("[]: /url"));
    try std.testing.expectEqual(null, definitionAt("[ \n ]: /url"));
    try std.testing.expectEqual(null, definitionAt("[a[b]: /url"));
    try std.testing.expectEqual(null, definitionAt("[foo] : /url"));
    try std.testing.expectEqual(null, definitionAt("foo"));
    try std.testing.expectEqual(null, definitionAt(""));
    const escaped = "[a\\]b]: /u";
    try std.testing.expectEqualStrings("a\\]b", definitionAt(escaped).?.label.slice(escaped));
}

test "labelEnd counts an escape as two characters, and a byte that starts none as one" {
    var escapes: [1 + 2 * 500 + 1]u8 = undefined;
    escapes[0] = '[';
    for (0..500) |index| @memcpy(escapes[1 + 2 * index ..][0..2], "\\!");
    escapes[escapes.len - 1] = ']';
    try std.testing.expectEqual(null, labelEnd(&escapes, 0));

    var stray: [1 + 1000 + 1]u8 = @splat(0xA0);
    stray[0] = '[';
    stray[stray.len - 1] = ']';
    try std.testing.expectEqual(null, labelEnd(&stray, 0));
    stray[1000] = ']';
    try std.testing.expectEqual(1001, labelEnd(&stray, 0).?);
}

test "labelEnd takes at most 999 characters" {
    var long: [1002]u8 = @splat('x');
    long[0] = '[';
    long[1000] = ']';
    try std.testing.expectEqual(1001, labelEnd(&long, 0).?);
    long[1000] = 'x';
    long[1001] = ']';
    try std.testing.expectEqual(null, labelEnd(&long, 0));
}

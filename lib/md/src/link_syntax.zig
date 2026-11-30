//! The parts of a link as CommonMark 0.31.2 reads them, shared by inline links and link
//! reference definitions: a `\` escape, the spaces between parts, an address and a title.

const std = @import("std");

/// Bytes `start` to `end` of a text.
pub const TextSpan = struct {
    start: u32,
    end: u32,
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

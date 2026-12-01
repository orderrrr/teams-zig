//! What CommonMark 0.31.2 calls a character beside a run of `*`, `_` or `~`: Unicode whitespace
//! (category Zs, or a tab, line feed, form feed or carriage return), Unicode punctuation
//! (categories P and S), or other. From Unicode's DerivedGeneralCategory.txt (see
//! `spec/NOTICE`).

const std = @import("std");
const link_syntax = @import("link_syntax.zig");

pub const Class = enum { whitespace, punctuation, other };

/// The class of `code`.
pub fn classOf(code: u21) Class {
    switch (code) {
        '\t', '\n', 0x0C, '\r' => return .whitespace,
        else => {},
    }
    const index = std.sort.binarySearch(Range, ranges, code, classOfOrder) orelse return .other;
    return ranges[index].class;
}

fn classOfOrder(code: u21, range: Range) std.math.Order {
    if (code < range.low) return .lt;
    if (code > range.high) return .gt;
    return .eq;
}

/// The class of the character that ends at `text[index]`; the text's start counts as a space.
/// A byte that ends no valid UTF-8 character is other.
pub fn classBefore(text: []const u8, index: u32) Class {
    std.debug.assert(index <= text.len);
    if (index == 0) return .whitespace;
    // A character is at most 4 bytes, so it starts at most 3 bytes before its last.
    var start = index - 1;
    for (0..3) |_| {
        if (start == 0) break;
        if (text[start] & 0xC0 != 0x80) break;
        start -= 1;
    }
    if (start + link_syntax.charLen(text[start..index]) != index) return .other;
    return classOfChar(text[start..index]);
}

/// The class of the character that starts at `text[index]`; the text's end counts as a space.
/// A byte that starts no valid UTF-8 character is other.
pub fn classAfter(text: []const u8, index: u32) Class {
    std.debug.assert(index <= text.len);
    if (index == text.len) return .whitespace;
    return classOfChar(text[index..][0..link_syntax.charLen(text[index..])]);
}

/// The class of `char`, one character, or a byte that starts none, which is other.
fn classOfChar(char: []const u8) Class {
    const code = std.unicode.utf8Decode(char) catch return .other;
    return classOf(code);
}

const categories_txt = @embedFile("spec/DerivedGeneralCategory.txt");

/// Code points `low` to `high`, both in, of one class.
const Range = struct {
    low: u21,
    high: u21,
    class: Class,
};

/// The code points of categories Zs, P and S, by code point.
const ranges: []const Range = rangesParse();

fn rangesParse() []const Range {
    @setEvalBranchQuota(100_000_000);
    var list: [800]Range = undefined;
    var count: u32 = 0;
    // The file lists categories in sections; reading only those of Zs, and P and S, which
    // come last, keeps the compile fast.
    const spaces = rangesParseSection("Space_Separator", "Line_Separator");
    const punctuation = rangesParseSection("Dash_Punctuation", null);
    var lines = std.mem.splitScalar(u8, spaces ++ punctuation, '\n');
    while (lines.next()) |line| {
        // A line is `<low>[..<high>] ; <category> # <names>`; others are comments or empty.
        const data_end = std.mem.indexOfScalar(u8, line, '#') orelse line.len;
        const data = std.mem.trim(u8, line[0..data_end], " ");
        if (data.len == 0) continue;
        var fields = std.mem.splitScalar(u8, data, ';');
        const codes = std.mem.trim(u8, fields.next().?, " ");
        const category = std.mem.trim(u8, fields.next().?, " ");
        const class: Class = switch (category[0]) {
            'Z' => .whitespace,
            'P', 'S' => .punctuation,
            else => unreachable,
        };
        var bounds = std.mem.splitSequence(u8, codes, "..");
        // Unicode's file holds only hexadecimal code points.
        const low = std.fmt.parseInt(u21, bounds.next().?, 16) catch unreachable;
        const high_text = bounds.next() orelse codes;
        // As above.
        const high = std.fmt.parseInt(u21, high_text, 16) catch unreachable;
        // The file lists each category apart; sorted in place by code point as they come.
        var index = count;
        while (index > 0) : (index -= 1) {
            if (list[index - 1].low < low) break;
            list[index] = list[index - 1];
        }
        list[index] = .{ .low = low, .high = high, .class = class };
        count += 1;
    }
    for (list[1..count], 0..) |range, index| {
        std.debug.assert(list[index].high < range.low);
    }
    const result = list[0..count].*;
    return &result;
}

/// The file's text from the header of category `first` to that of `until`; null for the
/// file's end.
fn rangesParseSection(comptime first: []const u8, comptime until: ?[]const u8) []const u8 {
    const header = "# General_Category=";
    const start = std.mem.indexOf(u8, categories_txt, header ++ first).?;
    const end = if (until) |name|
        std.mem.indexOfPos(u8, categories_txt, start, header ++ name).?
    else
        categories_txt.len;
    return categories_txt[start..end];
}

comptime {
    // Unicode 18.0.0 lists 722 ranges of Zs, P and S.
    std.debug.assert(ranges.len == 722);
}

test "classOf reads a code point's class from the Unicode categories" {
    try std.testing.expectEqual(.whitespace, classOf(' '));
    try std.testing.expectEqual(.whitespace, classOf('\t'));
    try std.testing.expectEqual(.whitespace, classOf('\u{00A0}'));
    try std.testing.expectEqual(.whitespace, classOf('\u{3000}'));
    try std.testing.expectEqual(.punctuation, classOf('*'));
    try std.testing.expectEqual(.punctuation, classOf('$'));
    try std.testing.expectEqual(.punctuation, classOf('\u{00A3}'));
    try std.testing.expectEqual(.punctuation, classOf('\u{20AC}'));
    try std.testing.expectEqual(.punctuation, classOf('\u{3001}'));
    try std.testing.expectEqual(.other, classOf('a'));
    try std.testing.expectEqual(.other, classOf('\u{00E9}'));
    try std.testing.expectEqual(.other, classOf('\u{4E00}'));
}

test "classBefore and classAfter read the character on each side, the text's ends as spaces" {
    const text = "\u{20AC}x\u{00A0}";
    try std.testing.expectEqual(.whitespace, classBefore(text, 0));
    try std.testing.expectEqual(.punctuation, classBefore(text, 3));
    try std.testing.expectEqual(.punctuation, classAfter(text, 0));
    try std.testing.expectEqual(.whitespace, classAfter(text, 4));
    try std.testing.expectEqual(.whitespace, classAfter(text, @intCast(text.len)));
    // A byte that starts or ends no valid UTF-8 character is other.
    try std.testing.expectEqual(.other, classAfter("\x80", 0));
    try std.testing.expectEqual(.other, classBefore("\x80", 1));
}

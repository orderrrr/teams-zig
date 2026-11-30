//! What CommonMark 0.31.2 calls a character beside a run of `*`, `_` or `~`: Unicode whitespace
//! (category Zs, or a tab, line feed, form feed or carriage return), Unicode punctuation
//! (categories P and S), or other. From Unicode's DerivedGeneralCategory.txt (see
//! `spec/NOTICE`).

const std = @import("std");

const categories_txt = @embedFile("spec/DerivedGeneralCategory.txt");

pub const Class = enum { whitespace, punctuation, other };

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
    var count: usize = 0;
    // The file lists categories in sections; reading only those of Zs, and P and S, which
    // come last, keeps the compile fast.
    const spaces = categoriesSection("Space_Separator", "Line_Separator");
    const punctuation = categoriesSection("Dash_Punctuation", null);
    var lines = std.mem.splitScalar(u8, spaces ++ punctuation, '\n');
    while (lines.next()) |line| {
        // A line is `<low>[..<high>] ; <category> # <names>`; others are comments or empty.
        const data = std.mem.trim(u8, line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse
            line.len], " ");
        if (data.len == 0) continue;
        var fields = std.mem.splitScalar(u8, data, ';');
        const codes = std.mem.trim(u8, fields.next().?, " ");
        const category = std.mem.trim(u8, fields.next().?, " ");
        const class: Class = if (std.mem.eql(u8, category, "Zs"))
            .whitespace
        else if (category[0] == 'P' or category[0] == 'S')
            .punctuation
        else
            continue;
        var bounds = std.mem.splitSequence(u8, codes, "..");
        const low = std.fmt.parseInt(u21, bounds.next().?, 16) catch unreachable;
        const high_text = bounds.next() orelse codes;
        const high = std.fmt.parseInt(u21, high_text, 16) catch unreachable;
        // The file lists each category apart; sorted in place by code point as they come.
        var index = count;
        while (index > 0 and list[index - 1].low > low) : (index -= 1) {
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

/// The file's text from the header of category `first` to that of `next`, or to its end.
fn categoriesSection(comptime first: []const u8, comptime next: ?[]const u8) []const u8 {
    const header = "# General_Category=";
    const start = std.mem.indexOf(u8, categories_txt, header ++ first).?;
    const end = if (next) |name|
        std.mem.indexOfPos(u8, categories_txt, start, header ++ name).?
    else
        categories_txt.len;
    return categories_txt[start..end];
}

comptime {
    // Unicode 18.0.0 lists 722 ranges of Zs, P and S.
    std.debug.assert(ranges.len == 722);
}

/// The class of `code`.
pub fn classOf(code: u21) Class {
    switch (code) {
        '\t', '\n', 0x0C, '\r' => return .whitespace,
        else => {},
    }
    var low: usize = 0;
    var high: usize = ranges.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const range = ranges[middle];
        if (range.high < code) {
            low = middle + 1;
        } else if (range.low > code) {
            high = middle;
        } else {
            return range.class;
        }
    }
    return .other;
}

/// The class of the character that ends at `text[index]`; the text's start counts as a space.
/// A byte that ends no valid UTF-8 character is other.
pub fn classBefore(text: []const u8, index: u32) Class {
    std.debug.assert(index <= text.len);
    if (index == 0) return .whitespace;
    // A character is at most 4 bytes: a lead byte and up to 3 continuation bytes.
    var start = index - 1;
    while (start > 0 and index - start < 4 and text[start] & 0xC0 == 0x80) start -= 1;
    const len = std.unicode.utf8ByteSequenceLength(text[start]) catch return .other;
    if (start + len != index) return .other;
    const code = std.unicode.utf8Decode(text[start..index]) catch return .other;
    return classOf(code);
}

/// The class of the character that starts at `text[index]`; the text's end counts as a space.
/// A byte that starts no valid UTF-8 character is other.
pub fn classAfter(text: []const u8, index: u32) Class {
    std.debug.assert(index <= text.len);
    if (index == text.len) return .whitespace;
    const len = std.unicode.utf8ByteSequenceLength(text[index]) catch return .other;
    if (index + len > text.len) return .other;
    const code = std.unicode.utf8Decode(text[index..][0..len]) catch return .other;
    return classOf(code);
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

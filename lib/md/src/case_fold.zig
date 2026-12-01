//! Unicode full case folding, as CommonMark 0.31.2 matches link labels: each code point's
//! common or full mapping in Unicode's CaseFolding.txt (see `spec/NOTICE`).

const std = @import("std");

/// How many times longer in UTF-8 a text's folding is at most: U+0390 takes 2 bytes and its
/// folding 6.
pub const growth_max = 3;

/// The folding of `code` in UTF-8, or null if it folds to itself.
pub fn fold(code: u21) ?[]const u8 {
    const index = std.sort.binarySearch(Fold, folds, code, foldOrder) orelse return null;
    return folds[index].text;
}

fn foldOrder(code: u21, entry: Fold) std.math.Order {
    return std.math.order(code, entry.code);
}

const case_folding_txt = @embedFile("spec/CaseFolding.txt");

/// A code point and its folding in UTF-8.
const Fold = struct {
    code: u21,
    text: []const u8,
};

/// Every common (C) and full (F) mapping in CaseFolding.txt, by code point.
const folds: []const Fold = foldsParse();

fn foldsParse() []const Fold {
    @setEvalBranchQuota(50_000_000);
    var list: [1700]Fold = undefined;
    var count: u32 = 0;
    var lines = std.mem.splitScalar(u8, case_folding_txt, '\n');
    while (lines.next()) |line| {
        // A line is `<code>; <status>; <mapping>; # <name>`; others are comments or empty.
        if (line.len == 0) continue;
        if (line[0] == '#') continue;
        var fields = std.mem.splitSequence(u8, line, "; ");
        // Unicode's file holds only hexadecimal code points.
        const code = std.fmt.parseInt(u21, fields.next().?, 16) catch unreachable;
        const status = fields.next().?;
        std.debug.assert(status.len == 1);
        switch (status[0]) {
            'C', 'F' => {},
            else => continue,
        }
        var text: []const u8 = "";
        var points = std.mem.splitScalar(u8, fields.next().?, ' ');
        while (points.next()) |point_text| {
            // Unicode's file holds only hexadecimal code points of valid characters.
            const point = std.fmt.parseInt(u21, point_text, 16) catch unreachable;
            var bytes: [4]u8 = undefined;
            // A valid code point always encodes.
            const len = std.unicode.utf8Encode(point, &bytes) catch unreachable;
            text = text ++ bytes[0..len];
        }
        list[count] = .{ .code = code, .text = text };
        count += 1;
    }
    for (list[1..count], 0..) |entry, index| {
        std.debug.assert(list[index].code < entry.code);
    }
    const result = list[0..count].*;
    return &result;
}

comptime {
    // Unicode 18.0.0 has 1,501 common and 105 full mappings.
    std.debug.assert(folds.len == 1606);
    @setEvalBranchQuota(100_000);
    for (folds) |entry| {
        // Each code point in the file is a valid one, so it has a length.
        const len = std.unicode.utf8CodepointSequenceLength(entry.code) catch unreachable;
        std.debug.assert(entry.text.len <= @as(u32, growth_max) * len);
    }
}

test "fold gives a code point's full case folding, or null if it folds to itself" {
    try std.testing.expectEqualStrings("a", fold('A').?);
    try std.testing.expectEqualStrings("\u{03B1}", fold('\u{0391}').?);
    try std.testing.expectEqualStrings("ss", fold('\u{1E9E}').?);
    try std.testing.expectEqualStrings("ss", fold('\u{00DF}').?);
    try std.testing.expectEqualStrings("\u{03B9}\u{0308}\u{0301}", fold('\u{0390}').?);
    try std.testing.expectEqual(null, fold('a'));
    try std.testing.expectEqual(null, fold('\u{4E00}'));
}

//! Entity and numeric character references, as CommonMark 0.31.2 reads them: `&name;` for an
//! HTML5 named reference, from WHATWG's `entities.json` (see `spec/NOTICE`), `&#123;` and
//! `&#x7B;` for a code point. A reference that isn't one of these is text.

const std = @import("std");

/// A reference at the start of a text: how many bytes it takes, and the text it stands for.
pub const Reference = struct {
    len: u32,
    text: []const u8,
};

/// The reference that `text`, starting with `&`, opens, or null if it opens none. A numeric
/// one's text goes in `buffer`; a code point of 0, past U+10FFFF, a surrogate, or a control
/// character but tab and line feed is U+FFFD, so no reference sends what `send` refuses typed
/// (the owner's D9).
pub fn referenceAt(text: []const u8, buffer: *[4]u8) ?Reference {
    std.debug.assert(text.len > 0);
    std.debug.assert(text[0] == '&');
    if (std.mem.startsWith(u8, text, "&#")) return referenceAtNumeric(text, buffer);
    // `indexOfNone` stops before the end, at a byte that is no letter or digit.
    const name_len = std.mem.indexOfNone(u8, text[1..], ascii_alphanumerics) orelse return null;
    std.debug.assert(1 + name_len < text.len);
    if (name_len > name_len_max) return null;
    if (!std.ascii.isAlphabetic(text[1])) return null;
    if (text[1 + name_len] != ';') return null;
    const replacement = lookup(text[1 .. 2 + name_len]) orelse return null;
    return .{ .len = @intCast(name_len + 2), .text = replacement };
}

const ascii_alphanumerics = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";

/// `&#` and 1 to 7 decimal digits, or `&#x` and 1 to 6 hexadecimal ones, then `;`.
fn referenceAtNumeric(text: []const u8, buffer: *[4]u8) ?Reference {
    std.debug.assert(std.mem.startsWith(u8, text, "&#"));
    var digits_start: u32 = 2;
    var base: u8 = 10;
    var digits_max: u32 = 7;
    if (text.len > 2) {
        switch (text[2]) {
            'x', 'X' => {
                digits_start = 3;
                base = 16;
                digits_max = 6;
            },
            else => {},
        }
    }
    const digit_bytes = if (base == 10) "0123456789" else "0123456789abcdefABCDEF";
    const digits_end: u32 = @intCast(
        std.mem.indexOfNonePos(u8, text, digits_start, digit_bytes) orelse return null,
    );
    const digit_count = digits_end - digits_start;
    if (digit_count == 0) return null;
    if (digit_count > digits_max) return null;
    if (text[digits_end] != ';') return null;
    // At most 7 decimal or 6 hexadecimal digits always fit a `u32`.
    const value = std.fmt.parseInt(u32, text[digits_start..digits_end], base) catch unreachable;
    var point: u21 = std.unicode.replacement_character;
    if (referenceAtNumericSent(value)) point = @intCast(value);
    // A valid code point always encodes.
    const len = std.unicode.utf8Encode(point, buffer) catch unreachable;
    return .{ .len = digits_end + 1, .text = buffer[0..len] };
}

/// Whether a numeric reference to `value` sends it: a code point, not a surrogate, and no
/// control character but tab and line feed.
fn referenceAtNumericSent(value: u32) bool {
    switch (value) {
        0...8, 0x0B...0x1F, 0x7F...0x9F => return false,
        0xD800...0xDFFF => return false,
        else => return value <= 0x10FFFF,
    }
}

/// The text a named reference stands for, or null if `name`, with its `;`, names none.
fn lookup(name: []const u8) ?[]const u8 {
    const index = std.sort.binarySearch(Entity, entities, name, lookupOrder) orelse return null;
    return entities[index].text;
}

fn lookupOrder(name: []const u8, entity: Entity) std.math.Order {
    return std.mem.order(u8, name, entity.name);
}

const entities_json = @embedFile("spec/entities.json");

/// A named reference: its name with its `;`, without `&`, and its text in UTF-8. The `;` keeps
/// the file's order sorted, as `sup1;` sorts before `sup;`.
const Entity = struct {
    name: []const u8,
    text: []const u8,
};

/// The longest name, without its `;`; a longer run of letters and digits is no reference.
const name_len_max = 32;

/// Every name that ends in `;` in `entities.json`, sorted for a binary search.
const entities: []const Entity = entitiesParse();

fn entitiesParse() []const Entity {
    @setEvalBranchQuota(50_000_000);
    var list: [2300]Entity = undefined;
    var count: u32 = 0;
    var lines = std.mem.splitScalar(u8, entities_json, '\n');
    while (lines.next()) |line| {
        // A line is `  "&name;": { "codepoints": [n, …], "characters": "…" },`.
        const name_start = (std.mem.indexOf(u8, line, "\"&") orelse continue) + 2;
        const name_end = std.mem.indexOfScalarPos(u8, line, name_start, '"').?;
        if (line[name_end - 1] != ';') continue;
        const points_start = std.mem.indexOf(u8, line, "[").? + 1;
        const points_end = std.mem.indexOfScalarPos(u8, line, points_start, ']').?;
        var text: []const u8 = "";
        var points = std.mem.splitSequence(u8, line[points_start..points_end], ", ");
        while (points.next()) |point_text| {
            // WHATWG's file holds only decimal code points of valid characters.
            const point = std.fmt.parseInt(u21, point_text, 10) catch unreachable;
            var bytes: [4]u8 = undefined;
            // A valid code point always encodes.
            const len = std.unicode.utf8Encode(point, &bytes) catch unreachable;
            text = text ++ bytes[0..len];
        }
        list[count] = .{ .name = line[name_start..name_end], .text = text };
        count += 1;
    }
    for (list[1..count], 0..) |entity, index| {
        std.debug.assert(std.mem.order(u8, list[index].name, entity.name) == .lt);
    }
    const result = list[0..count].*;
    return &result;
}

comptime {
    // The HTML Standard lists 2,125 names with `;`.
    std.debug.assert(entities.len == 2125);
    @setEvalBranchQuota(100_000);
    for (entities) |entity| std.debug.assert(entity.name.len - 1 <= name_len_max);
}

test "referenceAt reads named and numeric references, and leaves others as text" {
    var buffer: [4]u8 = undefined;
    try std.testing.expectEqualStrings("\u{00A0}", referenceAt("&nbsp;", &buffer).?.text);
    const integral = "&ClockwiseContourIntegral;";
    try std.testing.expectEqualStrings("\u{2232}", referenceAt(integral, &buffer).?.text);
    try std.testing.expectEqualStrings("\u{2267}\u{0338}", referenceAt("&ngE;", &buffer).?.text);
    try std.testing.expectEqualStrings("#", referenceAt("&#35;", &buffer).?.text);
    try std.testing.expectEqualStrings("\u{0D06}", referenceAt("&#XD06;", &buffer).?.text);
    try std.testing.expectEqualStrings("\u{FFFD}", referenceAt("&#0;", &buffer).?.text);
    try std.testing.expectEqual(5, referenceAt("&amp;x", &buffer).?.len);
    try std.testing.expectEqual(null, referenceAt("&nbsp", &buffer));
    try std.testing.expectEqual(null, referenceAt("&x;", &buffer));
    try std.testing.expectEqual(null, referenceAt("&#87654321;", &buffer));
    try std.testing.expectEqual(null, referenceAt("&#abcdef0;", &buffer));
}

test "referenceAt decodes a reference to a control character but tab and line feed as U+FFFD" {
    var buffer: [4]u8 = undefined;
    const replacement = "\u{FFFD}";
    try std.testing.expectEqualStrings(replacement, referenceAt("&#27;", &buffer).?.text);
    try std.testing.expectEqualStrings(replacement, referenceAt("&#13;", &buffer).?.text);
    try std.testing.expectEqualStrings(replacement, referenceAt("&#x7F;", &buffer).?.text);
    try std.testing.expectEqualStrings(replacement, referenceAt("&#x80;", &buffer).?.text);
    try std.testing.expectEqualStrings(replacement, referenceAt("&#x9b;", &buffer).?.text);
    try std.testing.expectEqualStrings("\t", referenceAt("&#9;", &buffer).?.text);
    try std.testing.expectEqualStrings("\n", referenceAt("&#10;", &buffer).?.text);
    try std.testing.expectEqualStrings("\u{00A0}", referenceAt("&#xA0;", &buffer).?.text);
}

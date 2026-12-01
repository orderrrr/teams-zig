//! The one rule for reading a UTF-8 character out of text that may not be valid UTF-8.

const std = @import("std");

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
    // `utf8Decode` checks a sequence of 2 to 4 bytes; a 1-byte one is ASCII here.
    const code = std.unicode.utf8Decode(text[0..len]) catch return invalid;
    std.debug.assert(len >= 1);
    std.debug.assert(len <= text.len);
    return .{ .len = len, .code = code };
}

test "charAt reads a whole valid character, or one byte with no code point" {
    try std.testing.expectEqual(Char{ .len = 1, .code = 'a' }, charAt("ab"));
    try std.testing.expectEqual(Char{ .len = 2, .code = 0xDF }, charAt("\xC3\x9F"));
    try std.testing.expectEqual(Char{ .len = 4, .code = 0x1F600 }, charAt("\u{1F600}"));
    const invalid: Char = .{ .len = 1, .code = null };
    try std.testing.expectEqual(invalid, charAt("\xA0"));
    try std.testing.expectEqual(invalid, charAt("\xDF"));
    try std.testing.expectEqual(invalid, charAt("\xE2\x82"));
    try std.testing.expectEqual(invalid, charAt("\xED\xA0\x80"));
    try std.testing.expectEqual(invalid, charAt("\xC0\x80"));
    // Past U+10FFFF, a lead byte no character takes, and 3- and 4-byte overlong forms.
    try std.testing.expectEqual(invalid, charAt("\xF4\x90\x80\x80"));
    try std.testing.expectEqual(invalid, charAt("\xF5\x80\x80\x80"));
    try std.testing.expectEqual(invalid, charAt("\xE0\x80\x80"));
    try std.testing.expectEqual(invalid, charAt("\xF0\x80\x80\x80"));
}

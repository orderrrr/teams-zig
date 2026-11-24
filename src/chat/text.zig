//! Writing text that came from other people to a terminal.

const std = @import("std");

/// Writes `bytes`, showing control characters as `\xNN` so text from the service can't send
/// terminal escape sequences (retitling the window, writing the clipboard, redrawing earlier
/// lines). That covers C0 controls and DEL, and C1 controls in their UTF-8 form (`C2 80`..`C2 9F`)
/// or as a lone 8-bit byte (`80`..`9F`), which some terminals obey too. Newlines and tabs pass
/// through.
pub fn writeVisible(writer: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    var rest = bytes;
    while (nextControl(rest)) |control| {
        // Each pass writes at least one byte of `rest`, so the loop ends.
        std.debug.assert(control.len > 0);
        std.debug.assert(control.len <= 2);
        std.debug.assert(control.index + control.len <= rest.len);
        try writer.writeAll(rest[0..control.index]);
        const control_bytes = rest[control.index..][0..control.len];
        for (control_bytes) |byte| try writer.print("\\x{x:0>2}", .{byte});
        rest = rest[control.index + control.len ..];
    }
    try writer.writeAll(rest);
}

/// Where a control character starts in some bytes, and how many bytes it takes.
pub const Control = struct {
    index: u32,
    len: u8,
};

/// The first control character in `bytes`, or null if there is none. It steps over whole UTF-8
/// characters, so a byte that continues a valid character is never a control on its own.
pub fn nextControl(bytes: []const u8) ?Control {
    // Inputs are at most `Client.body_size_max` (8 MiB, message bodies), `Server.request_size_max`
    // (256 KiB) or argv (`send` text), so a u32 index reaches every byte.
    std.debug.assert(bytes.len <= std.math.maxInt(u32));
    var index: u32 = 0;
    while (index < bytes.len) {
        const rest = bytes[index..];
        const control_len = nextControlLen(rest);
        std.debug.assert(control_len <= rest.len);
        if (control_len > 0) return .{ .index = index, .len = control_len };
        const character_len = nextControlCharacterLen(rest);
        std.debug.assert(character_len > 0);
        std.debug.assert(character_len <= rest.len);
        index += character_len;
    }
    return null;
}

/// How many bytes of control character `rest` starts with: 0 for none, 1 for C0, DEL or a lone
/// 8-bit C1 byte (0x80 to 0x9F, not part of a valid character), 2 for a UTF-8-encoded C1
/// control. A `C2` with nothing after it counts as 1: whatever follows in the output (say,
/// after a dropped HTML tag) could complete it into a C1 control. Tab and newline are not
/// control characters here. `rest` must start at a character, not inside one.
fn nextControlLen(rest: []const u8) u8 {
    std.debug.assert(rest.len > 0);
    if (!isVisible(rest[0])) return 1;
    switch (rest[0]) {
        0x80...0x9f => return 1,
        0xc2 => {},
        else => return 0,
    }
    if (rest.len < 2) return 1;
    if (rest[1] < 0x80) return 0;
    if (rest[1] > 0x9f) return 0;
    return 2;
}

/// How many bytes the character at the start of `rest` takes: a whole valid UTF-8 sequence, or
/// 1 for a byte that starts none.
fn nextControlCharacterLen(rest: []const u8) u8 {
    std.debug.assert(rest.len > 0);
    const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch return 1;
    if (len > rest.len) return 1;
    if (std.unicode.utf8ValidateSlice(rest[0..len])) return len;
    return 1;
}

fn isVisible(byte: u8) bool {
    if (byte == '\n') return true;
    if (byte == '\t') return true;
    if (byte == 0x7f) return false;
    return byte >= 0x20;
}

test "writeVisible shows control bytes and keeps text, newlines and tabs" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeVisible(&out.writer, "fake \x1b]52;c;aGk=\x07 hi\tthere\nbye\x7f");
    try std.testing.expectEqualStrings(
        "fake \\x1b]52;c;aGk=\\x07 hi\tthere\nbye\\x7f",
        out.written(),
    );
}

test "writeVisible passes UTF-8 through unchanged" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeVisible(&out.writer, "café ✓");
    try std.testing.expectEqualStrings("café ✓", out.written());
}

test "writeVisible shows UTF-8 C1 controls and keeps other two-byte characters" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeVisible(&out.writer, "fake \xc2\x9b2J \xc2\xa9 é");
    try std.testing.expectEqualStrings("fake \\xc2\\x9b2J \xc2\xa9 é", out.written());
}

test "writeVisible shows a lone 8-bit C1 byte and keeps the same byte inside a character" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    // U+0101 (ā) is C4 81, U+0841 is E0 A1 81: their 0x81 continues a character.
    try writeVisible(&out.writer, "fake \x9b2J \x80\x9f ā \xe0\xa1\x81");
    try std.testing.expectEqualStrings("fake \\x9b2J \\x80\\x9f ā \xe0\xa1\x81", out.written());
}

test "writeVisible shows a lone C1 byte after a character cut off at the end" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    // E2 starts a three-byte character, but the input ends after one more byte, so that 0x82
    // is lone.
    try writeVisible(&out.writer, "x\xe2\x82");
    try std.testing.expectEqualStrings("x\xe2\\x82", out.written());
}

test "writeVisible shows a trailing C2 lead byte" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeVisible(&out.writer, "fake \xc2");
    try std.testing.expectEqualStrings("fake \\xc2", out.written());
}

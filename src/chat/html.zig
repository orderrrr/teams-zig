//! Reading the HTML in Teams messages, one piece at a time.

const std = @import("std");

/// One piece of a message's HTML.
pub const Token = union(enum) {
    /// Text as written, up to the next tag or entity. It may hold control bytes.
    text: []const u8,
    /// A decoded entity: always one of the fixed replacements in `entities`.
    entity: []const u8,
    tag: Tag,
};

pub const Tag = struct {
    /// As written; compare with `is`.
    name: []const u8,
    closing: bool,
    /// Everything between the name and the closing `>`, as written.
    attributes: []const u8,

    /// Whether the tag is `name`, ignoring ASCII case.
    pub fn is(tag: *const Tag, name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(tag.name, name);
    }

    /// The raw value of attribute `name` (still entity-encoded), or null if the tag has none.
    /// The attributes are walked in order, so a name inside another attribute's quoted value
    /// (`title="href=…"`) is never read as an attribute.
    pub fn attribute(tag: *const Tag, name: []const u8) ?[]const u8 {
        std.debug.assert(name.len > 0);
        std.debug.assert(std.mem.indexOfAny(u8, name, attribute_name_ends) == null);
        var rest = std.mem.trimStart(u8, tag.attributes, &std.ascii.whitespace);
        while (rest.len > 0) {
            const rest_len_before: u32 = @intCast(rest.len);
            const name_end = std.mem.indexOfAny(u8, rest, attribute_name_ends) orelse rest.len;
            const attribute_name = rest[0..name_end];
            rest = rest[name_end..];
            // A name with no `=` has no value; whitespace follows it, or the end.
            if (std.mem.startsWith(u8, rest, "=")) {
                const value = attributeValue(rest[1..]);
                rest = rest[1 + value.len_written ..];
                if (std.ascii.eqlIgnoreCase(attribute_name, name)) return value.text;
            }
            rest = std.mem.trimStart(u8, rest, &std.ascii.whitespace);
            // Every pass reads a name or an `=`, so the loop ends.
            std.debug.assert(rest.len < rest_len_before);
        }
        return null;
    }

    const attribute_name_ends = "=" ++ std.ascii.whitespace;
};

/// The common entities Teams writes, and what they stand for. Numeric entities other than `&#39;`
/// aren't decoded, so they can't produce control bytes.
const entities = [_]struct { []const u8, []const u8 }{
    .{ "&amp;", "&" },
    .{ "&lt;", "<" },
    .{ "&gt;", ">" },
    .{ "&quot;", "\"" },
    .{ "&#39;", "'" },
    .{ "&nbsp;", " " },
};

/// Splits HTML into tokens. Never fails: an unterminated tag is dropped, and an `&` that starts
/// no known entity is text.
pub const Reader = struct {
    /// What's left to read.
    rest: []const u8,

    pub fn next(reader: *Reader) ?Token {
        if (reader.rest.len == 0) return null;
        const rest_len_before: u32 = @intCast(reader.rest.len);
        defer std.debug.assert(reader.rest.len < rest_len_before);

        if (reader.rest[0] == '<') {
            // The first `>` outside a quoted value ends the tag, as in a browser. An
            // unterminated tag runs to the end of the content.
            const close_index = tagEnd(reader.rest) orelse reader.rest.len;
            const inside = reader.rest[1..close_index];
            reader.rest = reader.rest[@min(close_index + 1, reader.rest.len)..];
            return .{ .tag = parseTag(inside) };
        }
        return reader.nextText("<&");
    }

    /// The next piece of an attribute value: text or an entity. A value holds no tags, so a
    /// `<` is text, as a browser reads it.
    pub fn nextInValue(reader: *Reader) ?Token {
        if (reader.rest.len == 0) return null;
        const rest_len_before: u32 = @intCast(reader.rest.len);
        defer std.debug.assert(reader.rest.len < rest_len_before);
        return reader.nextText("&");
    }

    /// An entity, or text up to the next byte in `markup` or entity, so two-byte control
    /// characters stay together.
    fn nextText(reader: *Reader, markup: []const u8) Token {
        std.debug.assert(reader.rest.len > 0);
        if (entityAt(reader.rest)) |entity| {
            reader.rest = reader.rest[entity[0].len..];
            return .{ .entity = entity[1] };
        }
        const next_markup = std.mem.indexOfAny(u8, reader.rest[1..], markup);
        const run_len = if (next_markup) |index| index + 1 else reader.rest.len;
        const run = reader.rest[0..run_len];
        reader.rest = reader.rest[run_len..];
        return .{ .text = run };
    }
};

/// Where the tag that `rest` starts ends: the first `>` outside a quoted value, or null. A
/// quote opens a value only right after `=`, as in a browser, so `class=it's` quotes nothing.
fn tagEnd(rest: []const u8) ?usize {
    std.debug.assert(rest[0] == '<');
    var quote: ?u8 = null;
    var after_equals = false;
    for (rest, 0..) |byte, index| {
        if (quote) |open| {
            if (byte == open) quote = null;
            continue;
        }
        switch (byte) {
            '>' => return index,
            '"', '\'' => if (after_equals) {
                quote = byte;
            },
            else => {},
        }
        if (byte == '=') {
            after_equals = true;
        } else if (!std.ascii.isWhitespace(byte)) {
            after_equals = false;
        }
    }
    return null;
}

fn parseTag(inside: []const u8) Tag {
    const closing = std.mem.startsWith(u8, inside, "/");
    const after_slash = if (closing) inside[1..] else inside;
    const name_len = for (after_slash, 0..) |byte, index| {
        if (!std.ascii.isAlphanumeric(byte)) break index;
    } else after_slash.len;
    return .{
        .name = after_slash[0..name_len],
        .closing = closing,
        .attributes = after_slash[name_len..],
    };
}

/// An attribute's value, and how many bytes it takes as written, quotes included.
const AttributeValue = struct {
    text: []const u8,
    len_written: u32,
};

/// The value at the start of `rest`: quoted with `"` or `'`, or up to the next space.
fn attributeValue(rest: []const u8) AttributeValue {
    const value = attributeValueRead(rest);
    std.debug.assert(value.len_written <= rest.len);
    std.debug.assert(value.text.len <= value.len_written);
    return value;
}

fn attributeValueRead(rest: []const u8) AttributeValue {
    if (rest.len == 0) return .{ .text = rest, .len_written = 0 };
    switch (rest[0]) {
        '"', '\'' => |quote| {
            // An unclosed quote runs to the end.
            const end = std.mem.indexOfScalar(u8, rest[1..], quote) orelse {
                return .{ .text = rest[1..], .len_written = @intCast(rest.len) };
            };
            return .{ .text = rest[1..][0..end], .len_written = @intCast(end + 2) };
        },
        else => {
            const end = std.mem.indexOfAny(u8, rest, &std.ascii.whitespace) orelse rest.len;
            return .{ .text = rest[0..end], .len_written = @intCast(end) };
        },
    }
}

/// The entity `rest` starts with, as its text and its replacement; null if none matches.
fn entityAt(rest: []const u8) ?struct { []const u8, []const u8 } {
    for (entities) |entity| {
        if (std.mem.startsWith(u8, rest, entity[0])) return entity;
    }
    return null;
}

fn expectTokens(html: []const u8, expected: []const Token) !void {
    var reader: Reader = .{ .rest = html };
    for (expected) |want| {
        const got = reader.next() orelse return error.TestExpectedMoreTokens;
        try std.testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
        switch (want) {
            .text => |run| try std.testing.expectEqualStrings(run, got.text),
            .entity => |replacement| try std.testing.expectEqualStrings(replacement, got.entity),
            .tag => |tag| {
                try std.testing.expectEqualStrings(tag.name, got.tag.name);
                try std.testing.expectEqual(tag.closing, got.tag.closing);
            },
        }
    }
    try std.testing.expectEqual(null, reader.next());
}

test "Reader splits text, entities and tags" {
    try expectTokens("<p>fake &amp; <b>bye</b></p>", &.{
        .{ .tag = .{ .name = "p", .closing = false, .attributes = "" } },
        .{ .text = "fake " },
        .{ .entity = "&" },
        .{ .text = " " },
        .{ .tag = .{ .name = "b", .closing = false, .attributes = "" } },
        .{ .text = "bye" },
        .{ .tag = .{ .name = "b", .closing = true, .attributes = "" } },
        .{ .tag = .{ .name = "p", .closing = true, .attributes = "" } },
    });
}

test "Reader keeps unknown entities and a bare ampersand as text" {
    try expectTokens("fake &copy; & done", &.{
        .{ .text = "fake " },
        .{ .text = "&copy; " },
        .{ .text = "& done" },
    });
}

test "Reader drops an unterminated tag and ends" {
    try expectTokens("fake <b", &.{
        .{ .text = "fake " },
        .{ .tag = .{ .name = "b", .closing = false, .attributes = "" } },
    });
    try expectTokens("<", &.{.{ .tag = .{ .name = "", .closing = false, .attributes = "" } }});
}

test "Tag.attribute reads quoted and bare values, ignoring case and look-alike names" {
    var reader: Reader = .{
        .rest =
        \\<IMG data-alt="no" ALT="fake smile" itemtype='http://x/Emoji' width=20 src>
        ,
    };
    const tag = reader.next().?.tag;
    try std.testing.expect(tag.is("img"));
    try std.testing.expectEqualStrings("fake smile", tag.attribute("alt").?);
    try std.testing.expectEqualStrings("http://x/Emoji", tag.attribute("itemtype").?);
    try std.testing.expectEqualStrings("20", tag.attribute("width").?);
    try std.testing.expectEqual(null, tag.attribute("src"));
    try std.testing.expectEqual(null, tag.attribute("href"));
}

test "Tag.attribute never reads a name inside another attribute's quoted value" {
    var reader: Reader = .{
        .rest =
        \\<a title="see href=https://fake.example" href="https://real.example">
        \\<a title='x href="https://fake.example"'>
        ,
    };
    const spoofed = reader.next().?.tag;
    try std.testing.expectEqualStrings("https://real.example", spoofed.attribute("href").?);
    _ = reader.next().?.text;
    const hidden = reader.next().?.tag;
    try std.testing.expectEqual(null, hidden.attribute("href"));
}

test "a > inside a quoted value doesn't end the tag, as in a browser" {
    var reader: Reader = .{ .rest = "<a href=\"x>y\" title='p>q' class=it's>fake</a>" };
    const tag = reader.next().?.tag;
    try std.testing.expect(tag.is("a"));
    try std.testing.expectEqualStrings("x>y", tag.attribute("href").?);
    try std.testing.expectEqualStrings("p>q", tag.attribute("title").?);
    try std.testing.expectEqualStrings("fake", reader.next().?.text);
}

test "nextInValue reads text and entities, and a < as text, since a value holds no tags" {
    var reader: Reader = .{ .rest = "https://x/?a=1&amp;b<i>2" };
    try std.testing.expectEqualStrings("https://x/?a=1", reader.nextInValue().?.text);
    try std.testing.expectEqualStrings("&", reader.nextInValue().?.entity);
    try std.testing.expectEqualStrings("b<i>2", reader.nextInValue().?.text);
    try std.testing.expectEqual(null, reader.nextInValue());
}

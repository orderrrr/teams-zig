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

/// HTML's whitespace: tab, LF, FF, CR and space; not vertical tab, which `std.ascii` counts.
/// Text collapses it, so a carriage return goes with it.
pub const whitespace = " \t\n\r\x0c";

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
        var rest = std.mem.trimStart(u8, tag.attributes, whitespace);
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
            rest = std.mem.trimStart(u8, rest, whitespace);
            // Every pass reads a name or an `=`, so the loop ends.
            std.debug.assert(rest.len < rest_len_before);
        }
        return null;
    }

    const attribute_name_ends = "=" ++ whitespace;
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

/// One piece of an attribute value, which holds no tags.
pub const ValueToken = union(enum) {
    text: []const u8,
    entity: []const u8,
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
            // The tag ends where a browser ends it (see `nextTagEnd`). An unterminated tag
            // runs to the end of the content.
            const end = nextTagEnd(reader.rest) orelse {
                const inside = reader.rest[1..];
                reader.rest = reader.rest[reader.rest.len..];
                return .{ .tag = nextTagParse(inside) };
            };
            const inside = reader.rest[1..end];
            reader.rest = reader.rest[end + 1 ..];
            return .{ .tag = nextTagParse(inside) };
        }
        return switch (reader.nextText("<&")) {
            .text => |run| .{ .text = run },
            .entity => |replacement| .{ .entity = replacement },
        };
    }

    /// The next piece of an attribute value: text or an entity. A value holds no tags, so a
    /// `<` is text, as a browser reads it.
    pub fn nextInValue(reader: *Reader) ?ValueToken {
        if (reader.rest.len == 0) return null;
        const rest_len_before: u32 = @intCast(reader.rest.len);
        defer std.debug.assert(reader.rest.len < rest_len_before);
        return reader.nextText("&");
    }

    /// An entity, or text up to the next byte in `markup` or entity, so two-byte control
    /// characters stay together.
    fn nextText(reader: *Reader, markup: []const u8) ValueToken {
        std.debug.assert(reader.rest.len > 0);
        // An entity is only read at the start of a run, so every run must stop at an `&`.
        std.debug.assert(std.mem.indexOfScalar(u8, markup, '&') != null);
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

/// Where the tag that `rest` starts ends, as a browser ends it, or null if it doesn't. A start
/// or end tag ends at the first `>` outside a quoted value, and a quote opens a value only right
/// after an attribute's `=` (so `class=it's` and `x=y="` quote nothing). A comment ends at
/// `-->` or `--!>`, or at once as `<!-->` or `<!--->`; other `<!`, `<?` or `</` markup ends at
/// the first `>`.
fn nextTagEnd(rest: []const u8) ?u32 {
    std.debug.assert(rest[0] == '<');
    std.debug.assert(rest.len <= std.math.maxInt(u32));
    const end: ?u32 = find: {
        if (std.mem.startsWith(u8, rest, "<!--")) break :find nextTagEndComment(rest);
        if (rest.len < 2) break :find null;
        switch (rest[1]) {
            '!', '?' => break :find nextTagEndFirst(rest),
            '/' => {
                // An end tag reads attributes as a start tag does; `</` and a non-letter is
                // markup.
                if (rest.len < 3) break :find null;
                if (!std.ascii.isAlphabetic(rest[2])) break :find nextTagEndFirst(rest);
                const end_tag_end = nextTagEndStart(rest[1..]) orelse break :find null;
                break :find end_tag_end + 1;
            },
            else => break :find nextTagEndStart(rest),
        }
    };
    if (end) |index| std.debug.assert(rest[index] == '>');
    return end;
}

fn nextTagEndFirst(rest: []const u8) ?u32 {
    const end = std.mem.indexOfScalar(u8, rest, '>') orelse return null;
    return @intCast(end);
}

fn nextTagEndComment(rest: []const u8) ?u32 {
    std.debug.assert(std.mem.startsWith(u8, rest, "<!--"));
    // `<!-->` and `<!--->` are empty comments that a browser closes at once.
    if (std.mem.startsWith(u8, rest[4..], ">")) return 4;
    if (std.mem.startsWith(u8, rest[4..], "->")) return 5;
    var search: u32 = 4;
    while (std.mem.indexOfPos(u8, rest, search, "--")) |dashes| {
        std.debug.assert(dashes >= search);
        const after = rest[dashes + 2 ..];
        if (std.mem.startsWith(u8, after, ">")) return @intCast(dashes + 2);
        if (std.mem.startsWith(u8, after, "!>")) return @intCast(dashes + 3);
        // One past, not two: in `--->` the `--` that ends the comment overlaps this one.
        search = @intCast(dashes + 1);
        std.debug.assert(search < rest.len);
    }
    return null;
}

/// The browser's states for a tag's attributes, as far as they decide where it ends.
const AttributeState = enum {
    name,
    between,
    attribute_name,
    before_value,
    quoted_double,
    quoted_single,
    unquoted,
};

/// Where a tag that `rest` starts, at its `<` (or an end tag's `/`), ends.
fn nextTagEndStart(rest: []const u8) ?u32 {
    switch (rest[0]) {
        '<', '/' => {},
        else => unreachable,
    }
    std.debug.assert(rest.len <= std.math.maxInt(u32));
    var state: AttributeState = .name;
    for (rest[1..], 1..) |byte, index| {
        state = switch (state) {
            .quoted_double => if (byte == '"') .between else .quoted_double,
            .quoted_single => if (byte == '\'') .between else .quoted_single,
            else => next: {
                if (byte == '>') return @intCast(index);
                break :next nextTagEndStartState(state, byte);
            },
        };
    }
    return null;
}

/// The state after `byte` outside a quoted value.
fn nextTagEndStartState(state: AttributeState, byte: u8) AttributeState {
    const space = std.mem.indexOfScalar(u8, whitespace, byte) != null;
    return switch (state) {
        .name => switch (byte) {
            '/' => .between,
            else => if (space) .between else .name,
        },
        .between => switch (byte) {
            '/' => .between,
            else => if (space) .between else .attribute_name,
        },
        .attribute_name => switch (byte) {
            '=' => .before_value,
            '/' => .between,
            else => .attribute_name,
        },
        .before_value => switch (byte) {
            '"' => .quoted_double,
            '\'' => .quoted_single,
            else => if (space) .before_value else .unquoted,
        },
        .unquoted => if (space) .between else .unquoted,
        // `nextTagEndStart` reads quoted values itself.
        .quoted_double, .quoted_single => unreachable,
    };
}

fn nextTagParse(inside: []const u8) Tag {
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
            const end = std.mem.indexOfAny(u8, rest, whitespace) orelse rest.len;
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

test "Tag.attribute keeps a vertical tab in a value, since HTML doesn't count it as whitespace" {
    var reader: Reader = .{ .rest = "<img alt=x\x0by src=z>" };
    const tag = reader.next().?.tag;
    try std.testing.expectEqualStrings("x\x0by", tag.attribute("alt").?);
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

test "Reader ends tags where a browser does" {
    // `=` with spaces still opens a quoted value; a quote inside an unquoted value doesn't.
    var spaced: Reader = .{ .rest = "<a href = \"x>y\">fake" };
    _ = spaced.next().?.tag;
    try std.testing.expectEqualStrings("fake", spaced.next().?.text);
    var unquoted: Reader = .{ .rest = "<a x=y=\">fake\"" };
    _ = unquoted.next().?.tag;
    try std.testing.expectEqualStrings("fake\"", unquoted.next().?.text);
    var comment: Reader = .{ .rest = "<!-- x=\" > --> fake" };
    _ = comment.next().?.tag;
    try std.testing.expectEqualStrings(" fake", comment.next().?.text);
}

test "Reader ends comments, end tags and other markup where a browser does" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "<!--> fake", " fake" },
        .{ "<!---> fake", " fake" },
        .{ "<!-- x --!> fake", " fake" },
        .{ "</b x=\">\">fake", "fake" },
        .{ "</span title=\"a>b\">fake", "fake" },
        .{ "<!DOCTYPE html>fake", "fake" },
        .{ "<?xml x=\">fake", "fake" },
        // `</` and a non-letter is markup that ends at the first `>`.
        .{ "</1 x=\">\">fake", "\">fake" },
        // Vertical tab isn't HTML whitespace, so it starts an unquoted value.
        .{ "<span x=\x0b\">fake", "fake" },
    };
    for (cases) |case| {
        var reader: Reader = .{ .rest = case[0] };
        _ = reader.next().?.tag;
        try std.testing.expectEqualStrings(case[1], reader.next().?.text);
    }
    // An unterminated comment runs to the end, so it is the only token.
    var unterminated: Reader = .{ .rest = "<!-- fake" };
    _ = unterminated.next().?.tag;
    try std.testing.expectEqual(null, unterminated.next());
}

test "nextInValue reads text and entities, and a < as text, since a value holds no tags" {
    var reader: Reader = .{ .rest = "https://x/?a=1&amp;b<i>2" };
    try std.testing.expectEqualStrings("https://x/?a=1", reader.nextInValue().?.text);
    try std.testing.expectEqualStrings("&", reader.nextInValue().?.entity);
    try std.testing.expectEqualStrings("b<i>2", reader.nextInValue().?.text);
    try std.testing.expectEqual(null, reader.nextInValue());
}

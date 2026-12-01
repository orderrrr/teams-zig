//! The CommonMark 0.31.2 spec's examples through `send`'s converter. Each example's Markdown is
//! written as HTML and compared with the spec's HTML in Teams' names, with the owner's
//! deliberate differences applied (docs/PLAN.md, "0.12.0: CommonMark conformance"). Examples
//! that don't match yet are listed below with a reason; the test fails if a listed example
//! matches or an unlisted one doesn't, so the list only ever shrinks on purpose.

const std = @import("std");
const teams_html = @import("teams_html.zig");
const markdown = @import("markdown.zig");

const spec_json = @embedFile("spec/spec-0.31.2.json");

const Example = struct {
    markdown: []const u8,
    html: []const u8,
    example: u16,
    section: []const u8,
};

/// Why a listed example doesn't match: the plan's chunk that will make it match.
const Reason = enum {
    /// Read back: text that CommonMark would read as markup isn't escaped.
    c1_escapes,
    /// Read back: `<hr>` is dropped.
    c2_rules,
    /// Read back: a loose list's items lose the blank line between them.
    c3_loose_lists,
    /// Read back: a link's title is dropped.
    c4_link_titles,
    /// Read back: `<h4>` to `<h6>` are plain text.
    c5_headings_4_to_6,
    /// Read back: an ordered list's start number is lost, and lists side by side join.
    c6_list_starts,
    /// Read back: blocks inside a list item aren't indented to it.
    c7_item_blocks,
    /// Read back: a line break in a heading, or inside emphasis, splits it.
    c8_line_breaks,
    /// Read back: an empty item, quote, heading or code is dropped.
    c9_empty_blocks,
    /// Read back: emphasis crossing other emphasis or a link is rearranged.
    c10_emphasis_bugs,
    /// The owner's D16: `messages` collapses spaces as Teams renders them.
    deliberate_d16_whitespace,
    /// The owner's choice: `messages` joins marks of one kind nested in each other, which render
    /// the same.
    deliberate_joined_marks,
    /// The owner's choice against link spoofing: code inside a link shows as plain text.
    deliberate_code_in_link,
    /// The owner's D6: raw HTML is text, escaped, so no typed tag becomes markup.
    deliberate_d6_raw_html,
    /// The owner's D15: a link or image with no text stays text, as an `<a>` with no text
    /// can't be seen or clicked in Teams.
    deliberate_d15_empty_text,
    /// The owner's D14: an info string of more than one word is the code block's first line.
    deliberate_d14_info_string,
    /// `send` writes the spec's HTML exactly, but this test's D2 rewrite reads a line break
    /// character in the text (`&#10;`) or in a title as a soft break, so it can't match.
    test_line_break_rewrite,
};

const Listed = struct {
    reason: Reason,
    examples: []const u16,
};

const listed = [_]Listed{
    .{ .reason = .deliberate_d6_raw_html, .examples = &.{
        21,  31,  148, 149, 150, 151, 152, 153, 154, 155, 156, 157, 158, 159,
        160, 161, 162, 163, 164, 165, 166, 167, 168, 169, 170, 171, 172, 173,
        174, 175, 176, 177, 178, 179, 180, 181, 182, 183, 184, 185, 186, 187,
        188, 189, 190, 191, 201, 308, 309, 344, 475, 476, 477, 491, 494, 524,
        536, 613, 614, 615, 616, 617, 623, 625, 626, 627, 628, 629, 630, 631,
        642, 643,
    } },
    .{ .reason = .deliberate_d14_info_string, .examples = &.{
        143, 146,
    } },
    .{ .reason = .test_line_break_rewrite, .examples = &.{
        39, 196,
    } },
    .{ .reason = .deliberate_d15_empty_text, .examples = &.{
        484, 487, 581,
    } },
};

fn listedReason(example: u16) ?Reason {
    for (listed) |entry| {
        if (std.mem.indexOfScalar(u16, entry.examples, example) != null) return entry.reason;
    }
    return null;
}

test "send follows the CommonMark 0.31.2 spec's examples, but for the listed ones" {
    const allocator = std.testing.allocator;
    const parsed = try std.json.parseFromSlice([]const Example, allocator, spec_json, .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .@"error",
        .allocate = .alloc_always,
        .max_value_len = null,
        .parse_numbers = true,
    });
    defer parsed.deinit();

    var unexpected_count: u32 = 0;
    for (parsed.value) |example| {
        var html: std.Io.Writer.Allocating = .init(allocator);
        defer html.deinit();
        try teams_html.writeMarkdown(&html.writer, example.markdown, .any);
        var got: std.Io.Writer.Allocating = .init(allocator);
        defer got.deinit();
        try writeGot(&got.writer, html.written());
        var want: std.Io.Writer.Allocating = .init(allocator);
        defer want.deinit();
        try writeWanted(&want.writer, example.html);

        const matches = std.mem.eql(u8, got.written(), want.written());
        const expected_match = listedReason(example.example) == null;
        if (matches) {
            if (expected_match) continue;
        } else {
            if (!expected_match) continue;
        }
        unexpected_count += 1;
        if (matches) {
            std.debug.print("example {d} ({s}) matches now: take it off the list\n", .{
                example.example,
                example.section,
            });
        } else {
            std.debug.print("example {d} ({s}) differs:\n  want {s}\n  got  {s}\n", .{
                example.example,
                example.section,
                want.written(),
                got.written(),
            });
        }
    }
    try std.testing.expectEqual(0, unexpected_count);
}

/// Examples whose HTML `messages` doesn't yet show as Markdown that `send` reads back the
/// same, and why.
const read_back_listed = [_]Listed{
    .{ .reason = .c1_escapes, .examples = &.{
        12,  14,  15,  37,  41,  66,  76, 123, 124, 127, 134, 347, 349, 438, 440,
        449, 453, 469, 470, 493, 606,
    } },
    .{ .reason = .c2_rules, .examples = &.{
        11, 43, 47, 50,  51,  52,  53,  54,  57,  58,  60, 61, 77, 85, 88, 92, 94,
        96, 98, 99, 100, 101, 104, 105, 115, 234, 246,
    } },
    .{ .reason = .c3_loose_lists, .examples = &.{
        306, 311, 313, 314, 315, 317, 326,
    } },
    .{ .reason = .c4_link_titles, .examples = &.{
        22,  23,  32,  33,  192, 193, 194, 195, 196, 202, 217, 482, 505, 506, 509,
        510, 527, 539, 542, 543, 553, 554, 555, 556, 557, 558, 559, 561, 572, 573,
        576, 577, 579, 584, 585, 586, 587, 588, 589, 591, 593,
    } },
    .{ .reason = .c5_headings_4_to_6, .examples = &.{
        62, 72,
    } },
    .{ .reason = .c6_list_starts, .examples = &.{
        265, 267, 268, 271, 296, 297, 301, 302,
    } },
    .{ .reason = .c7_item_blocks, .examples = &.{
        254, 263, 286, 287, 288, 290, 292, 293, 298, 299, 320, 321,
    } },
    .{ .reason = .c8_line_breaks, .examples = &.{
        81, 82, 95, 394, 405, 423, 638, 639,
    } },
    .{ .reason = .c9_empty_blocks, .examples = &.{
        79, 129, 138, 218, 239, 240, 280, 281, 282, 283, 284, 318,
    } },
    .{ .reason = .c10_emphasis_bugs, .examples = &.{
        418, 419, 432,
    } },
    .{ .reason = .deliberate_d16_whitespace, .examples = &.{
        13, 40, 304, 331, 332, 334, 335, 336, 337, 615, 640, 652,
    } },
    .{ .reason = .deliberate_joined_marks, .examples = &.{
        369, 373, 389, 407, 408, 409, 417, 425, 426, 427, 461, 463, 464, 465,
        466, 468,
    } },
    .{ .reason = .deliberate_code_in_link, .examples = &.{
        516, 530,
    } },
    .{ .reason = .test_line_break_rewrite, .examples = &.{
        39,
    } },
};

fn readBackReason(example: u16) ?Reason {
    for (read_back_listed) |entry| {
        if (std.mem.indexOfScalar(u16, entry.examples, example) != null) return entry.reason;
    }
    return null;
}

test "messages shows send's HTML of each spec example as Markdown that send reads back the same" {
    const allocator = std.testing.allocator;
    const parsed = try std.json.parseFromSlice([]const Example, allocator, spec_json, .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .@"error",
        .allocate = .alloc_always,
        .max_value_len = null,
        .parse_numbers = true,
    });
    defer parsed.deinit();

    var unexpected_count: u32 = 0;
    for (parsed.value) |example| {
        var sent: std.Io.Writer.Allocating = .init(allocator);
        defer sent.deinit();
        try teams_html.writeMarkdown(&sent.writer, example.markdown, .any);
        var shown: std.Io.Writer.Allocating = .init(allocator);
        defer shown.deinit();
        try markdown.writeHtml(&shown.writer, sent.written());
        var sent_again: std.Io.Writer.Allocating = .init(allocator);
        defer sent_again.deinit();
        try teams_html.writeMarkdown(&sent_again.writer, shown.written(), .any);

        // A blank line `messages` writes between blocks is kept by `send` (D3: spacing only).
        var sent_blocks: std.Io.Writer.Allocating = .init(allocator);
        defer sent_blocks.deinit();
        try writeGot(&sent_blocks.writer, sent.written());
        var again_blocks: std.Io.Writer.Allocating = .init(allocator);
        defer again_blocks.deinit();
        try writeGot(&again_blocks.writer, sent_again.written());
        const matches = std.mem.eql(u8, sent_blocks.written(), again_blocks.written());
        const expected_match = readBackReason(example.example) == null;
        if (matches) {
            if (expected_match) continue;
        } else {
            if (!expected_match) continue;
        }
        unexpected_count += 1;
        if (matches) {
            std.debug.print("read back {d} ({s}) matches now: take it off the list\n", .{
                example.example,
                example.section,
            });
        } else {
            const format = "read back {d} ({s}) differs:\n  sent  {f}\n  shown {f}\n  again {f}\n";
            std.debug.print(format, .{
                example.example,
                example.section,
                std.json.fmt(sent.written(), .{}),
                std.json.fmt(shown.written(), .{}),
                std.json.fmt(sent_again.written(), .{}),
            });
        }
    }
    try std.testing.expectEqual(0, unexpected_count);
}

/// `send`'s HTML, with its kept blank lines taken out (D3: spacing only).
fn writeGot(writer: *std.Io.Writer, html: []const u8) std.Io.Writer.Error!void {
    var rest = html;
    while (std.mem.indexOf(u8, rest, "<p>&nbsp;</p>")) |index| {
        try writer.writeAll(rest[0..index]);
        rest = rest[index + "<p>&nbsp;</p>".len ..];
    }
    try writer.writeAll(rest);
}

/// The spec's HTML as `send` writes it: Teams' tag names, code blocks as bare `<pre>`, no line
/// breaks between blocks, a line break in a paragraph as `<br>` (D2), and an image as a link to
/// it with its alt text, or its alt text alone in a link (D5).
fn writeWanted(writer: *std.Io.Writer, html: []const u8) std.Io.Writer.Error!void {
    var index: u32 = 0;
    var in_pre = false;
    var in_anchor = false;
    while (index < html.len) {
        if (std.mem.startsWith(u8, html[index..], "<a ")) in_anchor = true;
        if (std.mem.startsWith(u8, html[index..], "</a>")) in_anchor = false;
        if (try writeWantedImage(writer, html[index..], in_anchor)) |len| {
            index += len;
            continue;
        }
        if (wantedReplacement(html[index..])) |replacement| {
            try writer.writeAll(replacement.to);
            index += replacement.from_len;
            if (std.mem.eql(u8, replacement.to, "<pre>")) in_pre = true;
            if (std.mem.eql(u8, replacement.to, "</pre>")) in_pre = false;
            continue;
        }
        const byte = html[index];
        index += 1;
        if (byte != '\n') {
            try writer.writeByte(byte);
            continue;
        }
        if (in_pre) {
            // The last line break of a code block is the spec's, not the code's.
            if (std.mem.startsWith(u8, html[index..], "</code></pre>")) continue;
            try writer.writeByte('\n');
            continue;
        }
        if (index == html.len) continue;
        if (wantedAfterBlockTag(html[0 .. index - 1])) continue;
        if (wantedBeforeBlockTag(html[index..])) continue;
        try writer.writeAll("<br>");
    }
}

/// Writes an image that `html` starts with, as the spec writes one, `<img src="…" alt="…" />`
/// with maybe a `title`, as `send` writes an image, and returns its length. Null if `html`
/// starts with no such image, as raw HTML (D6) may not.
fn writeWantedImage(
    writer: *std.Io.Writer,
    html: []const u8,
    in_anchor: bool,
) std.Io.Writer.Error!?u32 {
    if (!std.mem.startsWith(u8, html, "<img src=\"")) return null;
    const tag_end = std.mem.indexOfScalar(u8, html, '>') orelse return null;
    if (!std.mem.endsWith(u8, html[0 .. tag_end + 1], " />")) return null;
    const end = tag_end + 1 - " />".len;
    const tag = html[0..end];
    const alt = writeWantedImageAttribute(tag, "alt") orelse return null;
    if (in_anchor) {
        try writer.writeAll(alt);
    } else {
        try writer.print("<a href=\"{s}\"", .{writeWantedImageAttribute(tag, "src").?});
        if (writeWantedImageAttribute(tag, "title")) |title| {
            try writer.print(" title=\"{s}\"", .{title});
        }
        try writer.print(">{s}</a>", .{alt});
    }
    return @intCast(end + " />".len);
}

fn writeWantedImageAttribute(tag: []const u8, comptime name: []const u8) ?[]const u8 {
    const start = (std.mem.indexOf(u8, tag, " " ++ name ++ "=\"") orelse return null) +
        name.len + 3;
    const end = std.mem.indexOfScalarPos(u8, tag, start, '"') orelse return null;
    return tag[start..end];
}

const Replacement = struct {
    from_len: u32,
    to: []const u8,
};

fn wantedReplacement(html: []const u8) ?Replacement {
    const pairs = [_]struct { []const u8, []const u8 }{
        .{ "<strong>", "<b>" },
        .{ "</strong>", "</b>" },
        .{ "<em>", "<i>" },
        .{ "</em>", "</i>" },
        .{ "<del>", "<s>" },
        .{ "</del>", "</s>" },
        .{ "</code></pre>", "</pre>" },
        .{ "<hr />", "<hr>" },
        .{ "<br />", "<br>" },
    };
    for (pairs) |pair| {
        if (std.mem.startsWith(u8, html, pair[0])) {
            return .{ .from_len = @intCast(pair[0].len), .to = pair[1] };
        }
    }
    // `<pre><code>`, with or without a language class.
    if (std.mem.startsWith(u8, html, "<pre><code")) {
        // The spec's `<pre><code…>` always closes both tags on its line.
        const end = std.mem.indexOfScalar(u8, html, '>') orelse unreachable;
        const code_end = std.mem.indexOfScalarPos(u8, html, end + 1, '>') orelse unreachable;
        return .{ .from_len = @intCast(code_end + 1), .to = "<pre>" };
    }
    return null;
}

/// Whether `after` starts with a block tag, before which the spec's line break, after a tight
/// list item's text, only lays out the HTML.
fn wantedBeforeBlockTag(after: []const u8) bool {
    const tags = [_][]const u8{ "<ul", "<ol", "<blockquote", "<pre", "<p>", "<h", "<hr", "</li>" };
    for (tags) |tag| {
        if (std.mem.startsWith(u8, after, tag)) return true;
    }
    return false;
}

/// Whether `before` ends with a block tag, after which the spec's line break only lays out the
/// HTML.
fn wantedAfterBlockTag(before: []const u8) bool {
    if (before.len == 0) return false;
    if (before[before.len - 1] != '>') return false;
    const open = std.mem.lastIndexOfScalar(u8, before, '<') orelse return false;
    var name = before[open + 1 .. before.len - 1];
    if (std.mem.startsWith(u8, name, "/")) name = name[1..];
    const name_end = std.mem.indexOfAny(u8, name, " /") orelse name.len;
    name = name[0..name_end];
    const block_names = [_][]const u8{
        "p",   "ul", "ol", "li", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6", "hr", "br",
        "pre",
    };
    for (block_names) |block_name| {
        if (std.mem.eql(u8, name, block_name)) return true;
    }
    return false;
}

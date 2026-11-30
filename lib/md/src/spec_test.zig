//! The CommonMark 0.31.2 spec's examples through `send`'s converter. Each example's Markdown is
//! written as HTML and compared with the spec's HTML in Teams' names, with the owner's
//! deliberate differences applied (docs/PLAN.md, "0.12.0: CommonMark conformance"). Examples
//! that don't match yet are listed below with a reason; the test fails if a listed example
//! matches or an unlisted one doesn't, so the list only ever shrinks on purpose.

const std = @import("std");
const teams_html = @import("teams_html.zig");

const spec_json = @embedFile("spec/spec-0.31.2.json");

const Example = struct {
    markdown: []const u8,
    html: []const u8,
    example: u16,
    section: []const u8,
};

/// Why a listed example doesn't match: the plan's chunk that will make it match.
const Reason = enum {
    a6_reference_definitions,
    b4_links,
    b6_raw_html,
    /// A known limit: a space or punctuation past ASCII counts as a letter when marks pair.
    limit_unicode_flanking,
    /// The owner's D5: an image is a link with its alt text, so one with none stays text, as
    /// a link with no text does.
    deliberate_d5_empty_alt,
    /// The owner's D14: an info string of more than one word is the code block's first line.
    deliberate_d14_info_string,
    /// `send` writes the spec's HTML exactly (`&#10;` is a line break character in the text),
    /// but this test's D2 rewrite reads that line break as a soft break, so it can't match.
    test_entity_line_break,
};

const Listed = struct {
    reason: Reason,
    examples: []const u16,
};

const listed = [_]Listed{
    .{ .reason = .a6_reference_definitions, .examples = &.{
        33, 192, 193, 194, 195, 196, 198, 200, 201, 202, 203, 204, 205, 206,
        207, 208, 210, 214, 215, 216, 217, 218, 317, 573, 576, 577, 582, 583,
        584, 585, 586, 587, 588, 589, 591, 592, 593,
    } },
    .{ .reason = .b4_links, .examples = &.{
        23, 484, 487, 491, 494, 510, 524, 527, 528, 529, 530, 531, 532, 533,
        534, 535, 536, 537, 538, 539, 540, 541, 542, 543, 544, 545, 549, 550,
        553, 554, 555, 556, 557, 558, 559, 560, 561, 562, 563, 564, 565, 566,
        567, 568, 569, 570, 571,
    } },
    .{ .reason = .b6_raw_html, .examples = &.{
        21, 31, 148, 149, 150, 151, 152, 153, 154, 155, 156, 157, 158, 159,
        160, 161, 162, 163, 164, 165, 166, 167, 168, 169, 170, 171, 172, 173,
        174, 175, 176, 177, 178, 179, 180, 181, 182, 183, 184, 185, 186, 187,
        188, 189, 190, 191, 308, 309, 344, 475, 476, 477, 613, 614, 615, 616,
        617, 623, 625, 626, 627, 628, 629, 630, 631, 642, 643,
    } },
    .{ .reason = .limit_unicode_flanking, .examples = &.{
        353, 354,
    } },
    .{ .reason = .deliberate_d14_info_string, .examples = &.{
        143, 146,
    } },
    .{ .reason = .test_entity_line_break, .examples = &.{
        39,
    } },
    .{ .reason = .deliberate_d5_empty_alt, .examples = &.{
        581,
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
    const alt = wantedAttribute(tag, "alt") orelse return null;
    if (in_anchor) {
        try writer.writeAll(alt);
    } else {
        try writer.print("<a href=\"{s}\"", .{wantedAttribute(tag, "src").?});
        if (wantedAttribute(tag, "title")) |title| try writer.print(" title=\"{s}\"", .{title});
        try writer.print(">{s}</a>", .{alt});
    }
    return @intCast(end + " />".len);
}

fn wantedAttribute(tag: []const u8, comptime name: []const u8) ?[]const u8 {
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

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
    a1_containers,
    a2_lists,
    a3_headings_breaks,
    a4_code_blocks,
    a5_tabs,
    a6_reference_definitions,
    b1_entities,
    b2_escapes_breaks,
    b3_autolinks,
    b4_links,
    b5_images,
    b6_raw_html,
    b7_code_spans,
    b8_emphasis,
};

const Listed = struct {
    reason: Reason,
    examples: []const u16,
};

const listed = [_]Listed{
    .{ .reason = .a1_containers, .examples = &.{
        222, 223, 224, 225, 226, 228, 229, 230, 231, 232, 233, 234, 235, 236,
        237, 238, 239, 240, 241, 243, 244, 246, 247, 249, 250, 251, 252,
    } },
    .{ .reason = .a2_lists, .examples = &.{
        253, 254, 255, 256, 257, 258, 259, 260, 262, 263, 264, 265, 267, 268,
        270, 271, 272, 273, 274, 275, 276, 277, 278, 279, 280, 281, 282, 283,
        284, 286, 287, 288, 289, 290, 291, 292, 293, 294, 295, 296, 297, 298,
        299, 300, 301, 302, 304, 305, 306, 307, 308, 309, 310, 311, 312, 313,
        314, 315, 316, 317, 318, 319, 320, 321, 323, 324, 325, 326,
    } },
    .{ .reason = .a3_headings_breaks, .examples = &.{
        43, 47, 48, 49, 50, 51, 52, 53, 54, 56, 57,  58,  59,  60,  61,  62,  67,
        68, 69, 70, 71, 72, 73, 77, 79, 80, 81, 82,  83,  84,  85,  86,  87,  88,
        89, 90, 91, 92, 93, 94, 95, 96, 98, 99, 100, 101, 102, 103, 104, 105,
    } },
    .{ .reason = .a4_code_blocks, .examples = &.{
        107, 108, 109, 110, 111, 112, 113, 114, 115, 116, 117, 118, 120, 121,
        123, 124, 125, 127, 128, 131, 132, 133, 134, 137, 138, 139, 141, 143,
        145, 146, 147,
    } },
    .{ .reason = .a5_tabs, .examples = &.{
        1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11,
    } },
    .{ .reason = .a6_reference_definitions, .examples = &.{
        192, 193, 194, 195, 196, 198, 200, 201, 202, 203, 204, 205, 206, 207,
        208, 210, 211, 214, 215, 216, 217, 218,
    } },
    .{ .reason = .b1_entities, .examples = &.{
        25, 26, 27, 31, 32, 33, 36, 37, 38, 39, 40, 41,
    } },
    .{ .reason = .b2_escapes_breaks, .examples = &.{
        16,  18,  19,  20,  21,  22,  23, 633, 634, 635, 636, 637, 638, 639, 640,
        641, 642, 643, 645, 647, 649,
    } },
    .{ .reason = .b3_autolinks, .examples = &.{
        594, 595, 596, 597, 598, 599, 600, 601, 603, 604, 605,
    } },
    .{ .reason = .b4_links, .examples = &.{
        482, 484, 487, 489, 491, 494, 502, 503, 504, 505, 506, 507, 509, 510,
        517, 520, 524, 526, 527, 528, 529, 530, 531, 532, 533, 534, 535, 536,
        537, 538, 539, 540, 541, 542, 543, 544, 545, 549, 550, 552, 553, 554,
        555, 556, 557, 558, 559, 560, 561, 562, 563, 564, 565, 566, 567, 568,
        569, 570, 571,
    } },
    .{ .reason = .b5_images, .examples = &.{
        572, 573, 574, 575, 576, 577, 578, 579, 580, 581, 582, 583, 584, 585,
        586, 587, 588, 589, 591, 592, 593,
    } },
    .{ .reason = .b6_raw_html, .examples = &.{
        148, 149, 150, 151, 152, 153, 154, 155, 156, 157, 158, 159, 160, 161,
        162, 163, 164, 165, 166, 167, 168, 169, 170, 171, 172, 173, 174, 175,
        176, 177, 178, 179, 180, 181, 182, 183, 184, 185, 186, 187, 188, 189,
        190, 191, 613, 614, 615, 616, 617, 623, 625, 626, 627, 628, 629, 630,
        631,
    } },
    .{ .reason = .b7_code_spans, .examples = &.{
        335, 336, 337, 344, 346, 347,
    } },
    .{ .reason = .b8_emphasis, .examples = &.{
        353, 354, 394, 405, 423, 432, 475, 476, 477, 480, 481,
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
        const reason = listedReason(example.example);
        if (matches == (reason == null)) continue;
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
/// breaks between blocks, and a line break in a paragraph as `<br>` (D2).
fn writeWanted(writer: *std.Io.Writer, html: []const u8) std.Io.Writer.Error!void {
    var index: usize = 0;
    var in_pre = false;
    while (index < html.len) {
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
        try writer.writeAll("<br>");
    }
}

const Replacement = struct {
    from_len: usize,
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
            return .{ .from_len = pair[0].len, .to = pair[1] };
        }
    }
    // `<pre><code>`, with or without a language class.
    if (std.mem.startsWith(u8, html, "<pre><code")) {
        const end = std.mem.indexOfScalar(u8, html, '>').?;
        const code_end = std.mem.indexOfScalarPos(u8, html, end + 1, '>').?;
        return .{ .from_len = code_end + 1, .to = "<pre>" };
    }
    return null;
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

//! Writing Markdown you typed as the HTML Teams sends: the reverse of `markdown.zig`, for the
//! same forms. Every typed character is HTML-escaped, so nothing typed becomes markup.

const std = @import("std");
const Blocks = @import("Blocks.zig");
const References = @import("References.zig");
const entities = @import("entities.zig");
const Emphasis = @import("Emphasis.zig");
const link_syntax = @import("link_syntax.zig");

/// Writes `text`, Markdown you typed, as a message's HTML, reading its blocks as CommonMark
/// 0.31.2 does (`Blocks.zig`), with the owner's differences: a line break in a paragraph is
/// `<br>` (D2), a blank line between the document's blocks stays (D3), and raw HTML is text
/// (D6). `link_policy` says which addresses become links.
pub fn writeMarkdown(
    writer: *std.Io.Writer,
    text: []const u8,
    link_policy: LinkPolicy,
) std.Io.Writer.Error!void {
    std.debug.assert(text.len <= Blocks.text_size_max);
    var blocks: Blocks = undefined;
    blocks.read(text);
    var references: References = undefined;
    references.read(&blocks);
    var out: MarkdownBlocks = .{
        .writer = writer,
        .blocks = &blocks,
        .references = &references,
        .link_policy = link_policy,
    };
    try out.writeAll();
}

/// Which link addresses `writeMarkdown` writes as links; the rest of a link is text.
pub const LinkPolicy = enum {
    /// `http` and `https` only, for `send`: a typed `javascript:` or local path stays text.
    web,
    /// Any address, for the CommonMark spec's examples, whose links are mostly local paths.
    any,
};

/// Where the first run of exactly `run_len` backticks at or after `search_start` begins, or null
/// if there's none.
fn backtickRunFind(text: []const u8, search_start: u32, run_len: u32) ?u32 {
    std.debug.assert(run_len > 0);
    std.debug.assert(search_start <= text.len);
    std.debug.assert(text.len <= std.math.maxInt(u32));
    var candidate_start: u32 = search_start;
    while (std.mem.indexOfScalarPos(u8, text, candidate_start, '`')) |candidate_index| {
        const candidate: u32 = @intCast(candidate_index);
        const candidate_end: u32 = @intCast(
            std.mem.indexOfNonePos(u8, text, candidate, "`") orelse text.len,
        );
        // Each pass moves past a whole run, so the loop ends within `text`.
        std.debug.assert(candidate_end > candidate);
        if (candidate_end - candidate == run_len) return candidate;
        candidate_start = candidate_end;
    }
    return null;
}

/// The blocks `Blocks.read` found in `text`, on their way to HTML: containers as their tags, a
/// paragraph's or heading's lines as inline HTML with `<br>` between them (D2), code as typed.
/// A paragraph straight in a tight list's item has no `<p>`. A blank line before a block in a
/// document, quote or item is kept as an empty paragraph (D3). Link reference definitions
/// write nothing; a paragraph of only them is no block, so a blank line before it counts for
/// the next block.
const MarkdownBlocks = struct {
    writer: *std.Io.Writer,
    blocks: *const Blocks,
    references: *const References,
    link_policy: LinkPolicy,
    /// The open containers, outermost first.
    containers: [Blocks.frame_count_max]Container = undefined,
    container_count: u32 = 0,

    const Container = enum { quote, list_tight, list_loose, item, item_tight };

    fn writeAll(out: *MarkdownBlocks) std.Io.Writer.Error!void {
        // A blank line before blocks that wrote nothing since the last block written.
        var blank_pending = false;
        // No block was written yet in the innermost container: a blank line can't come first.
        var container_start = true;
        for (out.blocks.blocks[0..out.blocks.block_count]) |block| {
            switch (block.kind) {
                .quote_close, .list_close, .item_close => {
                    blank_pending = false;
                    container_start = false;
                    try out.writeBlock(block.kind);
                    continue;
                },
                .paragraph => |lines| {
                    if (out.blocks.definitionLineCount(lines) == lines.count) {
                        if (block.blank_before) blank_pending = true;
                        continue;
                    }
                },
                else => {},
            }
            if (block.blank_before) blank_pending = true;
            if (blank_pending) {
                if (!container_start) try out.writer.writeAll("<p>&nbsp;</p>");
            }
            blank_pending = false;
            try out.writeBlock(block.kind);
            container_start = switch (block.kind) {
                .quote_open, .list_open, .item_open => true,
                else => false,
            };
        }
        std.debug.assert(out.container_count == 0);
    }

    fn writeBlock(out: *MarkdownBlocks, kind: Blocks.Kind) std.Io.Writer.Error!void {
        switch (kind) {
            .quote_open => {
                try out.writer.writeAll("<blockquote>");
                out.push(.quote);
            },
            .list_open => |list| {
                if (list.start) |start| {
                    if (start == 1) {
                        try out.writer.writeAll("<ol>");
                    } else {
                        try out.writer.print("<ol start=\"{d}\">", .{start});
                    }
                } else {
                    try out.writer.writeAll("<ul>");
                }
                out.push(if (list.tight) .list_tight else .list_loose);
            },
            .item_open => {
                try out.writer.writeAll("<li>");
                out.push(switch (out.top().?) {
                    .list_tight => .item_tight,
                    .list_loose => .item,
                    .quote, .item, .item_tight => unreachable,
                });
            },
            .quote_close => {
                std.debug.assert(out.top() == .quote);
                try out.pop("</blockquote>");
            },
            .list_close => |list| {
                switch (out.top().?) {
                    .list_tight, .list_loose => {},
                    .quote, .item, .item_tight => unreachable,
                }
                try out.pop(if (list.start == null) "</ul>" else "</ol>");
            },
            .item_close => {
                switch (out.top().?) {
                    .item, .item_tight => {},
                    .quote, .list_tight, .list_loose => unreachable,
                }
                try out.pop("</li>");
            },
            .paragraph => |lines| {
                const tight = out.top() == .item_tight;
                const definition_count = out.blocks.definitionLineCount(lines);
                std.debug.assert(definition_count < lines.count);
                if (!tight) try out.writer.writeAll("<p>");
                try out.writeInlineLines(.{
                    .first = lines.first + definition_count,
                    .count = lines.count - definition_count,
                });
                if (!tight) try out.writer.writeAll("</p>");
            },
            .heading => |heading| {
                // Blocks reads `#` to `######` and underlines as levels 1 to 6.
                std.debug.assert(heading.level >= 1);
                std.debug.assert(heading.level <= 6);
                // Teams draws `<h5>` and `<h6>` as plain text, so they are `<h4>` (D4).
                const level = @min(heading.level, heading_level_max);
                try out.writer.print("<h{d}>", .{level});
                try out.writeInlineLines(heading.lines);
                try out.writer.print("</h{d}>", .{level});
            },
            .thematic_break => try out.writer.writeAll("<hr>"),
            .code => |code| try out.writeCode(code),
        }
    }

    fn top(out: *const MarkdownBlocks) ?Container {
        if (out.container_count == 0) return null;
        return out.containers[out.container_count - 1];
    }

    fn push(out: *MarkdownBlocks, container: Container) void {
        std.debug.assert(out.container_count < out.containers.len);
        out.containers[out.container_count] = container;
        out.container_count += 1;
    }

    fn pop(out: *MarkdownBlocks, close_tag: []const u8) std.Io.Writer.Error!void {
        std.debug.assert(out.container_count > 0);
        out.container_count -= 1;
        try out.writer.writeAll(close_tag);
    }

    /// Code as typed, escaped. A fenced block's first line is its info string: one word names
    /// the language, which Teams has no use for, and is dropped; longer text is the block's
    /// first line, so no typed word is lost (the owner's D14). A blank first or last line gets
    /// one more line break, as HTML hides the one after `<pre>` and the last.
    fn writeCode(out: *MarkdownBlocks, code: Blocks.Code) std.Io.Writer.Error!void {
        try out.writer.writeAll("<pre>");
        var first = code.lines.first;
        const end = code.lines.first + code.lines.count;
        var written_count: u32 = 0;
        if (code.fenced) {
            std.debug.assert(code.lines.count > 0);
            const info_line = out.blocks.lines[first];
            const info = std.mem.trim(u8, out.blocks.text[info_line.start..info_line.end], " \t");
            first += 1;
            if (std.mem.indexOfAny(u8, info, " \t") != null) {
                try writeEscaped(out.writer, info);
                written_count += 1;
            }
        }
        var empty_last = false;
        for (out.blocks.lines[first..end]) |line| {
            const empty = if (line.spaces > 0) false else line.start == line.end;
            // HTML drops a line break right after `<pre>`: one more keeps a blank first line.
            if (written_count == 0) {
                if (empty) try out.writer.writeByte('\n');
            } else {
                try out.writer.writeByte('\n');
            }
            try out.writer.splatByteAll(' ', line.spaces);
            try writeEscaped(out.writer, out.blocks.text[line.start..line.end]);
            written_count += 1;
            empty_last = empty;
        }
        // A last line break shows nothing in HTML: one more keeps a blank last line.
        if (empty_last) try out.writer.writeByte('\n');
        try out.writer.writeAll("</pre>");
    }

    /// A paragraph's or heading's lines, joined with line breaks and without spaces at the end,
    /// as inline HTML.
    fn writeInlineLines(out: *MarkdownBlocks, lines: Blocks.Lines) std.Io.Writer.Error!void {
        var buffer: [Blocks.text_size_max]u8 = undefined;
        const content = std.mem.trimEnd(u8, out.blocks.linesJoin(lines, &buffer), " \t");
        try writeInline(out.writer, content, &.{
            .link_policy = out.link_policy,
            .references = out.references,
        });
    }
};

/// The smallest heading Teams draws as one: `<h5>` and `<h6>` show as plain text (D4).
const heading_level_max = 4;

comptime {
    std.debug.assert(heading_level_max >= 1);
    // Below the deepest level Blocks reads, 6, or the clamp would do nothing.
    std.debug.assert(heading_level_max < 6);
}

const inline_special = "\\`[*_~\n&<!";

/// Writes a paragraph's or heading's Markdown as inline HTML: `**bold**` or `__bold__`,
/// `_italic_` or `*italic*`, `~~strike~~`, `` `code` ``, `[text](https://…)`, `\` before
/// punctuation for a literal, and a line break as `<br>` (D2). Markers pair as CommonMark pairs
/// them (`Emphasis.zig`); a marker with no partner is text.
fn writeInline(
    writer: *std.Io.Writer,
    line: []const u8,
    context: *const LinkContext,
) std.Io.Writer.Error!void {
    std.debug.assert(line.len <= std.math.maxInt(u32));
    var links_buffer: [link_count_max]Link = undefined;
    const links = linksFind(line, context, &links_buffer);
    var emphasis: Emphasis = .{};
    emphasisFind(&emphasis, line, links);
    var state: Inline = .{
        .writer = writer,
        .line = line,
        .index = 0,
        .end = @intCast(line.len),
        .links = links,
        .emphasis = &emphasis,
        .link_policy = context.link_policy,
    };
    try state.writeAll();
}

/// What decides a paragraph's links beyond its text.
const LinkContext = struct {
    link_policy: LinkPolicy,
    /// The message's link reference definitions.
    references: *const References,
};

/// Reads the line's marker runs into `emphasis` and pairs them: the text of each link or image
/// apart, as a link can't share a pair with what's outside it, then the rest of the line. An
/// image's text may hold links and images, read apart in turn.
fn emphasisFind(emphasis: *Emphasis, line: []const u8, links: []const Link) void {
    // `texts[0]` is the whole line; `texts[depth]` the innermost link text being read.
    var texts: [link_depth_max + 1]EmphasisText = undefined;
    texts[0] = .{ .chain = .{}, .end = @intCast(line.len), .after = @intCast(line.len) };
    var depth: u32 = 0;
    var index: u32 = 0;
    for (links) |*link| {
        // Runs are added in the order they start.
        std.debug.assert(link.start() >= index);
        while (link.start() >= texts[depth].end) {
            // The whole line ends after every link, so `texts[0]` never ends here.
            std.debug.assert(depth > 0);
            emphasisFindText(emphasis, line, &texts[depth], index);
            index = texts[depth].after;
            depth -= 1;
        }
        emphasisFindRuns(emphasis, &texts[depth].chain, line, .{
            .start = index,
            .end = link.start(),
        });
        // Links nest no deeper than the `[` that `linksFind` keeps open.
        std.debug.assert(depth < link_depth_max);
        depth += 1;
        texts[depth] = .{ .chain = .{}, .end = link.close, .after = link.end };
        index = link.open + 1;
    }
    while (depth > 0) : (depth -= 1) {
        emphasisFindText(emphasis, line, &texts[depth], index);
        index = texts[depth].after;
    }
    emphasisFindText(emphasis, line, &texts[0], index);
}

/// A text whose marker runs pair among themselves: the line, or a link's text, which ends at
/// `end`, and the link at `after`.
const EmphasisText = struct {
    chain: Emphasis.Chain,
    end: u32,
    after: u32,
};

/// Adds the runs of the rest of `text`, from `start`, and pairs them.
fn emphasisFindText(emphasis: *Emphasis, line: []const u8, text: *EmphasisText, start: u32) void {
    emphasisFindRuns(emphasis, &text.chain, line, .{ .start = start, .end = text.end });
    emphasis.process(text.chain);
}

/// Adds the marker runs of `line[start..end]`, which holds no link, to `chain`, reading escapes
/// and code as `Inline.next` does: neither holds a marker.
fn emphasisFindRuns(
    emphasis: *Emphasis,
    chain: *Emphasis.Chain,
    line: []const u8,
    span: Emphasis.Span,
) void {
    std.debug.assert(span.start <= span.end);
    std.debug.assert(span.end <= line.len);
    // Escapes and code are read only up to the span's end; a run's sides are read from the
    // whole line, as a `]` after a link's text decides what a run there can do.
    const text = line[0..span.end];
    var index = span.start;
    while (index < span.end) {
        const index_before = index;
        switch (text[index]) {
            '\\' => index += link_syntax.escapeLen(text[index..]),
            '`' => index = codeEnd(text, index),
            '<' => index += if (autolinkAt(text[index..])) |autolink| autolink.end else 1,
            '*', '_', '~' => {
                const run_end: u32 = @intCast(
                    std.mem.indexOfNonePos(u8, text, index, text[index .. index + 1]) orelse
                        span.end,
                );
                emphasis.add(chain, line, .{ .start = index, .end = run_end });
                index = run_end;
            },
            else => index += 1,
        }
        std.debug.assert(index > index_before);
    }
}

/// One line, or a link's text in it, on its way to inline HTML.
const Inline = struct {
    writer: *std.Io.Writer,
    /// The whole line.
    line: []const u8,
    /// Where the next unwritten byte is.
    index: u32,
    /// Where the text being written ends: the line's end, or a link's `]`.
    end: u32,
    /// The links in the text, by where they start (see `linksFind`).
    links: []const Link,
    /// The first of `links` not yet written or passed.
    link_next: u32 = 0,
    /// Which addresses an autolink links to.
    link_policy: LinkPolicy,
    /// The whole line's marker runs and their pairs (see `emphasisFind`).
    emphasis: *const Emphasis,
    /// The first run of `emphasis` not yet written or passed.
    run_next: u32 = 0,
    /// Whether `line` is inside an `<a>`, which can't hold another: a link or image in it is
    /// written as its text.
    in_anchor: bool = false,

    /// Writes the whole line; the pairs nest, so every tag opened is closed.
    fn writeAll(state: *Inline) std.Io.Writer.Error!void {
        while (state.index < state.end) {
            const index_before = state.index;
            try state.next();
            // Checked after success only: a failed write leaves the index where it was.
            std.debug.assert(state.index > index_before);
        }
    }

    /// Writes the next piece of the line: an escape, code, a link, a marker or plain text.
    fn next(state: *Inline) std.Io.Writer.Error!void {
        std.debug.assert(state.index < state.end);
        if (try state.nextEscape()) return;
        if (try state.nextCode()) return;
        if (try state.nextAutolink()) return;
        if (try state.nextLink()) return;
        if (try state.nextMarker()) return;
        if (try state.nextLineBreak()) return;
        if (try state.nextReference()) return;
        try state.nextText();
    }

    /// `<https://…>` or `<name@example.com>`: a link to the address, which is its text, if the
    /// link policy allows it; else the text as typed.
    fn nextAutolink(state: *Inline) std.Io.Writer.Error!bool {
        const text = state.rest();
        if (text[0] != '<') return false;
        const autolink = autolinkAt(text) orelse return false;
        const address = autolink.address(text);
        if (autolink.kept(text, state.link_policy)) {
            try state.writer.writeAll("<a href=\"");
            if (autolink.email) try state.writer.writeAll("mailto:");
            try writeHref(state.writer, address, .autolink);
            try state.writer.writeAll("\">");
            try writeEscaped(state.writer, address);
            try state.writer.writeAll("</a>");
        } else {
            try writeEscaped(state.writer, text[0..autolink.end]);
        }
        state.index += autolink.end;
        return true;
    }

    /// `&name;`, `&#123;` or `&#x7B;`: the text it stands for, escaped.
    fn nextReference(state: *Inline) std.Io.Writer.Error!bool {
        const text = state.rest();
        if (text[0] != '&') return false;
        var buffer: [4]u8 = undefined;
        const reference = entities.referenceAt(text, &buffer) orelse return false;
        try writeEscaped(state.writer, reference.text);
        state.index += reference.len;
        return true;
    }

    /// A line break in a paragraph: `<br>`, as Teams' compose box makes one (D2).
    fn nextLineBreak(state: *Inline) std.Io.Writer.Error!bool {
        if (state.line[state.index] != '\n') return false;
        try state.writer.writeAll("<br>");
        state.index += 1;
        return true;
    }

    fn rest(state: *const Inline) []const u8 {
        return state.line[state.index..state.end];
    }

    /// `\` before punctuation: the punctuation, as text. Before a line break, a hard break:
    /// the line break, without the `\`.
    fn nextEscape(state: *Inline) std.Io.Writer.Error!bool {
        const text = state.rest();
        if (text[0] != '\\') return false;
        if (std.mem.startsWith(u8, text, "\\\n")) {
            // `nextLineBreak` writes it.
            state.index += 1;
            return true;
        }
        if (link_syntax.escapeLen(text) != 2) return false;
        try writeEscaped(state.writer, text[1..2]);
        state.index += 2;
        return true;
    }

    /// `` `code` ``: the code as typed, with no markup or escapes inside. As in CommonMark, a run
    /// of backticks closes only at a run of the same length, so ``` ``a `b` c`` ``` holds
    /// backticks, and one space just inside each end is dropped. A run with no partner is text,
    /// whole, so no part of it opens code later.
    fn nextCode(state: *Inline) std.Io.Writer.Error!bool {
        const text = state.rest();
        if (text[0] != '`') return false;
        const run_len: u32 = @intCast(std.mem.indexOfNone(u8, text, "`") orelse text.len);
        // `text` opens with exactly `run_len` backticks, so the partner is the next such run.
        if (run_len < text.len) std.debug.assert(text[run_len] != '`');
        const close_start = backtickRunFind(text, run_len, run_len) orelse {
            try state.writer.writeAll(text[0..run_len]);
            state.index += run_len;
            return true;
        };
        std.debug.assert(close_start > run_len);
        std.debug.assert(close_start + run_len <= text.len);
        try state.writer.writeAll("<code>");
        try nextCodeWrite(state.writer, nextCodeTrim(text[run_len..close_start]));
        try state.writer.writeAll("</code>");
        state.index += close_start + run_len;
        return true;
    }

    /// Writes code as `writeEscaped` does, with each line break as a space, as CommonMark reads a
    /// code span.
    fn nextCodeWrite(writer: *std.Io.Writer, code: []const u8) std.Io.Writer.Error!void {
        var lines = std.mem.splitScalar(u8, code, '\n');
        var first = true;
        while (lines.next()) |line| {
            if (!first) try writer.writeByte(' ');
            first = false;
            try writeEscaped(writer, line);
        }
    }

    /// Code with one space dropped from each end when both ends have one and it isn't all
    /// spaces, so `` `` `x` `` `` shows `` `x` ``.
    fn nextCodeTrim(code: []const u8) []const u8 {
        if (code.len < 2) return code;
        if (std.mem.indexOfScalar(u8, " \n", code[0]) == null) return code;
        if (std.mem.indexOfScalar(u8, " \n", code[code.len - 1]) == null) return code;
        if (std.mem.indexOfNone(u8, code, " \n") == null) return code;
        return code[1 .. code.len - 1];
    }

    /// A link or image that `linksFind` found starting here: a link's text, with its own inline
    /// markup, in an `<a>` to its address; an image as a link to it, with its text plain, as
    /// alt text is (D5).
    fn nextLink(state: *Inline) std.Io.Writer.Error!bool {
        if (state.link_next == state.links.len) return false;
        const link = state.links[state.link_next];
        // `linksFind` skips code and escapes as `next` reads them, so no link is passed over.
        std.debug.assert(link.start() >= state.index);
        if (link.start() != state.index) return false;
        const inner = nextLinkInside(state.links[state.link_next + 1 ..], &link);
        state.link_next += 1 + @as(u32, @intCast(inner.len));
        std.debug.assert(state.line[link.close] == ']');
        std.debug.assert(link.close < link.end);
        std.debug.assert(std.mem.indexOfScalar(u8, ")]", state.line[link.end - 1]) != null);

        var text_state: Inline = .{
            .writer = state.writer,
            .line = state.line,
            .index = link.open + 1,
            .end = link.close,
            .links = inner,
            .emphasis = state.emphasis,
            .link_policy = state.link_policy,
            .run_next = state.run_next,
            .in_anchor = state.in_anchor,
        };
        if (link.kept) {
            text_state.in_anchor = true;
            var tags_dropped: TagsDropped = .{ .out = state.writer };
            // An image's text is its alt text, which is plain.
            if (link.image) text_state.writer = &tags_dropped.writer;
            if (state.in_anchor) {
                try text_state.writeAll();
            } else {
                try state.writer.writeAll("<a href=\"");
                try writeHref(state.writer, link.url, .link);
                if (link.title) |title| {
                    try state.writer.writeAll("\" title=\"");
                    try nextLinkWriteDecoded(state.writer, title);
                }
                try state.writer.writeAll("\">");
                try text_state.writeAll();
                try state.writer.writeAll("</a>");
            }
        } else {
            // A link `send` won't make is text; its target, as CommonMark reads it, holds no
            // markup, so a backtick there opens no code.
            if (link.image) try state.writer.writeAll("!");
            try state.writer.writeAll("[");
            try text_state.writeAll();
            try writeEscaped(state.writer, state.line[link.close..link.end]);
        }
        state.index = link.end;
        std.debug.assert(state.index <= state.end);
        return true;
    }

    /// A marker run that `emphasisFind` read starting here: the tags it closes, its bytes no
    /// pair took, as text, then the tags it opens.
    fn nextMarker(state: *Inline) std.Io.Writer.Error!bool {
        const emphasis = state.emphasis;
        const at = state.index;
        // Runs in a link's text, written apart, are passed over.
        while (state.run_next < emphasis.run_count) : (state.run_next += 1) {
            if (emphasis.runs[state.run_next].start >= at) break;
        }
        if (state.run_next == emphasis.run_count) return false;
        const run = &emphasis.runs[state.run_next];
        if (run.start != at) return false;
        state.run_next += 1;
        std.debug.assert(state.index + run.len <= state.end);
        std.debug.assert(state.line[state.index] == run.byte);

        var close_next = run.closes_first;
        var close_count: u32 = 0;
        while (close_next) |close| : (close_next = emphasis.pairs[close].closes_next) {
            close_count += 1;
            std.debug.assert(close_count <= emphasis.pair_count);
            try state.writer.print("</{s}>", .{emphasis.pairs[close].kind.tagName()});
        }
        try state.writer.splatByteAll(run.byte, run.len_left);
        var open_next = run.opens_first;
        var open_count: u32 = 0;
        while (open_next) |open| : (open_next = emphasis.pairs[open].opens_next) {
            open_count += 1;
            std.debug.assert(open_count <= emphasis.pair_count);
            try state.writer.print("<{s}>", .{emphasis.pairs[open].kind.tagName()});
        }
        state.index += run.len;
        return true;
    }

    /// Plain text, up to the next byte that could start markup.
    /// Spaces and tabs before a line break are dropped.
    fn nextText(state: *Inline) std.Io.Writer.Error!void {
        const text = state.rest();
        const run_len = std.mem.indexOfAny(u8, text[1..], inline_special) orelse text.len - 1;
        var run = text[0 .. run_len + 1];
        if (run.len < text.len) {
            if (text[run.len] == '\n') run = std.mem.trimEnd(u8, run, " \t");
        }
        try writeEscaped(state.writer, run);
        state.index += @intCast(run_len + 1);
    }
};

/// Passes on what an `Inline` writes without its tags, for an image's alt text, which is plain.
/// `Inline` writes each `<` in text as `&lt;`, so each `<` it writes opens a tag. A `<br>` is
/// passed on as a line break.
const TagsDropped = struct {
    out: *std.Io.Writer,
    writer: std.Io.Writer = .{
        .vtable = &.{ .drain = drain, .flush = std.Io.Writer.noopFlush },
        .buffer = &.{},
    },
    /// How many bytes of the tag being read are past its `<`; null outside a tag.
    tag_len: ?u32 = null,
    /// The tag's first two bytes past its `<`.
    tag_start: [2]u8 = undefined,

    fn drain(
        writer: *std.Io.Writer,
        data: []const []const u8,
        splat: usize,
    ) std.Io.Writer.Error!usize {
        const dropped: *TagsDropped = @fieldParentPtr("writer", writer);
        std.debug.assert(data.len > 0);
        var len: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            for (bytes) |byte| try dropped.pass(byte);
            len += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            for (last) |byte| try dropped.pass(byte);
        }
        return len + last.len * splat;
    }

    fn pass(dropped: *TagsDropped, byte: u8) std.Io.Writer.Error!void {
        const tag_len = dropped.tag_len orelse {
            if (byte == '<') {
                dropped.tag_len = 0;
                return;
            }
            return dropped.out.writeByte(byte);
        };
        if (byte == '>') {
            dropped.tag_len = null;
            if (tag_len != 2) return;
            if (!std.mem.eql(u8, &dropped.tag_start, "br")) return;
            return dropped.out.writeByte('\n');
        }
        if (tag_len < dropped.tag_start.len) dropped.tag_start[tag_len] = byte;
        dropped.tag_len = tag_len + 1;
    }
};

/// The most links found on a line; past it, the rest of the line is text. A text is at most
/// 16 KiB and the shortest link, `link_shortest`, takes 3 bytes, so this finds every link in
/// any text (`commands.zig` asserts it for `send`).
pub const link_count_max = @divFloor(Blocks.text_size_max, link_shortest.len) + 1;
/// The shortest link: a reference link, for the bound above.
pub const link_shortest = "[x]";
/// How deep `[` nest; past it, the rest of the line is text. CommonMark sets no limit; this
/// bounds the work.
const link_depth_max = 32;

/// A link or image on a line: `line[open]` is its `[`, after the `!` of an image,
/// `line[close]` its `]`, and it ends before `line[end]`, just after its `)`, or a reference
/// link's last `]`. `kept`: `send` writes it as a link; else it is text.
const Link = struct {
    open: u32,
    close: u32,
    end: u32,
    /// Its address and title's text, `\` escapes and references still in them: in the line,
    /// or in the definition a reference link names.
    url: []const u8,
    title: ?[]const u8,
    image: bool,
    kept: bool,

    /// Where it starts: its `[`, or an image's `!`.
    fn start(link: *const Link) u32 {
        return link.open - @intFromBool(link.image);
    }

    /// Whether `send` writes it as a link: it has text, and an address `link_policy` allows. An
    /// `<a>` with no text is a link no one can see.
    fn sendable(link: *const Link, link_policy: LinkPolicy) bool {
        if (link.close == link.open + 1) return false;
        return switch (link_policy) {
            .web => addressAllowed(link.url),
            .any => true,
        };
    }
};

comptime {
    std.debug.assert(@sizeOf(Link) == 48);
}

/// The links and images inside `link`'s text: those at the start of `after`, the links listed
/// after it.
fn nextLinkInside(after: []const Link, link: *const Link) []const Link {
    var count: u32 = 0;
    while (count < after.len) : (count += 1) {
        if (after[count].start() >= link.end) break;
        std.debug.assert(after[count].end <= link.close);
    }
    return after[0..count];
}

/// Finds the links and images on `line` as CommonMark's "look for link or image" step does,
/// into `buffer`, in the order they start. Brackets pair up, so link text may hold `[1]`; a
/// code span or a `\` escape binds tighter than a bracket; and a link can't hold a link, so
/// every `[` still open when a link is found is text, and a link's address is not searched.
/// An image's text may hold links and images, and a link's text images; each is listed after
/// the one that holds it. Every link CommonMark finds is listed, with `kept` set if `send`
/// writes it as a link (`Link.sendable`), so that one it doesn't is written as text the same
/// way.
fn linksFind(
    line: []const u8,
    context: *const LinkContext,
    buffer: *[link_count_max]Link,
) []const Link {
    std.debug.assert(line.len <= std.math.maxInt(u32));
    var find: LinksFind = .{
        .line = line,
        .link_policy = context.link_policy,
        .references = context.references,
        .links = buffer,
    };
    find.run();
    return buffer[0..find.links_count];
}

/// The state of one `linksFind` pass.
const LinksFind = struct {
    line: []const u8,
    link_policy: LinkPolicy,
    references: *const References,
    links: *[link_count_max]Link,
    links_count: u32 = 0,
    /// The `[` and `![` still open, outermost first.
    openers: [link_depth_max]Opener = undefined,
    openers_count: u32 = 0,
    index: u32 = 0,

    /// An open `[`, whether it opens an image, after a `!`, and whether a link was found
    /// inside it, which makes a `[` that opens no image text.
    const Opener = struct {
        index: u32,
        image: bool,
        holds_link: bool,
    };

    fn run(find: *LinksFind) void {
        while (find.index < find.line.len) {
            const index_before = find.index;
            switch (find.line[find.index]) {
                '\\' => find.index += link_syntax.escapeLen(find.line[find.index..]),
                '`' => find.index = codeEnd(find.line, find.index),
                '<' => {
                    const autolink = autolinkAt(find.line[find.index..]);
                    find.index += if (autolink) |found| found.end else 1;
                },
                '[' => {
                    // Past the limit, the rest of the line is text: a deeper link left unfound
                    // would let an outer `[` make a link around it.
                    if (find.openers_count == link_depth_max) return;
                    find.open(false);
                },
                '!' => {
                    if (!std.mem.startsWith(u8, find.line[find.index..], "![")) {
                        find.index += 1;
                        continue;
                    }
                    if (find.openers_count == link_depth_max) return;
                    find.index += 1;
                    find.open(true);
                },
                ']' => find.close(),
                else => find.index += 1,
            }
            std.debug.assert(find.index > index_before);
        }
    }

    /// A `[` at `index`.
    fn open(find: *LinksFind, image: bool) void {
        std.debug.assert(find.line[find.index] == '[');
        std.debug.assert(find.openers_count < link_depth_max);
        find.openers[find.openers_count] = .{
            .index = find.index,
            .image = image,
            .holds_link = false,
        };
        find.openers_count += 1;
        find.index += 1;
    }

    /// A `]` at `index`: with the innermost open `[`, a link or image, or text.
    fn close(find: *LinksFind) void {
        const close_index = find.index;
        find.index += 1;
        // A `]` with no `[` open is text.
        if (find.openers_count == 0) return;
        find.openers_count -= 1;
        const opener = find.openers[find.openers_count];
        if (opener.holds_link) {
            std.debug.assert(!opener.image);
            return;
        }
        const brackets: LinkBrackets = .{ .open = opener.index, .close = close_index };
        var link = linksFindAt(find.line, brackets) orelse
            linksFindReference(find.line, brackets, find.references) orelse return;
        link.image = opener.image;
        link.kept = link.sendable(find.link_policy);

        // Every `[` still open holds this link now, so none is a link; an image may hold one.
        // Its address is not searched for brackets.
        if (!link.image) {
            for (find.openers[0..find.openers_count]) |*outer| {
                if (!outer.image) outer.holds_link = true;
            }
        }
        // The links found since its `[` are inside it: it goes before them, so the list stays
        // in the order links start.
        var index = find.links_count;
        while (index > 0) : (index -= 1) {
            if (find.links[index - 1].start() < link.open) break;
            std.debug.assert(find.links[index - 1].end <= link.close);
            find.links[index] = find.links[index - 1];
        }
        find.links[index] = link;
        find.links_count += 1;
        // Full: the rest of the line is text, so no later link is found and none is missed.
        if (find.links_count == link_count_max) {
            find.index = @intCast(find.line.len);
            return;
        }
        find.index = link.end;
    }
};

/// The reference link that `brackets` make with what follows them, as CommonMark reads one,
/// or null: `[text][label]`, or `[text][]` or `[text]`, whose text is the label; the label
/// names one of `references`. A full reference's label naming none makes no link, not even
/// one whose text is the label.
fn linksFindReference(
    line: []const u8,
    brackets: LinkBrackets,
    references: *const References,
) ?Link {
    std.debug.assert(brackets.close > brackets.open);
    std.debug.assert(line[brackets.open] == '[');
    std.debug.assert(line[brackets.close] == ']');
    const after = brackets.close + 1;
    var label = line[brackets.open + 1 .. brackets.close];
    var end = after;
    var label_is_text = true;
    if (std.mem.startsWith(u8, line[after..], "[")) {
        if (std.mem.startsWith(u8, line[after..], "[]")) {
            end = after + 2;
        } else {
            if (link_syntax.labelEnd(line, after)) |label_end| {
                label = line[after + 1 .. label_end - 1];
                end = label_end;
                label_is_text = false;
            }
        }
    }
    if (label_is_text) {
        // Text is a label if no `[` or `]` but escaped ones is in it, and so on.
        const text_end = link_syntax.labelEnd(line, brackets.open) orelse return null;
        if (text_end != after) return null;
    }
    const definition = references.find(label) orelse return null;
    return .{
        .open = brackets.open,
        .close = brackets.close,
        .end = end,
        .url = definition.url,
        .title = definition.title,
        // `LinksFind.close` sets them.
        .image = false,
        .kept = false,
    };
}

/// Where a link's brackets are: `line[open]` is its `[`, `line[close]` its `]`.
const LinkBrackets = struct {
    open: u32,
    close: u32,
};

/// The link, as CommonMark reads one, that `brackets` make with the `(…)` after them, or null.
fn linksFindAt(line: []const u8, brackets: LinkBrackets) ?Link {
    const open = brackets.open;
    const close = brackets.close;
    std.debug.assert(close > open);
    std.debug.assert(line[open] == '[');
    std.debug.assert(line[close] == ']');
    if (!std.mem.startsWith(u8, line[close + 1 ..], "(")) return null;
    const target_start = close + 2;
    const target = linksFindTarget(line[target_start..]) orelse return null;
    const end = target_start + target.len_written;
    const url_start = target_start + target.url_start;
    const url_end = target_start + target.url_end;
    std.debug.assert(end <= line.len);
    std.debug.assert(line[end - 1] == ')');
    std.debug.assert(close + 2 <= url_start);
    std.debug.assert(url_start <= url_end);
    std.debug.assert(url_end < end);
    return .{
        .open = open,
        .close = close,
        .end = end,
        .url = line[url_start..url_end],
        .title = if (target.title) |title|
            line[target_start + title.start .. target_start + title.end]
        else
            null,
        // `LinksFind.close` sets them.
        .image = false,
        .kept = false,
    };
}

/// Where the code span starting at `line[start]` ends, as `Inline.nextCode` reads it: after the
/// run that closes it, or after the opening run when none does.
fn codeEnd(line: []const u8, start: u32) u32 {
    std.debug.assert(line[start] == '`');
    const run_end: u32 = @intCast(std.mem.indexOfNonePos(u8, line, start, "`") orelse line.len);
    const run_len = run_end - start;
    const close = backtickRunFind(line, run_end, run_len) orelse return run_end;
    return close + run_len;
}

/// An autolink, `<https://…>` or `<name@example.com>`, at the start of a text: where it ends,
/// after its `>`, and whether it is an email address, which links as `mailto:`.
const Autolink = struct {
    end: u32,
    email: bool,

    /// The address between the brackets.
    fn address(autolink: Autolink, text: []const u8) []const u8 {
        return text[1 .. autolink.end - 1];
    }

    /// Whether `send` writes it as a link, by `link_policy`: an email address always is.
    fn kept(autolink: Autolink, text: []const u8, link_policy: LinkPolicy) bool {
        return switch (link_policy) {
            .web => {
                if (autolink.email) return true;
                return addressAllowed(autolink.address(text));
            },
            .any => true,
        };
    }
};

/// The autolink `text` opens with its `<`, as CommonMark reads one: a scheme of 2 to 32
/// letters, digits, `+`, `.` or `-` starting with a letter, `:`, then no space, control byte,
/// `<` or `>`; or an email address. Null if it opens none.
fn autolinkAt(text: []const u8) ?Autolink {
    std.debug.assert(text.len > 0);
    std.debug.assert(text[0] == '<');
    const close: u32 = @intCast(std.mem.indexOfScalarPos(u8, text, 1, '>') orelse return null);
    const inside = text[1..close];
    if (autolinkUri(inside)) return .{ .end = close + 1, .email = false };
    if (autolinkEmail(inside)) return .{ .end = close + 1, .email = true };
    return null;
}

fn autolinkUri(inside: []const u8) bool {
    const scheme_len = std.mem.indexOfScalar(u8, inside, ':') orelse return false;
    if (scheme_len < 2) return false;
    if (scheme_len > 32) return false;
    if (!std.ascii.isAlphabetic(inside[0])) return false;
    for (inside[1..scheme_len]) |byte| {
        if (std.ascii.isAlphanumeric(byte)) continue;
        if (std.mem.indexOfScalar(u8, "+.-", byte) == null) return false;
    }
    for (inside[scheme_len + 1 ..]) |byte| {
        if (byte <= ' ') return false;
        if (byte == std.ascii.control_code.del) return false;
        if (byte == '<') return false;
    }
    return true;
}

/// CommonMark's email address: a local part of letters, digits and ``.!#$%&'*+/=?^_`{|}~-``,
/// `@`, then labels of letters, digits and `-` (not at either end, at most 63) between dots.
fn autolinkEmail(inside: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, inside, '@') orelse return false;
    if (at == 0) return false;
    for (inside[0..at]) |byte| {
        if (std.ascii.isAlphanumeric(byte)) continue;
        if (std.mem.indexOfScalar(u8, ".!#$%&'*+/=?^_`{|}~-", byte) == null) return false;
    }
    var labels = std.mem.splitScalar(u8, inside[at + 1 ..], '.');
    while (labels.next()) |label| {
        if (label.len == 0) return false;
        if (label.len > 63) return false;
        if (label[0] == '-') return false;
        if (label[label.len - 1] == '-') return false;
        for (label) |byte| {
            if (std.ascii.isAlphanumeric(byte)) continue;
            if (byte != '-') return false;
        }
    }
    return true;
}

/// Where a link's address is in the text after its `(`, `\` escapes still in it, and how many
/// bytes it takes up to and with the `)` that closes the link.
const LinkTarget = struct {
    url_start: u32,
    url_end: u32,
    /// The title's text, inside its quotes or parentheses.
    title: ?link_syntax.TextSpan,
    len_written: u32,
};

/// The address and optional title at the start of `text`, just after the link's `(`, as
/// CommonMark reads them (see `link_syntax.zig`): spaces, an address, then after spaces an
/// optional title, then spaces and `)`.
fn linksFindTarget(text: []const u8) ?LinkTarget {
    const url_start = link_syntax.spacesEnd(text, 0);
    const url = link_syntax.destinationAt(text, url_start) orelse return null;
    var index = link_syntax.spacesEnd(text, url.end);
    var title: ?link_syntax.TextSpan = null;
    // A title needs space before it.
    if (index > url.end) {
        if (index < text.len) {
            if (link_syntax.titleEnd(text, index)) |title_end| {
                title = .{ .start = index + 1, .end = title_end - 1 };
                index = link_syntax.spacesEnd(text, title_end);
            }
        }
    }
    if (!std.mem.startsWith(u8, text[index..], ")")) return null;
    return .{
        .url_start = url.url.start,
        .url_end = url.url.end,
        .title = title,
        .len_written = index + 1,
    };
}

/// Writes a link's address as an `href`, as CommonMark's reference renderer does: a `\` before
/// punctuation is dropped, references decode, and each byte outside the safe set is
/// percent-encoded, so a space is `%20` and `ö` is `%C3%B6`.
fn writeHref(writer: *std.Io.Writer, url: []const u8, form: HrefForm) std.Io.Writer.Error!void {
    std.debug.assert(url.len <= std.math.maxInt(u32));
    var index: u32 = 0;
    while (index < url.len) {
        const byte = url[index];
        if (byte == '\\') {
            // In an autolink, a `\` is itself.
            const len = if (form == .link) link_syntax.escapeLen(url[index..]) else 1;
            // An escape writes the punctuation after it; a lone `\` is itself.
            try writeHrefByte(writer, url[index + len - 1]);
            index += len;
            continue;
        }
        if (byte == '&') {
            var buffer: [4]u8 = undefined;
            if (entities.referenceAt(url[index..], &buffer)) |reference| {
                for (reference.text) |text_byte| try writeHrefByte(writer, text_byte);
                index += reference.len;
                continue;
            }
        }
        try writeHrefByte(writer, byte);
        index += 1;
    }
}

/// Writes a title as text: `\` escapes and references decode, and the result is escaped.
fn nextLinkWriteDecoded(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    std.debug.assert(text.len <= std.math.maxInt(u32));
    var index: u32 = 0;
    while (index < text.len) {
        const byte = text[index];
        if (byte == '\\') {
            const len = link_syntax.escapeLen(text[index..]);
            try writeEscaped(writer, text[index + len - 1 ..][0..1]);
            index += len;
            continue;
        }
        if (byte == '&') {
            var buffer: [4]u8 = undefined;
            if (entities.referenceAt(text[index..], &buffer)) |reference| {
                try writeEscaped(writer, reference.text);
                index += reference.len;
                continue;
            }
        }
        try writeEscaped(writer, text[index..][0..1]);
        index += 1;
    }
}

/// Where an address comes from: a link's `(…)`, which reads `\` escapes, or an autolink's
/// `<…>`, which doesn't.
const HrefForm = enum { link, autolink };

/// Bytes an `href` keeps as they are; `&` is written as `&amp;`.
const href_safe = "-_.+!*'(),%#@?=;:/,&$~";

fn writeHrefByte(writer: *std.Io.Writer, byte: u8) std.Io.Writer.Error!void {
    if (byte == '&') return writer.writeAll("&amp;");
    if (std.ascii.isAlphanumeric(byte)) return writer.writeByte(byte);
    if (std.mem.indexOfScalar(u8, href_safe, byte) != null) return writer.writeByte(byte);
    try writer.print("%{X:0>2}", .{byte});
}

/// Web and `mailto:` links only (D7), so a typed `javascript:` or local path stays text.
/// Something but spaces must follow the scheme, since `https:// ` alone is no address.
fn addressAllowed(url: []const u8) bool {
    const schemes = [_][]const u8{ "https://", "http://", "mailto:" };
    for (schemes) |scheme| {
        if (!std.ascii.startsWithIgnoreCase(url, scheme)) continue;
        return std.mem.trim(u8, url[scheme.len..], " ").len > 0;
    }
    return false;
}

/// Writes text with `&`, `<`, `>` and `"` as entities.
fn writeEscaped(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    std.debug.assert(text.len <= std.math.maxInt(u32));
    var run_start: u32 = 0;
    for (text, 0..) |byte, index| {
        const entity = switch (byte) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            else => continue,
        };
        try writer.writeAll(text[run_start..index]);
        try writer.writeAll(entity);
        run_start = @intCast(index + 1);
    }
    try writer.writeAll(text[run_start..]);
}

const markdown = @import("markdown.zig");

test {
    // The spec's examples test `writeMarkdown`.
    _ = @import("spec_test.zig");
    _ = entities;
    _ = References;
    _ = @import("case_fold.zig");
    _ = @import("char_class.zig");
    _ = @import("utf8.zig");
}

/// Web links and no link reference definitions, for tests of `writeInline` alone.
const context_web: LinkContext = .{ .link_policy = .web, .references = &references_none };
const references_none: References = .{};

fn expectInline(line: []const u8, expected_html: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeInline(&out.writer, line, &context_web);
    try std.testing.expectEqualStrings(expected_html, out.written());
}

/// Writes `line` as HTML, renders it back as `messages` would, and expects `shown`.
fn expectInlineRoundTrip(line: []const u8, shown: []const u8) !void {
    var html: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer html.deinit();
    try writeInline(&html.writer, line, &context_web);

    var back: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer back.deinit();
    try markdown.writeHtml(&back.writer, html.written());
    try std.testing.expectEqualStrings(shown, back.written());
}

test "writeInline sends an image as a link to it, with its alt text as plain text (D5)" {
    const url = "https://z.example/a.png";
    try expectInline(
        "![foo](" ++ url ++ " \"title\")",
        "<a href=\"" ++ url ++ "\" title=\"title\">foo</a>",
    );
    // Alt text is plain: its markup, links and images give only their text.
    try expectInline("![foo *bar*](" ++ url ++ ")", "<a href=\"" ++ url ++ "\">foo bar</a>");
    try expectInline(
        "![foo [bar](https://z.example/b)](" ++ url ++ ")",
        "<a href=\"" ++ url ++ "\">foo bar</a>",
    );
    try expectInline(
        "![foo ![bar](https://z.example/b)](" ++ url ++ ")",
        "<a href=\"" ++ url ++ "\">foo bar</a>",
    );
    try expectInline("![a\nb](" ++ url ++ ")", "<a href=\"" ++ url ++ "\">a\nb</a>");
    // An image in a link's text is its alt text, as a link can't hold a link.
    try expectInline(
        "[![badge](" ++ url ++ ")](https://z.example/b)",
        "<a href=\"https://z.example/b\">badge</a>",
    );
    try expectInline("My ![foo](" ++ url ++ ") x", "My <a href=\"" ++ url ++ "\">foo</a> x");
    // An escaped `!` is text before a link.
    try expectInline("\\![foo](" ++ url ++ ")", "!<a href=\"" ++ url ++ "\">foo</a>");
    // No alt text, or an address `send` doesn't link to: text.
    try expectInline("![](" ++ url ++ ")", "![](" ++ url ++ ")");
    try expectInline("![foo](ftp://z.example/a)", "![foo](ftp://z.example/a)");
}

test "writeInline escapes everything typed" {
    try expectInline("fake <b>&\"x\"</b>", "fake &lt;b&gt;&amp;&quot;x&quot;&lt;/b&gt;");
    try expectInline("", "");
}

test "writeInline writes bold, italic, strike and code" {
    const marked = "**fake** _one_ *two* ~~three~~";
    try expectInline(marked, "<b>fake</b> <i>one</i> <i>two</i> <s>three</s>");
    try expectInline("`a <b> **c**`", "<code>a &lt;b&gt; **c**</code>");
    try expectInline("**fake _nested_ bold**", "<b>fake <i>nested</i> bold</b>");
}

test "writeInline leaves markers without a partner as text" {
    try expectInline("fake ** two", "fake ** two");
    try expectInline("a * b * c", "a * b * c");
    try expectInline("snake_case_name", "snake_case_name");
    try expectInline("**open only", "**open only");
    try expectInline("`open only", "`open only");
    try expectInline("``", "``");
    try expectInline("``fake`", "``fake`");
}

test "writeInline closes code only at a backtick run of the same length" {
    try expectInline("```a `b` c```", "<code>a `b` c</code>");
    try expectInline("`` `fake` ``", "<code>`fake`</code>");
    // One space is dropped from each end only when both ends have one and it isn't all spaces.
    try expectInline("`  `", "<code>  </code>");
    try expectInline("` `", "<code> </code>");
    try expectInline("`` `a``", "<code> `a</code>");
    try expectInline("`a`", "<code>a</code>");
    try expectInline("`a\\`b`", "<code>a\\</code>b`");
    // A fenced snippet typed on one line, backslashes and all, stays one code span.
    const snippet = "just: ```send \"Fake\" \"**hi** \\`test\\`\"``` in markdown";
    try expectInline(snippet,
        \\just: <code>send &quot;Fake&quot; &quot;**hi** \`test\`&quot;</code> in markdown
    );
}

test "writeInline keeps backslash-escaped punctuation literal" {
    try expectInline("\\*fake\\* \\_ \\\\ \\a", "*fake* _ \\ \\a");
    try expectInline("\\<b\\>", "&lt;b&gt;");
}

test "writeInline reads __ as bold, with the _ rules (spec 0.31.2 examples)" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "__foo bar__", "<b>foo bar</b>" }, // 382
        .{ "__ foo bar__", "__ foo bar__" }, // 383
        .{ "a__\"foo\"__", "a__&quot;foo&quot;__" }, // 385
        .{ "foo__bar__", "foo__bar__" }, // 386
        .{ "5__6__78", "5__6__78" }, // 387
        .{ "foo-__(bar)__", "foo-<b>(bar)</b>" }, // 390
        .{ "__foo bar __", "__foo bar __" }, // 397
        .{ "__foo__bar", "__foo__bar" }, // 400
        .{ "__foo__bar__baz__", "<b>foo__bar__baz</b>" }, // 402
        .{ "__(bar)__.", "<b>(bar)</b>." }, // 403
        .{ "_foo __bar__ baz_", "<i>foo <b>bar</b> baz</i>" }, // 406
        .{ "__foo _bar_ baz__", "<b>foo <i>bar</i> baz</b>" }, // 424
        .{ "__foo__", "<b>foo</b>" }, // 462
    };
    for (cases) |case| try expectInline(case[0], case[1]);
    // A whole run of `_` or `*` is one delimiter run: what flanks the run decides.
    const runs = [_]struct { []const u8, []const u8 }{
        .{ "____ is not an empty strong emphasis", "____ is not an empty strong emphasis" }, // 435
        .{ "foo _____", "foo _____" }, // 451
        .{ "**foo*", "*<i>foo</i>" }, // 444
        .{ "__foo_", "_<i>foo</i>" }, // 454
        .{ "_foo__", "<i>foo</i>_" }, // 455
        .{ "*foo**bar*", "<i>foo**bar</i>" }, // 412
    };
    for (runs) |case| try expectInline(case[0], case[1]);
    try expectInline("Name: ____ Date: ____", "Name: ____ Date: ____");
    try expectInline("_foo__ bar", "<i>foo</i>_ bar");
    try expectInline("___foo___", "<i><b>foo</b></i>");
    try expectInline("***foo***", "<i><b>foo</b></i>");
    // Bold that `**` opened closes only at `**`.
    try expectInline("**a__ b**", "<b>a__ b</b>");
    try expectInline("snake__case__name", "snake__case__name");
}

test "writeInline pairs markers as CommonMark does, rule of 3 included (pandoc checks)" {
    // A run that can both open and close pairs only if the two runs' lengths don't sum to a
    // multiple of 3; each closer takes the nearest opener it may.
    try expectInline("see **foo*bar", "see **foo*bar");
    try expectInline("x **a*b*", "x **a<i>b</i>");
    try expectInline("x **_*_", "x **<i>*</i>");
    try expectInline("x **_*a*", "x **_<i>a</i>");
}

test "writeInline reads ~~ as pandoc does (pandoc checks)" {
    try expectInline("a~~.b~~", "a<s>.b</s>");
    try expectInline("~~ a~~", "~~ a~~");
    try expectInline("x ~~~a~~~", "x ~<s>a</s>~");
    try expectInline("x ~~a~~~~ b", "x <s>a</s>~~ b");
    // The rule of 3: a run of four that could open and close doesn't pair with two.
    try expectInline("x ~~a~~~~b", "x ~~a~~~~b");
    // A closer with one `~` left is spent, so it blocks no later closer.
    try expectInline("x ~~~~a~~~ b~~~", "x <s><s>a</s>~ b</s>~");
    try expectInline("x ~~a ~~~~b~~~ c~~~", "x ~~a <s><s>b</s>~ c</s>~");
}

test "writeInline pairs a link's text apart from the rest of the line (spec 473, 474)" {
    const anchor_open = "<a href=\"https://z.example\">";
    try expectInline("*[bar*](https://z.example)", "*" ++ anchor_open ++ "bar*</a>");
    try expectInline("_foo [bar_](https://z.example)", "_foo " ++ anchor_open ++ "bar_</a>");
}

test "writeInline makes pairs up to its limit, then leaves the rest of the runs as text" {
    // 5,000 `*` each side of `a`: 2,500 bold pairs would nest; the limit stops at 2,048, and
    // the bytes left on each side are text.
    const side_len = 5000;
    var line: [2 * side_len + 1]u8 = @splat('*');
    line[side_len] = 'a';
    const left_len = side_len - 2 * Emphasis.pair_count_max;
    var expected: [2 * left_len + 1 + Emphasis.pair_count_max * ("<b>".len + "</b>".len)]u8 =
        undefined;
    var writer = std.Io.Writer.fixed(&expected);
    try writer.splatByteAll('*', left_len);
    try writer.splatBytesAll("<b>", Emphasis.pair_count_max);
    try writer.writeByte('a');
    try writer.splatBytesAll("</b>", Emphasis.pair_count_max);
    try writer.splatByteAll('*', left_len);
    try expectInline(&line, writer.buffered());
}

test "writeInline reads marker runs up to its limit, then the rest of the line as text" {
    const italic_count = 600;
    // Each `*a*` holds two runs, so the limit ends pairing after half as many.
    const italic_count_paired = @divExact(Emphasis.run_count_max, 2);
    const item = "*a* ";
    const item_html = "<i>a</i> ";
    var line: [italic_count * item.len]u8 = undefined;
    var line_writer = std.Io.Writer.fixed(&line);
    try line_writer.splatBytesAll(item, italic_count);
    var expected: [
        italic_count_paired * item_html.len + (italic_count - italic_count_paired) *
            item.len
    ]u8 = undefined;
    var expected_writer = std.Io.Writer.fixed(&expected);
    try expected_writer.splatBytesAll(item_html, italic_count_paired);
    try expected_writer.splatBytesAll(item, italic_count - italic_count_paired);
    try expectInline(&line, &expected);
}

test "writeInline nests bold in bold, as CommonMark does (pandoc checks)" {
    try expectInline("**call __init__ now**", "<b>call <b>init</b> now</b>");
    try expectInline("__a **b** c__", "<b>a <b>b</b> c</b>");
    // Closing an italic inside bold still works (spec 0.31.2 example 431).
    try expectInline("**foo *bar***", "<b>foo <i>bar</i></b>");
}

test "writeInline reads a marker run as long as send takes in linear passes" {
    // Each byte of a run flanks alike, so the search for a closer skips a run that can't
    // close; without that, 16 KiB of `*` took minutes.
    var line: [16 * 1024]u8 = @splat('*');
    line[line.len - 1] = 'a';
    try expectInline(&line, &line);
}

test "writeInline leaves a marker crossed by a pair as text, as CommonMark does" {
    try expectInline("**a _b** c_", "<b>a _b</b> c_");
}

test "writeInline closes italic only with the byte that opened it" {
    try expectInline("_a* b_", "<i>a* b</i>");
    try expectInline("*a_ b*", "<i>a_ b</i>");
}

test "writeInline writes web links and leaves others as text" {
    try expectInline("[fake](https://example.invalid/?a=1&b=\"2\")",
        \\<a href="https://example.invalid/?a=1&amp;b=%222%22">fake</a>
    );
    try expectInline("[fake](javascript:alert(1))", "[fake](javascript:alert(1))");
    // `mailto:` links too (D7), and autolinks to either.
    try expectInline("[mail](mailto:a@b.example)", "<a href=\"mailto:a@b.example\">mail</a>");
    try expectInline("<a@b.example>", "<a href=\"mailto:a@b.example\">a@b.example</a>");
    try expectInline("<https://z.example>", "<a href=\"https://z.example\">https://z.example</a>");
    try expectInline("<irc://z.example>", "&lt;irc://z.example&gt;");
    try expectInline("[fake](https://)", "[fake](https://)");
    try expectInline("[](https://example.invalid)", "[](https://example.invalid)");
    try expectInline("[fake](https://a b)", "[fake](https://a b)");
    try expectInline("[fake](https://example.invalid/Foo_(bar)) x",
        \\<a href="https://example.invalid/Foo_(bar)">fake</a> x
    );
    const unclosed = "[fake](https://example.invalid/(open";
    try expectInline(unclosed, unclosed);
}

test "writeInline ends link text at the first ] and leaves an earlier bracket as text" {
    try expectInline("[x] and [y](https://z.example)",
        \\[x] and <a href="https://z.example">y</a>
    );
    try expectInline("[x]y](https://z.example)", "[x]y](https://z.example)");
}

test "writeInline reads escapes in link text and an angle-bracket target, as messages writes them" {
    try expectInline("[a\\]b \\[c\\) d\\\\e \\` \\<](https://z.example)",
        \\<a href="https://z.example">a]b [c) d\e ` &lt;</a>
    );
    try expectInline("[x](<https://z.example/a b) \\<c\\> \\\\ \\&d>)",
        \\<a href="https://z.example/a%20b)%20%3Cc%3E%20%5C%20&amp;d">x</a>
    );
    // Still web links only, and an unclosed `<` is text; a `>` with no `)` after it makes no
    // link, so the `<…>` is an autolink, as CommonMark reads it.
    try expectInline("[x](<javascript:alert(1)>)", "[x](&lt;javascript:alert(1)&gt;)");
    try expectInline("[x](<https://z.example)", "[x](&lt;https://z.example)");
    try expectInline("[x](<https://z.example> y)",
        \\[x](<a href="https://z.example">https://z.example</a> y)
    );
}

test "writeInline link escapes: odd escapes, an unescaped [ and both target forms" {
    // A `\` before a letter is itself, and so is a `\` at the end of the line.
    try expectInline("[x\\", "[x\\");
    try expectInline("[a\\qb](https://z.example)",
        \\<a href="https://z.example">a\qb</a>
    );
    // An escaped `]` or `>` leaves the link open, so it is text; in an autolink a `\` is itself.
    try expectInline("[a\\](https://z.example)", "[a](https://z.example)");
    try expectInline("[x](<https://z.example\\>)",
        \\[x](<a href="https://z.example%5C">https://z.example\</a>)
    );
    // An unescaped `[` ends the text that started before it, as in CommonMark.
    try expectInline("[a [b](<https://z.example>)",
        \\[a <a href="https://z.example">b</a>
    );
    // As in CommonMark, a `\` escape works in a bare target too, and an `<…>` one may hold a
    // tab.
    try expectInline("[x](https://a.example/\\_b)",
        \\<a href="https://a.example/_b">x</a>
    );
    try expectInline("[x](<https://a.example/\tb>)", "<a href=\"https://a.example/%09b\">x</a>");
    // Only spaces after the scheme is no address.
    try expectInline("[x](<https:// >)", "[x](&lt;https:// &gt;)");
}

test "writeInline parses links as CommonMark does (spec 0.31.2 examples, web addresses)" {
    // Each case is the spec example of that number, with its address made a web one; a title
    // is the `title` attribute; link text keeps its inline markup.
    const url = "https://z.example/uri";
    const anchor_open = "<a href=\"" ++ url ++ "\">";
    const titled = "<a href=\"" ++ url ++ "\" title=\"";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "[link](" ++ url ++ " \"title\")", titled ++ "title\">link</a>" }, // 482
        .{ "[link](" ++ url ++ ")", anchor_open ++ "link</a>" }, // 483
        .{ "[link](https://z.example/my uri)", "[link](https://z.example/my uri)" }, // 488
        // 489
        .{
            "[link](<https://z.example/my uri>)",
            "<a href=\"https://z.example/my%20uri\">link</a>",
        },
        .{ "[a](<https://z.example/b)c>)", "<a href=\"https://z.example/b)c\">a</a>" }, // 492
        // 493, with a web address, which makes the `<…>` an autolink.
        .{
            "[link](<https://z.example/foo\\>)",
            "[link](<a href=\"https://z.example/foo%5C\">https://z.example/foo\\</a>)",
        },
        // 495
        .{
            "[link](https://z.example/\\(foo\\))",
            "<a href=\"https://z.example/(foo)\">link</a>",
        },
        // 496
        .{
            "[link](https://z.example/foo(and(bar)))",
            "<a href=\"https://z.example/foo(and(bar))\">link</a>",
        },
        // 497
        .{
            "[link](https://z.example/foo(and(bar))",
            "[link](https://z.example/foo(and(bar))",
        },
        // 500
        .{
            "[link](https://z.example/foo\\)\\:)",
            "<a href=\"https://z.example/foo):\">link</a>",
        },
        // 502
        .{
            "[link](https://z.example/foo\\bar)",
            "<a href=\"https://z.example/foo%5Cbar\">link</a>",
        },
    };
    for (cases) |case| try expectInline(case[0], case[1]);
}

test "writeInline parses link titles and brackets as CommonMark does (spec 0.31.2 examples)" {
    // As the test before: spec examples, their addresses made web ones.
    const url = "https://z.example/uri";
    const anchor_open = "<a href=\"" ++ url ++ "\">";
    const titled = "<a href=\"" ++ url ++ "\" title=\"";
    const cases = [_]struct { []const u8, []const u8 }{
        .{
            "[link](" ++ url ++ " 'title \"and\" title')",
            titled ++ "title &quot;and&quot; title\">link</a>",
        }, // 509
        .{ "[link](   " ++ url ++ "  \"title\"  )", titled ++ "title\">link</a>" }, // 510
        .{ "[link](   " ++ url ++ "\n  \"title\"  )", titled ++ "title\">link</a>" }, // 510
        .{ "[link] (" ++ url ++ ")", "[link] (" ++ url ++ ")" }, // 511
        .{ "[link [foo [bar]]](" ++ url ++ ")", anchor_open ++ "link [foo [bar]]</a>" }, // 512
        .{ "[link] bar](" ++ url ++ ")", "[link] bar](" ++ url ++ ")" }, // 513
        .{ "[link [bar](" ++ url ++ ")", "[link " ++ anchor_open ++ "bar</a>" }, // 514
        .{ "[link \\[bar](" ++ url ++ ")", anchor_open ++ "link [bar</a>" }, // 515
        // 516
        .{
            "[link *foo **bar** `#`*](" ++ url ++ ")",
            anchor_open ++ "link <i>foo <b>bar</b> <code>#</code></i></a>",
        },
        // 518
        .{
            "[foo [bar](" ++ url ++ ")](" ++ url ++ ")",
            "[foo " ++ anchor_open ++ "bar</a>](" ++ url ++ ")",
        },
        .{ "[foo *bar](" ++ url ++ "*)", "<a href=\"" ++ url ++ "*\">foo *bar</a>" }, // 522
        .{ "[foo`](" ++ url ++ ")`", "[foo<code>](" ++ url ++ ")</code>" }, // 525
    };
    for (cases) |case| try expectInline(case[0], case[1]);
}

test "writeInline treats a link it won't send as a link, so it frees no outer bracket" {
    // An ftp: or empty-text inner link still holds the outer brackets, as in CommonMark; and
    // brackets inside any link's target are not searched.
    try expectInline(
        "[x [y](<ftp://real.example/a>)](https://fake.example)",
        "[x [y](&lt;ftp://real.example/a&gt;)](https://fake.example)",
    );
    try expectInline(
        "[x [](https://real.example)](https://fake.example)",
        "[x [](https://real.example)](https://fake.example)",
    );
    try expectInline(
        "[mail me](<ftp://real.example/a?s=[see](https://fake.example)>)",
        "[mail me](&lt;ftp://real.example/a?s=[see](https://fake.example)&gt;)",
    );
}

test "writeInline reads a link it won't send as text, with no markup in its target" {
    // A backtick in such a link's target or title must not open code that swallows the next
    // link, as CommonMark doesn't read a target as inline text.
    try expectInline(
        "[y](<ftp:`>) [z](https://a.example) ` x",
        "[y](&lt;ftp:`&gt;) <a href=\"https://a.example\">z</a> ` x",
    );
    try expectInline(
        "[y](ftp:a \"`\") [z](https://a.example) ` x",
        "[y](ftp:a &quot;`&quot;) <a href=\"https://a.example\">z</a> ` x",
    );
    try expectInline(
        "[](https://e.example/`) [z](https://a.example) ` x",
        "[](https://e.example/`) <a href=\"https://a.example\">z</a> ` x",
    );
}

test "writeInline finds no link after a [ nested past its depth limit" {
    // No bracket link opens past the limit; an autolink still does, its text its address.
    const deep: [link_depth_max]u8 = @splat('[');
    try expectInline(
        deep ++ "[[y](<https://real.example>)](https://fake.example)",
        deep ++ "[[y](<a href=\"https://real.example\">https://real.example</a>)]" ++
            "(https://fake.example)",
    );
    try expectInline(
        deep ++ "[y](<https://real.example/]][a](https://fake.example)>)",
        deep ++ "[y](<a href=\"https://real.example/%5D%5D%5Ba%5D(https://fake.example)\">" ++
            "https://real.example/]][a](https://fake.example)</a>)",
    );
}

test "writeInline writes links past its count limit as text" {
    const link = "[x](http://a)";
    const count = link_count_max + 1;
    const line = comptime build: {
        @setEvalBranchQuota(count * link.len * 4);
        var bytes: [count * link.len]u8 = undefined;
        for (0..count) |index| {
            @memcpy(bytes[index * link.len ..][0..link.len], link);
        }
        break :build bytes;
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeInline(&out.writer, &line, &context_web);
    try std.testing.expectEqual(link_count_max, std.mem.count(u8, out.written(), "<a href="));
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "</a>" ++ link));
}

/// HTML through `messages` and back through `send` gives the same HTML.
fn expectHtmlRoundTrip(html_in: []const u8) !void {
    var shown: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer shown.deinit();
    try markdown.writeHtml(&shown.writer, html_in);

    var html_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer html_out.deinit();
    try writeInline(&html_out.writer, shown.written(), &context_web);
    try std.testing.expectEqualStrings(html_in, html_out.written());
}

/// Writes `html_in` as `messages` shows it, sends that back, and expects `html_expected`.
fn expectMarkdownRoundTrip(html_in: []const u8, html_expected: []const u8) !void {
    var shown: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer shown.deinit();
    try markdown.writeHtml(&shown.writer, html_in);

    var html_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer html_out.deinit();
    try writeInline(&html_out.writer, shown.written(), &context_web);
    try std.testing.expectEqualStrings(html_expected, html_out.written());
}

test "italic beside a letter goes back through send as italic" {
    try expectMarkdownRoundTrip("<i>a</i>b x<i>c</i>", "<i>a</i>b x<i>c</i>");
    try expectMarkdownRoundTrip("<b><i>a</i></b><b>b</b>", "<b><i>a</i>b</b>");
}

test "two of the same mark side by side go back through send as one" {
    try expectHtmlRoundTrip("<b>ab</b>");
    try expectMarkdownRoundTrip(
        "<b>a</b><b>b</b> <i>c</i><i>d</i> <s>e</s><s>f</s>",
        "<b>ab</b> <i>cd</i> <s>ef</s>",
    );
    try expectMarkdownRoundTrip(
        "<b><i>a</i></b><b><i>b</i></b> <i><b>c</b></i><i><b>d</b></i>",
        "<b><i>ab</i></b> <i><b>cd</b></i>",
    );
}

test "a link messages shows goes back through send as the same link" {
    try expectHtmlRoundTrip("<a href=\"https://z.example\">a]b [c) d\\e ` &lt;</a>");
    // The address comes back percent-encoded, as CommonMark writes an `href`.
    try expectMarkdownRoundTrip(
        "<a href=\"https://z.example/a b) &lt;c&gt; \\ &amp;d\">x</a>",
        "<a href=\"https://z.example/a%20b)%20%3Cc%3E%20%5C%20&amp;d\">x</a>",
    );
    try expectHtmlRoundTrip("see <a href=\"https://z.example/?a=1&amp;b=2\">fake</a>");
    try expectHtmlRoundTrip("[a <a href=\"https://z.example\">b</a>");
}

test "writeInline round-trips through what messages shows" {
    try expectInlineRoundTrip("**fake** _one_ ~~two~~ `three`", "**fake** _one_ ~~two~~ `three`");
    try expectInlineRoundTrip("*one*", "_one_");
    // `messages` writes the target in angle brackets (see `markdown.zig`).
    const link = "[fake](https://example.invalid/x)";
    try expectInlineRoundTrip(link, "[fake](<https://example.invalid/x>)");
    try expectInlineRoundTrip("a < b & c > d", "a < b & c > d");
}

fn expectMarkdown(text: []const u8, expected_html: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeMarkdown(&out.writer, text, .web);
    try std.testing.expectEqualStrings(expected_html, out.written());
}

/// Writes `text` as HTML, renders it back as `messages` would, and expects `text` again.
fn expectRoundTrip(text: []const u8) !void {
    try expectRoundTripShown(text, text);
}

/// Writes `text` as HTML, renders it back as `messages` would, and expects `shown`.
fn expectRoundTripShown(text: []const u8, shown: []const u8) !void {
    var html: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer html.deinit();
    try writeMarkdown(&html.writer, text, .web);

    var back: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer back.deinit();
    try markdown.writeHtml(&back.writer, html.written());
    try std.testing.expectEqualStrings(shown, back.written());
}

test "writeMarkdown links a reference link to its definition, as CommonMark does" {
    const definition = "\n\n[ref]: https://z.example/a 'the title'";
    const anchor = "<a href=\"https://z.example/a\" title=\"the title\">";
    try expectMarkdown("[ref]" ++ definition, "<p>" ++ anchor ++ "ref</a></p>");
    try expectMarkdown("[*text*][ REF ]" ++ definition, "<p>" ++ anchor ++ "<i>text</i></a></p>");
    try expectMarkdown("[Ref][]" ++ definition, "<p>" ++ anchor ++ "Ref</a></p>");
    try expectMarkdown("![alt][ref]" ++ definition, "<p>" ++ anchor ++ "alt</a></p>");
    try expectMarkdown(
        "[ref](not a link)" ++ definition,
        "<p>" ++ anchor ++ "ref</a>(not a link)</p>",
    );
    // A full reference to no definition is text, and its text is no shortcut.
    try expectMarkdown("[ref][other]" ++ definition, "<p>[ref][other]</p>");
    try expectMarkdown("[ref]\n\n[ref]: ftp://z.example/a", "<p>[ref]</p>");
}

test "writeMarkdown writes nothing for link reference definitions" {
    try expectMarkdown("[foo]: https://z.example\n\nbar", "<p>bar</p>");
    // A blank line before definitions counts for the block after them.
    try expectMarkdown(
        "a\n\n[foo]: https://z.example\n\nb",
        "<p>a</p><p>&nbsp;</p><p>b</p>",
    );
    try expectMarkdown("a\n\n[foo]: https://z.example\n# b", "<p>a</p><p>&nbsp;</p><h1>b</h1>");
    try expectMarkdown("> [foo]: https://z.example", "<blockquote></blockquote>");
    try expectMarkdown("[foo]: https://z.example\nbar", "<p>bar</p>");
    // An underline under definitions underlines only the text after them; under nothing else,
    // it is no heading's.
    try expectMarkdown("[foo]: https://z.example\nbar\n===", "<h1>bar</h1>");
    try expectMarkdown("[foo]: https://z.example\n---", "<hr>");
    try expectMarkdown("[foo]: https://z.example\n===", "<p>===</p>");
}

test "writeMarkdown writes paragraphs, line breaks and blank lines" {
    try expectMarkdown("fake one", "<p>fake one</p>");
    try expectMarkdown("fake one\r\nfake two", "<p>fake one<br>fake two</p>");
    try expectMarkdown("fake one\n\n\nfake two", "<p>fake one</p><p>&nbsp;</p><p>fake two</p>");
    try expectMarkdown("\n\nfake\n\n", "<p>fake</p>");
    try expectMarkdown("", "");
}

test "writeMarkdown writes headings, quotes and lists as CommonMark reads them" {
    try expectMarkdown("## fake *one*", "<h2>fake <i>one</i></h2>");
    try expectMarkdown("#### fake", "<h4>fake</h4>");
    // Teams draws `<h5>` and `<h6>` as plain text, so they are sent as `<h4>` (the owner's D4).
    try expectMarkdown("##### fake", "<h4>fake</h4>");
    try expectMarkdown("###### fake", "<h4>fake</h4>");
    try expectMarkdown("fake\n===", "<h1>fake</h1>");
    try expectMarkdown("> fake one\n>fake two",
        \\<blockquote><p>fake one<br>fake two</p></blockquote>
    );
    // A lazy line goes on the quote's paragraph.
    try expectMarkdown("> fake one\nfake two",
        \\<blockquote><p>fake one<br>fake two</p></blockquote>
    );
    // Another bullet or delimiter starts another list.
    try expectMarkdown("- a\n* b\n1. c\n2) d",
        \\<ul><li>a</li></ul><ul><li>b</li></ul><ol><li>c</li></ol><ol start="2"><li>d</li></ol>
    );
    // A blank line between items makes the list loose: its items' text is in paragraphs.
    try expectMarkdown("- a\n\n- b", "<ul><li><p>a</p></li><li><p>b</p></li></ul>");
    // The blank line in the item stays, as in the document (D3).
    try expectMarkdown("- a\n  - b\n\n  c",
        \\<ul><li><p>a</p><ul><li>b</li></ul><p>&nbsp;</p><p>c</p></li></ul>
    );
    try expectMarkdown("> a\n>\n> b", "<blockquote><p>a</p><p>&nbsp;</p><p>b</p></blockquote>");
    try expectMarkdown("***", "<hr>");
}

test "writeMarkdown fences code only at a line start, as CommonMark does (D1)" {
    try expectMarkdown("```zig\nfake\n```", "<pre>fake</pre>");
    try expectMarkdown("````\nfake\n````", "<pre>fake</pre>");
    try expectMarkdown("~~~\nfake\n~~~", "<pre>fake</pre>");
    // One word after the opening fence names the language and is dropped; longer text is the
    // block's first line, so no typed word is lost (D14).
    try expectMarkdown("``` run this now\nfake\n```", "<pre>run this now\nfake</pre>");
    try expectMarkdown("```zig \nfake\n```", "<pre>fake</pre>");
    try expectMarkdown("~~~ run this now", "<pre>run this now</pre>");
    try expectMarkdown("    fake\n      more", "<pre>fake\n  more</pre>");
    // Indented code's last lines of only spaces and tabs are dropped.
    try expectMarkdown("    fake\n      \nafter", "<pre>fake</pre><p>&nbsp;</p><p>after</p>");
    try expectMarkdown("    fake\n\t\t\nafter", "<pre>fake</pre><p>&nbsp;</p><p>after</p>");
    // Backticks inside a line make a code span, or are text.
    try expectMarkdown("```ls -la```\nfake", "<p><code>ls -la</code><br>fake</p>");
    try expectMarkdown("fake: ```ls -la``` after", "<p>fake: <code>ls -la</code> after</p>");
    try expectMarkdown("wrap it in ``` for a block", "<p>wrap it in ``` for a block</p>");
    // A fence with text after it doesn't close the block.
    try expectMarkdown("```\nfake\n``` after", "<pre>fake\n``` after</pre>");
    // The owner's message, its lines joined by the shell: the snippet is a code span.
    const joined = "So cool: ```send \"Fake\" \"**hi** \\`test\\`\"```in markdown " ++
        "[link](https://example.invalid)";
    try expectMarkdown(joined, "<p>So cool: " ++
        "<code>send &quot;Fake&quot; &quot;**hi** \\`test\\`&quot;</code>" ++
        "in markdown <a href=\"https://example.invalid\">link</a></p>");
}

test "writeMarkdown reads a backslash before a backtick as text, so no fence starts there" {
    // CommonMark reads escapes first: an escaped backtick is text (spec 0.31.2 example 14).
    try expectMarkdown("\\`not code`", "<p>`not code`</p>");
    try expectMarkdown("see \\``` here\nnext", "<p>see ``` here<br>next</p>");
    try expectMarkdown("\\```\nfake", "<p>```<br>fake</p>");
    // Inside a code block a backslash is code; a line that starts with it closes nothing.
    try expectMarkdown("```\nfake \\```", "<pre>fake \\```</pre>");
}

/// `text` `count` times, as Zig 0.17 has no `**`.
fn repeat(comptime text: []const u8, comptime count: u32) [text.len * count]u8 {
    @setEvalBranchQuota(text.len * count * 2 + 1000);
    var result: [text.len * count]u8 = undefined;
    for (0..count) |index| @memcpy(result[index * text.len ..][0..text.len], text);
    return result;
}

test "writeMarkdown nests containers up to its depth limit, then reads the rest as text" {
    const line = repeat("> ", Blocks.depth_max + 8) ++ "a";
    // The quotes past the limit are text in the innermost quote's paragraph.
    const expected = repeat("<blockquote>", Blocks.depth_max) ++ "<p>" ++ repeat("&gt; ", 8) ++
        "a</p>" ++ repeat("</blockquote>", Blocks.depth_max);
    try expectMarkdown(line, expected);
}

test "writeMarkdown keeps all the text past its block limit, as one paragraph" {
    // Each line opens a list in a list item: more blocks than the limit allows in 16 KiB.
    const item = "- - a\n";
    const item_count = @divFloor(Blocks.text_size_max, item.len);
    const text = repeat(item, item_count);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeMarkdown(&out.writer, &text, .web);
    // No tag holds an `a`, so each one is an item's text.
    try std.testing.expectEqual(item_count, std.mem.count(u8, out.written(), "a"));
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "</p>"));
}

test "writeMarkdown keeps all the text at its block limit's edge, where each line opens a list" {
    // `-` and `*` alone each open a list and an empty item: four blocks a line. Every count of
    // lines around the limit, both parities, keeps each line as an item, as text, or as the
    // `-` under a paragraph that makes it a heading.
    const line_count_limit = @divFloor(Blocks.block_count_max, 4);
    var line_count: u32 = line_count_limit - 8;
    while (line_count < line_count_limit + 8) : (line_count += 1) {
        var text_buffer: [Blocks.text_size_max]u8 = undefined;
        var text = std.Io.Writer.fixed(&text_buffer);
        for (0..line_count) |index| try text.writeAll(if (index % 2 == 0) "-\n" else "*\n");
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try writeMarkdown(&out.writer, text.buffered(), .web);
        const items = std.mem.count(u8, out.written(), "<li>");
        const markers = std.mem.count(u8, out.written(), "-") +
            std.mem.count(u8, out.written(), "*");
        const underlines = std.mem.count(u8, out.written(), "<h2>");
        try std.testing.expectEqual(line_count, items + markers + underlines);
    }
}

test "writeMarkdown keeps a code block's blank first and last lines, which HTML would hide" {
    // HTML drops a line break right after `<pre>`, and a last one shows nothing.
    try expectMarkdown("```\n\na\n```", "<pre>\n\na</pre>");
    try expectMarkdown("```\na\n\n```", "<pre>a\n\n</pre>");
    try expectMarkdown("```\n\n```", "<pre>\n\n</pre>");
    try expectMarkdown("```\n  \n```", "<pre>  </pre>");
}

test "writeMarkdown fences code as typed and closes an unclosed fence" {
    try expectMarkdown("```zig\na <b>\n  **c**\n```", "<pre>a &lt;b&gt;\n  **c**</pre>");
    try expectMarkdown("```\nfake", "<pre>fake</pre>");
}

test "writeMarkdown round-trips through what messages shows" {
    try expectRoundTrip("fake one\nfake **two**");
    try expectRoundTrip("fake one\n\nfake two");
    try expectRoundTrip("# fake heading\nfake text");
    try expectRoundTrip("- fake one\n- fake _two_\n\nafter");
    try expectRoundTrip("1. fake one\n2. fake two\n\nafter");
    try expectRoundTrip("> fake quote\n> fake more\n\nafter");
    try expectRoundTrip("```\nfake  code\n  <x>\n```\nafter");
    try expectRoundTrip("\\# not a heading");
    try expectRoundTripShown(
        "[fake](https://example.invalid/) & `code`",
        "[fake](<https://example.invalid/>) & `code`",
    );
}

/// Bytes the round-trip test builds link text and addresses from: letters, digits, a space and
/// every byte that means something to Markdown or HTML in one line. No tab or line break:
/// `messages` drops those from an address, so it would not come back the same.
const round_trip_bytes = "ab09 []()<>\\`*_~&\"'#!:/?=.-";
const round_trip_piece_len_max = 12;
const round_trip_link_open = "<a href=\"https://z.example/";
/// Room for the longest HTML the round-trip test builds: the link's start, its address and
/// text with every byte escaped to at most 6 bytes, and its ends (177 bytes; checked below).
const round_trip_html_buffer_size = 256;

comptime {
    const escaped_size_max = 6 * round_trip_piece_len_max;
    const html_size_max = round_trip_link_open.len + escaped_size_max + "\">".len +
        escaped_size_max + "</a>".len;
    std.debug.assert(html_size_max <= round_trip_html_buffer_size);
}

/// A random run of 1 to `round_trip_piece_len_max` `round_trip_bytes`, with no space at either
/// end and no two spaces together, as `messages` collapses those.
fn roundTripPiece(random: std.Random, buffer: *[round_trip_piece_len_max]u8) []const u8 {
    const len = random.intRangeAtMost(u8, 1, buffer.len);
    for (buffer[0..len], 0..) |*byte, index| {
        var picked = round_trip_bytes[random.uintLessThan(u8, round_trip_bytes.len)];
        if (picked == ' ') {
            if (index == 0) {
                picked = 'a';
            } else {
                if (index + 1 == len) picked = 'a';
                if (buffer[index - 1] == ' ') picked = 'a';
            }
        }
        byte.* = picked;
    }
    const piece = buffer[0..len];
    std.debug.assert(piece.len >= 1);
    std.debug.assert(piece[0] != ' ');
    std.debug.assert(piece[piece.len - 1] != ' ');
    std.debug.assert(std.mem.indexOf(u8, piece, "  ") == null);
    return piece;
}

test "a random link messages shows goes back through send to the same address" {
    // Seeded, so every run checks the same 10,000 links.
    var prng: std.Random.DefaultPrng = .init(0x6d64_726f_756e_6474);
    const random = prng.random();
    var text_buffer: [round_trip_piece_len_max]u8 = undefined;
    var path_buffer: [round_trip_piece_len_max]u8 = undefined;
    for (0..10_000) |_| {
        const text = roundTripPiece(random, &text_buffer);
        const path = roundTripPiece(random, &path_buffer);

        // Each piece is at most `round_trip_piece_len_max` bytes and `writeEscaped` makes a
        // byte at most 6 (`&quot;`), so `round_trip_html_buffer_size` holds the HTML; twice that
        // is room for the Markdown and the HTML back (at worst 72 and 177 bytes).
        var html_in_buffer: [round_trip_html_buffer_size]u8 = undefined;
        var html_in: std.Io.Writer = .fixed(&html_in_buffer);
        try html_in.writeAll(round_trip_link_open);
        try writeEscaped(&html_in, path);
        try html_in.writeAll("\">");
        try writeEscaped(&html_in, text);
        try html_in.writeAll("</a>");
        // What `send` must write for the link's start: the same address, percent-encoded.
        var link_start_buffer: [round_trip_html_buffer_size]u8 = undefined;
        var link_start: std.Io.Writer = .fixed(&link_start_buffer);
        try link_start.writeAll(round_trip_link_open);
        for (path) |byte| try writeHrefByte(&link_start, byte);
        try link_start.writeAll("\">");

        var shown_buffer: [2 * round_trip_html_buffer_size]u8 = undefined;
        var shown: std.Io.Writer = .fixed(&shown_buffer);
        try markdown.writeHtml(&shown, html_in.buffered());

        var html_out_buffer: [2 * round_trip_html_buffer_size]u8 = undefined;
        var html_out: std.Io.Writer = .fixed(&html_out_buffer);
        try writeInline(&html_out, shown.buffered(), &context_web);

        // The text may come back with marks for its `*`, `_` and `~`; the address may not change.
        try std.testing.expect(std.mem.startsWith(u8, html_out.buffered(), link_start.buffered()));
        try std.testing.expectEqual(1, std.mem.count(u8, html_out.buffered(), "<a href="));
    }
}

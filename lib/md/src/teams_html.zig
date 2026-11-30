//! Writing Markdown you typed as the HTML Teams sends: the reverse of `markdown.zig`, for the
//! same forms. Every typed character is HTML-escaped, so nothing typed becomes markup.

const std = @import("std");
const Emphasis = @import("Emphasis.zig");

/// Writes `text`, Markdown you typed, as a message's HTML. Lines are paragraphs (lines next to
/// each other share one, split by `<br>`), and a blank line between them stays. Lines starting
/// `#`–`###`, `> `, `- `/`* `/`+ ` or `1. ` are headings, quotes and list items. Three or more
/// backticks anywhere, unless a `\` escapes the first, fence a code block, kept as typed, as in
/// Teams. `\r` is dropped. `links` says which addresses become links.
pub fn writeMarkdown(
    writer: *std.Io.Writer,
    text: []const u8,
    links: LinkPolicy,
) std.Io.Writer.Error!void {
    var output: Output = .{ .writer = writer, .links = links };
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        try output.line(line);
    }
    try output.finish();
}

/// Which link addresses `writeMarkdown` writes as links; the rest of a link is text.
pub const LinkPolicy = enum {
    /// `http` and `https` only, for `send`: a typed `javascript:` or local path stays text.
    web,
    /// Any address, for the CommonMark spec's examples, whose links are mostly local paths.
    any,
};

/// The HTML written so far, as far as the next line depends on it.
const Output = struct {
    writer: *std.Io.Writer,
    links: LinkPolicy,
    block: Block = .none,
    /// What came before the next block: nothing yet, content, or content and then a blank line,
    /// which the next block keeps.
    before: enum { nothing, content, blank } = .nothing,

    const Block = union(enum) {
        none,
        paragraph,
        quote,
        list_bulleted,
        list_numbered,
        /// A fenced code block that has held this many lines.
        code: u32,

        fn closeTags(block: Block) []const u8 {
            return switch (block) {
                .none => "",
                .paragraph => "</p>",
                .quote => "</blockquote>",
                .list_bulleted => "</ul>",
                .list_numbered => "</ol>",
                .code => "</pre>",
            };
        }
    };

    /// A typed line. As in Teams' compose box, a run of three or more backticks anywhere, unless
    /// a `\` escapes the first (`lineFenceUnescaped`), is a code fence: with a run of the same
    /// length later on the line, what's between is a code block; without one, the block runs on
    /// to a later fence (see `lineFenceOpen` for the rest of this line). Text before and after a
    /// fence becomes its own block.
    fn line(output: *Output, text: []const u8) std.Io.Writer.Error!void {
        var rest = text;
        // Each pass ends the line or consumes a fence and its partner, so it stops within it.
        while (true) {
            const rest_len_before = rest.len;
            if (output.block == .code) {
                rest = try output.lineCode(rest) orelse return;
            }
            const fence = lineFenceUnescaped(rest) orelse return output.lineText(rest);
            std.debug.assert(fence.len >= 3);
            std.debug.assert(fence.start + fence.len <= rest.len);
            const before = std.mem.trim(u8, rest[0..fence.start], " \t");
            if (before.len > 0) try output.lineText(before);
            try output.startBlock(.{ .code = 0 });
            try output.writer.writeAll("<pre>");

            const after = rest[fence.start + fence.len ..];
            const close_start = backtickRunFind(after, 0, fence.len) orelse
                return output.lineFenceOpen(after);
            std.debug.assert(close_start + fence.len <= after.len);
            try writeEscaped(output.writer, std.mem.trim(u8, after[0..close_start], " \t"));
            try output.closeBlock();
            rest = std.mem.trim(u8, after[close_start + fence.len ..], " \t");
            if (rest.len == 0) return;
            std.debug.assert(rest.len < rest_len_before);
        }
    }

    /// What follows a fence with no partner on its line: one word names the language and is
    /// dropped; anything longer is the block's first line, so typed words are never lost.
    fn lineFenceOpen(output: *Output, after: []const u8) std.Io.Writer.Error!void {
        std.debug.assert(output.block == .code);
        const rest = std.mem.trim(u8, after, " \t");
        // No space inside: empty, or one word naming the language.
        if (std.mem.indexOfAny(u8, rest, " \t") == null) return;
        try output.lineCodeWrite(rest);
    }

    /// A line with no code fence: a blank line, a heading, a quote, a list item or text.
    fn lineText(output: *Output, text: []const u8) std.Io.Writer.Error!void {
        std.debug.assert(lineFenceUnescaped(text) == null);
        if (std.mem.trim(u8, text, " \t").len == 0) {
            try output.closeBlock();
            if (output.before == .content) output.before = .blank;
            return;
        }
        if (lineTextHeadingLevel(text)) |level| {
            try output.startBlock(.none);
            try output.writer.print("<h{d}>", .{level});
            try writeInline(output.writer, text[level + 1 ..], output.links);
            try output.writer.print("</h{d}>", .{level});
            return;
        }
        if (lineTextQuoteStart(text)) |start| {
            try output.continueBlock(.quote, "<blockquote>");
            try output.writer.writeAll("<p>");
            try writeInline(output.writer, text[start..], output.links);
            try output.writer.writeAll("</p>");
            return;
        }
        if (lineTextBulletStart(text)) |start| {
            return output.lineTextItem(.list_bulleted, text[start..]);
        }
        if (lineTextNumberStart(text)) |start| {
            return output.lineTextItem(.list_numbered, text[start..]);
        }
        if (output.block == .paragraph) {
            try output.writer.writeAll("<br>");
        } else {
            try output.startBlock(.paragraph);
            try output.writer.writeAll("<p>");
        }
        try writeInline(output.writer, text, output.links);
    }

    fn lineTextItem(output: *Output, list: Block, item: []const u8) std.Io.Writer.Error!void {
        const open_tag = switch (list) {
            .list_bulleted => "<ul>",
            .list_numbered => "<ol>",
            .none, .paragraph, .quote, .code => unreachable,
        };
        try output.continueBlock(list, open_tag);
        try output.writer.writeAll("<li>");
        try writeInline(output.writer, item, output.links);
        try output.writer.writeAll("</li>");
    }

    /// A line inside a code block, written as typed, escaped. A fence on it ends the block, after
    /// the code before the fence; what follows the fence on the line is returned, or null if
    /// nothing does.
    fn lineCode(output: *Output, text: []const u8) std.Io.Writer.Error!?[]const u8 {
        std.debug.assert(output.block == .code);
        const found = lineFence(text) orelse {
            try output.lineCodeWrite(text);
            return null;
        };
        // Code typed before the fence on its line, as in `ls -la```, is the block's last line.
        const code = text[0..found.start];
        if (std.mem.trim(u8, code, " \t").len > 0) try output.lineCodeWrite(code);
        try output.closeBlock();
        const after = std.mem.trim(u8, text[found.start + found.len ..], " \t");
        if (after.len == 0) return null;
        return after;
    }

    fn lineCodeWrite(output: *Output, code: []const u8) std.Io.Writer.Error!void {
        if (output.block.code > 0) try output.writer.writeByte('\n');
        try writeEscaped(output.writer, code);
        output.block.code += 1;
    }

    /// Keeps `block` going if it's the current one; otherwise closes that and opens `block`.
    fn continueBlock(output: *Output, block: Block, open_tag: []const u8) std.Io.Writer.Error!void {
        if (std.meta.activeTag(output.block) == std.meta.activeTag(block)) return;
        try output.startBlock(block);
        try output.writer.writeAll(open_tag);
    }

    /// Closes the current block, writes a pending blank line, and makes `block` current.
    fn startBlock(output: *Output, block: Block) std.Io.Writer.Error!void {
        try output.closeBlock();
        if (output.before == .blank) try output.writer.writeAll("<p>&nbsp;</p>");
        output.before = .content;
        output.block = block;
    }

    fn closeBlock(output: *Output) std.Io.Writer.Error!void {
        try output.writer.writeAll(output.block.closeTags());
        output.block = .none;
    }

    /// Closes what the text left open, a code block without its closing fence included.
    fn finish(output: *Output) std.Io.Writer.Error!void {
        try output.closeBlock();
    }
};

/// A code fence on a line: where its run of backticks starts and how long it is.
const Fence = struct {
    start: u32,
    len: u32,
};

/// The first run of three or more backticks on a line, or null if there's none. Inside a code
/// block a `\` is code, so this one reads no escapes.
fn lineFence(text: []const u8) ?Fence {
    std.debug.assert(text.len <= std.math.maxInt(u32));
    var search_start: u32 = 0;
    while (std.mem.indexOfScalarPos(u8, text, search_start, '`')) |run_index| {
        const run_start: u32 = @intCast(run_index);
        const run_end: u32 = @intCast(
            std.mem.indexOfNonePos(u8, text, run_start, "`") orelse text.len,
        );
        // Each pass moves past a whole run, so the loop ends within `text`.
        std.debug.assert(run_end > run_start);
        std.debug.assert(run_end <= text.len);
        if (run_end - run_start >= 3) return .{ .start = run_start, .len = run_end - run_start };
        search_start = run_end;
    }
    return null;
}

/// The first fence on a line outside a code block. As in CommonMark, escapes are read first: a
/// backtick after a `\` is text, and the rest of its run counts on its own.
fn lineFenceUnescaped(text: []const u8) ?Fence {
    std.debug.assert(text.len <= std.math.maxInt(u32));
    var index: u32 = 0;
    while (index < text.len) {
        const index_before = index;
        switch (text[index]) {
            '\\' => index += escapeLen(text[index..]),
            '`' => {
                const run_end: u32 = @intCast(
                    std.mem.indexOfNonePos(u8, text, index, "`") orelse text.len,
                );
                if (run_end - index >= 3) return .{ .start = index, .len = run_end - index };
                index = run_end;
            },
            else => index += 1,
        }
        std.debug.assert(index > index_before);
    }
    return null;
}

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

/// The level of a `# `, `## ` or `### ` heading line, or null.
fn lineTextHeadingLevel(text: []const u8) ?u8 {
    std.debug.assert(text.len > 0);
    const level = std.mem.indexOfNone(u8, text, "#") orelse return null;
    if (level == 0) return null;
    if (level > 3) return null;
    if (text[level] != ' ') return null;
    return @intCast(level);
}

/// Where a quote line's text starts, after `>` and one optional space; null if it isn't one.
fn lineTextQuoteStart(text: []const u8) ?u32 {
    std.debug.assert(text.len > 0);
    if (text[0] != '>') return null;
    if (std.mem.startsWith(u8, text, "> ")) return 2;
    return 1;
}

/// Where a bullet item's text starts, after `- `, `* ` or `+ `; null if it isn't one.
fn lineTextBulletStart(text: []const u8) ?u32 {
    if (text.len < 2) return null;
    if (std.mem.indexOfScalar(u8, "-*+", text[0]) == null) return null;
    if (text[1] != ' ') return null;
    return 2;
}

/// Where a numbered item's text starts, after up to nine digits, `.` or `)`, and a space; null
/// if it isn't one.
fn lineTextNumberStart(text: []const u8) ?u32 {
    const digit_count = std.mem.indexOfNone(u8, text, "0123456789") orelse return null;
    if (digit_count == 0) return null;
    if (digit_count > 9) return null;
    if (text.len < digit_count + 2) return null;
    if (std.mem.indexOfScalar(u8, ".)", text[digit_count]) == null) return null;
    if (text[digit_count + 1] != ' ') return null;
    return @intCast(digit_count + 2);
}

/// The bytes that can start markup, so plain text runs up to the next of them.
const inline_special = "\\`[*_~";

/// Writes one line of Markdown as inline HTML: `**bold**` or `__bold__`, `_italic_` or `*italic*`,
/// `~~strike~~`, `` `code` ``, `[text](https://…)`, and `\` before punctuation for a literal.
/// Markers pair as CommonMark pairs them (`Emphasis.zig`); a marker with no partner is text.
fn writeInline(
    writer: *std.Io.Writer,
    line: []const u8,
    policy: LinkPolicy,
) std.Io.Writer.Error!void {
    std.debug.assert(std.mem.indexOfScalar(u8, line, '\n') == null);
    std.debug.assert(line.len <= std.math.maxInt(u32));
    var links_buffer: [link_count_max]Link = undefined;
    const links = linksFind(line, policy, &links_buffer);
    var emphasis: Emphasis = .{};
    emphasisFind(&emphasis, line, links);
    var state: Inline = .{
        .writer = writer,
        .line = line,
        .links = links,
        .emphasis = &emphasis,
    };
    try state.writeAll();
}

/// Reads the line's marker runs into `emphasis` and pairs them: the text of each link apart, as
/// a link can't share a pair with what's outside it, then the rest of the line.
fn emphasisFind(emphasis: *Emphasis, line: []const u8, links: []const Link) void {
    var chain: Emphasis.Chain = .{};
    var index: u32 = 0;
    for (links) |link| {
        // Runs are added in the order they start.
        std.debug.assert(link.open >= index);
        emphasisFindRuns(emphasis, &chain, line, .{ .start = index, .end = link.open });
        var text_chain: Emphasis.Chain = .{};
        const text_span: Emphasis.Span = .{ .start = link.open + 1, .end = link.close };
        emphasisFindRuns(emphasis, &text_chain, line, text_span);
        emphasis.process(text_chain);
        index = link.end;
    }
    emphasisFindRuns(emphasis, &chain, line, .{ .start = index, .end = @intCast(line.len) });
    emphasis.process(chain);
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
            '\\' => index += escapeLen(text[index..]),
            '`' => index = codeEnd(text, index),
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

/// One line on its way to inline HTML.
const Inline = struct {
    writer: *std.Io.Writer,
    line: []const u8,
    /// Where the next unwritten byte is.
    index: u32 = 0,
    /// The line's links, by where they start (see `linksFind`).
    links: []const Link,
    /// The first of `links` not yet written or passed.
    link_next: u32 = 0,
    /// The whole line's marker runs and their pairs (see `emphasisFind`).
    emphasis: *const Emphasis,
    /// The first run of `emphasis` not yet written or passed.
    run_next: u32 = 0,
    /// Where `line` starts in the whole line: past a link's `[` for its text.
    offset: u32 = 0,

    /// Writes the whole line; the pairs nest, so every tag opened is closed.
    fn writeAll(state: *Inline) std.Io.Writer.Error!void {
        while (state.index < state.line.len) {
            const index_before = state.index;
            try state.next();
            // Checked after success only: a failed write leaves the index where it was.
            std.debug.assert(state.index > index_before);
        }
    }

    /// Writes the next piece of the line: an escape, code, a link, a marker or plain text.
    fn next(state: *Inline) std.Io.Writer.Error!void {
        std.debug.assert(state.index < state.line.len);
        if (try state.nextEscape()) return;
        if (try state.nextCode()) return;
        if (try state.nextLink()) return;
        if (try state.nextMarker()) return;
        try state.nextText();
    }

    fn rest(state: *const Inline) []const u8 {
        return state.line[state.index..];
    }

    /// `\` before punctuation: the punctuation, as text.
    fn nextEscape(state: *Inline) std.Io.Writer.Error!bool {
        const text = state.rest();
        if (text[0] != '\\') return false;
        if (escapeLen(text) != 2) return false;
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
        try writeEscaped(state.writer, nextCodeTrim(text[run_len..close_start]));
        try state.writer.writeAll("</code>");
        state.index += close_start + run_len;
        return true;
    }

    /// Code with one space dropped from each end when both ends have one and it isn't all
    /// spaces, so `` `` `x` `` `` shows `` `x` ``.
    fn nextCodeTrim(code: []const u8) []const u8 {
        if (code.len < 2) return code;
        if (code[0] != ' ') return code;
        if (code[code.len - 1] != ' ') return code;
        if (std.mem.indexOfNone(u8, code, " ") == null) return code;
        return code[1 .. code.len - 1];
    }

    /// A link that `linksFind` found starting here: its text, with its own inline markup, in
    /// an `<a>` to its address.
    fn nextLink(state: *Inline) std.Io.Writer.Error!bool {
        if (state.link_next == state.links.len) return false;
        const link = state.links[state.link_next];
        // `linksFind` skips code and escapes as `next` reads them, so no link is passed over.
        std.debug.assert(link.open >= state.index);
        if (link.open != state.index) return false;
        state.link_next += 1;
        std.debug.assert(state.line[link.close] == ']');
        std.debug.assert(link.close < link.end);
        std.debug.assert(state.line[link.end - 1] == ')');

        // A link can't hold a link, so the text is read with no links.
        var text_state: Inline = .{
            .writer = state.writer,
            .line = state.line[link.open + 1 .. link.close],
            .links = &.{},
            .emphasis = state.emphasis,
            .run_next = state.run_next,
            .offset = state.offset + link.open + 1,
        };
        if (link.kept) {
            try state.writer.writeAll("<a href=\"");
            try nextLinkWriteUnescaped(state.writer, link.url(state.line));
            try state.writer.writeAll("\">");
            try text_state.writeAll();
            try state.writer.writeAll("</a>");
        } else {
            // A link `send` won't make is text; its target, as CommonMark reads it, holds no
            // markup, so a backtick there opens no code.
            try state.writer.writeAll("[");
            try text_state.writeAll();
            try writeEscaped(state.writer, state.line[link.close..link.end]);
        }
        state.index = link.end;
        std.debug.assert(state.index <= state.line.len);
        return true;
    }

    /// A marker run that `emphasisFind` read starting here: the tags it closes, its bytes no
    /// pair took, as text, then the tags it opens.
    fn nextMarker(state: *Inline) std.Io.Writer.Error!bool {
        const emphasis = state.emphasis;
        const at = state.offset + state.index;
        // Runs in a link's text, written apart, are passed over.
        while (state.run_next < emphasis.run_count) : (state.run_next += 1) {
            if (emphasis.runs[state.run_next].start >= at) break;
        }
        if (state.run_next == emphasis.run_count) return false;
        const run = &emphasis.runs[state.run_next];
        if (run.start != at) return false;
        state.run_next += 1;
        std.debug.assert(state.index + run.len <= state.line.len);
        // `offset` puts this line where `emphasisFind` read it.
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
    fn nextText(state: *Inline) std.Io.Writer.Error!void {
        const text = state.rest();
        const run_len = std.mem.indexOfAny(u8, text[1..], inline_special) orelse text.len - 1;
        try writeEscaped(state.writer, text[0 .. run_len + 1]);
        state.index += @intCast(run_len + 1);
    }
};

/// The most links found on a line; past it, the rest of the line is text. `send` takes at most
/// 16 KiB and the shortest web link, `link_shortest`, takes 13 bytes, so this finds every link
/// `send` makes in any message of web links (`commands.zig` asserts it).
pub const link_count_max = 1280;
/// The shortest web link, for the bound above.
pub const link_shortest = "[x](http://a)";
/// How deep `[` nest; past it, the rest of the line is text. CommonMark sets no limit; this
/// bounds the work.
const link_depth_max = 32;

/// A link on a line: `line[open]` is its `[`, `line[close]` its `]`, and it ends before
/// `line[end]`, just after its `)`. Its address, `\` escapes still in it, is
/// `line[url_start..url_end]`. `kept`: `send` writes it as a link; else it is text.
const Link = struct {
    open: u32,
    close: u32,
    end: u32,
    url_start: u32,
    url_end: u32,
    kept: bool,

    fn url(link: *const Link, line: []const u8) []const u8 {
        return line[link.url_start..link.url_end];
    }

    /// Whether `send` writes it as a link: it has text, and an address `policy` allows. An
    /// `<a>` with no text is a link no one can see.
    fn sendable(link: *const Link, line: []const u8, policy: LinkPolicy) bool {
        if (link.close == link.open + 1) return false;
        return switch (policy) {
            .web => linksFindAllowed(link.url(line)),
            .any => true,
        };
    }
};

comptime {
    std.debug.assert(@sizeOf(Link) == 24);
}

/// Finds the links on `line` as CommonMark's "look for link or image" step does, into
/// `buffer`, in the order they start. Brackets pair up, so link text may hold `[1]`; a code
/// span or a `\` escape binds tighter than a bracket; and a link can't hold a link, so every
/// `[` still open when a link is found is text, and a link's address is not searched. Every
/// link CommonMark finds is listed, with `kept` set if `send` writes it as a link
/// (`Link.sendable`), so that one it doesn't is written as text the same way.
fn linksFind(
    line: []const u8,
    policy: LinkPolicy,
    buffer: *[link_count_max]Link,
) []const Link {
    std.debug.assert(line.len <= std.math.maxInt(u32));
    var find: LinksFind = .{ .line = line, .policy = policy, .links = buffer };
    find.run();
    return buffer[0..find.links_count];
}

/// The state of one `linksFind` pass.
const LinksFind = struct {
    line: []const u8,
    policy: LinkPolicy,
    links: *[link_count_max]Link,
    links_count: u32 = 0,
    /// The `[` still open, outermost first.
    openers: [link_depth_max]Opener = undefined,
    openers_count: u32 = 0,
    index: u32 = 0,

    /// An open `[` and whether a link was found inside it, which makes it text.
    const Opener = struct {
        index: u32,
        holds_link: bool,
    };

    fn run(find: *LinksFind) void {
        while (find.index < find.line.len) {
            const index_before = find.index;
            switch (find.line[find.index]) {
                '\\' => find.index += escapeLen(find.line[find.index..]),
                '`' => find.index = codeEnd(find.line, find.index),
                '[' => {
                    // Past the limit, the rest of the line is text: a deeper link left unfound
                    // would let an outer `[` make a link around it.
                    if (find.openers_count == link_depth_max) return;
                    find.openers[find.openers_count] = .{
                        .index = find.index,
                        .holds_link = false,
                    };
                    find.openers_count += 1;
                    find.index += 1;
                },
                ']' => find.close(),
                else => find.index += 1,
            }
            std.debug.assert(find.index > index_before);
        }
    }

    /// A `]` at `index`: with the innermost open `[`, a link, or text.
    fn close(find: *LinksFind) void {
        const close_index = find.index;
        find.index += 1;
        // A `]` with no `[` open is text.
        if (find.openers_count == 0) return;
        find.openers_count -= 1;
        const opener = find.openers[find.openers_count];
        if (opener.holds_link) return;
        var link = linksFindAt(find.line, .{ .open = opener.index, .close = close_index }) orelse
            return;
        link.kept = link.sendable(find.line, find.policy);

        // Every `[` still open holds this link now, so none is a link; its address is not
        // searched for brackets.
        for (find.openers[0..find.openers_count]) |*outer| outer.holds_link = true;
        // Each link starts after the one before ends, so they stay in order.
        if (find.links_count > 0) {
            std.debug.assert(find.links[find.links_count - 1].end <= link.open);
        }
        find.links[find.links_count] = link;
        find.links_count += 1;
        // Full: the rest of the line is text, so no later link is found and none is missed.
        if (find.links_count == link_count_max) {
            find.index = @intCast(find.line.len);
            return;
        }
        find.index = link.end;
    }
};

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
        .url_start = url_start,
        .url_end = url_end,
        // `LinksFind.close` decides it by the link policy.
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

/// Where a link's address is in the text after its `(`, `\` escapes still in it, and how many
/// bytes it takes up to and with the `)` that closes the link.
const LinkTarget = struct {
    url_start: u32,
    url_end: u32,
    len_written: u32,
};

/// The address and optional title at the start of `text`, just after the link's `(`, as
/// CommonMark reads them: spaces or tabs; then `<…>` up to the first `>` with no `\` before
/// it (no `<` or line break inside), or a bare address with no space or control character
/// whose parentheses pair up or are escaped; then, after spaces or tabs, an optional title in
/// `"…"`, `'…'` or `(…)`, which is dropped; then spaces or tabs and `)`.
fn linksFindTarget(text: []const u8) ?LinkTarget {
    const url_start = linksFindTargetSpaces(text, 0);
    const url = if (std.mem.startsWith(u8, text[url_start..], "<"))
        linksFindTargetPointy(text, url_start) orelse return null
    else
        linksFindTargetBare(text, url_start) orelse return null;

    var index = linksFindTargetSpaces(text, url.end);
    // A title needs space before it.
    if (index > url.end) {
        if (index < text.len) {
            if (linksFindTargetTitleEnd(text, index)) |title_end| {
                index = linksFindTargetSpaces(text, title_end);
            }
        }
    }
    if (!std.mem.startsWith(u8, text[index..], ")")) return null;
    return .{ .url_start = url.url_start, .url_end = url.url_end, .len_written = index + 1 };
}

/// Where an address is in `text` (`url_start` to `url_end`), and where what follows it starts
/// (`end`, after a `>` that closes it).
const LinkTargetUrl = struct {
    url_start: u32,
    url_end: u32,
    end: u32,
};

/// An `<…>` address at `text[start]`.
fn linksFindTargetPointy(text: []const u8, start: u32) ?LinkTargetUrl {
    std.debug.assert(text[start] == '<');
    var index = start + 1;
    while (index < text.len) {
        switch (text[index]) {
            '>' => return .{ .url_start = start + 1, .url_end = index, .end = index + 1 },
            '<', '\n', '\r' => return null,
            '\\' => index += escapeLen(text[index..]),
            else => index += 1,
        }
    }
    return null;
}

/// A bare address at `text[start]`: up to a space, a control character, or a `)` that no
/// `(` before it in the address opened.
fn linksFindTargetBare(text: []const u8, start: u32) ?LinkTargetUrl {
    std.debug.assert(start <= text.len);
    if (start < text.len) std.debug.assert(text[start] != '<');
    var depth: u32 = 0;
    var index = start;
    while (index < text.len) {
        const byte = text[index];
        if (byte <= ' ') break;
        if (byte == std.ascii.control_code.del) break;
        if (byte == ')') {
            if (depth == 0) break;
            depth -= 1;
        }
        if (byte == '(') depth += 1;
        index += if (byte == '\\') escapeLen(text[index..]) else 1;
    }
    if (depth > 0) return null;
    return .{ .url_start = start, .url_end = index, .end = index };
}

/// Where the spaces and tabs from `text[start]` on end.
fn linksFindTargetSpaces(text: []const u8, start: u32) u32 {
    std.debug.assert(start <= text.len);
    const end = std.mem.indexOfNonePos(u8, text, start, " \t") orelse text.len;
    return @intCast(end);
}

/// Where a title that `text[start]` opens ends, just after its closing quote or `)`; null if
/// `text[start]` opens none or nothing closes it. A `\` escapes the closer.
fn linksFindTargetTitleEnd(text: []const u8, start: u32) ?u32 {
    std.debug.assert(start < text.len);
    const closer: u8 = switch (text[start]) {
        '"' => '"',
        '\'' => '\'',
        '(' => ')',
        else => return null,
    };
    var index = start + 1;
    while (index < text.len) {
        const byte = text[index];
        if (byte == closer) return index + 1;
        // A `(…)` title can't hold an unescaped `(`.
        if (closer == ')') {
            if (byte == '(') return null;
        }
        index += if (byte == '\\') escapeLen(text[index..]) else 1;
    }
    return null;
}

/// How many bytes a `\` at the start of `text` takes: 2 before punctuation, which it escapes,
/// else 1.
fn escapeLen(text: []const u8) u32 {
    std.debug.assert(text[0] == '\\');
    if (text.len < 2) return 1;
    if (std.ascii.isPunctuation(text[1])) return 2;
    return 1;
}

/// Writes `text` with each `\` before punctuation dropped, then as `writeEscaped` does.
fn nextLinkWriteUnescaped(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var rest = text;
    while (std.mem.indexOfScalar(u8, rest, '\\')) |index| {
        try writeEscaped(writer, rest[0..index]);
        const len = escapeLen(rest[index..]);
        // An escape writes the punctuation after it; a lone `\` is itself.
        try writeEscaped(writer, rest[index + len - 1 ..][0..1]);
        rest = rest[index + len ..];
    }
    try writeEscaped(writer, rest);
}

/// Web links only, so a typed `javascript:` or local path stays text. Something but spaces
/// must follow the scheme, since `https:// ` alone is no address.
fn linksFindAllowed(url: []const u8) bool {
    const after_scheme = if (std.ascii.startsWithIgnoreCase(url, "https://"))
        url["https://".len..]
    else if (std.ascii.startsWithIgnoreCase(url, "http://"))
        url["http://".len..]
    else
        return false;
    return std.mem.trim(u8, after_scheme, " ").len > 0;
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

fn expectInline(line: []const u8, expected_html: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeInline(&out.writer, line, .web);
    try std.testing.expectEqualStrings(expected_html, out.written());
}

/// Writes `line` as HTML, renders it back as `messages` would, and expects `shown`.
fn expectInlineRoundTrip(line: []const u8, shown: []const u8) !void {
    var html: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer html.deinit();
    try writeInline(&html.writer, line, .web);

    var back: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer back.deinit();
    try markdown.writeHtml(&back.writer, html.written());
    try std.testing.expectEqualStrings(shown, back.written());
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
        \\<a href="https://example.invalid/?a=1&amp;b=&quot;2&quot;">fake</a>
    );
    try expectInline("[fake](javascript:alert(1))", "[fake](javascript:alert(1))");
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
        \\<a href="https://z.example/a b) &lt;c&gt; \ &amp;d">x</a>
    );
    // Still web links only, and an unclosed `<` or a `>` with no `)` after it is text.
    try expectInline("[x](<javascript:alert(1)>)", "[x](&lt;javascript:alert(1)&gt;)");
    try expectInline("[x](<https://z.example)", "[x](&lt;https://z.example)");
    try expectInline("[x](<https://z.example> y)", "[x](&lt;https://z.example&gt; y)");
}

test "writeInline link escapes: odd escapes, an unescaped [ and both target forms" {
    // A `\` before a letter is itself, and so is a `\` at the end of the line.
    try expectInline("[x\\", "[x\\");
    try expectInline("[a\\qb](https://z.example)",
        \\<a href="https://z.example">a\qb</a>
    );
    // An escaped `]` or `>` leaves the link open, so it is text.
    try expectInline("[a\\](https://z.example)", "[a](https://z.example)");
    try expectInline("[x](<https://z.example\\>)", "[x](&lt;https://z.example&gt;)");
    // An unescaped `[` ends the text that started before it, as in CommonMark.
    try expectInline("[a [b](<https://z.example>)",
        \\[a <a href="https://z.example">b</a>
    );
    // As in CommonMark, a `\` escape works in a bare target too, and an `<…>` one may hold a
    // tab.
    try expectInline("[x](https://a.example/\\_b)",
        \\<a href="https://a.example/_b">x</a>
    );
    try expectInline("[x](<https://a.example/\tb>)", "<a href=\"https://a.example/\tb\">x</a>");
    // Only spaces after the scheme is no address.
    try expectInline("[x](<https:// >)", "[x](&lt;https:// &gt;)");
}

test "writeInline parses links as CommonMark does (spec 0.31.2 examples, web addresses)" {
    // Each case is the spec example of that number, with its address made a web one; titles
    // are read and dropped; link text keeps its inline markup.
    const url = "https://z.example/uri";
    const anchor_open = "<a href=\"" ++ url ++ "\">";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "[link](" ++ url ++ " \"title\")", anchor_open ++ "link</a>" }, // 482
        .{ "[link](" ++ url ++ ")", anchor_open ++ "link</a>" }, // 483
        .{ "[link](https://z.example/my uri)", "[link](https://z.example/my uri)" }, // 488
        // 489
        .{
            "[link](<https://z.example/my uri>)",
            "<a href=\"https://z.example/my uri\">link</a>",
        },
        .{ "[a](<https://z.example/b)c>)", "<a href=\"https://z.example/b)c\">a</a>" }, // 492
        .{ "[link](<https://z.example/foo\\>)", "[link](&lt;https://z.example/foo&gt;)" }, // 493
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
            "<a href=\"https://z.example/foo\\bar\">link</a>",
        },
        .{ "[link](" ++ url ++ " 'title \"and\" title')", anchor_open ++ "link</a>" }, // 509
        .{ "[link](   " ++ url ++ "  \"title\"  )", anchor_open ++ "link</a>" }, // 510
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
    // A mailto: or empty-text inner link still holds the outer brackets, as in CommonMark; and
    // brackets inside any link's target are not searched.
    try expectInline(
        "[x [y](<mailto:a@real.example>)](https://fake.example)",
        "[x [y](&lt;mailto:a@real.example&gt;)](https://fake.example)",
    );
    try expectInline(
        "[x [](https://real.example)](https://fake.example)",
        "[x [](https://real.example)](https://fake.example)",
    );
    try expectInline(
        "[mail me](<mailto:a@real.example?s=[see](https://fake.example)>)",
        "[mail me](&lt;mailto:a@real.example?s=[see](https://fake.example)&gt;)",
    );
}

test "writeInline reads a link it won't send as text, with no markup in its target" {
    // A backtick in such a link's target or title must not open code that swallows the next
    // link, as CommonMark doesn't read a target as inline text.
    try expectInline(
        "[y](<mailto:`>) [z](https://a.example) ` x",
        "[y](&lt;mailto:`&gt;) <a href=\"https://a.example\">z</a> ` x",
    );
    try expectInline(
        "[y](mailto:a \"`\") [z](https://a.example) ` x",
        "[y](mailto:a &quot;`&quot;) <a href=\"https://a.example\">z</a> ` x",
    );
    try expectInline(
        "[](https://e.example/`) [z](https://a.example) ` x",
        "[](https://e.example/`) <a href=\"https://a.example\">z</a> ` x",
    );
}

test "writeInline finds no link after a [ nested past its depth limit" {
    const deep: [link_depth_max]u8 = @splat('[');
    try expectInline(
        deep ++ "[[y](<https://real.example>)](https://fake.example)",
        deep ++ "[[y](&lt;https://real.example&gt;)](https://fake.example)",
    );
    try expectInline(
        deep ++ "[y](<https://real.example/]][a](https://fake.example)>)",
        deep ++ "[y](&lt;https://real.example/]][a](https://fake.example)&gt;)",
    );
}

test "writeInline writes links past its count limit as text" {
    const count = link_count_max + 1;
    const line = comptime build: {
        @setEvalBranchQuota(count * link_shortest.len * 4);
        var bytes: [count * link_shortest.len]u8 = undefined;
        for (0..count) |index| {
            @memcpy(bytes[index * link_shortest.len ..][0..link_shortest.len], link_shortest);
        }
        break :build bytes;
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeInline(&out.writer, &line, .web);
    try std.testing.expectEqual(link_count_max, std.mem.count(u8, out.written(), "<a href="));
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "</a>" ++ link_shortest));
}

/// HTML through `messages` and back through `send` gives the same HTML.
fn expectHtmlRoundTrip(html_in: []const u8) !void {
    var shown: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer shown.deinit();
    try markdown.writeHtml(&shown.writer, html_in);

    var html_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer html_out.deinit();
    try writeInline(&html_out.writer, shown.written(), .web);
    try std.testing.expectEqualStrings(html_in, html_out.written());
}

/// Writes `html_in` as `messages` shows it, sends that back, and expects `html_expected`.
fn expectMarkdownRoundTrip(html_in: []const u8, html_expected: []const u8) !void {
    var shown: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer shown.deinit();
    try markdown.writeHtml(&shown.writer, html_in);

    var html_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer html_out.deinit();
    try writeInline(&html_out.writer, shown.written(), .web);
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
    try expectHtmlRoundTrip("<a href=\"https://z.example/a b) &lt;c&gt; \\ &amp;d\">x</a>");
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

test "writeMarkdown writes paragraphs, line breaks and blank lines" {
    try expectMarkdown("fake one", "<p>fake one</p>");
    try expectMarkdown("fake one\r\nfake two", "<p>fake one<br>fake two</p>");
    try expectMarkdown("fake one\n\n\nfake two", "<p>fake one</p><p>&nbsp;</p><p>fake two</p>");
    try expectMarkdown("\n\nfake\n\n", "<p>fake</p>");
    try expectMarkdown("", "");
}

test "writeMarkdown writes headings, quotes and lists" {
    try expectMarkdown("## fake *one*", "<h2>fake <i>one</i></h2>");
    try expectMarkdown("#### fake", "<p>#### fake</p>");
    try expectMarkdown("> fake one\n>fake two",
        \\<blockquote><p>fake one</p><p>fake two</p></blockquote>
    );
    try expectMarkdown("- a\n* b\n1. c\n2) d",
        \\<ul><li>a</li><li>b</li></ul><ol><li>c</li><li>d</li></ol>
    );
}

test "writeMarkdown makes a code block from ``` anywhere on a line, as Teams does" {
    try expectMarkdown("```ls -la```\nfake", "<pre>ls -la</pre><p>fake</p>");
    try expectMarkdown("fake: ```ls -la``` after", "<p>fake:</p><pre>ls -la</pre><p>after</p>");
    try expectMarkdown("```zig\nfake\n```", "<pre>fake</pre>");
    try expectMarkdown("````\nfake\n````", "<pre>fake</pre>");
    try expectMarkdown("fake: ```\none\ntwo```\nafter",
        \\<p>fake:</p><pre>one
        \\two</pre><p>after</p>
    );
    try expectMarkdown("```\nfake\n``` after", "<pre>fake</pre><p>after</p>");
    try expectMarkdown("``two`` stays", "<p><code>two</code> stays</p>");
    // After an unpaired fence one word is the language; more words are code, never dropped.
    try expectMarkdown("fake ```zig\none\n```", "<p>fake</p><pre>one</pre>");
    try expectMarkdown("wrap it in ``` for a block", "<p>wrap it in</p><pre>for a block</pre>");
    // A run of another length doesn't close the block.
    try expectMarkdown("```a```` b", "<pre>a```` b</pre>");
    try expectMarkdown("```a``` mid ```b```", "<pre>a</pre><p>mid</p><pre>b</pre>");
    try expectMarkdown("```\na``` ```b```", "<pre>a</pre><pre>b</pre>");
    try expectMarkdown("``` ```", "<pre></pre>");
    // The owner's message, its lines joined by the shell: the snippet becomes a code block.
    const joined = "So cool: ```send \"Fake\" \"**hi** \\`test\\`\"```in markdown " ++
        "[link](https://example.invalid)";
    try expectMarkdown(joined, "<p>So cool:</p>" ++
        "<pre>send &quot;Fake&quot; &quot;**hi** \\`test\\`&quot;</pre>" ++
        "<p>in markdown <a href=\"https://example.invalid\">link</a></p>");
}

test "writeMarkdown reads a backslash before a backtick before it looks for a fence" {
    // CommonMark reads escapes first: an escaped backtick is text (spec 0.31.2 example 14).
    try expectMarkdown("\\`not code`", "<p>`not code`</p>");
    try expectMarkdown("see \\``` here\nnext", "<p>see ``` here<br>next</p>");
    try expectMarkdown("\\```\nfake", "<p>```<br>fake</p>");
    // Only the escaped backtick is text; three after it still fence.
    try expectMarkdown("\\````\nfake\n```", "<p>`</p><pre>fake</pre>");
    // An escaped backslash escapes nothing after it.
    try expectMarkdown("\\\\```\nfake\n```", "<p>\\</p><pre>fake</pre>");
    // Inside a code block a backslash is code, so it doesn't stop the closing fence.
    try expectMarkdown("```\nfake \\```", "<pre>fake \\</pre>");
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
        // What `send` must write for the link's start: the same address.
        const link_start_len: u32 = @intCast(html_in.buffered().len);
        try writeEscaped(&html_in, text);
        try html_in.writeAll("</a>");

        var shown_buffer: [2 * round_trip_html_buffer_size]u8 = undefined;
        var shown: std.Io.Writer = .fixed(&shown_buffer);
        try markdown.writeHtml(&shown, html_in.buffered());

        var html_out_buffer: [2 * round_trip_html_buffer_size]u8 = undefined;
        var html_out: std.Io.Writer = .fixed(&html_out_buffer);
        try writeInline(&html_out, shown.buffered(), .web);

        // The text may come back with marks for its `*`, `_` and `~`; the address may not change.
        const link_start = html_in.buffered()[0..link_start_len];
        try std.testing.expect(std.mem.startsWith(u8, html_out.buffered(), link_start));
        try std.testing.expectEqual(1, std.mem.count(u8, html_out.buffered(), "<a href="));
    }
}

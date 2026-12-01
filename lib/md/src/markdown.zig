//! Writing message HTML as Markdown for a terminal.
//!
//! Every byte from the message goes through `writeVisible`; only the writer's own line breaks,
//! spaces and markers are written raw. Wherever a byte is dropped or collapsed (`\r`, the HTML's
//! own whitespace), the text is split there and each piece is written separately, so a control
//! character can't form across the gap.

const std = @import("std");
const html = @import("html.zig");
const writeVisible = @import("text.zig").writeVisible;
const entities = @import("entities.zig");

/// Writes `content`, a message's HTML, as Markdown. Blank lines at both ends are left out, and no
/// final line break is written.
///
/// It writes twice. The first pass writes nowhere and notes, for each italic, whether a word is
/// right outside it; the second writes, with such an italic as `*`, which CommonMark reads in
/// a word, where `_` is text: `*a*b`. Both passes write the same bytes but for those markers,
/// so what the first sees around each italic is what the second writes.
pub fn writeHtml(writer: *std.Io.Writer, content: []const u8) std.Io.Writer.Error!void {
    var probe: ItalicProbe = .{};
    var probe_output: Output = .{ .writer = &probe.writer, .italics = .{ .probe = &probe } };
    // The probe's writer takes every byte.
    writeHtmlTo(&probe_output, content) catch unreachable;
    var output: Output = .{ .writer = writer, .italics = .{ .noted = &probe } };
    try writeHtmlTo(&output, content);
    // Both passes met the same italics.
    std.debug.assert(output.italic_count == probe_output.italic_count);
}

fn writeHtmlTo(output: *Output, content: []const u8) std.Io.Writer.Error!void {
    var reader: html.Reader = .{ .rest = content };
    while (reader.next()) |token| switch (token) {
        .text => |run| try output.text(run, reader.rest),
        .entity => |replacement| try output.entity(replacement, reader.rest),
        .tag => |tag| try output.tag(&tag, reader.rest),
    };
    try output.finish();
}

/// The most italic openers the first pass of `writeHtml` notes; past it, an italic is `_`, as
/// before `messages` chose. An italic open across a block's end opens again in the next
/// block, so each block of it counts. Its bit set takes 512 bytes on the stack; Teams messages
/// with more italic openers than this are rare, and the rest still show, as `_`.
const italic_count_max = 4096;

/// How `Output` writes italics: noting them in the first pass, then as noted.
const Italics = union(enum) {
    probe: *ItalicProbe,
    /// The first pass's notes, which say which italics are `*`.
    noted: *const ItalicProbe,
};

/// The first pass of `writeHtml`: a writer that keeps nothing, and which italics have a word
/// right outside them.
const ItalicProbe = struct {
    writer: std.Io.Writer = .{
        .vtable = &.{ .drain = drain, .flush = std.Io.Writer.noopFlush },
        .buffer = &.{},
    },
    stars: std.StaticBitSet(italic_count_max) = .empty,
    /// The italic whose closer was the last thing written, waiting to see the next byte.
    closer_last: ?u32 = null,
    /// The last byte written, if any.
    byte_last: ?u8 = null,

    fn drain(
        writer: *std.Io.Writer,
        data: []const []const u8,
        splat: usize,
    ) std.Io.Writer.Error!usize {
        const probe: *ItalicProbe = @fieldParentPtr("writer", writer);
        std.debug.assert(data.len > 0);
        var len: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| len += bytes.len;
        len += data[data.len - 1].len * splat;
        if (probe.closer_last) |italic| {
            if (drainFirstByte(data, splat)) |byte| {
                if (byteInWord(byte)) probe.stars.set(italic);
                probe.closer_last = null;
            }
        }
        if (drainLastByte(data, splat)) |byte| probe.byte_last = byte;
        return len;
    }

    /// The italic `italic` opens next: the last byte written is right before its opener.
    fn noteOpener(probe: *ItalicProbe, italic: u32) void {
        const byte = probe.byte_last orelse return;
        if (!byteInWord(byte)) return;
        if (italic < italic_count_max) probe.stars.set(italic);
    }

    /// The italic `italic` closed: the next byte the probe sees follows its closer.
    fn noteCloser(probe: *ItalicProbe, italic: u32) void {
        if (italic < italic_count_max) probe.closer_last = italic;
    }

    /// Whether the italic is `*`: a word is right outside it. Past the limit, it is `_`.
    fn star(probe: *const ItalicProbe, italic: u32) bool {
        if (italic < italic_count_max) return probe.stars.isSet(italic);
        return false;
    }

    fn drainLastByte(data: []const []const u8, splat: usize) ?u8 {
        std.debug.assert(data.len > 0);
        const last = data[data.len - 1];
        if (splat > 0) {
            if (last.len > 0) return last[last.len - 1];
        }
        var index = data.len - 1;
        while (index > 0) {
            index -= 1;
            const bytes = data[index];
            if (bytes.len > 0) return bytes[bytes.len - 1];
        }
        return null;
    }

    fn drainFirstByte(data: []const []const u8, splat: usize) ?u8 {
        std.debug.assert(data.len > 0);
        for (data[0 .. data.len - 1]) |bytes| {
            if (bytes.len > 0) return bytes[0];
        }
        const last = data[data.len - 1];
        if (splat == 0) return null;
        if (last.len == 0) return null;
        return last[0];
    }
};

/// Inline markup, as Markdown markers.
const Mark = enum {
    bold,
    italic,
    strike,
    code,
    link,

    /// The opening marker; for bold and strike, the closing one too. Code's markers are backtick
    /// runs and italic's `_` or `*`, written by `Output.writeMarker`.
    fn marker(mark: Mark) []const u8 {
        return switch (mark) {
            .bold => "**",
            .italic => unreachable,
            .strike => "~~",
            .code => unreachable,
            .link => "[",
        };
    }
};

/// Whether CommonMark reads `byte` as part of a word: not a space or ASCII punctuation.
fn byteInWord(byte: u8) bool {
    if (std.ascii.isWhitespace(byte)) return false;
    return !std.ascii.isPunctuation(byte);
}

/// The mark a tag opens or closes, or null for tags that aren't inline markup. Underline has
/// no Markdown form, so it stays plain.
fn tagMark(tag: *const html.Tag) ?Mark {
    for (mark_tags) |mark_tag| {
        if (tag.is(mark_tag[0])) return mark_tag[1];
    }
    return null;
}

const mark_tags = [_]struct { []const u8, Mark }{
    .{ "b", .bold },
    .{ "strong", .bold },
    .{ "i", .italic },
    .{ "em", .italic },
    .{ "s", .strike },
    .{ "strike", .strike },
    .{ "del", .strike },
    .{ "code", .code },
    .{ "a", .link },
};

/// The output so far, as far as what comes next depends on it.
const Output = struct {
    writer: *std.Io.Writer,
    /// Nothing written yet, so line breaks owed are dropped.
    at_start: bool = true,
    /// The current line holds text.
    line_has_text: bool = false,
    /// Line breaks owed before the next text: a new line, or a blank line, which holds the
    /// containers open when it was owed. A quote that opens after it doesn't prefix it, so the
    /// blank line before a quote stays outside it. After a quote ends, a blank line is owed only
    /// before text, which would else carry the quote on: a block that can't do so, such as a
    /// list item, a fence, a rule or a heading, needs only a new line, which keeps a tight list
    /// tight.
    breaks_pending: union(enum) { none, line, blank: u8, after_quote: u8 } = .none,
    /// A space owed before the next text on this line, from collapsed whitespace.
    space_pending: bool = false,
    /// The latest paragraph or div opened has held no text yet.
    block_empty: bool = false,
    /// The open marks, in the order they opened; each appears once.
    marks_open: [mark_count]Mark = undefined,
    marks_open_count: u8 = 0,
    /// The open marks whose opener is written. The others wait for text, so markup around
    /// nothing writes nothing and spaces at its edges stay outside it.
    marks_written: std.EnumSet(Mark) = .empty,
    /// How many tags of each mark opened inside an open mark of their kind, joined into it:
    /// their closing tags close nothing.
    marks_nested: std.EnumArray(Mark, u16) = .initFill(0),
    /// Bold, italic and strike closed with their opener written, innermost first, whose closers
    /// wait for what comes next: if the same mark opens again first, as in `<b>a</b><b>b</b>`,
    /// it goes on, so `**ab**` shows, not `**a****b**`, which reads back as one bold `a****b`.
    closers_pending: [mark_count]Closer = undefined,
    closers_pending_count: u8 = 0,
    /// How italics are written: noted in the first pass, then written as noted.
    italics: Italics,
    /// Italics opened so far, the open one's index among them if one is open.
    italic_count: u32 = 0,

    /// The open link's target, still entity-encoded, borrowed from the content.
    link_href: []const u8 = "",
    /// The open link's title, still entity-encoded, borrowed from the content; null if it has
    /// none.
    link_title: ?[]const u8 = null,
    /// How many backticks fence the open code: one more than its longest run, so none inside
    /// ends it early.
    code_ticks: u8 = 1,
    /// How many quotes are open; lines show at most `quote_depth_limit` of them.
    quote_depth: u8 = 0,
    /// How many lists are open; lines show at most `list_depth_limit` of them.
    list_depth: u8 = 0,
    /// The quotes and lists shown, outermost first: a line's prefix is theirs, in this order.
    containers: [container_count_max]Container = undefined,
    container_count: u8 = 0,
    /// How many digits of a number that starts its line were written last, with nothing
    /// written since; 0 for none. A `.` or `)` right after them would make a numbered item.
    line_number_digit_count: u8 = 0,
    /// How many times text or a code block was written, to tell an empty quote.
    text_count: u32 = 0,
    /// The open heading, if any, and how it is written.
    heading: Heading = .none,
    /// The list that just closed, with nothing written since: a list of its kind opening at its
    /// depth takes the other marker.
    list_closed: ?ListClosed = null,
    /// Inside `<pre>`: text is written as it is, line by line, inside a fence.
    code_block: ?CodeBlock = null,

    const CodeBlock = struct {
        /// How many backticks fence it: more than any run inside it.
        fence_ticks: u8,
        /// The current line holds code.
        line_has_text: bool = false,
        /// No text yet, so a newline right after `<pre>` is dropped, as in HTML.
        empty: bool = true,
    };

    const Heading = union(enum) {
        none,
        /// A `#` heading of this level whose line hasn't started: its marks are owed.
        atx_starting: u3,
        /// A `#` heading whose marks are written.
        atx,
        /// An h1 or h2 that holds a line break, written underlined.
        setext: Setext,
    };

    const Setext = struct {
        level: u3,
        /// `text_count` when it opened, to tell if it wrote any text.
        text_count: u32,
    };

    const Container = union(enum) {
        /// A quote, and `text_count` when it opened, to tell if it wrote any text.
        quote: u32,
        list: List,
    };

    const ListClosed = struct {
        depth: u8,
        kind: std.meta.Tag(ListKind),
        marker_other: bool,
    };

    /// A bullet list, or an ordered one and its first number.
    const ListKind = union(enum) {
        bullet,
        ordered: u32,
    };

    const List = struct {
        kind: ListKind,
        /// Its marker is `*` or `)`, not `-` or `.`, to part it from a list just before.
        marker_other: bool = false,
        item_count: u16 = 0,
        /// The next line starts an item, so it gets the item's marker.
        item_starting: bool = false,
        /// An item's first block was a paragraph, as `send` writes a loose list's items: a
        /// blank line goes before each later item, which CommonMark reads as loose.
        loose: bool = false,

        /// How wide this list's marker is for its current item: `- ` or `12. `.
        fn markerWidth(list: *const List) u8 {
            if (list.kind == .bullet) return 2;
            // A number of at most 10 digits.
            const digit_count: u8 = @intCast(std.fmt.count("{d}", .{list.number()}));
            return digit_count + 2;
        }

        /// The current item's number: the start, then one more for each item.
        /// Past nine digits a number is no list number, so the items after go on from the
        /// item count: CommonMark reads only the first item's number.
        fn number(list: *const List) u64 {
            const start = switch (list.kind) {
                .ordered => |start| start,
                // Only an ordered list has numbers.
                .bullet => unreachable,
            };
            if (list.item_count == 0) return start;
            const counted = @as(u64, start) + list.item_count - 1;
            if (counted > list_number_max) return list.item_count;
            return counted;
        }
    };

    /// What is around a word: `next`, what the output holds right after it (see `textNext`);
    /// and `escape_index`, a byte to escape so the word starts no block: a line's first block
    /// marker, or the `.` or `)` after a number that starts the line (`textEscapeLineStart`).
    const TextAround = struct {
        next: Neighbour,
        /// What the output holds right before the word.
        previous: Neighbour,
        escape_index: ?u32 = null,
    };

    const mark_count = std.enums.values(Mark).len;

    const Side = enum { opening, closing };

    /// A closer waiting in `closers_pending`, and whether a space from inside the mark was owed
    /// when it closed: the mark may go on over that space, but not over one after it.
    const Closer = struct {
        mark: Mark,
        space_pending: bool,
    };

    /// HTML text: runs of whitespace collapse to one space, and `\r` goes with them. A word that
    /// starts a line and would read as a Markdown block marker gets a `\` (see
    /// `textEscapeLineStart`).
    /// `after` is the HTML after the text.
    fn text(output: *Output, run: []const u8, after: []const u8) std.Io.Writer.Error!void {
        std.debug.assert(run.len > 0);
        if (output.code_block != null) return output.textCode(run);
        try output.textRun(run, textNext(after));
    }

    /// Writes `run` word by word, its whitespace as spaces; `next_last` is what follows its
    /// last word, if no whitespace does.
    fn textRun(output: *Output, run: []const u8, next_last: Neighbour) std.Io.Writer.Error!void {
        std.debug.assert(run.len > 0);
        if (std.mem.indexOfScalar(u8, html.whitespace, run[0]) != null) output.space_pending = true;
        var words = std.mem.tokenizeAny(u8, run, html.whitespace);
        while (words.next()) |word| {
            const starts_line = output.startsLine();
            const digit_count_before = output.lineNumberBefore(starts_line);
            const escape_index = textEscapeLineStart(word, digit_count_before);
            const previous = output.textPrevious(starts_line);
            try output.flush();
            // A word followed by whitespace owes a space.
            const space_after = words.index < run.len;
            const next: Neighbour = if (space_after) .space else next_last;
            try output.textWord(word, .{
                .next = next,
                .previous = previous,
                .escape_index = escape_index,
            });
            output.wroteText();
            output.space_pending = space_after;
            // A number that starts the line, with its `.` or `)` to come after a tag.
            if (!space_after) {
                output.line_number_digit_count = textRunNumberDigitCount(digit_count_before, word);
            }
        }
    }

    /// Writes a word with a `\` before each byte that CommonMark would read as markup there
    /// (`textEscapes`). Each split falls before an ASCII byte, so no control character forms
    /// across it.
    fn textWord(output: *Output, word: []const u8, around: TextAround) std.Io.Writer.Error!void {
        std.debug.assert(word.len <= std.math.maxInt(u32));
        var start: u32 = 0;
        var index: u32 = 0;
        while (index < word.len) : (index += 1) {
            const marker = if (around.escape_index) |escape_index| escape_index == index else false;
            const escapes = if (marker) true else output.textEscapes(word, index, around);
            if (escapes) {
                try writeVisible(output.writer, word[start..index]);
                try output.writer.writeByte('\\');
                start = index;
            }
        }
        try writeVisible(output.writer, word[start..]);
    }

    /// Whether `word[index]` needs a `\` to read as text. Inside a link, each byte of
    /// `link_text_escapes` does, so the text can't end the link early, fake another one or hide
    /// the real target. Anywhere, a byte does that would open or close emphasis, code, a link or
    /// image, an autolink or tag, or a reference, or escape what follows it. Inside code, none.
    fn textEscapes(
        output: *const Output,
        word: []const u8,
        index: u32,
        around: TextAround,
    ) bool {
        std.debug.assert(index < word.len);
        const byte = word[index];
        if (byte >= 0x80) return false;
        if (output.markIndex(.code) != null) return false;
        if (output.markIndex(.link) != null) {
            if (std.mem.indexOfScalar(u8, link_text_escapes, byte) != null) return true;
        }
        const before: Neighbour = if (index > 0) .{ .byte = word[index - 1] } else around.previous;
        const after: Neighbour = if (index + 1 < word.len)
            .{ .byte = word[index + 1] }
        else
            around.next;
        return switch (byte) {
            '*', '`', '[' => true,
            '_' => textEscapesUnderscore(before, after),
            // Before a space, `<` opens nothing.
            '<' => after != .space,
            '\\' => textEscapesBackslash(after),
            '&' => textEscapesReference(word[index..], around.next),
            '~' => textEscapesTilde(before, after),
            // Before a link's `[`, or markup that could be one.
            '!' => if (after == .unknown) true else after.is('['),
            '#' => output.textEscapesHash(word, index),
            else => false,
        };
    }

    /// A heading's word of only `#` could close it.
    fn textEscapesHash(output: *const Output, word: []const u8, index: u32) bool {
        if (output.heading == .none) return false;
        if (index > 0) return false;
        return std.mem.indexOfNone(u8, word, "#") == null;
    }

    /// Brackets and `)` end or start a link; a backtick opens a code span and `<` raw HTML,
    /// either of which can swallow the link's real target; `\` could cancel any of them.
    const link_text_escapes = "[])\\`<";

    comptime {
        // `textWord` splits before these bytes; ASCII ones never cut a character in two.
        for (link_text_escapes) |byte| std.debug.assert(byte < 0x80);
    }

    /// A decoded entity. `&nbsp;` counts as whitespace; the rest are text. `after` is the HTML
    /// after it.
    fn entity(
        output: *Output,
        replacement: []const u8,
        after: []const u8,
    ) std.Io.Writer.Error!void {
        if (output.code_block != null) {
            try output.writer.writeAll(replacement);
            output.wroteCode();
            return;
        }
        if (std.mem.eql(u8, replacement, " ")) {
            output.space_pending = true;
            return;
        }
        // Asked before `flush`, which writes the line's prefix. `&gt;` starting a line would read
        // as a quote.
        const starts_line = output.startsLine();
        const previous = output.textPrevious(starts_line);
        const digit_count_before = output.lineNumberBefore(starts_line);
        const escape_index = textEscapeLineStart(replacement, digit_count_before);
        try output.flush();
        // Escaped as typed text is.
        try output.textWord(replacement, .{
            .next = textNext(after),
            .previous = previous,
            .escape_index = escape_index,
        });
        output.wroteText();
    }

    /// What the output holds before the next text, asked before `flush`: a space at a line's
    /// start or after a space owed; else markup or text, not known here.
    fn textPrevious(output: *const Output, starts_line: bool) Neighbour {
        if (starts_line) return .space;
        if (output.space_pending) return .space;
        return .unknown;
    }

    /// The next text starts its line, with only the line's prefix before it: no text and no
    /// marker that `flush` would write. A mark already written, as one open across a line
    /// break or a link's `[`, writes nothing more.
    fn startsLine(output: *const Output) bool {
        if (output.line_has_text) return false;
        // Waiting closers go on the line before (`flush` writes them first).
        for (output.marks_open[0..output.marks_open_count]) |mark| {
            if (!output.marks_written.contains(mark)) return false;
        }
        return true;
    }

    /// A line of only the containers' markers, for a quote or item that holds nothing.
    fn writeMarkersLine(output: *Output) std.Io.Writer.Error!void {
        try output.flushSpacing();
        output.wroteText();
        try output.endLine();
    }

    /// The digits of a number that starts the line, which text written now would follow with
    /// nothing between: 0 at a line's start; null if there is no such number, or a space, a
    /// marker or a link's end comes first.
    fn lineNumberBefore(output: *const Output, starts_line: bool) ?u8 {
        std.debug.assert(output.line_number_digit_count <= list_number_digits_max);
        if (starts_line) {
            // A line's end clears the number before the next line starts.
            std.debug.assert(output.line_number_digit_count == 0);
            return 0;
        }
        if (output.line_number_digit_count == 0) return null;
        // The number is on this line: a line's end clears it.
        std.debug.assert(output.line_has_text);
        if (output.space_pending) return null;
        if (output.closers_pending_count > 0) return null;
        for (output.marks_open[0..output.marks_open_count]) |mark| {
            if (!output.marks_written.contains(mark)) return null;
        }
        return output.line_number_digit_count;
    }

    fn wroteText(output: *Output) void {
        output.line_number_digit_count = 0;
        output.text_count +|= 1;
        output.list_closed = null;
        output.line_has_text = true;
        output.block_empty = false;
    }

    /// `after` is the HTML after the tag.
    fn tag(
        output: *Output,
        html_tag: *const html.Tag,
        after: []const u8,
    ) std.Io.Writer.Error!void {
        if (output.code_block != null) {
            // Inside a code block only its end and line breaks count; markup is dropped.
            if (html_tag.is("pre")) {
                if (html_tag.closing) return output.closeCodeBlock();
                return;
            }
            if (html_tag.is("br")) return output.codeNewline();
            return;
        }
        if (tagMark(html_tag)) |mark| {
            if (html_tag.closing) return output.tagMarkClose(mark);
            // No code span may overlap a link: code open around it would hide the link's real
            // `](href)`, or close inside it with a raw backtick.
            // A second link closes the first, as in a browser, which gives the text after it to
            // the new link.
            if (mark == .link) {
                try output.closeMark(.code);
                try output.closeMark(.link);
            }
            return output.tagMarkOpen(html_tag, mark, after);
        }
        if (html_tag.closing) return output.tagClose(html_tag);
        return output.tagOpen(html_tag, after);
    }

    /// `after` is the HTML after the tag.
    fn tagOpen(
        output: *Output,
        html_tag: *const html.Tag,
        after: []const u8,
    ) std.Io.Writer.Error!void {
        if (html_tag.is("pre")) {
            // Inside a link, a code block is plain escaped text: its fence could end early and
            // turn the link's `](href)` into a fence's info string.
            if (output.markIndex(.link) != null) return;
            return output.tagOpenCodeBlock(after);
        }
        if (html_tag.is("br")) return output.tagOpenLineBreak();
        if (html_tag.is("hr")) return output.tagOpenRule();
        if (html_tag.is("img")) return output.tagOpenImage(html_tag);
        if (headingLevel(html_tag)) |level| {
            try output.endLine();
            output.afterQuoteLine();
            output.heading = output.tagOpenHeading(level, after);
            output.tagOpenHeadingSpacing();
            return;
        }
        if (html_tag.is("blockquote")) return output.tagOpenQuote();
        if (html_tag.is("ul")) return output.tagOpenList(.bullet);
        if (html_tag.is("ol")) {
            return output.tagOpenList(.{ .ordered = tagOpenListStart(html_tag) });
        }
        if (html_tag.is("li")) return output.tagOpenItem();
        if (html_tag.is("p")) return output.tagOpenBlock();
        if (html_tag.is("div")) return output.tagOpenBlock();
    }

    fn tagClose(output: *Output, html_tag: *const html.Tag) std.Io.Writer.Error!void {
        if (headingLevel(html_tag) != null) {
            const heading = output.heading;
            output.heading = .none;
            try output.endLine();
            switch (heading) {
                .none, .atx => {},
                // An empty heading shows its `#` marks alone, with no space after them.
                .atx_starting => |level| {
                    try output.flushSpacing();
                    try output.writer.splatByteAll('#', level);
                    output.wroteText();
                    try output.endLine();
                },
                .setext => |setext| {
                    std.debug.assert(setext.level >= 1);
                    std.debug.assert(setext.level <= 2);
                    try output.flushSpacing();
                    if (setext.text_count == output.text_count) {
                        // With no text, an underline would be text or a rule: `#` marks.
                        try output.writer.splatByteAll('#', setext.level);
                    } else {
                        try output.writer.writeAll(if (setext.level == 1) "===" else "---");
                    }
                    output.wroteText();
                    try output.endLine();
                },
            }
            return;
        }
        if (html_tag.is("blockquote")) return output.tagCloseQuote();
        if (html_tag.is("ul")) return output.tagCloseList();
        if (html_tag.is("ol")) return output.tagCloseList();
        if (html_tag.is("li")) {
            // An item that held nothing shows its marker, as Teams shows its bullet.
            if (output.listInner()) |list| {
                if (list.item_starting) try output.writeMarkersLine();
            }
            return output.endLine();
        }
        if (html_tag.is("p")) return output.tagCloseBlock();
        if (html_tag.is("div")) return output.tagCloseBlock();
    }

    /// `p` and `div` start a line. A paragraph that starts a list item makes its list loose.
    fn tagOpenBlock(output: *Output) std.Io.Writer.Error!void {
        if (output.container_count > 0) {
            switch (output.containers[output.container_count - 1]) {
                .list => |*list| if (list.item_starting) {
                    list.loose = true;
                },
                .quote => {},
            }
        }
        output.block_empty = true;
        try output.endLine();
    }

    /// A block that held no text, like `<p>&nbsp;</p>`, is a blank line.
    fn tagCloseBlock(output: *Output) std.Io.Writer.Error!void {
        if (output.block_empty) {
            output.block_empty = false;
            return output.blankLine();
        }
        try output.endLine();
    }

    fn tagMarkOpen(output: *Output, html_tag: *const html.Tag, mark: Mark, after: []const u8) void {
        // `tag` closes an open link before a new one opens.
        if (mark == .link) std.debug.assert(output.markIndex(.link) == null);
        if (output.markIndex(mark) != null) {
            // Joined into the open one; its close is ignored too.
            output.marks_nested.getPtr(mark).* +|= 1;
            return;
        }
        // Inside a link, code is written as escaped text with no span: a span can end early
        // (a run as long as the capped fence (16), a look-alike `</codex>`), and what follows
        // it would be unescaped, free to fake the link's target.
        if (mark == .code) {
            if (output.markIndex(.link) != null) return;
        }
        // `tag` closes code before a link opens, so no code span overlaps a link.
        if (mark == .link) std.debug.assert(output.markIndex(.code) == null);
        const goes_on = output.tagMarkOpenGoesOn(mark);
        if (goes_on) {
            // Its opener is written and its closer never will be.
            std.debug.assert(!output.marks_written.contains(mark));
            output.closers_pending_count -= 1;
            output.marks_written.insert(mark);
        }
        std.debug.assert(output.marks_open_count < mark_count);
        output.marks_open[output.marks_open_count] = mark;
        output.marks_open_count += 1;
        if (goes_on) return;
        switch (mark) {
            .link => {
                output.link_href = html_tag.attribute("href") orelse "";
                output.link_title = html_tag.attribute("title");
            },
            .code => output.code_ticks = codeTicks(after, "</code"),
            .bold, .italic, .strike => {},
        }
    }

    /// Whether `mark` goes on instead of opening: its closer is the outermost waiting, no mark
    /// opened since, so the markers can't cross, and no space came between the two marks.
    fn tagMarkOpenGoesOn(output: *const Output, mark: Mark) bool {
        std.debug.assert(output.markIndex(mark) == null);
        if (output.closers_pending_count == 0) return false;
        const closer = output.closers_pending[output.closers_pending_count - 1];
        std.debug.assert(closer.mark != .code);
        std.debug.assert(closer.mark != .link);
        if (closer.mark != mark) return false;
        if (output.space_pending) {
            if (!closer.space_pending) return false;
        }
        // A line break owed since (`tagOpenLineBreak` keeps marks open across one) parts them:
        // the closer stays on the line before.
        if (output.breaks_pending != .none) return false;
        for (output.marks_open[0..output.marks_open_count]) |open| {
            if (!output.marks_written.contains(open)) return false;
        }
        return true;
    }

    /// A mark's closing tag: of one nested in an open mark of its kind, nothing.
    fn tagMarkClose(output: *Output, mark: Mark) std.Io.Writer.Error!void {
        const nested = output.marks_nested.getPtr(mark);
        if (nested.* > 0) {
            // A tag is counted as nested only while its kind is open.
            std.debug.assert(output.markIndex(mark) != null);
            nested.* -= 1;
            return;
        }
        try output.closeMark(mark);
    }

    fn closeMark(output: *Output, mark: Mark) std.Io.Writer.Error!void {
        // Closed for good, as `finish` or a new link does: any nested in it close with it.
        output.marks_nested.set(mark, 0);
        const index = output.markIndex(mark) orelse {
            // Only open marks are ever written.
            std.debug.assert(!output.marks_written.contains(mark));
            return;
        };
        const open = output.marks_open[0..output.marks_open_count];
        std.mem.copyForwards(Mark, open[index..], open[index + 1 ..]);
        output.marks_open_count -= 1;

        if (!output.marks_written.contains(mark)) return;
        output.marks_written.remove(mark);
        switch (mark) {
            // It was the innermost open mark: its closer may wait.
            .bold, .italic, .strike => if (index == output.marks_open_count) {
                std.debug.assert(output.closers_pending_count < mark_count);
                output.closers_pending[output.closers_pending_count] = .{
                    .mark = mark,
                    .space_pending = output.space_pending,
                };
                output.closers_pending_count += 1;
                return;
            },
            .code, .link => {},
        }
        try output.writeClosers();
        try output.closeMarkInner(index);
        if (mark != .link) return output.writeMarker(mark, .closing);
        // The link's end parts any number before it from what follows.
        output.line_number_digit_count = 0;
        try output.writer.writeAll("](<");
        try output.closeMarkLinkTarget();
        try output.writer.writeAll(">");
        if (output.link_title) |title| {
            try output.writer.writeAll(" \"");
            var reader: html.Reader = .{ .rest = title };
            while (reader.nextInValue()) |token| switch (token) {
                .text => |run| try closeMarkLinkTitleRun(output.writer, run),
                .entity => |replacement| try closeMarkLinkTitleRun(output.writer, replacement),
            };
            try output.writer.writeAll("\"");
        }
        try output.writer.writeAll(")");
    }

    /// Closes the written marks that opened inside a mark closing early, from `marks_open[index]`
    /// on, innermost first, so markers don't cross, as in `<b><i>a</b>c</i>`; they reopen with
    /// the next text, as after a line end. A link stays open: its text can't be split.
    fn closeMarkInner(output: *Output, index: u8) std.Io.Writer.Error!void {
        std.debug.assert(index <= output.marks_open_count);
        var inner = output.marks_open_count;
        while (inner > index) {
            inner -= 1;
            const mark = output.marks_open[inner];
            if (mark == .link) return;
            if (!output.marks_written.contains(mark)) continue;
            try output.writeMarker(mark, .closing);
            output.marks_written.remove(mark);
        }
    }

    /// The link's target, decoded, inside `<…>`. There CommonMark reads `<`, `>`, `\`, `&`
    /// (entity references) and line breaks, so those get a `\` or, for tab, CR and LF, are
    /// dropped, as browsers drop them. Nothing in the target can then end it early, change it,
    /// or make the link invalid; an invalid link would let a typed `[text]: …` line elsewhere
    /// supply a fake target.
    fn closeMarkLinkTarget(output: *Output) std.Io.Writer.Error!void {
        var reader: html.Reader = .{ .rest = output.link_href };
        while (reader.nextInValue()) |token| switch (token) {
            .text => |run| try closeMarkLinkTargetRun(output.writer, run),
            .entity => |replacement| try closeMarkLinkTargetRun(output.writer, replacement),
        };
    }

    /// Where `mark` is in `marks_open`, or null if it isn't open.
    fn markIndex(output: *const Output, mark: Mark) ?u8 {
        const open = output.marks_open[0..output.marks_open_count];
        const index = std.mem.indexOfScalar(Mark, open, mark) orelse return null;
        return @intCast(index);
    }

    /// Ends the current line if it holds text. Written marks close here, newest first, and
    /// reopen with the next text, since Markdown markup doesn't span blocks; marks a line break
    /// left open (`tagOpenLineBreak`) close at the end of the line before. A link stays open.
    fn endLine(output: *Output) std.Io.Writer.Error!void {
        try output.writeClosers();
        var index = output.marks_open_count;
        while (index > 0) {
            index -= 1;
            const mark = output.marks_open[index];
            if (mark == .link) continue;
            if (!output.marks_written.contains(mark)) continue;
            try output.writeMarker(mark, .closing);
            output.marks_written.remove(mark);
        }
        if (!output.line_has_text) return;
        // A blank line already owed stays owed.
        if (output.breaks_pending == .none) output.breaks_pending = .line;
        output.line_has_text = false;
        output.line_number_digit_count = 0;
        output.space_pending = false;
    }

    /// Quotes start on their own line and end with a blank one, since Markdown would otherwise
    /// carry the quote on into the next line.
    fn tagOpenQuote(output: *Output) std.Io.Writer.Error!void {
        try output.endLine();
        output.quote_depth +|= 1;
        if (output.quote_depth <= quote_depth_limit) {
            output.containerPush(.{ .quote = output.text_count });
        }
    }

    fn tagCloseQuote(output: *Output) std.Io.Writer.Error!void {
        try output.endLine();
        if (output.quote_depth == 0) return;
        if (output.quote_depth <= quote_depth_limit) {
            // A quote that wrote nothing shows its `>`, as Teams shows its bar.
            std.debug.assert(output.container_count > 0);
            const top = output.containers[output.container_count - 1];
            if (top == .quote) {
                if (top.quote == output.text_count) try output.writeMarkersLine();
            }
            output.containerPop(.quote);
        }
        output.quote_depth -= 1;
        output.breaks_pending = .{ .after_quote = output.container_count };
        output.space_pending = false;
    }

    /// The block opening now can't carry a quote that just ended on, so a new line is enough.
    fn afterQuoteLine(output: *Output) void {
        switch (output.breaks_pending) {
            .after_quote => output.breaks_pending = .line,
            .none, .line, .blank => {},
        }
    }

    /// A list item starts on the next line, which can't carry a quote on either.
    fn itemStarting(output: *const Output) bool {
        for (output.containers[0..output.container_count]) |container| switch (container) {
            .list => |list| if (list.item_starting) return true,
            .quote => {},
        };
        return false;
    }

    fn containerPush(output: *Output, container: Container) void {
        std.debug.assert(output.container_count < container_count_max);
        output.containers[output.container_count] = container;
        output.container_count += 1;
    }

    /// Takes the innermost container of `kind` out: the last one opened, unless the HTML closes
    /// tags out of order.
    fn containerPop(output: *Output, kind: std.meta.Tag(Container)) void {
        var index = output.container_count;
        while (index > 0) {
            index -= 1;
            if (output.containers[index] != kind) continue;
            const shown = output.containers[0..output.container_count];
            std.mem.copyForwards(Container, shown[index..], shown[index + 1 ..]);
            output.container_count -= 1;
            return;
        }
        // Each container kept was pushed when its tag opened.
        unreachable;
    }

    /// The innermost list shown, or null if none is.
    fn listInner(output: *Output) ?*List {
        var index = output.container_count;
        while (index > 0) {
            index -= 1;
            switch (output.containers[index]) {
                .list => |*list| return list,
                .quote => {},
            }
        }
        return null;
    }

    /// An emoji is its `alt` text, which holds the emoji itself; any other image is `[image]`.
    fn tagOpenImage(output: *Output, html_tag: *const html.Tag) std.Io.Writer.Error!void {
        const item_type = html_tag.attribute("itemtype") orelse "";
        if (std.mem.endsWith(u8, item_type, "/Emoji")) {
            const alt = html_tag.attribute("alt") orelse "";
            // As text is, so it is escaped as text is: inside a link too, and at a line's start.
            // What follows each piece of it is not known here.
            var reader: html.Reader = .{ .rest = alt };
            while (reader.nextInValue()) |token| switch (token) {
                .text => |run| try output.textRun(run, .unknown),
                .entity => |replacement| try output.textRun(replacement, .unknown),
            };
            return;
        }
        const previous = output.textPrevious(output.startsLine());
        try output.flush();
        // Through `textWord`, so inside a link its brackets can't make a nested link.
        try output.textWord("[image]", .{ .next = .unknown, .previous = previous });
        output.wroteText();
    }

    /// A code block starts on its own line with a fence; its text follows on the next.
    /// `after` is the HTML after the `<pre>`.
    fn tagOpenCodeBlock(output: *Output, after: []const u8) std.Io.Writer.Error!void {
        // `tagOpen` writes a `<pre>` inside a link as text, so no fence opens inside one.
        std.debug.assert(output.markIndex(.link) == null);
        try output.endLine();
        output.afterQuoteLine();
        try output.flush();
        // A fence is at least three backticks, and longer than any run inside it.
        const fence_ticks = @max(3, codeTicks(after, "</pre"));
        try output.writer.splatByteAll('`', fence_ticks);
        try output.writer.writeByte('\n');
        try output.writeLinePrefix();
        output.code_block = .{ .fence_ticks = fence_ticks };
        // A code block, even an empty one, shows in its quote.
        output.text_count +|= 1;
    }

    fn closeCodeBlock(output: *Output) std.Io.Writer.Error!void {
        if (output.code_block.?.line_has_text) {
            try output.writer.writeByte('\n');
            try output.writeLinePrefix();
        }
        try output.writer.splatByteAll('`', output.code_block.?.fence_ticks);
        output.code_block = null;
        output.line_has_text = true;
        try output.endLine();
    }

    /// Code keeps its spaces and line breaks. `\r` is dropped, splitting the text there.
    fn textCode(output: *Output, run: []const u8) std.Io.Writer.Error!void {
        var rest = run;
        while (rest.len > 0) {
            const end = std.mem.indexOfAny(u8, rest, "\r\n") orelse rest.len;
            if (end > 0) {
                try writeVisible(output.writer, rest[0..end]);
                output.wroteCode();
            }
            if (end == rest.len) return;
            if (rest[end] == '\n') try output.codeNewline();
            rest = rest[end + 1 ..];
        }
    }

    fn codeNewline(output: *Output) std.Io.Writer.Error!void {
        if (output.code_block.?.empty) {
            output.code_block.?.empty = false;
            return;
        }
        try output.writer.writeByte('\n');
        try output.writeLinePrefix();
        output.code_block.?.line_has_text = false;
    }

    fn wroteCode(output: *Output) void {
        output.code_block.?.line_has_text = true;
        output.code_block.?.empty = false;
    }

    /// Lists start on their own line; the outermost ends with a blank line, since Markdown
    /// would otherwise carry its last item on into the next line.
    /// A list right after one of the same kind at its depth, with nothing written between,
    /// takes the other marker, so CommonMark reads two lists, not one. An outer item that is
    /// starting keeps its marker for the list's first line; an item that held nothing leaves
    /// no marker, as its list is gone when the next line starts.
    fn tagOpenList(output: *Output, kind: ListKind) std.Io.Writer.Error!void {
        try output.endLine();
        const marker_other = output.tagOpenListMarkerOther(kind);
        output.list_closed = null;
        output.list_depth +|= 1;
        if (output.list_depth <= list_depth_limit) output.containerPush(.{ .list = .{
            .kind = kind,
            .marker_other = marker_other,
        } });
    }

    /// How a heading of `level` is written: underlined if it is an h1 or h2 that holds a line
    /// break, which a `#` heading can't; else with `#` marks. `after` is the HTML after its tag.
    fn tagOpenHeading(output: *const Output, level: u3, after: []const u8) Heading {
        std.debug.assert(level >= 1);
        std.debug.assert(level <= 6);
        if (level <= 2) {
            const end_tag = if (level == 1) "</h1" else "</h2";
            const heading_end = std.ascii.findIgnoreCase(after, end_tag) orelse after.len;
            if (std.ascii.findIgnoreCase(after[0..heading_end], "<br") != null) {
                return .{ .setext = .{ .level = level, .text_count = output.text_count } };
            }
        }
        return .{ .atx_starting = level };
    }

    /// An underlined heading's text would join the text above it, so a blank line comes
    /// first, unless nothing is above it, or a link is open, whose text a blank line would end.
    fn tagOpenHeadingSpacing(output: *Output) void {
        if (output.heading != .setext) return;
        if (output.at_start) return;
        if (output.itemStarting()) return;
        if (output.markIndex(.link) != null) return;
        output.blankLine();
    }

    /// Whether a list opening now takes the other marker: one of its kind just closed at its
    /// depth.
    fn tagOpenListMarkerOther(output: *const Output, kind: ListKind) bool {
        const closed = output.list_closed orelse return false;
        if (closed.depth != output.list_depth) return false;
        if (closed.kind != kind) return false;
        return !closed.marker_other;
    }

    fn tagCloseList(output: *Output) std.Io.Writer.Error!void {
        try output.endLine();
        if (output.list_depth == 0) return;
        if (output.list_depth <= list_depth_limit) {
            const list = output.listInner().?.*;
            output.containerPop(.list);
            output.list_closed = .{
                .depth = output.list_depth - 1,
                .kind = list.kind,
                .marker_other = list.marker_other,
            };
        }
        output.list_depth -= 1;
        if (output.list_depth == 0) output.blankLine();
    }

    fn tagOpenItem(output: *Output) std.Io.Writer.Error!void {
        try output.endLine();
        const list = output.listInner() orelse return;
        if (list.loose) {
            if (list.item_count > 0) output.blankLine();
        }
        list.item_count +|= 1;
        list.item_starting = true;
    }

    /// Writes the start of a line: for each container shown, in nesting order, `> ` for a quote,
    /// and for a list its item's marker on the item's first line, else its indent; then a
    /// heading's `#` marks.
    fn writeLinePrefix(output: *Output) std.Io.Writer.Error!void {
        for (output.containers[0..output.container_count]) |*container| switch (container.*) {
            .quote => try output.writer.writeAll("> "),
            .list => |*list| try output.writeLinePrefixList(list),
        };
        switch (output.heading) {
            .atx_starting => |level| {
                std.debug.assert(level >= 1);
                try output.writer.splatByteAll('#', level);
                try output.writer.writeByte(' ');
                output.heading = .atx;
            },
            .none, .atx, .setext => {},
        }
    }

    /// Writes a blank line's prefix: the containers among the first `count` shown, up to the
    /// innermost quote, which is a bare `>`; nothing if no quote is among them.
    fn writeBlankLinePrefix(output: *Output, count: u8) std.Io.Writer.Error!void {
        std.debug.assert(count <= container_count_max);
        const shown = output.containers[0..@min(count, output.container_count)];
        var quote_end: u8 = 0;
        for (shown, 1..) |container, end| {
            if (container == .quote) quote_end = @intCast(end);
        }
        if (quote_end == 0) return;
        const quote_last = quote_end - 1;
        for (shown[0..quote_last]) |*container| switch (container.*) {
            .quote => try output.writer.writeAll("> "),
            .list => |*list| try output.writer.splatByteAll(' ', list.markerWidth()),
        };
        try output.writer.writeByte('>');
    }

    /// A list's part of a line's prefix: its item's marker on the item's first line, else its
    /// indent.
    fn writeLinePrefixList(output: *Output, list: *List) std.Io.Writer.Error!void {
        if (!list.item_starting) return output.writer.splatByteAll(' ', list.markerWidth());
        list.item_starting = false;
        if (list.kind == .ordered) {
            const delimiter: u8 = if (list.marker_other) ')' else '.';
            return output.writer.print("{d}{c} ", .{ list.number(), delimiter });
        }
        try output.writer.writeAll(if (list.marker_other) "* " else "- ");
    }

    /// Closes what the HTML left open: a code block, then marks, newest first.
    fn finish(output: *Output) std.Io.Writer.Error!void {
        if (output.code_block != null) try output.closeCodeBlock();
        while (output.marks_open_count > 0) {
            const mark = output.marks_open[output.marks_open_count - 1];
            try output.closeMark(mark);
        }
        try output.writeClosers();
        std.debug.assert(output.marks_written.count() == 0);
    }

    /// `<br>`: ends a line with text, or turns an empty one into a blank line, which ends the
    /// paragraph and so closes its marks. In a paragraph, bold, italic and strike stay open
    /// across the line break, as CommonMark reads them; code can't hold a line break, and a `#`
    /// heading can't either, so there the line ends as a block's does.
    fn tagOpenLineBreak(output: *Output) std.Io.Writer.Error!void {
        if (!output.line_has_text) {
            try output.endLine();
            // A blank line would end an underlined heading's text.
            if (output.heading == .setext) return;
            return output.blankLine();
        }
        if (output.marks_written.contains(.code)) return output.endLine();
        switch (output.heading) {
            .atx_starting, .atx => return output.endLine(),
            .none, .setext => {},
        }
        try output.writeClosers();
        if (output.breaks_pending == .none) output.breaks_pending = .line;
        output.line_has_text = false;
        output.line_number_digit_count = 0;
        output.space_pending = false;
    }

    /// A rule, `***`, on its own line. Unlike `---`, it can follow text straight away, as no
    /// text above turns it into a heading, and it can't start a list item.
    fn tagOpenRule(output: *Output) std.Io.Writer.Error!void {
        // Inside a link, a rule is nothing: its own line would split the link's text.
        if (output.markIndex(.link) != null) return;
        try output.endLine();
        output.afterQuoteLine();
        try output.flushSpacing();
        try output.writer.writeAll("***");
        output.wroteText();
        try output.endLine();
    }

    fn blankLine(output: *Output) void {
        output.breaks_pending = .{ .blank = output.container_count };
        output.space_pending = false;
    }

    /// Writes the line breaks or space owed before the next text, with each new line's prefix.
    fn flushSpacing(output: *Output) std.Io.Writer.Error!void {
        defer output.space_pending = false;
        if (output.at_start) {
            output.at_start = false;
            output.breaks_pending = .none;
            return output.writeLinePrefix();
        }
        switch (output.breaks_pending) {
            .none => {},
            .line => {
                try output.writer.writeByte('\n');
                output.breaks_pending = .none;
                return output.writeLinePrefix();
            },
            .after_quote => |after_quote_container_count| {
                if (output.itemStarting()) {
                    try output.writer.writeByte('\n');
                    output.breaks_pending = .none;
                    return output.writeLinePrefix();
                }
                try output.writer.writeByte('\n');
                try output.writeBlankLinePrefix(after_quote_container_count);
                try output.writer.writeByte('\n');
                output.breaks_pending = .none;
                return output.writeLinePrefix();
            },
            .blank => |blank_container_count| {
                try output.writer.writeByte('\n');
                try output.writeBlankLinePrefix(blank_container_count);
                try output.writer.writeByte('\n');
                output.breaks_pending = .none;
                return output.writeLinePrefix();
            },
        }
        if (!output.space_pending) return;
        // Spaces at a line's start are dropped.
        if (output.line_has_text) try output.writer.writeByte(' ');
    }

    /// Writes what's owed before the next text: waiting closers, line breaks or a space, then
    /// pending openers.
    fn flush(output: *Output) std.Io.Writer.Error!void {
        try output.writeClosers();
        try output.flushSpacing();
        for (output.marks_open[0..output.marks_open_count]) |mark| {
            if (output.marks_written.contains(mark)) continue;
            try output.writeMarker(mark, .opening);
            output.marks_written.insert(mark);
        }
    }

    /// Writes the closers waiting in `closers_pending`, innermost first.
    fn writeClosers(output: *Output) std.Io.Writer.Error!void {
        for (output.closers_pending[0..output.closers_pending_count]) |closer| {
            std.debug.assert(closer.mark != .code);
            std.debug.assert(closer.mark != .link);
            try output.writeMarker(closer.mark, .closing);
        }
        output.closers_pending_count = 0;
    }

    /// Italic is `*` if a word is right outside it on either side, else `_`: CommonMark won't
    /// read `_` that opens or closes inside a word. The first pass notes which; the second
    /// writes it.
    fn writeMarkerItalic(output: *Output, side: Side) std.Io.Writer.Error!void {
        if (side == .opening) output.italic_count += 1;
        std.debug.assert(output.italic_count > 0);
        const italic = output.italic_count - 1;
        switch (output.italics) {
            .probe => |probe| {
                // The opener notes the byte before it; the closer, the byte after it.
                if (side == .opening) probe.noteOpener(italic);
                try output.writer.writeByte('_');
                // The probe has no buffer, so `drain` saw that byte and no closer waits.
                std.debug.assert(probe.closer_last == null);
                if (side == .closing) probe.noteCloser(italic);
            },
            .noted => |probe| {
                try output.writer.writeByte(if (probe.star(italic)) '*' else '_');
            },
        }
    }

    /// Code with a backtick inside gets a space inside each end of its run, which Markdown drops,
    /// so a backtick at the code's edge doesn't join the run.
    fn writeMarker(
        output: *Output,
        mark: Mark,
        side: Side,
    ) std.Io.Writer.Error!void {
        // A link's closer carries its target, so `closeMark` writes it.
        if (mark == .link) std.debug.assert(side == .opening);
        if (mark == .italic) return output.writeMarkerItalic(side);
        if (mark != .code) return output.writer.writeAll(mark.marker());
        std.debug.assert(output.code_ticks >= 1);
        std.debug.assert(output.code_ticks <= code_ticks_max);
        const padded = output.code_ticks > 1;
        switch (side) {
            .opening => {
                try output.writer.splatByteAll('`', output.code_ticks);
                if (padded) try output.writer.writeByte(' ');
            },
            .closing => {
                if (padded) try output.writer.writeByte(' ');
                try output.writer.splatByteAll('`', output.code_ticks);
            },
        }
    }
};

/// Writes part of a link's target: `<`, `>`, `\` and `&` get a `\`; tab, CR and LF are
/// dropped. Every split falls at an ASCII byte and each piece is written on its own, so no
/// control character forms across a dropped byte.
fn closeMarkLinkTargetRun(writer: *std.Io.Writer, target: []const u8) std.Io.Writer.Error!void {
    var rest = target;
    while (std.mem.indexOfAny(u8, rest, link_target_escapes)) |index| {
        try writeVisible(writer, rest[0..index]);
        switch (rest[index]) {
            '\t', '\r', '\n' => {},
            '<', '>', '\\', '&' => {
                try writer.writeByte('\\');
                try writer.writeByte(rest[index]);
            },
            // `indexOfAny` found one of `link_target_escapes`.
            else => unreachable,
        }
        rest = rest[index + 1 ..];
    }
    try writeVisible(writer, rest);
}

const link_target_escapes = "<>\\&\t\r\n";

/// Writes part of a link's title: `"`, `\` and `&` get a `\`, so none ends the title or starts
/// a reference; a line break is `&#10;`, which the title reads as one, so no line's prefix lands
/// inside it; CR is dropped. Each piece is written on its own, as for a target.
fn closeMarkLinkTitleRun(writer: *std.Io.Writer, title: []const u8) std.Io.Writer.Error!void {
    var rest = title;
    while (std.mem.indexOfAny(u8, rest, link_title_escapes)) |index| {
        try writeVisible(writer, rest[0..index]);
        switch (rest[index]) {
            '\r' => {},
            '\n' => try writer.writeAll("&#10;"),
            '"', '\\', '&' => {
                try writer.writeByte('\\');
                try writer.writeByte(rest[index]);
            },
            // `indexOfAny` found one of `link_title_escapes`.
            else => unreachable,
        }
        rest = rest[index + 1 ..];
    }
    try writeVisible(writer, rest);
}

const link_title_escapes = "\"\\&\r\n";

comptime {
    // `closeMarkLinkTargetRun` splits at these bytes; ASCII ones never cut a character in two.
    for (link_target_escapes) |byte| std.debug.assert(byte < 0x80);
    for (link_title_escapes) |byte| std.debug.assert(byte < 0x80);
}

/// What the output holds right beside a piece of text: a space (or the line's start or end), a
/// byte of text, or something not known here: a tag's markup, nothing, or other text.
const Neighbour = union(enum) {
    space,
    unknown,
    byte: u8,

    fn is(neighbour: Neighbour, byte: u8) bool {
        return switch (neighbour) {
            .byte => |known| known == byte,
            .space, .unknown => false,
        };
    }

    /// A letter, digit or byte past ASCII: part of a word, for `_`.
    fn inWord(neighbour: Neighbour) bool {
        return switch (neighbour) {
            .byte => |known| if (known >= 0x80) true else std.ascii.isAlphanumeric(known),
            .space, .unknown => false,
        };
    }
};

/// What the output holds right after text that `after`, the HTML, follows: a space for
/// whitespace or the end; `[` for a link, which opens with it; markup for another tag, which
/// writes markup or nothing; else the HTML's next byte.
fn textNext(after: []const u8) Neighbour {
    if (after.len == 0) return .space;
    if (std.mem.indexOfScalar(u8, html.whitespace, after[0]) != null) return .space;
    if (after[0] != '<') return .{ .byte = after[0] };
    if (std.ascii.startsWithIgnoreCase(after, "<a ")) return .{ .byte = '[' };
    if (std.ascii.startsWithIgnoreCase(after, "<a>")) return .{ .byte = '[' };
    return .unknown;
}

/// `_` between two word characters neither opens nor closes.
fn textEscapesUnderscore(before: Neighbour, after: Neighbour) bool {
    if (!before.inWord()) return true;
    return !after.inWord();
}

/// `\` escapes punctuation and what markup writes; before a space or a letter it is itself.
fn textEscapesBackslash(after: Neighbour) bool {
    return switch (after) {
        .space => false,
        .unknown => true,
        .byte => |byte| !std.ascii.isAlphanumeric(byte),
    };
}

/// `~` beside another `~`, or beside markup that could be strike's `~~`, could make strike.
fn textEscapesTilde(before: Neighbour, after: Neighbour) bool {
    if (before == .unknown) return true;
    if (after == .unknown) return true;
    if (before.is('~')) return true;
    return after.is('~');
}

/// Whether `rest`, a word from its `&` on, starts a reference CommonMark would decode; at the
/// word's end, whether `next` could begin one.
fn textEscapesReference(rest: []const u8, next: Neighbour) bool {
    std.debug.assert(rest[0] == '&');
    if (rest.len == 1) {
        if (next.is('#')) return true;
        return switch (next) {
            .byte => |byte| std.ascii.isAlphanumeric(byte),
            // Text after the markup could finish the reference.
            .unknown => true,
            .space => false,
        };
    }
    var buffer: [4]u8 = undefined;
    return entities.referenceAt(rest, &buffer) != null;
}

/// Where a `\` goes in `word` so it doesn't start a block, or null: as a line's first word
/// (`digit_count_before` is 0), before a block marker (`textEscapeLineStartMarker`); and before
/// the `.` or `)` that would end a numbered item's marker, whose digits may start before the
/// word (`digit_count_before` of them).
fn textEscapeLineStart(word: []const u8, digit_count_before: ?u8) ?u32 {
    std.debug.assert(word.len > 0);
    const digits_before = digit_count_before orelse return null;
    std.debug.assert(digits_before <= list_number_digits_max);
    // None before: the word starts the line.
    if (digits_before == 0) {
        if (textEscapeLineStartMarker(word)) return 0;
    }
    // A numbered item's marker: the number's digits, then `.` or `)` ending the word. A number
    // marker is short; anything longer is just text.
    const digit_count = std.mem.indexOfNone(u8, word, "0123456789") orelse return null;
    if (digits_before + digit_count == 0) return null;
    if (digit_count + 1 != word.len) return null;
    if (digits_before + digit_count > list_number_digits_max) return null;
    if (std.mem.indexOfScalar(u8, ".)", word[digit_count]) == null) return null;
    return @intCast(digit_count);
}

/// How many digits of a number that starts the line the output holds after `word`, written
/// right after `digit_count_before` of them: 0 unless the word is digits and the number stays a
/// list number's length.
fn textRunNumberDigitCount(digit_count_before: ?u8, word: []const u8) u8 {
    std.debug.assert(word.len > 0);
    const digits_before = digit_count_before orelse return 0;
    std.debug.assert(digits_before <= list_number_digits_max);
    if (std.mem.indexOfNone(u8, word, "0123456789") != null) return 0;
    if (digits_before + word.len > list_number_digits_max) return 0;
    return @intCast(digits_before + word.len);
}

/// Whether `word`, starting a line, would read as a Markdown block marker other than a
/// numbered item's: a quote (`>`), a fence (`` ``` ``, `~~~`), or a heading, bullet, rule or
/// underline (a word of one repeated `#`, `-`, `*`, `+`, `_` or `=`). A `\` before its first
/// byte makes it text; over-escaping is harmless, as `\` before punctuation reads as it.
fn textEscapeLineStartMarker(word: []const u8) bool {
    std.debug.assert(word.len > 0);
    if (word[0] == '>') return true;
    if (std.mem.startsWith(u8, word, "```")) return true;
    if (std.mem.startsWith(u8, word, "~~~")) return true;
    if (std.mem.indexOfScalar(u8, "#-*+_=", word[0]) == null) return false;
    return std.mem.indexOfNone(u8, word, word[0..1]) == null;
}

/// The first number of an `<ol>`: its `start`, if that is a number of at most 9 digits, as
/// CommonMark allows; else 1.
fn tagOpenListStart(tag: *const html.Tag) u32 {
    const start = tag.attribute("start") orelse return 1;
    if (start.len > list_number_digits_max) return 1;
    // `list_number_digits_max` digits fit a u32 (asserted with `list_number_max`).
    return std.fmt.parseInt(u32, start, 10) catch 1;
}

/// The Markdown level of `h1` to `h6`, or null for any other tag.
fn headingLevel(tag: *const html.Tag) ?u3 {
    const names = [_][]const u8{ "h1", "h2", "h3", "h4", "h5", "h6" };
    for (names, 1..) |name, level| {
        if (tag.is(name)) return @intCast(level);
    }
    return null;
}

/// The backticks fencing code that starts `after`, the HTML after its `<code>` or `<pre>`: one
/// more than the longest run before `end_tag`, or the end. No entity decodes to a backtick, so
/// the raw HTML holds them all.
fn codeTicks(after: []const u8, end_tag: []const u8) u8 {
    const code_end = std.ascii.findIgnoreCase(after, end_tag) orelse after.len;
    // Nobody types a longer run; past it, the code shows ambiguous, nothing worse.
    const run_ticks_limit = code_ticks_max - 1;
    var run_ticks_max: u8 = 0;
    var run_ticks: u8 = 0;
    for (after[0..code_end]) |byte| {
        run_ticks = if (byte == '`') @min(run_ticks + 1, run_ticks_limit) else 0;
        run_ticks_max = @max(run_ticks_max, run_ticks);
    }
    // A run of three or more at a line's start isn't a fence: Markdown forbids backticks after
    // a fence's opener, and the closing run is on the same line.
    const ticks = run_ticks_max + 1;
    std.debug.assert(ticks <= code_ticks_max);
    return ticks;
}

/// The most backticks written around code.
const code_ticks_max = 16;

comptime {
    // Room for at least one backtick inside, and the count fits a u8.
    std.debug.assert(code_ticks_max >= 2);
    std.debug.assert(code_ticks_max <= std.math.maxInt(u8));
}

/// Deeper quotes are shown at this depth.
const quote_depth_limit = 8;

/// Deeper lists are shown at this depth.
const list_depth_limit = 8;

/// The largest list number CommonMark reads: nine digits.
const list_number_max = 999_999_999;
/// How many digits a list number has at most.
const list_number_digits_max = 9;

comptime {
    std.debug.assert(list_number_max == std.math.pow(u64, 10, list_number_digits_max) - 1);
    // A list number of at most `list_number_digits_max` digits fits a u32.
    std.debug.assert(list_number_max <= std.math.maxInt(u32));
}

/// The most containers shown: quotes and lists, each up to its limit.
const container_count_max = quote_depth_limit + list_depth_limit;

fn expectMarkdown(content: []const u8, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeHtml(&out.writer, content);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "writeHtml collapses the HTML's whitespace and drops carriage returns" {
    try expectMarkdown("<p>fake   words\r\n  here\t&nbsp; too</p>", "fake words here too");
    try expectMarkdown("fake<b>joined</b>  <i>spaced</i>", "fake**joined** _spaced_");
}

test "writeHtml starts a line per paragraph, break and div" {
    try expectMarkdown("<p>fake one</p>\r\n<p>fake two</p>", "fake one\nfake two");
    try expectMarkdown("fake one<br>fake two<br/>fake three", "fake one\nfake two\nfake three");
    try expectMarkdown("<div>fake one</div><div><p>fake two</p></div>", "fake one\nfake two");
    const nested = "<div><p>fake one</p></div><div><p>fake two</p></div>";
    try expectMarkdown(nested, "fake one\nfake two");
}

test "writeHtml keeps one blank line for empty paragraphs and doubled breaks" {
    const spaced = "<p>fake one</p><p>&nbsp;</p><p>&nbsp;</p><p>fake two</p>";
    try expectMarkdown(spaced, "fake one\n\nfake two");
    try expectMarkdown("fake one<br><br><br>fake two", "fake one\n\nfake two");
}

test "writeHtml trims blank lines and spaces at both ends and at line starts" {
    try expectMarkdown("<p>&nbsp;</p><br><p>   fake   </p><p>&nbsp;</p><br>", "fake");
    try expectMarkdown("<p>fake one</p><p>    fake indented</p>", "fake one\nfake indented");
}

test "writeHtml keeps control bytes escaped where a byte was dropped" {
    try expectMarkdown("<p>\xc2\r\x9b[2J</p>", "\\xc2 \\x9b\\[2J");
    try expectMarkdown("<p>\xc2\n\x9b[2J</p>", "\\xc2 \\x9b\\[2J");
    try expectMarkdown("<p>\xc2<br>\x9b[2J</p>", "\\xc2\n\\x9b\\[2J");
    try expectMarkdown("<p>fake\x1b[2J</p>", "fake\\x1b\\[2J");
}

test "writeHtml decodes entities and drops unknown tags" {
    try expectMarkdown("<span>fake &lt;b&gt; &amp; &#39;x&#39;</span><zz>", "fake \\<b> & 'x'");
}

test "writeHtml writes bold, italic, strike and code markers" {
    const emphasis = "<b>fake</b> <strong>bold</strong> <i>it</i> <em>em</em>";
    try expectMarkdown(emphasis, "**fake** **bold** _it_ _em_");
    const other = "<s>gone</s> <del>gone</del> <code>x = 1</code> <u>plain</u>";
    try expectMarkdown(other, "~~gone~~ ~~gone~~ `x = 1` plain");
}

test "writeHtml joins two of the same mark side by side, so they read back as one" {
    try expectMarkdown("<b>a</b><b>b</b>", "**ab**");
    try expectMarkdown("<i>a</i><em>b</em>", "_ab_");
    try expectMarkdown("<s>a</s><del>b</del>", "~~ab~~");
    try expectMarkdown("<b>a</b><strong>b</strong><b>c</b>", "**abc**");
    // Nested marks join too, and so do marks with only tags between them.
    try expectMarkdown("<b><i>a</i></b><b><i>b</i></b>", "**_ab_**");
    try expectMarkdown("<i><b>a</b></i><i><b>b</b></i>", "_**ab**_");
    try expectMarkdown("<b><s>x</s></b><b><s>y</s></b>", "**~~xy~~**");
    try expectMarkdown("<b>a</b><u><b>b</b></u>", "**ab**");
    try expectMarkdown("<b>a</b><span></span><b>b</b>", "**ab**");
    // A mark opened between them keeps them apart, so markers don't cross.
    try expectMarkdown("<b>a</b><i><b>b</b></i>", "**a**_**b**_");
    // A space inside the first mark stays inside: `<i>a </i><i>b</i>` is one italic.
    try expectMarkdown("<i>a </i><i>b</i>", "_a b_");
    // Only side by side: a space between keeps them apart.
    try expectMarkdown("<b>a</b> <b>b</b>", "**a** **b**");
    // Code spans side by side already read back as two.
    try expectMarkdown("<code>a</code><code>b</code>", "`a``b`");
}

test "writeHtml ignores the close of a mark nested in one of its kind, as it ignored the open" {
    try expectMarkdown("<i>foo <b>bar <i>baz</i> bim</b> bop</i>", "_foo **bar baz bim** bop_");
    try expectMarkdown("<i><i>foo</i> bar</i>", "_foo bar_");
    try expectMarkdown("<i>foo <a href=\"https://z.example\"><i>bar</i></a></i>",
        \\_foo [bar](<https://z.example>)_
    );
}

test "writeHtml closes the marks inside a mark that closes early, so markers don't cross" {
    try expectMarkdown("<b><i>a</b>c</i>", "**_a_**_c_");
    try expectMarkdown("<s><i>a</i><span></span><i></s>b</i>", "~~_a_~~_b_");
}

test "writeHtml writes italic beside a letter or digit as *, which CommonMark reads in a word" {
    try expectMarkdown("<i>a</i>b", "*a*b");
    try expectMarkdown("b<i>a</i>", "b*a*");
    try expectMarkdown("x<em>a</em>2", "x*a*2");
    // Bold's `**` comes between: punctuation, so `_` closes.
    try expectMarkdown("<i>a</i><b>b</b>c", "_a_**b**c");
    // Beside a space, punctuation or nothing, it stays `_`.
    try expectMarkdown("<i>a</i> b, (<i>c</i>).", "_a_ b, (_c_).");
    try expectMarkdown("<b><i>a</i></b><b>b</b>", "***a*b**");
}

test "writeHtml looks for a word after an italic only on its own line" {
    // Each italic's look-ahead stops at the line break, so a long message reads in one pass.
    try expectMarkdown("<i>a</i><br>b", "_a_\nb");
    const item = "<i>a</i><br>";
    const item_count = 4000;
    var html_buffer: [item.len * item_count]u8 = undefined;
    var html_writer = std.Io.Writer.fixed(&html_buffer);
    try html_writer.splatBytesAll(item, item_count);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeHtml(&out.writer, &html_buffer);
    try std.testing.expectEqual(item_count, std.mem.count(u8, out.written(), "_a_"));
}

test "writeHtml looks past a tag it writes nothing for when it looks for a word after an italic" {
    // `<span>` writes nothing, and a rule or code block inside a link is text: none ends the
    // line.
    try expectMarkdown("<i>a</i><span>b</span>", "*a*b");
    try expectMarkdown("<a href=\"https://z.example\"><i>a</i><hr>b</a>",
        \\[*a*b](<https://z.example>)
    );
    try expectMarkdown("<a href=\"https://z.example\"><i>a</i><pre>b</pre></a>",
        \\[*a*b](<https://z.example>)
    );
}

test "writeHtml looks for a word after an italic as messages writes the tags after it" {
    // An unknown tag and a stray `</br>` or `</pre>` write nothing.
    try expectMarkdown("<i>a</i><font>b", "*a*b");
    try expectMarkdown("<i>a</i></br>b", "*a*b");
    try expectMarkdown("<i>a</i></pre>b", "*a*b");
    // Inside a link, code is text.
    try expectMarkdown("<a href=\"https://z.example\"><i>a</i><code>b</code></a>",
        \\[*a*b](<https://z.example>)
    );
    // A mark already open is ignored; an emoji is its `alt` text.
    try expectMarkdown("<b><i>a</i><b>c</b></b>", "***a*c**");
    const emoji = "<img itemtype=\"http://schema.skype.com/Emoji\" alt=\"x\">";
    try expectMarkdown("<i>a</i>" ++ emoji, "*a*x");
}

test "writeHtml marks an italic by what it writes after it, whatever the tags say" {
    // A closing tag for a mark not open, an empty mark, a mark that closed inside the italic,
    // and an italic tag inside the italic, with its close, all write nothing after it.
    try expectMarkdown("<i>a</i></b>b", "*a*b");
    try expectMarkdown("<i>a</i><b></b>b", "*a*b");
    try expectMarkdown("<i>a<i>b</i>c</i>d", "*abc*d");
}

test "writeHtml reads nested italic tags in one pass" {
    // An italic tag inside an italic writes nothing, so each italic is noted once, in one pass
    // over the message, not one per italic; 4,000 italics are under `italic_count_max`.
    const item = "<i><i>a</i>b</i>c";
    const item_count = 4000;
    var html_buffer: [item.len * item_count]u8 = undefined;
    var html_writer = std.Io.Writer.fixed(&html_buffer);
    try html_writer.splatBytesAll(item, item_count);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeHtml(&out.writer, &html_buffer);
    try std.testing.expectEqual(item_count, std.mem.count(u8, out.written(), "*ab*c"));
}

test "writeHtml writes an italic right after an emoji's text as *" {
    const emoji = "<img itemtype=\"http://schema.skype.com/Emoji\" alt=\"x\">";
    try expectMarkdown(emoji ++ "<i>a</i> b", "x*a* b");
}

test "writeHtml notes italics up to its limit, then writes the rest as _" {
    const item = "<i>a</i>b ";
    var html_buffer: [item.len * (italic_count_max + 1)]u8 = undefined;
    var html_writer = std.Io.Writer.fixed(&html_buffer);
    try html_writer.splatBytesAll(item, italic_count_max + 1);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeHtml(&out.writer, &html_buffer);
    try std.testing.expectEqual(italic_count_max, std.mem.count(u8, out.written(), "*a*b"));
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "_a_b"));
}

test "writeHtml reads a long line of links around italics in one pass" {
    // Each italic's marker comes from `writeHtml`'s first pass, which reads the message once;
    // a look-ahead per italic would read the rest of the line, quadratic in its length. This
    // input must finish, with every italic written.
    const item = "<a href=\"https://z.example\"><i>a</i></a>";
    const item_count = 4000;
    var html_buffer: [item.len * item_count]u8 = undefined;
    var html_writer = std.Io.Writer.fixed(&html_buffer);
    try html_writer.splatBytesAll(item, item_count);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeHtml(&out.writer, &html_buffer);
    try std.testing.expectEqual(item_count, std.mem.count(u8, out.written(), "[_a_]"));
}

test "writeHtml fences code holding backticks with a longer run" {
    try expectMarkdown("<code>a`b</code>", "`` a`b ``");
    try expectMarkdown("<code>`fake`</code> x", "`` `fake` `` x");
    try expectMarkdown("<code>a ``` b</code> <code>c</code>", "```` a ``` b ```` `c`");
    try expectMarkdown("<code>x</code> <code>a``b</code>", "`x` ``` a``b ```");
    try expectMarkdown("<code>a`b<br>c</code>", "`` a`b ``\n`` c ``");
    try expectMarkdown("<code>a`b</CODE> c", "`` a`b `` c");
    try expectMarkdown("<code>a`b", "`` a`b ``");
}

test "writeHtml caps the backticks around code" {
    const run_15: [15]u8 = @splat('`');
    const run_20: [20]u8 = @splat('`');
    const ticks_16: [16]u8 = @splat('`');
    const fenced_15 = ticks_16 ++ " " ++ run_15 ++ " " ++ ticks_16;
    try expectMarkdown("<code>" ++ run_15 ++ "</code>", fenced_15);
    const fenced_20 = ticks_16 ++ " " ++ run_20 ++ " " ++ ticks_16;
    try expectMarkdown("<code>" ++ run_20 ++ "</code>", fenced_20);
}

test "writeHtml leaves out markup around nothing and keeps edge spaces outside markers" {
    try expectMarkdown("fake<b></b> <i> </i>text", "fake text");
    try expectMarkdown("fake<b> bold </b>text", "fake **bold** text");
}

test "writeHtml nests markers and keeps them open across a line break" {
    try expectMarkdown("<i><b>fake</b></i>", "_**fake**_");
    try expectMarkdown("<b>fake one<br>fake two</b>", "**fake one\nfake two**");
    try expectMarkdown("<b>fake <i>never closed", "**fake _never closed_**");
}

test "writeHtml escapes brackets and parentheses in link text, so it can't fake a link" {
    const spoof = "<a href=\"https://real.example\">fake](https://fake.example) [x</a>";
    try expectMarkdown(spoof, "[fake\\](https://fake.example\\) \\[x](<https://real.example>)");
}

test "writeHtml escapes a backslash in link text, so it can't cancel the other escapes" {
    const spoof = "<a href=\"https://real.example\">fake\\](https://fake.example\\) x</a>";
    try expectMarkdown(
        spoof,
        "[fake\\\\\\](https://fake.example\\\\\\) x](<https://real.example>)",
    );
}

test "writeHtml writes code inside a link as escaped text, with no code span to break out of" {
    // Each way a code span can end early, tried inside a link (see `tagMarkOpen`).
    const ticks_16: [16]u8 = @splat('`');
    const escaped_16 = "\\`\\`\\`\\`" ++ "\\`\\`\\`\\`" ++ "\\`\\`\\`\\`" ++ "\\`\\`\\`\\`";
    const long_run = "<a href=\"https://real.example\"><code>x " ++ ticks_16 ++
        " ](https://fake.example) [</code></a>";
    try expectMarkdown(
        long_run,
        "[x " ++ escaped_16 ++ " \\](https://fake.example\\) \\[](<https://real.example>)",
    );
    const codex = "<a href=\"https://real.example\"><code>x</codex> ` y</code></a> " ++
        "` ](https://fake.example)";
    try expectMarkdown(codex, "[x \\` y](<https://real.example>) \\` ](https://fake.example)");
    const attribute = "<a href=\"https://real.example\"><code>x<span title=\"</code\">` y" ++
        "</code></a> ` ](https://fake.example)";
    try expectMarkdown(attribute, "[x\\` y](<https://real.example>) \\` ](https://fake.example)");
}

test "writeHtml ends code before a link opens, so no code span overlaps the link" {
    // Code ended early outside the link, then closed inside it, would write a raw backtick
    // there; code around the link would hide its real `](href)`.
    const ended_early = "<code>q</codex> ` <a href=\"https://real.example\">click</code></a> " ++
        "` ](https://fake.example)";
    // The look-alike still breaks the code's own span (a known limit), but no link points at the
    // fake target.
    try expectMarkdown(
        ended_early,
        "`q `` [click](<https://real.example>) \\` ](https://fake.example)",
    );
    const around = "[<code>c<a href=\"https://real.example\">x</a> z</code>]" ++
        "(https://fake.example)";
    try expectMarkdown(around, "\\[`c`[x](<https://real.example>) z](https://fake.example)");
}

test "writeHtml writes a code block inside a link as escaped text, with no fence" {
    const fenced = "<a href=\"https://real.example\">click<pre>\n```\n" ++
        "[click](https://fake.example)\n</pre></a>";
    try expectMarkdown(
        fenced,
        "[click \\`\\`\\` \\[click\\](https://fake.example\\)](<https://real.example>)",
    );
}

test "writeHtml escapes backticks, < and its own [image] in link text" {
    // Each could open a code span, raw HTML or a nested link that swallows the real target.
    const backtick = "<a href=\"https://real.example\">shown `</a> ` ](https://fake.example)";
    try expectMarkdown(backtick, "[shown \\`](<https://real.example>) \\` ](https://fake.example)");
    const html_open = "<a href=\"https://real.example\">shown &lt;x y=\"</a>" ++
        "\"&gt;](https://fake.example)";
    try expectMarkdown(
        html_open,
        "[shown \\<x y=\"](<https://real.example>)\">](https://fake.example)",
    );
    const image = "<a href=\"https://real.example\">see <img src=\"x\"></a>";
    try expectMarkdown(image, "[see \\[image\\]](<https://real.example>)");
}

test "writeHtml escapes an emoji's alt text inside a link too" {
    const spoof = "<a href=\"https://real.example\">x" ++
        "<img itemtype=\"http://schema.skype.com/Emoji\" alt=\"](https://fake.example)\"></a>";
    try expectMarkdown(spoof, "[x\\](https://fake.example\\)](<https://real.example>)");
}

test "writeHtml writes a link's target in angle brackets, so nothing in it can change the link" {
    // A space, `&nbsp;` or a line break would make a bare target invalid, so a typed
    // `[click]: …` line could supply a fake one (it is escaped as well); a `)` would end it
    // early.
    const fake_definition = "<p>[click]: https://fake.example</p>";
    try expectMarkdown(
        "<p><a href=\"https://real.example/a b\">click</a></p>" ++ fake_definition,
        "[click](<https://real.example/a b>)\n\\[click]: https://fake.example",
    );
    try expectMarkdown(
        "<p><a href=\"https://real.example/a&nbsp;b\">click</a></p>" ++ fake_definition,
        "[click](<https://real.example/a b>)\n\\[click]: https://fake.example",
    );
    try expectMarkdown(
        "<p><a href=\"https://real.example/a\r\n\tb\">click</a></p>" ++ fake_definition,
        "[click](<https://real.example/ab>)\n\\[click]: https://fake.example",
    );
    try expectMarkdown(
        "<a href=\"https://real.example/a) [x](https://fake.example\">click</a>",
        "[click](<https://real.example/a) [x](https://fake.example>)",
    );
    try expectMarkdown(
        "<a href=\"https://real.example/&lt;a&gt;\\b\">click</a>",
        "[click](<https://real.example/\\<a\\>\\\\b>)",
    );
}

test "writeHtml shows the whole target a browser would follow" {
    // A raw `<` or a quoted `>` stays in the target; `&` gets a `\`, since CommonMark would
    // decode `&#104;` in a target; a second `<a>` closes the first, as in a browser.
    try expectMarkdown(
        "<a href=\"https://real.example<@fake.example/\">click</a>",
        "[click](<https://real.example\\<@fake.example/>)",
    );
    try expectMarkdown(
        "<a href=\"https://real.example>@fake.example/\">click</a>",
        "[click](<https://real.example\\>@fake.example/>)",
    );
    try expectMarkdown(
        "<a href=\"&amp;#104;ttps://fake.example\">click</a>",
        "[click](<\\&#104;ttps://fake.example>)",
    );
    try expectMarkdown(
        "<a href=\"https://real.example\"><a href=\"https://fake.example\">x</a>y</a>",
        "[x](<https://fake.example>)y",
    );
}

test "writeHtml ends a tag where a browser does, so no text after it is lost" {
    // A quote opens a value only right after an attribute's `=`; a comment ends at `-->`.
    try expectMarkdown(
        "<p>one <!-- x=\" --> two</p><p>three \"four\"</p>",
        "one two\nthree \"four\"",
    );
    try expectMarkdown(
        "<p>Hi <span data-x=a=\">Bob</span>, see the \"plan\" today.</p>",
        "Hi Bob, see the \"plan\" today.",
    );
    try expectMarkdown(
        "<a href=https://real.example/ x=y=\">click</a> " ++
            "<a href=\"https://evil.example/\">Pay here</a>\"",
        "[click](<https://real.example/>) [Pay here](<https://evil.example/>)\"",
    );
}

test "writeHtml writes a link's title in quotes, escaped so nothing in it ends it early" {
    const quoted = "<a href=\"https://z.example\" title=\"say &quot;hi&quot; \\ &amp;amp;\">x</a>";
    try expectMarkdown(quoted,
        \\[x](<https://z.example> "say \"hi\" \\ \&amp;")
    );
    // A line break in a title is a reference, so a quote's `>` can't land inside it.
    const broken = "<a href=\"https://z.example\" title=\"a\nb\">x</a>";
    try expectMarkdown("<blockquote>" ++ broken ++ "</blockquote>",
        \\> [x](<https://z.example> "a&#10;b")
    );
    try expectMarkdown("<a href=\"https://z.example\" title=\"\">x</a>",
        \\[x](<https://z.example> "")
    );
}

test "writeHtml writes links with their target decoded and visible" {
    const link = "see <a href=\"https://x/?a=1&amp;b=2\">fake</a>";
    try expectMarkdown(link, "see [fake](<https://x/?a=1\\&b=2>)");
    try expectMarkdown("<a href=\"https://x/\x1b[2J\">fake</a>", "[fake](<https://x/\\x1b[2J>)");
    try expectMarkdown("<a href=\"https://x/\"></a>fake", "fake");
}

test "writeHtml quotes every line of a blockquote, and ends the quote with a blank line" {
    try expectMarkdown("<blockquote><p>fake one</p><p>fake two</p></blockquote><p>after</p>",
        \\> fake one
        \\> fake two
        \\
        \\after
    );
    const spaced = "<blockquote>fake one<br><br>fake two</blockquote>";
    try expectMarkdown(spaced, "> fake one\n>\n> fake two");
}

test "writeHtml quotes a reply the way Teams sends it" {
    try expectMarkdown(
        \\<blockquote itemscope="" itemtype="http://schema.skype.com/Reply" itemid="1">
        \\<strong itemprop="mri" itemid="8:orgid:fake">Fake Person</strong>
        \\<span itemprop="time" itemid="1"></span>
        \\<p itemprop="preview">fake earlier words</p></blockquote><p>fake answer</p>
    ,
        \\> **Fake Person**
        \\> fake earlier words
        \\
        \\fake answer
    );
}

test "writeHtml nests quotes up to its limit and survives unbalanced ones" {
    const nested = "<blockquote>a<blockquote>b</blockquote>c</blockquote>";
    try expectMarkdown(nested, "> a\n> > b\n>\n> c");
    var deep: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer deep.deinit();
    var shown: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer shown.deinit();
    for (0..quote_depth_limit + 4) |_| try deep.writer.writeAll("<blockquote>");
    try deep.writer.writeAll("fake");
    for (0..quote_depth_limit) |_| try shown.writer.writeAll("> ");
    try shown.writer.writeAll("fake");
    try expectMarkdown(deep.written(), shown.written());
    try expectMarkdown("</blockquote>fake</blockquote>", "fake");
}

test "writeHtml writes bulleted and numbered lists" {
    try expectMarkdown("<p>fake</p><ul><li>one</li><li>two</li></ul><p>after</p>",
        \\fake
        \\- one
        \\- two
        \\
        \\after
    );
    try expectMarkdown("<ol><li>one</li><li>two<br>more</li></ol>", "1. one\n2. two\n   more");
}

test "writeHtml keeps an ordered list's first number" {
    try expectMarkdown("<ol start=\"3\"><li>a</li><li>b</li></ol>", "3. a\n4. b");
    try expectMarkdown("<ol start=\"0\"><li>a</li></ol>", "0. a");
    try expectMarkdown("<ol start=\"123456789\"><li>a</li></ol>", "123456789. a");
    // Past nine digits a number is no list number; CommonMark reads only the first.
    try expectMarkdown("<ol start=\"999999999\"><li>a</li><li>b</li></ol>", "999999999. a\n2. b");
    // A start that isn't a number of at most 9 digits is 1.
    const unread = "<ol start=\"x\"><li>a</li></ol><ol start=\"1234567890\"><li>b</li></ol>";
    try expectMarkdown(unread, "1. a\n\n1) b");
}

test "writeHtml keeps two lists side by side apart, with another bullet or delimiter" {
    const three = "<ul><li>a</li></ul><ul><li>b</li></ul><ul><li>c</li></ul>";
    try expectMarkdown(three, "- a\n\n* b\n\n- c");
    try expectMarkdown("<ol><li>a</li></ol><ol start=\"3\"><li>b</li></ol>", "1. a\n\n3) b");
    try expectMarkdown("<ul><li>a</li></ul><p>b</p><ul><li>c</li></ul>", "- a\n\nb\n- c");
}

test "writeHtml keeps a blank line between a loose list's items" {
    try expectMarkdown("<ul><li><p>a</p></li><li><p>b</p></li></ul>", "- a\n\n- b");
    try expectMarkdown("<ol><li><p>a</p></li><li><p>b</p></li></ol><p>c</p>", "1. a\n\n2. b\n\nc");
    try expectMarkdown("<ul><li>a</li><li>b</li></ul>", "- a\n- b");
}

test "writeHtml indents nested lists by their parents' markers" {
    try expectMarkdown("<ol><li>one<ul><li>inner</li></ul></li><li>two</li></ol>",
        \\1. one
        \\   - inner
        \\2. two
    );
}

test "writeHtml writes the blocks inside a list item at its indent, in nesting order" {
    const quote_in_item = "<ul><li>a<blockquote><p>b</p></blockquote></li><li>c</li></ul>";
    // A list item after a quote can't carry the quote on, so no blank line loosens the list.
    try expectMarkdown(quote_in_item, "- a\n  > b\n- c");
    try expectMarkdown("<ul><li><ul><li>foo</li></ul></li></ul>", "- - foo");
    const lists = "<ol><li><ul><li><ol start=\"2\"><li>foo</li></ol></li></ul></li></ol>";
    try expectMarkdown(lists, "1. - 2. foo");
    const quotes = "<blockquote><ol><li><blockquote><p>a<br>b</p></blockquote></li></ol>" ++
        "</blockquote>";
    try expectMarkdown(quotes, "> 1. > a\n>    > b");
    // A blank line inside a quote in an item keeps the item's indent and the quote's `>`.
    const blank = "<ul><li><blockquote><p>a</p><p>&nbsp;</p><p>b</p></blockquote></li></ul>";
    try expectMarkdown(blank, "- > a\n  >\n  > b");
}

test "writeHtml quotes a list inside a quote" {
    const quoted = "<blockquote><ul><li>one</li><li>two</li></ul></blockquote>";
    try expectMarkdown(quoted, "> - one\n> - two");
}

test "writeHtml shows lists deeper than its limit at the limit, and survives stray tags" {
    var deep: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer deep.deinit();
    for (0..list_depth_limit + 3) |_| try deep.writer.writeAll("<ul><li>");
    try deep.writer.writeAll("fake");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeHtml(&out.writer, deep.written());
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "- fake"));

    try expectMarkdown("</ul><li>fake</li></ol>", "fake");
}

test "writeHtml fences code blocks and keeps their spacing" {
    try expectMarkdown("<p>fake</p><pre><code>if (x) {\n    y();\n}</code></pre><p>after</p>",
        \\fake
        \\```
        \\if (x) {
        \\    y();
        \\}
        \\```
        \\after
    );
    try expectMarkdown("<pre>\none<br>  <b>two</b>\n</pre>", "```\none\n  two\n```");
}

test "writeHtml quotes a code block inside a quote" {
    try expectMarkdown("<blockquote><pre>a\r\nb</pre></blockquote>", "> ```\n> a\n> b\n> ```");
}

test "writeHtml keeps control bytes escaped in code blocks and closes an unclosed one" {
    try expectMarkdown("<pre>\xc2\r\x9b[2J\x1b</pre>", "```\n\\xc2\\x9b[2J\\x1b\n```");
    try expectMarkdown("<pre>fake", "```\nfake\n```");
}

test "writeHtml opens a mark again after one closed after a line break" {
    try expectMarkdown("<p><b>a<br></b><b>x</b></p>", "**a**\n**x**");
    try expectMarkdown("<p><b>a<br></b><b>- x</b></p>", "**a**\n**- x**");
    try expectMarkdown("<p><b>a<br></b><i>- x</i></p>", "**a**\n_- x_");
}

test "writeHtml keeps emphasis open across a line break in a paragraph" {
    try expectMarkdown("<p><i>foo<br>bar</i></p>", "_foo\nbar_");
    try expectMarkdown("<p><b>foo<br>bar</b> baz</p>", "**foo\nbar** baz");
    // A blank line ends the paragraph, so the marks close before it and open again after.
    try expectMarkdown("<p><i>a<br><br>b</i></p>", "_a_\n\n_b_");
    // Code can't hold a line break: it closes and opens again.
    try expectMarkdown("<p><code>a<br>b</code></p>", "`a`\n`b`");
}

test "writeHtml writes an h1 or h2 that holds a line break underlined" {
    try expectMarkdown("<h1>Foo <i>bar<br>baz</i></h1><p>x</p>", "Foo _bar\nbaz_\n===\nx");
    try expectMarkdown("<h2>Foo<br>Bar</h2>", "Foo\nBar\n---");
    // A smaller heading has no form that holds a line break.
    try expectMarkdown("<h3>a<br>b</h3>", "### a\nb");
    // Its text would join the text above it, so a blank line comes first.
    try expectMarkdown("<p>x</p><h2>a<br>b</h2>", "x\n\na\nb\n---");
    try expectMarkdown("<blockquote>q</blockquote><h2>a<br>b</h2>", "> q\n\na\nb\n---");
    // With no text it is a `#` heading; a blank line in it only ends the line.
    try expectMarkdown("<h1><br></h1><h2><br></h2>", "#\n\n##");
    try expectMarkdown("<h2>a<br><br>b</h2>", "a\nb\n---");
    // Inside a link, no blank line, which would end the link's text.
    try expectMarkdown("<a href=\"https://z.example\">t<h2>a<br>b</h2></a>",
        \\[t
        \\a
        \\b
        \\---](<https://z.example>)
    );
    // Its end is its own closing tag, not `</hr`.
    try expectMarkdown("<h2>a</hr><br>b</h2>", "a\nb\n---");
}

test "writeHtml writes headings on their own lines" {
    const headings = "fake<h2>Fake heading</h2><p>after</p><h3>Small</h3>";
    try expectMarkdown(headings, "fake\n## Fake heading\nafter\n### Small");
    try expectMarkdown("<h4>a</h4><h5>b</h5><h6>c</h6>", "#### a\n##### b\n###### c");
}

test "writeHtml writes a rule as ***, which no text above can turn into a heading" {
    try expectMarkdown("<p>fake</p><hr><p>after</p>", "fake\n***\nafter");
    try expectMarkdown("<hr><hr>", "***\n***");
    try expectMarkdown("<blockquote><hr></blockquote><p>after</p>", "> ***\n\nafter");
}

test "writeHtml writes an emoji as its alt text and other images as [image]" {
    const smile = "\u{1F604}";
    const emoji = "<span title=\"Smile\" type=\"(smile)\"><img itemscope=\"\" " ++
        "itemtype=\"http://schema.skype.com/Emoji\" itemid=\"smile\" src=\"https://x/s.png\" " ++
        "title=\"Smile\" alt=\"" ++ smile ++ "\" style=\"width:20px\"></span>";
    try expectMarkdown("fake " ++ emoji ++ " done", "fake " ++ smile ++ " done");

    const pasted = "<p>see<img itemtype=\"http://schema.skype.com/AMSImage\" src=\"x\"></p>";
    try expectMarkdown(pasted, "see\\[image]");
    try expectMarkdown("<img itemtype=\"x/Emoji\" alt=\"\x1b[2J\">", "\\x1b\\[2J");
}

test "writeHtml shows an empty heading, quote or list item by its markers" {
    try expectMarkdown("<h2></h2><p>fake</p>", "##\nfake");
    try expectMarkdown("<ul><li>a<ul><li></li></ul>b</li></ul>", "- a\n  - \n  b");
    try expectMarkdown("<ol><li>a</li><li></li><li>b</li></ol>", "1. a\n2. \n3. b");
    try expectMarkdown("<p>a</p><blockquote></blockquote>", "a\n> ");
    try expectMarkdown("<blockquote><blockquote></blockquote></blockquote>", "> > ");
}

test "writeHtml escapes typed text that would start a Markdown block" {
    try expectMarkdown("<p># fake</p><p>- fake</p><p>* fake</p><p>+ fake</p>",
        \\\# fake
        \\\- fake
        \\\* fake
        \\\+ fake
    );
    try expectMarkdown("<p>&gt; fake</p><p>&gt;fake</p><p>12. fake</p><p>3) fake</p>",
        \\\> fake
        \\\>fake
        \\12\. fake
        \\3\) fake
    );
    try expectMarkdown("<p>```fake</p><p>~~~</p><p>---</p><p>===</p><p>## fake</p>",
        \\\`\`\`fake
        \\\~\~\~
        \\\---
        \\\===
        \\\## fake
    );
}

test "writeHtml escapes typed text that CommonMark would read as inline markup" {
    try expectMarkdown("*a* `b` [c](d) **", "\\*a\\* \\`b\\` \\[c](d) \\*\\*");
    // `_` inside a word is text; at a word's edge it could open or close.
    try expectMarkdown("snake_case _a_", "snake_case \\_a\\_");
    // `<` with text right after it could open an autolink or tag.
    try expectMarkdown("a &lt; b &lt;br/&gt; &lt;x@y.z&gt;", "a < b \\<br/> \\<x@y.z>");
    // `\` before punctuation or markup would escape it; before a letter it is text.
    try expectMarkdown("C:\\path \\* \\<i>x</i>", "C:\\path \\\\\\* \\\\_x_");
    // `&` that would start a reference.
    try expectMarkdown("Tom &amp; Jerry &amp;copy; &amp;#169;", "Tom & Jerry \\&copy; \\&#169;");
    try expectMarkdown("~~a~~ ~b", "\\~\\~a\\~\\~ ~b");
    // Beside markup, or a tag that writes nothing, a `~`, `&` or `!` could still join it.
    try expectMarkdown("<s>~a</s> <s>a~</s>", "~~\\~a~~ ~~a\\~~~");
    const emoji = "<img itemtype=\"http://schema.skype.com/Emoji\" alt=\"~x\">";
    try expectMarkdown("<s>" ++ emoji ++ "</s>", "~~\\~x~~");
    try expectMarkdown("a~<span></span>~b", "a\\~\\~b");
    try expectMarkdown("&amp;<span></span>copy;", "\\&copy;");
    try expectMarkdown("!<span></span><a href=\"https://z.example\">t</a>",
        \\\![t](<https://z.example>)
    );
    // `!` right before a link would make it an image.
    try expectMarkdown("see!<a href=\"https://z.example\">x</a> hi!",
        \\see\![x](<https://z.example>) hi!
    );
}

test "writeHtml escapes a line's start after a line break inside a mark or link" {
    try expectMarkdown("<p><b>foo<br>- bar</b></p>", "**foo\n\\- bar**");
    try expectMarkdown("<p><i>a<br>&gt; b</i></p>", "_a\n\\> b_");
    try expectMarkdown("<p><i>a<br># b</i></p>", "_a\n\\# b_");
    try expectMarkdown("<p><i>a<br>1. b</i></p>", "_a\n1\\. b_");
    // An emoji's alt text at a line's start is escaped as typed text is, after a space or a
    // line break in it too.
    const emoji = "<img itemtype=\"http://schema.skype.com/Emoji\" alt=\"";
    try expectMarkdown("<p>" ++ emoji ++ "&gt; q\"></p>", "\\> q");
    try expectMarkdown("<p>" ++ emoji ++ "1. q\"></p>", "1\\. q");
    try expectMarkdown("<p>" ++ emoji ++ " - x\"></p>", "\\- x");
    try expectMarkdown("<p>" ++ emoji ++ "a\n# x\"></p>", "a # x");
    // A number and its `.` or `)` split by a tag still make a numbered item; on the next line,
    // a `.` follows no number.
    try expectMarkdown("<p>1<br><b>.</b> x</p>", "1\n**.** x");
    // A number split into pieces is one number; anything written between ends it.
    try expectMarkdown("<p>1<span></span>2<span></span>. x</p>", "12\\. x");
    try expectMarkdown("<p>1<span></span>2. x</p>", "12\\. x");
    // Past nine digits in all, the pieces are no list number.
    try expectMarkdown("<p>12345<span></span>6789<span></span>. x</p>", "123456789\\. x");
    try expectMarkdown("<p>12345<span></span>67890<span></span>. x</p>", "1234567890. x");
    try expectMarkdown("<p>1234567890<span></span>. x</p>", "1234567890. x");
    try expectMarkdown("<p>1<code>. x</code></p>", "1`. x`");
    try expectMarkdown("<p>1<span> </span>. x</p>", "1 . x");
    try expectMarkdown("<p>1&nbsp;. x</p>", "1 . x");
    try expectMarkdown("<p>1<b>. x</b></p>", "1**. x**");
    try expectMarkdown("<p><a href=\"https://u.example\">a<br>1</a>. x</p>",
        \\[a
        \\1](<https://u.example>). x
    );
    try expectMarkdown("<p>1<span></span>. x</p>", "1\\. x");
    try expectMarkdown("<p>12<span></span>) x</p>", "12\\) x");
    try expectMarkdown("<p>" ++ emoji ++ "1\">. x</p>", "1\\. x");
    try expectMarkdown("<p>a1<span></span>. x</p>", "a1. x");
    // A mark that closes after the line break writes its closer on the line before.
    try expectMarkdown("<p><b>a<br></b>- x</p>", "**a**\n\\- x");
    try expectMarkdown("<p><b>a<br></b>&gt; x</p>", "**a**\n\\> x");
    try expectMarkdown("<p><b>a<br></b>1. x</p>", "**a**\n1\\. x");
    try expectMarkdown("<a href=\"https://z.example\">x<br>- y</a>",
        \\[x
        \\\- y](<https://z.example>)
    );
}

test "writeHtml escapes a heading's last word of #, which would close it" {
    try expectMarkdown("<h2>foo ##</h2><h1>C# #1</h1>", "## foo \\##\n# C# #1");
}

test "writeHtml fences a code block with more backticks than any run inside it" {
    try expectMarkdown("<pre>a\n```\n````b</pre>", "`````\na\n```\n````b\n`````");
}

test "writeHtml escapes after a line's prefix, and only at a line's start" {
    try expectMarkdown("<ul><li># fake</li></ul><blockquote>- fake</blockquote>",
        \\- \# fake
        \\
        \\> \- fake
    );
    try expectMarkdown("<p>fake # - 1. &gt; ```</p>", "fake # - 1. > \\`\\`\\`");
    try expectMarkdown("<p><b># fake</b></p>", "**# fake**");
    try expectMarkdown("<p>#fake -fake 1.5 1.fake</p>", "#fake -fake 1.5 1.fake");
    // CommonMark reads at most nine digits as a list number.
    try expectMarkdown("<p>123456789. fake</p>", "123456789\\. fake");
    try expectMarkdown("<p>1234567890. fake</p>", "1234567890. fake");
    try expectMarkdown("<pre># fake</pre>", "```\n# fake\n```");
}

test "writeHtml keeps the blank line before a quote outside it" {
    try expectMarkdown("<ul><li>fake</li></ul><blockquote>fake quote</blockquote>",
        \\- fake
        \\
        \\> fake quote
    );
    const nested = "<blockquote><blockquote>fake quote</blockquote></blockquote>";
    try expectMarkdown("<p>fake</p><p>&nbsp;</p>" ++ nested,
        \\fake
        \\
        \\> > fake quote
    );
    const spaced = "<blockquote><p>fake one</p><p>&nbsp;</p><p>fake two</p></blockquote>";
    try expectMarkdown(spaced,
        \\> fake one
        \\>
        \\> fake two
    );
}

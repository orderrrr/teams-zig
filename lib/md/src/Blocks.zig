//! A message's Markdown read into blocks, as the CommonMark 0.31.2 spec's appendix "A parsing
//! strategy" reads them: each line first continues the open containers it can (block quotes,
//! list items), then may start new blocks, and what is left is a paragraph's line, a code
//! block's line or a lazy continuation of the open paragraph. The blocks come out in order as
//! a flat list of opening and closing marks and leaf blocks, whose lines point into the text.
//! Raw HTML blocks are not read (the owner's D6): their lines are paragraphs, escaped later.
//!
//! Everything lives in fixed arrays: about 0.5 MiB, on the stack of `writeMarkdown`, which
//! `send` calls on the main thread (8 MiB). With `References`, `Emphasis` and the link buffer
//! that `writeMarkdown` also holds, a message takes about 1.1 MiB of that stack.

const std = @import("std");
const link_syntax = @import("link_syntax.zig");

/// The longest text read; `send` takes no more.
pub const text_size_max = 16 * 1024;
/// A line takes at least its line break, so the text holds no more lines than this.
pub const line_count_max = text_size_max + 1;
/// The most blocks, counting each container's opening and closing; past it, the rest of the
/// text is one paragraph.
pub const block_count_max = 16 * 1024;
/// How deep containers nest; a container past it is text.
pub const depth_max = 32;
/// The open blocks at most: the document, `depth_max` containers and one leaf.
pub const frame_count_max = depth_max + 2;
/// Columns of indentation that make a line indented code.
const code_indent_columns = 4;

/// The text being read, for the blocks' lines to point into.
text: []const u8,
blocks: [block_count_max]Block = undefined,
block_count: u32 = 0,
lines: [line_count_max]Line = undefined,
line_count: u32 = 0,
/// The open blocks, the document first and the innermost last, while reading.
frames: [frame_count_max]Frame = undefined,
frame_count: u32 = 0,
/// The block list is nearly full: the rest of the text is lines of one paragraph.
full: bool = false,

/// A block, or one end of a container, in the order they come.
pub const Block = struct {
    kind: Kind,
    /// A blank line came before this block in a document, quote or list item (the owner's D3).
    blank_before: bool = false,
};

pub const Kind = union(enum) {
    quote_open,
    quote_close,
    list_open: List,
    list_close: List,
    item_open,
    item_close,
    paragraph: Lines,
    heading: Heading,
    thematic_break,
    /// A code block's lines; a fenced one's first line is its info string.
    code: Code,
};

pub const List = struct {
    /// An ordered list's first number; null for a bullet list.
    start: ?u32,
    /// No blank line between its items or between their blocks.
    tight: bool,
};

pub const Heading = struct {
    level: u8,
    lines: Lines,
};

pub const Code = struct {
    lines: Lines,
    fenced: bool,
};

/// Lines `first` to `first + count` of `lines`.
pub const Lines = struct {
    first: u32,
    count: u32,
};

/// A leaf block's line: `spaces` spaces, from a tab partly taken as indentation, then
/// `text[start..end]`.
pub const Line = struct {
    start: u32,
    end: u32,
    spaces: u8,
};

/// Bytes `start` to `end` of the text.
const Span = struct {
    start: u32,
    end: u32,
};

/// An open block while reading.
const Frame = struct {
    kind: FrameKind,
    /// Its opening mark or leaf in `blocks`.
    block: u32,
    /// The last line that held its content.
    line_end: u32,
    /// The last line of its child block before the current one.
    child_line_end: ?u32 = null,
    has_child: bool = false,

    /// Whether a blank line came between its last child and a new one at `line_number`.
    fn childAfterBlank(frame: *const Frame, line_number: u32) bool {
        const end = frame.child_line_end orelse return false;
        return end + 1 < line_number;
    }
};

const FrameKind = union(enum) {
    document,
    quote,
    list: ListMarker,
    /// The column its content starts at, past the marker.
    item: u32,
    paragraph,
    heading,
    thematic_break,
    code_fenced: Fence,
    code_indented,

    fn isCode(kind: FrameKind) bool {
        return switch (kind) {
            .code_fenced, .code_indented => true,
            else => false,
        };
    }

    fn holds(parent: FrameKind, child: FrameKind) bool {
        return switch (parent) {
            .list => child == .item,
            .document, .quote, .item => child != .item,
            .paragraph, .heading, .thematic_break, .code_fenced, .code_indented => false,
        };
    }
};

/// What a list's items start with: the bullet, or the delimiter after an ordered item's
/// number. The same one continues the list.
const ListMarker = struct {
    byte: u8,
};

const Fence = struct {
    byte: u8,
    len: u32,
    /// Columns of the opening fence's indentation, taken off each content line.
    indent_columns: u32,
};

/// A line, and how far its start has been read: `offset` is a byte, `column` a column, which a
/// tab makes differ.
const Scan = struct {
    text: []const u8,
    start: u32,
    end: u32,
    line_number: u32,
    offset: u32,
    column: u32 = 0,
    tab_partly_taken: bool = false,
    next_nonspace: u32,
    next_nonspace_column: u32,

    fn byteAt(scan: *const Scan, index: u32) ?u8 {
        if (index < scan.end) return scan.text[index];
        return null;
    }

    fn rest(scan: *const Scan) []const u8 {
        return scan.text[scan.next_nonspace..scan.end];
    }

    /// Nothing but spaces and tabs from `offset` on, as `findNextNonspace` last saw.
    fn blank(scan: *const Scan) bool {
        return scan.next_nonspace == scan.end;
    }

    /// Columns of spaces and tabs from `offset` to the next other byte, as `findNextNonspace`
    /// last saw.
    fn indentColumns(scan: *const Scan) u32 {
        std.debug.assert(scan.next_nonspace_column >= scan.column);
        return scan.next_nonspace_column - scan.column;
    }

    fn findNextNonspace(scan: *Scan) void {
        var index = scan.offset;
        var column = scan.column;
        while (index < scan.end) : (index += 1) {
            switch (scan.text[index]) {
                ' ' => column += 1,
                '\t' => column += 4 - column % 4,
                else => break,
            }
        }
        scan.next_nonspace = index;
        scan.next_nonspace_column = column;
        std.debug.assert(scan.next_nonspace <= scan.end);
    }

    fn advanceNextNonspace(scan: *Scan) void {
        scan.offset = scan.next_nonspace;
        scan.column = scan.next_nonspace_column;
        scan.tab_partly_taken = false;
    }

    /// Moves past `byte_count` bytes; a tab counts as one.
    fn advanceBytes(scan: *Scan, byte_count: u32) void {
        var left = byte_count;
        while (left > 0) : (left -= 1) {
            const byte = scan.byteAt(scan.offset) orelse break;
            scan.column += if (byte == '\t') 4 - scan.column % 4 else 1;
            scan.offset += 1;
            scan.tab_partly_taken = false;
        }
        std.debug.assert(scan.offset <= scan.end);
    }

    /// Moves past `column_count` columns, of which the last tab may be partly taken.
    fn advanceColumns(scan: *Scan, column_count: u32) void {
        var left = column_count;
        while (left > 0) {
            const byte = scan.byteAt(scan.offset) orelse break;
            var columns: u32 = 1;
            scan.tab_partly_taken = false;
            if (byte == '\t') {
                const columns_to_tab = 4 - scan.column % 4;
                columns = @min(columns_to_tab, left);
                scan.tab_partly_taken = columns < columns_to_tab;
            }
            scan.column += columns;
            if (!scan.tab_partly_taken) scan.offset += 1;
            left -= columns;
        }
        std.debug.assert(scan.offset <= scan.end);
    }
};

const Continues = enum { yes, no, consumed };

const Started = enum { none, container, leaf };

/// What a block start needs room for: blocks it opens, each with a close reserved, and frames.
const Room = enum {
    /// A block quote, which a leaf may follow on its line.
    container,
    /// A list item, maybe with a new list.
    item,
    leaf,

    fn openCount(needed: Room) u32 {
        return switch (needed) {
            .container, .leaf => 1,
            .item => 2,
        };
    }

    fn frameCount(needed: Room) u32 {
        return switch (needed) {
            .container => 2,
            .item => 3,
            .leaf => 1,
        };
    }
};

const ItemMarker = struct {
    marker: ListMarker,
    /// An ordered item's number.
    start: ?u32,
    len: u32,
};

comptime {
    std.debug.assert(text_size_max < std.math.maxInt(u32));
    std.debug.assert(block_count_max < std.math.maxInt(u32));
    std.debug.assert(@sizeOf(Block) <= 24);
    std.debug.assert(@sizeOf(Line) == 12);
}

const LineContent = struct {
    blank: bool,
    started: bool,
    kind: FrameKind,
};

const LineState = struct {
    all_matched: bool,
    started: bool,
    blank: bool,
    tip: FrameKind,
};

const HeadingAtxStart = struct {
    container: u32,
    level: u8,
};

const FenceStart = struct {
    container: u32,
    fence_len: u32,
};

const Blocks = @This();

/// Reads `text` into blocks.
pub fn read(blocks: *Blocks, text: []const u8) void {
    std.debug.assert(text.len <= text_size_max);
    blocks.* = .{ .text = text };
    blocks.frames[0] = .{ .kind = .document, .block = 0, .line_end = 0 };
    blocks.frame_count = 1;
    var line_number: u32 = 0;
    var start: u32 = 0;
    while (start <= text.len) {
        const end: u32 = @intCast(std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len);
        // A final line break ends the last line; it starts no line of its own.
        if (start == text.len) {
            if (start > 0) break;
        }
        var line_end = end;
        if (end > start) {
            if (text[end - 1] == '\r') line_end -= 1;
        }
        line_number += 1;
        blocks.readLine(.{
            .text = text,
            .start = start,
            .end = line_end,
            .line_number = line_number,
            .offset = start,
            .next_nonspace = start,
            .next_nonspace_column = 0,
        });
        start = end + 1;
    }
    while (blocks.frame_count > 1) blocks.close();
}

fn isSpaceOrTab(byte: ?u8) bool {
    const value = byte orelse return false;
    if (value == ' ') return true;
    return value == '\t';
}

fn readLine(blocks: *Blocks, scan_start: Scan) void {
    var scan = scan_start;
    std.debug.assert(scan.offset == scan.start);
    if (blocks.full) return blocks.addLineRaw(&scan);

    // Continue the open blocks the line can: `frames[0..matched_count]` are continued.
    var matched_count: u32 = 1;
    while (matched_count < blocks.frame_count) {
        scan.findNextNonspace();
        switch (blocks.readLineContinues(&scan, matched_count)) {
            .yes => matched_count += 1,
            .no => break,
            .consumed => return,
        }
    }
    const all_matched = matched_count == blocks.frame_count;
    var container = matched_count - 1;
    var started = false;
    var leaf = blocks.frames[container].kind.isCode();

    // Start new blocks in the innermost one continued; each start opens a frame, so this ends
    // within `frame_count_max` passes.
    var pass_count: u32 = 0;
    while (!leaf) {
        pass_count += 1;
        std.debug.assert(pass_count <= frame_count_max);
        scan.findNextNonspace();
        switch (blocks.readLineStart(&scan, container, all_matched)) {
            .none => {
                scan.advanceNextNonspace();
                break;
            },
            .container => {},
            .leaf => leaf = true,
        }
        started = true;
        container = blocks.frame_count - 1;
    }

    if (readLineLazy(.{
        .all_matched = all_matched,
        .started = started,
        .blank = scan.blank(),
        .tip = blocks.frames[blocks.frame_count - 1].kind,
    })) {
        blocks.addLine(&scan);
        blocks.markContent(scan.line_number);
        return;
    }
    blocks.closeTo(container);
    const kind = blocks.frames[container].kind;
    switch (kind) {
        .code_fenced, .code_indented, .paragraph => blocks.addLine(&scan),
        .heading, .thematic_break => {},
        .document, .quote, .list, .item => if (!scan.blank()) {
            if (blocks.addParagraph(scan.line_number)) {
                scan.advanceNextNonspace();
                blocks.addLine(&scan);
            } else {
                blocks.addLineRaw(&scan);
            }
        },
    }
    // A line with a container's marker, as `>` alone, is content though nothing follows it.
    const line_blank = std.mem.indexOfNone(u8, scan.text[scan.start..scan.end], " \t") == null;
    if (readLineContent(.{ .blank = line_blank, .started = started, .kind = kind })) {
        blocks.markContent(scan.line_number);
    }
}

/// Whether the line is a lazy continuation: the open paragraph goes on though not all its
/// containers did, and no block started.
fn readLineLazy(state: LineState) bool {
    if (state.all_matched) return false;
    if (state.started) return false;
    if (state.blank) return false;
    return state.tip == .paragraph;
}

/// Whether the line counts as its blocks' content, for where they end: a block started on it,
/// even an empty one, as `-` alone; any line but a blank one; a blank line in fenced code, but
/// not one in indented code, which may be its end.
fn readLineContent(state: LineContent) bool {
    if (!state.blank) return true;
    if (state.started) return true;
    return state.kind == .code_fenced;
}

/// Whether the line continues the open block `frames[index]`, moving past its prefix if so.
fn readLineContinues(blocks: *Blocks, scan: *Scan, index: u32) Continues {
    std.debug.assert(index < blocks.frame_count);
    const frame = &blocks.frames[index];
    switch (frame.kind) {
        .document, .list => return .yes,
        .quote => {
            if (scan.indentColumns() >= code_indent_columns) return .no;
            if (scan.byteAt(scan.next_nonspace) != '>') return .no;
            scan.advanceNextNonspace();
            scan.advanceBytes(1);
            if (isSpaceOrTab(scan.byteAt(scan.offset))) scan.advanceColumns(1);
            return .yes;
        },
        .item => |content_indent_columns| {
            if (scan.blank()) {
                // An item can start with at most one blank line.
                if (!frame.has_child) return .no;
                scan.advanceNextNonspace();
                return .yes;
            }
            if (scan.indentColumns() < content_indent_columns) return .no;
            scan.advanceColumns(content_indent_columns);
            return .yes;
        },
        .paragraph => return if (scan.blank()) .no else .yes,
        .heading, .thematic_break => return .no,
        .code_fenced => |fence| {
            if (scan.indentColumns() < code_indent_columns) {
                if (readLineContinuesFenceClosing(scan.rest(), fence)) {
                    // The closing fence is the block's last line.
                    blocks.markContent(scan.line_number);
                    blocks.close();
                    return .consumed;
                }
            }
            var indent_columns = fence.indent_columns;
            while (indent_columns > 0) : (indent_columns -= 1) {
                if (!isSpaceOrTab(scan.byteAt(scan.offset))) break;
                scan.advanceColumns(1);
            }
            return .yes;
        },
        .code_indented => {
            if (scan.indentColumns() >= code_indent_columns) {
                scan.advanceColumns(code_indent_columns);
                return .yes;
            }
            if (!scan.blank()) return .no;
            scan.advanceNextNonspace();
            return .yes;
        },
    }
}

/// Whether `text` closes a code block that `fence` opened: a run of its byte at least as long,
/// then only spaces or tabs.
fn readLineContinuesFenceClosing(text: []const u8, fence: Fence) bool {
    const run_len: u32 = @intCast(std.mem.indexOfNone(u8, text, &.{fence.byte}) orelse text.len);
    if (run_len < fence.len) return false;
    return std.mem.indexOfNone(u8, text[run_len..], " \t") == null;
}

/// Starts a block on the line if one begins here, in the spec's order: block quote, ATX
/// heading, fenced code, setext heading, thematic break, list item, indented code.
/// `container` is the innermost block the line continued; `all_matched` says it continued
/// every open block.
fn readLineStart(blocks: *Blocks, scan: *Scan, container: u32, all_matched: bool) Started {
    const rest = scan.rest();
    const indented = scan.indentColumns() >= code_indent_columns;
    if (indented) {
        // Indented code doesn't interrupt a paragraph, even a lazy one.
        if (scan.blank()) return .none;
        if (blocks.frames[blocks.frame_count - 1].kind == .paragraph) return .none;
        return blocks.startCodeIndented(scan, container);
    }
    if (std.mem.startsWith(u8, rest, ">")) return blocks.startQuote(scan, container);
    if (readLineStartHeadingAtxLevel(rest)) |level| {
        return blocks.startHeadingAtx(scan, .{ .container = container, .level = level });
    }
    if (readLineStartFenceLen(rest)) |fence_len| {
        return blocks.startFence(scan, .{ .container = container, .fence_len = fence_len });
    }
    if (blocks.frames[container].kind == .paragraph) {
        if (all_matched) {
            if (readLineStartHeadingSetextLevel(rest)) |level| {
                if (blocks.startHeadingSetext(scan, level)) |started| return started;
            }
        }
    }
    if (readLineStartThematicBreak(rest)) return blocks.startThematicBreak(scan, container);
    if (blocks.startItem(scan, container)) return .container;
    return .none;
}

/// The level of an ATX heading's `#` run: 1 to 6 `#`, then a space, a tab or the line's end.
fn readLineStartHeadingAtxLevel(rest: []const u8) ?u8 {
    const run_len: u32 = @intCast(std.mem.indexOfNone(u8, rest, "#") orelse rest.len);
    if (run_len == 0) return null;
    if (run_len > 6) return null;
    if (run_len < rest.len) {
        if (!isSpaceOrTab(rest[run_len])) return null;
    }
    return @intCast(run_len);
}

/// The length of a code fence's run: 3 or more backticks, with none after on the line, or 3 or
/// more tildes.
fn readLineStartFenceLen(rest: []const u8) ?u32 {
    if (rest.len == 0) return null;
    const byte = rest[0];
    if (std.mem.indexOfScalar(u8, "`~", byte) == null) return null;
    const run_len: u32 = @intCast(std.mem.indexOfNone(u8, rest, &.{byte}) orelse rest.len);
    if (run_len < 3) return null;
    if (byte == '`') {
        if (std.mem.indexOfScalarPos(u8, rest, run_len, '`') != null) return null;
    }
    return run_len;
}

/// The level of a setext heading's underline: `=` for 1, `-` for 2, then spaces or tabs only.
fn readLineStartHeadingSetextLevel(rest: []const u8) ?u8 {
    if (rest.len == 0) return null;
    const byte = rest[0];
    const level: u8 = switch (byte) {
        '=' => 1,
        '-' => 2,
        else => return null,
    };
    const run_len: u32 = @intCast(std.mem.indexOfNone(u8, rest, &.{byte}) orelse rest.len);
    if (std.mem.indexOfNone(u8, rest[run_len..], " \t") != null) return null;
    return level;
}

/// Three or more `*`, `-` or `_`, the same, with spaces or tabs between and nothing else.
fn readLineStartThematicBreak(rest: []const u8) bool {
    if (rest.len == 0) return false;
    const byte = rest[0];
    if (std.mem.indexOfScalar(u8, "*-_", byte) == null) return false;
    var count: u32 = 0;
    for (rest) |other| {
        if (other == byte) {
            count += 1;
            continue;
        }
        if (!isSpaceOrTab(other)) return false;
    }
    return count >= 3;
}

fn startQuote(blocks: *Blocks, scan: *Scan, container: u32) Started {
    if (!blocks.room(container, .container)) return .none;
    scan.advanceNextNonspace();
    scan.advanceBytes(1);
    if (isSpaceOrTab(scan.byteAt(scan.offset))) scan.advanceColumns(1);
    blocks.closeTo(container);
    blocks.addChild(.quote, .quote_open, scan.line_number);
    return .container;
}

fn startHeadingAtx(blocks: *Blocks, scan: *Scan, start: HeadingAtxStart) Started {
    if (!blocks.room(start.container, .leaf)) return .none;
    scan.advanceNextNonspace();
    scan.advanceBytes(start.level);
    blocks.closeTo(start.container);
    const content = startHeadingAtxContent(scan.text, .{ .start = scan.offset, .end = scan.end });
    std.debug.assert(scan.offset <= content.start);
    std.debug.assert(content.start <= content.end);
    std.debug.assert(content.end <= scan.end);
    std.debug.assert(blocks.line_count < line_count_max);
    blocks.lines[blocks.line_count] = .{ .start = content.start, .end = content.end, .spaces = 0 };
    blocks.line_count += 1;
    blocks.addChild(.heading, .{ .heading = .{
        .level = start.level,
        .lines = .{ .first = blocks.line_count - 1, .count = 1 },
    } }, scan.line_number);
    scan.offset = scan.end;
    return .leaf;
}

/// An ATX heading's text: without spaces or tabs at both ends, or a closing run of `#` that
/// is all there is or follows a space or tab.
fn startHeadingAtxContent(text: []const u8, span: Span) Span {
    std.debug.assert(span.start <= span.end);
    const content_start: u32 = @intCast(
        std.mem.indexOfNonePos(u8, text[0..span.end], span.start, " \t") orelse span.end,
    );
    const trimmed = std.mem.trimEnd(u8, text[content_start..span.end], " \t");
    var content_end: u32 = content_start + @as(u32, @intCast(trimmed.len));
    var hashes_start = content_end;
    while (hashes_start > content_start) : (hashes_start -= 1) {
        if (text[hashes_start - 1] != '#') break;
    }
    if (hashes_start == content_end) return .{ .start = content_start, .end = content_end };
    if (hashes_start == content_start) return .{ .start = content_start, .end = content_start };
    if (!isSpaceOrTab(text[hashes_start - 1])) {
        return .{ .start = content_start, .end = content_end };
    }
    content_end = hashes_start;
    while (content_end > content_start) : (content_end -= 1) {
        if (!isSpaceOrTab(text[content_end - 1])) break;
    }
    return .{ .start = content_start, .end = content_end };
}

fn startFence(blocks: *Blocks, scan: *Scan, start: FenceStart) Started {
    if (!blocks.room(start.container, .leaf)) return .none;
    const fence: Fence = .{
        .byte = scan.text[scan.next_nonspace],
        .len = start.fence_len,
        .indent_columns = scan.indentColumns(),
    };
    blocks.closeTo(start.container);
    blocks.addChild(.{ .code_fenced = fence }, .{ .code = .{
        .lines = .{ .first = blocks.line_count, .count = 0 },
        .fenced = true,
    } }, scan.line_number);
    scan.advanceNextNonspace();
    scan.advanceBytes(start.fence_len);
    return .leaf;
}

/// Makes the open paragraph a heading, but for its link reference definitions: if they are all
/// it holds, the underline is no heading's (null); else they stay a paragraph before it.
fn startHeadingSetext(blocks: *Blocks, scan: *Scan, level: u8) ?Started {
    const frame = &blocks.frames[blocks.frame_count - 1];
    std.debug.assert(frame.kind == .paragraph);
    const block = &blocks.blocks[frame.block];
    const lines = block.kind.paragraph;
    const definition_count = blocks.definitionLineCount(lines);
    if (definition_count == lines.count) return null;
    scan.offset = scan.end;
    if (definition_count > 0) {
        if (blocks.room(blocks.frame_count - 2, .leaf)) {
            block.kind.paragraph.count = definition_count;
            const line_number = frame.line_end;
            blocks.close();
            blocks.addChild(.heading, .{ .heading = .{
                .level = level,
                .lines = .{
                    .first = lines.first + definition_count,
                    .count = lines.count - definition_count,
                },
            } }, line_number);
            return .leaf;
        }
        // With no room for a paragraph of definitions, they are the heading's text.
    }
    block.kind = .{ .heading = .{ .level = level, .lines = lines } };
    frame.kind = .heading;
    return .leaf;
}

fn startThematicBreak(blocks: *Blocks, scan: *Scan, container: u32) Started {
    if (!blocks.room(container, .leaf)) return .none;
    blocks.closeTo(container);
    blocks.addChild(.thematic_break, .thematic_break, scan.line_number);
    scan.offset = scan.end;
    return .leaf;
}

fn startCodeIndented(blocks: *Blocks, scan: *Scan, container: u32) Started {
    if (!blocks.room(container, .leaf)) return .none;
    scan.advanceColumns(code_indent_columns);
    blocks.closeTo(container);
    blocks.addChild(.code_indented, .{ .code = .{
        .lines = .{ .first = blocks.line_count, .count = 0 },
        .fenced = false,
    } }, scan.line_number);
    return .leaf;
}

/// Starts a list item, and a list if the item doesn't continue the open one: CommonMark's
/// "list items", with the marker's spaces deciding where the content starts.
fn startItem(blocks: *Blocks, scan: *Scan, container: u32) bool {
    const container_kind = blocks.frames[container].kind;
    const rest = scan.rest();
    const marker = startItemMarker(rest) orelse return false;
    if (rest.len > marker.len) {
        if (!isSpaceOrTab(rest[marker.len])) return false;
    }
    if (container_kind == .paragraph) {
        // An ordered item interrupts a paragraph only if it starts at 1, and an empty item
        // doesn't.
        if (marker.start) |start| {
            if (start != 1) return false;
        }
        if (std.mem.indexOfNone(u8, rest[marker.len..], " \t") == null) return false;
    }
    if (!blocks.room(container, .item)) return false;

    const marker_indent_columns = scan.indentColumns();
    scan.advanceNextNonspace();
    scan.advanceBytes(marker.len);
    const content_indent_columns = marker_indent_columns + startItemPadding(scan, marker.len);

    blocks.closeTo(container);
    const tip = blocks.frames[blocks.frame_count - 1].kind;
    const list_continues = switch (tip) {
        .list => |open_marker| open_marker.byte == marker.marker.byte,
        else => false,
    };
    if (!list_continues) {
        blocks.addChild(.{ .list = marker.marker }, .{ .list_open = .{
            .start = marker.start,
            .tight = true,
        } }, scan.line_number);
    }
    blocks.addChild(.{ .item = content_indent_columns }, .item_open, scan.line_number);
    return true;
}

/// The columns from an item's marker to its content, moving `scan` to the content: the spaces
/// after the marker, unless there are none, five or more (then the content is indented code),
/// or nothing follows; then one space.
fn startItemPadding(scan: *Scan, marker_len: u32) u32 {
    const spaces_start_column = scan.column;
    const spaces_start_offset = scan.offset;
    var spaces_column_count: u32 = 0;
    while (spaces_column_count < 5) {
        if (!isSpaceOrTab(scan.byteAt(scan.offset))) break;
        scan.advanceColumns(1);
        spaces_column_count = scan.column - spaces_start_column;
    }
    const item_blank = scan.byteAt(scan.offset) == null;
    var padding_ok = spaces_column_count >= 1;
    if (spaces_column_count >= 5) padding_ok = false;
    if (item_blank) padding_ok = false;
    if (padding_ok) return marker_len + spaces_column_count;
    scan.column = spaces_start_column;
    scan.offset = spaces_start_offset;
    scan.tab_partly_taken = false;
    if (isSpaceOrTab(scan.byteAt(scan.offset))) scan.advanceColumns(1);
    return marker_len + 1;
}

/// A bullet (`-`, `+`, `*`) or an ordered item's 1 to 9 digits and `.` or `)`.
fn startItemMarker(rest: []const u8) ?ItemMarker {
    if (rest.len == 0) return null;
    if (std.mem.indexOfScalar(u8, "-+*", rest[0]) != null) {
        return .{ .marker = .{ .byte = rest[0] }, .start = null, .len = 1 };
    }
    const digit_count: u32 = @intCast(std.mem.indexOfNone(u8, rest, "0123456789") orelse
        return null);
    if (digit_count == 0) return null;
    if (digit_count > 9) return null;
    if (std.mem.indexOfScalar(u8, ".)", rest[digit_count]) == null) return null;
    // One to nine ASCII digits always fit a `u32`.
    const start = std.fmt.parseInt(u32, rest[0..digit_count], 10) catch unreachable;
    return .{ .marker = .{ .byte = rest[digit_count] }, .start = start, .len = digit_count + 1 };
}

/// Whether there's room to open a block of `kind` in `container`: frames for it, and blocks for
/// each opening, a close for each open frame and each opening, and the paragraph the text falls
/// back to when the list is full. So `block_count + frame_count + 1` never passes the limit.
fn room(blocks: *const Blocks, container: u32, kind: Room) bool {
    std.debug.assert(container < blocks.frame_count);
    if (container + 1 + kind.frameCount() > frame_count_max) return false;
    const block_count_needed = blocks.block_count + 2 * kind.openCount() + blocks.frame_count + 1;
    return block_count_needed <= block_count_max;
}

/// Closes the open blocks inside `frames[container]`, as a new block starts there.
fn closeTo(blocks: *Blocks, container: u32) void {
    std.debug.assert(container < blocks.frame_count);
    while (blocks.frame_count > container + 1) blocks.close();
}

/// Opens a paragraph in the innermost block, if there's room.
fn addParagraph(blocks: *Blocks, line_number: u32) bool {
    if (!blocks.room(blocks.frame_count - 1, .leaf)) return false;
    blocks.addChild(.paragraph, blocks.paragraphEmpty(), line_number);
    return true;
}

/// A paragraph whose lines come next.
fn paragraphEmpty(blocks: *const Blocks) Kind {
    return .{ .paragraph = .{ .first = blocks.line_count, .count = 0 } };
}

/// Adds a block as the innermost open block's child, closing blocks that can't hold it. A list
/// item after its list's last child and a blank line, or a block after one in an item, makes
/// the list loose; a block after one in a document, quote or item keeps it (D3).
fn addChild(blocks: *Blocks, frame_kind: FrameKind, kind: Kind, line_number: u32) void {
    // Each pass closes a frame, and the document holds every kind but an item, which a list
    // holds; so this ends within `frame_count` passes.
    while (!blocks.frames[blocks.frame_count - 1].kind.holds(frame_kind)) {
        std.debug.assert(blocks.frame_count > 1);
        blocks.close();
    }
    const parent_index = blocks.frame_count - 1;
    const parent = &blocks.frames[parent_index];
    const after_blank = parent.childAfterBlank(line_number);
    var blank_before = false;
    if (after_blank) {
        switch (parent.kind) {
            .list => blocks.listLoose(parent_index),
            .item => {
                blocks.listLoose(parent_index - 1);
                blank_before = true;
            },
            .document, .quote => blank_before = true,
            .paragraph, .heading, .thematic_break, .code_fenced, .code_indented => unreachable,
        }
    }
    parent.has_child = true;

    std.debug.assert(blocks.block_count < block_count_max);
    std.debug.assert(blocks.frame_count < frame_count_max);
    const block_index = blocks.block_count;
    blocks.blocks[block_index] = .{ .kind = kind, .blank_before = blank_before };
    blocks.block_count += 1;
    blocks.frames[blocks.frame_count] = .{
        .kind = frame_kind,
        .block = block_index,
        .line_end = line_number,
    };
    blocks.frame_count += 1;
    if (!blocks.full) {
        std.debug.assert(blocks.block_count + blocks.frame_count + 1 <= block_count_max);
    }
}

fn listLoose(blocks: *Blocks, list_index: u32) void {
    const frame = blocks.frames[list_index];
    std.debug.assert(frame.kind == .list);
    blocks.blocks[frame.block].kind.list_open.tight = false;
}

/// Closes the innermost open block. A container's closing mark is added; an indented code
/// block loses its blank last lines.
fn close(blocks: *Blocks) void {
    std.debug.assert(blocks.frame_count > 1);
    blocks.frame_count -= 1;
    const frame = blocks.frames[blocks.frame_count];
    blocks.frames[blocks.frame_count - 1].child_line_end = frame.line_end;
    const closing: Kind = switch (frame.kind) {
        .document => unreachable,
        .quote => .quote_close,
        .list => .{ .list_close = blocks.blocks[frame.block].kind.list_open },
        .item => .item_close,
        .code_indented => return blocks.closeCodeIndented(frame.block),
        .paragraph, .heading, .thematic_break, .code_fenced => return,
    };
    std.debug.assert(blocks.block_count < block_count_max);
    blocks.blocks[blocks.block_count] = .{ .kind = closing };
    blocks.block_count += 1;
}

/// Writes `lines`, of a paragraph or heading, into `buffer`, joined with line breaks, and
/// returns them. They are slices of the text, in order, each but the last before a line break
/// of its own, so they fit in its size.
pub fn linesJoin(
    blocks: *const Blocks,
    lines: Lines,
    buffer: *[text_size_max]u8,
) []const u8 {
    std.debug.assert(blocks.text.len <= buffer.len);
    var joined = std.Io.Writer.fixed(buffer);
    for (blocks.lines[lines.first..][0..lines.count], 0..) |line, index| {
        if (index > 0) joined.writeByte('\n') catch unreachable;
        joined.writeAll(blocks.text[line.start..line.end]) catch unreachable;
    }
    return joined.buffered();
}

/// How many of a paragraph's lines, from its first, are link reference definitions, which
/// CommonMark takes out of it.
pub fn definitionLineCount(blocks: *const Blocks, lines: Lines) u32 {
    var buffer: [text_size_max]u8 = undefined;
    const joined = blocks.linesJoin(lines, &buffer);
    var index: u32 = 0;
    while (index < joined.len) {
        const definition = link_syntax.definitionAt(joined[index..]) orelse break;
        std.debug.assert(definition.end > 0);
        index += definition.end;
    }
    if (index == joined.len) return lines.count;
    // Each definition ends just past a line break.
    const count: u32 = @intCast(std.mem.count(u8, joined[0..index], "\n"));
    std.debug.assert(count < lines.count);
    return count;
}

/// Drops an indented code block's last lines that hold only spaces and tabs.
fn closeCodeIndented(blocks: *Blocks, block_index: u32) void {
    const code = &blocks.blocks[block_index].kind.code;
    while (code.lines.count > 0) : (code.lines.count -= 1) {
        const line = blocks.lines[code.lines.first + code.lines.count - 1];
        if (std.mem.indexOfNone(u8, blocks.text[line.start..line.end], " \t") != null) {
            break;
        }
    }
}

/// Marks the line as content of every open block, for where blocks end.
fn markContent(blocks: *Blocks, line_number: u32) void {
    for (blocks.frames[0..blocks.frame_count]) |*frame| frame.line_end = line_number;
}

/// Adds the rest of the line to the innermost open block, a paragraph or code block.
fn addLine(blocks: *Blocks, scan: *Scan) void {
    var spaces: u8 = 0;
    var start = scan.offset;
    if (scan.tab_partly_taken) {
        // The rest of a tab partly taken as indentation is spaces.
        spaces = @intCast(4 - scan.column % 4);
        start += 1;
    }
    std.debug.assert(blocks.line_count < line_count_max);
    std.debug.assert(start <= scan.end);
    blocks.lines[blocks.line_count] = .{
        .start = start,
        .end = scan.end,
        .spaces = spaces,
    };
    blocks.line_count += 1;
    const block = &blocks.blocks[blocks.frames[blocks.frame_count - 1].block];
    switch (block.kind) {
        .paragraph => |*lines| lines.count += 1,
        .code => |*code| code.lines.count += 1,
        else => unreachable,
    }
}

/// Past the block limit: every line is a line of one last paragraph in the document.
fn addLineRaw(blocks: *Blocks, scan: *Scan) void {
    if (!blocks.full) {
        blocks.full = true;
        while (blocks.frame_count > 1) blocks.close();
        blocks.addChild(.paragraph, blocks.paragraphEmpty(), scan.line_number);
    }
    scan.offset = scan.start;
    scan.column = 0;
    scan.tab_partly_taken = false;
    scan.findNextNonspace();
    scan.advanceNextNonspace();
    blocks.addLine(scan);
}

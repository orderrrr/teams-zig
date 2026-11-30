//! A message's Markdown read into blocks, as the CommonMark 0.31.2 spec's appendix "A parsing
//! strategy" reads them: each line first continues the open containers it can (block quotes,
//! list items), then may start new blocks, and what is left is a paragraph's line, a code
//! block's line or a lazy continuation of the open paragraph. The blocks come out in order as
//! a flat list of opening and closing marks and leaf blocks, whose lines point into the text.
//! Raw HTML blocks are not read (the owner's D6): their lines are paragraphs, escaped later.

const std = @import("std");

/// The longest text read; `send` takes no more.
pub const text_size_max = 16 * 1024;
/// A line takes at least its line break, so the text holds no more lines than this.
pub const line_count_max = text_size_max + 1;
/// The most blocks, counting each container's opening and closing; past it, the rest of the
/// text is one paragraph.
pub const block_count_max = 16 * 1024;
/// How deep containers nest; a container past it is text.
pub const depth_max = 32;
/// Columns of indentation that make a line indented code.
const code_indent = 4;

comptime {
    std.debug.assert(text_size_max < std.math.maxInt(u32));
    std.debug.assert(block_count_max < std.math.maxInt(u32));
}

blocks: [block_count_max]Block = undefined,
block_count: u32 = 0,
lines: [line_count_max]Line = undefined,
line_count: u32 = 0,
/// The open blocks, the document first and the innermost last, while reading.
frames: [depth_max + 2]Frame = undefined,
frame_count: u32 = 0,
/// The block list is nearly full: the rest of the text is lines of one paragraph.
full: bool = false,

/// A block, or one end of a container, in the order they come.
pub const Block = struct {
    kind: Kind,
    /// A blank line came before this block, which is the document's (the owner's D3).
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
    ordered: bool,
    start: u32,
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

    fn holdsItems(kind: FrameKind) bool {
        return kind == .list;
    }

    fn holdsBlocks(kind: FrameKind) bool {
        return switch (kind) {
            .document, .quote, .item => true,
            .list, .paragraph, .heading, .thematic_break, .code_fenced, .code_indented => false,
        };
    }
};

/// What a list's items start with: the same marker continues the list.
const ListMarker = struct {
    ordered: bool,
    /// The bullet, or the delimiter after an ordered item's number.
    byte: u8,
};

const Fence = struct {
    byte: u8,
    len: u32,
    /// Columns of the opening fence's indentation, taken off each content line.
    indent: u32,
};

const Blocks = @This();

/// Reads `text` into blocks.
pub fn read(blocks: *Blocks, text: []const u8) void {
    std.debug.assert(text.len <= text_size_max);
    blocks.* = .{};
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
        const line_end: u32 = if (end > start and text[end - 1] == '\r') end - 1 else end;
        line_number += 1;
        blocks.readLine(.{ .text = text, .start = start, .end = line_end, .number = line_number });
        start = end + 1;
    }
    while (blocks.frame_count > 1) blocks.close();
    std.debug.assert(blocks.frame_count == 1);
}

/// A line, and how far its start has been read.
const Scan = struct {
    text: []const u8,
    start: u32,
    end: u32,
    number: u32,
    offset: u32 = 0,
    column: u32 = 0,
    tab_partly_taken: bool = false,
    next_nonspace: u32 = 0,
    next_nonspace_column: u32 = 0,
    indent: u32 = 0,
    blank: bool = false,

    fn byteAt(scan: *const Scan, index: u32) ?u8 {
        if (index >= scan.end) return null;
        return scan.text[index];
    }

    fn rest(scan: *const Scan) []const u8 {
        return scan.text[scan.next_nonspace..scan.end];
    }

    fn findNextNonspace(scan: *Scan) void {
        var index = scan.offset;
        var column = scan.column;
        while (index < scan.end) {
            switch (scan.text[index]) {
                ' ' => column += 1,
                '\t' => column += 4 - column % 4,
                else => break,
            }
            index += 1;
        }
        scan.next_nonspace = index;
        scan.next_nonspace_column = column;
        scan.indent = column - scan.column;
        scan.blank = index == scan.end;
    }

    fn advanceNextNonspace(scan: *Scan) void {
        scan.offset = scan.next_nonspace;
        scan.column = scan.next_nonspace_column;
        scan.tab_partly_taken = false;
    }

    /// Moves past `count` bytes, or with `by_columns`, `count` columns, of which a tab may be
    /// partly taken.
    fn advance(scan: *Scan, count_wanted: u32, by_columns: bool) void {
        var count = count_wanted;
        while (count > 0) {
            const byte = scan.byteAt(scan.offset) orelse break;
            if (byte != '\t') {
                scan.tab_partly_taken = false;
                scan.offset += 1;
                scan.column += 1;
                count -= 1;
                continue;
            }
            const columns_to_tab = 4 - scan.column % 4;
            if (!by_columns) {
                scan.tab_partly_taken = false;
                scan.column += columns_to_tab;
                scan.offset += 1;
                count -= 1;
                continue;
            }
            scan.tab_partly_taken = columns_to_tab > count;
            const columns = @min(columns_to_tab, count);
            scan.column += columns;
            if (!scan.tab_partly_taken) scan.offset += 1;
            count -= columns;
        }
    }
};

fn isSpaceOrTab(byte: ?u8) bool {
    const value = byte orelse return false;
    return value == ' ' or value == '\t';
}

fn readLine(blocks: *Blocks, scan_start: Scan) void {
    var scan = scan_start;
    scan.offset = scan.start;
    if (blocks.full) return blocks.addLineRaw(&scan);
    // A line with a container's marker, as `>` alone, is content though nothing follows it.
    const line_blank = std.mem.indexOfNone(u8, scan.text[scan.start..scan.end], " \t") == null;

    // Continue the open blocks the line can.
    var matched: u32 = 1;
    while (matched < blocks.frame_count) {
        scan.findNextNonspace();
        switch (blocks.readLineContinues(&scan, matched)) {
            .yes => matched += 1,
            .no => break,
            .consumed => return,
        }
    }
    const all_matched = matched == blocks.frame_count;
    var container = matched - 1;
    var started = false;
    var leaf = blocks.frames[container].kind.isCode();

    // Start new blocks in the innermost one continued.
    while (!leaf) {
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

    const tip = blocks.frames[blocks.frame_count - 1].kind;
    if (!all_matched and !started and !scan.blank and tip == .paragraph) {
        // A lazy continuation line: the paragraph goes on though its containers didn't.
        blocks.addLine(&scan);
        blocks.markContent(scan.number);
        return;
    }
    blocks.closeTo(container);
    const kind = blocks.frames[container].kind;
    switch (kind) {
        .code_fenced, .code_indented, .paragraph => blocks.addLine(&scan),
        .heading, .thematic_break => {},
        .document, .quote, .list, .item => if (!scan.blank) {
            if (blocks.openChild(.paragraph, scan.number)) {
                scan.advanceNextNonspace();
                blocks.addLine(&scan);
            } else {
                blocks.addLineRaw(&scan);
            }
        },
    }
    // A block started here is content, even if empty, as `-` alone is; so is a blank line in
    // fenced code, but not one in indented code, which may be its end.
    if (!line_blank or started or kind == .code_fenced) blocks.markContent(scan.number);
}

const Continues = enum { yes, no, consumed };

/// Whether the line continues the open block `frames[index]`, moving past its prefix if so.
fn readLineContinues(blocks: *Blocks, scan: *Scan, index: u32) Continues {
    const frame = &blocks.frames[index];
    switch (frame.kind) {
        .document, .list => return .yes,
        .quote => {
            if (scan.indent >= code_indent) return .no;
            if (scan.byteAt(scan.next_nonspace) != '>') return .no;
            scan.advanceNextNonspace();
            scan.advance(1, false);
            if (isSpaceOrTab(scan.byteAt(scan.offset))) scan.advance(1, true);
            return .yes;
        },
        .item => |content_indent| {
            if (scan.blank) {
                // An item can start with at most one blank line.
                if (!frame.has_child) return .no;
                scan.advanceNextNonspace();
                return .yes;
            }
            if (scan.indent < content_indent) return .no;
            scan.advance(content_indent, true);
            return .yes;
        },
        .paragraph => return if (scan.blank) .no else .yes,
        .heading, .thematic_break => return .no,
        .code_fenced => |fence| {
            if (scan.indent < code_indent) {
                if (fenceClosing(scan.rest(), fence)) {
                    // The closing fence is the block's last line.
                    blocks.markContent(scan.number);
                    blocks.close();
                    return .consumed;
                }
            }
            var indent = fence.indent;
            while (indent > 0) : (indent -= 1) {
                if (!isSpaceOrTab(scan.byteAt(scan.offset))) break;
                scan.advance(1, true);
            }
            return .yes;
        },
        .code_indented => {
            if (scan.indent >= code_indent) {
                scan.advance(code_indent, true);
                return .yes;
            }
            if (!scan.blank) return .no;
            scan.advanceNextNonspace();
            return .yes;
        },
    }
}

/// Whether `text` closes a code block that `fence` opened: a run of its byte at least as long,
/// then only spaces or tabs.
fn fenceClosing(text: []const u8, fence: Fence) bool {
    const run_len = std.mem.indexOfNone(u8, text, &.{fence.byte}) orelse text.len;
    if (run_len < fence.len) return false;
    return std.mem.indexOfNone(u8, text[run_len..], " \t") == null;
}

const Started = enum { none, container, leaf };

/// Starts a block on the line if one begins here, in the spec's order: block quote, ATX
/// heading, fenced code, setext heading, thematic break, list item, indented code.
/// `container` is the innermost block the line continued; `all_matched` says it continued
/// every open block.
fn readLineStart(blocks: *Blocks, scan: *Scan, container: u32, all_matched: bool) Started {
    const rest = scan.rest();
    const indented = scan.indent >= code_indent;
    const paragraph_matched = blocks.frames[container].kind == .paragraph;
    if (!indented) {
        if (std.mem.startsWith(u8, rest, ">")) return blocks.startQuote(scan, container);
        if (headingAtxLevel(rest)) |level| return blocks.startHeadingAtx(scan, container, level);
        if (fenceOpening(rest)) |fence_len| return blocks.startFence(scan, container, fence_len);
        if (paragraph_matched) {
            if (all_matched) {
                if (headingSetextLevel(rest)) |level| return blocks.startHeadingSetext(scan, level);
            }
        }
        if (thematicBreak(rest)) return blocks.startThematicBreak(scan, container);
    }
    if (!indented or blocks.frames[container].kind == .list) {
        if (blocks.startItem(scan, container)) return .container;
    }
    if (indented) {
        if (!scan.blank) {
            if (blocks.frames[blocks.frame_count - 1].kind != .paragraph) {
                return blocks.startCodeIndented(scan, container);
            }
        }
    }
    return .none;
}

fn startQuote(blocks: *Blocks, scan: *Scan, container: u32) Started {
    if (!blocks.room(container, .container)) return .none;
    scan.advanceNextNonspace();
    scan.advance(1, false);
    if (isSpaceOrTab(scan.byteAt(scan.offset))) scan.advance(1, true);
    blocks.closeTo(container);
    blocks.addChild(.quote, scan.number);
    return .container;
}

fn startHeadingAtx(blocks: *Blocks, scan: *Scan, container: u32, level: u8) Started {
    if (!blocks.room(container, .leaf)) return .none;
    scan.advanceNextNonspace();
    scan.advance(level, false);
    blocks.closeTo(container);
    const content = headingAtxContent(scan.text, scan.offset, scan.end);
    blocks.addChild(.heading, scan.number);
    blocks.lines[blocks.line_count] = .{ .start = content.start, .end = content.end, .spaces = 0 };
    blocks.line_count += 1;
    const block = &blocks.blocks[blocks.frames[blocks.frame_count - 1].block];
    block.kind = .{ .heading = .{
        .level = level,
        .lines = .{ .first = blocks.line_count - 1, .count = 1 },
    } };
    scan.offset = scan.end;
    return .leaf;
}

fn startFence(blocks: *Blocks, scan: *Scan, container: u32, fence_len: u32) Started {
    if (!blocks.room(container, .leaf)) return .none;
    const fence: Fence = .{
        .byte = scan.text[scan.next_nonspace],
        .len = fence_len,
        .indent = scan.indent,
    };
    blocks.closeTo(container);
    blocks.addChild(.{ .code_fenced = fence }, scan.number);
    scan.advanceNextNonspace();
    scan.advance(fence_len, false);
    return .leaf;
}

fn startHeadingSetext(blocks: *Blocks, scan: *Scan, level: u8) Started {
    const frame = &blocks.frames[blocks.frame_count - 1];
    std.debug.assert(frame.kind == .paragraph);
    const block = &blocks.blocks[frame.block];
    const lines = block.kind.paragraph;
    block.kind = .{ .heading = .{ .level = level, .lines = lines } };
    frame.kind = .heading;
    scan.offset = scan.end;
    return .leaf;
}

fn startThematicBreak(blocks: *Blocks, scan: *Scan, container: u32) Started {
    if (!blocks.room(container, .leaf)) return .none;
    blocks.closeTo(container);
    blocks.addChild(.thematic_break, scan.number);
    scan.offset = scan.end;
    return .leaf;
}

fn startCodeIndented(blocks: *Blocks, scan: *Scan, container: u32) Started {
    if (!blocks.room(container, .leaf)) return .none;
    scan.advance(code_indent, true);
    blocks.closeTo(container);
    blocks.addChild(.code_indented, scan.number);
    return .leaf;
}

/// Starts a list item, and a list if the item doesn't continue the open one: CommonMark's
/// "list items", with the marker's spaces deciding where the content starts.
fn startItem(blocks: *Blocks, scan: *Scan, container: u32) bool {
    if (scan.indent >= code_indent) return false;
    const container_kind = blocks.frames[container].kind;
    const rest = scan.rest();
    const marker = itemMarker(rest) orelse return false;
    // An ordered item interrupts a paragraph only if it starts at 1.
    if (container_kind == .paragraph) {
        if (marker.ordered) {
            if (marker.start != 1) return false;
        }
    }
    if (rest.len > marker.len) {
        if (!isSpaceOrTab(rest[marker.len])) return false;
    }
    // An empty item doesn't interrupt a paragraph.
    if (container_kind == .paragraph) {
        if (std.mem.indexOfNone(u8, rest[marker.len..], " \t") == null) return false;
    }
    // An item and maybe its list.
    if (!blocks.room(container + 1, .container)) return false;

    const marker_indent = scan.indent;
    scan.advanceNextNonspace();
    scan.advance(marker.len, true);
    const spaces_start_column = scan.column;
    const spaces_start_offset = scan.offset;
    while (true) {
        scan.advance(1, true);
        if (scan.column - spaces_start_column >= 5) break;
        if (!isSpaceOrTab(scan.byteAt(scan.offset))) break;
    }
    const item_blank = scan.byteAt(scan.offset) == null;
    const spaces_after_marker = scan.column - spaces_start_column;
    var padding: u32 = marker.len + spaces_after_marker;
    if (spaces_after_marker >= 5 or spaces_after_marker < 1 or item_blank) {
        // Content starts one space after the marker; the rest is the content's indentation.
        padding = marker.len + 1;
        scan.column = spaces_start_column;
        scan.offset = spaces_start_offset;
        scan.tab_partly_taken = false;
        if (isSpaceOrTab(scan.byteAt(scan.offset))) scan.advance(1, true);
    }

    blocks.closeTo(container);
    const list_marker: ListMarker = .{ .ordered = marker.ordered, .byte = marker.byte };
    const tip = blocks.frames[blocks.frame_count - 1].kind;
    const list_continues = switch (tip) {
        .list => |list_open| list_open.ordered == list_marker.ordered and
            list_open.byte == list_marker.byte,
        else => false,
    };
    if (!list_continues) {
        blocks.addChild(.{ .list = list_marker }, scan.number);
        const block = &blocks.blocks[blocks.frames[blocks.frame_count - 1].block];
        block.kind = .{ .list_open = .{
            .ordered = marker.ordered,
            .start = marker.start,
            .tight = true,
        } };
    }
    blocks.addChild(.{ .item = marker_indent + padding }, scan.number);
    return true;
}

const ItemMarker = struct {
    ordered: bool,
    byte: u8,
    start: u32,
    len: u32,
};

/// A bullet (`-`, `+`, `*`) or an ordered item's 1 to 9 digits and `.` or `)`.
fn itemMarker(rest: []const u8) ?ItemMarker {
    if (rest.len == 0) return null;
    if (std.mem.indexOfScalar(u8, "-+*", rest[0]) != null) {
        return .{ .ordered = false, .byte = rest[0], .start = 0, .len = 1 };
    }
    const digit_count = std.mem.indexOfNone(u8, rest, "0123456789") orelse return null;
    if (digit_count == 0) return null;
    if (digit_count > 9) return null;
    if (std.mem.indexOfScalar(u8, ".)", rest[digit_count]) == null) return null;
    const start = std.fmt.parseInt(u32, rest[0..digit_count], 10) catch unreachable;
    return .{
        .ordered = true,
        .byte = rest[digit_count],
        .start = start,
        .len = @intCast(digit_count + 1),
    };
}

/// The level of an ATX heading's `#` run: 1 to 6 `#`, then a space, a tab or the line's end.
fn headingAtxLevel(rest: []const u8) ?u8 {
    const run_len = std.mem.indexOfNone(u8, rest, "#") orelse rest.len;
    if (run_len == 0) return null;
    if (run_len > 6) return null;
    if (run_len < rest.len) {
        if (!isSpaceOrTab(rest[run_len])) return null;
    }
    return @intCast(run_len);
}

/// An ATX heading's text: without spaces or tabs at both ends, or a closing run of `#` that
/// is all there is or follows a space or tab.
fn headingAtxContent(text: []const u8, start: u32, end: u32) Line {
    std.debug.assert(start <= end);
    const content_start: u32 = @intCast(
        std.mem.indexOfNonePos(u8, text[0..end], start, " \t") orelse end,
    );
    var content_end: u32 = @intCast(std.mem.trimEnd(u8, text[content_start..end], " \t").len);
    content_end += content_start;
    var hashes_start = content_end;
    while (hashes_start > content_start) : (hashes_start -= 1) {
        if (text[hashes_start - 1] != '#') break;
    }
    if (hashes_start < content_end) {
        if (hashes_start == content_start) {
            content_end = content_start;
        } else if (isSpaceOrTab(text[hashes_start - 1])) {
            content_end = hashes_start;
            while (content_end > content_start) : (content_end -= 1) {
                if (!isSpaceOrTab(text[content_end - 1])) break;
            }
        }
    }
    return .{ .start = content_start, .end = content_end, .spaces = 0 };
}

/// The length of a code fence's run: 3 or more backticks, with none after on the line, or 3 or
/// more tildes.
fn fenceOpening(rest: []const u8) ?u32 {
    if (rest.len == 0) return null;
    const byte = rest[0];
    if (byte != '`') {
        if (byte != '~') return null;
    }
    const run_len: u32 = @intCast(std.mem.indexOfNone(u8, rest, &.{byte}) orelse rest.len);
    if (run_len < 3) return null;
    if (byte == '`') {
        if (std.mem.indexOfScalarPos(u8, rest, run_len, '`') != null) return null;
    }
    return run_len;
}

/// The level of a setext heading's underline: `=` for 1, `-` for 2, then spaces or tabs only.
fn headingSetextLevel(rest: []const u8) ?u8 {
    if (rest.len == 0) return null;
    const byte = rest[0];
    const level: u8 = switch (byte) {
        '=' => 1,
        '-' => 2,
        else => return null,
    };
    const run_len = std.mem.indexOfNone(u8, rest, &.{byte}) orelse rest.len;
    if (std.mem.indexOfNone(u8, rest[run_len..], " \t") != null) return null;
    return level;
}

/// Three or more `*`, `-` or `_`, the same, with spaces or tabs between and nothing else.
fn thematicBreak(rest: []const u8) bool {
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

/// Whether there's room to open a block of `kind` in `container`: a frame, with one left over
/// for a paragraph if it's a container, and blocks for each open frame's close, one more
/// opening, and the paragraph the text falls back to when the list is full.
fn room(blocks: *const Blocks, container: u32, kind: Room) bool {
    const frames_needed: u32 = switch (kind) {
        .container => 2,
        .leaf => 1,
    };
    if (container + 1 + frames_needed > blocks.frames.len) return false;
    return blocks.block_count + blocks.frame_count + 3 <= block_count_max;
}

const Room = enum { container, leaf };

/// Closes the open blocks inside `frames[container]`, as a new block starts there.
fn closeTo(blocks: *Blocks, container: u32) void {
    while (blocks.frame_count > container + 1) blocks.close();
}

/// Opens a paragraph in the innermost block, if there's room.
fn openChild(blocks: *Blocks, kind: FrameKind, line_number: u32) bool {
    if (!blocks.room(blocks.frame_count - 1, .leaf)) return false;
    blocks.addChild(kind, line_number);
    return true;
}

/// Adds a block of `kind` as the innermost open block's child, closing blocks that can't hold
/// it. A list item that follows its list's last child after a blank line, or a block that does
/// in an item, makes the list loose; a block after a blank line in the document keeps it (D3).
fn addChild(blocks: *Blocks, kind: FrameKind, line_number: u32) void {
    while (true) {
        const parent = blocks.frames[blocks.frame_count - 1].kind;
        const fits = if (kind == .item) parent.holdsItems() else parent.holdsBlocks();
        if (fits) break;
        blocks.close();
    }
    const parent_index = blocks.frame_count - 1;
    const parent = &blocks.frames[parent_index];
    const after_blank = if (parent.child_line_end) |end| end + 1 < line_number else false;
    if (after_blank) {
        switch (parent.kind) {
            .list => blocks.listLoose(parent_index),
            .item => blocks.listLoose(parent_index - 1),
            else => {},
        }
    }
    parent.has_child = true;

    std.debug.assert(blocks.block_count < block_count_max);
    const block_index = blocks.block_count;
    blocks.blocks[block_index] = .{
        .kind = switch (kind) {
            .document => unreachable,
            .quote => .quote_open,
            .list => .{ .list_open = .{ .ordered = false, .start = 0, .tight = true } },
            .item => .item_open,
            .paragraph => .{ .paragraph = .{ .first = blocks.line_count, .count = 0 } },
            .heading => .{ .heading = .{ .level = 0, .lines = .{ .first = 0, .count = 0 } } },
            .thematic_break => .thematic_break,
            .code_fenced => .{ .code = .{
                .lines = .{ .first = blocks.line_count, .count = 0 },
                .fenced = true,
            } },
            .code_indented => .{ .code = .{
                .lines = .{ .first = blocks.line_count, .count = 0 },
                .fenced = false,
            } },
        },
        .blank_before = after_blank and parent.kind == .document,
    };
    blocks.block_count += 1;
    std.debug.assert(blocks.frame_count < blocks.frames.len);
    blocks.frames[blocks.frame_count] = .{
        .kind = kind,
        .block = block_index,
        .line_end = line_number,
    };
    blocks.frame_count += 1;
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
    const parent = &blocks.frames[blocks.frame_count - 1];
    parent.child_line_end = frame.line_end;
    const closing: ?Kind = switch (frame.kind) {
        .document => unreachable,
        .quote => .quote_close,
        .list => .{ .list_close = blocks.blocks[frame.block].kind.list_open },
        .item => .item_close,
        .code_indented => blk: {
            const code = &blocks.blocks[frame.block].kind.code;
            while (code.lines.count > 0) {
                const line = blocks.lines[code.lines.first + code.lines.count - 1];
                if (line.spaces == 0 and line.start == line.end) {
                    code.lines.count -= 1;
                    continue;
                }
                break;
            }
            break :blk null;
        },
        .paragraph, .heading, .thematic_break, .code_fenced => null,
    };
    if (closing) |kind| {
        std.debug.assert(blocks.block_count < block_count_max);
        blocks.blocks[blocks.block_count] = .{ .kind = kind };
        blocks.block_count += 1;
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
    blocks.lines[blocks.line_count] = .{
        .start = @min(start, scan.end),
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
        std.debug.assert(blocks.block_count < block_count_max);
        blocks.addChild(.paragraph, scan.number);
    }
    scan.offset = scan.start;
    scan.findNextNonspace();
    scan.advanceNextNonspace();
    blocks.addLine(scan);
}

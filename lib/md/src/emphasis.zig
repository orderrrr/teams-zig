//! Which runs of `*`, `_` and `~~` on a line pair up as bold, italic and strike, as CommonMark
//! 0.31.2's "process emphasis" decides, with `~~` for strike as pandoc reads it: each closer,
//! left to right, takes the nearest opener it may, so pairs always nest.

const std = @import("std");

/// The most marker runs read on a line; past it, a run is text. It bounds the memory on the
/// stack; a line of `send`'s 16 KiB rarely holds a hundred.
pub const run_count_max = 1024;
/// The most pairs made on a line; past it, the runs left are text. Each pair takes at least
/// one byte from two runs.
pub const pair_count_max = 2048;

pub const none = std.math.maxInt(u32);

pub const Kind = enum {
    bold,
    italic,
    strike,

    pub fn tagName(kind: Kind) []const u8 {
        return switch (kind) {
            .bold => "b",
            .italic => "i",
            .strike => "s",
        };
    }
};

/// A run of `*`, `_` or `~~` that can open or close, and what the pairing made of it: the tags
/// it closes, then `len_left` bytes of text, then the tags it opens.
pub const Run = struct {
    start: u32,
    len: u32,
    byte: u8,
    can_open: bool,
    can_close: bool,
    /// Bytes of the run no pair took; they are text.
    len_left: u32,
    /// The runs before and after it still in play, as `process` reads them.
    before: u32 = none,
    after: u32 = none,
    /// The pairs it closes, innermost first, as a list through `Pair.closes_next`.
    closes_first: u32 = none,
    closes_last: u32 = none,
    /// The pairs it opens, outermost first, as a list through `Pair.opens_next`.
    opens_first: u32 = none,
};

/// A pair of runs: what it marks, and the next pair on its opener's and its closer's lists.
pub const Pair = struct {
    kind: Kind,
    opens_next: u32,
    closes_next: u32 = none,
};

/// A line's runs, by where they start, and their pairs.
pub const Emphasis = struct {
    runs: [run_count_max]Run = undefined,
    runs_count: u32 = 0,
    pairs: [pair_count_max]Pair = undefined,
    pairs_count: u32 = 0,

    /// The runs of one stretch the pairing reads apart: the line outside links, or one link's
    /// text. A run in one never pairs with a run in another.
    pub const Chain = struct {
        first: u32 = none,
        last: u32 = none,
    };

    /// Adds the run of `line[start..end]` to `chain` if it can open or close; past
    /// `run_count_max` it stays text.
    pub fn add(emphasis: *Emphasis, chain: *Chain, line: []const u8, start: u32, end: u32) void {
        std.debug.assert(start < end);
        std.debug.assert(end <= line.len);
        const byte = line[start];
        std.debug.assert(std.mem.indexOfScalar(u8, "*_~", byte) != null);
        std.debug.assert(std.mem.indexOfNone(u8, line[start..end], &.{byte}) == null);
        if (emphasis.runs_count > 0) {
            std.debug.assert(emphasis.runs[emphasis.runs_count - 1].start < start);
        }
        // Strike takes `~~`; a `~` alone is text.
        if (byte == '~') {
            if (end - start < 2) return;
        }
        const flank = flanking(line, start, end);
        if (!flank.can_open) {
            if (!flank.can_close) return;
        }
        if (emphasis.runs_count == run_count_max) return;
        const index = emphasis.runs_count;
        emphasis.runs[index] = .{
            .start = start,
            .len = end - start,
            .byte = byte,
            .can_open = flank.can_open,
            .can_close = flank.can_close,
            .len_left = end - start,
            .before = chain.last,
        };
        emphasis.runs_count += 1;
        if (chain.last == none) {
            chain.first = index;
        } else {
            emphasis.runs[chain.last].after = index;
        }
        chain.last = index;
    }

    /// Pairs the runs of `chain`: CommonMark's "process emphasis", with the stack bottom at the
    /// chain's start.
    pub fn process(emphasis: *Emphasis, chain: Chain) void {
        // Where the search for an opener stops, by the closer's byte, whether it can open, and
        // its length mod 3: past a closer that found no opener, the next like it can't either.
        var openers_bottom: [3][2][3]u32 = @splat(@splat(@splat(none)));
        var closer = chain.first;
        while (closer != none) {
            const run = &emphasis.runs[closer];
            if (!run.can_close) {
                closer = run.after;
                continue;
            }
            const bottoms = &openers_bottom[byteIndex(run.byte)][@intFromBool(run.can_open)];
            const bottom = &bottoms[run.len % 3];
            const opener = emphasis.openerFind(closer, bottom.*);
            if (opener == none) {
                bottom.* = run.before;
                const after = run.after;
                if (!run.can_open) emphasis.remove(closer);
                closer = after;
                continue;
            }
            if (emphasis.pairs_count == pair_count_max) return;
            emphasis.pair(opener, closer);
            if (run.len_left == 0) {
                const after = run.after;
                emphasis.remove(closer);
                closer = after;
            }
        }
    }

    /// The nearest run before `closer`, above `bottom`, that it may close, or `none`.
    fn openerFind(emphasis: *const Emphasis, closer: u32, bottom: u32) u32 {
        const run = emphasis.runs[closer];
        var opener = run.before;
        while (opener != none) : (opener = emphasis.runs[opener].before) {
            if (opener == bottom) return none;
            const candidate = emphasis.runs[opener];
            if (candidate.byte != run.byte) continue;
            if (!candidate.can_open) continue;
            if (!pairAllowed(candidate, run)) continue;
            return opener;
        }
        return none;
    }

    /// Pairs `opener` and `closer`: two bytes of each make bold or strike, one italic. The runs
    /// between them are text from now on.
    fn pair(emphasis: *Emphasis, opener: u32, closer: u32) void {
        const open = &emphasis.runs[opener];
        const close = &emphasis.runs[closer];
        std.debug.assert(open.start < close.start);
        std.debug.assert(open.byte == close.byte);
        const kind: Kind = if (open.byte == '~')
            .strike
        else if (open.len_left >= 2 and close.len_left >= 2)
            .bold
        else
            .italic;
        const used: u32 = if (kind == .italic) 1 else 2;
        std.debug.assert(open.len_left >= used);
        std.debug.assert(close.len_left >= used);

        const index = emphasis.pairs_count;
        emphasis.pairs_count += 1;
        // Opened later means further out, so it goes first.
        emphasis.pairs[index] = .{ .kind = kind, .opens_next = open.opens_first };
        open.opens_first = index;
        // Closed later means further out, so it goes last.
        if (close.closes_last == none) {
            close.closes_first = index;
        } else {
            emphasis.pairs[close.closes_last].closes_next = index;
        }
        close.closes_last = index;

        open.len_left -= used;
        close.len_left -= used;
        open.after = closer;
        close.before = opener;
        if (open.len_left == 0) emphasis.remove(opener);
    }

    /// Takes `index` out of the runs still in play.
    fn remove(emphasis: *Emphasis, index: u32) void {
        const run = emphasis.runs[index];
        if (run.before != none) emphasis.runs[run.before].after = run.after;
        if (run.after != none) emphasis.runs[run.after].before = run.before;
    }
};

/// Whether `closer` may close `opener`: strike needs two `~` left on each; then CommonMark's
/// rule of 3, so `*foo**bar*` is one italic (pandoc applies it to `~~` too).
fn pairAllowed(opener: Run, closer: Run) bool {
    if (opener.byte == '~') {
        if (opener.len_left < 2) return false;
        if (closer.len_left < 2) return false;
    }
    const either_both = opener.can_close or closer.can_open;
    if (!either_both) return true;
    if ((opener.len + closer.len) % 3 != 0) return true;
    if (opener.len % 3 != 0) return false;
    return closer.len % 3 == 0;
}

fn byteIndex(byte: u8) usize {
    return switch (byte) {
        '*' => 0,
        '_' => 1,
        '~' => 2,
        else => unreachable,
    };
}

/// Whether the run `line[start..end]` can open and close, by CommonMark's flanking rules: the
/// bytes on each side, with the line's ends as spaces. `_` also may not open or close inside a
/// word. A byte past ASCII counts as a letter. `~~`, as pandoc reads it, needs only no space on
/// the side it marks.
fn flanking(line: []const u8, start: u32, end: u32) struct { can_open: bool, can_close: bool } {
    const before: u8 = if (start == 0) ' ' else line[start - 1];
    const after: u8 = if (end == line.len) ' ' else line[end];
    if (line[start] == '~') {
        return .{
            .can_open = !std.ascii.isWhitespace(after),
            .can_close = !std.ascii.isWhitespace(before),
        };
    }
    const left = flankingSide(after, before);
    const right = flankingSide(before, after);
    if (line[start] != '_') return .{ .can_open = left, .can_close = right };
    return .{
        .can_open = left and (!right or std.ascii.isPunctuation(before)),
        .can_close = right and (!left or std.ascii.isPunctuation(after)),
    };
}

/// Whether a run flanks toward `inner`, the byte on the side it would mark, with `outer` the
/// byte on the other side: `inner` isn't a space, and if it's punctuation, `outer` is a space
/// or punctuation.
fn flankingSide(inner: u8, outer: u8) bool {
    if (std.ascii.isWhitespace(inner)) return false;
    if (!std.ascii.isPunctuation(inner)) return true;
    return std.ascii.isWhitespace(outer) or std.ascii.isPunctuation(outer);
}

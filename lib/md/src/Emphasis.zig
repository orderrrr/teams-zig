//! The runs of `*`, `_` and `~~` on one line, and how they pair as bold, italic and strike, as
//! CommonMark 0.31.2's "process emphasis" decides, with `~~` for strike as pandoc reads it: each
//! closer, left to right, takes the nearest opener it may, so pairs always nest.

const std = @import("std");

/// The most runs read on a line; past it, a run is text. It bounds the stack; a line of `send`'s
/// 16 KiB rarely holds a hundred.
pub const run_count_max = 1024;
/// The most pairs made on a line; past it, the runs left are text, still well nested. One run
/// can pair many times (`*****a*****`), so a 16 KiB line can reach it.
pub const pair_count_max = 2048;

comptime {
    // Runs and pairs are found by `u32` index.
    std.debug.assert(run_count_max < std.math.maxInt(u32));
    std.debug.assert(pair_count_max < std.math.maxInt(u32));
}

runs: [run_count_max]Run = undefined,
run_count: u32 = 0,
pairs: [pair_count_max]Pair = undefined,
pair_count: u32 = 0,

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

/// A run of `*`, `_` or `~` that can open or close, and what the pairing made of it: the tags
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
    before: ?u32 = null,
    after: ?u32 = null,
    /// The pairs it closes, innermost first, as a list through `Pair.closes_next`.
    closes_first: ?u32 = null,
    closes_last: ?u32 = null,
    /// The pairs it opens, outermost first, as a list through `Pair.opens_next`.
    opens_first: ?u32 = null,
};

/// A pair of runs: what it marks, and the next pair on its opener's and its closer's lists.
pub const Pair = struct {
    kind: Kind,
    opens_next: ?u32,
    closes_next: ?u32 = null,
};

/// The runs of one stretch the pairing reads apart: the line outside links, or one link's text.
/// A run in one never pairs with a run in another.
pub const Chain = struct {
    first: ?u32 = null,
    last: ?u32 = null,
};

/// The bytes `line[start..end]`.
pub const Span = struct {
    start: u32,
    end: u32,
};

/// What a run can do, by the bytes on each side of it.
const Flank = struct {
    can_open: bool,
    can_close: bool,
};

/// A search for the opener of the run `closer`, stopping at `bottom`.
const OpenerSearch = struct {
    closer: u32,
    bottom: ?u32,
};

const Emphasis = @This();

/// Adds the run `line[run.start..run.end]` to `chain` if it can open or close; past
/// `run_count_max` it stays text. `line` is the whole line, as the bytes on each side of the
/// run decide what it can do.
pub fn add(emphasis: *Emphasis, chain: *Chain, line: []const u8, run: Span) void {
    std.debug.assert(run.start < run.end);
    std.debug.assert(run.end <= line.len);
    const byte = line[run.start];
    std.debug.assert(std.mem.indexOfScalar(u8, "*_~", byte) != null);
    std.debug.assert(std.mem.indexOfNone(u8, line[run.start..run.end], &.{byte}) == null);
    if (emphasis.run_count > 0) {
        std.debug.assert(emphasis.runs[emphasis.run_count - 1].start < run.start);
    }
    // Strike takes `~~`; a `~` alone is text.
    if (byte == '~') {
        if (run.end - run.start < 2) return;
    }
    const flank = addFlanking(line, run);
    if (!flank.can_open) {
        if (!flank.can_close) return;
    }
    if (emphasis.run_count == run_count_max) return;
    const index = emphasis.run_count;
    emphasis.runs[index] = .{
        .start = run.start,
        .len = run.end - run.start,
        .byte = byte,
        .can_open = flank.can_open,
        .can_close = flank.can_close,
        .len_left = run.end - run.start,
        .before = chain.last,
    };
    emphasis.run_count += 1;
    if (chain.last) |last| {
        emphasis.runs[last].after = index;
    } else {
        chain.first = index;
    }
    chain.last = index;
}

/// What the run `line[run.start..run.end]` can do, by CommonMark's flanking rules: the bytes on
/// each side, with the line's ends as spaces. `_` inside a word neither opens nor closes. A
/// byte past ASCII counts as a letter. `~~`, as pandoc reads it, needs only no space on the
/// side it marks.
fn addFlanking(line: []const u8, run: Span) Flank {
    std.debug.assert(run.start < run.end);
    std.debug.assert(run.end <= line.len);
    const byte_before: u8 = if (run.start == 0) ' ' else line[run.start - 1];
    const byte_after: u8 = if (run.end == line.len) ' ' else line[run.end];
    if (line[run.start] == '~') {
        return .{
            .can_open = !std.ascii.isWhitespace(byte_after),
            .can_close = !std.ascii.isWhitespace(byte_before),
        };
    }
    const left = addFlankingSide(.{ .inner = byte_after, .outer = byte_before });
    const right = addFlankingSide(.{ .inner = byte_before, .outer = byte_after });
    var flank: Flank = .{ .can_open = left, .can_close = right };
    if (line[run.start] == '_') {
        // A `_` that could also close opens only after punctuation, and one that could also
        // open closes only before it.
        if (right) {
            if (!std.ascii.isPunctuation(byte_before)) flank.can_open = false;
        }
        if (left) {
            if (!std.ascii.isPunctuation(byte_after)) flank.can_close = false;
        }
    }
    return flank;
}

/// Whether a run flanks toward `inner`, the byte on the side it would mark, with `outer` the
/// byte on the other side: `inner` isn't a space, and if it's punctuation, `outer` is a space
/// or punctuation.
fn addFlankingSide(sides: struct { inner: u8, outer: u8 }) bool {
    if (std.ascii.isWhitespace(sides.inner)) return false;
    if (!std.ascii.isPunctuation(sides.inner)) return true;
    if (std.ascii.isWhitespace(sides.outer)) return true;
    return std.ascii.isPunctuation(sides.outer);
}

/// Pairs the runs of `chain`: CommonMark's "process emphasis", with the stack bottom at the
/// chain's start.
pub fn process(emphasis: *Emphasis, chain: Chain) void {
    std.debug.assert((chain.first == null) == (chain.last == null));
    // Where the search for an opener stops, by the closer's byte, whether it can open, and its
    // length mod 3: past a closer that found no opener, the next like it can't either.
    var openers_bottom: [3][2][3]?u32 = @splat(@splat(@splat(null)));
    var closer_next = chain.first;
    // Each pass moves to a later closer or makes a pair.
    var pass_count: u32 = 0;
    while (closer_next) |closer| {
        pass_count += 1;
        std.debug.assert(pass_count <= emphasis.run_count + pair_count_max);
        const run = &emphasis.runs[closer];
        if (!run.can_close) {
            closer_next = run.after;
            continue;
        }
        const bottoms = &openers_bottom[processByteIndex(run.byte)][@intFromBool(run.can_open)];
        const bottom = &bottoms[run.len % 3];
        const search: OpenerSearch = .{ .closer = closer, .bottom = bottom.* };
        const opener = emphasis.processOpenerFind(search) orelse {
            bottom.* = run.before;
            closer_next = run.after;
            if (!run.can_open) emphasis.remove(closer);
            continue;
        };
        // Past the limit, the runs left are text.
        if (emphasis.pair_count == pair_count_max) return;
        emphasis.processPair(.{ .opener = opener, .closer = closer });
        if (processSpent(run)) {
            closer_next = run.after;
            emphasis.remove(closer);
        }
    }
}

fn processByteIndex(byte: u8) u2 {
    return switch (byte) {
        '*' => 0,
        '_' => 1,
        '~' => 2,
        else => unreachable,
    };
}

/// Whether `run` can pair no more: strike takes two `~`, so one left is spent too.
fn processSpent(run: *const Run) bool {
    if (run.byte == '~') return run.len_left < 2;
    return run.len_left == 0;
}

/// The nearest run before `closer`, above `bottom`, that it may close.
fn processOpenerFind(emphasis: *const Emphasis, search: OpenerSearch) ?u32 {
    std.debug.assert(search.closer < emphasis.run_count);
    const run = &emphasis.runs[search.closer];
    var opener_next = run.before;
    var pass_count: u32 = 0;
    while (opener_next) |opener| : (opener_next = emphasis.runs[opener].before) {
        pass_count += 1;
        std.debug.assert(pass_count <= emphasis.run_count);
        std.debug.assert(opener < search.closer);
        if (search.bottom) |bottom| {
            if (opener == bottom) return null;
        }
        const candidate = &emphasis.runs[opener];
        if (candidate.byte != run.byte) continue;
        if (!candidate.can_open) continue;
        if (!processOpenerFindAllowed(candidate, run)) continue;
        return opener;
    }
    return null;
}

/// Whether `closer` may close `opener`: strike needs two `~` left on each; then CommonMark's
/// rule of 3, so `*foo**bar*` is one italic (pandoc applies it to `~~` too).
fn processOpenerFindAllowed(opener: *const Run, closer: *const Run) bool {
    std.debug.assert(opener.byte == closer.byte);
    if (opener.byte == '~') {
        if (opener.len_left < 2) return false;
        if (closer.len_left < 2) return false;
    }
    // The rule holds only when one of the runs could both open and close.
    if (!opener.can_close) {
        if (!closer.can_open) return true;
    }
    if ((opener.len + closer.len) % 3 != 0) return true;
    if (opener.len % 3 != 0) return false;
    return closer.len % 3 == 0;
}

/// Pairs `opener` and `closer`: two bytes of each make bold or strike, one italic. The runs
/// between them are text from now on.
fn processPair(emphasis: *Emphasis, runs: struct { opener: u32, closer: u32 }) void {
    std.debug.assert(emphasis.pair_count < pair_count_max);
    const opener_run = &emphasis.runs[runs.opener];
    const closer_run = &emphasis.runs[runs.closer];
    std.debug.assert(opener_run.start < closer_run.start);
    std.debug.assert(opener_run.byte == closer_run.byte);
    const kind = processPairKind(opener_run, closer_run);
    const used: u32 = if (kind == .italic) 1 else 2;
    std.debug.assert(opener_run.len_left >= used);
    std.debug.assert(closer_run.len_left >= used);

    const index = emphasis.pair_count;
    emphasis.pair_count += 1;
    // Opened later means further out, so it goes first.
    emphasis.pairs[index] = .{ .kind = kind, .opens_next = opener_run.opens_first };
    opener_run.opens_first = index;
    // Closed later means further out, so it goes last.
    if (closer_run.closes_last) |last| {
        emphasis.pairs[last].closes_next = index;
    } else {
        closer_run.closes_first = index;
    }
    closer_run.closes_last = index;

    opener_run.len_left -= used;
    closer_run.len_left -= used;
    opener_run.after = runs.closer;
    closer_run.before = runs.opener;
    if (processSpent(opener_run)) emphasis.remove(runs.opener);
}

fn processPairKind(opener: *const Run, closer: *const Run) Kind {
    if (opener.byte == '~') return .strike;
    if (opener.len_left < 2) return .italic;
    if (closer.len_left < 2) return .italic;
    return .bold;
}

/// Takes `index` out of the runs still in play.
fn remove(emphasis: *Emphasis, index: u32) void {
    std.debug.assert(index < emphasis.run_count);
    const run = emphasis.runs[index];
    if (run.before) |before| emphasis.runs[before].after = run.after;
    if (run.after) |after| emphasis.runs[after].before = run.before;
}

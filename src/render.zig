//! Lays out text with a font: kerning, smushing, word wrap, justification.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const font_mod = @import("font.zig");
const Decoder = font_mod.Decoder;
const Font = font_mod.Font;
const Glyph = font_mod.Glyph;
const Layout = font_mod.Layout;

pub const Justify = enum { left, center, right };

pub const Options = struct {
    /// Lines are kept shorter than this many columns, except when a single
    /// glyph is already too wide.
    width: usize = 80,
    /// Defaults to the side that the font starts writing from.
    justify: ?Justify = null,
    /// Overrides the font's own layout.
    layout: ?Layout = null,
};

/// Render UTF-8 `text`. Newlines in the text start a new banner line.
pub fn render(
    gpa: Allocator,
    font: *const Font,
    text: []const u8,
    options: Options,
    out: *Writer,
) (Allocator.Error || Writer.Error)!void {
    if (text.len == 0) return;
    var chars: std.ArrayList(u21) = .empty;
    defer chars.deinit(gpa);
    var line: Line = try .init(gpa, font, options.layout orelse font.layout);
    defer line.deinit(gpa);

    const body = if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |source_line| {
        chars.clearRetainingCapacity();
        var decoder: Decoder = .init(source_line);
        while (decoder.next()) |cp| switch (cp) {
            '\t' => try chars.append(gpa, ' '),
            0...8, 10...31, 127 => {},
            else => try chars.append(gpa, cp),
        };
        try renderWrapped(gpa, &line, chars.items, options, out);
    }
}

fn renderWrapped(
    gpa: Allocator,
    line: *Line,
    chars: []const u21,
    options: Options,
    out: *Writer,
) !void {
    const limit = options.width -| 1;
    var rest = chars;
    while (true) {
        const fit = try line.fill(gpa, rest, limit);
        if (fit == rest.len) {
            // What is left after a wrap may have no visible glyphs at all.
            if (line.len() == 0 and rest.ptr != chars.ptr) return;
            return line.print(options, out);
        }

        // Break at the last space that fits, or mid-word if there is none.
        var end = fit;
        if (rest[fit] != ' ') {
            if (std.mem.lastIndexOfScalar(u21, rest[0..fit], ' ')) |space| {
                if (std.mem.trimEnd(u21, rest[0..space], &.{' '}).len > 0) end = space;
            }
        }
        const kept = std.mem.trimEnd(u21, rest[0..end], &.{' '});
        if (kept.len != fit) _ = try line.fill(gpa, kept, limit);
        try line.print(options, out);

        rest = std.mem.trimStart(u21, rest[end..], &.{' '});
        if (rest.len == 0) return;
    }
}

/// One line of banner text under construction. All rows have equal length.
const Line = struct {
    font: *const Font,
    layout: Layout,
    rows: []std.ArrayList(u21),
    prev_width: usize = 0,

    fn init(gpa: Allocator, font: *const Font, layout: Layout) Allocator.Error!Line {
        const rows = try gpa.alloc(std.ArrayList(u21), font.height);
        @memset(rows, .empty);
        return .{ .font = font, .layout = layout, .rows = rows };
    }

    fn deinit(line: *Line, gpa: Allocator) void {
        for (line.rows) |*row| row.deinit(gpa);
        gpa.free(line.rows);
    }

    fn len(line: *const Line) usize {
        return line.rows[0].items.len;
    }

    /// Replace the contents with as many of `chars` as fit in `limit` columns,
    /// and return how many that was. The first character always fits.
    fn fill(line: *Line, gpa: Allocator, chars: []const u21, limit: usize) Allocator.Error!usize {
        for (line.rows) |*row| row.clearRetainingCapacity();
        line.prev_width = 0;
        for (chars, 0..) |cp, i| {
            const glyph = line.font.find(cp) orelse continue;
            const overlap = line.overlapFor(glyph);
            if (i > 0 and line.len() + glyph.width - overlap > limit) return i;
            try line.append(gpa, glyph, overlap);
        }
        return chars.len;
    }

    /// How many columns `glyph` can move into the existing line.
    fn overlapFor(line: *const Line, glyph: Glyph) usize {
        if (!line.layout.kern and !line.layout.smush) return 0;
        var overlap = glyph.width;
        for (line.rows, 0..) |row, r| {
            const cells = glyph.row(r);
            const rtl = line.font.right_to_left;
            const left_row = if (rtl) cells else row.items;
            const right_row = if (rtl) row.items else cells;
            const left = std.mem.trimEnd(u21, left_row, &.{' '});
            const right = std.mem.trimStart(u21, right_row, &.{' '});
            var amount = (left_row.len - left.len) + (right_row.len - right.len);
            if (left.len > 0 and right.len > 0 and
                line.smush(left[left.len - 1], right[0], glyph.width) != null) amount += 1;
            overlap = @min(overlap, amount);
        }
        return overlap;
    }

    fn append(line: *Line, gpa: Allocator, glyph: Glyph, overlap: usize) Allocator.Error!void {
        // At the start of a line the overlap can reach past its edge. Those
        // glyph columns are blank in every row, so they are dropped.
        const shared = @min(overlap, line.len());
        const start = line.len() - shared;
        for (line.rows, 0..) |*row, r| {
            const cells = glyph.row(r);
            if (line.font.right_to_left) {
                const kept = cells[0 .. glyph.width - overlap];
                for (row.items[0..shared], cells[kept.len..][0..shared]) |*right, left| {
                    right.* = line.smush(left, right.*, glyph.width).?;
                }
                try row.insertSlice(gpa, 0, kept);
            } else {
                for (row.items[start..], cells[overlap - shared .. overlap]) |*left, right| {
                    left.* = line.smush(left.*, right, glyph.width).?;
                }
                try row.appendSlice(gpa, cells[overlap..]);
            }
        }
        line.prev_width = glyph.width;
    }

    /// The character two overlapping cells merge into, or null if they may
    /// not overlap.
    fn smush(line: *const Line, left: u21, right: u21, width: usize) ?u21 {
        if (left == ' ') return right;
        if (right == ' ') return left;
        if (!line.layout.smush) return null;
        // Overlapping a one-column glyph would make it disappear.
        if (line.prev_width < 2 or width < 2) return null;
        const hardblank = line.font.hardblank;
        if (line.layout.isUniversal()) {
            if (left == hardblank) return right;
            if (right == hardblank) return left;
            // The later character in the text wins.
            return if (line.font.right_to_left) left else right;
        }
        return smushCells(line.layout, hardblank, left, right);
    }

    fn print(line: *const Line, options: Options, out: *Writer) Writer.Error!void {
        const free = options.width -| line.len();
        const default: Justify = if (line.font.right_to_left) .right else .left;
        const indent = switch (options.justify orelse default) {
            .left => 0,
            .center => free / 2,
            .right => free -| 1,
        };
        for (line.rows) |row| {
            try out.splatByteAll(' ', indent);
            for (row.items) |cp| {
                try out.printUnicodeCodepoint(if (cp == line.font.hardblank) ' ' else cp);
            }
            try out.writeByte('\n');
        }
    }
};

/// Apply the enabled (non-universal) smushing rules to two non-blank cells.
fn smushCells(layout: Layout, hardblank: u21, left: u21, right: u21) ?u21 {
    if (left == hardblank or right == hardblank) {
        return if (layout.hardblank and left == right) left else null;
    }
    if (layout.equal and left == right) return left;
    if (layout.underscore) {
        if (left == '_' and hierarchyClass(right) != null) return right;
        if (right == '_' and hierarchyClass(left) != null) return left;
    }
    if (layout.hierarchy) {
        if (hierarchyClass(left)) |l| if (hierarchyClass(right)) |r| {
            if (l != r) return if (l > r) left else right;
        };
    }
    if (layout.opposite_pair) {
        if (isPair(left, right, '[', ']') or
            isPair(left, right, '{', '}') or
            isPair(left, right, '(', ')')) return '|';
    }
    if (layout.big_x) {
        if (left == '/' and right == '\\') return '|';
        if (left == '\\' and right == '/') return 'Y';
        if (left == '>' and right == '<') return 'X';
    }
    return null;
}

fn hierarchyClass(cp: u21) ?u3 {
    return switch (cp) {
        '|' => 0,
        '/', '\\' => 1,
        '[', ']' => 2,
        '{', '}' => 3,
        '(', ')' => 4,
        '<', '>' => 5,
        else => null,
    };
}

fn isPair(left: u21, right: u21, open: u21, close: u21) bool {
    return (left == open and right == close) or (left == close and right == open);
}

const testing = std.testing;

fn expectRender(expected: []const u8, text: []const u8, options: Options) !void {
    var font: Font = try .parse(testing.allocator, @embedFile("fonts/standard.flf"));
    defer font.deinit(testing.allocator);
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try render(testing.allocator, &font, text, options, &out.writer);
    try testing.expectEqualStrings(expected, out.written());
}

test "smushing rules" {
    const hb = '$';
    const T = struct { Layout, u21, u21, ?u21 };
    const cases = [_]T{
        .{ .{ .smush = true, .equal = true }, '|', '|', '|' },
        .{ .{ .smush = true, .equal = true }, '|', '/', null },
        .{ .{ .smush = true, .equal = true }, hb, hb, null },
        .{ .{ .smush = true, .hardblank = true }, hb, hb, hb },
        .{ .{ .smush = true, .underscore = true }, '_', '|', '|' },
        .{ .{ .smush = true, .underscore = true }, ')', '_', ')' },
        .{ .{ .smush = true, .hierarchy = true }, '|', '/', '/' },
        .{ .{ .smush = true, .hierarchy = true }, '>', '[', '>' },
        .{ .{ .smush = true, .hierarchy = true }, '/', '\\', null },
        .{ .{ .smush = true, .opposite_pair = true }, ']', '[', '|' },
        .{ .{ .smush = true, .big_x = true }, '/', '\\', '|' },
        .{ .{ .smush = true, .big_x = true }, '\\', '/', 'Y' },
        .{ .{ .smush = true, .big_x = true }, '>', '<', 'X' },
        .{ .{ .smush = true, .big_x = true }, '<', '>', null },
    };
    for (cases) |c| try testing.expectEqual(c[3], smushCells(c[0], hb, c[1], c[2]));
}

test "standard font" {
    try expectRender(
        \\ _   _ _ 
        \\| | | (_)
        \\| |_| | |
        \\|  _  | |
        \\|_| |_|_|
        \\         
        \\
    , "Hi", .{});
}

test "empty text prints nothing, an empty line prints a blank line" {
    try expectRender("", "", .{});
    try expectRender("\n" ** 6, "\n", .{});
}

test "a glyph wider than the limit is still printed" {
    try expectRender(
        \\ _   _ 
        \\| | | |
        \\| |_| |
        \\|  _  |
        \\|_| |_|
        \\       
        \\ _ 
        \\(_)
        \\| |
        \\| |
        \\|_|
        \\   
        \\
    , "Hi", .{ .width = 1 });
}

test "wraps at spaces and stays within the width" {
    var font: Font = try .parse(testing.allocator, @embedFile("fonts/standard.flf"));
    defer font.deinit(testing.allocator);

    var wrapped: Writer.Allocating = .init(testing.allocator);
    defer wrapped.deinit();
    try render(testing.allocator, &font, "one two  three", .{ .width = 40 }, &wrapped.writer);

    var explicit: Writer.Allocating = .init(testing.allocator);
    defer explicit.deinit();
    try render(testing.allocator, &font, "one two\nthree\n", .{ .width = 40 }, &explicit.writer);

    try testing.expectEqualStrings(explicit.written(), wrapped.written());
    var lines = std.mem.splitScalar(u8, wrapped.written(), '\n');
    while (lines.next()) |l| try testing.expect(l.len < 40);
}

/// 95 printable ASCII glyphs, two columns wide and one row high: "a" is `aa`.
const tiny_glyphs = blk: {
    var source: []const u8 = "";
    for (' '..'~' + 1) |c| {
        const cell = [1]u8{if (c == ' ') '$' else c};
        const endmark = if (c == '@') "#" else "@";
        source = source ++ cell ++ cell ++ endmark ++ "\n";
    }
    break :blk source;
};

test "universal smushing in both directions" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "flf2a$ 1 1 4 0 0 0 128\n", "abb\n" },
        .{ "flf2a$ 1 1 4 0 0 1 128\n", "      bba\n" },
    };
    inline for (cases) |c| {
        var font: Font = try .parse(testing.allocator, c[0] ++ tiny_glyphs);
        defer font.deinit(testing.allocator);
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try render(testing.allocator, &font, "ab", .{ .width = 10 }, &out.writer);
        try testing.expectEqualStrings(c[1], out.written());
    }
}

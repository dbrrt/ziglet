//! Parser for FIGfont (`.flf`) and TOIlet (`.tlf`) font files.
//! Format reference: http://www.jave.de/figlet/figfont.html

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Horizontal layout rules. The bits match the FIGfont `full_layout` field.
pub const Layout = packed struct(u8) {
    equal: bool = false,
    underscore: bool = false,
    hierarchy: bool = false,
    opposite_pair: bool = false,
    big_x: bool = false,
    hardblank: bool = false,
    kern: bool = false,
    smush: bool = false,

    /// Glyphs keep their designed width.
    pub const full_width: Layout = .{};
    /// Glyphs move together until they touch.
    pub const kerning: Layout = .{ .kern = true };
    /// Glyphs overlap by one column; the later glyph wins.
    pub const overlap: Layout = .{ .smush = true };

    /// With no specific rule enabled, smushing is "universal".
    pub fn isUniversal(l: Layout) bool {
        return @as(u8, @bitCast(l)) & 0x3f == 0;
    }

    /// Derive a layout from the older header field, used when a font does not
    /// have a `full_layout` field.
    fn fromOldLayout(old: i32) Layout {
        if (old < 0) return full_width;
        if (old == 0) return kerning;
        var l: Layout = @bitCast(@as(u8, @intCast(old & 0x1f)));
        l.smush = true;
        return l;
    }
};

pub const Glyph = struct {
    width: usize,
    /// `width * font.height` cells, row by row.
    cells: []const u21,

    pub fn row(g: Glyph, r: usize) []const u21 {
        return g.cells[r * g.width ..][0..g.width];
    }
};

pub const ParseError = error{
    /// Not a FIGfont or TOIlet font.
    BadSignature,
    BadHeader,
    /// The file ends before all printable ASCII glyphs are defined.
    TruncatedFont,
    BadCodeTag,
} || Allocator.Error;

pub const Font = struct {
    arena: std.heap.ArenaAllocator.State,
    height: usize,
    hardblank: u21,
    layout: Layout,
    right_to_left: bool,
    glyphs: std.AutoHashMapUnmanaged(u21, Glyph),

    /// Glyphs every FIGfont defines after ASCII: Ä Ö Ü ä ö ü ß
    const german = [_]u21{ 196, 214, 220, 228, 246, 252, 223 };

    /// `source` is not referenced after this returns.
    pub fn parse(gpa: Allocator, source: []const u8) ParseError!Font {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();

        var lines: Lines = .{ .rest = source };

        const header = lines.next() orelse return error.BadSignature;
        const signature_len = 5;
        if (!std.mem.startsWith(u8, header, "flf2a") and
            !std.mem.startsWith(u8, header, "tlf2a")) return error.BadSignature;

        var chars: Decoder = .init(header[signature_len..]);
        const hardblank = chars.next() orelse return error.BadHeader;

        var fields = std.mem.tokenizeAny(u8, chars.rest, " \t");
        const height = try headerInt(usize, fields.next());
        _ = try headerInt(i32, fields.next()); // baseline
        _ = try headerInt(i32, fields.next()); // max line length
        const old_layout = try headerInt(i32, fields.next());
        const comment_lines = try headerInt(usize, fields.next());
        const direction = if (fields.next()) |field| try headerInt(i32, field) else 0;
        const layout: Layout = if (fields.next()) |field| blk: {
            const full: u32 = @bitCast(try headerInt(i32, field));
            break :blk @bitCast(@as(u8, @truncate(full)));
        } else .fromOldLayout(old_layout);

        if (height == 0) return error.BadHeader;
        for (0..comment_lines) |_| _ = lines.next() orelse return error.TruncatedFont;

        var font: Font = .{
            .arena = undefined,
            .height = height,
            .hardblank = hardblank,
            .layout = layout,
            .right_to_left = direction == 1,
            .glyphs = .empty,
        };

        for (' '..'~' + 1) |cp| {
            const glyph = try parseGlyph(arena, &lines, height) orelse return error.TruncatedFont;
            try font.glyphs.put(arena, @intCast(cp), glyph);
        }

        // Many fonts in the wild stop somewhere after ASCII, so running out of
        // input from here on is not an error.
        parsing: {
            for (german) |cp| {
                const glyph = try parseGlyph(arena, &lines, height) orelse break :parsing;
                try font.glyphs.put(arena, cp, glyph);
            }
            while (lines.next()) |line| {
                var tag = std.mem.tokenizeAny(u8, line, " \t");
                const code = try parseCodeTag(tag.next() orelse continue);
                const glyph = try parseGlyph(arena, &lines, height) orelse break :parsing;
                // Negative tags are reserved for translation tables.
                const cp = std.math.cast(u21, code) orelse continue;
                try font.glyphs.put(arena, cp, glyph);
            }
        }

        font.arena = arena_state.state;
        return font;
    }

    pub fn deinit(font: *Font, gpa: Allocator) void {
        font.arena.promote(gpa).deinit();
        font.* = undefined;
    }

    /// Code point 0 is the font's own "missing character" glyph, if it has one.
    pub fn find(font: *const Font, cp: u21) ?Glyph {
        return font.glyphs.get(cp) orelse font.glyphs.get(0);
    }
};

fn headerInt(comptime T: type, field: ?[]const u8) error{BadHeader}!T {
    return std.fmt.parseInt(T, field orelse return error.BadHeader, 10) catch error.BadHeader;
}

/// Code tags use C notation: decimal, `0x` hex, or octal with a leading `0`.
fn parseCodeTag(tag: []const u8) error{BadCodeTag}!i64 {
    const negative = std.mem.startsWith(u8, tag, "-");
    const digits = if (negative) tag[1..] else tag;
    const value = if (digits.len > 1 and digits[0] == '0' and std.ascii.isDigit(digits[1]))
        std.fmt.parseInt(i32, digits, 8)
    else
        std.fmt.parseInt(i32, digits, 0);
    const magnitude: i64 = value catch return error.BadCodeTag;
    return if (negative) -magnitude else magnitude;
}

/// Returns null if the input ends before the glyph is complete.
fn parseGlyph(arena: Allocator, lines: *Lines, height: usize) Allocator.Error!?Glyph {
    var probe = lines.*;
    var width: usize = 0;
    for (0..height) |_| {
        const line = probe.next() orelse return null;
        width = @max(width, Decoder.count(stripEndmarks(line)));
    }

    const cells = try arena.alloc(u21, width * height);
    // Rows should all be the same width; pad the ones that are not.
    @memset(cells, ' ');
    for (0..height) |r| {
        var it: Decoder = .init(stripEndmarks(lines.next().?));
        var col: usize = 0;
        while (it.next()) |cp| : (col += 1) cells[r * width + col] = cp;
    }
    return .{ .width = width, .cells = cells };
}

/// The endmark is whatever character a line ends with, possibly repeated.
fn stripEndmarks(line: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, line, " \t\r");
    if (trimmed.len == 0) return trimmed;
    return std.mem.trimEnd(u8, trimmed, trimmed[trimmed.len - 1 ..]);
}

const Lines = struct {
    rest: []const u8,

    fn next(l: *Lines) ?[]const u8 {
        if (l.rest.len == 0) return null;
        const end = std.mem.indexOfScalar(u8, l.rest, '\n') orelse l.rest.len;
        const line = l.rest[0..end];
        l.rest = l.rest[@min(end + 1, l.rest.len)..];
        return std.mem.trimEnd(u8, line, "\r");
    }
};

/// Decodes UTF-8, treating any byte that is not part of a valid sequence as
/// Latin-1 (which is what most older fonts are encoded in).
pub const Decoder = struct {
    rest: []const u8,

    pub fn init(bytes: []const u8) Decoder {
        return .{ .rest = bytes };
    }

    pub fn next(d: *Decoder) ?u21 {
        if (d.rest.len == 0) return null;
        const first = d.rest[0];
        const len = std.unicode.utf8ByteSequenceLength(first) catch 1;
        if (len > 1 and len <= d.rest.len) {
            if (std.unicode.utf8Decode(d.rest[0..len])) |cp| {
                d.rest = d.rest[len..];
                return cp;
            } else |_| {}
        }
        d.rest = d.rest[1..];
        return first;
    }

    fn count(bytes: []const u8) usize {
        var d: Decoder = .init(bytes);
        var n: usize = 0;
        while (d.next()) |_| n += 1;
        return n;
    }
};

const testing = std.testing;

test "rejects files that are not fonts" {
    try testing.expectError(error.BadSignature, Font.parse(testing.allocator, ""));
    try testing.expectError(error.BadSignature, Font.parse(testing.allocator, "hello"));
    try testing.expectError(error.BadHeader, Font.parse(testing.allocator, "flf2a$ 6 5"));
    try testing.expectError(error.BadHeader, Font.parse(testing.allocator, "flf2a$ 0 0 1 0 0\n"));
    try testing.expectError(error.TruncatedFont, Font.parse(testing.allocator, "flf2a$ 1 1 1 0 0\n@@\n"));
}

test "old layout field" {
    try testing.expectEqual(Layout.full_width, Layout.fromOldLayout(-1));
    try testing.expectEqual(Layout.kerning, Layout.fromOldLayout(0));
    try testing.expectEqual(
        Layout{ .equal = true, .underscore = true, .smush = true },
        Layout.fromOldLayout(3),
    );
}

test "code tags" {
    try testing.expectEqual(162, try parseCodeTag("162"));
    try testing.expectEqual(162, try parseCodeTag("0xA2"));
    try testing.expectEqual(162, try parseCodeTag("0242"));
    try testing.expectEqual(0, try parseCodeTag("0"));
    try testing.expectEqual(-2, try parseCodeTag("-0x02"));
    try testing.expectError(error.BadCodeTag, parseCodeTag("nope"));
}

test "endmarks" {
    try testing.expectEqualStrings(" _ ", stripEndmarks(" _ @"));
    try testing.expectEqualStrings(" _ ", stripEndmarks(" _ @@  \r"));
    try testing.expectEqualStrings("", stripEndmarks("##"));
}

test "decoder falls back to Latin-1" {
    var d: Decoder = .init("a\xc3\xa9\xe9");
    try testing.expectEqual('a', d.next());
    try testing.expectEqual(0xe9, d.next());
    try testing.expectEqual(0xe9, d.next());
    try testing.expectEqual(null, d.next());
}

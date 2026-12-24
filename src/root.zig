//! ziglet: render text as ASCII art with FIGfonts.

const std = @import("std");
const font = @import("font.zig");
const renderer = @import("render.zig");

pub const Font = font.Font;
pub const Glyph = font.Glyph;
pub const Layout = font.Layout;
pub const ParseError = font.ParseError;
pub const Justify = renderer.Justify;
pub const Options = renderer.Options;
pub const render = renderer.render;

/// Fonts compiled into the binary, as unparsed `.flf` sources.
pub const builtin_fonts = blk: {
    const names = [_][]const u8{
        "banner", "big",    "block", "bubble", "digital", "lean",     "mini",
        "script", "shadow", "slant", "small",  "smslant", "standard",
    };
    var fonts: [names.len]BuiltinFont = undefined;
    for (names, &fonts) |name, *f| f.* = .{
        .name = name,
        .source = @embedFile("fonts/" ++ name ++ ".flf"),
    };
    break :blk fonts;
};

pub const BuiltinFont = struct { name: []const u8, source: []const u8 };

pub fn builtinFont(name: []const u8) ?[]const u8 {
    for (builtin_fonts) |f| if (std.ascii.eqlIgnoreCase(f.name, name)) return f.source;
    return null;
}

test {
    _ = font;
    _ = renderer;
}

test "all built-in fonts parse" {
    for (builtin_fonts) |f| {
        var parsed: Font = try .parse(std.testing.allocator, f.source);
        defer parsed.deinit(std.testing.allocator);
        try std.testing.expect(parsed.find('A').?.width > 0);
    }
}

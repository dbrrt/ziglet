const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const ziglet = @import("ziglet");

const usage =
    \\Usage: ziglet [options] [text...]
    \\
    \\Turns text into ASCII art. Reads standard input if no text is given.
    \\
    \\Options:
    \\  -f, --font <name|path>  Built-in font, or a .flf/.tlf file (default: standard)
    \\  -w, --width <columns>   Output width (default: terminal width, or 80)
    \\  -l, -c, -r              Align left, center or right
    \\  -W                      Full width: no kerning or smushing
    \\  -k                      Kerning: move letters together until they touch
    \\  -S                      Smush letters using the font's rules
    \\  -o                      Overlap letters by one column
    \\  -L, --list              List the built-in fonts
    \\  -h, --help              Show this help
    \\  --                      Treat everything after this as text
    \\
;

const LayoutChoice = enum { font, full_width, kerning, smush, overlap };

const Cli = struct {
    font: []const u8 = "standard",
    width: ?usize = null,
    justify: ?ziglet.Justify = null,
    layout: LayoutChoice = .font,
    action: enum { render, list, help } = .render,
    /// Null means standard input.
    text: ?[]const u8 = null,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const cli = try parseArgs(arena, try init.minimal.args.toSlice(arena));

    var buffer: [4096]u8 = undefined;
    var stdout: Io.File.Writer = .initStreaming(.stdout(), io, &buffer);
    run(init, cli, &stdout.interface) catch |err| switch (err) {
        error.WriteFailed => switch (stdout.err.?) {
            // The reader went away, e.g. `ziglet ... | head -1`.
            error.BrokenPipe => std.process.exit(1),
            else => |e| fatal("cannot write output: {t}", .{e}),
        },
        else => return err,
    };
}

fn run(init: std.process.Init, cli: Cli, out: *Io.Writer) !void {
    const arena = init.arena.allocator();
    switch (cli.action) {
        .help => try out.writeAll(usage),
        .list => for (ziglet.builtin_fonts) |f| try out.print("{s}\n", .{f.name}),
        .render => {
            const font = try loadFont(arena, init.io, cli.font);
            const text = cli.text orelse try readStdin(arena, init.io);
            var layout = font.layout;
            switch (cli.layout) {
                .font => {},
                .full_width => layout = .full_width,
                .kerning => layout = .kerning,
                .smush => layout.smush = true,
                .overlap => layout = .overlap,
            }
            try ziglet.render(init.gpa, &font, text, .{
                .width = cli.width orelse terminalWidth() orelse 80,
                .justify = cli.justify,
                .layout = layout,
            }, out);
        },
    }
    try out.flush();
}

fn parseArgs(arena: std.mem.Allocator, args: []const [:0]const u8) !Cli {
    var cli: Cli = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eql(arg, "--")) {
            i += 1;
            break;
        }
        if (arg.len < 2 or arg[0] != '-') break;

        if (eql(arg, "-f") or eql(arg, "--font")) {
            cli.font = optionValue(args, &i);
        } else if (eql(arg, "-w") or eql(arg, "--width")) {
            const value = optionValue(args, &i);
            cli.width = std.fmt.parseInt(u31, value, 10) catch 0;
            if (cli.width == 0) fatal("invalid width '{s}'", .{value});
        } else if (eql(arg, "-l")) {
            cli.justify = .left;
        } else if (eql(arg, "-c")) {
            cli.justify = .center;
        } else if (eql(arg, "-r")) {
            cli.justify = .right;
        } else if (eql(arg, "-W")) {
            cli.layout = .full_width;
        } else if (eql(arg, "-k")) {
            cli.layout = .kerning;
        } else if (eql(arg, "-S")) {
            cli.layout = .smush;
        } else if (eql(arg, "-o")) {
            cli.layout = .overlap;
        } else if (eql(arg, "-L") or eql(arg, "--list")) {
            cli.action = .list;
        } else if (eql(arg, "-h") or eql(arg, "--help")) {
            cli.action = .help;
        } else {
            fatal("unknown option '{s}' (use -- before text that starts with '-')", .{arg});
        }
    }
    if (i < args.len) cli.text = try std.mem.join(arena, " ", args[i..]);
    return cli;
}

fn optionValue(args: []const [:0]const u8, i: *usize) []const u8 {
    if (i.* + 1 >= args.len) fatal("option '{s}' needs a value", .{args[i.*]});
    i.* += 1;
    return args[i.*];
}

fn loadFont(arena: std.mem.Allocator, io: Io, name: []const u8) !ziglet.Font {
    const source = ziglet.builtinFont(name) orelse
        Io.Dir.cwd().readFileAlloc(io, name, arena, .limited(64 << 20)) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.FileNotFound => fatal("no built-in font or file named '{s}' (see --list)", .{name}),
        else => fatal("cannot read font '{s}': {t}", .{ name, err }),
    };
    return ziglet.Font.parse(arena, source) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => fatal("cannot parse font '{s}': {t}", .{ name, err }),
    };
}

fn readStdin(arena: std.mem.Allocator, io: Io) ![]const u8 {
    const stdin: Io.File = .stdin();
    if (try stdin.isTty(io)) fatal("no text given (see --help)", .{});
    var buffer: [4096]u8 = undefined;
    var reader = stdin.readerStreaming(io, &buffer);
    return reader.interface.allocRemaining(arena, .unlimited) catch |err| switch (err) {
        error.ReadFailed => fatal("cannot read standard input: {t}", .{reader.err.?}),
        else => |e| return e,
    };
}

/// Null if standard output is not a terminal, or its size is unknown.
fn terminalWidth() ?usize {
    switch (builtin.os.tag) {
        .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly => {},
        else => return null,
    }
    const posix = std.posix;
    var size: posix.winsize = undefined;
    const rc = posix.system.ioctl(posix.STDOUT_FILENO, posix.T.IOCGWINSZ, @intFromPtr(&size));
    if (posix.errno(rc) != .SUCCESS or size.col == 0) return null;
    return size.col;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print("ziglet: " ++ format ++ "\n", args);
    std.process.exit(1);
}

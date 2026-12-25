# ziglet

[FIGlet](http://www.figlet.org/) in Zig: turns text into ASCII art.

```
$ ziglet "Hello Zig!"
 _   _      _ _         ______       _ 
| | | | ___| | | ___   |__  (_) __ _| |
| |_| |/ _ \ | |/ _ \    / /| |/ _` | |
|  _  |  __/ | | (_) |  / /_| | (_| |_|
|_| |_|\___|_|_|\___/  /____|_|\__, (_)
                               |___/   
```

Documentation: <https://dbrrt.github.io/ziglet/>

## Usage

Needs Zig 0.16.

```sh
zig build -Doptimize=ReleaseSafe    # builds zig-out/bin/ziglet
zig build run -- -f slant "Hello"
zig build test
```

```sh
ziglet -f slant "Hello"        # built-in font (ziglet --list)
ziglet -f ~/fonts/doom.flf Hi  # any .flf or .tlf font file
ziglet -c -w 60 "centered"
date | ziglet -f small
```

`ziglet --help` lists all options.

## Library

```zig
const ziglet = @import("ziglet");

var font: ziglet.Font = try .parse(gpa, ziglet.builtinFont("standard").?);
defer font.deinit(gpa);
try ziglet.render(gpa, &font, "Hello", .{ .width = 80 }, writer);
```

## Documentation site

The pages are in `docs/`, built with [OpenMint](https://github.com/dbrrt/openmint).
Preview them with `omint dev docs`. Pushing to `main` publishes them.

## Differences from C FIGlet

- Text and fonts are UTF-8, falling back to Latin-1.
- The width defaults to the terminal's width instead of always 80.
- A letter wider than the output is printed whole instead of cut off.
- Control files (`.flc`), zipped fonts and vertical smushing are not supported.

## Fonts

The fonts in `src/fonts` are from the FIGlet distribution. Credits and terms are
in the header of each file.

## License

[MIT](LICENSE), except for the fonts in `src/fonts`, which keep their own terms.

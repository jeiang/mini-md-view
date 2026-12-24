# mini-md-view in Blood

The whole viewer in [Blood](https://github.com/anomalyco/blood) 0.0.21, ported from `src/` to
compare speed, size, memory use and testability. It has the same windows, menus and limits, and
highlights code with the same tree-sitter C sources. The icon and `Info.plist` come from `assets/`.

## Build and test

```sh
nix build .#mini-md-view-blood    # runs the tests, then result/Applications/MiniMdView.app
open result/Applications/MiniMdView.app --args "$PWD/README.md"
```

The bundle has the identifier of the Zig app. Both share the saved zoom, the recent files and the
set of documents that the next launch opens.

To work on it:

```sh
nix develop .#blood
cd blood
blood test
blood lint
blood build viewer.main -o .blood/mini-md-view && .blood/mini-md-view ../README.md
```

## Results

Measured on an Apple M3 Pro with macOS 27.2.1. Zig is the flake's `mini-md-view` (`ReleaseSafe`),
Blood is `mini-md-view-blood` (`--opt 3 --lto full`). Both check bounds and overflow. App figures
are medians of 6 to 30 launches with invisible windows.

**In the app, nobody would notice a difference.** Nearly all of the work is AppKit's. An AppKit app
with one empty text window already takes 137 ms and 21 MB.

| | Zig | Blood |
| --- | --- | --- |
| Launch with the main README until its window shows, ms | 217 | 223 |
| CPU time until then, ms | 184 | 188 |
| Memory with the README / a 2.3 MB file / 8 documents, MB | 51 / 104 / 335 | 51 / 97 / 334 |
| CPU time in 10 s idle, ms | 1.3 | 1.4 |
| Binary, MB, of which 11.7 are tree-sitter | 12.93 | 12.69 |

**The code itself** is a little faster on Markdown and up to three times faster on diagrams:

| | Zig | Blood |
| --- | --- | --- |
| Parse 2.3 MB / 583 KB / 6 KB of Markdown, ms | 8.5 / 2.0 / 0.022 | 8.2 / 1.9 / 0.019 |
| Main README to styled text, ms | 1.4 | 1.4 |
| 583 KB of notes to styled text, ms | 120 | 120 |
| Flowchart / sequence / class diagram, ms | 8.1 / 8.2 / 3.7 | 4.7 / 2.6 / 1.8 |
| Highlight 1,196 source files, s | 0.84 | 0.83 |

**Building** is where Blood gains most:

| | Zig | Blood |
| --- | --- | --- |
| Release build, cold / after an edit, s | 15.5 / 10.8 | 5.5 / 5.4 |
| Tests, cold / after an edit, s | 7.3 / 3.8 | 2.6 / 1.5 |
| Source without tests, KB | 615 | 508 |

Zig's cold builds include tree-sitter. Blood links it as a library that Nix builds once, in 10 s.

### How much of this needs Blood

**Diagrams.** Little of it. Most of the time goes to AppKit measuring labels, and the port asks for
a third to half as many measurements. Its layout solver also looks up constraints by block instead
of scanning them all. Zig could do both. Layout alone, with fixed label sizes, takes 3.2 ms in Zig
and 2.0 in Blood for 37 flowcharts, and 11.1 s against 4.7 for 6,000 generated ones. With Zig's
solver the port was the slower one on those.

**Parsing.** Zig without checks (`ReleaseFast`) is the fastest: 5.9 ms for the 2.3 MB file.

**Size.** Zig's `ReleaseSmall`, also without checks, is 12.32 MB. Blood's `--opt s` is 12.56 MB and
parses a third slower than `--opt 3`.

**Memory.** The port allocates its buffers per render, and macOS keeps freed ones around for a
while. Reloading the 2.3 MB file 25 times in a row took it to 178 MB, and 40 more brought it back to
118. Zig, whose buffers are static, stayed below 120.

## Differences from the Zig app

- **Three documents that crash the Zig app are drawn**: a table in a block quote or an alert, an
  empty note in a state diagram, and a cardinality wider than its class diagram. The table crashes
  because TextKit asks the quote for its table when borders collapse. The port does not collapse
  them there, so they are twice as thick.
- **A class diagram with an empty `namespace` is drawn.** Zig reports that it exceeds the limits.
- **Fewer limits.** Text, points and commands of diagrams, the cells of a document's tables, the
  length of a path, and the names in class diagrams have no limit of their own. The limits in the
  main README hold.
- **The next launch opens documents in the order in which they were opened.** Zig gives a new
  document the place of one that was closed.
- **The binary asks for macOS 14**, where Zig asks for the version of the build machine. Only macOS
  27.2.1 was tested.

## Testing

The tests of `src/` are ported, except for three that cover static buffers and a test helper. The
port adds tests for the diagram bugs above, for which links a document may open, and for the
approval of remote images.

A Blood test swaps a service for another one, which here is the text measurer: diagram tests run
with fixed label sizes and without AppKit. That stops at the C boundary. An `extern service` cannot
be swapped, so code that talks to AppKit has no tests, as in the Zig app. It was compared with the
Zig app instead, by running both:

- 3,959 Markdown files and 2,836 generated documents gave the same styled text, and about 1,000 of
  them the same pixels. The Zig side ran with the table crash fixed.
- 212 scripted steps gave the same windows, outline, menus, alerts, requests and printed pages, apart
  from the order above. They cover links, history, zoom, file changes, dropped files, remote images,
  the document limit, copying, printing and restoring a session.

`blood test` also passes with `--release`, `--guard` and `--ubsan`. `--asan` hangs and `--tsan`
crashes on macOS 27.2.1, even for an empty test.

# mdv

mdv is a minimal Markdown viewer for macOS without webviews. It renders Mermaid diagrams too.

mdv is written in Zig and follows [TigerStyle](docs/TIGER_STYLE.md). Apart from the Zig
toolchain and the frameworks that ship with macOS, its only dependency is tree-sitter, which
highlights code. The build fetches tree-sitter and its grammars as Zig packages; they are not
part of this repository. There is no web view: text is laid out by TextKit, and diagrams are
drawn with CoreGraphics.

## Build and run

The Nix shell provides Zig and the macOS SDK.

```sh
nix develop -c zig build                    # zig-out/Applications/mdv.app and zig-out/bin/mdv
nix develop -c zig build run -- README.md   # build, then open a file
nix develop -c zig build test               # parser, diagram layout and highlighting
nix develop -c zig build icon               # redraw the icon from tools/icon.zig
open zig-out/Applications/mdv.app --args "$PWD/README.md"
```

Three steps measure a part of the app on Markdown files that you name:

```sh
nix develop -c zig build speed-text -- README.md     # parse, build and lay out, without a window
nix develop -c zig build speed-window -- README.md   # open, zoom, reload, scroll, resize
nix develop -c zig build pictures -- README.md       # hash what the window shows
```

To check that a change keeps every pixel, save the output of `pictures` before and after it, and
compare the two with `diff`.

The app needs Apple Silicon. Zig targets the macOS version of the build machine, so the binary
needs that version or later. It must be linked against the macOS 26 SDK or later, because AppKit
gives the Liquid Glass design only to such binaries. The flake provides that SDK.

## What it does

- Opens `.md` files from the Open panel, the command line, the Dock, Finder's "Open With", or a
  drop on a window. File > Open Recent lists the documents that you opened last.
- The command `mdv FILE` opens a file in the app that runs, or else in the installed one, and
  returns at once. `mdv -` shows what it reads from standard input.
- File > Open in Editor opens the document in the default application for plain text files.
- Shows up to 8 documents, each in its own window. Started without a file, it opens the documents
  that were open when it quit, with the same windows and scroll positions.
- Reloads a document when its file changes on disk, and keeps the scroll position and the
  selection. When the new file cannot be shown, the old content stays and the window subtitle says
  why.
- Lists the headings in a sidebar. Select one to go to it. As you scroll, the sidebar selects the
  heading of the section at the top of the window.
- Follows the system appearance and accent color.
- Copy, print and zoom work on the whole document, diagrams included. In plain text, a copied table
  has one line for each row, with tabs between the cells. Find searches everything but the texts in
  diagrams. The zoom applies to every window, and the viewer remembers it.
- Print fits the text to the width of the page. The size of the window, the zoom and Full Width do
  not change the pages.
- View > Full Width makes the text column as wide as the window, so that there is less to scroll.
  It applies to every window, and the viewer remembers it.
- A table too wide for the text column scrolls sideways on its own. Find scrolls it to a match, and
  copying the text around it copies the table too. On paper, its columns get narrower instead.
- Links to headings, by the names that GitHub gives them, scroll there. Links to other Markdown
  files show them in the same window, and web and mail links go to the default application. A
  link to any other local file shows the file in Finder and does not open it, so a document
  cannot run a script with one click.
- VoiceOver reads the alternative text of an image, the texts in a diagram, the state of a check box
  in a task list, and the text of a table that scrolls sideways.
- Back and Forward (Go menu, Command-[ and Command-], or the toolbar) return to the files and
  scroll positions that a window showed. Each window keeps its last 32 steps.
- Loads an image from the network only after you approve it. A document with `https` images
  shows a warning that lists each address in full. When an approved address redirects, the
  viewer does not follow it, and asks about the new address. The decision lasts until the
  viewer quits, and View > Load Remote Images asks again. The viewer keeps no cookies and no
  cache. It does not load images over plain `http`, or from an address with a user name,
  non-ASCII characters or spaces, because such an address can hide its real host.

Markdown: CommonMark blocks and inlines, plus GFM tables, task lists, strikethrough, autolinks,
alerts and footnotes, and YAML front matter. Images load from local files, and from `https`
addresses that you approve.

Formulas between `$` or `$$` become one line of text: `\frac{N^2}{2}` is shown as N²/2. Greek
letters, operators, functions, roots, sub- and superscripts work. A formula with any other TeX
command, such as a matrix, is shown as its source, and so is a `math` code block.

Raw HTML: comments are hidden, and `<br>`, `<img>` (with `width` and `height`) and `<a href>`
work. `<b>`, `<strong>`, `<i>`, `<em>`, `<s>`, `<del>`, `<code>`, `<kbd>`, `<sub>` and `<sup>`
style their text. `<h1>` to `<h6>` at the start of a line are headings, and `<details>` is always
open, with its `<summary>` in bold. The tags `p`, `div`, `span`, `center` and `picture` are
dropped but keep their content. Links lead to `<a name>`, and to the `id` of an `<a>`, a heading or
a dropped tag. Other HTML is shown as text.

Mermaid: `flowchart`/`graph`, `sequenceDiagram`, `stateDiagram`, `classDiagram`, `erDiagram`,
`pie` and `gantt`. A diagram that cannot be laid out is shown as its source, with the reason. In a
`gantt` chart, the days that `excludes` names are shaded, and do not count towards durations. A
subgraph or a composite state always has the direction of its diagram. The `@{ … }` syntax of
Mermaid 11 is not supported.

Syntax highlighting: fenced code blocks in Bash, C, C++, CSS, Fish, Go, HCL (Terraform), HTML,
JavaScript, JSON, Kotlin, Nix, Python, Rust, Swift, TOML, TSX, TypeScript, YAML and Zig are
colored with tree-sitter. The fence names the language, for example `py` or `python`. Other code
blocks are shown plain. The licenses of tree-sitter and the grammars are in the app bundle, in
`Contents/Resources/licenses`.

## Design

| File | Role |
|:-----|:-----|
| `src/markdown.zig`, `src/markdown_inline.zig` | Markdown to a flat event stream |
| `src/markdown_math.zig` | TeX formulas to text for that stream |
| `src/mermaid.zig`, `src/mermaid/` | Mermaid source to a display list |
| `src/highlight.zig`, `src/highlight_languages.zig` | Code to colored spans, with tree-sitter |
| `src/query_image.c`, `tools/queries.zig` | The highlight queries, compiled during the build |
| `src/highlight_hcl.scm` | The highlight query for Terraform, whose grammar has none |
| `src/scene.zig` | The display list: shapes, lines and text with semantic colors |
| `src/render.zig` | Events to an attributed string for TextKit |
| `src/text_system.zig` | The TextKit classes that lay out and draw that string |
| `src/canvas.zig` | Display list to CoreGraphics, as a text attachment |
| `src/image_file.zig` | Local images, and the size limit of every image |
| `src/remote.zig`, `src/address.zig` | Remote images: which addresses, approval and fetching |
| `src/document.zig` | The document pool, windows, loading, reloading and printing |
| `src/find.zig` | The text that the find bar searches, and where its matches are |
| `src/history.zig` | The files and scroll positions that a window showed |
| `src/main.zig` | Application delegate, menus, toolbar |
| `src/command.zig` | The `mdv` command, which passes files to the app |
| `src/objc.zig`, `src/cocoa.zig` | Objective-C runtime bindings |
| `tools/speed_text.zig`, `tools/speed_window.zig`, `tools/pictures.zig` | The measuring steps |
| `tools/harness.zig`, `src/app.zig` | What those steps share, and what they use of the app |

The parser and the diagram layout are plain Zig. They do not allocate and do not recurse: all
working memory is static, which bounds what the viewer accepts. tree-sitter is the exception: it
allocates with malloc, so highlighting has limits of size and time instead.

| Limit | Value |
|:------|------:|
| File size | 4 MB |
| Open documents | 8 |
| Parser events per document | 262144 |
| Block nesting depth | 16 |
| Diagrams per document | 64 |
| Headings in the sidebar | 2048 |
| Footnotes | 256 |
| Back and Forward steps per window | 32 |
| Image | 64 million pixels |
| Remote image | 16 MB |
| Highlighted code block | 32 KB |
| Colored spans per code block | 16384 |
| Highlighting time | 0.1 s per block, 1 s per document |

A file over 4 MB does not open. Past the other limits the viewer degrades: deeper nesting is
shown as plain text, a code block is shown without colors, an image is shown as its alternative
text, and a diagram or the tail of a document that does not fit is replaced by a notice. A row
of a table with 6 columns takes 20 parser events, so such a table ends after 13,000 rows. To lay
out that many takes the viewer about 6 seconds, which a higher limit would only make longer.

## License

mdv is under the [MIT license](LICENSE). `docs/TIGER_STYLE.md` is a copy of TigerBeetle's style
guide, which is under the [Apache License 2.0](docs/TIGER_STYLE.LICENSE).

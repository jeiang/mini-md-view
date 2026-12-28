//! Tests for the Markdown parser. Events are printed in an HTML-like notation and compared.

const std = @import("std");
const markdown = @import("markdown.zig");

var storage: markdown.Storage = undefined;
var source_buffer: [4096]u8 = undefined;
var output_buffer: [16 * 1024]u8 = undefined;

const Output = struct {
    count: usize = 0,

    fn add(output: *Output, comptime fmt: []const u8, args: anytype) void {
        const printed = std.fmt.bufPrint(
            output_buffer[output.count..],
            fmt,
            args,
        ) catch unreachable;
        output.count += printed.len;
    }
};

fn print(events: []const markdown.Event) []const u8 {
    var output: Output = .{};
    for (events) |event| switch (event) {
        .blockquote_start => |alert| switch (alert) {
            .none => output.add("<quote>", .{}),
            else => output.add("<quote {s}>", .{@tagName(alert)}),
        },
        .blockquote_end => output.add("</quote>", .{}),
        .list_start => |list| output.add("<{s}{s}{d}>", .{
            if (list.ordered) "ol" else "ul",
            if (list.tight) "" else " loose ",
            list.start,
        }),
        .list_end => output.add("</list>", .{}),
        .item_start => |task| output.add("<li{s}>", .{switch (task) {
            .none => "",
            .unchecked => " todo",
            .checked => " done",
        }}),
        .item_end => output.add("</li>", .{}),
        .paragraph_start => output.add("<p>", .{}),
        .paragraph_end => output.add("</p>", .{}),
        .heading_start => |level| output.add("<h{d}>", .{level}),
        .heading_end => output.add("</h>", .{}),
        .code_block_start => |info| output.add("<pre {s}>", .{info}),
        .code_line => |line| output.add("{s}|", .{line}),
        .code_block_end => output.add("</pre>", .{}),
        .thematic_break => output.add("<hr>", .{}),
        .table_start => |columns| output.add("<table {d}>", .{columns}),
        .table_end => output.add("</table>", .{}),
        .row_start => |header| output.add("<tr{s}>", .{if (header) " head" else ""}),
        .row_end => output.add("</tr>", .{}),
        .cell_start => |cell_align| output.add("<td {s}>", .{@tagName(cell_align)}),
        .cell_end => output.add("</td>", .{}),
        .footnote_start => |number| output.add("<fn {d}>", .{number}),
        .footnote_end => output.add("</fn>", .{}),
        .footnote_reference => |number| output.add("<ref {d}>", .{number}),
        .text => |bytes| output.add("{s}", .{bytes}),
        .code => |bytes| output.add("<code>{s}</code>", .{bytes}),
        .soft_break => output.add("<soft>", .{}),
        .hard_break => output.add("<br>", .{}),
        .emphasis_start => output.add("<em>", .{}),
        .emphasis_end => output.add("</em>", .{}),
        .strong_start => output.add("<b>", .{}),
        .strong_end => output.add("</b>", .{}),
        .strike_start => output.add("<s>", .{}),
        .strike_end => output.add("</s>", .{}),
        .code_start => output.add("<kbd>", .{}),
        .code_end => output.add("</kbd>", .{}),
        .subscript_start => output.add("<sub>", .{}),
        .subscript_end => output.add("</sub>", .{}),
        .superscript_start => output.add("<sup>", .{}),
        .superscript_end => output.add("</sup>", .{}),
        .anchor => |name| output.add("<#{s}>", .{name}),
        .link_start => |destination| output.add("<a {s}>", .{destination}),
        .link_end => output.add("</a>", .{}),
        .image_start => |image| if (image.width > 0 or image.height > 0)
            output.add("<img {s} {d}x{d}>", .{ image.source, image.width, image.height })
        else
            output.add("<img {s}>", .{image.source}),
        .image_end => output.add("</img>", .{}),
    };
    return output_buffer[0..output.count];
}

fn expect(source: []const u8, expected: []const u8) !void {
    const result = markdown.parse(&storage, source);
    try std.testing.expect(!result.truncated);
    try std.testing.expectEqualStrings(expected, print(result.events));
}

test "markdown: paragraphs and headings" {
    try expect("hello\nworld\n\nnext", "<p>hello<soft>world</p><p>next</p>");
    try expect("# One\n## Two ##\n#nope", "<h1>One</h>" ++ "<h2>Two</h>" ++ "<p>#nope</p>");
    try expect("Title\n=====\nSub\n---\n", "<h1>Title</h><h2>Sub</h>");
    try expect("a\n\n---\n\nb", "<p>a</p><hr><p>b</p>");
    try expect("line  \nbreak\\\nagain", "<p>line<br>break<br>again</p>");
}

test "markdown: emphasis" {
    try expect("*a* **b** ***c*** ~~d~~", "<p><em>a</em> <b>b</b> <em><b>c</b></em> <s>d</s></p>");
    try expect("snake_case_name and _em_", "<p>snake_case_name and <em>em</em></p>");
    try expect("**a *b* c**", "<p><b>a <em>b</em> c</b></p>");
    try expect("2 * 3 * 4", "<p>2 * 3 * 4</p>");
    try expect("\\*not\\* `co*de` ``a ` b``", "<p>*not* <code>co*de</code> <code>a ` b</code></p>");
    try expect("*unclosed", "<p>*unclosed</p>");
}

test "markdown: links and images" {
    try expect("[text](http://a.b/c \"title\") end", "<p><a http://a.b/c>text</a> end</p>");
    try expect("![alt *x*](img.png)", "<p><img img.png>alt <em>x</em></img></p>");
    try expect("[ref][id] [id] [no]\n\n[id]: <http://x.y>", "<p><a http://x.y>ref</a> " ++
        "<a http://x.y>id</a> [no]</p>");
    try expect("see https://a.b/c. and <http://d.e>", "<p>see <a https://a.b/c>https://a.b/c</a>" ++
        ". and <a http://d.e>http://d.e</a></p>");
    try expect("[a](b) ] [", "<p><a b>a</a> ] [</p>");
    try expect("[![badge](i.svg)](http://x)", "<p><a http://x><img i.svg>badge</img></a></p>");
    try expect("&amp; &#65; &#x1F600; &nope;", "<p>& A \u{1F600} &nope;</p>");
}

test "markdown: entities and escapes in addresses" {
    try expect(
        "[a](b\\_c\\)?d&amp;e \"t\") [f](<g\\*&#x1F600; h>) [i](j\\k\\\\)",
        "<p><a b_c)?d&e>a</a> <a g*\u{1F600} h>f</a> <a j\\k\\>i</a></p>",
    );
    try expect(
        "[a] ![b][c]\n\n[a]: d\\_e?f&amp;g\n[c]: <&#228;.png>",
        "<p><a d_e?f&g>a</a> <img \u{E4}.png>b</img></p>",
    );
    try expect(
        "<a href=\"b\\_c?d&amp;e\" id=\"&lt;\">f</a> <img src=\"g&amp;h\" alt=\"&quot;i\\_\">",
        "<p><#<><a b\\_c?d&e>f</a> <img g&h>\"i\\_</img></p>",
    );
    try expect(
        "https://a.b/c\\_d?e&amp;f",
        "<p><a https://a.b/c_d?e&f>https://a.b/c_d?e&f</a></p>",
    );
    try expect("<https://a.b/?c&amp;d>", "<p><a https://a.b/?c&d>https://a.b/?c&d</a></p>");
}

test "markdown: lists" {
    try expect("- a\n- b\n", "<ul1><li><p>a</p></li><li><p>b</p></li></list>");
    try expect("- a\n\n- b\n", "<ul loose 1><li><p>a</p></li><li><p>b</p></li></list>");
    try expect(
        "1. a\n   - x\n   - y\n2. b",
        "<ol1><li><p>a</p><ul1><li><p>x</p></li><li><p>y</p></li></list></li>" ++
            "<li><p>b</p></li></list>",
    );
    try expect("- [ ] todo\n- [x] done", "<ul1><li todo><p>todo</p></li>" ++
        "<li done><p>done</p></li></list>");
    try expect("- a\nlazy\n\npara", "<ul1><li><p>a<soft>lazy</p></li></list><p>para</p>");
    try expect("- a\n+ b", "<ul1><li><p>a</p></li></list><ul1><li><p>b</p></li></list>");
    try expect("- a\n\n1. b\n2. c", "<ul1><li><p>a</p></li></list>" ++
        "<ol1><li><p>b</p></li><li><p>c</p></li></list>");
    try expect("text\n- item", "<p>text</p><ul1><li><p>item</p></li></list>");
    try expect("text\n2. not a list", "<p>text<soft>2. not a list</p>");
}

test "markdown: blockquotes and code" {
    try expect("> a\n> b\n\nc", "<quote><p>a<soft>b</p></quote><p>c</p>");
    try expect("> - a\n>   b\n> > c", "<quote><ul1><li><p>a<soft>b</p></li></list>" ++
        "<quote><p>c</p></quote></quote>");
    try expect("```zig\nconst a = 1;\n\n  b\n```\nx", "<pre zig>const a = 1;||  b|</pre><p>x</p>");
    try expect("    code\n\n    more\n\nx", "<pre >code||more|</pre><p>x</p>");
    try expect("- item\n  ```\n  in\n  ```", "<ul1><li><p>item</p><pre >in|</pre></li></list>");
    try expect("```\nunclosed", "<pre >unclosed|</pre>");
}

test "markdown: tables" {
    try expect(
        "| a | b |\n|:--|--:|\n| 1\\|2 | `x\\|y\\n` |\n| only |\n\nafter",
        "<table 2><tr head><td left>a</td><td right>b</td></tr>" ++
            "<tr><td left>1|2</td><td right><code>x|y\\n</code></td></tr>" ++
            "<tr><td left>only</td><td right></td></tr></table><p>after</p>",
    );
    try expect(
        "a | b\n--|--",
        "<table 2><tr head><td default>a</td><td default>b</td></tr></table>",
    );
    try expect("a | b\n---", "<h2>a | b</h>");
}

test "markdown: footnotes" {
    try expect(
        "A[^b] and[^a] again[^B].\n\n[^a]: First.\n[^b]: Second *x*.\n",
        "<p>A<ref 1> and<ref 2> again<ref 1>.</p>" ++
            "<hr><fn 1><p>Second <em>x</em>.</p></fn><fn 2><p>First.</p></fn>",
    );
    try expect(
        "[^n]: One\n    two\n\n    Para.\n\n        code\nAfter[^n]",
        "<p>After<ref 1></p><hr><fn 1><p>One<soft>two</p><p>Para.</p><pre >code|</pre></fn>",
    );
    try expect("Text\n[^n]: Note\n\n[^n]", "<p>Text</p><p><ref 1></p><hr><fn 1><p>Note</p></fn>");
    try expect(
        "- a\n[^n]: Note\n\nb[^n]",
        "<ul1><li><p>a</p></li></list><p>b<ref 1></p><hr><fn 1><p>Note</p></fn>",
    );
    try expect("[^u]: Unused\n\nNo[^x] [^] x[^a b]", "<p>No[^x] [^] x[^a b]</p>");
    try expect("[^a]: One\n[^A]: Two\n\nx[^a]", "<p>x<ref 1></p><hr><fn 1><p>One</p></fn>");
    try expect("[^a]:\n\nx[^a]", "<p>x<ref 1></p><hr><fn 1></fn>");
    try expect(" [^a]: x\n\n[^a]", "<p>[^a]: x</p><p>[^a]</p>");
    try expect("```\n[^a]: x\n```\n[^a]", "<pre >[^a]: x|</pre><p>[^a]</p>");
    try expect("<!--\n[^a]: x\n-->\n[^a]", "<p>[^a]</p>");
    try expect(
        "`[^a]` [^a]\n\n[^a]: x",
        "<p><code>[^a]</code> <ref 1></p><hr><fn 1><p>x</p></fn>",
    );
    try expect(
        "> q[^a]\n\n[^a]: x[^a]",
        "<quote><p>q<ref 1></p></quote><hr><fn 1><p>x<ref 1></p></fn>",
    );
    // Numbers follow the order in which references are parsed.
    try expect(
        "[^a]: x[^b]\n[^b]: y\n\nz[^a]",
        "<p>z<ref 2></p><hr><fn 1><p>y</p></fn><fn 2><p>x<ref 1></p></fn>",
    );
    try expect(
        "[link [^a]](u)\n\n[^a]: x",
        "<p><a u>link <ref 1></a></p><hr><fn 1><p>x</p></fn>",
    );
}

test "markdown: HTML comments" {
    try expect("a <!-- hidden --> b", "<p>a  b</p>");
    try expect("a <!-- one\ntwo --> b", "<p>a  b</p>");
    try expect("a\n\n<!--\nhidden\n\n[r]: <u>\nhidden -->\nb [r]", "<p>a</p><p>b [r]</p>");
    try expect("<!-- one line --> rest\nb", "<p>b</p>");
    try expect("a\n<!-- in paragraph -->\nb", "<p>a<soft><soft>b</p>");
    try expect("a\n\n<!-- open\n\n# hidden", "<p>a</p>");
    try expect("> <!--\n> x\n\ny", "<quote></quote><p>y</p>");
    try expect("a <!-- open", "<p>a <!-- open</p>");
    try expect("`<!-- x -->`", "<p><code><!-- x --></code></p>");
    try expect("```\n<!--\n```\nb", "<pre ><!--|</pre><p>b</p>");
    const result = markdown.parse(&storage, "<!--\nmany words here\n-->\none two");
    try std.testing.expectEqual(2, result.word_count);
}

test "markdown: HTML tags" {
    try expect("a<br>b<br/>c<BR />d", "<p>a<br>b<br>c<br>d</p>");
    try expect("a<br x>b</br>", "<p>a<br x>b</br></p>");
    try expect(
        "<img src=\"a.png\" alt=\"A b\"> <IMG SRC='b c.png' width=96> " ++
            "<img src=d.png height=\"20\">",
        "<p><img a.png>A b</img> <img b c.png 96x0></img> <img d.png 0x20></img></p>",
    );
    try expect(
        "<img src=\"a.png\" width=\"50%\" height=\"10em\"/> <img alt=\"x\"> <img src=\"\">",
        "<p><img a.png></img> <img alt=\"x\"> <img src=\"\"></p>",
    );
    try expect("<img\nsrc=\"a.png\"\nwidth=8 height=9>", "<p><img a.png 8x9></img></p>");
    try expect("<img src=\"a.png\" alt=\"x>", "<p><img src=\"a.png\" alt=\"x></p>");
    try expect(
        "<a href=\"http://x\">link *em*</a> end",
        "<p><a http://x>link <em>em</em></a> end</p>",
    );
    try expect("<A HREF='#t'>t</A>", "<p><a #t>t</a></p>");
    try expect("<a href=\"x&amp;y\">open", "<p><a href=\"x&amp;y\">open</p>");
    try expect("close</a>", "<p>close</a></p>");
    try expect("<a>t</a>", "<p><a>t</a></p>");
    try expect("<a href=x>a\n\nb</a>", "<p><a href=x>a</p><p>b</a></p>");
    try expect("*a <a href=x>b* c</a>", "<p>*a <a x>b* c</a></p>");
    try expect("[a <a href=x>b](u) c</a>", "<p><a u>a <a href=x>b</a> c</a></p>");
    try expect("<a href=x>[a](u)</a>", "<p><a x>a</a></p>");
    try expect("<a href=x><img src=i.png></a>", "<p><a x><img i.png></img></a></p>");
    try expect(
        "<p align=\"center\">\n  <img src=\"icon.png\" width=\"96\">\n</p>",
        "<p><img icon.png 96x0></img></p>",
    );
    try expect("<div align=\"center\">\n\n# T\n\n</div>", "<h1>T</h>");
    try expect("a <span class=x>*b*</span> <center>c</center>", "<p>a <em>b</em> c</p>");
    try expect("a\n<div>\nb", "<p>a<soft>b</p>");
    try expect("<picture><img src=p.png></picture>", "<p><img p.png></img></p>");
    try expect(
        "<picture>\n<source srcset=\"a\">\n<img src=b>\n</picture>",
        "<p><img b></img></p>",
    );
    try expect("<span", "<p><span</p>");
    try expect("<span x=\"1\"y>a", "<p><span x=\"1\"y>a</p>");
    try expect(
        "`<br><img src=a> <a href=b>c</a>`",
        "<p><code><br><img src=a> <a href=b>c</a></code></p>",
    );
    try expect("```\n<img src=a>\n<p>\n```", "<pre ><img src=a>|<p>|</pre>");
}

test "markdown: HTML tags that style text" {
    try expect(
        "<strong>a</strong> <em>b</em> <del>c</del> <code>*d* &lt;</code> <kbd>e</kbd>",
        "<p><b>a</b> <em>b</em> <s>c</s> <kbd><em>d</em> <</kbd> <kbd>e</kbd></p>",
    );
    try expect("H<SUB>2</SUB>O m<sup>2</sup>", "<p>H<sub>2</sub>O m<sup>2</sup></p>");
    try expect("<strong>a <em>b</strong> c</em>", "<p><b>a <em>b</b> c</em></p>");
    try expect("*a <strong>b* c</strong>*", "<p><em>a <b>b* c</b></em></p>");
    try expect("<strong>a", "<p><strong>a</p>");
    try expect("<strong>a\n\nb</strong>", "<p><strong>a</p><p>b</strong></p>");
    try expect("<strong>[a</strong>](u)", "<p><b>[a</b>](u)</p>");
    try expect("[<strong>a](u)</strong>", "<p><a u><strong>a</a></strong></p>");
}

test "markdown: HTML anchors" {
    try expect("a <a name=\"x\">*t*</a> b", "<p>a <#x><em>t</em> b</p>");
    try expect("<a id=\"x\"></a>\n# T", "<#x><h1>T</h>");
    try expect("# <a name=\"x\"/>T", "<h1><#x>T</h>");
    try expect("<a href=\"u\" id=\"x\">t</a></a>", "<p><#x><a u>t</a></a></p>");
    try expect("<div id=x>\n<a id=y></a>\n<p>t</p>\n</div>", "<p><#x><#y>t</p>");
}

test "markdown: HTML headings and summaries" {
    try expect(
        "<h1 align=\"center\">A <code>b</code></h1>\n<p>c</p>",
        "<h1>A <kbd>b</kbd></h><p>c</p>",
    );
    try expect("a\n<div><H2 id=x>\n  *b*\n</H2></div>", "<p>a</p><h2><#x><em>b</em></h>");
    try expect("a <h1>b</h1>", "<p>a b</p>");
    try expect("<h1>a\n\nb</h1>", "<p>a</p><p>b</p>");
    try expect("`<h1>a</h1>`", "<p><code><h1>a</h1></code></p>");
    try expect("a\n<!--\n<h1>b</h1>\n-->", "<p>a<soft></p>");
    try expect(
        "<details>\n<summary>s</summary>\n\nc\n\n</details>",
        "<p><b>s</b></p><p>c</p>",
    );
    try expect(
        "- <details><summary>s</summary>\n  c</details>\n- d",
        "<ul1><li><p><b>s</b></p><p>c</p></li><li><p>d</p></li></list>",
    );
}

test "markdown: formulas" {
    try expect(
        "$x_1 \\le \\frac{a}{2}$, $\\Delta E_{00} < 10^{-4}$",
        "<p><em>x</em><sub>1</sub> ≤ <em>a</em>/2, Δ<em>E</em><sub>00</sub> < 10<sup>−4</sup></p>",
    );
    try expect(
        "$$\n\\text{DR} = \\sqrt{N + 1}\\ \\text{dB}\n$$",
        "<p>DR = √(<em>N </em>+ 1) dB</p>",
    );
    try expect(
        "$\\frac{1 + x}{\\max(x, y)}$",
        "<p>(1 + <em>x</em>)/max(<em>x</em>, <em>y</em>)</p>",
    );
    try expect("$2^{n_i}$", "<p>2<sup><em>n</em><sub><em>i</em></sub></sup></p>");
    try expect("$10\\times$ $-1$ $2\\times 3$", "<p>10× −1 2 × 3</p>");
    try expect("$\\mathbf{\\sim 5\\%}$ $\\mathbb{R}^2$", "<p><b>∼ 5%</b> ℝ<sup>2</sup></p>");
    try expect("$`a_b/c`$", "<p><em>a</em><sub><em>b</em></sub>/<em>c</em></p>");
    try expect(
        "| $a \\| b$ |\n|---|",
        "<table 1><tr head><td default><em>a</em>|<em>b</em></td></tr></table>",
    );
}

test "markdown: text that is not a formula" {
    for ([_][]const u8{
        "$5 and $10, US$5 or 5$",
        "$HOME/bin:$PATH and $A-$B",
        "$(dirname \"$0\") and $x${y}",
        "$ a$ $a $ $$ $$",
        "$a\nb$",
        "$$a",
    }) |text| {
        const result = markdown.parse(&storage, text);
        for (result.events[1 .. result.events.len - 1]) |event| {
            try std.testing.expect(event == .text or event == .soft_break);
        }
    }
    try expect("\\$a$ `$a$`", "<p>$a$ <code>$a$</code></p>");
}

test "markdown: a formula that is not supported is shown as its source" {
    for ([_][]const u8{
        "$\\begin{matrix}a\\end{matrix}$",
        "$\\unknown$",
        "$a_{b$",
        "$a}$",
        "$a^$",
        "$a & b$",
        "$\\frac{a}$",
        "$\\text{a$",
        "$\\sqrt{}$",
        "$\\\\$",
        "$" ++ "{{{{{{{{{{{{{{{{{a}}}}}}}}}}}}}}}}}" ++ "$",
    }) |source| {
        const result = markdown.parse(&storage, source);
        try std.testing.expectEqual(3, result.events.len);
        try std.testing.expectEqualStrings(source, result.events[1].code);
    }
}

test "markdown: alerts" {
    try expect("> [!NOTE]\n> Body *x*.", "<quote note><p>Body <em>x</em>.</p></quote>");
    try expect("> [!tip]  \n> a", "<quote tip><p>a</p></quote>");
    try expect("> [!Important]\n>\n> a", "<quote important><p>a</p></quote>");
    try expect("> [!WARNING]\n> - a", "<quote warning><ul1><li><p>a</p></li></list></quote>");
    try expect("> [!CAUTION]", "<quote caution></quote>");
    try expect("> [!x]\n> a", "<quote><p>[!x]<soft>a</p></quote>");
    try expect("> [!NOTE] a", "<quote><p>[!NOTE] a</p></quote>");
    try expect("> a\n> [!NOTE]", "<quote><p>a<soft>[!NOTE]</p></quote>");
    try expect("- > [!TIP]\n  > a", "<ul1><li><quote tip><p>a</p></quote></li></list>");
    try expect("> > [!NOTE]\n> > a", "<quote><quote note><p>a</p></quote></quote>");
    try expect("    > [!NOTE]", "<pre >> [!NOTE]|</pre>");
    try expect("`> [!NOTE]`", "<p><code>> [!NOTE]</code></p>");
}

test "markdown: front matter" {
    try expect(
        "---\ntitle: A\ntags: [x]\n---\n# T",
        "<pre yaml>title: A|tags: [x]|</pre><h1>T</h>",
    );
    try expect("---\r\na: 1\r\n...\r\nb", "<pre yaml>a: 1|</pre><p>b</p>");
    try expect("---\n---\nb", "<pre yaml></pre><p>b</p>");
    try expect("---\na: 1\n\nb", "<hr><p>a: 1</p><p>b</p>");
    try expect("x\n\n---\na: 1\n---\n", "<p>x</p><hr><h2>a: 1</h>");
    try expect("---\n[r]: <u>\n---\n[r]", "<pre yaml>[r]: <u>|</pre><p>[r]</p>");
    const result = markdown.parse(&storage, "---\nmany words here\n---\none two");
    try std.testing.expectEqual(2, result.word_count);
}

test "markdown: every prefix and every single-byte mutation parses" {
    const sample = "# T\n> - [x] *a* **b** `c` [d](e) ![f](g)\n>   1. x\n\n```m\ny\n```\n" ++
        "| a | b |\n|---|:-:|\n| 1 | 2 |\n\n[r]: <u>\n<br>&amp;~~z~~ https://q.r\n" ++
        "$\\frac{a}{b_1}^\\circ-\\text{c}$ $$\\sqrt x$$\n";
    for (0..sample.len + 1) |length| {
        const result = markdown.parse(&storage, sample[0..length]);
        try std.testing.expect(!result.truncated);
    }
    const mutations = "*_`[]()<>!#-|~&\\ \n${}^";
    for (0..sample.len) |index| {
        for (mutations) |mutation| {
            @memcpy(source_buffer[0..sample.len], sample);
            source_buffer[index] = mutation;
            const result = markdown.parse(&storage, source_buffer[0..sample.len]);
            try std.testing.expect(balanced(result.events));
        }
    }
}

test "markdown: extensions survive every prefix and every single-byte mutation" {
    const sample = "---\na: b\n---\n> [!NOTE]\n> n[^x]\n\n<!--\nc\n-->\n" ++
        "<p align=\"center\"><img src='i.png' width=9 alt=\"q\"></p>\n" ++
        "<a href=\"u\">*l*</a> t[^y]\n\n[^x]: one\n    two[^y]\n\n- i\n[^y]: three\n" ++
        "\n<h2 id=q>\n<sup>*s*</sup><a id=\"w\"></a></h2>\n<summary>u</summary>";
    for (0..sample.len + 1) |length| {
        const result = markdown.parse(&storage, sample[0..length]);
        try std.testing.expect(!result.truncated);
        try std.testing.expect(balanced(result.events));
    }
    const mutations = "[]^:<>!-\"'= \n";
    for (0..sample.len) |index| {
        for (mutations) |mutation| {
            @memcpy(source_buffer[0..sample.len], sample);
            source_buffer[index] = mutation;
            const result = markdown.parse(&storage, source_buffer[0..sample.len]);
            try std.testing.expect(balanced(result.events));
        }
    }
}

/// Checks that start and end events nest properly.
fn balanced(events: []const markdown.Event) bool {
    var stack: [64]std.meta.Tag(markdown.Event) = undefined;
    var depth: usize = 0;
    for (events) |event| {
        const name = @tagName(event);
        if (std.mem.endsWith(u8, name, "_start")) {
            if (depth == stack.len) return false;
            stack[depth] = event;
            depth += 1;
        } else if (std.mem.endsWith(u8, name, "_end")) {
            if (depth == 0) return false;
            depth -= 1;
            const start_name = @tagName(stack[depth]);
            const stem = name[0 .. name.len - "_end".len];
            const start_stem = start_name[0 .. start_name.len - "_start".len];
            if (!std.mem.eql(u8, start_stem, stem)) return false;
        }
    }
    return depth == 0;
}

test "markdown: pathological input stays bounded" {
    const size = 256 * 1024;
    const buffer = try std.testing.allocator.alloc(u8, size);
    defer std.testing.allocator.free(buffer);
    for ([_][]const u8{ "*a ", "[", "`` ` ", "> ", "- ", "](", "a_b ", "|" }) |pattern| {
        for (buffer, 0..) |*byte, index| byte.* = pattern[index % pattern.len];
        const result = markdown.parse(&storage, buffer);
        try std.testing.expect(balanced(result.events));
    }
}

test "markdown: many openers without a closer take linear time" {
    const io = std.testing.io;
    const buffer = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(buffer);
    for ([_][]const u8{ "<", "<a:/", "<a@", "[a](", "[a](<", "[a](<!--" }) |pattern| {
        for (buffer, 0..) |*byte, index| byte.* = pattern[index % pattern.len];
        buffer[buffer.len - 1] = '>';
        const start = std.Io.Clock.cpu_thread.now(io);
        const result = markdown.parse(&storage, buffer);
        const duration = start.untilNow(io, .cpu_thread);
        try std.testing.expect(balanced(result.events));
        // Linear time is under 20 ms in a debug build, and quadratic time is over 2 s.
        try std.testing.expect(duration.toMilliseconds() < 1000);
    }
}

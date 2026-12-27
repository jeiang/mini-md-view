//! Markdown inline parser: one block of text to inline events.
//!
//! The parser works in three passes over a token array, without recursion:
//! 1. Scan the text into tokens. Links are resolved here, with a backward search for the opener.
//! 2. Match emphasis delimiters, which records on each delimiter run the spans it opens and closes.
//! 3. Emit events in token order.
//!
//! The text is mutable: entities and the escapes in addresses are decoded in place, which works
//! because an entity is never shorter than its UTF-8 encoding.
//!
//! HTML is interpreted only for a small subset: comments are hidden, `<br>` is a line break,
//! `<img>` is an image, `<a href>` is a link, the tags of `html_styles` style their content, and
//! the tags of `html_wrappers` are dropped. A link can lead to the `id` of these tags, and to
//! `<a name>`. Any other tag is text.
//!
//! Formulas between `$` or `$$` become tokens in `markdown_math.zig`.

const std = @import("std");
const assert = std.debug.assert;
const markdown = @import("markdown.zig");
const math = @import("markdown_math.zig");
const Event = markdown.Event;
const Definition = markdown.Definition;
const Footnote = markdown.Footnote;

pub const tokens_max = 1 << 15;

/// Spans that one delimiter run can open or close. Further delimiters stay literal.
const marks_max = 4;
/// How far back a closing delimiter searches for its opener, in tokens.
const opener_distance_max = 1024;
const code_span_size_max = 1 << 16;
const entity_size_max = 32;
const html_tag_size_max = 2048;
const footnote_label_size_max = 128;
/// Parentheses that a link destination can nest.
const destination_depth_max = 32;

/// HTML tags that are dropped, while their content stays. The block parser makes headings and
/// summaries of the ones that start a line.
const html_wrappers = [_][]const u8{
    "p",       "div",     "span", "center", "picture", "source",
    "details", "summary", "h1",   "h2",     "h3",      "h4",
    "h5",      "h6",
};

/// HTML tags that style the text up to their closing tag. Without one, the tag is text.
const html_styles = [_]struct { name: []const u8, style: Style }{
    .{ .name = "b", .style = .strong },      .{ .name = "strong", .style = .strong },
    .{ .name = "i", .style = .emphasis },    .{ .name = "em", .style = .emphasis },
    .{ .name = "s", .style = .strike },      .{ .name = "del", .style = .strike },
    .{ .name = "code", .style = .code },     .{ .name = "kbd", .style = .code },
    .{ .name = "sub", .style = .subscript }, .{ .name = "sup", .style = .superscript },
};

pub const Style = enum(u8) { emphasis, strong, strike, code, subscript, superscript };

const Mark = enum(u8) { emphasis, strong, strike };

const Kind = enum(u8) {
    text,
    /// Characters of a formula, which are not in the text.
    symbol,
    code,
    soft_break,
    hard_break,
    delimiter,
    /// `[` or `![` that has not found its closing bracket yet.
    link_open,
    image_open,
    /// `<a href>` that has not found its `</a>` yet.
    anchor_open,
    /// A tag of `html_styles` that has not found its closing tag yet.
    style_open,
    style_start,
    style_end,
    /// A name that links can lead to. While it is active, it waits for its `</a>`.
    anchor,
    link_start,
    link_end,
    image_start,
    image_end,
    /// `[^label]` with a footnote definition.
    footnote,
    /// A token that was cancelled, such as an autolink inside a link.
    skip,
};

pub const Token = struct {
    kind: Kind,
    /// Byte range in the text.
    start: u32,
    end: u32,
    /// Links, images and anchors: the address, or the name of the anchor. Symbols: the characters.
    destination: []const u8 = "",
    /// Style tags only.
    style: Style = undefined,
    /// Images only: the display size in pixels, or zero when the source does not give it.
    width: u32 = 0,
    height: u32 = 0,
    /// Footnotes only: the index of the footnote.
    footnote: u32 = 0,
    /// Bracket openers only: the opener before this one that was open at the time.
    opener_before: ?u32 = null,
    /// Delimiters only: the delimiter character, and how many are not yet matched.
    marker: u8 = 0,
    count: u8 = 0,
    can_open: bool = false,
    can_close: bool = false,
    /// Delimiters and bracket openers: whether the token can still take part in a match.
    active: bool = true,
    opens: [marks_max]Mark = undefined,
    open_count: u8 = 0,
    closes: [marks_max]Mark = undefined,
    close_count: u8 = 0,
};

pub const Input = struct {
    text: []u8,
    tokens: *[tokens_max]Token,
    definitions: []const Definition,
    /// Footnotes that have a definition. A reference gives a footnote its number.
    footnotes: []Footnote,
    footnote_count: *u32,
    /// Free space for the output events.
    events: []Event,
};

pub const Output = struct { event_count: u32, word_count: u32, truncated: bool };

const entities = [_]struct { name: []const u8, value: []const u8 }{
    .{ .name = "amp", .value = "&" },  .{ .name = "lt", .value = "<" },
    .{ .name = "gt", .value = ">" },   .{ .name = "quot", .value = "\"" },
    .{ .name = "apos", .value = "'" }, .{ .name = "nbsp", .value = "\u{a0}" },
    .{ .name = "copy", .value = "©" },
    .{ .name = "reg", .value = "®" },
    .{ .name = "trade", .value = "™" },
    .{ .name = "mdash", .value = "—" },
    .{ .name = "ndash", .value = "–" },
    .{ .name = "hellip", .value = "…" },
    .{ .name = "larr", .value = "←" },
    .{ .name = "rarr", .value = "→" },
    .{ .name = "uarr", .value = "↑" },
    .{ .name = "darr", .value = "↓" },
    .{ .name = "times", .value = "×" },
    .{ .name = "middot", .value = "·" },
    .{ .name = "bull", .value = "•" },
    .{ .name = "laquo", .value = "«" },
    .{ .name = "raquo", .value = "»" },
    .{ .name = "lsquo", .value = "‘" },
    .{ .name = "rsquo", .value = "’" },
    .{ .name = "ldquo", .value = "“" },
    .{ .name = "rdquo", .value = "”" },
    .{ .name = "deg", .value = "°" },
    .{ .name = "plusmn", .value = "±" },
};

const Target = struct { destination: []const u8, end: u32 };

/// Finds the next place of a string, or of any of some bytes, and remembers it. A text of many
/// openers without a closer would otherwise be searched to its end for every one of them.
const Search = struct {
    needle: []const u8,
    any: bool = false,
    /// The answer for every start from `start` to `place`.
    start: u32 = 1,
    place: u32 = 0,

    /// The first place at or after `start`, or the end of the text.
    fn from(search: *Search, text: []const u8, start: u32) u32 {
        assert(start <= text.len);
        if (start < search.start or start > search.place) {
            const found = if (search.any)
                std.mem.indexOfAnyPos(u8, text, start, search.needle)
            else
                std.mem.indexOfPos(u8, text, start, search.needle);
            search.start = start;
            search.place = @intCast(found orelse text.len);
        }
        return search.place;
    }
};

const Scanner = struct {
    text: []u8,
    tokens: *[tokens_max]Token,
    definitions: []const Definition,
    footnotes: []const Footnote,
    token_count: u32 = 0,
    position: u32 = 0,
    /// Start of the pending run of plain text.
    run_start: u32 = 0,
    /// The last bracket opener that has not been matched or cancelled.
    opener_last: ?u32 = null,
    /// `[` openers before this token are outside of a link, and cannot open another one.
    link_open_first: u32 = 0,
    /// Nothing of the current line is shown so far.
    line_empty: bool = true,
    /// The soft break before the current line.
    line_break: ?u32 = null,
    overflow: bool = false,
    comment_end: Search = .{ .needle = "-->" },
    formula_end: Search = .{ .needle = "$$" },
    address_end: Search = .{ .needle = "> \t\n", .any = true },
    address_scheme: Search = .{ .needle = "://" },
    at_sign: Search = .{ .needle = "@" },
    angle: Search = .{ .needle = "<" },
    destination_end: Search = .{ .needle = ">\n", .any = true },
    quote_double: Search = .{ .needle = "\"" },
    quote_single: Search = .{ .needle = "'" },
    parenthesis: Search = .{ .needle = ")" },

    fn token_add(scanner: *Scanner, token: Token) void {
        assert(token.start <= token.end);
        assert(token.end <= scanner.text.len);
        if (scanner.token_count == tokens_max) {
            scanner.overflow = true;
            return;
        }
        switch (token.kind) {
            .soft_break => {
                scanner.line_empty = true;
                scanner.line_break = scanner.token_count;
            },
            .anchor => {},
            else => scanner.line_empty = false,
        }
        scanner.tokens[scanner.token_count] = token;
        scanner.token_count += 1;
    }

    /// Emits the pending text up to `end`. The caller then moves `run_start`.
    fn run_flush(scanner: *Scanner, end: u32) void {
        assert(end <= scanner.text.len);
        if (end <= scanner.run_start) return;
        scanner.token_add(.{ .kind = .text, .start = scanner.run_start, .end = end });
        scanner.run_start = end;
    }

    /// Moves past a construct that produced tokens, so that the next text run starts after it.
    fn advance_to(scanner: *Scanner, position: u32) void {
        assert(position >= scanner.position);
        assert(position <= scanner.text.len);
        scanner.position = position;
        scanner.run_start = position;
    }

    fn byte_at(scanner: *const Scanner, position: u32) u8 {
        return if (position < scanner.text.len) scanner.text[position] else 0;
    }

    fn rest(scanner: *const Scanner) []const u8 {
        return scanner.text[scanner.position..];
    }

    fn scan(scanner: *Scanner) void {
        assert(scanner.position == 0);
        while (scanner.position < scanner.text.len and !scanner.overflow) {
            const position_old = scanner.position;
            switch (scanner.text[scanner.position]) {
                '\\' => scanner.scan_escape(),
                '`' => scanner.scan_code(),
                '*', '_', '~' => scanner.scan_delimiter(),
                '[' => if (!scanner.scan_footnote()) scanner.scan_bracket_open(1),
                '!' => if (scanner.byte_at(scanner.position + 1) == '[') {
                    scanner.scan_bracket_open(2);
                } else {
                    scanner.position += 1;
                },
                ']' => scanner.scan_bracket_close(),
                '<' => scanner.scan_angle(),
                '&' => scanner.scan_entity(),
                '$' => scanner.scan_formula(),
                '\n' => scanner.scan_break(),
                ':' => scanner.scan_url(),
                else => scanner.position += 1,
            }
            assert(scanner.position > position_old);
        }
        if (!scanner.overflow) scanner.run_flush(@intCast(scanner.text.len));
    }

    fn scan_escape(scanner: *Scanner) void {
        const next = scanner.byte_at(scanner.position + 1);
        if (next == '\n') {
            scanner.run_flush(scanner.position);
            scanner.token_add(.{
                .kind = .hard_break,
                .start = scanner.position,
                .end = scanner.position,
            });
            scanner.advance_to(scanner.position + 2);
        } else if (std.ascii.isPunctuation(next)) {
            // Drop the backslash. The escaped character starts the next text run.
            scanner.run_flush(scanner.position);
            scanner.run_start = scanner.position + 1;
            scanner.position += 2;
        } else {
            scanner.position += 1;
        }
    }

    fn scan_code(scanner: *Scanner) void {
        const open_start = scanner.position;
        const length = run_length(scanner.rest(), '`');
        const content_start = open_start + length;
        const search_end: u32 = @intCast(
            @min(scanner.text.len, content_start + code_span_size_max),
        );
        var cursor = content_start;
        while (cursor < search_end) {
            if (scanner.text[cursor] != '`') {
                cursor += 1;
                continue;
            }
            const close_length = run_length(scanner.text[cursor..], '`');
            if (close_length != length) {
                cursor += close_length;
                continue;
            }
            scanner.run_flush(open_start);
            const content = scanner.text[content_start..cursor];
            std.mem.replaceScalar(u8, content, '\n', ' ');
            const padded = content.len >= 2 and content[0] == ' ' and
                content[content.len - 1] == ' ' and std.mem.indexOfNone(u8, content, " ") != null;
            const pad: u32 = @intFromBool(padded);
            scanner.token_add(.{
                .kind = .code,
                .start = content_start + pad,
                .end = cursor - pad,
            });
            return scanner.advance_to(cursor + length);
        }
        scanner.position += length;
    }

    /// A formula stands between `$` or `$$`. A formula that cannot be converted is shown as code.
    fn scan_formula(scanner: *Scanner) void {
        const start = scanner.position;
        const length = run_length(scanner.rest(), '$');
        const end = scanner.formula_match(length) orelse {
            scanner.position += length;
            return;
        };
        scanner.run_flush(start);
        std.mem.replaceScalar(u8, scanner.text[start..end], '\n', ' ');
        var content = scanner.text[start + length .. end - length];
        // GitHub also has $`…`$, for formulas that Markdown would change.
        if (content.len > 2 and content[0] == '`' and content[content.len - 1] == '`') {
            content = content[1 .. content.len - 1];
        }
        if (math.convert(content, scanner.tokens[scanner.token_count..])) |count| {
            scanner.token_count += count;
            scanner.line_empty = false;
        } else {
            scanner.token_add(.{ .kind = .code, .start = start, .end = end });
        }
        scanner.advance_to(end);
    }

    /// Returns where the formula at the position ends. The `$` of a price or of a variable in a
    /// shell does not start one: a formula between single `$` is on one line, with no space inside
    /// next to them, and no letter or digit outside.
    fn formula_match(scanner: *Scanner, length: u32) ?u32 {
        const text = scanner.text;
        const start = scanner.position + length;
        if (length == 2) {
            const close = scanner.formula_end.from(text, start);
            const empty = std.mem.trim(u8, text[start..close], " \t\n").len == 0;
            return if (close == text.len or empty) null else close + length;
        }
        if (length != 1 or start == text.len or std.ascii.isWhitespace(text[start])) return null;
        if (start > 1 and std.ascii.isAlphanumeric(text[start - 2])) return null;
        var close = start;
        while (close < text.len and text[close] != '$') {
            if (text[close] == '\n') return null;
            close += if (text[close] == '\\') 2 else 1;
        }
        if (close >= text.len or std.ascii.isWhitespace(text[close - 1])) return null;
        const after = scanner.byte_at(close + 1);
        const variable = std.mem.indexOfScalar(u8, "$({", after) != null;
        return if (variable or std.ascii.isAlphanumeric(after)) null else close + length;
    }

    fn scan_delimiter(scanner: *Scanner) void {
        const marker = scanner.text[scanner.position];
        const length = @min(run_length(scanner.rest(), marker), std.math.maxInt(u8));
        const before = if (scanner.position == 0) ' ' else scanner.text[scanner.position - 1];
        const after = scanner.byte_at(scanner.position + length);
        const after_space = after == 0 or std.ascii.isWhitespace(after);
        const before_space = std.ascii.isWhitespace(before);
        const after_punctuation = std.ascii.isPunctuation(after);
        const before_punctuation = std.ascii.isPunctuation(before);
        const left = !after_space and (!after_punctuation or before_space or before_punctuation);
        const right = !before_space and (!before_punctuation or after_space or after_punctuation);
        // Underscores inside a word are not emphasis, so that snake_case stays intact.
        const can_open = if (marker == '_') left and (!right or before_punctuation) else left;
        const can_close = if (marker == '_') right and (!left or after_punctuation) else right;
        const literal = (!can_open and !can_close) or (marker == '~' and length > 2);
        if (literal) {
            scanner.position += length;
            return;
        }
        scanner.run_flush(scanner.position);
        scanner.token_add(.{
            .kind = .delimiter,
            .start = scanner.position,
            .end = scanner.position + length,
            .marker = marker,
            .count = @intCast(length),
            .can_open = can_open,
            .can_close = can_close,
        });
        scanner.advance_to(scanner.position + length);
    }

    fn scan_footnote(scanner: *Scanner) bool {
        const label = footnote_label_match(scanner.rest()) orelse return false;
        const index = footnote_find(scanner.footnotes, label) orelse return false;
        scanner.run_flush(scanner.position);
        const end = scanner.position + @as(u32, @intCast(label.len + "[^]".len));
        scanner.token_add(.{
            .kind = .footnote,
            .start = scanner.position,
            .end = end,
            .footnote = index,
        });
        scanner.advance_to(end);
        return true;
    }

    fn scan_bracket_open(scanner: *Scanner, length: u32) void {
        assert(length == 1 or length == 2);
        scanner.run_flush(scanner.position);
        scanner.token_add(.{
            .kind = if (length == 1) .link_open else .image_open,
            .start = scanner.position,
            .end = scanner.position + length,
            .opener_before = scanner.opener_last,
        });
        if (!scanner.overflow) scanner.opener_last = scanner.token_count - 1;
        scanner.advance_to(scanner.position + length);
    }

    fn scan_bracket_close(scanner: *Scanner) void {
        const opener_index = scanner.opener_last orelse {
            scanner.position += 1;
            return;
        };
        const opener = &scanner.tokens[opener_index];
        assert(opener.kind == .link_open or opener.kind == .image_open);
        scanner.opener_last = opener.opener_before;
        const label = scanner.text[opener.end..scanner.position];
        const outside = opener.kind == .link_open and opener_index < scanner.link_open_first;
        const target = if (opener.active and !outside) scanner.target_parse(label) else null;
        if (target == null) {
            opener.kind = .text;
            scanner.position += 1;
            return;
        }
        scanner.run_flush(scanner.position);
        const image = opener.kind == .image_open;
        emphasis_process(scanner.tokens[opener_index + 1 .. scanner.token_count]);
        for (scanner.tokens[opener_index + 1 .. scanner.token_count]) |*token| {
            token.active = false;
            // A link cannot contain another link, which only an autolink could create here.
            if (!image and (token.kind == .link_start or token.kind == .link_end)) {
                token.kind = .skip;
            }
        }
        opener.kind = if (image) .image_start else .link_start;
        opener.destination = target.?.destination;
        scanner.token_add(.{
            .kind = if (image) .image_end else .link_end,
            .start = scanner.position,
            .end = scanner.position,
        });
        if (!image) scanner.link_open_first = opener_index;
        scanner.advance_to(target.?.end);
    }

    /// Parses what follows a closing bracket at `position`: an inline destination, a reference
    /// label, or nothing, in which case the bracket text itself is the reference label.
    fn target_parse(scanner: *Scanner, label: []const u8) ?Target {
        assert(scanner.text[scanner.position] == ']');
        const after = scanner.position + 1;
        if (scanner.byte_at(after) == '(') {
            if (scanner.target_inline_parse(after + 1)) |target| return target;
        }
        if (scanner.byte_at(after) == '[') {
            const close = std.mem.indexOfScalarPos(u8, scanner.text, after + 1, ']') orelse {
                return null;
            };
            const reference = scanner.text[after + 1 .. close];
            const reference_or_label = if (reference.len > 0) reference else label;
            const destination = scanner.definition_find(reference_or_label);
            return .{ .destination = destination orelse return null, .end = @intCast(close + 1) };
        }
        return .{ .destination = scanner.definition_find(label) orelse return null, .end = after };
    }

    /// Parses `destination "title")`, starting after the opening parenthesis.
    fn target_inline_parse(scanner: *Scanner, start: u32) ?Target {
        const text = scanner.text;
        var cursor = whitespace_skip(text, start);
        var destination: []u8 = undefined;
        if (scanner.byte_at(cursor) == '<') {
            const close = scanner.destination_end.from(text, cursor + 1);
            if (scanner.byte_at(close) != '>') return null;
            destination = text[cursor + 1 .. close];
            cursor = close + 1;
        } else {
            const destination_start = cursor;
            var depth: u32 = 0;
            while (cursor < text.len) : (cursor += 1) {
                const byte = text[cursor];
                if (std.ascii.isWhitespace(byte)) break;
                if (byte == '\\' and std.ascii.isPunctuation(scanner.byte_at(cursor + 1))) {
                    cursor += 1;
                    continue;
                }
                if (byte == '(') {
                    if (depth == destination_depth_max) return null;
                    depth += 1;
                }
                if (byte == ')') {
                    if (depth == 0) break;
                    depth -= 1;
                }
            }
            destination = text[destination_start..cursor];
        }
        cursor = whitespace_skip(text, cursor);
        const title_end: ?u32 = switch (scanner.byte_at(cursor)) {
            '"' => scanner.quote_double.from(text, cursor + 1),
            '\'' => scanner.quote_single.from(text, cursor + 1),
            '(' => scanner.parenthesis.from(text, cursor + 1),
            else => null,
        };
        if (title_end) |close| {
            if (close == text.len) return null;
            cursor = whitespace_skip(text, close + 1);
        }
        if (scanner.byte_at(cursor) != ')') return null;
        return .{ .destination = decode(destination, .markdown), .end = cursor + 1 };
    }

    fn definition_find(scanner: *const Scanner, label_raw: []const u8) ?[]const u8 {
        const label = std.mem.trim(u8, label_raw, " \t\n");
        if (label.len == 0) return null;
        for (scanner.definitions) |definition| {
            if (std.ascii.eqlIgnoreCase(definition.label, label)) return definition.destination;
        }
        return null;
    }

    fn scan_angle(scanner: *Scanner) void {
        const start = scanner.position;
        if (std.mem.startsWith(u8, scanner.rest(), "<!--")) {
            const close = scanner.comment_end.from(scanner.text, start);
            if (close < scanner.text.len) {
                scanner.run_flush(start);
                return scanner.advance_to(close + 3);
            }
        }
        if (tag_parse(scanner.text[start..])) |tag| {
            if (scanner.scan_tag(&tag)) return;
        }
        if (scanner.address_match(start + 1)) |end| {
            scanner.link_add(start, start + 1, end, .html);
            return scanner.advance_to(end + 1);
        }
        scanner.position += 1;
    }

    /// Returns the place of the `>` after an address in angle brackets, which starts at `start`.
    fn address_match(scanner: *Scanner, start: u32) ?u32 {
        const text = scanner.text;
        const end = scanner.address_end.from(text, start);
        if (scanner.byte_at(end) != '>') return null;
        if (scanner.address_scheme.from(text, start) + "://".len <= end) return end;
        if (std.mem.startsWith(u8, text[start..end], "mailto:")) return end;
        const mail = scanner.at_sign.from(text, start) < end;
        return if (mail and scanner.angle.from(text, start) >= end) end else null;
    }

    /// Handles a tag of the HTML subset. Returns false for any other tag, which stays text.
    fn scan_tag(scanner: *Scanner, tag: *const Tag) bool {
        const start = scanner.position;
        const end = start + tag.size;
        assert(end <= scanner.text.len);
        if (std.ascii.eqlIgnoreCase(tag.name, "br")) {
            if (tag.closing or tag.attribute_count > 0) return false;
            scanner.run_flush(start);
            scanner.token_add(.{ .kind = .hard_break, .start = start, .end = start });
        } else if (std.ascii.eqlIgnoreCase(tag.name, "img")) {
            if (tag.closing) return false;
            const source = tag.source orelse return false;
            if (source.len == 0) return false;
            scanner.run_flush(start);
            scanner.token_add(.{
                .kind = .image_start,
                .start = start,
                .end = start,
                .destination = decode(source, .html),
                .width = tag.width,
                .height = tag.height,
            });
            const alternative = decode(tag.alternative, .html);
            if (alternative.len > 0) {
                const offset: u32 = @intCast(
                    @intFromPtr(alternative.ptr) - @intFromPtr(scanner.text.ptr),
                );
                const alternative_end = offset + @as(u32, @intCast(alternative.len));
                scanner.token_add(.{ .kind = .text, .start = offset, .end = alternative_end });
            }
            scanner.token_add(.{ .kind = .image_end, .start = end, .end = end });
        } else if (std.ascii.eqlIgnoreCase(tag.name, "a")) {
            if (tag.closing) return scanner.anchor_close(end);
            if (tag.href) |href| {
                if (tag.anchor) |name| scanner.anchor_add(name, false);
                scanner.run_flush(start);
                scanner.token_add(.{
                    .kind = .anchor_open,
                    .start = start,
                    .end = end,
                    .destination = href,
                });
            } else {
                const name = tag.anchor orelse return false;
                scanner.anchor_add(name, scanner.text[end - 2] != '/');
                return scanner.wrapper_drop(end);
            }
        } else if (style_find(tag.name)) |style| {
            if (tag.closing) return scanner.style_close(style, end);
            scanner.run_flush(start);
            scanner.token_add(.{ .kind = .style_open, .start = start, .end = end, .style = style });
        } else {
            for (html_wrappers) |name| {
                if (std.ascii.eqlIgnoreCase(tag.name, name)) break;
            } else return false;
            if (tag.anchor) |name| scanner.anchor_add(name, false);
            return scanner.wrapper_drop(end);
        }
        scanner.advance_to(end);
        return true;
    }

    fn anchor_add(scanner: *Scanner, name: []u8, open: bool) void {
        const start = scanner.position;
        scanner.run_flush(start);
        scanner.token_add(.{
            .kind = .anchor,
            .start = start,
            .end = start,
            .destination = decode(name, .html),
            .active = open,
        });
    }

    /// Drops a wrapper tag. A tag on a line of its own takes one line break with it, so that
    /// it leaves no space behind.
    fn wrapper_drop(scanner: *Scanner, end: u32) bool {
        scanner.run_flush(scanner.position);
        if (scanner.line_empty and scanner.byte_at(end) == '\n') {
            var next = end + 1;
            while (scanner.byte_at(next) == ' ' or scanner.byte_at(next) == '\t') next += 1;
            scanner.advance_to(next);
            return true;
        }
        if (scanner.line_empty and end == scanner.text.len) {
            if (scanner.line_break) |index| scanner.tokens[index].kind = .skip;
        }
        scanner.advance_to(end);
        return true;
    }

    /// Pairs `</a>` with the nearest open `<a>`, as a closing bracket pairs with its opener.
    fn anchor_close(scanner: *Scanner, end: u32) bool {
        const opener = for (0..@min(scanner.token_count, opener_distance_max)) |distance| {
            const token = &scanner.tokens[scanner.token_count - 1 - distance];
            if (!token.active) continue;
            if (token.kind == .anchor_open or token.kind == .anchor) break token;
        } else return false;
        if (opener.kind == .anchor) {
            opener.active = false;
            return scanner.wrapper_drop(end);
        }
        for (scanner.tag_content_close(opener)) |*token| {
            if (token.kind == .link_start or token.kind == .link_end) token.kind = .skip;
        }
        opener.kind = .link_start;
        // A tag that stays open is shown as it is in the source, so its address is decoded here.
        opener.destination = decode(@constCast(opener.destination), .html);
        const position = scanner.position;
        scanner.token_add(.{ .kind = .link_end, .start = position, .end = position });
        scanner.advance_to(end);
        return true;
    }

    /// Pairs the closing tag of a style with the nearest open one.
    fn style_close(scanner: *Scanner, style: Style, end: u32) bool {
        const opener = for (0..@min(scanner.token_count, opener_distance_max)) |distance| {
            const token = &scanner.tokens[scanner.token_count - 1 - distance];
            if (token.kind == .style_open and token.active and token.style == style) break token;
        } else return false;
        _ = scanner.tag_content_close(opener);
        opener.kind = .style_start;
        scanner.token_add(.{
            .kind = .style_end,
            .start = scanner.position,
            .end = scanner.position,
            .style = style,
        });
        scanner.advance_to(end);
        return true;
    }

    /// Matches the emphasis inside of a pair of tags. None of the tokens can match outside of it
    /// any more, which keeps the spans well nested. Returns the tokens.
    fn tag_content_close(scanner: *Scanner, opener: *const Token) []Token {
        scanner.run_flush(scanner.position);
        const first = (@intFromPtr(opener) - @intFromPtr(scanner.tokens)) / @sizeOf(Token) + 1;
        const inner = scanner.tokens[first..scanner.token_count];
        emphasis_process(inner);
        for (inner) |*token| token.active = false;
        return inner;
    }

    /// Adds a link whose text is its own destination.
    fn link_add(scanner: *Scanner, flush_end: u32, start: u32, end: u32, syntax: Syntax) void {
        assert(start < end);
        scanner.run_flush(flush_end);
        const address = decode(scanner.text[start..end], syntax);
        scanner.token_add(.{
            .kind = .link_start,
            .start = start,
            .end = start,
            .destination = address,
        });
        const address_end = start + @as(u32, @intCast(address.len));
        scanner.token_add(.{ .kind = .text, .start = start, .end = address_end });
        scanner.token_add(.{ .kind = .link_end, .start = end, .end = end });
    }

    fn scan_entity(scanner: *Scanner) void {
        var buffer: [4]u8 = undefined;
        const entity = entity_match(scanner.rest(), &buffer) orelse {
            scanner.position += 1;
            return;
        };
        scanner.run_flush(scanner.position);
        @memcpy(scanner.text[scanner.position..][0..entity.value.len], entity.value);
        const end = scanner.position + @as(u32, @intCast(entity.value.len));
        scanner.token_add(.{ .kind = .text, .start = scanner.position, .end = end });
        scanner.advance_to(scanner.position + entity.size);
    }

    fn scan_break(scanner: *Scanner) void {
        var content_end = scanner.position;
        while (content_end > scanner.run_start and scanner.text[content_end - 1] == ' ') {
            content_end -= 1;
        }
        const hard = scanner.position - content_end >= 2;
        scanner.run_flush(content_end);
        scanner.token_add(.{
            .kind = if (hard) .hard_break else .soft_break,
            .start = scanner.position,
            .end = scanner.position,
        });
        var next = scanner.position + 1;
        while (scanner.byte_at(next) == ' ' or scanner.byte_at(next) == '\t') next += 1;
        scanner.advance_to(next);
    }

    /// Recognizes a bare `http://` or `https://` address. The scanner stops at the colon, so the
    /// scheme is found by looking back into the pending text run.
    fn scan_url(scanner: *Scanner) void {
        const pending = scanner.text[scanner.run_start..scanner.position];
        const scheme_length: u32 = if (std.mem.endsWith(u8, pending, "https"))
            5
        else if (std.mem.endsWith(u8, pending, "http"))
            4
        else
            0;
        const start = scanner.position - scheme_length;
        const boundary = start == 0 or !std.ascii.isAlphanumeric(scanner.text[start - 1]);
        if (scheme_length == 0 or !boundary or !std.mem.startsWith(u8, scanner.rest(), "://")) {
            scanner.position += 1;
            return;
        }
        var end: u32 = @intCast(
            std.mem.indexOfAnyPos(u8, scanner.text, scanner.position, " \t\n<") orelse
                scanner.text.len,
        );
        const opener = std.mem.indexOfScalarPos(u8, scanner.text[0..end], start, '(') orelse end;
        while (end > scanner.position + 3) {
            const last = scanner.text[end - 1];
            const unbalanced = last == ')' and opener >= end;
            if (std.mem.indexOfScalar(u8, ".,;:!?*_~'\"", last) == null and !unbalanced) break;
            end -= 1;
        }
        if (end <= scanner.position + 3) {
            scanner.position += 1;
            return;
        }
        scanner.link_add(start, start, end, .markdown);
        scanner.advance_to(end);
    }
};

fn style_find(name: []const u8) ?Style {
    for (html_styles) |known| {
        if (std.ascii.eqlIgnoreCase(name, known.name)) return known.style;
    }
    return null;
}

fn run_length(bytes: []const u8, byte: u8) u32 {
    var length: u32 = 0;
    while (length < bytes.len and bytes[length] == byte) length += 1;
    return length;
}

fn whitespace_skip(text: []const u8, start: u32) u32 {
    var cursor = start;
    while (cursor < text.len and std.ascii.isWhitespace(text[cursor])) cursor += 1;
    return cursor;
}

/// Markdown has entities and escapes. HTML has only entities. Mermaid also writes `#quot;` for
/// `&quot;` and `#35;` for `&#35;`.
const Syntax = enum { markdown, html, mermaid };

/// Decodes an address, a name, or a label in place.
pub fn decode(bytes: []u8, syntax: Syntax) []u8 {
    var read: usize = 0;
    var write: usize = 0;
    while (read < bytes.len) : (write += 1) {
        var buffer: [4]u8 = undefined;
        const rest = bytes[read..];
        const match = entity_match(rest, &buffer) orelse
            if (syntax == .mermaid) entity_match_mermaid(rest, &buffer) else null;
        if (match) |entity| {
            @memcpy(bytes[write..][0..entity.value.len], entity.value);
            write += entity.value.len - 1;
            read += entity.size;
            continue;
        }
        const escape = syntax == .markdown and bytes[read] == '\\' and read + 1 < bytes.len and
            std.ascii.isPunctuation(bytes[read + 1]);
        read += @intFromBool(escape);
        bytes[write] = bytes[read];
        read += 1;
    }
    // A block that is too complex is shown as plain text, which must still be UTF-8.
    @memset(bytes[write..], ' ');
    return bytes[0..write];
}

const Entity = struct {
    value: []const u8,
    /// Bytes from the first one to `;`.
    size: u32,
};

fn entity_match(bytes: []const u8, buffer: *[4]u8) ?Entity {
    if (bytes[0] != '&') return null;
    return entity_match_name(bytes, 1, buffer);
}

fn entity_match_mermaid(bytes: []const u8, buffer: *[4]u8) ?Entity {
    if (bytes[0] != '#') return null;
    const number = bytes.len > 1 and std.ascii.isDigit(bytes[1]);
    return entity_match_name(bytes, if (number) 0 else 1, buffer);
}

fn entity_match_name(bytes: []const u8, name_start: u32, buffer: *[4]u8) ?Entity {
    const window = bytes[0..@min(bytes.len, entity_size_max)];
    const close: u32 = @intCast(std.mem.indexOfScalar(u8, window, ';') orelse return null);
    const value = entity_decode(window[name_start..close], buffer) orelse return null;
    assert(value.len <= close + 1);
    return .{ .value = value, .size = close + 1 };
}

/// Decodes the name of an entity, without the `&` and `;`, into UTF-8.
fn entity_decode(name: []const u8, buffer: *[4]u8) ?[]const u8 {
    if (name.len == 0) return null;
    if (name[0] != '#') {
        for (entities) |entity| {
            if (std.mem.eql(u8, entity.name, name)) return entity.value;
        }
        return null;
    }
    const hexadecimal = name.len > 1 and (name[1] == 'x' or name[1] == 'X');
    const digits = name[if (hexadecimal) 2 else 1..];
    if (digits.len == 0 or digits.len > 7) return null;
    const code_point = std.fmt.parseInt(u21, digits, if (hexadecimal) 16 else 10) catch return null;
    if (code_point == 0) return null;
    const length = std.unicode.utf8Encode(code_point, buffer) catch return null;
    // The decoded bytes replace the entity in place, so they must not be longer than it.
    if (length > name.len + 2) return null;
    return buffer[0..length];
}

const Tag = struct {
    name: []const u8,
    closing: bool,
    /// Bytes from `<` to `>`.
    size: u32 = 0,
    attribute_count: u32 = 0,
    source: ?[]u8 = null,
    alternative: []u8 = "",
    href: ?[]u8 = null,
    anchor: ?[]u8 = null,
    width: u32 = 0,
    height: u32 = 0,
};

/// Parses a well-formed HTML tag at the start of the bytes. The attribute values are not decoded.
pub fn tag_parse(bytes: []u8) ?Tag {
    const window = bytes[0..@min(bytes.len, html_tag_size_max)];
    if (window.len < 3 or window[0] != '<') return null;
    var cursor: u32 = 1;
    const closing = window[cursor] == '/';
    cursor += @intFromBool(closing);
    const name_start = cursor;
    if (!std.ascii.isAlphabetic(window[name_start])) return null;
    while (cursor < window.len and std.ascii.isAlphanumeric(window[cursor])) cursor += 1;
    var tag: Tag = .{ .name = window[name_start..cursor], .closing = closing };
    while (cursor < window.len) {
        const space_start = cursor;
        cursor = whitespace_skip(window, cursor);
        if (cursor == window.len) return null;
        if (window[cursor] == '>') {
            tag.size = cursor + 1;
            return tag;
        }
        if (window[cursor] == '/' and !closing) {
            if (cursor + 1 == window.len or window[cursor + 1] != '>') return null;
            tag.size = cursor + 2;
            return tag;
        }
        // An attribute follows white space, and a closing tag has none.
        if (closing or cursor == space_start) return null;
        const attribute_start = cursor;
        const first = window[cursor];
        if (!std.ascii.isAlphabetic(first) and first != '_' and first != ':') return null;
        while (cursor < window.len) : (cursor += 1) {
            const byte = window[cursor];
            const name_byte = std.ascii.isAlphanumeric(byte) or
                std.mem.indexOfScalar(u8, "_.:-", byte) != null;
            if (!name_byte) break;
        }
        const name = window[attribute_start..cursor];
        var value: []u8 = "";
        const equals = whitespace_skip(window, cursor);
        if (equals < window.len and window[equals] == '=') {
            cursor = whitespace_skip(window, equals + 1);
            if (cursor == window.len) return null;
            const quote = window[cursor];
            if (quote == '"' or quote == '\'') {
                const close = std.mem.indexOfScalarPos(u8, window, cursor + 1, quote) orelse {
                    return null;
                };
                value = window[cursor + 1 .. close];
                cursor = @intCast(close + 1);
            } else {
                const value_start = cursor;
                while (cursor < window.len) : (cursor += 1) {
                    if (std.mem.indexOfScalar(u8, " \t\n\r\"'=<>`", window[cursor]) != null) break;
                }
                if (cursor == value_start) return null;
                value = window[value_start..cursor];
            }
        }
        tag.attribute_count += 1;
        if (std.ascii.eqlIgnoreCase(name, "src")) tag.source = value;
        if (std.ascii.eqlIgnoreCase(name, "alt")) tag.alternative = value;
        if (std.ascii.eqlIgnoreCase(name, "href")) tag.href = value;
        if (std.ascii.eqlIgnoreCase(name, "id")) tag.anchor = value;
        if (std.ascii.eqlIgnoreCase(name, "name")) tag.anchor = value;
        if (std.ascii.eqlIgnoreCase(name, "width")) tag.width = pixels_parse(value);
        if (std.ascii.eqlIgnoreCase(name, "height")) tag.height = pixels_parse(value);
    }
    return null;
}

/// A size in pixels from an attribute value of digits only. Zero for other units or no value.
fn pixels_parse(value: []const u8) u32 {
    if (value.len == 0 or value.len > 5) return 0;
    for (value) |byte| {
        if (!std.ascii.isDigit(byte)) return 0;
    }
    return std.fmt.parseInt(u32, value, 10) catch unreachable;
}

/// Matches closing delimiters with openers, as CommonMark's "process emphasis" does. Each match
/// is recorded on both runs. Runs inside a matched pair are deactivated, which keeps the
/// resulting spans well nested.
fn emphasis_process(tokens: []Token) void {
    for (tokens, 0..) |*closer, closer_index| {
        if (closer.kind != .delimiter or !closer.active or !closer.can_close) continue;
        var matched = false;
        while (closer.count > 0 and closer.close_count < marks_max) {
            const opener_index = emphasis_opener_find(tokens, closer_index) orelse break;
            const opener = &tokens[opener_index];
            const strike = closer.marker == '~';
            const use: u8 = if (strike)
                closer.count
            else if (opener.count >= 2 and closer.count >= 2)
                2
            else
                1;
            const mark: Mark = if (strike) .strike else if (use == 2) .strong else .emphasis;
            opener.opens[opener.open_count] = mark;
            opener.open_count += 1;
            closer.closes[closer.close_count] = mark;
            closer.close_count += 1;
            opener.count -= use;
            closer.count -= use;
            for (tokens[opener_index + 1 .. closer_index]) |*between| between.active = false;
            matched = true;
        }
        if (!matched and !closer.can_open) closer.active = false;
    }
}

fn emphasis_opener_find(tokens: []Token, closer_index: usize) ?usize {
    const closer = &tokens[closer_index];
    assert(closer.kind == .delimiter);
    const index_min = closer_index -| opener_distance_max;
    var index = closer_index;
    while (index > index_min) {
        index -= 1;
        const opener = &tokens[index];
        if (opener.kind != .delimiter or !opener.active or !opener.can_open) continue;
        if (opener.count == 0 or opener.open_count == marks_max) continue;
        if (opener.marker != closer.marker) continue;
        if (opener.marker == '~') {
            // Strikethrough: both runs must have the same length.
            if (opener.count == closer.count) return index;
            continue;
        }
        // The "rule of three" keeps `*a**b*` from pairing the first and second runs.
        const both = opener.can_close or closer.can_open;
        const length_opener = opener.end - opener.start;
        const length_closer = closer.end - closer.start;
        const sum_multiple = (length_opener + length_closer) % 3 == 0;
        const each_multiple = length_opener % 3 == 0 and length_closer % 3 == 0;
        if (both and sum_multiple and !each_multiple) continue;
        return index;
    }
    return null;
}

const Emitter = struct {
    text: []const u8,
    events: []Event,
    footnotes: []Footnote,
    footnote_count: *u32,
    event_count: u32 = 0,
    word_count: u32 = 0,

    fn add(emitter: *Emitter, event: Event) void {
        assert(emitter.event_count < emitter.events.len);
        emitter.events[emitter.event_count] = event;
        emitter.event_count += 1;
    }

    fn text_add(emitter: *Emitter, bytes: []const u8) void {
        if (bytes.len == 0) return;
        emitter.add(.{ .text = bytes });
        var words = std.mem.tokenizeAny(u8, bytes, " \t\n");
        while (words.next() != null) emitter.word_count += 1;
    }

    fn token_emit(emitter: *Emitter, token: *const Token) void {
        const bytes = emitter.text[token.start..token.end];
        switch (token.kind) {
            .text, .link_open, .image_open, .anchor_open, .style_open => emitter.text_add(bytes),
            .symbol => emitter.text_add(token.destination),
            .style_start => emitter.add(switch (token.style) {
                .emphasis => .emphasis_start,
                .strong => .strong_start,
                .strike => .strike_start,
                .code => .code_start,
                .subscript => .subscript_start,
                .superscript => .superscript_start,
            }),
            .style_end => emitter.add(switch (token.style) {
                .emphasis => .emphasis_end,
                .strong => .strong_end,
                .strike => .strike_end,
                .code => .code_end,
                .subscript => .subscript_end,
                .superscript => .superscript_end,
            }),
            .anchor => emitter.add(.{ .anchor = token.destination }),
            .code => emitter.add(.{ .code = bytes }),
            .soft_break => emitter.add(.soft_break),
            .hard_break => emitter.add(.hard_break),
            .link_start => emitter.add(.{ .link_start = token.destination }),
            .link_end => emitter.add(.link_end),
            .image_start => emitter.add(.{ .image_start = .{
                .source = token.destination,
                .width = token.width,
                .height = token.height,
            } }),
            .image_end => emitter.add(.image_end),
            .footnote => {
                const footnote = &emitter.footnotes[token.footnote];
                if (footnote.number == 0) {
                    emitter.footnote_count.* += 1;
                    footnote.number = emitter.footnote_count.*;
                }
                emitter.add(.{ .footnote_reference = footnote.number });
            },
            .skip => {},
            .delimiter => {
                for (token.closes[0..token.close_count]) |mark| emitter.add(switch (mark) {
                    .emphasis => .emphasis_end,
                    .strong => .strong_end,
                    .strike => .strike_end,
                });
                emitter.text_add(bytes[0..token.count]);
                // The first match of an opener is its innermost span, so it is emitted last.
                var index = token.open_count;
                while (index > 0) {
                    index -= 1;
                    emitter.add(switch (token.opens[index]) {
                        .emphasis => .emphasis_start,
                        .strong => .strong_start,
                        .strike => .strike_start,
                    });
                }
            },
        }
    }
};

fn token_event_count(token: *const Token) u32 {
    return switch (token.kind) {
        .skip => 0,
        .delimiter => @as(u32, token.close_count) + token.open_count +
            @intFromBool(token.count > 0),
        else => 1,
    };
}

pub fn parse(input: Input) Output {
    assert(input.text.len <= markdown.source_size_max);
    var scanner: Scanner = .{
        .text = input.text,
        .tokens = input.tokens,
        .definitions = input.definitions,
        .footnotes = input.footnotes,
    };
    scanner.scan();
    const tokens = scanner.tokens[0..scanner.token_count];
    emphasis_process(tokens);

    var events_needed: u32 = 0;
    for (tokens) |*token| events_needed += token_event_count(token);
    var emitter: Emitter = .{
        .text = input.text,
        .events = input.events,
        .footnotes = input.footnotes,
        .footnote_count = input.footnote_count,
    };
    if (scanner.overflow or events_needed > input.events.len) {
        // The block is too complex: show it as plain text instead of dropping it.
        if (input.events.len > 0) emitter.text_add(input.text);
        return .{
            .event_count = emitter.event_count,
            .word_count = emitter.word_count,
            .truncated = true,
        };
    }
    for (tokens) |*token| emitter.token_emit(token);
    assert(emitter.event_count <= events_needed);
    return .{
        .event_count = emitter.event_count,
        .word_count = emitter.word_count,
        .truncated = false,
    };
}

/// Matches `[^label]` at the start of the bytes, and returns the label.
pub fn footnote_label_match(bytes: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, bytes, "[^")) return null;
    const window = bytes[2..@min(bytes.len, 2 + footnote_label_size_max + 1)];
    for (window, 0..) |byte, index| {
        if (byte == ']') return if (index == 0) null else window[0..index];
        if (byte == '[' or std.ascii.isWhitespace(byte)) return null;
    }
    return null;
}

/// Returns the index of the footnote with the label, ignoring case.
pub fn footnote_find(footnotes: []const Footnote, label: []const u8) ?u32 {
    for (footnotes, 0..) |footnote, index| {
        if (std.ascii.eqlIgnoreCase(footnote.label, label)) return @intCast(index);
    }
    return null;
}

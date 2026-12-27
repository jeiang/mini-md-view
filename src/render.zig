//! Renderer: Markdown events to an attributed string for the native text system.
//!
//! Text, lists, tables, quotes and code blocks all use TextKit: paragraph styles, tab stops,
//! `NSTextTable`, and the text blocks of `text_system.zig`, which draw their own backgrounds.
//! Diagrams and images are text attachments. The result is one attributed string in one text view,
//! so that selection, copy, find and printing work across the whole document. The exception is a
//! table too wide for the text column of a window: it gets a text view of its own that scrolls
//! sideways.

const std = @import("std");
const assert = std.debug.assert;
const objc = @import("objc.zig");
const cocoa = @import("cocoa.zig");
const address = @import("address.zig");
const canvas = @import("canvas.zig");
const markdown = @import("markdown.zig");
const mermaid = @import("mermaid.zig");
const highlight = @import("highlight.zig");
const image_file = @import("image_file.zig");
const remote = @import("remote.zig");
const scene = @import("scene.zig");
const text_system = @import("text_system.zig");
const Id = objc.Id;

pub const headings_max = 2048;
pub const diagrams_max = 64;
const heading_title_size_max = 512;
const heading_text_size_max = headings_max * 160;
const anchors_max = 2048;
const commands_max = 1 << 14;
const points_max = 1 << 15;
const diagram_text_size_max = 512 * 1024;
const table_cells_max = 4096;
const frames_max = markdown.depth_max + 2;

const size_body = 15;
const sizes_heading = [6]f64{ 30, 23, 19, 16, 15, 14 };
const size_code = 13;
const list_indent = 26;

pub const Heading = struct {
    level: u8,
    title: []const u8,
    /// Position of the heading in the attributed string, in UTF-16 units.
    location: usize,
};

const Anchor = struct { name_hash: u64, location: usize };

/// What a document keeps after rendering, besides the attributed string. Diagram attachments
/// point at `diagrams`, so the content must outlive the attributed string and must not be
/// rebuilt while a text view still shows the old string.
pub const Content = struct {
    headings: [headings_max]Heading,
    heading_count: u32,
    heading_text: [heading_text_size_max]u8,
    heading_text_count: u32,
    /// Names that HTML tags give to places in the text.
    anchors: [anchors_max]Anchor,
    anchor_count: u32,
    diagrams: [diagrams_max]canvas.Diagram,
    diagram_count: u32,
    commands: [commands_max]scene.Command,
    command_count: u32,
    points: [points_max]scene.Point,
    point_count: u32,
    /// Diagram sources and generated diagram text.
    text: [diagram_text_size_max]u8,
    text_count: u32,
    /// Positions of footnote definitions and of their first references, by footnote number
    /// minus one, or `location_none`.
    footnote_locations: [markdown.footnotes_max]usize,
    footnote_reference_locations: [markdown.footnotes_max]usize,

    pub fn reset(content: *Content) void {
        content.heading_count = 0;
        content.heading_text_count = 0;
        content.anchor_count = 0;
        content.diagram_count = 0;
        content.command_count = 0;
        content.point_count = 0;
        content.text_count = 0;
        content.footnote_locations = @splat(location_none);
        content.footnote_reference_locations = @splat(location_none);
    }

    pub fn headings_slice(content: *const Content) []const Heading {
        assert(content.heading_count <= headings_max);
        return content.headings[0..content.heading_count];
    }

    pub fn anchor_location(content: *const Content, name: []const u8) ?usize {
        const name_hash = std.hash.Wyhash.hash(0, name);
        for (content.anchors[0..content.anchor_count]) |anchor| {
            if (anchor.name_hash == name_hash) return anchor.location;
        }
        return null;
    }

    /// The position that a `fn-N` or `fnref-N` link fragment points to.
    pub fn footnote_location(content: *const Content, fragment: []const u8) ?usize {
        const reference = std.mem.startsWith(u8, fragment, "fnref-");
        if (!reference and !std.mem.startsWith(u8, fragment, "fn-")) return null;
        const digits = fragment[if (reference) "fnref-".len else "fn-".len..];
        const number = std.fmt.parseInt(u32, digits, 10) catch return null;
        if (number == 0 or number > markdown.footnotes_max) return null;
        const locations = if (reference)
            &content.footnote_reference_locations
        else
            &content.footnote_locations;
        const location = locations[number - 1];
        return if (location == location_none) null else location;
    }
};

const location_none = std.math.maxInt(usize);

pub const Options = struct {
    zoom: f64,
    /// Width of the text column in points, which tables and images are fitted to.
    column_width: f64,
    /// A table that is too wide for the column scrolls sideways. Paper cannot scroll: there the
    /// columns of such a table get narrower.
    tables_scroll: bool,
    /// NSString with the directory of the document, which relative image paths start from.
    directory: Id,
    /// Working memory for diagram layout.
    scratch: []u8,
    truncated: bool,
    /// NSMutableArray that receives the URL of every remote image that is not fetched yet.
    remote_missing: Id,
    images: image_file.Kept,
};

const Frame = union(enum) {
    quote: struct { block: Id, alert: markdown.Alert },
    list: struct { ordered: bool, number: u32, tight: bool, item_count: u32 },
    item,
    cell: Id,
};

const FontStyle = struct {
    mono: bool = false,
    bold: bool = false,
    italic: bool = false,
    /// Small, and lowered or raised. `nested` is a script inside of one of the other kind.
    script: enum { none, sub, super, nested } = .none,
    size: u8 = 0,
};
const font_sizes_count = 9;
const font_size_code_block = 7;
const font_size_tiny = 8;

/// Code, bold, italic and small.
const cell_fonts_max = 2 * 2 * 2 * 2;
const AsciiWidths = [127 - ' ']f64;

const CodeMode = enum { none, text, mermaid };

/// What the attributes of running text depend on.
const RunState = struct {
    style: FontStyle,
    muted: bool,
    strike: bool,
    link: ?Id,
    text_style: ?Id,
};
const KnownRun = struct { state: RunState, attributes: Id };

const Builder = struct {
    storage: Id,
    content: *Content,
    options: Options,
    fonts: [2][2][2][2][font_sizes_count]?Id = @splat(@splat(@splat(@splat(@splat(null))))),

    frames: [frames_max]Frame = undefined,
    frame_count: u32 = 0,
    /// The next block is the first one in its container, which changes the gap above it.
    block_first: bool = true,
    paragraph_start: usize = 0,
    marker_pending: bool = false,
    marker_task: markdown.Task = .none,
    /// The check boxes of open and of done tasks. To make one takes longer than to add its task.
    task_images: [2]?Id = @splat(null),
    /// The style of the open paragraph or heading.
    text_style: ?Id = null,
    runs_known: [2][2][2]?KnownRun = @splat(@splat(@splat(null))),
    /// A list marker stands on the line above, so the next block follows it closely.
    gap_small_next: bool = false,

    bold_depth: u32 = 0,
    italic_depth: u32 = 0,
    strike_depth: u32 = 0,
    code_depth: u32 = 0,
    /// String position where the outermost `<code>` element begins.
    code_element_start: usize = 0,
    subscript_depth: u32 = 0,
    superscript_depth: u32 = 0,
    heading_level: u8 = 0,
    link: ?Id = null,
    /// Nesting depth inside an image that was loaded: its alternative text is not shown.
    image_hidden_depth: u32 = 0,
    /// The last image that was loaded, and its alternative text.
    image_attachment: Id = undefined,
    image_text: Id = undefined,
    /// The alternative text of an image that was not loaded links to the image source.
    image_link: bool = false,
    /// The string length after the last paragraph, which a footnote back link can join.
    paragraph_end_location: usize = 0,

    code_mode: CodeMode = .none,
    code_block: ?Id = null,
    /// String position where the code block begins.
    code_start: usize = 0,
    code_text_count: u32 = 0,
    /// Null when the block is shown plain.
    code_language: ?highlight.Language = null,
    /// Zero until the first highlighted block of the document.
    highlight_deadline: u64 = 0,
    mermaid_start: u32 = 0,
    mermaid_overflow: bool = false,

    table: ?Id = null,
    table_row: u32 = 0,
    table_column: u32 = 0,
    table_header: bool = false,
    table_align: markdown.Align = .default,
    table_column_count: u32 = 0,
    table_widths: [markdown.table_columns_max]f64 = undefined,
    table_word_widths: [markdown.table_columns_max]f64 = undefined,
    /// String position where the table's first cell begins.
    table_start: usize = 0,
    table_cells: [table_cells_max]Id = undefined,
    table_cell_count: u32 = 0,
    /// The fonts of the cells, for estimates of text widths.
    cell_fonts: [cell_fonts_max]Id = undefined,
    cell_font_widths: [cell_fonts_max]AsciiWidths = undefined,
    cell_font_count: u32 = 0,

    fn scaled(builder: *const Builder, value: f64) f64 {
        assert(builder.options.zoom > 0);
        return value * builder.options.zoom;
    }

    fn length(builder: *const Builder) usize {
        return objc.send(usize, builder.storage, "length", .{});
    }

    // Fonts and attributes.

    fn font_size(builder: *const Builder, index: u8) f64 {
        assert(index < font_sizes_count);
        return builder.scaled(switch (index) {
            0 => size_body,
            1...6 => sizes_heading[index - 1],
            font_size_code_block => size_code,
            font_size_tiny => 1,
            else => unreachable,
        });
    }

    fn font(builder: *Builder, style: FontStyle) Id {
        const small = style.script != .none;
        const slot = &builder.fonts[@intFromBool(style.mono)][@intFromBool(style.bold)] //
            [@intFromBool(style.italic)][@intFromBool(small)][style.size];
        if (slot.*) |cached| return cached;
        const weight_regular: f64 = 0;
        const weight_semibold: f64 = 0.3;
        const weight: f64 = if (style.bold) weight_semibold else weight_regular;
        // Inline code is slightly smaller, so that it matches the x-height of the text around it.
        const mono_inline = style.mono and style.size != font_size_code_block;
        const size = builder.font_size(style.size) * @as(f64, if (mono_inline) 0.9 else 1) *
            @as(f64, if (small) 0.7 else 1);
        const font_class = objc.class("NSFont");
        var created = if (style.mono)
            objc.send(Id, font_class, "monospacedSystemFontOfSize:weight:", .{ size, weight })
        else
            objc.send(Id, font_class, "systemFontOfSize:weight:", .{ size, weight });
        if (style.italic) {
            const trait_italic: usize = 1;
            const manager = objc.send(Id, objc.class("NSFontManager"), "sharedFontManager", .{});
            created = objc.send(
                Id,
                manager,
                "convertFont:toHaveTrait:",
                .{ created, trait_italic },
            );
        }
        slot.* = created;
        return created;
    }

    /// Text in a quote is muted, but text in an alert is not.
    fn quote_muted(builder: *const Builder) bool {
        var index = builder.frame_count;
        while (index > 0) {
            index -= 1;
            switch (builder.frames[index]) {
                .quote => |quote| return quote.alert == .none,
                .list, .item, .cell => {},
            }
        }
        return false;
    }

    fn text_muted(builder: *const Builder) bool {
        return builder.heading_level == 6 or builder.quote_muted();
    }

    fn style_current(builder: *const Builder) FontStyle {
        const heading = builder.heading_level > 0;
        return .{
            .bold = builder.bold_depth > 0 or heading or builder.table_header,
            .italic = builder.italic_depth > 0,
            .mono = builder.code_depth > 0,
            .script = if (builder.superscript_depth > 0)
                if (builder.subscript_depth > 0) .nested else .super
            else if (builder.subscript_depth > 0) .sub else .none,
            .size = builder.heading_level,
        };
    }

    /// The attributes for a run of text in the current inline state.
    fn attributes(builder: *Builder, style: FontStyle) Id {
        const result = objc.new("NSMutableDictionary");
        const color = if (builder.text_muted())
            cocoa.color("secondaryLabelColor")
        else
            cocoa.color("labelColor");
        dictionary_set(result, cocoa.NSFontAttributeName, builder.font(style));
        dictionary_set(result, cocoa.NSForegroundColorAttributeName, color);
        if (builder.text_style) |text_style| {
            dictionary_set(result, cocoa.NSParagraphStyleAttributeName, text_style);
        }
        if (style.mono and style.size != font_size_code_block) {
            const fill = cocoa.color("secondarySystemFillColor");
            dictionary_set(result, text_system.code_span_key(), fill);
        }
        if (builder.link) |link| {
            dictionary_set(result, cocoa.NSLinkAttributeName, link);
            dictionary_set(result, cocoa.NSToolTipAttributeName, link);
        }
        if (style.script != .none) {
            const share: f64 = switch (style.script) {
                .none => unreachable,
                .sub => -0.2,
                .super => 0.35,
                .nested => 0.15,
            };
            const offset: isize = @intFromFloat(@round(builder.font_size(style.size) * share));
            dictionary_set(result, cocoa.NSBaselineOffsetAttributeName, cocoa.number(offset));
        }
        if (builder.strike_depth > 0) {
            const style_single: isize = 1;
            dictionary_set(
                result,
                cocoa.NSStrikethroughStyleAttributeName,
                cocoa.number(style_single),
            );
        }
        return result;
    }

    fn append(builder: *Builder, bytes: []const u8, run_attributes: Id) void {
        if (bytes.len == 0) return;
        const piece = objc.autorelease(objc.send(
            Id,
            objc.alloc("NSAttributedString"),
            "initWithString:attributes:",
            .{ cocoa.string(bytes), run_attributes },
        ));
        objc.send(void, builder.storage, "appendAttributedString:", .{piece});
    }

    fn append_text(builder: *Builder, bytes: []const u8) void {
        builder.append_run(bytes, builder.style_current());
    }

    /// Appends a run of running text. AppKit keeps one copy of equal attributes, and to find it
    /// takes longer than all other work on the run. So the copies of the last styles are kept.
    fn append_run(builder: *Builder, bytes: []const u8, style: FontStyle) void {
        const state: RunState = .{
            .style = style,
            .muted = builder.text_muted(),
            .strike = builder.strike_depth > 0,
            .link = builder.link,
            .text_style = builder.text_style,
        };
        const known = &builder.runs_known[@intFromBool(style.mono)][@intFromBool(style.bold)] //
            [@intFromBool(style.italic)];
        if (known.*) |run| {
            if (std.meta.eql(run.state, state)) return builder.append(bytes, run.attributes);
        }
        const location = builder.length();
        builder.append(bytes, builder.attributes(style));
        if (builder.length() == location) return;
        const copy = objc.send(Id, builder.storage, "attributesAtIndex:effectiveRange:", .{
            location,
            @as(?*cocoa.Range, null),
        });
        known.* = .{ .state = state, .attributes = objc.autorelease(objc.retain(copy)) };
    }

    // Containers and spacing.

    fn frame_push(builder: *Builder, frame: Frame) void {
        assert(builder.frame_count < frames_max);
        builder.frames[builder.frame_count] = frame;
        builder.frame_count += 1;
    }

    fn frame_pop(builder: *Builder) Frame {
        assert(builder.frame_count > 0);
        builder.frame_count -= 1;
        return builder.frames[builder.frame_count];
    }

    /// The innermost list, when the current block sits in one of its items.
    fn list_current(builder: *Builder) ?*@FieldType(Frame, "list") {
        var index = builder.frame_count;
        while (index > 0) {
            index -= 1;
            switch (builder.frames[index]) {
                .list => |*list| return list,
                .item => {},
                .quote, .cell => return null,
            }
        }
        return null;
    }

    /// Indent from list items, counted from the innermost text block: blocks have their own
    /// coordinate system, so the indent outside of them is already part of their margin.
    fn indent(builder: *const Builder) f64 {
        var items: u32 = 0;
        var index = builder.frame_count;
        while (index > 0) {
            index -= 1;
            switch (builder.frames[index]) {
                .item => items += 1,
                .list => {},
                .quote, .cell => break,
            }
        }
        return builder.scaled(list_indent) * @as(f64, @floatFromInt(items));
    }

    /// Vertical space above the next block.
    fn gap(builder: *Builder) f64 {
        const normal = builder.scaled(size_body * 0.75);
        if (builder.gap_small_next) {
            builder.gap_small_next = false;
            return builder.scaled(size_body * 0.25);
        }
        if (!builder.block_first) return normal;
        if (builder.frame_count == 0) return 0;
        switch (builder.frames[builder.frame_count - 1]) {
            .quote, .cell => return 0,
            .list => return normal,
            .item => {},
        }
        const list = builder.list_current().?;
        var list_count: u32 = 0;
        for (builder.frames[0..builder.frame_count]) |frame| {
            list_count += @intFromBool(frame == .list);
        }
        const first_of_outer_list = list.item_count == 1 and list_count == 1;
        if (list.tight and !first_of_outer_list) return builder.scaled(size_body * 0.25);
        return normal;
    }

    /// The text blocks that enclose the current paragraph, outermost first.
    fn blocks(builder: *Builder, extra: ?Id) Id {
        const result = objc.new("NSMutableArray");
        for (builder.frames[0..builder.frame_count]) |frame| switch (frame) {
            .quote => |quote| objc.send(void, result, "addObject:", .{quote.block}),
            .cell => |block| objc.send(void, result, "addObject:", .{block}),
            .list, .item => {},
        };
        if (extra) |block| objc.send(void, result, "addObject:", .{block});
        return result;
    }

    const ParagraphOptions = struct {
        before: f64 = 0,
        after: f64 = 0,
        indent_first: f64 = 0,
        indent_rest: f64 = 0,
        alignment: cocoa.TextAlignment = .natural,
        line_spacing: f64 = 0,
        block: ?Id = null,
        marker_tabs: bool = false,
        /// Font of the paragraph's newline, which sets the height of an empty line.
        font_style: ?FontStyle = null,
    };

    fn paragraph_style(builder: *Builder, options: ParagraphOptions) Id {
        const style = objc.new("NSMutableParagraphStyle");
        objc.send(void, style, "setParagraphSpacingBefore:", .{options.before});
        objc.send(void, style, "setParagraphSpacing:", .{options.after});
        objc.send(void, style, "setFirstLineHeadIndent:", .{options.indent_first});
        objc.send(void, style, "setHeadIndent:", .{options.indent_rest});
        objc.send(void, style, "setAlignment:", .{@backingInt(options.alignment)});
        objc.send(void, style, "setLineSpacing:", .{options.line_spacing});
        objc.send(void, style, "setTextBlocks:", .{builder.blocks(options.block)});
        if (options.marker_tabs) {
            const marker_gap = builder.scaled(8);
            objc.send(void, style, "setTabStops:", .{cocoa.array(&.{
                tab_stop(.right, options.indent_rest - marker_gap),
                tab_stop(.left, options.indent_rest),
            })});
        }
        return style;
    }

    /// Ends the paragraph that began at `paragraph_start`, and applies its paragraph style.
    fn paragraph_end(builder: *Builder, options: ParagraphOptions) void {
        const style = builder.paragraph_style(options);
        builder.append("\n", builder.attributes(options.font_style orelse builder.style_current()));
        const range: cocoa.Range = .{
            .location = builder.paragraph_start,
            .length = builder.length() - builder.paragraph_start,
        };
        assert(range.length > 0);
        objc.send(
            void,
            builder.storage,
            "addAttribute:value:range:",
            .{ cocoa.NSParagraphStyleAttributeName, style, range },
        );
        builder.block_first = false;
    }

    /// An empty paragraph of the given height, for gaps that paragraph spacing cannot express.
    fn spacer_add(builder: *Builder, height: f64) void {
        if (height <= 0) return;
        builder.paragraph_start = builder.length();
        const style = objc.new("NSMutableParagraphStyle");
        objc.send(void, style, "setMinimumLineHeight:", .{height});
        objc.send(void, style, "setMaximumLineHeight:", .{height});
        objc.send(void, style, "setTextBlocks:", .{builder.blocks(null)});
        const spacer_attributes = builder.attributes(.{ .size = font_size_tiny });
        dictionary_set(spacer_attributes, cocoa.NSParagraphStyleAttributeName, style);
        builder.append("\n", spacer_attributes);
    }

    // List markers.

    /// Starts a block of running text: a paragraph or a heading. A pending list marker goes on
    /// its first line. The text gets its paragraph style as it is appended, because setting the
    /// style later takes as long as appending the text.
    fn text_block_begin(builder: *Builder, before: f64, after: f64) void {
        assert(builder.text_style == null);
        const indent_rest = builder.indent();
        const marker_width = if (builder.marker_pending) builder.scaled(list_indent) else 0;
        builder.paragraph_start = builder.length();
        builder.text_style = builder.paragraph_style(.{
            .before = before,
            .after = after,
            .indent_first = indent_rest - marker_width,
            .indent_rest = indent_rest,
            .line_spacing = builder.font_size(builder.heading_level) * 0.28,
            .marker_tabs = builder.marker_pending,
        });
        if (builder.marker_pending) {
            builder.marker_pending = false;
            builder.marker_append();
        }
    }

    fn text_block_end(builder: *Builder) void {
        builder.append_text("\n");
        builder.text_style = null;
        builder.block_first = false;
    }

    fn marker_append(builder: *Builder) void {
        const list = builder.list_current().?;
        const marker_attributes = builder.attributes(.{});
        dictionary_set(
            marker_attributes,
            cocoa.NSForegroundColorAttributeName,
            cocoa.color("secondaryLabelColor"),
        );
        builder.append("\t", marker_attributes);
        if (builder.marker_task != .none) {
            builder.task_marker_append(marker_attributes);
        } else if (list.ordered) {
            var buffer: [16]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "{d}.", .{list.number}) catch unreachable;
            builder.append(text, marker_attributes);
        } else {
            var list_count: u32 = 0;
            for (builder.frames[0..builder.frame_count]) |frame| {
                list_count += @intFromBool(frame == .list);
            }
            const bullets = [_][]const u8{ "•", "◦", "▪" };
            builder.append(bullets[(list_count -| 1) % bullets.len], marker_attributes);
        }
        builder.append("\t", marker_attributes);
    }

    fn task_marker_append(builder: *Builder, marker_attributes: Id) void {
        const checked = builder.marker_task == .checked;
        const known = &builder.task_images[@intFromBool(checked)];
        if (known.* == null) known.* = task_image(checked, builder.scaled(size_body));
        const image = known.* orelse {
            return builder.append(if (checked) "☑" else "☐", marker_attributes);
        };
        const side = builder.scaled(size_body * 1.05);
        const bounds = cocoa.Rect.init(0, -side * 0.2, side, side);
        const attachment = text_system.image_attachment_new(image, bounds);
        const label = cocoa.string(if (checked) "checked" else "not checked");
        text_system.image_label_set(attachment, label);
        builder.attachment_append(attachment, marker_attributes);
    }

    /// The check box of a task, or null when the system does not have the symbol.
    fn task_image(checked: bool, size: f64) ?Id {
        const image = cocoa.symbol(if (checked) "checkmark.square.fill" else "square") orelse {
            return null;
        };
        const configuration_class = objc.class("NSImageSymbolConfiguration");
        const weight_regular: f64 = 0;
        const sized = objc.send(Id, configuration_class, "configurationWithPointSize:weight:", .{
            size,
            weight_regular,
        });
        const tint = if (checked)
            cocoa.color("controlAccentColor")
        else
            cocoa.color("tertiaryLabelColor");
        const tinted = objc.send(
            Id,
            configuration_class,
            "configurationWithHierarchicalColor:",
            .{tint},
        );
        return objc.send(?Id, image, "imageWithSymbolConfiguration:", .{
            objc.send(Id, tinted, "configurationByApplyingConfiguration:", .{sized}),
        }) orelse image;
    }

    fn attachment_append(builder: *Builder, attachment: Id, run_attributes: Id) void {
        const piece = objc.send(
            Id,
            objc.class("NSAttributedString"),
            "attributedStringWithAttachment:",
            .{attachment},
        );
        const location = builder.length();
        objc.send(void, builder.storage, "appendAttributedString:", .{piece});
        const range: cocoa.Range = .{ .location = location, .length = builder.length() - location };
        objc.send(void, builder.storage, "addAttributes:range:", .{ run_attributes, range });
    }

    /// Puts a pending list marker on a line of its own, for items that start with a block that
    /// cannot carry the marker, such as a code block.
    fn marker_flush(builder: *Builder) void {
        if (!builder.marker_pending) return;
        builder.marker_pending = false;
        const indent_rest = builder.indent();
        builder.paragraph_start = builder.length();
        builder.marker_append();
        builder.paragraph_end(.{
            .before = builder.gap(),
            .indent_first = indent_rest - builder.scaled(list_indent),
            .indent_rest = indent_rest,
            .marker_tabs = true,
        });
        builder.gap_small_next = true;
    }
};

fn dictionary_set(dictionary: Id, key: Id, value: Id) void {
    objc.send(void, dictionary, "setObject:forKey:", .{ value, key });
}

fn dictionary_get(dictionary: Id, key: Id) ?Id {
    return objc.send(?Id, dictionary, "objectForKey:", .{key});
}

fn tab_stop(alignment: cocoa.TextAlignment, location: f64) Id {
    const options = objc.send(Id, objc.class("NSDictionary"), "dictionary", .{});
    return objc.autorelease(objc.send(
        Id,
        objc.alloc("NSTextTab"),
        "initWithTextAlignment:location:options:",
        .{ @backingInt(alignment), @max(1, location), options },
    ));
}

// Inline code. The layout manager draws the background of a span.

fn code_span_append(builder: *Builder, bytes: []const u8) void {
    if (bytes.len == 0) return;
    var style = builder.style_current();
    if (style.mono) return builder.append_run(bytes, style);
    style.mono = true;
    code_span_begin(builder);
    builder.append_run(bytes, style);
    code_span_end(builder);
}

/// Kerning after the character before a span and after the last character of the span makes room
/// for the padding, so the background does not cover the text around it.
fn code_span_begin(builder: *Builder) void {
    const length = builder.length();
    if (length == 0) return;
    const string = objc.send(Id, builder.storage, "string", .{});
    const previous = objc.send(u16, string, "characterAtIndex:", .{length - 1});
    if (previous != '\n' and previous != 0x2028) code_span_end(builder);
}

fn code_span_end(builder: *Builder) void {
    objc.send(void, builder.storage, "addAttribute:value:range:", .{
        cocoa.NSKernAttributeName,
        cocoa.number_float(text_system.code_span_padding),
        cocoa.Range{ .location = builder.length() - 1, .length = 1 },
    });
}

/// Sets an absolute width on one edge of a text block layer.
fn block_edge_set(block: Id, layer: cocoa.BlockLayer, edge: cocoa.Edge, width: f64) void {
    assert(width >= 0);
    const type_absolute: usize = 0;
    objc.send(
        void,
        block,
        "setWidth:type:forLayer:edge:",
        .{ width, type_absolute, @backingInt(layer), @backingInt(edge) },
    );
}

/// Makes a text block as wide as its container. Without a width, a block shrinks to nothing.
fn block_fill_width(block: Id) void {
    const type_percentage: usize = 1;
    const dimension_width: usize = 0;
    objc.send(
        void,
        block,
        "setValue:type:forDimension:",
        .{ @as(f64, 100), type_percentage, dimension_width },
    );
}

fn block_layer_set(block: Id, layer: cocoa.BlockLayer, width: f64) void {
    for (std.enums.values(cocoa.Edge)) |edge| block_edge_set(block, layer, edge, width);
}

// Block events.

fn event_apply(builder: *Builder, event: markdown.Event) void {
    switch (event) {
        .blockquote_start => |alert| quote_begin(builder, alert),
        .blockquote_end, .list_end => container_end(builder),
        .list_start => |list| {
            builder.marker_flush();
            builder.frame_push(.{ .list = .{
                .ordered = list.ordered,
                .number = list.start,
                .tight = list.tight,
                .item_count = 0,
            } });
        },
        .item_start => |task| item_begin(builder, task),
        .item_end => {
            builder.marker_flush();
            container_end(builder);
        },
        .paragraph_start => builder.text_block_begin(builder.gap(), 0),
        .paragraph_end => {
            builder.text_block_end();
            builder.paragraph_end_location = builder.length();
        },
        .heading_start => |level| heading_begin(builder, level),
        .heading_end => heading_end(builder),
        .code_block_start => |info| code_begin(builder, info),
        .code_line => |line| switch (builder.code_mode) {
            .text => code_line_add(builder, line),
            .mermaid => mermaid_line_add(builder, line),
            .none => unreachable,
        },
        .code_block_end => code_end(builder),
        .thematic_break => rule_add(builder),
        .table_start => |column_count| table_begin(builder, column_count),
        .table_end => table_end(builder),
        .row_start => |header| builder.table_header = header,
        .row_end => {
            builder.table_header = false;
            builder.table_row += 1;
            builder.table_column = 0;
        },
        .cell_start => |cell_align| {
            builder.table_align = cell_align;
            cell_begin(builder);
        },
        .cell_end => cell_end(builder, builder.table_align),
        .footnote_start => |number| footnote_begin(builder, number),
        .footnote_end => footnote_end(builder),
        else => inline_apply(builder, event),
    }
}

fn container_end(builder: *Builder) void {
    _ = builder.frame_pop();
    builder.block_first = false;
}

fn quote_begin(builder: *Builder, alert: markdown.Alert) void {
    builder.marker_flush();
    const block = text_system.quote_block_new();
    block_fill_width(block);
    block_edge_set(block, .margin, .y_min, builder.gap());
    block_edge_set(block, .margin, .x_min, builder.indent());
    block_edge_set(block, .padding, .x_min, builder.scaled(16));
    builder.frame_push(.{ .quote = .{ .block = block, .alert = alert } });
    builder.block_first = true;
    if (alert == .none) return;

    const color = switch (alert) {
        .none => unreachable,
        .note => cocoa.color("systemBlueColor"),
        .tip => cocoa.color("systemGreenColor"),
        .important => cocoa.color("systemPurpleColor"),
        .warning => cocoa.color("systemOrangeColor"),
        .caution => cocoa.color("systemRedColor"),
    };
    objc.send(void, block, "setBackgroundColor:", .{color});
    const title = switch (alert) {
        .none => unreachable,
        .note => "Note",
        .tip => "Tip",
        .important => "Important",
        .warning => "Warning",
        .caution => "Caution",
    };
    const title_attributes = builder.attributes(.{ .bold = true });
    dictionary_set(title_attributes, cocoa.NSForegroundColorAttributeName, color);
    builder.paragraph_start = builder.length();
    builder.append(title, title_attributes);
    builder.paragraph_end(.{ .before = builder.gap(), .font_style = .{ .bold = true } });
    builder.gap_small_next = true;
}

fn item_begin(builder: *Builder, task: markdown.Task) void {
    assert(builder.frame_count > 0);
    const list = &builder.frames[builder.frame_count - 1].list;
    if (list.item_count > 0) list.number +|= 1;
    list.item_count += 1;
    builder.frame_push(.item);
    builder.marker_pending = true;
    builder.marker_task = task;
    builder.block_first = true;
}

/// A footnote definition is shown as a one-item ordered list that starts at its number.
fn footnote_begin(builder: *Builder, number: u32) void {
    assert(number >= 1 and number <= markdown.footnotes_max);
    builder.marker_flush();
    builder.content.footnote_locations[number - 1] = builder.length();
    builder.frame_push(.{ .list = .{
        .ordered = true,
        .number = number,
        .tight = false,
        .item_count = 0,
    } });
    item_begin(builder, .none);
}

/// Ends a footnote with a link back to its first reference, on its last paragraph.
fn footnote_end(builder: *Builder) void {
    assert(builder.frame_count >= 2);
    assert(builder.frames[builder.frame_count - 1] == .item);
    const number = builder.frames[builder.frame_count - 2].list.number;
    const end = builder.length();
    const joins = !builder.marker_pending and builder.paragraph_end_location == end;
    if (!joins) builder.text_block_begin(builder.gap(), 0);
    var buffer: [32]u8 = undefined;
    assert(builder.link == null);
    builder.link = cocoa.string(std.fmt.bufPrint(&buffer, "#fnref-{d}", .{number}) catch {
        unreachable;
    });
    const back_attributes = builder.attributes(.{});
    builder.link = null;
    const back = " \u{21A9}\u{FE0E}";
    if (joins) {
        assert(end > 0);
        const style = objc.send(
            ?Id,
            builder.storage,
            "attribute:atIndex:effectiveRange:",
            .{ cocoa.NSParagraphStyleAttributeName, end - 1, @as(?*cocoa.Range, null) },
        );
        if (style) |paragraph_style| {
            dictionary_set(back_attributes, cocoa.NSParagraphStyleAttributeName, paragraph_style);
        }
        const piece = objc.autorelease(objc.send(
            Id,
            objc.alloc("NSAttributedString"),
            "initWithString:attributes:",
            .{ cocoa.string(back), back_attributes },
        ));
        objc.send(void, builder.storage, "insertAttributedString:atIndex:", .{ piece, end - 1 });
    } else {
        builder.append(back, back_attributes);
        builder.text_block_end();
    }
    container_end(builder);
    container_end(builder);
}

fn heading_begin(builder: *Builder, level: u8) void {
    assert(level >= 1 and level <= 6);
    builder.heading_level = level;
    const top = builder.block_first and builder.frame_count == 0;
    const before_factor: f64 = if (top) 0 else if (level <= 2) 1.5 else 1.1;
    builder.text_block_begin(
        builder.scaled(size_body * before_factor),
        builder.scaled(size_body * 0.2),
    );
}

fn heading_end(builder: *Builder) void {
    heading_record(builder);
    builder.text_block_end();
    builder.heading_level = 0;
}

/// Stores the heading's plain text and position for the outline.
fn heading_record(builder: *Builder) void {
    const content = builder.content;
    if (content.heading_count == headings_max) return;
    const range: cocoa.Range = .{
        .location = builder.paragraph_start,
        .length = builder.length() - builder.paragraph_start,
    };
    const whole = objc.send(Id, builder.storage, "string", .{});
    const title_string = objc.send(Id, whole, "substringWithRange:", .{range});
    var title = std.mem.trim(u8, cocoa.string_bytes(title_string), " \t\n");
    // The marker of a list item is not part of the title. Cut long titles at a character.
    if (std.mem.lastIndexOfScalar(u8, title, '\t')) |tab| title = title[tab + 1 ..];
    var size = @min(title.len, heading_title_size_max);
    while (size > 0 and size < title.len and title[size] & 0xC0 == 0x80) size -= 1;
    if (size > heading_text_size_max - content.heading_text_count) return;
    const stored = content.heading_text[content.heading_text_count..][0..size];
    @memcpy(stored, title[0..size]);
    content.heading_text_count += @intCast(size);
    content.headings[content.heading_count] = .{
        .level = builder.heading_level,
        .title = stored,
        .location = range.location,
    };
    content.heading_count += 1;
}

fn rule_add(builder: *Builder) void {
    builder.marker_flush();
    const block = objc.new("NSTextBlock");
    block_fill_width(block);
    block_edge_set(block, .margin, .y_min, builder.gap() + builder.scaled(8));
    block_edge_set(block, .margin, .y_max, builder.scaled(4));
    block_edge_set(block, .margin, .x_min, builder.indent());
    block_edge_set(block, .border, .y_min, 1);
    objc.send(void, block, "setBorderColor:", .{cocoa.color("separatorColor")});
    builder.paragraph_start = builder.length();
    builder.paragraph_end(.{ .block = block, .font_style = .{ .size = font_size_tiny } });
}

// Code blocks and diagrams.

/// The source of the open code block. It is appended in one piece, because that is much faster
/// than line by line.
var code_text: [highlight.source_size_max]u8 = undefined;

fn code_begin(builder: *Builder, info: []const u8) void {
    assert(builder.code_mode == .none);
    builder.marker_flush();
    var words = std.mem.tokenizeAny(u8, info, " \t{");
    const language = words.next() orelse "";
    if (std.ascii.eqlIgnoreCase(language, "mermaid")) {
        builder.code_mode = .mermaid;
        builder.mermaid_start = builder.content.text_count;
        builder.mermaid_overflow = false;
    } else {
        code_block_open(builder);
        builder.code_mode = .text;
        builder.code_start = builder.length();
        builder.code_text_count = 0;
        builder.code_language = highlight.language_find(language);
    }
}

fn code_block_open(builder: *Builder) void {
    const block = text_system.code_block_new();
    block_fill_width(block);
    block_edge_set(block, .margin, .y_min, builder.gap());
    block_edge_set(block, .margin, .x_min, builder.indent());
    block_layer_set(block, .padding, builder.scaled(10));
    block_edge_set(block, .padding, .x_min, builder.scaled(14));
    block_edge_set(block, .padding, .x_max, builder.scaled(14));
    builder.code_block = block;
}

/// Appends text to the open code block: lines, a part of a line, or a caption.
fn code_append(builder: *Builder, text: []const u8, caption: bool) void {
    assert(builder.code_block != null);
    const style: FontStyle = .{ .mono = !caption, .size = font_size_code_block };
    const text_attributes = builder.attributes(style);
    if (caption) dictionary_set(
        text_attributes,
        cocoa.NSForegroundColorAttributeName,
        cocoa.color("secondaryLabelColor"),
    );
    const paragraph = builder.paragraph_style(.{
        .block = builder.code_block,
        .line_spacing = builder.scaled(2.5),
    });
    dictionary_set(text_attributes, cocoa.NSParagraphStyleAttributeName, paragraph);
    builder.append(text, text_attributes);
}

/// Collects a line of a code block. A block that does not fit in `code_text` is appended in
/// parts, and shown plain.
fn code_line_add(builder: *Builder, line: []const u8) void {
    assert(builder.code_mode == .text);
    assert(builder.code_text_count <= code_text.len);
    if (line.len + 1 > code_text.len - builder.code_text_count) {
        code_append(builder, code_text[0..builder.code_text_count], false);
        builder.code_text_count = 0;
        builder.code_language = null;
    }
    if (line.len + 1 > code_text.len) {
        code_append(builder, line, false);
        code_append(builder, "\n", false);
        return;
    }
    @memcpy(code_text[builder.code_text_count..][0..line.len], line);
    code_text[builder.code_text_count + line.len] = '\n';
    builder.code_text_count += @intCast(line.len + 1);
}

fn code_end(builder: *Builder) void {
    switch (builder.code_mode) {
        .text => code_finish(builder),
        .mermaid => mermaid_finish(builder),
        .none => unreachable,
    }
    builder.code_block = null;
    builder.code_mode = .none;
    builder.block_first = false;
}

fn code_finish(builder: *Builder) void {
    const collected = code_text[0..builder.code_text_count];
    // An NSString drops a byte order mark at its start, and the spans must match the string.
    const source = std.mem.cutPrefix(u8, collected, "\xEF\xBB\xBF") orelse collected;
    const location = builder.length();
    code_append(builder, source, false);
    // A block without lines shows an empty one.
    if (builder.length() == builder.code_start) code_append(builder, "\n", false);
    const language = builder.code_language orelse return;
    if (builder.highlight_deadline == 0) builder.highlight_deadline = highlight.document_deadline();
    const spans = highlight.highlight(language, source, builder.highlight_deadline) orelse return;
    code_color(builder, location, source, spans);
}

/// Colors `source`, which was appended at `location`, with `spans`.
fn code_color(
    builder: *Builder,
    location: usize,
    source: []const u8,
    spans: []const highlight.Span,
) void {
    // An NSString of invalid UTF-8 is empty, so byte offsets do not map to it.
    if (builder.length() - location != highlight.utf16_length(source)) return;
    var byte: u32 = 0;
    var unit = location;
    for (spans) |span| {
        const color = highlight_color(span.kind) orelse continue;
        unit += highlight.utf16_length(source[byte..span.start]);
        const length = highlight.utf16_length(source[span.start..span.end]);
        objc.send(void, builder.storage, "addAttribute:value:range:", .{
            cocoa.NSForegroundColorAttributeName,
            color,
            cocoa.Range{ .location = unit, .length = length },
        });
        unit += length;
        byte = span.end;
    }
}

/// Null for kinds shown in the color of the text around the block.
fn highlight_color(kind: highlight.Kind) ?Id {
    return switch (kind) {
        .keyword, .tag => cocoa.color("systemPinkColor"),
        .string => cocoa.color("systemRedColor"),
        .comment => cocoa.color("secondaryLabelColor"),
        .number, .constant => cocoa.color("systemOrangeColor"),
        .type => cocoa.color("systemTealColor"),
        .function => cocoa.color("systemBlueColor"),
        .property, .attribute => cocoa.color("systemIndigoColor"),
        .variable, .operator, .punctuation => null,
    };
}

fn mermaid_line_add(builder: *Builder, line: []const u8) void {
    const content = builder.content;
    assert(content.text_count <= diagram_text_size_max);
    if (line.len + 1 > diagram_text_size_max - content.text_count) {
        builder.mermaid_overflow = true;
        return;
    }
    @memcpy(content.text[content.text_count..][0..line.len], line);
    content.text[content.text_count + line.len] = '\n';
    content.text_count += @intCast(line.len + 1);
}

/// Lays out the collected diagram source. On failure the source is shown as a code block, with
/// a caption that says why.
fn mermaid_finish(builder: *Builder) void {
    const content = builder.content;
    const source = content.text[builder.mermaid_start..content.text_count];
    const failure = mermaid_render(builder, source) orelse return;
    code_block_open(builder);
    code_append(builder, failure, true);
    code_append(builder, "\n", true);
    code_append(builder, std.mem.trimEnd(u8, source, "\n"), false);
    code_append(builder, "\n", false);
    // The text view copied the source, so its space in the pool is free again.
    content.text_count = builder.mermaid_start;
}

/// Returns null on success, or the reason for the failure.
fn mermaid_render(builder: *Builder, source: []const u8) ?[]const u8 {
    const content = builder.content;
    const overflow = "Diagram not shown: it exceeds the viewer's limits.";
    if (builder.mermaid_overflow or content.diagram_count == diagrams_max) return overflow;
    var drawn = scene.Scene.init(
        content.commands[content.command_count..],
        content.points[content.point_count..],
        content.text[content.text_count..],
    );
    mermaid.render(source, canvas.measurer, builder.options.scratch, &drawn) catch |err| {
        return switch (err) {
            error.Syntax => "Diagram not shown: the source has an error or " ++
                "uses unsupported syntax.",
            error.Overflow => overflow,
        };
    };
    const size_max = 20_000;
    const size = drawn.size;
    if (!(size.width >= 1 and size.width < size_max)) return overflow;
    if (!(size.height >= 1 and size.height < size_max)) return overflow;
    // Shrink the scene to what it uses, and hand the rest of the pools to the next diagram.
    drawn.commands = drawn.commands[0..drawn.command_count];
    drawn.points = drawn.points[0..drawn.point_count];
    drawn.text = drawn.text[0..drawn.text_count];
    content.command_count += drawn.command_count;
    content.point_count += drawn.point_count;
    content.text_count += drawn.text_count;
    const diagram = &content.diagrams[content.diagram_count];
    diagram.* = .{ .scene = drawn, .zoom = builder.options.zoom };
    content.diagram_count += 1;

    builder.paragraph_start = builder.length();
    objc.send(void, builder.storage, "appendAttributedString:", .{
        canvas.attachment_string(diagram),
    });
    const indent = builder.indent();
    builder.paragraph_end(.{
        .before = builder.gap() + builder.scaled(4),
        .indent_first = indent,
        .indent_rest = indent,
        .alignment = .center,
    });
    return null;
}

// Tables.

fn table_begin(builder: *Builder, column_count: u8) void {
    assert(builder.table == null);
    assert(column_count > 0 and column_count <= markdown.table_columns_max);
    builder.marker_flush();
    builder.spacer_add(builder.gap());
    const table = objc.new("NSTextTable");
    objc.send(void, table, "setNumberOfColumns:", .{@as(usize, column_count)});
    objc.send(void, table, "setCollapsesBorders:", .{true});
    builder.table = table;
    builder.table_row = 0;
    builder.table_column = 0;
    builder.table_column_count = column_count;
    builder.table_cell_count = 0;
    @memset(builder.table_widths[0..column_count], 0);
    @memset(builder.table_word_widths[0..column_count], 0);
    builder.table_start = builder.length();
}

fn cell_begin(builder: *Builder) void {
    assert(builder.table_column < builder.table_column_count);
    const block = objc.autorelease(objc.send(
        Id,
        objc.alloc("NSTextTableBlock"),
        "initWithTable:startingRow:rowSpan:startingColumn:columnSpan:",
        .{
            builder.table.?,
            @as(isize, builder.table_row),
            @as(isize, 1),
            @as(isize, builder.table_column),
            @as(isize, 1),
        },
    ));
    block_layer_set(block, .border, 0.5);
    block_layer_set(block, .padding, builder.scaled(6));
    block_edge_set(block, .padding, .x_min, builder.scaled(table_cell_padding));
    block_edge_set(block, .padding, .x_max, builder.scaled(table_cell_padding));
    objc.send(void, block, "setBorderColor:", .{cocoa.color("separatorColor")});
    if (builder.table_header) {
        const fill = cocoa.color("tertiarySystemFillColor");
        objc.send(void, block, "setBackgroundColor:", .{fill});
    }
    if (builder.table_cell_count < table_cells_max) {
        builder.table_cells[builder.table_cell_count] = block;
    }
    builder.table_cell_count += 1;
    builder.frame_push(.{ .cell = block });
    builder.paragraph_start = builder.length();
}

const table_cell_padding = 12;

fn cell_end(builder: *Builder, cell_align: markdown.Align) void {
    const text_range: cocoa.Range = .{
        .location = builder.paragraph_start,
        .length = builder.length() - builder.paragraph_start,
    };
    if (text_range.length > 0) cell_measure(builder, text_range);
    builder.paragraph_end(.{
        .alignment = switch (cell_align) {
            .default => .natural,
            .left => .left,
            .center => .center,
            .right => .right,
        },
        .line_spacing = builder.scaled(size_body * 0.2),
    });
    _ = builder.frame_pop();
    builder.table_column += 1;
}

/// Makes the column as wide as the cell's text. Measuring is slow, so it is left out for a text
/// that is surely narrower than one above it.
fn cell_measure(builder: *Builder, range: cocoa.Range) void {
    const text = objc.send(Id, builder.storage, "attributedSubstringFromRange:", .{range});
    const estimate = text_estimate(builder, text);
    // Kerning can make a text wider than its characters.
    const margin = builder.scaled(4);
    const width = &builder.table_widths[builder.table_column];
    if (estimate.text * 1.05 + margin >= width.*) {
        width.* = @max(width.*, objc.send(cocoa.Size, text, "size", .{}).width);
    }
    const word_width = &builder.table_word_widths[builder.table_column];
    if (estimate.word * 1.05 + margin >= word_width.*) {
        word_width.* = @max(word_width.*, word_width_max(text));
    }
}

/// The widths of a text and of its widest word.
const Estimate = struct { text: f64 = 0, word: f64 = 0 };

/// Adds up the widths of the characters. A text with other characters than ASCII has no
/// estimate, because they can come from another font.
fn text_estimate(builder: *Builder, text: Id) Estimate {
    const unknown: Estimate = .{ .text = std.math.inf(f64), .word = std.math.inf(f64) };
    var characters: [1024]u16 = undefined;
    const length = objc.send(usize, text, "length", .{});
    if (length > characters.len) return unknown;
    objc.send(void, objc.send(Id, text, "string", .{}), "getCharacters:range:", .{
        @as([*]u16, &characters), cocoa.Range{ .location = 0, .length = length },
    });
    var widest: Estimate = .{};
    var line: Estimate = .{};
    var run: cocoa.Range = .{ .location = 0, .length = 0 };
    while (run.location + run.length < length) {
        const start = run.location + run.length;
        const styles = objc.send(Id, text, "attributesAtIndex:effectiveRange:", .{ start, &run });
        const widths = ascii_widths(builder, dictionary_get(styles, cocoa.NSFontAttributeName).?);
        const kerned = dictionary_get(styles, cocoa.NSKernAttributeName) != null;
        const kern: f64 = if (kerned) text_system.code_span_padding else 0;
        for (start..run.location + run.length) |index| switch (characters[index]) {
            ' '...'~' => |character| {
                const width = widths[character - ' '] + kern;
                line.text += width;
                line.word += width;
                widest.text = @max(widest.text, line.text);
                if (character != ' ') widest.word = @max(widest.word, line.word);
                const next = if (index + 1 < length) characters[index + 1] else ' ';
                if (word_ends(character, next)) line.word = 0;
            },
            0x2028 => line = .{},
            else => return unknown,
        };
    }
    return widest;
}

/// Whether TextKit can break the line between a character and the next one.
fn word_ends(character: u16, next: u16) bool {
    return switch (character) {
        '\t', 0x2028 => true,
        ' ', '-', '/' => switch (next) {
            '!', ')', ',', '.', '/', ':', ';', '?', ']', '|', '}' => false,
            ' ', '"', '\'', '-', '0'...'9' => character == ' ',
            else => true,
        },
        else => false,
    };
}

/// The widths of the printable ASCII characters in a font that a cell uses.
fn ascii_widths(builder: *Builder, font: Id) *const AsciiWidths {
    for (builder.cell_fonts[0..builder.cell_font_count], 0..) |known, index| {
        if (known == font) return &builder.cell_font_widths[index];
    }
    const index = builder.cell_font_count;
    assert(index < cell_fonts_max);
    builder.cell_font_count += 1;
    builder.cell_fonts[index] = font;
    const widths = &builder.cell_font_widths[index];
    for (widths, ' '..) |*width, character| {
        var glyph: u16 = 0;
        _ = cocoa.CTFontGetGlyphsForCharacters(font, &.{@intCast(character)}, @ptrCast(&glyph), 1);
        const orientation_default: u32 = 0;
        width.* = cocoa.CTFontGetAdvancesForGlyphs(
            font,
            orientation_default,
            @ptrCast(&glyph),
            null,
            1,
        );
    }
    return widths;
}

/// The width of the widest word in the text, which a column cannot be narrower than without
/// breaking the word. Only words with at least half the characters of the longest one are
/// measured.
fn word_width_max(text: Id) f64 {
    const string = objc.send(Id, text, "string", .{});
    const length = objc.send(usize, string, "length", .{});
    var longest: usize = 0;
    for (0..2) |pass| {
        var widest: f64 = 0;
        var start: usize = 0;
        var index: usize = 0;
        while (index <= length) : (index += 1) {
            const character = if (index < length)
                objc.send(u16, string, "characterAtIndex:", .{index})
            else
                ' ';
            const next = if (index + 1 < length)
                objc.send(u16, string, "characterAtIndex:", .{index + 1})
            else
                ' ';
            if (!word_ends(character, next)) continue;
            const end = if (character == '-' or character == '/') index + 1 else index;
            const word_length = end - start;
            if (pass == 0) {
                longest = @max(longest, word_length);
            } else if (word_length > 0 and word_length * 2 >= longest) {
                const word = objc.send(Id, text, "attributedSubstringFromRange:", .{
                    cocoa.Range{ .location = start, .length = word_length },
                });
                widest = @max(widest, objc.send(cocoa.Size, word, "size", .{}).width);
            }
            start = index + 1;
        }
        if (pass == 1) return widest;
    }
    unreachable;
}

/// A column gets the width of its text up to this many body font sizes, so that text wraps
/// into lines of reasonable length. Only a longer word makes it wider.
const column_width_reasonable = 14;

/// What TextKit adds to the width of a column: the border, and the padding rounded up.
fn column_chrome(builder: *const Builder) f64 {
    return 2 * @ceil(builder.scaled(table_cell_padding)) + 1;
}

/// Fills `widths` with the widths of the columns' texts up to `text_width_max`, but no narrower
/// than their widest words. Returns the width of the table.
fn columns_measure(
    builder: *const Builder,
    text_width_max: f64,
    widths: *[markdown.table_columns_max]f64,
) f64 {
    const chrome = column_chrome(builder);
    var total: f64 = 0;
    for (widths[0..builder.table_column_count], 0..) |*width, column| {
        const natural = @ceil(builder.table_widths[column]);
        width.* = @max(
            @ceil(builder.table_word_widths[column]),
            @min(natural, text_width_max),
        );
        total += width.* + chrome;
    }
    return total;
}

/// Sizes the columns like a web browser does. A small table keeps its natural width. A larger
/// one fills the text column: each column gets a reasonable width first, and the rest goes to
/// the columns with more text. A table whose reasonable widths do not fit scrolls sideways.
fn table_end(builder: *Builder) void {
    assert(builder.table != null);
    const column_count = builder.table_column_count;
    const chrome = column_chrome(builder);
    // The text column, less the line fragment padding on both sides.
    const available = builder.options.column_width - builder.indent() - 10;
    const reasonable_max = @ceil(builder.scaled(size_body * column_width_reasonable));
    var natural: [markdown.table_columns_max]f64 = undefined;
    var reasonable: [markdown.table_columns_max]f64 = undefined;
    var natural_total = columns_measure(builder, std.math.inf(f64), &natural);
    var reasonable_total = columns_measure(builder, reasonable_max, &reasonable);
    if (reasonable_total > available and !builder.options.tables_scroll) {
        // The columns start from their widest words, and grow towards their reasonable widths.
        natural = reasonable;
        natural_total = reasonable_total;
        reasonable_total = columns_measure(builder, 0, &reasonable);
    }
    assert(natural_total > 0);
    const cells_known = builder.table_cell_count <= table_cells_max;
    const Layout = enum { natural, fill, scroll };
    const layout: Layout = if (natural_total <= @min(available, builder.scaled(420)))
        .natural
    else if (reasonable_total > available and cells_known and builder.options.tables_scroll)
        .scroll
    else
        .fill;
    var widths: [markdown.table_columns_max]f64 = undefined;
    switch (layout) {
        .natural => @memcpy(widths[0..column_count], natural[0..column_count]),
        .scroll => @memcpy(widths[0..column_count], reasonable[0..column_count]),
        .fill => {
            // Grow the columns from their reasonable widths towards their natural widths, then
            // share what is left in proportion to the natural widths.
            const extra = @max(0, available - reasonable_total);
            const wanted = natural_total - reasonable_total;
            for (0..column_count) |column| {
                const want = natural[column] - reasonable[column];
                widths[column] = @floor(if (wanted > extra)
                    @min(available, reasonable[column] + extra * want / wanted)
                else
                    natural[column] + (extra - wanted) * (natural[column] + chrome) / natural_total);
            }
        },
    }
    var total: f64 = 0;
    for (widths[0..column_count]) |width| total += width + chrome;
    // Words that do not fit on a page break in the widest columns.
    while (layout == .fill and total > available) : (total -= 1) {
        const widest = &widths[std.mem.indexOfMax(f64, widths[0..column_count])];
        widest.* = @max(1, widest.* - 1);
    }
    const type_absolute: usize = 0;
    const type_percentage: usize = 1;
    const dimension_width: usize = 0;
    if (cells_known) {
        for (builder.table_cells[0..builder.table_cell_count], 0..) |block, index| {
            const width = widths[index % column_count];
            // TextKit rounds the width up to a whole point.
            const share = (width - 0.01) / available * 100;
            objc.send(void, block, "setValue:type:forDimension:", .{
                if (layout == .fill) share else width,
                if (layout == .fill) type_percentage else type_absolute,
                dimension_width,
            });
        }
    }
    if (layout == .scroll) table_scroll_wrap(builder, @ceil(total));
    builder.table = null;
    builder.block_first = false;
}

/// Moves the table out of the string into a text view of its own that scrolls sideways, and
/// puts a placeholder in its place. A selection in the document does not reach into such a table.
fn table_scroll_wrap(builder: *Builder, width: f64) void {
    const range: cocoa.Range = .{
        .location = builder.table_start,
        .length = builder.length() - builder.table_start,
    };
    const table_text = objc.autorelease(objc.send(
        Id,
        objc.send(Id, builder.storage, "attributedSubstringFromRange:", .{range}),
        "mutableCopy",
        .{},
    ));
    // The table view does not show the quotes around the table.
    var index: usize = 0;
    while (index < range.length) {
        var run: cocoa.Range = undefined;
        const style = objc.send(Id, table_text, "attribute:atIndex:effectiveRange:", .{
            cocoa.NSParagraphStyleAttributeName,
            index,
            &run,
        });
        const blocks = objc.send(Id, style, "textBlocks", .{});
        const cell_style = objc.autorelease(objc.send(Id, style, "mutableCopy", .{}));
        objc.send(void, cell_style, "setTextBlocks:", .{cocoa.array(&.{
            objc.send(Id, blocks, "lastObject", .{}),
        })});
        objc.send(void, table_text, "addAttribute:value:range:", .{
            cocoa.NSParagraphStyleAttributeName,
            cell_style,
            run,
        });
        index = run.location + run.length;
    }
    for (&builder.content.footnote_reference_locations) |*location| {
        if (location.* == location_none or location.* < range.location) continue;
        location.* = range.location;
    }
    for (builder.content.anchors[0..builder.content.anchor_count]) |*anchor| {
        anchor.location = @min(anchor.location, range.location);
    }
    objc.send(void, builder.storage, "deleteCharactersInRange:", .{range});

    const view = text_system.table_view_new(table_text, width);
    const height = objc.send(cocoa.Rect, view, "frame", .{}).size.height;
    const image = objc.autorelease(objc.send(Id, objc.alloc("NSImage"), "initWithSize:", .{
        cocoa.Size{ .width = 1, .height = height },
    }));
    const bounds = cocoa.Rect.init(0, 0, 1, height);
    const attachment = text_system.image_attachment_new(image, bounds);
    text_system.image_label_set(
        attachment,
        objc.send(Id, cocoa.string("Table: "), "stringByAppendingString:", .{
            objc.send(Id, table_text, "string", .{}),
        }),
    );
    const style = objc.new("NSMutableParagraphStyle");
    objc.send(void, style, "setFirstLineHeadIndent:", .{builder.indent()});
    objc.send(void, style, "setHeadIndent:", .{builder.indent()});
    objc.send(void, style, "setTextBlocks:", .{builder.blocks(null)});
    const placeholder_attributes = builder.attributes(.{ .size = font_size_tiny });
    dictionary_set(placeholder_attributes, cocoa.NSParagraphStyleAttributeName, style);
    dictionary_set(placeholder_attributes, text_system.table_view_key(), view);
    builder.attachment_append(attachment, placeholder_attributes);
    builder.append("\n", placeholder_attributes);
}

// Inline events.

fn inline_apply(builder: *Builder, event: markdown.Event) void {
    switch (event) {
        .text => |bytes| builder.append_text(bytes),
        .code => |bytes| code_span_append(builder, bytes),
        .soft_break => builder.append_text(" "),
        // A line separator breaks the line and stays inside the paragraph.
        .hard_break => builder.append_text("\u{2028}"),
        .footnote_reference => |number| footnote_reference_add(builder, number),
        .emphasis_start => builder.italic_depth += 1,
        .emphasis_end => builder.italic_depth -= 1,
        .strong_start => builder.bold_depth += 1,
        .strong_end => builder.bold_depth -= 1,
        .strike_start => builder.strike_depth += 1,
        .strike_end => builder.strike_depth -= 1,
        .code_start => {
            if (builder.code_depth == 0) {
                code_span_begin(builder);
                builder.code_element_start = builder.length();
            }
            builder.code_depth += 1;
        },
        .code_end => {
            builder.code_depth -= 1;
            const shown = builder.length() > builder.code_element_start;
            if (builder.code_depth == 0 and shown) code_span_end(builder);
        },
        .subscript_start => builder.subscript_depth += 1,
        .subscript_end => builder.subscript_depth -= 1,
        .superscript_start => builder.superscript_depth += 1,
        .superscript_end => builder.superscript_depth -= 1,
        .anchor => |name| anchor_record(builder.content, name, builder.length()),
        .link_start => |destination| builder.link = cocoa.string(destination),
        .link_end => builder.link = null,
        .image_start => |image| image_begin(builder, image),
        .image_end => if (builder.image_link) {
            builder.image_link = false;
            builder.link = null;
        },
        else => unreachable,
    }
}

fn anchor_record(content: *Content, name: []const u8, location: usize) void {
    if (content.anchor_count == anchors_max) return;
    content.anchors[content.anchor_count] = .{
        .name_hash = std.hash.Wyhash.hash(0, name),
        .location = location,
    };
    content.anchor_count += 1;
}

/// Adds a raised footnote number that links to the footnote.
fn footnote_reference_add(builder: *Builder, number: u32) void {
    assert(number >= 1 and number <= markdown.footnotes_max);
    const locations = &builder.content.footnote_reference_locations;
    if (locations[number - 1] == location_none) locations[number - 1] = builder.length();
    var buffer: [32]u8 = undefined;
    const link = builder.link;
    builder.link = cocoa.string(std.fmt.bufPrint(&buffer, "#fn-{d}", .{number}) catch {
        unreachable;
    });
    var style = builder.style_current();
    style.script = .super;
    const reference_attributes = builder.attributes(style);
    builder.link = link;
    const text = std.fmt.bufPrint(&buffer, "{d}", .{number}) catch unreachable;
    builder.append(text, reference_attributes);
}

fn image_begin(builder: *Builder, image_event: markdown.Image) void {
    const source = image_event.source;
    const image = image_load(builder, source) orelse {
        // Show the alternative text instead, as a link to the image when it has no link yet.
        if (builder.link == null) {
            builder.link = cocoa.string(source);
            builder.image_link = true;
        }
        return;
    };
    const natural = objc.send(cocoa.Size, image, "size", .{});
    assert(natural.width >= 1 and natural.height >= 1);
    const width: f64 = @floatFromInt(image_event.width);
    const height: f64 = @floatFromInt(image_event.height);
    // With one dimension given, the other keeps the aspect ratio.
    const size: cocoa.Size = if (width > 0 and height > 0)
        .{ .width = width, .height = height }
    else if (width > 0)
        .{ .width = width, .height = natural.height * width / natural.width }
    else if (height > 0)
        .{ .width = natural.width * height / natural.height, .height = height }
    else
        natural;
    // At a high zoom, the margin of 80 can exceed the width of a narrow pane.
    const width_max = @max(64, builder.options.column_width - builder.scaled(80));
    const scale = @min(1, width_max / size.width);
    const bounds = cocoa.Rect.init(0, 0, @floor(size.width * scale), @floor(size.height * scale));
    builder.image_attachment = text_system.image_attachment_new(image, bounds);
    builder.image_text = objc.new("NSMutableString");
    builder.attachment_append(
        builder.image_attachment,
        builder.attributes(builder.style_current()),
    );
    builder.image_hidden_depth = 1;
}

/// Collects the alternative text of a loaded image, including images nested in it, for VoiceOver.
fn image_text_collect(builder: *Builder, event: markdown.Event) void {
    assert(builder.image_hidden_depth > 0);
    const text = switch (event) {
        .text, .code => |bytes| cocoa.string(bytes),
        .soft_break, .hard_break => cocoa.string(" "),
        .image_start => {
            builder.image_hidden_depth += 1;
            return;
        },
        .image_end => {
            builder.image_hidden_depth -= 1;
            if (builder.image_hidden_depth > 0) return;
            return text_system.image_label_set(builder.image_attachment, builder.image_text);
        },
        else => return,
    };
    objc.send(void, builder.image_text, "appendString:", .{text});
}

/// Loads an image from a local file, or takes a remote image that was fetched before. The
/// renderer never uses the network: it notes a remote image that is missing, and the document
/// asks the user about it.
fn image_load(builder: *Builder, source: []const u8) ?Id {
    if (address.fetchable(source)) {
        switch (remote.lookup(cocoa.string(source))) {
            .image => |image| return image,
            .missing => |missing| {
                objc.send(void, builder.options.remote_missing, "addObject:", .{missing});
                return null;
            },
        }
    }
    var path_bytes = source;
    if (std.mem.startsWith(u8, path_bytes, "file://")) {
        path_bytes = path_bytes["file://".len..];
    } else if (std.mem.indexOf(u8, path_bytes, "://") != null) {
        return null;
    }
    path_bytes = path_bytes[0 .. std.mem.indexOfAny(u8, path_bytes, "?#") orelse path_bytes.len];
    if (path_bytes.len == 0) return null;
    const path_raw = cocoa.string(path_bytes);
    var path = objc.send(?Id, path_raw, "stringByRemovingPercentEncoding", .{}) orelse path_raw;
    if (!objc.send(bool, path, "isAbsolutePath", .{})) {
        path = objc.send(Id, builder.options.directory, "stringByAppendingPathComponent:", .{path});
    }
    return image_file.load(path, builder.options.images);
}

fn notice_add(builder: *Builder) void {
    builder.paragraph_start = builder.length();
    const notice_attributes = builder.attributes(.{ .italic = true });
    dictionary_set(
        notice_attributes,
        cocoa.NSForegroundColorAttributeName,
        cocoa.color("secondaryLabelColor"),
    );
    builder.append(
        "The rest of this document is not shown: it exceeds the viewer's limits.",
        notice_attributes,
    );
    builder.paragraph_end(.{ .before = builder.scaled(size_body) });
}

/// Builds the attributed string for the events. Returns an autoreleased object. `content` is
/// reset and refilled, so no text view may still show a string that was built from it.
pub fn build(events: []const markdown.Event, content: *Content, options: Options) Id {
    assert(options.zoom > 0);
    assert(options.column_width > 0);
    assert(options.scratch.len > 0);
    content.reset();
    var builder: Builder = .{
        .storage = objc.new("NSMutableAttributedString"),
        .content = content,
        .options = options,
    };
    objc.send(void, builder.storage, "beginEditing", .{});
    for (events) |event| {
        if (builder.image_hidden_depth > 0) {
            image_text_collect(&builder, event);
        } else {
            event_apply(&builder, event);
        }
    }
    assert(builder.frame_count == 0);
    assert(builder.code_mode == .none);
    if (options.truncated) notice_add(&builder);
    objc.send(void, builder.storage, "endEditing", .{});
    return builder.storage;
}

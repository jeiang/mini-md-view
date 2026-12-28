//! The text system of a window: the TextKit classes that lay out and draw the attributed string
//! of `render.zig`. They are a text container with room for every line, a layout manager that
//! draws inline code and finds the glyphs of tall table rows, text blocks that draw their own
//! background, the scroll views of wide tables, and a text view that copies those tables too.

const std = @import("std");
const assert = std.debug.assert;
const objc = @import("objc.zig");
const cocoa = @import("cocoa.zig");
const Id = objc.Id;

// Text blocks that draw their own background. TextKit calls them for every paragraph that
// lists the block in its paragraph style.

const block_draw_types = "v@:" ++ cocoa.type_rect ++ "@" ++ cocoa.type_range ++ "@";
const block_draw_name = "drawBackgroundWithFrame:inView:characterRange:layoutManager:";

/// The frame that TextKit passes to a block includes the block's margin. This removes it.
fn block_frame_inner(block: Id, frame: cocoa.Rect) cocoa.Rect {
    var margins: [4]f64 = undefined;
    for (std.enums.values(cocoa.Edge), &margins) |edge, *margin| {
        margin.* = objc.send(f64, block, "widthForLayer:edge:", .{
            @backingInt(cocoa.BlockLayer.margin),
            @backingInt(edge),
        });
    }
    const left = margins[@backingInt(cocoa.Edge.x_min)];
    const top = margins[@backingInt(cocoa.Edge.y_min)];
    const right = margins[@backingInt(cocoa.Edge.x_max)];
    const bottom = margins[@backingInt(cocoa.Edge.y_max)];
    return cocoa.Rect.init(
        frame.origin.x + left,
        frame.origin.y + top,
        @max(0, frame.size.width - left - right),
        @max(0, frame.size.height - top - bottom),
    );
}

fn quote_block_draw(
    block: Id,
    _: objc.Selector,
    frame_outer: cocoa.Rect,
    _: ?Id,
    _: cocoa.Range,
    _: ?Id,
) callconv(.c) void {
    const frame = block_frame_inner(block, frame_outer);
    const context = cocoa.context_current();
    const bar_width: f64 = 3.5;
    const bar = cocoa.Rect.init(frame.origin.x, frame.origin.y, bar_width, frame.size.height);
    cocoa.path_add_rounded(context, bar, bar_width / 2);
    // This method replaces the background drawing, so an alert keeps its bar color there.
    const color = objc.send(?Id, block, "backgroundColor", .{}) orelse
        cocoa.color("controlAccentColor");
    objc.send(void, color, "setFill", .{});
    cocoa.CGContextFillPath(context);
}

fn code_block_draw(
    block: Id,
    _: objc.Selector,
    frame_outer: cocoa.Rect,
    _: ?Id,
    _: cocoa.Range,
    _: ?Id,
) callconv(.c) void {
    const frame = block_frame_inner(block, frame_outer);
    const context = cocoa.context_current();
    cocoa.path_add_rounded(context, frame, 9);
    objc.send(void, cocoa.color_alpha(cocoa.color("labelColor"), 0.055), "setFill", .{});
    cocoa.CGContextFillPath(context);
}

/// When borders collapse, TextKit finds the cell among the blocks around its text by asking each
/// block for its table. `NSTextBlock` has no such method, so without this a quote around a table
/// raises an exception.
fn text_block_table(_: Id, _: objc.Selector) callconv(.c) ?Id {
    return null;
}

var quote_block_class: ?Id = null;
var code_block_class: ?Id = null;

fn text_block_new(class_slot: *?Id, comptime name: [:0]const u8, draw: *const anyopaque) Id {
    if (class_slot.* == null) {
        class_slot.* = objc.class_define(name, "NSTextBlock", &.{
            .{ .name = block_draw_name, .types = block_draw_types, .implementation = draw },
            .{ .name = "table", .types = "@@:", .implementation = &text_block_table },
        }, false);
    }
    const allocated = objc.send(Id, class_slot.*.?, "alloc", .{});
    return objc.autorelease(objc.send(Id, allocated, "init", .{}));
}

/// The block of a quote. An alert sets the background color of the block, which colors its bar.
pub fn quote_block_new() Id {
    return text_block_new(&quote_block_class, "MdvQuoteBlock", &quote_block_draw);
}

pub fn code_block_new() Id {
    return text_block_new(&code_block_class, "MdvCodeBlock", &code_block_draw);
}

// Inline code. `NSBackgroundColorAttributeName` fills whole line fragments, so a span that wraps
// fills to the end of the line and into the line gap. The layout manager draws the spans instead.

/// Space at both ends of a span, which the kerning of the text around it makes.
pub const code_span_padding: f64 = 3;
const code_span_padding_vertical: f64 = 1;
const code_span_radius: f64 = 4;

/// Marks inline code. The value is the fill color of the span background.
pub fn code_span_key() Id {
    const Cache = struct {
        var key: ?Id = null;
    };
    if (Cache.key == null) Cache.key = objc.retain(cocoa.string("MdvCodeSpan"));
    return Cache.key.?;
}

// Layout.

const draw_types = "v@:" ++ cocoa.type_range ++ cocoa.type_point;

var page_layout_manager_class: ?Id = null;

/// An autoreleased text view for paper, `width` wide and as tall as the text. Its layout manager
/// only draws inline code backgrounds. It must not find more glyphs than TextKit, as the one of a
/// window does: AppKit then breaks pages inside table rows, and even inside lines.
pub fn page_view_new(text: Id, width: f64) Id {
    if (page_layout_manager_class == null) {
        const name = "MdvPageLayoutManager";
        page_layout_manager_class = objc.class_define(name, "NSLayoutManager", &.{.{
            .name = "drawBackgroundForGlyphRange:atPoint:",
            .types = draw_types,
            .implementation = &layout_draw_background,
        }}, false);
    }
    const manager_allocated = objc.send(Id, page_layout_manager_class.?, "alloc", .{});
    const manager = objc.autorelease(objc.send(Id, manager_allocated, "init", .{}));
    const text_view = objc.autorelease(objc.send(Id, objc.alloc("NSTextView"), "initWithFrame:", .{
        cocoa.Rect.init(0, 0, width, 0),
    }));
    const container = objc.send(Id, text_view, "textContainer", .{});
    objc.send(void, container, "replaceLayoutManager:", .{manager});
    // Paper is white, also when the windows are dark.
    objc.send(void, text_view, "setAppearance:", .{
        objc.send(Id, objc.class("NSAppearance"), "appearanceNamed:", .{
            cocoa.NSAppearanceNameAqua,
        }),
    });
    const storage = objc.send(Id, text_view, "textStorage", .{});
    objc.send(void, storage, "setAttributedString:", .{text});
    objc.send(void, text_view, "sizeToFit", .{});
    return text_view;
}

var layout_manager_class: ?Id = null;

/// An autoreleased layout manager that draws inline code backgrounds, finds the glyphs of tall
/// table rows, draws only the visible rows, and places the views of wide tables. It is its own
/// delegate.
pub fn layout_manager_new() Id {
    if (layout_manager_class == null) {
        const bounding_types = cocoa.type_range ++ "@:" ++ cocoa.type_rect ++ "@";
        layout_manager_class = objc.class_define("MdvLayoutManager", "NSLayoutManager", &.{
            .{
                .name = "drawBackgroundForGlyphRange:atPoint:",
                .types = draw_types,
                .implementation = &layout_draw_background_visible,
            },
            .{
                .name = "drawGlyphsForGlyphRange:atPoint:",
                .types = draw_types,
                .implementation = &layout_draw_glyphs_visible,
            },
            .{
                .name = bounding_name,
                .types = bounding_types,
                .implementation = &layout_glyphs_in_rect(bounding_name),
            },
            .{
                .name = bounding_name_without_layout,
                .types = bounding_types,
                .implementation = &layout_glyphs_in_rect(bounding_name_without_layout),
            },
            .{
                .name = "layoutManager:didCompleteLayoutForTextContainer:atEnd:",
                .types = "v@:@@B",
                .implementation = &layout_completed,
            },
        }, false);
    }
    const allocated = objc.send(Id, layout_manager_class.?, "alloc", .{});
    const manager = objc.autorelease(objc.send(Id, allocated, "init", .{}));
    objc.send(void, manager, "setDelegate:", .{manager});
    return manager;
}

var container_class: ?Id = null;

/// An autoreleased text container that has room for every line.
pub fn container_new(size: cocoa.Size) Id {
    if (container_class == null) {
        container_class = objc.class_define("MdvTextContainer", "NSTextContainer", &.{.{
            .name = line_rect_name,
            .types = cocoa.type_rect ++ "@:" ++ cocoa.type_rect ++ "Qq^" ++ cocoa.type_rect,
            .implementation = &container_line_rect,
        }}, false);
    }
    const allocated = objc.send(Id, container_class.?, "alloc", .{});
    return objc.autorelease(objc.send(Id, allocated, "initWithSize:", .{size}));
}

const line_rect_name = "lineFragmentRectForProposedRect:atIndex:writingDirection:remainingRect:";

/// The margins of nested blocks can be wider than a narrow window, which leaves a line no width.
/// TextKit then leaves out the rest of the text, or never finishes the layout. Such a line goes
/// to the right edge instead.
fn container_line_rect(
    container: Id,
    _: objc.Selector,
    proposed: cocoa.Rect,
    location: usize,
    direction: isize,
    remaining: ?*cocoa.Rect,
) callconv(.c) cocoa.Rect {
    var rect = objc.send_super(cocoa.Rect, container, "NSTextContainer", line_rect_name, .{
        proposed,
        location,
        direction,
        remaining,
    });
    if (rect.size.width > 0) return rect;
    const width = objc.send(cocoa.Size, container, "size", .{}).width;
    rect.size = .{ .width = @min(width, 64), .height = proposed.size.height };
    rect.origin = .{ .x = width - rect.size.width, .y = proposed.origin.y };
    return rect;
}

fn layout_completed(_: Id, _: objc.Selector, manager: Id, _: ?Id, _: bool) callconv(.c) void {
    tables_place(manager);
}

const bounding_name = "glyphRangeForBoundingRect:inTextContainer:";
const bounding_name_without_layout = "glyphRangeForBoundingRectWithoutAdditionalLayout:" ++
    "inTextContainer:";

/// TextKit finds no glyphs for a thin rectangle inside a table row when the rectangle meets
/// only the padding of the cells, for example below the last line of most cells in a tall row.
/// A text view then draws nothing there, not even the cell borders, and scrolling leaves gaps.
/// So the range grows to the table rows around the top and the bottom edge of the rectangle.
fn layout_glyphs_in_rect(comptime name: [:0]const u8) fn (
    Id,
    objc.Selector,
    cocoa.Rect,
    Id,
) callconv(.c) cocoa.Range {
    return struct {
        fn glyphs_in_rect(
            manager: Id,
            _: objc.Selector,
            rect: cocoa.Rect,
            container: Id,
        ) callconv(.c) cocoa.Range {
            var result = objc.send_super(cocoa.Range, manager, "NSLayoutManager", name, .{
                rect,
                container,
            });
            const storage = objc.send(?Id, manager, "textStorage", .{}) orelse return result;
            for ([2]f64{ rect.origin.y, rect.origin.y + rect.size.height }) |y| {
                const place = table_place(manager, storage, container, y) orelse continue;
                const rows = table_rows_near(storage, place) orelse continue;
                result = range_union(result, glyphs_of(manager, rows.characters));
            }
            return result;
        }
    }.glyphs_in_rect;
}

/// The innermost table that the paragraph at a string position is in.
fn text_table_at(storage: Id, location: usize) ?Id {
    const style = objc.send(?Id, storage, "attribute:atIndex:effectiveRange:", .{
        cocoa.NSParagraphStyleAttributeName,
        location,
        @as(?*cocoa.Range, null),
    }) orelse return null;
    const blocks = objc.send(Id, style, "textBlocks", .{});
    var index = objc.send(usize, blocks, "count", .{});
    while (index > 0) {
        index -= 1;
        const block = objc.send(Id, blocks, "objectAtIndex:", .{index});
        if (objc.send(bool, block, "isKindOfClass:", .{objc.class("NSTextTableBlock")})) {
            return objc.send(Id, block, "table", .{});
        }
    }
    return null;
}

/// A table, and a string position in it.
const TablePlace = struct { table: Id, location: usize };

/// The table at a height in the text container, if any.
fn table_place(manager: Id, storage: Id, container: Id, y: f64) ?TablePlace {
    const glyph = objc.send(
        usize,
        manager,
        "glyphIndexForPoint:inTextContainer:fractionOfDistanceThroughGlyph:",
        .{ cocoa.Point{ .x = 0, .y = y }, container, @as(?*f64, null) },
    );
    const location = objc.send(usize, manager, "characterIndexForGlyphAtIndex:", .{glyph});
    if (location >= objc.send(usize, storage, "length", .{})) return null;
    const table = text_table_at(storage, location) orelse return null;
    return .{ .table = table, .location = location };
}

fn glyphs_of(manager: Id, characters: cocoa.Range) cocoa.Range {
    return objc.send(
        cocoa.Range,
        manager,
        "glyphRangeForCharacterRange:actualCharacterRange:",
        .{ characters, @as(?*cocoa.Range, null) },
    );
}

const TableRows = struct {
    characters: cocoa.Range,
    /// The table begins or ends with these rows.
    first: bool = false,
    last: bool = false,
};

/// The row at a place in a table, and the rows above and below it.
fn table_rows_near(storage: Id, place: TablePlace) ?TableRows {
    const length = objc.send(usize, storage, "length", .{});
    var cell: cocoa.Range = undefined;
    const row = table_row_at(storage, place, &cell) orelse return null;
    var start = cell.location;
    var end = cell.location + cell.length;
    const first = while (start > 0) : (start = cell.location) {
        const before: TablePlace = .{ .table = place.table, .location = start - 1 };
        const other = table_row_at(storage, before, &cell) orelse break true;
        if (other < row - 1) break false;
    } else true;
    const last = while (end < length) : (end = cell.location + cell.length) {
        const after: TablePlace = .{ .table = place.table, .location = end };
        const other = table_row_at(storage, after, &cell) orelse break true;
        if (other > row + 1) break false;
    } else true;
    const characters: cocoa.Range = .{ .location = start, .length = end - start };
    return .{ .characters = characters, .first = first, .last = last };
}

/// The row of the cell at a string position, and the characters of the cell. Null when the
/// position is outside of the table.
fn table_row_at(storage: Id, place: TablePlace, cell: *cocoa.Range) ?isize {
    const block = table_block_at(storage, place.location, cell) orelse return null;
    if (objc.send(Id, block, "table", .{}) != place.table) return null;
    return objc.send(isize, block, "startingRow", .{});
}

/// The text block of the cell at a string position, and the characters of the cell. Null outside
/// of tables.
fn table_block_at(storage: Id, location: usize, cell: *cocoa.Range) ?Id {
    const style = objc.send(?Id, storage, "attribute:atIndex:effectiveRange:", .{
        cocoa.NSParagraphStyleAttributeName,
        location,
        cell,
    }) orelse return null;
    const blocks = objc.send(Id, style, "textBlocks", .{});
    const block = objc.send(?Id, blocks, "lastObject", .{}) orelse return null;
    if (!objc.send(bool, block, "isKindOfClass:", .{objc.class("NSTextTableBlock")})) return null;
    return block;
}

/// The end of the table that a string position is in, or the position itself outside of a table.
/// TextKit lays out a table as a whole, and again when a layout pass ends inside it. Its own
/// `rangeOfTextTable:atIndex:` takes longer than the layout, far inside a long table.
pub fn table_end(storage: Id, location: usize) usize {
    const length = objc.send(usize, storage, "length", .{});
    if (location == length) return location;
    const table = text_table_at(storage, location) orelse return location;
    var end = location;
    var cell: cocoa.Range = undefined;
    while (end < length) {
        if (table_row_at(storage, .{ .table = table, .location = end }, &cell) == null) break;
        end = cell.location + cell.length;
    }
    return end;
}

fn range_union(a: cocoa.Range, b: cocoa.Range) cocoa.Range {
    if (a.length == 0) return b;
    if (b.length == 0) return a;
    const start = @min(a.location, b.location);
    const end = @max(a.location + a.length, b.location + b.length);
    return .{ .location = start, .length = end - start };
}

/// The glyphs to draw into the current clip area. AppKit asks for all rows of a table that is
/// visible, and drawing them takes most of a scroll step in a long table.
fn glyphs_visible(manager: Id, glyphs: cocoa.Range, origin: cocoa.Point) cocoa.Range {
    if (glyphs.length == 0) return glyphs;
    const storage = objc.send(?Id, manager, "textStorage", .{}) orelse return glyphs;
    const container = objc.send(?Id, manager, "textContainerForGlyphAtIndex:effectiveRange:", .{
        glyphs.location,
        @as(?*cocoa.Range, null),
    }) orelse return glyphs;
    const clip = cocoa.CGContextGetClipBoundingBox(cocoa.context_current());
    const top = clip.origin.y - origin.y;
    var start = glyphs.location;
    var end = glyphs.location + glyphs.length;
    // The nearest row to a height just outside of the table is the first or the last one, and the
    // text there shows too.
    if (table_place(manager, storage, container, top)) |place| {
        if (table_rows_near(storage, place)) |rows| {
            if (!rows.first) start = @max(start, glyphs_of(manager, rows.characters).location);
        }
    }
    if (table_place(manager, storage, container, top + clip.size.height)) |place| {
        if (table_rows_near(storage, place)) |rows| {
            const glyphs_near = glyphs_of(manager, rows.characters);
            if (!rows.last) end = @min(end, glyphs_near.location + glyphs_near.length);
        }
    }
    if (start >= end) return glyphs;
    return .{ .location = start, .length = end - start };
}

fn layout_draw_glyphs_visible(
    manager: Id,
    _: objc.Selector,
    glyphs: cocoa.Range,
    origin: cocoa.Point,
) callconv(.c) void {
    objc.send_super(void, manager, "NSLayoutManager", "drawGlyphsForGlyphRange:atPoint:", .{
        glyphs_visible(manager, glyphs, origin),
        origin,
    });
}

fn layout_draw_background_visible(
    manager: Id,
    selector: objc.Selector,
    glyphs: cocoa.Range,
    origin: cocoa.Point,
) callconv(.c) void {
    layout_draw_background(manager, selector, glyphs_visible(manager, glyphs, origin), origin);
}

fn layout_draw_background(
    manager: Id,
    _: objc.Selector,
    glyphs: cocoa.Range,
    origin: cocoa.Point,
) callconv(.c) void {
    // Text blocks draw their backgrounds here, so the spans go on top of table cells and quotes.
    objc.send_super(void, manager, "NSLayoutManager", "drawBackgroundForGlyphRange:atPoint:", .{
        glyphs,
        origin,
    });
    const storage = objc.send(?Id, manager, "textStorage", .{}) orelse return;
    const characters = objc.send(
        cocoa.Range,
        manager,
        "characterRangeForGlyphRange:actualGlyphRange:",
        .{ glyphs, @as(?*cocoa.Range, null) },
    );
    const end = characters.location + characters.length;
    var index = characters.location;
    while (index < end) {
        var run: cocoa.Range = undefined;
        const fill = objc.send(
            ?Id,
            storage,
            "attribute:atIndex:longestEffectiveRange:inRange:",
            .{ code_span_key(), index, &run, characters },
        );
        assert(run.length > 0);
        index = run.location + run.length;
        if (fill) |color| code_span_draw(manager, storage, run, color, origin);
    }
}

/// Draws one rounded background for each line that a code span is on.
fn code_span_draw(manager: Id, storage: Id, run: cocoa.Range, fill: Id, origin: cocoa.Point) void {
    const string = objc.send(Id, storage, "string", .{});
    const context = cocoa.context_current();
    const run_glyphs = objc.send(
        cocoa.Range,
        manager,
        "glyphRangeForCharacterRange:actualCharacterRange:",
        .{ run, @as(?*cocoa.Range, null) },
    );
    const glyph_end = run_glyphs.location + run_glyphs.length;
    var glyph = run_glyphs.location;
    while (glyph < glyph_end) {
        var line: cocoa.Range = undefined;
        const line_rect = objc.send(
            cocoa.Rect,
            manager,
            "lineFragmentRectForGlyphAtIndex:effectiveRange:",
            .{ glyph, &line },
        );
        const part_end = @min(glyph_end, line.location + line.length);
        assert(part_end > glyph);
        var part = objc.send(
            cocoa.Range,
            manager,
            "characterRangeForGlyphRange:actualGlyphRange:",
            .{ cocoa.Range{ .location = glyph, .length = part_end - glyph }, @as(?*cocoa.Range, null) },
        );
        glyph = part_end;
        // A span that wraps at a space keeps the space at the end of the line. It gets no fill.
        while (part.length > 0 and code_span_space(string, part.location)) {
            part.location += 1;
            part.length -= 1;
        }
        while (part.length > 0 and code_span_space(string, part.location + part.length - 1)) {
            part.length -= 1;
        }
        if (part.length == 0) continue;
        const part_glyphs = objc.send(
            cocoa.Range,
            manager,
            "glyphRangeForCharacterRange:actualCharacterRange:",
            .{ part, @as(?*cocoa.Range, null) },
        );
        const container = objc.send(
            ?Id,
            manager,
            "textContainerForGlyphAtIndex:effectiveRange:",
            .{ part_glyphs.location, @as(?*cocoa.Range, null) },
        ) orelse continue;
        const bounds = objc.send(
            cocoa.Rect,
            manager,
            "boundingRectForGlyphRange:inTextContainer:",
            .{ part_glyphs, container },
        );
        // The kerning after the last character is padding, which the width already includes.
        const last = part.location + part.length - 1;
        const kern_value = objc.send(?Id, storage, "attribute:atIndex:effectiveRange:", .{
            cocoa.NSKernAttributeName,
            last,
            @as(?*cocoa.Range, null),
        });
        const kern = if (kern_value) |value| objc.send(f64, value, "doubleValue", .{}) else 0;
        const font = objc.send(?Id, storage, "attribute:atIndex:effectiveRange:", .{
            cocoa.NSFontAttributeName,
            part.location,
            @as(?*cocoa.Range, null),
        }) orelse continue;
        const ascender = objc.send(f64, font, "ascender", .{});
        const descender = objc.send(f64, font, "descender", .{});
        const location = objc.send(
            cocoa.Point,
            manager,
            "locationForGlyphAtIndex:",
            .{part_glyphs.location},
        );
        const baseline = origin.y + line_rect.origin.y + location.y;
        const rect = cocoa.Rect.init(
            origin.x + bounds.origin.x - code_span_padding,
            baseline - ascender - code_span_padding_vertical,
            @max(0, bounds.size.width - kern) + code_span_padding * 2,
            ascender - descender + code_span_padding_vertical * 2,
        );
        cocoa.path_add_rounded(context, rect, code_span_radius);
        objc.send(void, fill, "setFill", .{});
        cocoa.CGContextFillPath(context);
    }
}

fn code_span_space(string: Id, index: usize) bool {
    const character = objc.send(u16, string, "characterAtIndex:", .{index});
    return character == ' ' or character == '\t' or character == 0xA0;
}

// Images. VoiceOver finds the cell of an attachment, but not the image of one without a cell.

var image_cell_class: ?Id = null;

/// An autoreleased attachment that shows the image. The bounds are relative to the baseline.
pub fn image_attachment_new(image: Id, bounds: cocoa.Rect) Id {
    if (image_cell_class == null) {
        image_cell_class = objc.class_define("MdvImageCell", "NSTextAttachmentCell", &.{
            .{
                .name = "cellFrameForTextContainer:proposedLineFragment:glyphPosition:" ++
                    "characterIndex:",
                .types = cocoa.type_rect ++ "@:@" ++ cocoa.type_rect ++ cocoa.type_point ++ "Q",
                .implementation = &image_cell_frame,
            },
            .{
                .name = "drawWithFrame:inView:",
                .types = "v@:" ++ cocoa.type_rect ++ "@",
                .implementation = &image_cell_draw,
            },
            .{ .name = "wantsToTrackMouse", .types = "B@:", .implementation = &image_cell_tracks },
        }, false);
    }
    const allocated = objc.send(Id, image_cell_class.?, "alloc", .{});
    const cell = objc.autorelease(objc.send(Id, allocated, "initImageCell:", .{image}));
    const attachment = objc.new("NSTextAttachment");
    objc.send(void, attachment, "setAttachmentCell:", .{cell});
    objc.send(void, attachment, "setBounds:", .{bounds});
    return attachment;
}

/// Sets what VoiceOver reads for an image.
pub fn image_label_set(attachment: Id, label: Id) void {
    const cell = objc.send(Id, attachment, "attachmentCell", .{});
    objc.send(void, cell, "setAccessibilityLabel:", .{label});
}

fn image_cell_frame(
    cell: Id,
    _: objc.Selector,
    _: ?Id,
    _: cocoa.Rect,
    _: cocoa.Point,
    _: usize,
) callconv(.c) cocoa.Rect {
    return objc.send(cocoa.Rect, objc.send(Id, cell, "attachment", .{}), "bounds", .{});
}

fn image_cell_draw(cell: Id, _: objc.Selector, frame: cocoa.Rect, _: ?Id) callconv(.c) void {
    objc.send(void, objc.send(Id, cell, "image", .{}), "drawInRect:", .{frame});
}

/// A click on an image follows its link.
fn image_cell_tracks(_: Id, _: objc.Selector) callconv(.c) bool {
    return false;
}

// Text views.

var text_view_class: ?Id = null;

/// The text views of this class copy the wide tables and the images in their selection too, and
/// keep their place at the end of a resize.
fn text_view_alloc() Id {
    if (text_view_class == null) {
        text_view_class = objc.class_define("MdvTextView", "NSTextView", &.{
            .{
                .name = selection_write_name,
                .types = "B@:@@",
                .implementation = &selection_write,
            },
            .{
                .name = resize_end_name,
                .types = "v@:",
                .implementation = &resize_end,
            },
        }, false);
    }
    return objc.send(Id, text_view_class.?, "alloc", .{});
}

/// The caller owns the text view.
pub fn text_view_new(frame: cocoa.Rect, container: Id) Id {
    return objc.send(Id, text_view_alloc(), "initWithFrame:textContainer:", .{ frame, container });
}

const resize_end_name = "viewDidEndLiveResize";

/// AppKit scrolls the line behind the toolbar to the top of the visible area.
fn resize_end(view: Id, _: objc.Selector) callconv(.c) void {
    const clip_view = objc.send(Id, view, "superview", .{});
    const place = objc.send(cocoa.Rect, clip_view, "bounds", .{}).origin;
    objc.send_super(void, view, "NSTextView", resize_end_name, .{});
    objc.send(void, view, "scrollPoint:", .{place});
}

const selection_write_name = "writeSelectionToPasteboard:types:";

/// Copies the selection, with the text of a wide table in place of its placeholder. Another text
/// view gets that text, because it knows how to write each type.
fn selection_write(view: Id, _: objc.Selector, pasteboard: Id, types: Id) callconv(.c) bool {
    const storage = objc.send(Id, view, "textStorage", .{});
    const selected = objc.send(Id, view, "selectedRanges", .{});
    const writer = objc.new("NSTextView");
    const text = objc.send(Id, writer, "textStorage", .{});
    const ranges = objc.new("NSMutableArray");
    const plain = objc.new("NSMutableString");
    const newline = cocoa.string("\n");
    for (0..objc.send(usize, selected, "count", .{})) |index| {
        const value = objc.send(Id, selected, "objectAtIndex:", .{index});
        const start = objc.send(usize, text, "length", .{});
        objc.send(void, text, "appendAttributedString:", .{
            objc.send(Id, storage, "attributedSubstringFromRange:", .{
                objc.send(cocoa.Range, value, "rangeValue", .{}),
            }),
        });
        tables_insert(text, start);
        images_insert(text, start);
        if (index > 0 and !objc.send(bool, plain, "hasSuffix:", .{newline})) {
            objc.send(void, plain, "appendString:", .{newline});
        }
        objc.send(void, plain, "appendString:", .{rows_join(text, start)});
        const end = objc.send(usize, text, "length", .{});
        objc.send(void, ranges, "addObject:", .{
            objc.send(Id, objc.class("NSValue"), "valueWithRange:", .{
                cocoa.Range{ .location = start, .length = end - start },
            }),
        });
        // Ranges that touch would become one.
        const separator = objc.autorelease(
            objc.send(Id, objc.alloc("NSAttributedString"), "initWithString:", .{newline}),
        );
        objc.send(void, text, "appendAttributedString:", .{separator});
    }
    objc.send(void, writer, "setSelectedRanges:", .{ranges});
    const written = objc.send(bool, writer, selection_write_name, .{ pasteboard, types });
    // AppKit puts each cell of a table on a line of its own.
    const type_string = cocoa.string("public.utf8-plain-text");
    _ = objc.send(bool, pasteboard, "setString:forType:", .{ plain, type_string });
    return written;
}

/// An autoreleased string with the text from a position on. Each row of a table is one line, with
/// tabs between the cells.
fn rows_join(text: Id, start: usize) Id {
    const string = objc.autorelease(
        objc.send(Id, objc.send(Id, text, "string", .{}), "mutableCopy", .{}),
    );
    const length = objc.send(usize, string, "length", .{});
    var left: ?Id = null;
    var cell: cocoa.Range = .{ .location = start, .length = 0 };
    while (cell.location + cell.length < length) {
        const index = cell.location + cell.length;
        const found = table_block_at(text, index, &cell);
        defer left = found;
        const block = found orelse continue;
        const options_none: usize = 0;
        _ = objc.send(
            usize,
            string,
            "replaceOccurrencesOfString:withString:options:range:",
            .{ cocoa.string("\u{2028}"), cocoa.string(" "), options_none, cell },
        );
        const before = left orelse continue;
        if (before == block) continue;
        if (objc.send(Id, before, "table", .{}) != objc.send(Id, block, "table", .{})) continue;
        const row = objc.send(isize, block, "startingRow", .{});
        if (objc.send(isize, before, "startingRow", .{}) != row) continue;
        // The newline that ends the cell on the left.
        objc.send(void, string, "replaceCharactersInRange:withString:", .{
            cocoa.Range{ .location = index - 1, .length = 1 },
            cocoa.string("\t"),
        });
    }
    return objc.send(Id, string, "substringFromIndex:", .{start});
}

/// Replaces the placeholders of wide tables from a string position on, the last one first, so
/// that the positions of the others stay.
fn tables_insert(text: Id, start: usize) void {
    var end = objc.send(usize, text, "length", .{});
    while (end > start) {
        var run: cocoa.Range = undefined;
        const found = objc.send(?Id, text, "attribute:atIndex:longestEffectiveRange:inRange:", .{
            table_view_key(),
            end - 1,
            &run,
            cocoa.Range{ .location = start, .length = end - start },
        });
        end = run.location;
        const table_text_view = objc.send(Id, found orelse continue, "documentView", .{});
        objc.send(void, text, "replaceCharactersInRange:withAttributedString:", .{
            run,
            objc.send(Id, table_text_view, "textStorage", .{}),
        });
    }
}

/// Gives the attachments from a string position on their images back. A copy leaves out what a cell
/// draws.
fn images_insert(text: Id, start: usize) void {
    const class = image_cell_class orelse return;
    const end = objc.send(usize, text, "length", .{});
    var index = start;
    while (index < end) {
        var run: cocoa.Range = undefined;
        const found = objc.send(?Id, text, "attribute:atIndex:effectiveRange:", .{
            cocoa.NSAttachmentAttributeName,
            index,
            &run,
        });
        index = run.location + run.length;
        const cell = objc.send(?Id, found orelse continue, "attachmentCell", .{}) orelse continue;
        if (!objc.send(bool, cell, "isKindOfClass:", .{class})) continue;
        const attachment = objc.new("NSTextAttachment");
        objc.send(void, attachment, "setImage:", .{objc.send(Id, cell, "image", .{})});
        objc.send(void, attachment, "setBounds:", .{objc.send(cocoa.Rect, found.?, "bounds", .{})});
        objc.send(void, text, "addAttribute:value:range:", .{
            cocoa.NSAttachmentAttributeName,
            attachment,
            run,
        });
    }
}

// Wide tables.

/// Attribute that holds the scroll view of a table that is wider than the text column. Its
/// character is a placeholder as tall as the view, and the view lies on top of it.
pub fn table_view_key() Id {
    return cocoa.string("MdvTableView");
}

var table_scroll_class: ?Id = null;

/// An autoreleased scroll view that shows the table text at its full width, and scrolls it
/// sideways only.
pub fn table_view_new(table_text: Id, width: f64) Id {
    const dimension_max = 1.0e7;
    const text_view = objc.autorelease(objc.send(Id, text_view_alloc(), "initWithFrame:", .{
        cocoa.Rect.init(0, 0, width, dimension_max),
    }));
    const container = objc.send(Id, text_view, "textContainer", .{});
    objc.send(void, container, "replaceLayoutManager:", .{layout_manager_new()});
    objc.send(void, container, "setWidthTracksTextView:", .{false});
    objc.send(void, container, "setLineFragmentPadding:", .{@as(f64, 0)});
    objc.send(void, container, "setContainerSize:", .{
        cocoa.Size{ .width = width, .height = dimension_max },
    });
    objc.send(void, text_view, "setTextContainerInset:", .{cocoa.Size{}});
    objc.send(void, text_view, "setEditable:", .{false});
    objc.send(void, text_view, "setSelectable:", .{true});
    objc.send(void, text_view, "setDrawsBackground:", .{false});
    objc.send(void, text_view, "setDisplaysLinkToolTips:", .{true});
    objc.send(void, text_view, "setVerticallyResizable:", .{false});
    objc.send(void, text_view, "setHorizontallyResizable:", .{false});
    const storage = objc.send(Id, text_view, "textStorage", .{});
    objc.send(void, storage, "setAttributedString:", .{table_text});
    const manager = objc.send(Id, text_view, "layoutManager", .{});
    objc.send(void, manager, "ensureLayoutForTextContainer:", .{container});
    const used = objc.send(cocoa.Rect, manager, "usedRectForTextContainer:", .{container});
    const height = @ceil(used.size.height);
    objc.send(void, text_view, "setFrameSize:", .{cocoa.Size{ .width = width, .height = height }});

    if (table_scroll_class == null) {
        table_scroll_class = objc.class_define("MdvTableScrollView", "NSScrollView", &.{
            .{ .name = "scrollWheel:", .types = "v@:@", .implementation = &table_scroll_wheel },
            .{
                .name = "reflectScrolledClipView:",
                .types = "v@:@",
                .implementation = &table_scrolled,
            },
        }, false);
    }
    const scroll_view = objc.autorelease(objc.send(
        Id,
        objc.send(Id, table_scroll_class.?, "alloc", .{}),
        "initWithFrame:",
        .{cocoa.Rect.init(0, 0, width, height + scroller_room())},
    ));
    const elasticity_none: isize = 1;
    objc.send(void, scroll_view, "setDocumentView:", .{text_view});
    objc.send(void, scroll_view, "setHasHorizontalScroller:", .{true});
    objc.send(void, scroll_view, "setHasVerticalScroller:", .{false});
    objc.send(void, scroll_view, "setAutohidesScrollers:", .{true});
    objc.send(void, scroll_view, "setDrawsBackground:", .{false});
    objc.send(void, scroll_view, "setVerticalScrollElasticity:", .{elasticity_none});
    return scroll_view;
}

/// Room that a scroll bar takes beside the content. An overlay scroll bar lies on top of it.
pub fn scroller_room() f64 {
    const scroller = objc.class("NSScroller");
    const style_legacy: isize = 0;
    const style = objc.send(isize, scroller, "preferredScrollerStyle", .{});
    if (style != style_legacy) return 0;
    const size_regular: usize = 0;
    return objc.send(f64, scroller, "scrollerWidthForControlSize:scrollerStyle:", .{
        size_regular,
        style,
    });
}

/// Passes mostly vertical scrolling on to the document, so that the table does not stop it.
fn table_scroll_wheel(view: Id, _: objc.Selector, event: Id) callconv(.c) void {
    const x = objc.send(f64, event, "scrollingDeltaX", .{});
    const y = objc.send(f64, event, "scrollingDeltaY", .{});
    if (@abs(y) > @abs(x)) {
        if (objc.send(?Id, view, "nextResponder", .{})) |next| {
            return objc.send(void, next, "scrollWheel:", .{event});
        }
    }
    objc.send_super(void, view, "NSScrollView", "scrollWheel:", .{event});
}

/// Tells the delegate of the text view when a table scrolls.
fn table_scrolled(view: Id, _: objc.Selector, clip_view: Id) callconv(.c) void {
    objc.send_super(void, view, "NSScrollView", "reflectScrolledClipView:", .{clip_view});
    const text_view = objc.send(?Id, view, "documentView", .{}) orelse return;
    const delegate = objc.send(?Id, text_view, "delegate", .{}) orelse return;
    objc.send(void, delegate, "tableDidScroll:", .{view});
}

const WideTable = struct {
    scroll_view: Id,
    /// The placeholder and the end of its line.
    range: cocoa.Range,

    pub fn text_view(table: WideTable) Id {
        return objc.send(Id, table.scroll_view, "documentView", .{});
    }
};

/// The first wide table between two string positions.
pub fn table_find(storage: Id, start: usize, end: usize) ?WideTable {
    const stop = @min(end, objc.send(usize, storage, "length", .{}));
    var index = start;
    while (index < stop) {
        var run: cocoa.Range = undefined;
        const found = objc.send(
            ?Id,
            storage,
            "attribute:atIndex:longestEffectiveRange:inRange:",
            .{ table_view_key(), index, &run, cocoa.Range{
                .location = start,
                .length = stop - start,
            } },
        );
        assert(run.length > 0);
        if (found) |view| return .{ .scroll_view = view, .range = run };
        index = run.location + run.length;
    }
    return null;
}

/// Puts the scroll view of each wide table that is laid out on its placeholder. Called after
/// every layout pass, because a placeholder moves when the text above it changes height.
pub fn tables_place(manager: Id) void {
    const text_view = objc.send(?Id, manager, "firstTextView", .{}) orelse return;
    const storage = objc.send(?Id, manager, "textStorage", .{}) orelse return;
    const container = objc.send(Id, text_view, "textContainer", .{});
    const padding = objc.send(f64, container, "lineFragmentPadding", .{});
    const origin = objc.send(cocoa.Point, text_view, "textContainerOrigin", .{});
    // TextKit makes glyphs up to every character that it is asked about.
    const laid = objc.send(usize, manager, "firstUnlaidCharacterIndex", .{});
    var index: usize = 0;
    while (table_find(storage, index, laid)) |table| {
        const view = table.scroll_view;
        const location = table.range.location;
        index = location + table.range.length;
        const glyph = objc.send(usize, manager, "glyphIndexForCharacterAtIndex:", .{location});
        const line = objc.send(
            cocoa.Rect,
            manager,
            "lineFragmentRectForGlyphAtIndex:effectiveRange:withoutAdditionalLayout:",
            .{ glyph, @as(?*cocoa.Range, null), true },
        );
        if (line.size.height == 0) continue;
        const style = objc.send(Id, storage, "attribute:atIndex:effectiveRange:", .{
            cocoa.NSParagraphStyleAttributeName,
            location,
            @as(?*cocoa.Range, null),
        });
        const indent = objc.send(f64, style, "headIndent", .{});
        const height = objc.send(cocoa.Rect, view, "frame", .{}).size.height;
        objc.send(void, view, "setFrame:", .{cocoa.Rect.init(
            origin.x + line.origin.x + padding + indent,
            origin.y + line.origin.y,
            @max(0, line.size.width - 2 * padding - indent),
            height,
        )});
        if (objc.send(?Id, view, "superview", .{}) != text_view) {
            objc.send(void, table.text_view(), "setDelegate:", .{
                objc.send(?Id, text_view, "delegate", .{}),
            });
            objc.send(void, table.text_view(), "setLinkTextAttributes:", .{
                objc.send(?Id, text_view, "linkTextAttributes", .{}),
            });
            objc.send(void, text_view, "addSubview:", .{view});
        }
    }
}

/// Removes the table views of the old string. Call before the text view gets a new string.
pub fn tables_remove(text_view: Id) void {
    const class = table_scroll_class orelse return;
    const subviews = objc.send(Id, objc.send(Id, text_view, "subviews", .{}), "copy", .{});
    defer objc.release(subviews);
    const count = objc.send(usize, subviews, "count", .{});
    for (0..count) |index| {
        const view = objc.send(Id, subviews, "objectAtIndex:", .{index});
        if (!objc.send(bool, view, "isKindOfClass:", .{class})) continue;
        const window = objc.send(?Id, view, "window", .{});
        objc.send(void, view, "removeFromSuperview", .{});
        // The window gets the keyboard focus of the removed view, and does nothing with it.
        const focused = if (window) |shown| objc.send(?Id, shown, "firstResponder", .{}) else null;
        if (focused != null and focused == window) focus_set(text_view);
    }
}

/// Gives the keyboard focus to a view in a window.
pub fn focus_set(view: Id) void {
    const window = objc.send(Id, view, "window", .{});
    _ = objc.send(bool, window, "makeFirstResponder:", .{view});
}

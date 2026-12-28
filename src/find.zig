//! Find in a document. A wide table has a text view of its own, which the find bar of the
//! document's text view does not search. So the finder gets one text here: the text of the
//! document, with the text of each wide table after its placeholder. Attributes say which view
//! shows a part of it.

const std = @import("std");
const assert = std.debug.assert;
const objc = @import("objc.zig");
const cocoa = @import("cocoa.zig");
const text_system = @import("text_system.zig");
const Id = objc.Id;
const Selector = objc.Selector;

pub const Search = struct {
    finder: Id,
    client: Id,
    /// The text view of the document.
    text_view: Id,
    /// The text view whose selection changed last. Only this one has selected text.
    selected_view: Id,
    /// The selection of the other text view changes because of that.
    deselecting: bool,
    /// The text to search. Null after a change, until the finder asks for it.
    text: ?Id,

    /// The search must stay at its address until `deinit`.
    pub fn init(search: *Search, text_view: Id, scroll_view: Id) void {
        search.* = .{
            .finder = objc.send(Id, objc.alloc("NSTextFinder"), "init", .{}),
            .client = objc.send(Id, objc.send(Id, client_class_get(), "alloc", .{}), "init", .{}),
            .text_view = text_view,
            .selected_view = text_view,
            .deselecting = false,
            .text = null,
        };
        objc.payload_set(search.client, search);
        objc.send(void, search.finder, "setClient:", .{search.client});
        objc.send(void, search.finder, "setFindBarContainer:", .{scroll_view});
        objc.send(void, search.finder, "setIncrementalSearchingEnabled:", .{true});
        objc.send(void, search.finder, "setIncrementalSearchingShouldDimContentView:", .{true});
    }

    pub fn deinit(search: *Search) void {
        search.text_change();
        objc.send(void, search.finder, "setClient:", .{@as(?Id, null)});
        objc.send(void, search.finder, "setFindBarContainer:", .{@as(?Id, null)});
        objc.release(search.finder);
        objc.release(search.client);
    }

    /// The document is about to get another text.
    pub fn text_change(search: *Search) void {
        objc.send(void, search.finder, "noteClientStringWillChange", .{});
        search.selected_view = search.text_view;
        if (search.text) |text| objc.release(text);
        search.text = null;
    }

    /// Performs an `NSTextFinderAction`.
    pub fn action(search: *Search, tag: isize) void {
        objc.send(void, search.finder, "performAction:", .{tag});
    }

    pub fn action_possible(search: *Search, tag: isize) bool {
        return objc.send(bool, search.finder, "validateAction:", .{tag});
    }

    /// The selection in one of the text views changed, which ends the one in another.
    pub fn selection_change(search: *Search, view: Id) void {
        const before = search.selected_view;
        if (before == view or search.deselecting) return;
        search.selected_view = view;
        search.deselecting = true;
        defer search.deselecting = false;
        const selected = objc.send(cocoa.Range, before, "selectedRange", .{});
        objc.send(void, before, "setSelectedRange:", .{
            cocoa.Range{ .location = selected.location, .length = 0 },
        });
    }

    /// A wide table scrolled. The finder follows only the scroll view of the document by itself.
    pub fn table_scroll(search: *Search) void {
        objc.send(void, search.finder, "setFindIndicatorNeedsUpdate:", .{true});
    }

    /// The selected range of the text.
    pub fn selection_get(search: *Search) cocoa.Range {
        const range = objc.send(cocoa.Range, search.selected_view, "selectedRange", .{});
        const start = search.location_of(search.selected_view, range.location);
        const end = search.location_of(search.selected_view, range.location + range.length);
        return .{ .location = start, .length = end - start };
    }

    /// Selects a range of the text.
    pub fn selection_set(search: *Search, range: cocoa.Range) void {
        const part = search.part_at(range.location);
        var local = part.local(range);
        if (part.view == search.text_view) {
            const end = search.document_location(range.location + range.length);
            local.length = end - local.location;
        }
        objc.send(void, part.view, "setSelectedRange:", .{local});
        // A table that is not laid out yet does not tell it.
        search.selection_change(part.view);
    }

    /// The text to search.
    pub fn string_get(search: *Search) Id {
        return objc.send(Id, search.text_get(), "string", .{});
    }

    fn text_get(search: *Search) Id {
        if (search.text == null) search.text = objc.retain(text_join(search.text_view));
        return search.text.?;
    }

    /// The part of the text around a position that one view shows without a gap.
    fn part_at(search: *Search, location: usize) Part {
        const text = search.text_get();
        const whole: cocoa.Range = .{
            .location = 0,
            .length = objc.send(usize, text, "length", .{}),
        };
        if (whole.length == 0) return .{ .view = search.text_view, .range = whole, .start = 0 };
        var range: cocoa.Range = undefined;
        const index = @min(location, whole.length - 1);
        const offset = objc.send(?Id, text, "attribute:atIndex:longestEffectiveRange:inRange:", .{
            offset_key(),
            index,
            &range,
            whole,
        });
        if (offset) |tables_before| {
            const length = objc.send(usize, tables_before, "unsignedIntegerValue", .{});
            return .{
                .view = search.text_view,
                .range = range,
                .start = range.location - length,
            };
        }
        const view = objc.send(Id, text, "attribute:atIndex:longestEffectiveRange:inRange:", .{
            text_system.table_view_key(),
            index,
            &range,
            whole,
        });
        return .{ .view = objc.send(Id, view, "documentView", .{}), .range = range, .start = 0 };
    }

    /// The position in the document of a position in the text. For a table, that is where its
    /// placeholder is.
    pub fn document_location(search: *Search, location: usize) usize {
        const part = search.part_at(location);
        if (part.view == search.text_view) return part.start + location - part.range.location;
        // The text before a table ends with the placeholder of the table.
        const before = search.part_at(part.range.location - 1);
        return before.start + before.range.length - 1;
    }

    /// The position in the text of a position in a view.
    pub fn location_of(search: *Search, view: Id, location: usize) usize {
        const length = objc.send(usize, search.text_get(), "length", .{});
        var part = search.part_at(0);
        while (part.view != view or location >= part.start + part.range.length) {
            const end = part.range.location + part.range.length;
            if (end >= length) return length;
            part = search.part_at(end);
        }
        return part.range.location + location - part.start;
    }
};

const Part = struct {
    view: Id,
    range: cocoa.Range,
    /// Where the part begins in the text of the view.
    start: usize,

    /// The range in the view for a range in the text.
    fn local(part: Part, range: cocoa.Range) cocoa.Range {
        assert(range.location >= part.range.location);
        const location = range.location - part.range.location;
        return .{
            .location = part.start + location,
            .length = @min(range.length, part.range.length - @min(location, part.range.length)),
        };
    }
};

/// Attribute of the text that the document's text view shows. The value is the length of the
/// tables before it.
fn offset_key() Id {
    return cocoa.string("MdvTablesLength");
}

/// An autoreleased attributed string with the text of the document and its wide tables.
fn text_join(text_view: Id) Id {
    const storage = objc.send(Id, text_view, "textStorage", .{});
    const string = objc.send(Id, storage, "string", .{});
    const whole: cocoa.Range = .{
        .location = 0,
        .length = objc.send(usize, string, "length", .{}),
    };
    const joined = objc.new("NSMutableAttributedString");
    var tables_length: usize = 0;
    var index: usize = 0;
    while (index < whole.length) {
        var run: cocoa.Range = undefined;
        const found = objc.send(?Id, storage, "attribute:atIndex:longestEffectiveRange:inRange:", .{
            text_system.table_view_key(),
            index,
            &run,
            whole,
        });
        index = run.location + run.length;
        const offset = objc.send(Id, objc.class("NSNumber"), "numberWithUnsignedInteger:", .{
            tables_length,
        });
        const piece = objc.send(Id, string, "substringWithRange:", .{run});
        piece_append(joined, piece, offset_key(), offset);
        const view = found orelse continue;
        const table_view = objc.send(Id, view, "documentView", .{});
        const table = objc.send(Id, table_view, "string", .{});
        piece_append(joined, table, text_system.table_view_key(), view);
        tables_length += objc.send(usize, table, "length", .{});
    }
    return joined;
}

fn piece_append(joined: Id, string: Id, key: Id, value: Id) void {
    const attributes = objc.send(Id, objc.class("NSDictionary"), "dictionaryWithObject:forKey:", .{
        value,
        key,
    });
    const piece = objc.autorelease(objc.send(
        Id,
        objc.alloc("NSAttributedString"),
        "initWithString:attributes:",
        .{ string, attributes },
    ));
    objc.send(void, joined, "appendAttributedString:", .{piece});
}

// The client of the finder. AppKit asks it for the text, and for the view of each match.

var client_class: ?Id = null;

fn client_class_get() Id {
    if (client_class) |defined| return defined;
    const range = cocoa.type_range;
    client_class = objc.class_define("MdvFindClient", "NSObject", &.{
        .{ .name = "string", .types = "@@:", .implementation = &client_string },
        .{ .name = "isEditable", .types = "B@:", .implementation = &client_no },
        .{ .name = "allowsMultipleSelection", .types = "B@:", .implementation = &client_no },
        .{
            .name = "firstSelectedRange",
            .types = range ++ "@:",
            .implementation = &client_selected,
        },
        .{ .name = "selectedRanges", .types = "@@:", .implementation = &client_selected_all },
        .{ .name = "setSelectedRanges:", .types = "v@:@", .implementation = &client_select },
        .{
            .name = "scrollRangeToVisible:",
            .types = "v@:" ++ range,
            .implementation = &client_scroll,
        },
        .{
            .name = "contentViewAtIndex:effectiveCharacterRange:",
            .types = "@@:Q^" ++ range,
            .implementation = &client_view,
        },
        .{
            .name = "rectsForCharacterRange:",
            .types = "@@:" ++ range,
            .implementation = &client_rects,
        },
        .{
            .name = "visibleCharacterRanges",
            .types = "@@:",
            .implementation = &client_visible,
        },
        .{
            .name = "drawCharactersInRange:forContentView:",
            .types = "v@:" ++ range ++ "@",
            .implementation = &client_draw,
        },
    }, true);
    return client_class.?;
}

fn client_search(client: Id) *Search {
    return @ptrCast(@alignCast(objc.payload_get(client).?));
}

fn range_value(range: cocoa.Range) Id {
    return objc.send(Id, objc.class("NSValue"), "valueWithRange:", .{range});
}

fn client_no(_: Id, _: Selector) callconv(.c) bool {
    return false;
}

fn client_string(client: Id, _: Selector) callconv(.c) Id {
    return client_search(client).string_get();
}

fn client_selected(client: Id, _: Selector) callconv(.c) cocoa.Range {
    return client_search(client).selection_get();
}

fn client_selected_all(client: Id, selector: Selector) callconv(.c) Id {
    return cocoa.array(&.{range_value(client_selected(client, selector))});
}

fn client_select(client: Id, _: Selector, ranges: Id) callconv(.c) void {
    const first = objc.send(?Id, ranges, "firstObject", .{}) orelse return;
    client_search(client).selection_set(objc.send(cocoa.Range, first, "rangeValue", .{}));
}

fn client_scroll(client: Id, _: Selector, range: cocoa.Range) callconv(.c) void {
    const search = client_search(client);
    const part = search.part_at(range.location);
    const local = part.local(range);
    if (part.view == search.text_view) {
        return objc.send(void, part.view, "scrollRangeToVisible:", .{local});
    }
    objc.send(void, search.text_view, "scrollRangeToVisible:", .{
        cocoa.Range{ .location = search.document_location(range.location), .length = 1 },
    });
    text_system.tables_place(objc.send(Id, search.text_view, "layoutManager", .{}));
    const rect = text_rect(part.view, local);
    _ = objc.send(bool, part.view, "scrollRectToVisible:", .{rect});
    _ = objc.send(bool, search.text_view, "scrollRectToVisible:", .{
        objc.send(cocoa.Rect, search.text_view, "convertRect:fromView:", .{ rect, part.view }),
    });
}

fn glyphs_of(manager: Id, range: cocoa.Range) cocoa.Range {
    return objc.send(
        cocoa.Range,
        manager,
        "glyphRangeForCharacterRange:actualCharacterRange:",
        .{ range, @as(?*cocoa.Range, null) },
    );
}

/// The rectangle around a range of a view's text, in the coordinates of the view.
fn text_rect(view: Id, range: cocoa.Range) cocoa.Rect {
    const manager = objc.send(Id, view, "layoutManager", .{});
    const container = objc.send(Id, view, "textContainer", .{});
    const origin = objc.send(cocoa.Point, view, "textContainerOrigin", .{});
    var rect = objc.send(cocoa.Rect, manager, "boundingRectForGlyphRange:inTextContainer:", .{
        glyphs_of(manager, range),
        container,
    });
    rect.origin.x += origin.x;
    rect.origin.y += origin.y;
    return rect;
}

fn client_view(
    client: Id,
    _: Selector,
    location: usize,
    range: ?*cocoa.Range,
) callconv(.c) Id {
    const part = client_search(client).part_at(location);
    if (range) |out| out.* = part.range;
    return part.view;
}

fn client_rects(client: Id, _: Selector, range: cocoa.Range) callconv(.c) Id {
    const search = client_search(client);
    const part = search.part_at(range.location);
    const local = part.local(range);
    const manager = objc.send(Id, part.view, "layoutManager", .{});
    const container = objc.send(Id, part.view, "textContainer", .{});
    const origin = objc.send(cocoa.Point, part.view, "textContainerOrigin", .{});
    var count: usize = 0;
    const not_found: cocoa.Range = .{ .location = std.math.maxInt(isize), .length = 0 };
    const rects = objc.send(
        ?[*]const cocoa.Rect,
        manager,
        "rectArrayForCharacterRange:withinSelectedCharacterRange:inTextContainer:rectCount:",
        .{ local, not_found, container, &count },
    );
    const values = objc.new("NSMutableArray");
    const visible = objc.send(cocoa.Rect, part.view, "visibleRect", .{});
    for (0..count) |index| {
        var rect = rects.?[index];
        rect.origin.x += origin.x;
        rect.origin.y += origin.y;
        // The mark of a cell that is scrolled out of sight would be beside the table.
        if (part.view != search.text_view) rect = cocoa.NSIntersectionRect(rect, visible);
        if (rect.size.height == 0) continue;
        objc.send(void, values, "addObject:", .{
            objc.send(Id, objc.class("NSValue"), "valueWithRect:", .{rect}),
        });
    }
    return values;
}

/// Draws a match in the yellow box that marks it. Black is readable there in every appearance.
fn client_draw(client: Id, _: Selector, range: cocoa.Range, view: Id) callconv(.c) void {
    const local = client_search(client).part_at(range.location).local(range);
    const manager = objc.send(Id, view, "layoutManager", .{});
    const key = cocoa.NSForegroundColorAttributeName;
    objc.send(void, manager, "addTemporaryAttribute:value:forCharacterRange:", .{
        key,
        objc.send(Id, objc.class("NSColor"), "blackColor", .{}),
        local,
    });
    defer objc.send(void, manager, "removeTemporaryAttribute:forCharacterRange:", .{ key, local });
    objc.send(void, manager, "drawGlyphsForGlyphRange:atPoint:", .{
        glyphs_of(manager, local),
        objc.send(cocoa.Point, view, "textContainerOrigin", .{}),
    });
}

/// Only matches in this range are marked while the user types. The finder marks nothing after a
/// range without a match, so there is only one.
fn client_visible(client: Id, _: Selector) callconv(.c) Id {
    const search = client_search(client);
    const shown = visible_range(search.text_view);
    const end = search.location_of(search.text_view, shown.location + shown.length);
    var index = search.location_of(search.text_view, shown.location);
    var range: cocoa.Range = .{ .location = index, .length = 0 };
    while (index < end) {
        const part = search.part_at(index);
        index = part.range.location + part.range.length;
        const visible = if (part.view == search.text_view) shown else visible_range(part.view);
        const first = @max(visible.location, part.start);
        const last = @min(visible.location + visible.length, part.start + part.range.length);
        if (first >= last) continue;
        const offset = part.range.location - part.start;
        if (range.length == 0) range.location = offset + first;
        range.length = offset + last - range.location;
    }
    return cocoa.array(&.{range_value(range)});
}

/// The characters of a view that are not scrolled out of sight.
fn visible_range(view: Id) cocoa.Range {
    const manager = objc.send(Id, view, "layoutManager", .{});
    const container = objc.send(Id, view, "textContainer", .{});
    const origin = objc.send(cocoa.Point, view, "textContainerOrigin", .{});
    var rect = objc.send(cocoa.Rect, view, "visibleRect", .{});
    rect.origin.x -= origin.x;
    rect.origin.y -= origin.y;
    const glyphs = objc.send(cocoa.Range, manager, "glyphRangeForBoundingRect:inTextContainer:", .{
        rect,
        container,
    });
    return objc.send(
        cocoa.Range,
        manager,
        "characterRangeForGlyphRange:actualGlyphRange:",
        .{ glyphs, @as(?*cocoa.Range, null) },
    );
}

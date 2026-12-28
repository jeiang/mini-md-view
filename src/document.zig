//! Documents: a fixed pool of open files, each with its own window.
//!
//! A document window is a split view. The sidebar lists the headings, and the content pane is
//! one read-only text view. The window uses the standard toolbar and sidebar, which is all that
//! the system needs to give it the current macOS design, such as Liquid Glass.
//!
//! All memory is static. The pool bounds how many documents can be open, and the parser and
//! diagram workspaces are shared, because documents are loaded one at a time on the main thread.

const std = @import("std");
const assert = std.debug.assert;
const objc = @import("objc.zig");
const cocoa = @import("cocoa.zig");
const markdown = @import("markdown.zig");
const render = @import("render.zig");
const remote = @import("remote.zig");
const history = @import("history.zig");
const find_module = @import("find.zig");
const text_system = @import("text_system.zig");
const Id = objc.Id;

pub const documents_max = 8;
const scratch_size = 8 * 1024 * 1024;
const zoom_min = 0.6;
const zoom_max = 3.0;
const zoom_step = 1.1;
const inset_min = 28;
/// Width of the text column at zoom 1. Text lines longer than this are hard to read.
const column_width_readable = 720;
/// A resize wraps the text at every step only when that takes less than this.
const wrap_seconds_max = 0.04;
/// Space between the top of the visible area and a heading that the outline scrolled to.
const heading_margin = 16;

pub const Document = struct {
    open: bool,
    /// The files that the window showed. The current entry is the file that it shows.
    history: history.History,
    window: Id,
    scroll_view: Id,
    text_view: Id,
    /// Owns the text system: the layout manager, the container, and through them the text.
    text_storage: Id,
    search: find_module.Search,
    outline_view: Id,
    /// Modification time of the file when it was last loaded, in seconds.
    modified: f64,
    /// Smallest heading level in the document, which the outline shows without indentation.
    heading_level_min: u8,
    word_count: u32,
    /// The bytes of the last successful load. A zoom step renders them again.
    source_buffer: [markdown.source_size_max]u8,
    source_length: u32,
    /// Watches the directory of the file. Null when no stream could be started.
    stream: ?cocoa.EventStream,
    /// Why the last reload failed. The subtitle says it in place of the word count, until a
    /// load succeeds.
    notice: ?LoadError,
    /// The outline row that a click selected. It stays selected while the scroll position that
    /// the click gave stays, even when the heading cannot reach the top of the visible area.
    heading_clicked: ?u32,
    heading_clicked_scroll: f64,
    /// The place that the text was last put back to. It stays the place while the scroll position
    /// that this gave stays: the start of the line at the top moves up each time the text wraps.
    place_shown: ?history.Place,
    place_shown_scroll: f64,
    /// The outline selection changes because of scrolling, not because of the user.
    outline_selecting: bool,
    /// The last render had another zoom or width of the text column, so another one is due.
    stale: bool,
    /// The last render left out remote images, which were not fetched or not approved.
    remote_missing: bool,
    /// NSMutableDictionary with the local images that the last render loaded.
    images: Id,
    /// Width of the text column that the last render fitted tables and images to.
    column_width: f64,
    /// The last layout of the text down to the reading place took more than `wrap_seconds_max`.
    layout_slow: bool,
    content: render.Content,

    pub fn path(document: *const Document) []const u8 {
        assert(document.open);
        return document.history.current_path();
    }
};

pub const OpenError = error{
    /// Every slot of the document pool is in use.
    TooManyDocuments,
    PathTooLong,
} || LoadError;

pub const LoadError = error{
    Unreadable,
    TooLarge,
    /// The file is not valid UTF-8.
    NotText,
};

pub var documents: [documents_max]Document = undefined;
var parse_storage: markdown.Storage = undefined;
var scratch: [scratch_size]u8 align(16) = undefined;
/// The zoom of every window. It is saved in the user defaults.
var zoom_level: f64 = 1;
const zoom_key = "Zoom";
/// The text of every window is as wide as its pane. It is saved in the user defaults.
pub var full_width = false;
const full_width_key = "FullWidth";

pub fn init() void {
    for (&documents) |*document| {
        document.open = false;
        document.stale = false;
    }
    const saved = objc.send(f64, defaults(), "doubleForKey:", .{cocoa.string(zoom_key)});
    if (saved >= zoom_min and saved <= zoom_max) zoom_level = saved;
    full_width = objc.send(bool, defaults(), "boolForKey:", .{cocoa.string(full_width_key)});
    remote.init();
}

fn application() Id {
    return objc.send(Id, objc.class("NSApplication"), "sharedApplication", .{});
}

fn defaults() Id {
    return objc.send(Id, objc.class("NSUserDefaults"), "standardUserDefaults", .{});
}

pub fn open_count() u32 {
    var count: u32 = 0;
    for (&documents) |*document| count += @intFromBool(document.open);
    return count;
}

const Field = enum { window, scroll_view, text_view, outline_view };

/// Finds the open document that owns the given AppKit object.
pub fn find(comptime field: Field, object: ?Id) ?*Document {
    const wanted = object orelse return null;
    for (&documents) |*document| {
        if (document.open and @field(document, @tagName(field)) == wanted) return document;
    }
    return null;
}

/// The document of the window that has the user's focus.
pub fn current() ?*Document {
    const app = objc.send(Id, objc.class("NSApplication"), "sharedApplication", .{});
    const window = objc.send(?Id, app, "keyWindow", .{}) orelse
        objc.send(?Id, app, "mainWindow", .{});
    return find(.window, window);
}

/// Opens the file in a new window, or brings its window to the front when it is already open.
pub fn open(file_path: []const u8, controller: Id) OpenError!void {
    const document = find_path(file_path) orelse try window_open(file_path, "", controller);
    objc.send(void, document.window, "makeKeyAndOrderFront:", .{@as(?Id, null)});
    session_store();
}

fn find_path(file_path: []const u8) ?*Document {
    for (&documents) |*document| {
        if (document.open and std.mem.eql(u8, document.path(), file_path)) return document;
    }
    return null;
}

/// Makes a window that shows the file. An empty `frame` lets the window find its place. The caller
/// puts it on the screen.
fn window_open(file_path: []const u8, frame: []const u8, controller: Id) OpenError!*Document {
    assert(file_path.len > 0);
    if (file_path.len > history.path_size_max) return error.PathTooLong;
    const document = for (&documents) |*candidate| {
        if (!candidate.open) break candidate;
    } else return error.TooManyDocuments;

    document.history.reset();
    document.history.push(file_path);
    document.content.reset();
    document.stream = null;
    document.notice = null;
    document.outline_selecting = false;
    document.heading_clicked = null;
    document.remote_missing = false;
    document.layout_slow = false;
    document.images = objc.retain(objc.new("NSMutableDictionary"));
    window_create(document, controller);
    if (frame.len > 0) {
        objc.send(void, document.window, "setFrameFromString:", .{cocoa.string(frame)});
    }
    document.open = true;
    document.modified = file_read(document, cocoa.string(file_path)) catch |err| {
        objc.send(void, document.window, "close", .{});
        assert(!document.open);
        return err;
    };
    path_shown(document);
    outline_follow(document);
    return document;
}

/// Shows another file in the window and adds it to the history. Then scrolls to the heading that
/// `fragment` names, if any. On error, the window is unchanged.
pub fn navigate(document: *Document, file_path: []const u8, fragment: []const u8) OpenError!void {
    assert(document.open);
    assert(file_path.len > 0);
    if (file_path.len > history.path_size_max) return error.PathTooLong;
    const modified = try file_read(document, cocoa.string(file_path));
    document.modified = modified;
    document.history.current().place = place_get(document);
    document.history.push(file_path);
    path_shown(document);
    const insets = objc.send(cocoa.EdgeInsets, document.scroll_view, "contentInsets", .{});
    layout_through(document, 0);
    scroll_set(document, -insets.top);
    if (fragment.len > 0) _ = anchor_show(document, fragment);
    session_store();
}

/// Goes one step back or forward in the history, to the place in the text that the window left.
/// On error, the window is unchanged.
pub fn history_go(document: *Document, direction: history.Direction) LoadError!void {
    assert(document.open);
    const target = document.history.peek(direction) orelse return;
    const place = place_get(document);
    const same_file = std.mem.eql(u8, target.path(), document.path());
    if (!same_file) document.modified = try file_read(document, cocoa.string(target.path()));
    document.history.current().place = place;
    document.history.move(direction);
    if (!same_file) path_shown(document);
    place_show(document, target.place);
    session_store();
}

/// The path of the history entry one step in the direction, or null when there is none.
pub fn history_peek(document: *Document, direction: history.Direction) ?[]const u8 {
    assert(document.open);
    const entry = document.history.peek(direction) orelse return null;
    return entry.path();
}

/// Scrolls to the heading that a `#fragment` link names, and adds the new position to the
/// history.
pub fn fragment_follow(document: *Document, fragment: []const u8) void {
    assert(document.open);
    const place = place_get(document);
    if (!anchor_show(document, fragment)) return;
    document.history.current().place = place;
    document.history.push(document.path());
}

/// Shows the file of the current history entry from the kept bytes, and makes the watcher and the
/// recent documents follow it. The caller scrolls, and stores the session once the window is on the
/// screen: that lays out text, which would leave a new window scrolled below the top.
fn path_shown(document: *Document) void {
    show(document);
    watch_start(document);
    recent_note(document);
}

/// The document whose window has the toolbar.
pub fn find_toolbar(toolbar: ?Id) ?*Document {
    const wanted = toolbar orelse return null;
    for (&documents) |*document| {
        if (!document.open) continue;
        if (objc.send(?Id, document.window, "toolbar", .{}) == wanted) return document;
    }
    return null;
}

/// Adds the file to File > Open Recent.
fn recent_note(document: *const Document) void {
    const url = objc.send(Id, objc.class("NSURL"), "fileURLWithPath:", .{
        cocoa.string(document.path()),
    });
    const class = objc.class("NSDocumentController");
    const controller = objc.send(Id, class, "sharedDocumentController", .{});
    objc.send(void, controller, "noteNewRecentDocumentURL:", .{url});
}

/// The paths of the open documents, from front to back.
const paths_key = "OpenDocuments";
/// What `window_entry` returns for each of these paths.
const windows_key = "OpenWindows";

/// NSMutableArray of the stored paths that still get a window.
var reopening: ?Id = null;

/// Saves the open documents, which the next launch opens again.
pub fn session_store() void {
    // Until all windows of the last session are there, the stored ones are the right ones.
    if (reopening != null) return;
    const paths = objc.new("NSMutableArray");
    const windows = objc.new("NSMutableDictionary");
    var buffer: [documents_max]*Document = undefined;
    for (documents_ordered(&buffer)) |document| {
        const file_path = cocoa.string(document.path());
        // Of two windows that show the same file, the front one comes back.
        if (objc.send(?Id, windows, "objectForKey:", .{file_path}) != null) continue;
        objc.send(void, paths, "addObject:", .{file_path});
        objc.send(void, windows, "setObject:forKey:", .{ window_entry(document), file_path });
    }
    objc.send(void, defaults(), "setObject:forKey:", .{ paths, cocoa.string(paths_key) });
    objc.send(void, defaults(), "setObject:forKey:", .{ windows, cocoa.string(windows_key) });
}

/// The place in the text, and the frame of the window as AppKit writes it.
fn window_entry(document: *Document) Id {
    const place = place_get(document);
    const frame = objc.send(Id, document.window, "stringWithSavedFrame", .{});
    var buffer: [512]u8 = undefined;
    const entry = std.fmt.bufPrint(&buffer, "{?d} {d} {d:.1} {s}", .{
        place.heading,
        place.distance,
        place.offset,
        cocoa.string_bytes(frame),
    }) catch "";
    return cocoa.string(entry);
}

/// Opens the documents that were open when the app quit. Files that cannot be opened any more
/// are skipped without an alert.
pub fn reopen() void {
    const key = cocoa.string(paths_key);
    const stored = objc.send(?Id, defaults(), "stringArrayForKey:", .{key}) orelse return;
    reopening = objc.send(Id, stored, "mutableCopy", .{});
    work_step();
}

/// Opens the next stored document that can be opened, behind the other windows.
fn reopen_next(paths: Id, controller: Id) void {
    const windows = objc.send(?Id, defaults(), "dictionaryForKey:", .{cocoa.string(windows_key)});
    while (objc.send(usize, paths, "count", .{}) > 0) {
        const first = objc.autorelease(objc.retain(objc.send(Id, paths, "firstObject", .{})));
        objc.send(void, paths, "removeObjectAtIndex:", .{@as(usize, 0)});
        const file_path = cocoa.string_bytes(first);
        if (file_path.len == 0 or find_path(file_path) != null) continue;
        var buffer: [documents_max]*Document = undefined;
        const opened = documents_ordered(&buffer);
        const stored = if (windows) |all| objc.send(?Id, all, "objectForKey:", .{first}) else null;
        const entry = if (stored) |found| cocoa.string_bytes(found) else "";
        var parts = std.mem.splitScalar(u8, entry, ' ');
        const place: history.Place = .{
            .heading = std.fmt.parseInt(u32, parts.first(), 10) catch null,
            .distance = std.fmt.parseInt(u32, parts.next() orelse "", 10) catch 0,
            .offset = std.fmt.parseFloat(f64, parts.next() orelse "") catch 0,
        };
        const document = window_open(file_path, parts.rest(), controller) catch continue;
        if (entry.len > 0) place_show(document, place);
        if (opened.len == 0) {
            return objc.send(void, document.window, "makeKeyAndOrderFront:", .{@as(?Id, null)});
        }
        return window_show_behind(document.window, opened[opened.len - 1].window);
    }
    objc.release(paths);
    reopening = null;
    session_store();
}

/// Puts a new window on the screen, behind the window `front`.
fn window_show_behind(window: Id, front: Id) void {
    const ordered_above: isize = 1;
    const ordered_below: isize = -1;
    // When the user prefers tabs, AppKit makes one only of a window that opens in front.
    const preference_always: isize = 1;
    const preference = objc.send(isize, objc.class("NSWindow"), "userTabbingPreference", .{});
    if (preference == preference_always) {
        objc.send(void, front, "addTabbedWindow:ordered:", .{ window, ordered_above });
    } else {
        const number = objc.send(isize, front, "windowNumber", .{});
        objc.send(void, window, "orderWindow:relativeTo:", .{ ordered_below, number });
    }
}

/// Does one piece of the work that concerns several windows: renders a stale document again, or
/// opens one of the last session. The window in front comes first. Before the next piece, the
/// event loop draws the window and handles what the user does.
pub fn work_step() void {
    const pool = objc.Pool.push();
    defer pool.pop();
    const controller = objc.send(Id, application(), "delegate", .{});
    if (stale_first()) |document| {
        rerender(document);
    } else if (reopening) |paths| {
        reopen_next(paths, controller);
    }
    if (stale_first() == null and reopening == null) return;
    const selector = objc.selector("documentsContinue:");
    const none: ?Id = null;
    objc.send(
        void,
        objc.class("NSObject"),
        "cancelPreviousPerformRequestsWithTarget:selector:object:",
        .{ controller, selector, none },
    );
    objc.send(void, controller, "performSelector:withObject:afterDelay:", .{
        selector,
        none,
        @as(f64, 0),
    });
}

fn stale_first() ?*Document {
    var buffer: [documents_max]*Document = undefined;
    for (documents_ordered(&buffer)) |document| {
        if (document.stale) return document;
    }
    return null;
}

/// The open documents from front to back. Those whose windows are not on the screen come last.
fn documents_ordered(buffer: *[documents_max]*Document) []*Document {
    const windows = objc.send(Id, application(), "orderedWindows", .{});
    var count: usize = 0;
    for (0..objc.send(usize, windows, "count", .{})) |index| {
        const window = objc.send(Id, windows, "objectAtIndex:", .{index});
        buffer[count] = find(.window, window) orelse continue;
        count += 1;
    }
    for (&documents) |*document| {
        if (!document.open) continue;
        if (std.mem.indexOfScalar(*Document, buffer[0..count], document) != null) continue;
        buffer[count] = document;
        count += 1;
    }
    return buffer[0..count];
}

/// Releases the document's objects. The controller calls this when the window closes.
pub fn close(document: *Document) void {
    assert(document.open);
    document.open = false;
    document.stale = false;
    watch_stop(document);
    const center = objc.send(Id, objc.class("NSNotificationCenter"), "defaultCenter", .{});
    const controller = objc.send(?Id, document.window, "delegate", .{});
    if (controller) |observer| {
        objc.send(void, center, "removeObserver:name:object:", .{
            observer,
            cocoa.NSViewFrameDidChangeNotification,
            document.scroll_view,
        });
        objc.send(void, center, "removeObserver:name:object:", .{
            observer,
            cocoa.NSViewBoundsDidChangeNotification,
            objc.send(Id, document.scroll_view, "contentView", .{}),
        });
    }
    objc.send(void, document.window, "setDelegate:", .{@as(?Id, null)});
    objc.send(void, document.outline_view, "setDelegate:", .{@as(?Id, null)});
    objc.send(void, document.outline_view, "setDataSource:", .{@as(?Id, null)});
    objc.send(void, document.text_view, "setDelegate:", .{@as(?Id, null)});
    document.search.deinit();
    // Diagram attachments point into the document's content. Drop them before the slot is reused.
    const empty = objc.new("NSAttributedString");
    objc.send(void, document.text_storage, "setAttributedString:", .{empty});
    objc.release(document.outline_view);
    objc.release(document.text_view);
    objc.release(document.scroll_view);
    objc.release(document.text_storage);
    objc.release(document.images);
    _ = objc.autorelease(document.window);
}

/// Reloads the document when its file changed on disk. When the new file cannot be shown, the
/// old content stays and the subtitle gives the reason. A notice is checked again on every
/// change in the directory, so that it goes away once an editor's save completes.
fn refresh(document: *Document) void {
    assert(document.open);
    const modified = cocoa.file_modified(cocoa.string(document.path()));
    if (modified == document.modified and document.notice == null) return;
    reload(document) catch |err| {
        document.notice = err;
        title_update(document);
    };
}

/// Watches the directory of the file rather than the file itself: editors often save by
/// writing a new file and renaming it over the old one, which a watch on the file would lose.
fn watch_start(document: *Document) void {
    assert(document.open);
    watch_stop(document);
    const file_path = cocoa.string(document.path());
    const resolved = objc.send(Id, file_path, "stringByResolvingSymlinksInPath", .{});
    const directory = objc.send(Id, resolved, "stringByDeletingLastPathComponent", .{});
    const latency_seconds = 0.15;
    const stream = cocoa.FSEventStreamCreate(
        null,
        &watch_changed,
        &.{ .info = document },
        cocoa.array(&.{directory}),
        cocoa.event_id_since_now,
        latency_seconds,
        cocoa.event_stream_flag_file_events,
    ) orelse return;
    cocoa.FSEventStreamSetDispatchQueue(stream, &cocoa._dispatch_main_q);
    if (!cocoa.FSEventStreamStart(stream)) {
        cocoa.FSEventStreamInvalidate(stream);
        cocoa.FSEventStreamRelease(stream);
        return;
    }
    document.stream = stream;
}

fn watch_stop(document: *Document) void {
    const stream = document.stream orelse return;
    cocoa.FSEventStreamStop(stream);
    cocoa.FSEventStreamInvalidate(stream);
    cocoa.FSEventStreamRelease(stream);
    document.stream = null;
}

fn watch_changed(
    stream: cocoa.EventStream,
    info: ?*anyopaque,
    _: usize,
    _: *anyopaque,
    _: [*]const u32,
    _: [*]const u64,
) callconv(.c) void {
    const document: *Document = @ptrCast(@alignCast(info.?));
    // A callback can be queued just before its stream stops.
    if (!document.open or document.stream != stream) return;
    refresh(document);
}

/// Reads the file again and shows it at the same scroll position. On error, the view is
/// unchanged.
pub fn reload(document: *Document) LoadError!void {
    assert(document.open);
    document.modified = try file_read(document, cocoa.string(document.path()));
    const scroll = scroll_get(document);
    const location = location_top(document);
    show_again(document);
    layout_through(document, location);
    scroll_set(document, scroll);
}

/// Renders the kept bytes again, for example after a zoom step. The text at the top of the
/// visible area stays where it is.
pub fn rerender(document: *Document) void {
    assert(document.open);
    const place = place_get(document);
    show_again(document);
    place_show(document, place);
}

/// Shows the kept bytes of the same file. The selected text stays selected when it is still there.
fn show_again(document: *Document) void {
    const search = &document.search;
    const range = objc.send(cocoa.Range, search.selected_view, "selectedRange", .{});
    if (range.length == 0) return show(document);
    const selected = search.selection_get();
    const text = objc.send(Id, search.string_get(), "substringWithRange:", .{selected});
    const heading = heading_above(document, search.document_location(selected.location));
    const view = document.text_view;
    const distance = selected.location -
        search.location_of(view, heading_location(document, heading));
    const focused = objc.send(?Id, document.window, "firstResponder", .{}) == search.selected_view;
    show(document);
    const start = search.location_of(view, heading_location(document, heading));
    const near = text_near(search.string_get(), text, start + distance) orelse return;
    search.selection_set(near);
    if (!focused or search.selected_view == view) return;
    // Only a view in the window can get the keyboard focus.
    layout_through(document, search.document_location(near.location));
    text_system.tables_place(objc.send(Id, view, "layoutManager", .{}));
    text_system.focus_set(search.selected_view);
}

/// The occurrence of a text in a string that starts closest to a position.
fn text_near(string: Id, text: Id, wanted: usize) ?cocoa.Range {
    const search_literal: usize = 2;
    const search_backwards: usize = 4;
    const length = objc.send(usize, string, "length", .{});
    const location = @min(length, wanted);
    const size = objc.send(usize, text, "length", .{});
    const after = objc.send(cocoa.Range, string, "rangeOfString:options:range:", .{
        text,
        search_literal,
        cocoa.Range{ .location = location, .length = length - location },
    });
    if (after.length > 0 and after.location == location) return after;
    const before = objc.send(cocoa.Range, string, "rangeOfString:options:range:", .{
        text,
        search_literal | search_backwards,
        cocoa.Range{ .location = 0, .length = @min(length, location + size) },
    });
    if (before.length == 0) return if (after.length == 0) null else after;
    if (after.length == 0) return before;
    return if (after.location - location < location - before.location) after else before;
}

/// Shows the images that arrived, in every document that waits for remote images.
pub fn remote_arrived() void {
    for (&documents) |*document| {
        if (document.open and document.remote_missing) rerender(document);
    }
}

/// Asks again about the remote images of the document that the user declined or that failed.
pub fn remote_retry(document: *Document) void {
    assert(document.open);
    remote.retry();
    rerender(document);
}

pub const ZoomChange = enum { in, out, reset };

/// Changes the zoom of every window and saves it.
pub fn zoom(change: ZoomChange) void {
    const zoom_new = switch (change) {
        .in => @min(zoom_max, zoom_level * zoom_step),
        .out => @max(zoom_min, zoom_level / zoom_step),
        .reset => 1,
    };
    if (zoom_new == zoom_level) return;
    zoom_level = zoom_new;
    objc.send(void, defaults(), "setDouble:forKey:", .{ zoom_level, cocoa.string(zoom_key) });
    for (&documents) |*document| document.stale = document.open;
    work_step();
}

/// Switches every window between lines of readable length and the full width of its pane, and
/// saves the choice.
pub fn full_width_toggle() void {
    full_width = !full_width;
    objc.send(void, defaults(), "setBool:forKey:", .{ full_width, cocoa.string(full_width_key) });
    for (&documents) |*document| {
        if (!document.open or document.column_width == column_width(document)) continue;
        document.stale = true;
    }
    work_step();
}

/// Renders the document again when its text column has another width than the one that the text is
/// laid out in, or that tables and images were fitted to.
pub fn column_update(document: *Document) void {
    assert(document.open);
    const width = column_width(document);
    if (width != column_laid(document) or width != document.column_width) rerender(document);
}

/// Reads the file into the kept bytes of the document and returns its modification time. On
/// error, the kept bytes are unchanged.
fn file_read(document: *Document, file_path: Id) LoadError!f64 {
    assert(document.open);
    const modified = cocoa.file_modified(file_path) orelse return error.Unreadable;
    const data = objc.send(
        ?Id,
        objc.class("NSData"),
        "dataWithContentsOfFile:",
        .{file_path},
    ) orelse {
        return error.Unreadable;
    };
    const size = objc.send(usize, data, "length", .{});
    if (size > markdown.source_size_max) return error.TooLarge;
    var source: []const u8 = "";
    if (size > 0) source = objc.send([*]const u8, data, "bytes", .{})[0..size];
    if (std.mem.startsWith(u8, source, "\xEF\xBB\xBF")) source = source[3..];
    if (!std.unicode.utf8ValidateSlice(source)) return error.NotText;
    @memcpy(document.source_buffer[0..source.len], source);
    document.source_length = @intCast(source.len);
    document.notice = null;
    return modified;
}

/// Parses and renders the kept bytes and shows the result. The caller scrolls, because the text
/// view loses its scroll position with the old text.
fn show(document: *Document) void {
    assert(document.open);
    assert(document.source_length <= markdown.source_size_max);
    document.column_width = column_width(document);
    const file_path = cocoa.string(document.path());
    document.search.text_change();
    // The old attributed string points into `content`, so it goes away before the rebuild.
    const empty = objc.new("NSAttributedString");
    objc.send(void, document.text_storage, "setAttributedString:", .{empty});
    text_system.tables_remove(document.text_view);
    // Text that is already there would be laid out again for the new width.
    column_set(document);
    const parsed = markdown.parse(
        &parse_storage,
        document.source_buffer[0..document.source_length],
    );
    const remote_missing = objc.new("NSMutableArray");
    const images = objc.new("NSMutableDictionary");
    const attributed = render.build(parsed.events, &document.content, .{
        .zoom = zoom_level,
        .column_width = document.column_width,
        .tables_scroll = true,
        .directory = objc.send(Id, file_path, "stringByDeletingLastPathComponent", .{}),
        .scratch = &scratch,
        .truncated = parsed.truncated,
        .remote_missing = remote_missing,
        .images = .{ .last = document.images, .used = images },
    });
    objc.send(void, document.images, "setDictionary:", .{images});
    // The outline can ask for a row while the text view takes the new text.
    document.heading_level_min = 6;
    for (document.content.headings_slice()) |heading| {
        document.heading_level_min = @min(document.heading_level_min, heading.level);
    }
    objc.send(void, document.text_storage, "setAttributedString:", .{attributed});
    document.word_count = parsed.word_count;
    document.remote_missing = objc.send(usize, remote_missing, "count", .{}) > 0;
    if (document.remote_missing) {
        remote.request(remote_missing, objc.send(Id, file_path, "lastPathComponent", .{}));
    }
    objc.send(void, document.outline_view, "reloadData", .{});
    title_update(document);
    document.heading_clicked = null;
    document.place_shown = null;
    document.stale = false;
}

/// What the diagrams on the pages point to, because the window still shows its own content.
var print_content: render.Content = undefined;

/// Prints the document in the layout of the normal view, scaled to the width of the page. The
/// size of the window, the zoom and the full width do not change the pages.
pub fn print(document: *Document) void {
    assert(document.open);
    const file_path = cocoa.string(document.path());
    const parsed = markdown.parse(
        &parse_storage,
        document.source_buffer[0..document.source_length],
    );
    const attributed = render.build(parsed.events, &print_content, .{
        .zoom = 1,
        .column_width = column_width_readable,
        .tables_scroll = false,
        .directory = objc.send(Id, file_path, "stringByDeletingLastPathComponent", .{}),
        .scratch = &scratch,
        .truncated = parsed.truncated,
        .remote_missing = objc.new("NSMutableArray"),
        .images = .{ .last = document.images, .used = objc.new("NSMutableDictionary") },
    });
    const text_view = text_system.page_view_new(attributed, column_width_readable);

    const class = objc.class("NSPrintOperation");
    const operation = objc.send(Id, class, "printOperationWithView:", .{text_view});
    const pagination_fit: usize = 1;
    objc.send(void, objc.send(Id, operation, "printInfo", .{}), "setHorizontalPagination:", .{
        pagination_fit,
    });
    objc.send(void, operation, "setJobTitle:", .{
        objc.send(Id, file_path, "lastPathComponent", .{}),
    });
    _ = objc.send(bool, operation, "runOperation", .{});
}

fn scroll_get(document: *const Document) f64 {
    const clip_view = objc.send(Id, document.scroll_view, "contentView", .{});
    return objc.send(cocoa.Rect, clip_view, "bounds", .{}).origin.y;
}

/// Scrolls to a vertical origin of the visible area. This needs all of the text laid out when
/// `layout_through` has not covered the place.
fn scroll_set(document: *Document, y: f64) void {
    const layout_manager = objc.send(Id, document.text_view, "layoutManager", .{});
    const container = objc.send(Id, document.text_view, "textContainer", .{});
    const origin = objc.send(cocoa.Point, document.text_view, "textContainerOrigin", .{});
    const laid = objc.send(cocoa.Rect, layout_manager, "usedRectForTextContainer:", .{container});
    const pane = objc.send(cocoa.Size, document.scroll_view, "contentSize", .{});
    // The text view ends where the layout ends, and it does not scroll past its end.
    if (origin.y + laid.size.height < y + pane.height) {
        objc.send(void, layout_manager, "ensureLayoutForTextContainer:", .{container});
    }
    // The layout manager does this after a pass that ends later than this frame.
    text_system.tables_place(layout_manager);
    objc.send(void, document.text_view, "scrollPoint:", .{cocoa.Point{ .x = 0, .y = y }});
    outline_follow(document);
}

/// Lays out the text from the start to a window below a string position, in one pass, so that
/// the window can scroll there. The rest of the text follows in the background.
fn layout_through(document: *const Document, location: usize) void {
    const layout_manager = objc.send(Id, document.text_view, "layoutManager", .{});
    const pane = objc.send(cocoa.Size, document.scroll_view, "contentSize", .{});
    // Text takes at least this many square points per character, apart from odd cases.
    const character_area = 80 * zoom_level * zoom_level;
    const window: usize = @intFromFloat(@max(0, pane.width * pane.height / character_area));
    const length = objc.send(usize, document.text_storage, "length", .{});
    const end = text_system.table_end(document.text_storage, @min(length, location + window));
    if (end + window >= length) {
        // A second pass for the last few lines would lay out a table before them once more. The
        // whole container also drops what AppKit remembers of lines in the old width.
        const container = objc.send(Id, document.text_view, "textContainer", .{});
        objc.send(void, layout_manager, "ensureLayoutForTextContainer:", .{container});
    } else {
        objc.send(void, layout_manager, "ensureLayoutForCharacterRange:", .{
            cocoa.Range{ .location = 0, .length = end },
        });
    }
}

fn place_get(document: *Document) history.Place {
    if (document.place_shown) |place| {
        if (scroll_get(document) == document.place_shown_scroll) return place;
    }
    const heading = heading_top(document);
    const location = location_top(document);
    var y = location_y(document.text_view, location);
    var distance: usize = 0;
    var start = heading_location(document, heading);
    while (text_system.table_find(document.text_storage, start, location + 1)) |table| {
        const table_view = table.text_view();
        distance += table.range.location - start;
        start = table.range.location + table.range.length;
        if (start > location) {
            const row = location_at(table_view, visible_top(document) - y);
            y += location_y(table_view, row);
            distance += row;
            start = location;
            break;
        }
        distance += text_length(table_view);
    }
    return .{
        .heading = heading,
        .distance = distance + location - start,
        .offset = scroll_get(document) - y,
    };
}

/// Scrolls so that the place is at the top of the visible area again. The text can be another
/// one by now: past its end, the place is the end.
fn place_show(document: *Document, place: history.Place) void {
    var location = heading_location(document, place.heading);
    var distance = place.distance;
    var row_y: f64 = 0;
    while (text_system.table_find(
        document.text_storage,
        location,
        location + distance + 1,
    )) |table| {
        const table_view = table.text_view();
        distance -= table.range.location - location;
        location = table.range.location;
        if (distance < text_length(table_view)) {
            row_y = location_y(table_view, distance);
            distance = 0;
            break;
        }
        distance -= text_length(table_view);
        location += table.range.length;
    }
    location = @min(location + distance, text_length(document.text_view));
    const start = uptime();
    layout_through(document, location);
    document.layout_slow = uptime() - start > wrap_seconds_max;
    scroll_set(document, place.offset + location_y(document.text_view, location) + row_y);
    document.place_shown = place;
    document.place_shown_scroll = scroll_get(document);
}

fn text_length(text_view: Id) usize {
    return objc.send(usize, objc.send(Id, text_view, "string", .{}), "length", .{});
}

/// In seconds.
fn uptime() f64 {
    const process = objc.send(Id, objc.class("NSProcessInfo"), "processInfo", .{});
    return objc.send(f64, process, "systemUptime", .{});
}

fn title_update(document: *Document) void {
    const window = document.window;
    const file_path = cocoa.string(document.path());
    objc.send(void, window, "setTitle:", .{objc.send(Id, file_path, "lastPathComponent", .{})});
    const url = objc.send(Id, objc.class("NSURL"), "fileURLWithPath:", .{file_path});
    objc.send(void, window, "setRepresentedURL:", .{url});
    var buffer: [128]u8 = undefined;
    const subtitle = if (document.notice) |err|
        std.fmt.bufPrint(&buffer, "Not reloaded: {s}", .{switch (err) {
            error.Unreadable => "the file does not exist or cannot be read",
            error.TooLarge => "the file is larger than 4 MB",
            error.NotText => "the file is not UTF-8 text",
        }}) catch unreachable
    else subtitle: {
        const words_per_minute = 230;
        const word_count = document.word_count;
        const minutes = @max(1, (word_count + words_per_minute / 2) / words_per_minute);
        break :subtitle std.fmt.bufPrint(
            &buffer,
            "{d} words · {d} min read",
            .{ word_count, minutes },
        ) catch unreachable;
    };
    objc.send(void, window, "setSubtitle:", .{cocoa.string(subtitle)});
}

/// Width of the room for the text and its margins. It leaves out a scroll bar that takes room
/// even while that is hidden, so that the text does not wrap again when the scroll bar appears.
fn pane_width(document: *const Document) f64 {
    const frame = objc.send(cocoa.Rect, document.scroll_view, "frame", .{});
    return frame.size.width - text_system.scroller_room();
}

/// Width that the text column has now: a readable line, or all of the pane in full width and when
/// the pane has no room for such a line.
fn column_width(document: *const Document) f64 {
    // A window that is set below its minimum size can have a pane without room for the margins.
    const room = @max(1, pane_width(document) - 2 * inset_min);
    return if (full_width) room else @min(room, column_width_readable * zoom_level);
}

/// Width of the text column that the text is laid out in.
fn column_laid(document: *const Document) f64 {
    const container = objc.send(Id, document.text_view, "textContainer", .{});
    return objc.send(cocoa.Size, container, "size", .{}).width;
}

/// Gives the text column its width, and centers it in the pane.
fn column_set(document: *Document) void {
    const width = column_width(document);
    // Another width drops the layout of the text.
    if (width != column_laid(document)) {
        const container = objc.send(Id, document.text_view, "textContainer", .{});
        const height = objc.send(cocoa.Size, container, "size", .{}).height;
        objc.send(void, container, "setSize:", .{
            cocoa.Size{ .width = width, .height = height },
        });
    }
    const inset: cocoa.Size = .{
        .width = @floor(@max(inset_min, (pane_width(document) - width) / 2)),
        .height = 24,
    };
    const inset_old = objc.send(cocoa.Size, document.text_view, "textContainerInset", .{});
    if (inset_old.width == inset.width and inset_old.height == inset.height) return;
    objc.send(void, document.text_view, "setTextContainerInset:", .{inset});
    // The margins move the text without a layout pass, which would do this.
    text_system.tables_place(objc.send(Id, document.text_view, "layoutManager", .{}));
}

/// Follows the pane when it gets another width. The text at the top of the visible area stays
/// there. Text that wraps slowly keeps its width until the resize pauses and `column_update`
/// renders it again.
pub fn column_follow(document: *Document) void {
    assert(document.open);
    if (column_laid(document) == column_width(document)) return column_set(document);
    if (document.layout_slow) return;
    const place = place_get(document);
    column_set(document);
    place_show(document, place);
}

/// Scrolls the heading to the top of the visible area, just below the toolbar.
pub fn heading_show(document: *Document, heading_index: usize) void {
    assert(document.open);
    assert(heading_index < document.content.heading_count);
    location_show(document, document.content.headings[heading_index].location);
}

/// Scrolls the line at a string position to the top of the visible area.
fn location_show(document: *Document, location: usize) void {
    assert(document.open);
    layout_through(document, location);
    const origin = objc.send(cocoa.Point, document.text_view, "textContainerOrigin", .{});
    const insets = objc.send(cocoa.EdgeInsets, document.scroll_view, "contentInsets", .{});
    const top = location_y(document.text_view, location) + origin.y;
    scroll_set(document, top - insets.top - heading_margin);
}

/// The top of the line at a string position, in the text container of the view.
fn location_y(text_view: Id, location: usize) f64 {
    const layout_manager = objc.send(Id, text_view, "layoutManager", .{});
    const container = objc.send(Id, text_view, "textContainer", .{});
    const glyphs = objc.send(
        cocoa.Range,
        layout_manager,
        "glyphRangeForCharacterRange:actualCharacterRange:",
        .{ cocoa.Range{ .location = location, .length = 1 }, @as(?*cocoa.Range, null) },
    );
    return objc.send(
        cocoa.Rect,
        layout_manager,
        "boundingRectForGlyphRange:inTextContainer:",
        .{ glyphs, container },
    ).origin.y;
}

/// Scrolls to the heading of the outline row that the user selected, and keeps the row selected.
pub fn heading_click(document: *Document, row: u32) void {
    assert(document.open);
    assert(row < document.content.heading_count);
    heading_show(document, row);
    document.heading_clicked = row;
    document.heading_clicked_scroll = scroll_get(document);
    outline_select(document, row);
}

/// Selects the outline row of the heading that the top of the visible text belongs to. The
/// work per call is small, because it runs for every scroll event.
pub fn outline_follow(document: *Document) void {
    assert(document.open);
    if (document.heading_clicked) |row| {
        if (scroll_get(document) == document.heading_clicked_scroll) {
            return outline_select(document, row);
        }
        document.heading_clicked = null;
    }
    outline_select(document, heading_top(document));
}

/// The last heading at or above the top of the visible text, or null when there is none.
fn heading_top(document: *Document) ?u32 {
    if (document.content.heading_count == 0) return null;
    return heading_above(document, location_top(document));
}

/// The last heading at or before a string position, or null when there is none.
fn heading_above(document: *const Document, location: usize) ?u32 {
    const headings = document.content.headings_slice();
    const count = std.sort.partitionPoint(render.Heading, headings, location, heading_before);
    if (count == 0) return null;
    return @intCast(count - 1);
}

/// The string position of a heading. Null gives the start of the string, and a heading that the
/// text does not have the end.
fn heading_location(document: *const Document, heading: ?u32) usize {
    const index = heading orelse return 0;
    const headings = document.content.headings_slice();
    if (index < headings.len) return headings[index].location;
    return objc.send(usize, document.text_storage, "length", .{});
}

/// The string position at the top of the visible text.
fn location_top(document: *const Document) usize {
    return location_at(document.text_view, visible_top(document));
}

/// The top of the visible text, in the text container.
fn visible_top(document: *const Document) f64 {
    const origin = objc.send(cocoa.Point, document.text_view, "textContainerOrigin", .{});
    const insets = objc.send(cocoa.EdgeInsets, document.scroll_view, "contentInsets", .{});
    // One point below where `heading_show` puts a heading, so that the heading counts.
    return scroll_get(document) + insets.top + heading_margin + 1 - origin.y;
}

/// The string position of the line at a height in the text container of the view.
fn location_at(text_view: Id, y: f64) usize {
    const layout_manager = objc.send(Id, text_view, "layoutManager", .{});
    const container = objc.send(Id, text_view, "textContainer", .{});
    const glyph = objc.send(
        usize,
        layout_manager,
        "glyphIndexForPoint:inTextContainer:fractionOfDistanceThroughGlyph:",
        .{ cocoa.Point{ .x = 0, .y = @max(0, y) }, container, @as(?*f64, null) },
    );
    return objc.send(usize, layout_manager, "characterIndexForGlyphAtIndex:", .{glyph});
}

fn heading_before(location: usize, heading: render.Heading) bool {
    return heading.location <= location;
}

fn outline_select(document: *Document, row: ?u32) void {
    const table = document.outline_view;
    const wanted: isize = if (row) |index| index else -1;
    if (objc.send(isize, table, "selectedRow", .{}) == wanted) return;
    // While a render is in progress, the table still shows the old headings.
    if (wanted >= objc.send(isize, table, "numberOfRows", .{})) return;
    document.outline_selecting = true;
    defer document.outline_selecting = false;
    if (row) |index| {
        const rows = objc.send(Id, objc.class("NSIndexSet"), "indexSetWithIndex:", .{
            @as(usize, index),
        });
        objc.send(void, table, "selectRowIndexes:byExtendingSelection:", .{ rows, false });
        objc.send(void, table, "scrollRowToVisible:", .{wanted});
    } else {
        objc.send(void, table, "deselectAll:", .{@as(?Id, null)});
    }
}

/// Scrolls to the heading, footnote or HTML anchor that a `#fragment` link names. Returns whether
/// one matched.
pub fn anchor_show(document: *Document, fragment: []const u8) bool {
    assert(document.open);
    const encoded = cocoa.string(fragment);
    const name = objc.send(?Id, encoded, "stringByRemovingPercentEncoding", .{}) orelse encoded;
    const bytes = cocoa.string_bytes(name);
    const content = &document.content;
    const location = content.footnote_location(bytes) orelse content.anchor_location(bytes) orelse
        heading_find(content.headings_slice(), name) orelse return false;
    location_show(document, location);
    return true;
}

/// The location of the heading that has the anchor name on GitHub: of titles that repeat, the
/// second one gets `-1`.
fn heading_find(headings: []const render.Heading, name: Id) ?usize {
    const removed = objc.send(
        Id,
        objc.class("NSMutableCharacterSet"),
        "alphanumericCharacterSet",
        .{},
    );
    objc.send(void, removed, "addCharactersInString:", .{cocoa.string("-_ ")});
    objc.send(void, removed, "invert", .{});
    const wanted = heading_name(name, removed);
    const names = objc.new("NSCountedSet");
    for (headings) |heading| {
        const title = heading_name(cocoa.string(heading.title), removed);
        var unique = title;
        while (objc.send(bool, names, "containsObject:", .{unique})) {
            var buffer: [16]u8 = undefined;
            const repeat = objc.send(usize, names, "countForObject:", .{title});
            const suffix = std.fmt.bufPrint(&buffer, "-{d}", .{repeat}) catch unreachable;
            unique = objc.send(Id, title, "stringByAppendingString:", .{cocoa.string(suffix)});
            objc.send(void, names, "addObject:", .{title});
        }
        objc.send(void, names, "addObject:", .{unique});
        if (objc.send(bool, unique, "isEqualToString:", .{wanted})) return heading.location;
    }
    return null;
}

/// The title in lowercase, without punctuation, and with hyphens for spaces.
fn heading_name(title: Id, removed: Id) Id {
    const parts = objc.send(Id, title, "componentsSeparatedByCharactersInSet:", .{removed});
    const kept = objc.send(Id, parts, "componentsJoinedByString:", .{cocoa.string("")});
    const lowercase = objc.send(Id, kept, "lowercaseString", .{});
    return objc.send(Id, lowercase, "stringByReplacingOccurrencesOfString:withString:", .{
        cocoa.string(" "),
        cocoa.string("-"),
    });
}

test "heading names" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const titles = [_][]const u8{
        "Getting Started!", "A_b-c (1)", "\u{1F680} Ziele \u{2014} \u{DC}ber uns", "Setup",
        "Setup",            "Setup 1",   "Setup",
    };
    const names = [_][]const u8{
        "getting-started", "a_b-c-1",   "-ziele--\u{FC}ber-uns", "setup",
        "setup-1",         "setup-1-1", "setup-2",
    };
    var headings: [titles.len]render.Heading = undefined;
    for (&headings, titles, 0..) |*heading, title, location| {
        heading.* = .{ .level = 1, .title = title, .location = location };
    }
    for (names, 0..) |name, location| {
        try std.testing.expectEqual(location, heading_find(&headings, cocoa.string(name)));
    }
    try std.testing.expectEqual(null, heading_find(&headings, cocoa.string("setup-3")));
}

// Window construction.

fn window_create(document: *Document, controller: Id) void {
    // NSWindowStyleMask: titled, closable, miniaturizable, resizable, full size content view.
    const style_mask: usize = 1 | 2 | 4 | 8 | (1 << 15);
    const backing_buffered: usize = 2;
    const frame = cocoa.Rect.init(0, 0, 1080, 780);
    const window = objc.send(
        Id,
        objc.alloc("NSWindow"),
        "initWithContentRect:styleMask:backing:defer:",
        .{ frame, style_mask, backing_buffered, false },
    );
    objc.send(void, window, "setReleasedWhenClosed:", .{false});
    objc.send(void, window, "setDelegate:", .{controller});
    objc.send(void, window, "setTabbingIdentifier:", .{cocoa.string("MdvDocument")});
    // The window passes drags to its delegate, which opens the dropped files.
    objc.send(void, window, "registerForDraggedTypes:", .{
        cocoa.array(&.{cocoa.NSPasteboardTypeFileURL}),
    });
    document.window = window;

    const toolbar = objc.autorelease(objc.send(
        Id,
        objc.alloc("NSToolbar"),
        "initWithIdentifier:",
        .{cocoa.string("MdvDocumentToolbar")},
    ));
    const display_icon_only: usize = 2;
    const style_unified: isize = 3;
    objc.send(void, toolbar, "setDelegate:", .{controller});
    objc.send(void, toolbar, "setDisplayMode:", .{display_icon_only});
    objc.send(void, window, "setToolbar:", .{toolbar});
    objc.send(void, window, "setToolbarStyle:", .{style_unified});

    const split = objc.new("NSSplitViewController");
    const sidebar_item = objc.send(
        Id,
        objc.class("NSSplitViewItem"),
        "sidebarWithViewController:",
        .{view_controller(sidebar_create(document, controller))},
    );
    objc.send(void, sidebar_item, "setMinimumThickness:", .{@as(f64, 180)});
    objc.send(void, sidebar_item, "setMaximumThickness:", .{@as(f64, 360)});
    const content_item = objc.send(
        Id,
        objc.class("NSSplitViewItem"),
        "splitViewItemWithViewController:",
        .{view_controller(content_create(document, controller))},
    );
    objc.send(void, split, "addSplitViewItem:", .{sidebar_item});
    objc.send(void, split, "addSplitViewItem:", .{content_item});
    objc.send(void, window, "setContentViewController:", .{split});
    objc.send(void, window, "setContentSize:", .{frame.size});
    objc.send(void, window, "setContentMinSize:", .{cocoa.Size{ .width = 520, .height = 320 }});
    // With `setInitialFirstResponder:`, AppKit makes no key view loop, and Tab leads nowhere.
    text_system.focus_set(document.text_view);
    window_place(window);

    const center = objc.send(Id, objc.class("NSNotificationCenter"), "defaultCenter", .{});
    objc.send(void, center, "addObserver:selector:name:object:", .{
        controller,
        objc.selector("viewFrameChanged:"),
        cocoa.NSViewFrameDidChangeNotification,
        document.scroll_view,
    });
    const clip_view = objc.send(Id, document.scroll_view, "contentView", .{});
    objc.send(void, clip_view, "setPostsBoundsChangedNotifications:", .{true});
    objc.send(void, center, "addObserver:selector:name:object:", .{
        controller,
        objc.selector("viewBoundsChanged:"),
        cocoa.NSViewBoundsDidChangeNotification,
        clip_view,
    });
}

/// Gives a new window the saved size, and the saved position when it is the only one. Next to other
/// windows it goes a step below and to the right of the front one.
fn window_place(window: Id) void {
    const name = cocoa.string("MiniMdViewDocumentWindow");
    var buffer: [documents_max]*Document = undefined;
    const others = documents_ordered(&buffer);
    if (others.len == 0) {
        objc.send(void, window, "center", .{});
        _ = objc.send(bool, window, "setFrameAutosaveName:", .{name});
        return;
    }
    // A window with the autosave name would save the position that it gets here.
    _ = objc.send(bool, window, "setFrameUsingName:", .{name});
    var corner = window_corner(others[0].window);
    for (0..others.len + 1) |_| {
        corner = objc.send(cocoa.Point, window, "cascadeTopLeftFromPoint:", .{corner});
        const taken = for (others) |other| {
            if (std.meta.eql(window_corner(other.window), window_corner(window))) break true;
        } else false;
        if (!taken) return;
    }
}

fn window_corner(window: Id) cocoa.Point {
    const frame = objc.send(cocoa.Rect, window, "frame", .{});
    return .{ .x = frame.origin.x, .y = frame.origin.y + frame.size.height };
}

fn view_controller(view: Id) Id {
    const controller = objc.new("NSViewController");
    objc.send(void, controller, "setView:", .{view});
    return controller;
}

fn sidebar_create(document: *Document, controller: Id) Id {
    const table = objc.send(Id, objc.alloc("NSTableView"), "init", .{});
    const column = objc.autorelease(objc.send(
        Id,
        objc.alloc("NSTableColumn"),
        "initWithIdentifier:",
        .{cocoa.string("title")},
    ));
    const style_source_list: isize = 3;
    const focus_ring_none: usize = 1;
    objc.send(void, table, "addTableColumn:", .{column});
    objc.send(void, table, "setHeaderView:", .{@as(?Id, null)});
    objc.send(void, table, "setStyle:", .{style_source_list});
    objc.send(void, table, "setRowHeight:", .{@as(f64, 26)});
    objc.send(void, table, "setFocusRingType:", .{focus_ring_none});
    objc.send(void, table, "setDataSource:", .{controller});
    objc.send(void, table, "setDelegate:", .{controller});
    objc.send(void, table, "setTarget:", .{controller});
    objc.send(void, table, "setAction:", .{objc.selector("outlineClicked:")});
    document.outline_view = table;

    const scroll_view = objc.new("NSScrollView");
    objc.send(void, scroll_view, "setDrawsBackground:", .{false});
    objc.send(void, scroll_view, "setHasVerticalScroller:", .{true});
    objc.send(void, scroll_view, "setAutohidesScrollers:", .{true});
    objc.send(void, scroll_view, "setDocumentView:", .{table});
    objc.send(void, scroll_view, "setFrame:", .{cocoa.Rect.init(0, 0, 240, 600)});
    return scroll_view;
}

fn content_create(document: *Document, controller: Id) Id {
    const frame = cocoa.Rect.init(0, 0, 840, 780);
    const dimension_max = 1.0e7;
    const text_storage = objc.send(Id, objc.alloc("NSTextStorage"), "init", .{});
    const layout_manager = text_system.layout_manager_new();
    objc.send(void, text_storage, "addLayoutManager:", .{layout_manager});
    const container = text_system.container_new(.{
        .width = frame.size.width,
        .height = dimension_max,
    });
    objc.send(void, layout_manager, "addTextContainer:", .{container});

    const text_view = text_system.text_view_new(frame, container);
    const autoresizing_width: usize = 2;
    objc.send(void, text_view, "setEditable:", .{false});
    objc.send(void, text_view, "setSelectable:", .{true});
    objc.send(void, text_view, "setVerticallyResizable:", .{true});
    objc.send(void, text_view, "setHorizontallyResizable:", .{false});
    objc.send(void, text_view, "setAutoresizingMask:", .{autoresizing_width});
    objc.send(void, text_view, "setMaxSize:", .{
        cocoa.Size{ .width = dimension_max, .height = dimension_max },
    });
    objc.send(void, text_view, "setBackgroundColor:", .{cocoa.color("textBackgroundColor")});
    objc.send(void, text_view, "setDisplaysLinkToolTips:", .{true});
    objc.send(void, text_view, "setDelegate:", .{controller});
    const link_attributes = objc.new("NSMutableDictionary");
    objc.send(void, link_attributes, "setObject:forKey:", .{
        cocoa.color("controlAccentColor"),
        cocoa.NSForegroundColorAttributeName,
    });
    objc.send(void, link_attributes, "setObject:forKey:", .{
        objc.send(Id, objc.class("NSCursor"), "pointingHandCursor", .{}),
        cocoa.NSCursorAttributeName,
    });
    objc.send(void, text_view, "setLinkTextAttributes:", .{link_attributes});

    const scroll_view = objc.send(Id, objc.alloc("NSScrollView"), "initWithFrame:", .{frame});
    objc.send(void, scroll_view, "setHasVerticalScroller:", .{true});
    objc.send(void, scroll_view, "setAutohidesScrollers:", .{true});
    objc.send(void, scroll_view, "setDrawsBackground:", .{false});
    objc.send(void, scroll_view, "setDocumentView:", .{text_view});
    document.text_storage = text_storage;
    document.text_view = text_view;
    document.scroll_view = scroll_view;
    document.search.init(text_view, scroll_view);
    return scroll_view;
}

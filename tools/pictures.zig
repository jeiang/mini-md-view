//! `zig build pictures -- FILE...`: what a window shows, to compare two versions of the app. Each
//! line is one state of the window: the hash of its picture right after an action, the hash once
//! all text is laid out, and the action. Save the output of both versions and compare them with
//! `diff`. With `--save DIRECTORY` before the files, the pictures are also written there.

const std = @import("std");
const app = @import("app");
const harness = @import("harness.zig");
const document = app.document;
const objc = app.objc;
const cocoa = app.cocoa;
const Id = objc.Id;

const Action = enum {
    open,
    zoom,
    /// Goes to the heading at that depth, right after a zoom step.
    heading,
    reload,
    small,
    large,
    @"full-width",
    @"readable-width",
};

const Picture = struct { hash: u64, bitmap: Id };

/// Where the pictures are written, if anywhere.
var directory: ?[]const u8 = null;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    harness.start();
    var paths = args[1..];
    if (paths.len > 1 and std.mem.eql(u8, paths[0], "--save")) {
        directory = paths[1];
        paths = paths[2..];
    }
    for (paths) |path| try compare(&stdout.interface, path);
}

fn compare(out: *std.Io.Writer, path: []const u8) !void {
    const shown = try harness.open(path);
    defer harness.close(shown);
    try step(out, shown, 0, .open);
    for ([_]u8{ 0, 33, 66, 95 }) |percent| {
        for ([_]Action{ .zoom, .heading, .reload, .small, .large }) |action| {
            try step(out, shown, percent, action);
        }
    }
    try step(out, shown, 50, .@"full-width");
    try step(out, shown, 50, .@"readable-width");
    document.zoom(.reset);
}

/// Scrolls to a depth in the document, does the action there, and prints what the window shows.
fn step(out: *std.Io.Writer, shown: *document.Document, percent: u8, action: Action) !void {
    const pool = objc.Pool.push();
    defer pool.pop();
    if (action != .open) {
        const depth = @as(f64, @floatFromInt(percent)) / 100;
        harness.scroll(shown, @floor(harness.scroll_range(shown) * depth));
        harness.flush(shown);
    }
    switch (action) {
        .open => {},
        .zoom => document.zoom(.in),
        .heading => {
            document.zoom(.out);
            const count = shown.content.heading_count;
            if (count > 0) document.heading_click(shown, (count - 1) * percent / 100);
        },
        .reload => try document.reload(shown),
        .small => harness.resize(shown, .{ .width = 520, .height = 400 }),
        .large => harness.resize(shown, .{ .width = 1000, .height = 700 }),
        .@"full-width", .@"readable-width" => document.full_width_toggle(),
    }
    harness.flush(shown);
    const first = picture(shown);
    harness.settle(shown);
    const last = picture(shown);
    const name = std.fs.path.basename(shown.path());
    try out.print("{x:0>16} {x:0>16} {s} {d}% {t}\n", .{
        first.hash, last.hash, name, percent, action,
    });
    try out.flush();
    if (directory == null) return;
    try save(first, name, percent, action, "first");
    try save(last, name, percent, action, "last");
}

/// The text view as the window shows it, without the scroll bar and the toolbar.
fn picture(shown: *document.Document) Picture {
    const view = shown.text_view;
    const rect = objc.send(cocoa.Rect, view, "visibleRect", .{});
    const bitmap = objc.send(Id, view, "bitmapImageRepForCachingDisplayInRect:", .{rect});
    objc.send(void, view, "cacheDisplayInRect:toBitmapImageRep:", .{ rect, bitmap });
    const row_size = objc.send(isize, bitmap, "bytesPerRow", .{});
    const size: usize = @intCast(row_size * objc.send(isize, bitmap, "pixelsHigh", .{}));
    const pixels = objc.send([*]const u8, bitmap, "bitmapData", .{})[0..size];
    return .{ .hash = std.hash.Wyhash.hash(0, pixels), .bitmap = bitmap };
}

fn save(
    shot: Picture,
    name: []const u8,
    percent: u8,
    action: Action,
    moment: []const u8,
) !void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, "{s}/{s}-{d}-{t}-{s}.png", .{
        directory.?, name, percent, action, moment,
    });
    const type_png: usize = 4;
    const data = objc.send(Id, shot.bitmap, "representationUsingType:properties:", .{
        type_png,
        objc.new("NSDictionary"),
    });
    const written = objc.send(bool, data, "writeToFile:atomically:", .{ cocoa.string(path), true });
    if (!written) return error.NotWritten;
}

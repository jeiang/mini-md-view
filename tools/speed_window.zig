//! `zig build speed-window -- FILE...`: how long a window takes to answer the user. Every action is
//! measured until the window has drawn its result. Several files are also opened and zoomed
//! together, each in its window. The memory is that of the process, so only the first file shows
//! what one window takes.

const std = @import("std");
const app = @import("app");
const harness = @import("harness.zig");
const document = app.document;
const objc = app.objc;

const repeats = 8;
const scroll_places = 5;
const scroll_steps = 60;
const scroll_step = 40;
const resize_steps = 60;
const window_size: app.cocoa.Size = .{ .width = 1080, .height = 780 };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    harness.start();
    for (args[1..]) |path| {
        try harness.heading(&stdout.interface, path);
        try measure(&stdout.interface, path);
    }
    if (args.len > 2) try measure_together(&stdout.interface, args[1..]);
}

fn measure(out: *std.Io.Writer, path: []const u8) !void {
    var open_costs: [repeats]harness.Cost = undefined;
    for (&open_costs, 0..) |*cost, index| {
        const start: harness.Cost = .start();
        const opened = try harness.open(path);
        harness.flush(opened);
        cost.* = start.stop();
        if (index == 0) {
            harness.settle(opened);
            harness.pump(3); // The launch takes memory that goes back a moment later.
            try report_memory(out, "memory when opened");
        }
        harness.close(opened);
    }
    try harness.report(out, "open", &open_costs);

    const shown = try harness.open(path);
    defer harness.close(shown);
    harness.flush(shown);
    // The user can pick a heading before the text down to it is laid out.
    if (shown.content.heading_count > 0) {
        var cost = [_]harness.Cost{cost_of(shown, heading_last)};
        try harness.report(out, "go to last heading", &cost);
    }
    harness.settle(shown);
    try measure_renders(out, shown, 0, "at the top");
    try measure_renders(out, shown, 0.9, "near the end");
    try measure_scroll(out, shown);
    try measure_resize(out, shown);
    try report_memory(out, "memory after all this");
}

fn heading_last(shown: *document.Document) void {
    document.heading_click(shown, shown.content.heading_count - 1);
}

fn zoom_in(_: *document.Document) void {
    document.zoom(.in);
}

fn zoom_out(_: *document.Document) void {
    document.zoom(.out);
}

fn reload(shown: *document.Document) void {
    document.reload(shown) catch unreachable; // The file was just open.
}

/// The cost of an action until the window shows its result.
fn cost_of(shown: *document.Document, comptime action: fn (*document.Document) void) harness.Cost {
    const pool = objc.Pool.push();
    defer pool.pop();
    const start: harness.Cost = .start();
    action(shown);
    harness.flush(shown);
    return start.stop();
}

fn measure_renders(
    out: *std.Io.Writer,
    shown: *document.Document,
    depth: f64,
    comptime place: []const u8,
) !void {
    harness.scroll(shown, harness.scroll_range(shown) * depth);
    harness.flush(shown);
    var zoom_costs: [repeats]harness.Cost = undefined;
    for (&zoom_costs, 0..) |*cost, index| {
        cost.* = if (index % 2 == 0) cost_of(shown, zoom_in) else cost_of(shown, zoom_out);
        harness.pump(0.1);
    }
    try harness.report(out, "zoom " ++ place, &zoom_costs);
    var reload_costs: [repeats]harness.Cost = undefined;
    for (&reload_costs) |*cost| {
        cost.* = cost_of(shown, reload);
        harness.pump(0.1);
    }
    try harness.report(out, "reload " ++ place, &reload_costs);
    harness.settle(shown);
}

/// Steps of a trackpad scroll, at a few places in the document.
fn measure_scroll(out: *std.Io.Writer, shown: *document.Document) !void {
    var costs: [scroll_places * scroll_steps]harness.Cost = undefined;
    const range = harness.scroll_range(shown);
    const distance = @min(range, scroll_steps * scroll_step);
    for (0..scroll_places) |place| {
        const base = (range - distance) * @as(f64, @floatFromInt(place)) / (scroll_places - 1);
        for (0..scroll_steps + 1) |step| {
            const pool = objc.Pool.push();
            defer pool.pop();
            const start: harness.Cost = .start();
            harness.scroll(shown, base + distance * @as(f64, @floatFromInt(step)) / scroll_steps);
            harness.flush(shown);
            // The jump to the place is not a scroll step.
            if (step > 0) costs[place * scroll_steps + step - 1] = start.stop();
            harness.pump(0.004);
        }
    }
    try harness.report(out, "scroll step", &costs);
}

/// Steps of a drag of the window edge.
fn measure_resize(out: *std.Io.Writer, shown: *document.Document) !void {
    var costs: [resize_steps]harness.Cost = undefined;
    for (&costs, 1..) |*cost, step| {
        const pool = objc.Pool.push();
        defer pool.pop();
        const start: harness.Cost = .start();
        harness.resize(shown, .{
            .width = window_size.width + @as(f64, @floatFromInt(2 * step)),
            .height = window_size.height,
        });
        harness.flush(shown);
        cost.* = start.stop();
        harness.pump(0.004);
    }
    try harness.report(out, "resize step", &costs);
    harness.resize(shown, window_size);
    harness.settle(shown);
}

fn measure_together(out: *std.Io.Writer, paths: []const [:0]const u8) !void {
    const count = @min(paths.len, document.documents_max);
    try harness.heading(out, "all files together");
    const open_start: harness.Cost = .start();
    var shown: *document.Document = undefined;
    for (paths[0..count]) |path| shown = try harness.open(path);
    harness.flush(shown);
    var open_cost = [_]harness.Cost{open_start.stop()};
    try harness.report(out, "open", &open_cost);
    harness.pump(1);
    const zoom_start: harness.Cost = .start();
    document.zoom(.in);
    harness.flush(shown);
    var front_cost = [_]harness.Cost{zoom_start.stop()};
    try harness.report(out, "zoom, front window", &front_cost);
    while (any_stale()) harness.pump(0.001);
    var all_cost = [_]harness.Cost{zoom_start.stop()};
    try harness.report(out, "zoom, all windows", &all_cost);
    harness.pump(1);
    try report_memory(out, "memory");
}

fn any_stale() bool {
    return for (&document.documents) |*candidate| {
        if (candidate.stale) break true;
    } else false;
}

fn report_memory(out: *std.Io.Writer, name: []const u8) !void {
    const megabytes = harness.usage().footprint / (1024 * 1024);
    try out.print("  {s:<22}{d:>10} MB\n", .{ name, megabytes });
    try out.flush();
}

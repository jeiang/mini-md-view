//! `zig build speed-window -- FILE...`: how long a window takes to answer the user. Every action is
//! timed until the window has drawn its result. The numbers are the median and the worst time in
//! milliseconds. Several files are also opened and zoomed together, each in its window. The
//! memory is that of the process, so only the first file shows what one window takes.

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
    var open_times: [repeats]u64 = undefined;
    for (&open_times, 0..) |*time, index| {
        const start = harness.now();
        const opened = try harness.open(path);
        harness.flush(opened);
        time.* = harness.now() - start;
        if (index == 0) {
            harness.settle(opened);
            harness.pump(3); // The launch takes memory that goes back a moment later.
            try report_memory(out, "memory when opened");
        }
        harness.close(opened);
    }
    try harness.report(out, "open", &open_times);

    const shown = try harness.open(path);
    defer harness.close(shown);
    harness.flush(shown);
    // The user can pick a heading before the text down to it is laid out.
    if (shown.content.heading_count > 0) {
        var time = [_]u64{timed(shown, heading_last)};
        try harness.report(out, "go to last heading", &time);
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

/// The time of an action until the window shows its result.
fn timed(shown: *document.Document, comptime action: fn (*document.Document) void) u64 {
    const pool = objc.Pool.push();
    defer pool.pop();
    const start = harness.now();
    action(shown);
    harness.flush(shown);
    return harness.now() - start;
}

fn measure_renders(
    out: *std.Io.Writer,
    shown: *document.Document,
    depth: f64,
    comptime place: []const u8,
) !void {
    harness.scroll(shown, harness.scroll_range(shown) * depth);
    harness.flush(shown);
    var zoom_times: [repeats]u64 = undefined;
    for (&zoom_times, 0..) |*time, index| {
        time.* = if (index % 2 == 0) timed(shown, zoom_in) else timed(shown, zoom_out);
        harness.pump(0.1);
    }
    try harness.report(out, "zoom " ++ place, &zoom_times);
    var reload_times: [repeats]u64 = undefined;
    for (&reload_times) |*time| {
        time.* = timed(shown, reload);
        harness.pump(0.1);
    }
    try harness.report(out, "reload " ++ place, &reload_times);
    harness.settle(shown);
}

/// Steps of a trackpad scroll, at a few places in the document.
fn measure_scroll(out: *std.Io.Writer, shown: *document.Document) !void {
    var times: [scroll_places * scroll_steps]u64 = undefined;
    const range = harness.scroll_range(shown);
    const distance = @min(range, scroll_steps * scroll_step);
    for (0..scroll_places) |place| {
        const base = (range - distance) * @as(f64, @floatFromInt(place)) / (scroll_places - 1);
        for (0..scroll_steps + 1) |step| {
            const pool = objc.Pool.push();
            defer pool.pop();
            const start = harness.now();
            harness.scroll(shown, base + distance * @as(f64, @floatFromInt(step)) / scroll_steps);
            harness.flush(shown);
            // The jump to the place is not a scroll step.
            if (step > 0) times[place * scroll_steps + step - 1] = harness.now() - start;
            harness.pump(0.004);
        }
    }
    try harness.report(out, "scroll step", &times);
}

/// Steps of a drag of the window edge.
fn measure_resize(out: *std.Io.Writer, shown: *document.Document) !void {
    var times: [resize_steps]u64 = undefined;
    for (&times, 1..) |*time, step| {
        const pool = objc.Pool.push();
        defer pool.pop();
        const start = harness.now();
        harness.resize(shown, .{
            .width = window_size.width + @as(f64, @floatFromInt(2 * step)),
            .height = window_size.height,
        });
        harness.flush(shown);
        time.* = harness.now() - start;
        harness.pump(0.004);
    }
    try harness.report(out, "resize step", &times);
    harness.resize(shown, window_size);
    harness.settle(shown);
}

fn measure_together(out: *std.Io.Writer, paths: []const [:0]const u8) !void {
    const count = @min(paths.len, document.documents_max);
    try harness.heading(out, "all files together");
    const open_start = harness.now();
    var shown: *document.Document = undefined;
    for (paths[0..count]) |path| shown = try harness.open(path);
    harness.flush(shown);
    var open_time = [_]u64{harness.now() - open_start};
    try harness.report(out, "open", &open_time);
    harness.pump(1);
    var zoom_time = [_]u64{timed(shown, zoom_in)};
    try harness.report(out, "zoom", &zoom_time);
    harness.pump(1);
    try report_memory(out, "memory");
}

extern "c" fn getpid() c_int;
extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, info: *anyopaque) c_int;

/// Prints the memory that Activity Monitor shows for the process.
fn report_memory(out: *std.Io.Writer, name: []const u8) !void {
    const flavor_v0 = 0;
    // The fields of `rusage_info_v0` after its 16 byte UUID.
    var info: extern struct {
        uuid: [16]u8,
        user_time: u64,
        system_time: u64,
        idle_wakeups: u64,
        interrupt_wakeups: u64,
        pageins: u64,
        wired_size: u64,
        resident_size: u64,
        physical_footprint: u64,
        start_time: u64,
        exit_time: u64,
    } = undefined;
    std.debug.assert(proc_pid_rusage(getpid(), flavor_v0, &info) == 0);
    try out.print("  {s:<22}{d:>9} MB\n", .{ name, info.physical_footprint / (1024 * 1024) });
    try out.flush();
}

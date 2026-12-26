//! `zig build speed-text -- FILE...`: how long the app takes to parse a file, to build its text,
//! and to lay the text out, without a window. The first build also colors the code blocks, whose
//! colors later builds, such as those of a zoom step, reuse. The numbers are the median and the
//! worst time in milliseconds.

const std = @import("std");
const app = @import("app");
const harness = @import("harness.zig");
const objc = app.objc;
const cocoa = app.cocoa;
const Id = objc.Id;

const runs = 9;
const column_width = 720;

var storage: app.markdown.Storage = undefined;
var content: app.render.Content = undefined;
var scratch: [8 * 1024 * 1024]u8 align(16) = undefined;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const pool = objc.Pool.push();
    defer pool.pop();
    harness.start();
    const limit: std.Io.Limit = .limited(app.markdown.source_size_max);
    for ((try init.minimal.args.toSlice(arena))[1..]) |path| {
        const source = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, limit);
        try harness.heading(&stdout.interface, path);
        try measure(&stdout.interface, path, source);
    }
}

fn measure(out: *std.Io.Writer, path: []const u8, source: []const u8) !void {
    const directory = cocoa.string(std.fs.path.dirname(path) orelse ".");
    var parse_times: [runs]u64 = undefined;
    var build_times: [runs]u64 = undefined;
    var layout_times: [runs]u64 = undefined;
    for (&parse_times, &build_times, &layout_times) |*parse_time, *build_time, *layout_time| {
        const pool = objc.Pool.push();
        defer pool.pop();
        const start = harness.now();
        const parsed = app.markdown.parse(&storage, source);
        parse_time.* = harness.now() - start;

        const build_start = harness.now();
        const attributed = app.render.build(parsed.events, &content, .{
            .zoom = 1,
            .column_width = column_width,
            .tables_scroll = true,
            .directory = directory,
            .scratch = &scratch,
            .truncated = parsed.truncated,
            .remote_missing = objc.new("NSMutableArray"),
        });
        build_time.* = harness.now() - build_start;

        const text_storage = objc.new("NSTextStorage");
        const layout_manager = app.text_system.layout_manager_new();
        objc.send(void, text_storage, "addLayoutManager:", .{layout_manager});
        const container = app.text_system.container_new(.{ .width = column_width, .height = 1e7 });
        objc.send(void, layout_manager, "addTextContainer:", .{container});
        const layout_start = harness.now();
        objc.send(void, text_storage, "setAttributedString:", .{attributed});
        objc.send(void, layout_manager, "ensureLayoutForTextContainer:", .{container});
        layout_time.* = harness.now() - layout_start;
    }
    try harness.report(out, "parse", &parse_times);
    try harness.report(out, "first build", build_times[0..1]);
    try harness.report(out, "later builds", build_times[1..]);
    try harness.report(out, "layout", &layout_times);
}

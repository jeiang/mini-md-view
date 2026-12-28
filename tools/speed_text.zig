//! `zig build speed-text -- FILE...`: how long the app takes to parse a file, to build its text,
//! and to lay the text out, without a window. The first build also colors the code blocks, whose
//! colors later builds, such as those of a zoom step, reuse.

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
    const images = objc.new("NSMutableDictionary");
    var parse_costs: [runs]harness.Cost = undefined;
    var build_costs: [runs]harness.Cost = undefined;
    var layout_costs: [runs]harness.Cost = undefined;
    for (&parse_costs, &build_costs, &layout_costs) |*parse_cost, *build_cost, *layout_cost| {
        const pool = objc.Pool.push();
        defer pool.pop();
        const parse_start: harness.Cost = .start();
        const parsed = app.markdown.parse(&storage, source);
        parse_cost.* = parse_start.stop();

        const build_start: harness.Cost = .start();
        const attributed = app.render.build(parsed.events, &content, .{
            .zoom = 1,
            .column_width = column_width,
            .tables_scroll = true,
            .directory = directory,
            .scratch = &scratch,
            .truncated = parsed.truncated,
            .remote_missing = objc.new("NSMutableArray"),
            .images = .{ .last = images, .used = images },
        });
        build_cost.* = build_start.stop();

        const text_storage = objc.new("NSTextStorage");
        const layout_manager = app.text_system.layout_manager_new();
        objc.send(void, text_storage, "addLayoutManager:", .{layout_manager});
        const container = app.text_system.container_new(.{ .width = column_width, .height = 1e7 });
        objc.send(void, layout_manager, "addTextContainer:", .{container});
        const layout_start: harness.Cost = .start();
        objc.send(void, text_storage, "setAttributedString:", .{attributed});
        objc.send(void, layout_manager, "ensureLayoutForTextContainer:", .{container});
        layout_cost.* = layout_start.stop();
    }
    try harness.report(out, "parse", &parse_costs);
    try harness.report(out, "first build", build_costs[0..1]);
    try harness.report(out, "later builds", build_costs[1..]);
    try harness.report(out, "layout", &layout_costs);
}

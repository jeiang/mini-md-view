//! What the diagrams that are not graphs share: sequence diagrams, gantt charts and pie charts.
//! The statements of the source, a canvas that sizes the scene to its commands, and the checks of
//! their tests.

const std = @import("std");
const assert = std.debug.assert;
const scene = @import("../scene.zig");

pub const source_length_max = 1 << 24;

/// Iterates over statements: one per line, trimmed, without blank lines, `%%` comments, or
/// accessibility statements, which do not affect the drawing.
pub const Lines = struct {
    source: []const u8,
    cursor: u32 = 0,

    pub fn next(lines: *Lines) ?[]const u8 {
        assert(lines.source.len <= source_length_max);
        // Every iteration consumes at least one byte, so the loop is bounded by the source length.
        while (lines.cursor < lines.source.len) {
            const start = lines.cursor;
            const end = std.mem.findScalarPos(u8, lines.source, start, '\n') orelse
                lines.source.len;
            assert(end >= start);
            lines.cursor = @intCast(end + 1);
            var line = std.mem.trim(u8, lines.source[start..end], " \t\r");
            if (std.mem.endsWith(u8, line, ";")) {
                line = std.mem.trimEnd(u8, line[0 .. line.len - 1], " \t");
            }
            if (line.len == 0) continue;
            if (std.mem.startsWith(u8, line, "%%")) continue;
            if (std.mem.startsWith(u8, line, "accTitle")) continue;
            if (std.mem.startsWith(u8, line, "accDescr")) {
                const is_block = std.mem.findScalar(u8, line, '{') != null and
                    std.mem.findScalar(u8, line, '}') == null;
                if (is_block) lines.skip_past('}');
                continue;
            }
            return line;
        }
        return null;
    }

    fn skip_past(lines: *Lines, byte: u8) void {
        assert(lines.cursor <= lines.source.len + 1);
        if (lines.cursor >= lines.source.len) return;
        const index = std.mem.findScalarPos(u8, lines.source, lines.cursor, byte) orelse
            lines.source.len;
        lines.cursor = @intCast(index + 1);
        assert(lines.cursor > 0);
    }
};

/// Returns the rest of `line` when it starts with `word` followed by whitespace or the end.
pub fn word_strip(line: []const u8, word: []const u8) ?[]const u8 {
    assert(line.len <= source_length_max);
    assert(word.len > 0);
    if (!std.mem.startsWith(u8, line, word)) return null;
    const rest = line[word.len..];
    if (rest.len > 0 and rest[0] != ' ' and rest[0] != '\t') return null;
    return std.mem.trim(u8, rest, " \t");
}

/// Appends commands while tracking their bounds, then moves them so that the bounds start at the
/// padding and sizes the scene to fit. Slots are commands appended now and replaced later, which
/// keeps the drawing order when an extent is only known after later commands.
pub const Canvas = struct {
    out: *scene.Scene,
    measurer: scene.Measurer,
    command_start: u32,
    point_start: u32,
    slots_open: u32 = 0,
    min: scene.Point = .{ .x = std.math.inf(f32), .y = std.math.inf(f32) },
    max: scene.Point = .{ .x = -std.math.inf(f32), .y = -std.math.inf(f32) },

    const padding = 16;

    pub fn init(out: *scene.Scene, measurer: scene.Measurer) Canvas {
        assert(out.command_count <= out.commands.len);
        assert(out.point_count <= out.points.len);
        return .{
            .out = out,
            .measurer = measurer,
            .command_start = out.command_count,
            .point_start = out.point_count,
        };
    }

    fn include(canvas: *Canvas, x: f32, y: f32) void {
        assert(std.math.isFinite(x));
        assert(std.math.isFinite(y));
        canvas.min = .{ .x = @min(canvas.min.x, x), .y = @min(canvas.min.y, y) };
        canvas.max = .{ .x = @max(canvas.max.x, x), .y = @max(canvas.max.y, y) };
    }

    fn include_rect(canvas: *Canvas, rect: scene.Rect) void {
        assert(rect.width >= 0);
        assert(rect.height >= 0);
        canvas.include(rect.x, rect.y);
        canvas.include(rect.x + rect.width, rect.y + rect.height);
    }

    fn include_command(canvas: *Canvas, command: scene.Command) void {
        assert(canvas.out.command_count >= canvas.command_start);
        switch (command) {
            .rect => |c| canvas.include_rect(c.rect),
            .ellipse => |c| canvas.include_rect(c.rect),
            .wedge => |c| canvas.include_rect(.{
                .x = c.center.x - c.radius,
                .y = c.center.y - c.radius,
                .width = 2 * c.radius,
                .height = 2 * c.radius,
            }),
            .line => |c| for (canvas.out.points_slice(c.points)) |p| canvas.include(p.x, p.y),
            .polygon => |c| for (canvas.out.points_slice(c.points)) |p| canvas.include(p.x, p.y),
            .text => |c| {
                const size = canvas.measurer.measure(c.bytes, c.font);
                const left = switch (c.anchor) {
                    .start => c.origin.x,
                    .middle => c.origin.x - size.width / 2,
                    .end => c.origin.x - size.width,
                };
                canvas.include_rect(.{
                    .x = left,
                    .y = c.origin.y - size.height / 2,
                    .width = size.width,
                    .height = size.height,
                });
            },
        }
    }

    pub fn add(canvas: *Canvas, command: scene.Command) scene.Error!void {
        canvas.include_command(command);
        try canvas.out.command_add(command);
    }

    pub fn slot_reserve(canvas: *Canvas) scene.Error!u32 {
        const slot = canvas.out.command_count;
        const empty: scene.Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
        try canvas.out.command_add(.{ .rect = .{ .rect = empty } });
        canvas.slots_open += 1;
        assert(slot >= canvas.command_start);
        return slot;
    }

    pub fn slot_fill(canvas: *Canvas, slot: u32, command: scene.Command) void {
        assert(slot >= canvas.command_start);
        assert(slot < canvas.out.command_count);
        assert(canvas.slots_open > 0);
        canvas.include_command(command);
        canvas.out.commands[slot] = command;
        canvas.slots_open -= 1;
    }

    pub fn line(canvas: *Canvas, points: []const scene.Point, style: LineStyle) scene.Error!void {
        assert(points.len >= 2);
        const range = try canvas.out.points_add(points);
        try canvas.add(.{ .line = .{
            .points = range,
            .stroke = style.stroke,
            .dash = style.dash,
            .head_start = style.head_start,
            .head_end = style.head_end,
        } });
    }

    pub fn finish(canvas: *Canvas) void {
        assert(canvas.slots_open == 0);
        assert(canvas.max.x >= canvas.min.x);
        const dx = padding - canvas.min.x;
        const dy = padding - canvas.min.y;
        const out = canvas.out;
        for (out.points[canvas.point_start..out.point_count]) |*point| {
            point.* = .{ .x = point.x + dx, .y = point.y + dy };
        }
        for (out.commands[canvas.command_start..out.command_count]) |*command| {
            switch (command.*) {
                .rect => |*c| c.rect = rect_translate(c.rect, dx, dy),
                .ellipse => |*c| c.rect = rect_translate(c.rect, dx, dy),
                .wedge => |*c| c.center = .{ .x = c.center.x + dx, .y = c.center.y + dy },
                .text => |*c| c.origin = .{ .x = c.origin.x + dx, .y = c.origin.y + dy },
                .line, .polygon => {},
            }
        }
        out.size = .{
            .width = @ceil(canvas.max.x - canvas.min.x + 2 * padding),
            .height = @ceil(canvas.max.y - canvas.min.y + 2 * padding),
        };
        assert(out.size.width > 0);
    }
};

pub const LineStyle = struct {
    stroke: scene.Color = .line,
    dash: scene.Dash = .solid,
    head_start: scene.Head = .none,
    head_end: scene.Head = .none,
};

fn rect_translate(rect: scene.Rect, dx: f32, dy: f32) scene.Rect {
    assert(std.math.isFinite(dx));
    assert(std.math.isFinite(dy));
    return .{ .x = rect.x + dx, .y = rect.y + dy, .width = rect.width, .height = rect.height };
}

pub const testing = struct {
    /// The buffers of one scene, and a `run` that renders into them.
    pub fn Fixture(comptime render: anytype) type {
        return struct {
            commands: [4096]scene.Command = undefined,
            points: [8192]scene.Point = undefined,
            text: [8192]u8 = undefined,
            scratch: [512 * 1024]u8 = undefined,
            out: scene.Scene = undefined,

            pub fn run(fixture: *@This(), source: []const u8) scene.Error!void {
                fixture.out = scene.Scene.init(&fixture.commands, &fixture.points, &fixture.text);
                try render(source, scene.Measurer.fixed, &fixture.scratch, &fixture.out);
            }
        };
    }

    /// Checks that every command lies inside the scene, measuring text with the fixed measurer.
    pub fn expect_inside(out: *const scene.Scene) !void {
        const measurer = scene.Measurer.fixed;
        for (out.commands_slice()) |command| {
            switch (command) {
                .rect => |c| try expect_rect_inside(out, c.rect),
                .ellipse => |c| try expect_rect_inside(out, c.rect),
                .wedge => |c| try expect_rect_inside(out, .{
                    .x = c.center.x - c.radius,
                    .y = c.center.y - c.radius,
                    .width = 2 * c.radius,
                    .height = 2 * c.radius,
                }),
                .text => |c| {
                    const size = measurer.measure(c.bytes, c.font);
                    const x = switch (c.anchor) {
                        .start => c.origin.x,
                        .middle => c.origin.x - size.width / 2,
                        .end => c.origin.x - size.width,
                    };
                    try expect_rect_inside(out, .{
                        .x = x,
                        .y = c.origin.y - size.height / 2,
                        .width = size.width,
                        .height = size.height,
                    });
                },
                .line => |c| try expect_points_inside(out, c.points),
                .polygon => |c| try expect_points_inside(out, c.points),
            }
        }
    }

    fn expect_points_inside(out: *const scene.Scene, range: scene.PointRange) !void {
        for (out.points_slice(range)) |point| {
            try expect_rect_inside(out, .{ .x = point.x, .y = point.y, .width = 0, .height = 0 });
        }
    }

    fn expect_rect_inside(out: *const scene.Scene, rect: scene.Rect) !void {
        try std.testing.expect(rect.x >= 0);
        try std.testing.expect(rect.y >= 0);
        try std.testing.expect(rect.x + rect.width <= out.size.width);
        try std.testing.expect(rect.y + rect.height <= out.size.height);
    }
};

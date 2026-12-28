//! What the tools that measure the app share: a clock, the event loop, and windows that open
//! without getting in the way.

const std = @import("std");
const assert = std.debug.assert;
const app = @import("app");
const objc = app.objc;
const cocoa = app.cocoa;
const document = app.document;
const Id = objc.Id;

const clock_uptime_raw = 8;
extern "c" fn clock_gettime_nsec_np(clock: c_int) u64;
extern "c" fn class_getInstanceMethod(class: Id, name: objc.Selector) ?*anyopaque;
extern "c" fn method_setImplementation(
    method: *anyopaque,
    implementation: *const anyopaque,
) ?*anyopaque;

pub fn now() u64 {
    return clock_gettime_nsec_np(clock_uptime_raw);
}

fn milliseconds(time_ns: u64) f64 {
    return @as(f64, @floatFromInt(time_ns)) / std.time.ns_per_ms;
}

/// What a piece of work took. The instructions stay the same while the machine is busy with
/// something else; the time does not.
pub const Cost = struct {
    time_ns: u64,
    instructions: u64,

    /// Starts to measure. `stop` gives the cost since then.
    pub fn start() Cost {
        const instructions = usage().instructions;
        return .{ .time_ns = now(), .instructions = instructions };
    }

    pub fn stop(started: Cost) Cost {
        const time_ns = now() - started.time_ns;
        return .{ .time_ns = time_ns, .instructions = usage().instructions - started.instructions };
    }

    fn faster(_: void, a: Cost, b: Cost) bool {
        return a.time_ns < b.time_ns;
    }

    fn shorter(_: void, a: Cost, b: Cost) bool {
        return a.instructions < b.instructions;
    }
};

/// Prints what the lines of `report` that follow are about, and names their columns.
pub fn heading(out: *std.Io.Writer, name: []const u8) !void {
    try out.print("{s}\n  {s:<22}{s:>10}{s:>10}{s:>14}\n", .{
        name, "", "median ms", "worst ms", "instructions",
    });
}

/// Prints the median and the worst time of the costs, and their median instructions in millions.
pub fn report(out: *std.Io.Writer, name: []const u8, costs: []Cost) !void {
    assert(costs.len > 0);
    std.mem.sort(Cost, costs, {}, Cost.shorter);
    const instructions = costs[costs.len / 2].instructions;
    std.mem.sort(Cost, costs, {}, Cost.faster);
    try out.print("  {s:<22}{d:>10.2}{d:>10.2}{d:>12.1} M\n", .{
        name,
        milliseconds(costs[costs.len / 2].time_ns),
        milliseconds(costs[costs.len - 1].time_ns),
        @as(f64, @floatFromInt(instructions)) / 1e6,
    });
    try out.flush();
}

extern "c" fn getpid() c_int;
extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, info: *Usage) c_int;

/// `rusage_info_v4`, with names for the fields that the tools read.
const Usage = extern struct {
    before_footprint: [9]u64,
    /// The memory that Activity Monitor shows.
    footprint: u64,
    before_instructions: [21]u64,
    instructions: u64,
    after_instructions: [5]u64,
};

pub fn usage() Usage {
    const flavor_v4 = 4;
    var info: Usage = undefined;
    assert(proc_pid_rusage(getpid(), flavor_v4, &info) == 0);
    return info;
}

fn application() Id {
    return objc.send(Id, objc.class("NSApplication"), "sharedApplication", .{});
}

/// Starts the app with default settings: the tool keeps its own and clears them. The windows are
/// light whatever the system is, and transparent, and do not take the focus. Remote images stay
/// missing without a question.
pub fn start() void {
    const pool = objc.Pool.push();
    defer pool.pop();
    const process = objc.send(Id, objc.class("NSProcessInfo"), "processInfo", .{});
    const defaults = objc.send(Id, objc.class("NSUserDefaults"), "standardUserDefaults", .{});
    objc.send(void, defaults, "removePersistentDomainForName:", .{
        objc.send(Id, process, "processName", .{}),
    });
    app.main.app_start();
    objc.send(void, application(), "setAppearance:", .{
        objc.send(Id, objc.class("NSAppearance"), "appearanceNamed:", .{
            cocoa.NSAppearanceNameAqua,
        }),
    });
    const activation_policy_accessory: isize = 1;
    _ = objc.send(bool, application(), "setActivationPolicy:", .{activation_policy_accessory});
    method_replace(objc.class("NSWindow"), "makeKeyAndOrderFront:", &window_show);
    method_replace(objc.class("MdvRemote"), "remoteAsk:", &remote_ask);
}

fn method_replace(class: Id, comptime name: [:0]const u8, implementation: *const anyopaque) void {
    const method = class_getInstanceMethod(class, objc.selector(name)).?;
    _ = method_setImplementation(method, implementation);
}

fn window_show(window: Id, _: objc.Selector, sender: ?Id) callconv(.c) void {
    objc.send(void, window, "setAlphaValue:", .{@as(f64, 0)});
    objc.send(void, window, "setIgnoresMouseEvents:", .{true});
    objc.send(void, window, "orderFront:", .{sender});
    objc.send(void, window, "makeKeyWindow", .{});
}

fn remote_ask(_: Id, _: objc.Selector, _: Id) callconv(.c) void {}

/// Opens the file as the app does, and returns its document.
pub fn open(path: []const u8) document.OpenError!*document.Document {
    const pool = objc.Pool.push();
    defer pool.pop();
    try document.open(path, app.main.controller);
    for (&document.documents) |*candidate| {
        if (candidate.open and std.mem.eql(u8, candidate.path(), path)) return candidate;
    }
    unreachable;
}

pub fn close(shown: *document.Document) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    objc.send(void, shown.window, "close", .{});
    pump(0.1);
}

/// Runs the event loop, as the app does between two actions of the user.
pub fn pump(seconds: f64) void {
    const end = now() + @as(u64, @intFromFloat(seconds * std.time.ns_per_s));
    while (now() < end) {
        const pool = objc.Pool.push();
        defer pool.pop();
        const until = objc.send(Id, objc.class("NSDate"), "dateWithTimeIntervalSinceNow:", .{
            @as(f64, 0.005),
        });
        const event = objc.send(
            ?Id,
            application(),
            "nextEventMatchingMask:untilDate:inMode:dequeue:",
            .{ @as(usize, std.math.maxInt(usize)), until, cocoa.NSDefaultRunLoopMode, true },
        );
        if (event) |found| objc.send(void, application(), "sendEvent:", .{found});
        objc.send(void, application(), "updateWindows", .{});
    }
}

/// Draws what changed, as the event loop does before it waits.
pub fn flush(shown: *document.Document) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    objc.send(void, shown.window, "displayIfNeeded", .{});
    objc.send(void, objc.class("CATransaction"), "flush", .{});
}

/// Waits for what the app does a moment after an action, and until the layout that runs in the
/// background is done.
pub fn settle(shown: *document.Document) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    pump(0.25);
    // The text comes last, because the app can show another one after a resize.
    const layout_manager = objc.send(Id, shown.text_view, "layoutManager", .{});
    const length = objc.send(usize, shown.text_storage, "length", .{});
    while (objc.send(usize, layout_manager, "firstUnlaidCharacterIndex", .{}) < length) pump(0.01);
}

/// How far the document can scroll.
pub fn scroll_range(shown: *document.Document) f64 {
    const pool = objc.Pool.push();
    defer pool.pop();
    const visible = objc.send(cocoa.Rect, shown.text_view, "visibleRect", .{});
    const frame = objc.send(cocoa.Rect, shown.text_view, "frame", .{});
    return @max(0, frame.size.height - visible.size.height);
}

pub fn scroll(shown: *document.Document, y: f64) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    objc.send(void, shown.text_view, "scrollPoint:", .{cocoa.Point{ .x = 0, .y = y }});
}

pub fn resize(shown: *document.Document, size: cocoa.Size) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    objc.send(void, shown.window, "setContentSize:", .{size});
}

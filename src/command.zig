//! The `mdv` command. It checks its arguments, passes the files to the app through `open`, and
//! gives the terminal back.

const std = @import("std");
const objc = @import("objc.zig");
const cocoa = @import("cocoa.zig");
const markdown = @import("markdown.zig");
const version = @import("options").version;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Id = objc.Id;

/// As in `assets/Info.plist`.
const bundle_identifier = "dev.mini-md-view.MiniMdView";

const help =
    \\Usage: mdv [FILE]...
    \\
    \\Opens Markdown files in the mdv app. Without a file, the app opens the documents that were
    \\open when it quit.
    \\
    \\  -           read a document from standard input
    \\  -h, --help  show this help
    \\  --version   show the version
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const arguments = try init.minimal.args.toSlice(arena);
    var command: std.ArrayList([]const u8) = .empty;
    try command.appendSlice(arena, &.{ "/usr/bin/open", "-a", try app_path(io, arena) });
    var options_end = false;
    for (arguments[1..]) |argument| {
        if (options_end or !std.mem.startsWith(u8, argument, "-")) {
            const file = file_path(io, arena, argument) catch |err| {
                std.debug.print("mdv: {s}: {s}\n", .{ argument, switch (err) {
                    error.FileNotFound => "no such file",
                    error.IsDir => "is a directory",
                    else => @errorName(err),
                } });
                return 1;
            };
            try command.append(arena, file);
        } else if (std.mem.eql(u8, argument, "-")) {
            const directory = init.environ_map.get("TMPDIR") orelse "/tmp";
            const file = input_store(io, arena, directory) catch |err| {
                std.debug.print("mdv: standard input: {s}\n", .{switch (err) {
                    error.StreamTooLong => "larger than 4 MB",
                    else => @errorName(err),
                }});
                return 1;
            };
            try command.append(arena, file);
        } else if (std.mem.eql(u8, argument, "--")) {
            options_end = true;
        } else if (std.mem.eql(u8, argument, "-h") or std.mem.eql(u8, argument, "--help")) {
            try Io.File.stdout().writeStreamingAll(io, help);
            return 0;
        } else if (std.mem.eql(u8, argument, "--version")) {
            try Io.File.stdout().writeStreamingAll(io, "mdv " ++ version ++ "\n");
            return 0;
        } else {
            std.debug.print("mdv: unknown option {s}\n\n{s}", .{ argument, help });
            return 2;
        }
    }
    return std.process.replace(io, .{ .argv = command.items });
}

/// The app that runs, else the one that is installed, else the one next to this command.
fn app_path(io: Io, arena: Allocator) ![]const u8 {
    const identifier = cocoa.string(bundle_identifier);
    const running = objc.send(
        Id,
        objc.class("NSRunningApplication"),
        "runningApplicationsWithBundleIdentifier:",
        .{identifier},
    );
    const workspace = objc.send(Id, objc.class("NSWorkspace"), "sharedWorkspace", .{});
    const url = if (objc.send(?Id, running, "firstObject", .{})) |app|
        objc.send(?Id, app, "bundleURL", .{})
    else
        objc.send(?Id, workspace, "URLForApplicationWithBundleIdentifier:", .{identifier});
    if (url) |found| return cocoa.string_bytes(objc.send(Id, found, "path", .{}));
    const directory = try std.process.executableDirPathAlloc(io, arena);
    return std.fs.path.resolve(arena, &.{ directory, "../Applications/mdv.app" });
}

/// An absolute path, which `open` can take neither for an option nor for a URL.
fn file_path(io: Io, arena: Allocator, argument: []const u8) ![]const u8 {
    const stat = try Io.Dir.cwd().statFile(io, argument, .{});
    if (stat.kind == .directory) return error.IsDir;
    if (std.fs.path.isAbsolute(argument)) return argument;
    const directory = try std.process.currentPathAlloc(io, arena);
    return std.fs.path.join(arena, &.{ directory, argument });
}

/// Writes standard input to a file in a new directory, because the app opens and watches files.
fn input_store(io: Io, arena: Allocator, parent: []const u8) ![]const u8 {
    var buffer: [4096]u8 = undefined;
    var reader = Io.File.stdin().reader(io, &buffer);
    const text = try reader.interface.allocRemaining(arena, .limited(markdown.source_size_max));
    var number: [8]u8 = undefined;
    io.random(&number);
    const name = try std.fmt.allocPrint(arena, "mdv-{x}", .{&number});
    const directory = try std.fs.path.join(arena, &.{ parent, name });
    try Io.Dir.createDirAbsolute(io, directory, .fromMode(0o700));
    const file = try std.fs.path.join(arena, &.{ directory, "stdin.md" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = text });
    return file;
}

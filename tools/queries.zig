//! `zig build` runs this tool to compile the highlight queries of `src/highlight_languages.zig`
//! with tree-sitter. The arguments are an output directory and the query files, in the order of
//! the language table. The tool writes an image per language and the module `highlight_queries`,
//! which embeds the images.

const std = @import("std");
const assert = std.debug.assert;
const languages = @import("highlight_languages").languages;
const Io = std.Io;

const image_words_max = 64 * 1024;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const directory = try Io.Dir.cwd().openDir(io, args[1], .{});
    var paths = args[2..];
    var module: std.ArrayList(u8) = .empty;
    try module.appendSlice(arena, "pub const images = [_][]align(4) const u8{\n");
    inline for (languages) |language| {
        var source: std.ArrayList(u8) = .empty;
        for (paths[0..language.queries.len]) |path| {
            const query = try Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
            try source.print(arena, "{s}\n", .{query});
        }
        paths = paths[language.queries.len..];

        const grammar = @extern(*const fn () callconv(.c) *const TSLanguage, .{
            .name = "tree_sitter_" ++ language.name,
        });
        const query = query_compile(language.name, grammar(), source.items);
        const image = try arena.alloc(u32, image_words_max);
        const words = query_image_write(query, image.ptr, image_words_max);
        if (words == 0) return error.ImageTooLarge;
        try directory.writeFile(io, .{
            .sub_path = language.name ++ ".query",
            .data = std.mem.sliceAsBytes(image[0..words]),
        });
        try module.print(
            arena,
            "    &struct {{ const image align(4) = @embedFile(\"{s}.query\").*; }}.image,\n",
            .{language.name},
        );
    }
    assert(paths.len == 0);
    try module.appendSlice(arena, "};\n");
    try directory.writeFile(io, .{ .sub_path = "queries.zig", .data = module.items });
}

fn query_compile(name: []const u8, grammar: *const TSLanguage, source: []const u8) *TSQuery {
    var offset: u32 = 0;
    var kind: TSQueryError = .none;
    const length: u32 = @intCast(source.len);
    return ts_query_new(grammar, source.ptr, length, &offset, &kind) orelse {
        const rest = source[offset..];
        const line = rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
        std.debug.print("The {s} query has a {t} error at \"{s}\".\n", .{ name, kind, line });
        std.process.exit(1);
    };
}

const TSLanguage = opaque {};
const TSQuery = opaque {};
const TSQueryError = enum(c_uint) { none, syntax, node_type, field, capture, structure, language };

extern fn ts_query_new(*const TSLanguage, [*]const u8, u32, *u32, *TSQueryError) ?*TSQuery;
extern fn query_image_write(*const TSQuery, [*]u32, u32) u32;

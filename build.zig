const std = @import("std");
const highlight_languages = @import("src/highlight_languages.zig").languages;

/// Frameworks that the app links. They are part of macOS.
const frameworks = [_][]const u8{
    "AppKit",
    "CoreGraphics",
    "CoreServices",
    "Foundation",
    "UniformTypeIdentifiers",
};

/// The application bundle in the install directory. nix-darwin links applications from there, and
/// the command `mdv` finds the bundle from `bin`.
const bundle = "Applications/mdv.app";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const tree_sitter = tree_sitter_library(b, target, optimize);
    const queries = queries_module(b, optimize);
    licenses_install(b);

    const exe = b.addExecutable(.{
        .name = "mdv",
        .root_module = app_module(b, "src/main.zig", target, optimize, tree_sitter, queries),
    });
    // The app links only to libraries of macOS, which it finds by their absolute paths.
    exe.each_lib_rpath = false;
    command_install(b, target, optimize);
    measure_steps(b, target, queries);

    const bundle_exe = b.addInstallArtifact(exe, .{
        .dest_dir = .{ .override = .{ .custom = bundle ++ "/Contents/MacOS" } },
    });
    // build.zig.zon holds the one version number, and the target the macOS that the app needs.
    const macos = target.result.os.version_range.semver.min;
    var plist: []const u8 = @embedFile("assets/Info.plist");
    for ([_][2][]const u8{
        .{ "@VERSION@", @import("build.zig.zon").version },
        .{ "@MACOS@", b.fmt("{d}.{d}.{d}", .{ macos.major, macos.minor, macos.patch }) },
    }) |value| {
        plist = std.mem.replaceOwned(u8, b.allocator, plist, value[0], value[1]) catch {
            @panic("OOM");
        };
    }
    const bundle_plist = b.addInstallFile(
        b.addWriteFiles().add("Info.plist", plist),
        bundle ++ "/Contents/Info.plist",
    );
    const bundle_icon = b.addInstallFile(
        b.path("assets/AppIcon.icns"),
        bundle ++ "/Contents/Resources/AppIcon.icns",
    );
    b.getInstallStep().dependOn(&bundle_exe.step);
    b.getInstallStep().dependOn(&bundle_plist.step);
    b.getInstallStep().dependOn(&bundle_icon.step);

    // The icon is drawn by a tool, and its files are committed: a build does not redraw it.
    const icon_exe = b.addExecutable(.{
        .name = "icon",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/icon.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .link_libc = true, // For `erfc`, which shapes the shadow.
        }),
    });
    const icon_run = b.addRunArtifact(icon_exe);
    icon_run.setCwd(b.path("."));
    b.step("icon", "Redraw assets/icon.png and assets/AppIcon.icns").dependOn(&icon_run.step);

    // The app runs from its bundle, so that it has the bundle's icon and document types.
    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunFile(.{ .relative = .{
        .base = .install_prefix,
        .sub_path = bundle ++ "/Contents/MacOS/mdv",
    } });
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    // The tests cover the parts that do not need a window, such as the Markdown parser, diagram
    // layout and syntax highlighting.
    const tests = b.addTest(.{
        .root_module = app_module(b, "src/root.zig", target, optimize, tree_sitter, queries),
    });
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

/// A module with everything that the app links.
fn app_module(
    b: *std.Build,
    root: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    tree_sitter: *std.Build.Step.Compile,
    queries: *std.Build.Module,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
    });
    system_link(b, module, &frameworks);
    module.linkLibrary(tree_sitter);
    module.addImport("highlight_queries", queries);
    return module;
}

fn system_link(b: *std.Build, module: *std.Build.Module, names: []const []const u8) void {
    module.linkSystemLibrary("objc", .{});
    for (names) |framework| module.linkFramework(framework, .{});
    // Zig does not search the macOS SDK on its own when it runs inside a Nix shell.
    if (b.graph.environ_map.get("SDKROOT")) |sdk| {
        module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
        module.addFrameworkPath(.{
            .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }),
        });
    }
}

/// The command `mdv`, a small program that hands files to the app.
fn command_install(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) void {
    const module = b.createModule(.{
        .root_source_file = b.path("src/command.zig"),
        .target = target,
        .optimize = optimize,
    });
    system_link(b, module, &.{"AppKit"});
    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    module.addOptions("options", options);
    const exe = b.addExecutable(.{ .name = "mdv", .root_module = module });
    exe.each_lib_rpath = false;
    b.installArtifact(exe);
}

/// Steps that run a part of the app on Markdown files. They use an optimized build whatever the
/// app is built with, because the speed of a debug build says nothing.
fn measure_steps(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    queries: *std.Build.Module,
) void {
    const optimize: std.builtin.OptimizeMode = .safe;
    const tree_sitter = tree_sitter_library(b, target, optimize);
    const app = app_module(b, "src/app.zig", target, optimize, tree_sitter, queries);
    for ([_][3][]const u8{
        .{ "speed-text", "tools/speed_text.zig", "Time the parser, the text and its layout" },
        .{ "speed-window", "tools/speed_window.zig", "Time the actions of a user in a window" },
        .{ "pictures", "tools/pictures.zig", "Hash what a window shows after each action" },
    }) |tool| {
        const exe = b.addExecutable(.{
            .name = tool[0],
            .root_module = b.createModule(.{
                .root_source_file = b.path(tool[1]),
                .target = target,
                .optimize = optimize,
            }),
        });
        exe.root_module.addImport("app", app);
        const run = b.addRunArtifact(exe);
        run.addPassthruArgs();
        b.step(tool[0], tool[2]).dependOn(&run.step);
    }
}

/// Compiles the tree-sitter runtime and the grammars of `src/highlight_languages.zig` from the
/// fetched packages.
fn tree_sitter_library(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    // Upstream C is not tested with the undefined behavior sanitizer.
    const flags = [_][]const u8{ "-std=c11", "-fno-sanitize=undefined" };
    const library = b.addLibrary(.{
        .name = "tree-sitter",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const runtime = package_path(b, "tree_sitter", "lib");
    library.root_module.addCSourceFile(.{ .file = b.path("src/query_image.c"), .flags = &flags });
    library.root_module.addIncludePath(runtime.path(b, "include"));
    library.root_module.addIncludePath(runtime.path(b, "src"));
    library.root_module.addCMacro("_POSIX_C_SOURCE", "200112L");
    library.root_module.addCMacro("_DEFAULT_SOURCE", "");
    library.root_module.addCMacro("_DARWIN_C_SOURCE", "");
    for (highlight_languages) |language| {
        const grammar = package_path(b, language.package, language.directory);
        // The grammars come with different versions of the same header.
        const include = b.fmt("-I{s}", .{grammar.path(b, "src").cwd_relative});
        const flags_grammar = flags ++ [_][]const u8{include};
        library.root_module.addCSourceFile(.{
            .file = grammar.path(b, "src/parser.c"),
            .flags = &flags_grammar,
        });
        const scanner = grammar.path(b, "src/scanner.c");
        if (std.Io.Dir.cwd().access(b.graph.io, scanner.cwd_relative, .{})) {
            library.root_module.addCSourceFile(.{ .file = scanner, .flags = &flags_grammar });
        } else |_| {}
    }
    return library;
}

/// The module `highlight_queries`: the compiled highlight query of each language.
fn queries_module(b: *std.Build, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const tool = b.addExecutable(.{
        .name = "queries",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/queries.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    tool.root_module.linkLibrary(tree_sitter_library(b, b.graph.host, optimize));
    tool.root_module.addAnonymousImport("highlight_languages", .{
        .root_source_file = b.path("src/highlight_languages.zig"),
    });
    const run = b.addRunArtifact(tool);
    const directory = run.addOutputDirectoryArg2("queries", .{});
    for (highlight_languages) |language| {
        for (language.queries) |query| {
            run.addFileArg(if (query.package) |package|
                package_path(b, package, query.path)
            else
                b.path(query.path));
        }
    }
    return b.createModule(.{ .root_source_file = directory.path(b, "queries.zig") });
}

/// A path in a fetched package. `b.dependency` would compile and run the package's build script,
/// and some grammars ship build scripts that fail under Zig 0.17. The build runner's package
/// table gives the package directory without them.
fn package_path(b: *std.Build, package: []const u8, sub_path: []const u8) std.Build.LazyPath {
    const dependencies = @import("root").dependencies;
    inline for (dependencies.root_deps) |dependency| {
        if (std.mem.eql(u8, dependency[0], package)) {
            const root = @field(dependencies.packages, dependency[1]).build_root;
            return .{ .cwd_relative = b.pathJoin(&.{ root, sub_path }) };
        }
    }
    std.debug.panic("build.zig.zon has no dependency {s}", .{package});
}

/// Installs the licenses of tree-sitter and the grammars in the bundle.
fn licenses_install(b: *std.Build) void {
    license_install(b, "tree_sitter");
    for (highlight_languages, 0..) |language, language_index| {
        const first = for (highlight_languages[0..language_index]) |previous| {
            if (std.mem.eql(u8, previous.package, language.package)) break false;
        } else true;
        if (first) license_install(b, language.package);
    }
}

fn license_install(b: *std.Build, package: []const u8) void {
    const destination = b.fmt(bundle ++ "/Contents/Resources/licenses/{s}/LICENSE", .{package});
    const install = b.addInstallFile(package_path(b, package, "LICENSE"), destination);
    b.getInstallStep().dependOn(&install.step);
}

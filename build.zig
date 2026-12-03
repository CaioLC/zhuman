const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const demo = b.option(bool, "demo", "Build the Act I demo: the game ends on the thank-you after Act I") orelse false;
    // `-Doptimize` and `--release` choose as usual; with neither, the demo builds `safe`, as
    // `dist` does, and the full game `debug`.
    const optimize = b.option(std.builtin.Optimize, "optimize", "Prioritize performance, safety, or binary size (default: debug; safe for the demo)") orelse switch (b.graph.release_mode) {
        .off => if (demo) std.builtin.Optimize.safe else .debug,
        .any, .safe => .safe,
        .fast => .fast,
        .small => .small,
    };

    const game = addGame(b, .{ .target = target, .optimize = optimize, .demo = demo });
    const sdl3 = game.sdl3;
    const ui_mod = game.ui_mod;
    const ecs_mod = game.ecs_mod;
    const ha_mod = game.ha_mod;
    const exe_mod = game.exe_mod;
    const exe = game.exe;
    b.installArtifact(exe);

    // `zig build dist`: the Act I demo as one file per platform under `zig-out/dist/`, ready to
    // hand to someone, and beside them the archives that are handed out. Each executable is a
    // release build that needs nothing beside it at runtime (the roster, the typeface and the
    // images are compiled in, `src/assets.zig`). The typeface's license sits in the same folder
    // and in every archive because SIL OFL 1.1 §2 has it travel with the font (provenance:
    // `docs/fonts.md`); so do the roster's files and `assets/MODDING.txt`, the player's guide to
    // editing them. The archives are packed by `tools/pack.zig` from the executables this
    // same step builds, so they cannot fall behind them. A macOS build links Apple's frameworks,
    // which SDL's build takes from the SDK on the machine only for the machine's own CPU, so the
    // macOS file is built on a Mac only, and for that Mac's architecture (arm64 on Apple
    // silicon, x86_64 on Intel).
    const dist_step = b.step("dist", "Package the Act I demo for Windows and Linux (and macOS, on a Mac) into zig-out/dist/, with the hand-out archives");
    const dist_dir: std.Build.InstallDir = .{ .custom = "dist" };
    // What travels beside the executables, at the same path in the folder and in each archive:
    // the license, and the roster with its guide, so a player can mod the game (the game reads
    // `assets/roster/` from its working directory, `src/sim/data/roster.zig`).
    const beside = [_]Beside{
        .{ .name = "JetBrainsMono-OFL.txt", .path = "assets/fonts/JetBrainsMono-OFL.txt" },
        .{ .name = "MODDING.txt", .path = "assets/MODDING.txt" },
    } ++ roster_beside;
    for (beside) |f| dist_step.dependOn(&b.addInstallFileWithDir(b.path(f.path), dist_dir, f.name).step);
    const pack = b.addExecutable(.{
        .name = "pack",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/pack.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
        .use_llvm = true,
    });
    const everywhere = [_]DistArchive{
        .{ .file = "HumanAction-demo-windows.zip", .format = "zip", .targets = &.{
            .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu }, .file = "HumanAction-demo-windows-x86_64.exe" },
        } },
        .{ .file = "HumanAction-demo-linux.tar.gz", .format = "tgz", .targets = &.{
            .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu }, .file = "HumanAction-demo-linux-x86_64" },
        } },
    };
    const on_apple_silicon = [_]DistArchive{
        .{ .file = "HumanAction-demo-macos.tar.gz", .format = "tgz", .targets = &.{
            .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .macos }, .file = "HumanAction-demo-macos-arm64" },
        } },
    };
    const on_an_intel_mac = [_]DistArchive{
        .{ .file = "HumanAction-demo-macos.tar.gz", .format = "tgz", .targets = &.{
            .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .macos }, .file = "HumanAction-demo-macos-x86_64" },
        } },
    };
    const host = b.graph.host.result;
    const mac_archives: []const DistArchive = if (host.os.tag != .macos) &.{} else if (host.cpu.arch == .aarch64) &on_apple_silicon else &on_an_intel_mac;
    for ([_][]const DistArchive{ &everywhere, mac_archives }) |group| for (group) |archive| {
        // pack <format> <output> (<name> <mode> <input>)...: the executables at the archive's
        // root with the executable bit, then what travels beside them.
        const run_pack = b.addRunArtifact(pack);
        run_pack.addArg(archive.format);
        const packed_archive = run_pack.addOutputFileArg(archive.file);
        for (archive.targets) |t| {
            const packed_game = addGame(b, .{
                .target = b.resolveTargetQuery(t.query),
                .optimize = .safe,
                .demo = true,
                .strip = true,
            });
            const bin = packed_game.exe.getEmittedBin();
            dist_step.dependOn(&b.addInstallFileWithDir(bin, dist_dir, t.file).step);
            run_pack.addArgs(&.{ t.file, "755" });
            run_pack.addFileArg(bin);
        }
        for (beside) |f| {
            run_pack.addArgs(&.{ f.name, "644" });
            run_pack.addFileArg(b.path(f.path));
        }
        dist_step.dependOn(&b.addInstallFileWithDir(packed_archive, dist_dir, archive.file).step);
    };

    // Run App
    const run_exe = b.addRunArtifact(exe);
    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_exe.step);

    // Unit tests
    const unit_tests = b.addTest(.{ .root_module = ha_mod, .use_llvm = true });
    const run_unit_tests = b.addRunArtifact(unit_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);

    // The archive packer `dist` runs (`tools/pack.zig`).
    const pack_tests = b.addTest(.{ .root_module = pack.root_module, .use_llvm = true });
    test_step.dependOn(&b.addRunArtifact(pack_tests).step);

    // Game-content tests. `src/pages/` sits outside the `ha` library (it imports `ha` and
    // `main.zig`), so its test blocks need a root of their own: the executable module. The
    // one `test` step runs both binaries.
    const page_tests = b.addTest(.{ .root_module = exe_mod, .use_llvm = true });
    const run_page_tests = b.addRunArtifact(page_tests);
    test_step.dependOn(&run_page_tests.step);

    // UI-layer unit tests: the reusable engine + host binding (features/draw/compositions)
    // in isolation, without game content. See `src/test_ui.zig`.
    const ui_test_mod = b.createModule(.{
        .root_source_file = b.path("src/test_ui.zig"),
        .target = target,
        .optimize = optimize,
    });
    ui_test_mod.addImport("sdl3", sdl3.module("sdl3"));
    ui_test_mod.addImport("ui", ui_mod);
    // `res.zig` embeds `sim/res.zig`, which carries the authored roster and the event store, and
    // decodes the embedded images, and the UI tests compile `res.zig`, so the roster files, the
    // asset files and the `ecs` package resolve here too.
    ui_test_mod.addImport("ecs", ecs_mod);
    embed(b, ui_test_mod, &roster_files);
    embed(b, ui_test_mod, &asset_files);
    const ui_tests = b.addTest(.{ .root_module = ui_test_mod, .use_llvm = true });
    const run_ui_tests = b.addRunArtifact(ui_tests);

    const test_ui_step = b.step("test-ui", "Run UI-layer unit tests (engine + host binding, minus game content)");
    test_ui_step.dependOn(&run_ui_tests.step);

    // The engines' own tests, from their packages' modules, in both test steps.
    const engine_tests = b.addTest(.{ .root_module = ui_mod, .use_llvm = true });
    const run_engine_tests = b.addRunArtifact(engine_tests);
    test_step.dependOn(&run_engine_tests.step);
    test_ui_step.dependOn(&run_engine_tests.step);

    const ecs_tests = b.addTest(.{ .root_module = ecs_mod, .use_llvm = true });
    const run_ecs_tests = b.addRunArtifact(ecs_tests);
    test_step.dependOn(&run_ecs_tests.step);
    test_ui_step.dependOn(&run_ecs_tests.step);

    // The simulation alone (`src/sim/root.zig`): the sim files and the `ecs` package, with no
    // `sdl3`, no `ui` and no `ha`, so a sim file that reaches the host stops compiling here.
    // `test` does not depend on it: the same tests already run under `ha_mod`.
    const sim_test_mod = b.createModule(.{
        .root_source_file = b.path("src/sim/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    sim_test_mod.addImport("ecs", ecs_mod);
    embed(b, sim_test_mod, &roster_files);
    const sim_tests = b.addTest(.{ .root_module = sim_test_mod, .use_llvm = true });
    const run_sim_tests = b.addRunArtifact(sim_tests);

    const test_sim_step = b.step("test-sim", "Run the simulation's unit tests alone (src/ecs + the sim files, no UI host, no SDL)");
    test_sim_step.dependOn(&run_sim_tests.step);
    test_sim_step.dependOn(&run_ecs_tests.step);
}

const DistTarget = struct { query: std.Target.Query, file: []const u8 };

/// One hand-out archive of `zig build dist`: `format` is `tools/pack.zig`'s (`zip` or `tgz`).
const DistArchive = struct { file: []const u8, format: []const u8, targets: []const DistTarget };

/// A file under `assets/` compiled into a module: `name` is what `@embedFile` asks for.
const Embedded = struct { name: []const u8, path: []const u8 };

/// The authored roster (`src/sim/data/roster.zig`): the game carries its content, and the
/// parser runs over the same bytes a dev build reads from `assets/roster/`.
const roster_files = [_]Embedded{
    .{ .name = "actions.zon", .path = "assets/roster/actions.zon" },
    .{ .name = "goods.zon", .path = "assets/roster/goods.zon" },
    .{ .name = "technologies.zon", .path = "assets/roster/technologies.zon" },
};

/// A file `zig build dist` ships beside the executables: `name` is its path in the folder and
/// in each archive, `path` its source in the repository.
const Beside = struct { name: []const u8, path: []const u8 };

/// The roster's files as they travel in `zig build dist`: at their repository path, which is
/// where the game looks for them from its working directory.
const roster_beside = blk: {
    var files: [roster_files.len]Beside = undefined;
    for (roster_files, &files) |r, *f| f.* = .{ .name = r.path, .path = r.path };
    break :blk files;
};

/// What the game draws with (`src/assets.zig`): the typeface and the images.
const asset_files = [_]Embedded{
    .{ .name = "JetBrainsMonoNL-Regular.ttf", .path = "assets/fonts/JetBrainsMonoNL-Regular.ttf" },
    .{ .name = "icons.png", .path = "assets/icons.png" },
    .{ .name = "dist_normal.svg", .path = "assets/svg/dist_normal.svg" },
    .{ .name = "dist_poisson.svg", .path = "assets/svg/dist_poisson.svg" },
    .{ .name = "dist_uniform.svg", .path = "assets/svg/dist_uniform.svg" },
    .{ .name = "dist_exponential.svg", .path = "assets/svg/dist_exponential.svg" },
    .{ .name = "dist_fixed.svg", .path = "assets/svg/dist_fixed.svg" },
};

fn embed(b: *std.Build, mod: *std.Build.Module, files: []const Embedded) void {
    for (files) |f| mod.addAnonymousImport(f.name, .{ .root_source_file = b.path(f.path) });
}

const GameOptions = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    /// The Act I demo: the game ends on the thank-you after the Act I curtain instead of
    /// crossing into Act II. The host reads it once into `Resources.demo`.
    demo: bool,
    strip: ?bool = null,
};

const Game = struct {
    exe: *std.Build.Step.Compile,
    exe_mod: *std.Build.Module,
    ha_mod: *std.Build.Module,
    ui_mod: *std.Build.Module,
    ecs_mod: *std.Build.Module,
    sdl3: *std.Build.Dependency,
};

/// The game for one target: SDL, the two engine packages, the library and the executable.
fn addGame(b: *std.Build, opts: GameOptions) Game {
    const target = opts.target;
    const optimize = opts.optimize;

    // The options are zig-sdl3's: SDL_ttf for text, SDL_image with the three formats in use.
    const sdl3 = b.dependency("sdl3", .{
        .target = target,
        .optimize = optimize,
        .ext_image = true,
        .ext_ttf = true,
        .image_enable_bmp = true,
        .image_enable_png = true,
        .image_enable_svg = true,
    });

    // The UI engine is a package of its own (`src/ui/build.zig.zon`), named in `build.zig.zon`
    // as a path dependency. The library and the UI tests import it as the module `ui`; a
    // relative import into `src/ui/` would put an engine file in two modules, which Zig refuses.
    const ui_mod = b.dependency("ui", .{ .target = target, .optimize = optimize }).module("ui");
    // The ECS engine is a package the same way (`src/ecs/build.zig.zon`), imported as `ecs`;
    // `src/sim/ecs.zig` instantiates it over this game's types.
    const ecs_mod = b.dependency("ecs", .{ .target = target, .optimize = optimize }).module("ecs");

    const ha_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = opts.strip,
    });
    ha_mod.addImport("sdl3", sdl3.module("sdl3"));
    ha_mod.addImport("ui", ui_mod);
    ha_mod.addImport("ecs", ecs_mod);
    embed(b, ha_mod, &roster_files);
    embed(b, ha_mod, &asset_files);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = opts.strip,
    });
    exe_mod.addImport("ha", ha_mod);
    exe_mod.addImport("ecs", ecs_mod);

    const build_options = b.addOptions();
    build_options.addOption(bool, "demo", opts.demo);
    exe_mod.addOptions("build_options", build_options);

    const exe = b.addExecutable(.{
        .name = "human_action",
        .root_module = exe_mod,
        .use_llvm = true,
    });
    // A release build on Windows is a window with no console behind it; a debug build keeps
    // the console, where `std.log` writes.
    if (target.result.os.tag == .windows and optimize != .debug) exe.subsystem = .windows;

    return .{ .exe = exe, .exe_mod = exe_mod, .ha_mod = ha_mod, .ui_mod = ui_mod, .ecs_mod = ecs_mod, .sdl3 = sdl3 };
}

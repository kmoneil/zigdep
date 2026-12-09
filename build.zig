const std = @import("std");
const zon = @import("build.zig.zon");

// No dependencies, by design: std.zig.Ast, the compiler's own parser, is the
// only parser. Held here so that adding one is a decision made in this file
// rather than a line that slips into build.zig.zon.
comptime {
    if (@typeInfo(@TypeOf(zon.dependencies)).@"struct".field_names.len != 0) {
        @compileError("zigdep has no dependencies, by design: build.zig.zon's .dependencies must stay empty");
    }
}

/// What a GitHub release carries: one binary per platform the tests run on,
/// named as kmoneil's other tools name theirs.
const release_targets = [_]struct { query: std.Target.Query, name: []const u8 }{
    .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .linux }, .name = "zigdep-linux-amd64" },
    .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .linux }, .name = "zigdep-linux-arm64" },
    .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .macos }, .name = "zigdep-darwin-amd64" },
    .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .macos }, .name = "zigdep-darwin-arm64" },
    .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .windows }, .name = "zigdep-windows-amd64.exe" },
    .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .windows }, .name = "zigdep-windows-arm64.exe" },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // `zigdep --version` prints build.zig.zon's version.
    const options = b.addOptions();
    options.addOption([]const u8, "version", zon.version);

    const exe = b.addExecutable(.{ .name = "zigdep", .root_module = zigdepModule(b, target, optimize, options) });
    b.installArtifact(exe);

    // `zig build run -- <path>...`
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run zigdep on the given paths").dependOn(&run.step);

    // zigdep over its own source, against the std of the Zig that builds
    // it: it uses no name that Zig has deprecated. `zig build test` runs
    // it too, every time.
    const self = b.addRunArtifact(exe);
    self.setCwd(b.path("."));
    self.addArgs(&.{ "src", "build.zig", "test/case_root.zig", "--zig-exe", b.graph.zig_exe });
    self.has_side_effects = true;
    b.step("self", "Run zigdep over its own source").dependOn(&self.step);

    // zigvet (github.com/kmoneil/zigvet), a program on the PATH: code that
    // compiles and is wrong fails the build. It runs every time, as what it
    // reads is not among the step's inputs. `zig build test` runs it too.
    const lint = b.addSystemCommand(&.{ "zigvet", "src", "build.zig" });
    lint.setCwd(b.path("."));
    lint.has_side_effects = true;
    b.step("lint", "Run zigvet over src/ and build.zig (zigvet, from the PATH)").dependOn(&lint.step);

    // gnarl (github.com/kmoneil/gnarl), a program on the PATH: a function
    // newly over a critical complexity limit, or worse than
    // complexity.baseline, fails the build. complexity.zon gives the
    // classes and the gnarl release the code is judged by.
    const complexity = b.addSystemCommand(&.{ "gnarl", "--check", "." });
    complexity.setCwd(b.path("."));
    complexity.has_side_effects = true;
    b.step("complexity", "Fail a function newly over its complexity limit (gnarl, from the PATH)").dependOn(&complexity.step);

    // `zig fmt --check`. `zig build test` runs it too, so a file zig fmt
    // would change fails here rather than first in CI. One case is left
    // out: it holds the builtin functions zig fmt rewrites, which is what
    // it is a case of. So are the cases of syntax that no longer parses.
    const fmt = b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src"), b.path("test") },
        .exclude_paths = &.{ b.path("test/cases/deprecated/builtins.zig"), b.path("test/cases/removed/syntax") },
        .check = true,
    });
    b.step("fmt", "Fail if zig fmt would change a file").dependOn(&fmt.step);

    // The tests run zigdep itself, to see what it prints and how it exits,
    // so they need its path, and run every time rather than be cached on
    // the test binary alone.
    const test_options = b.addOptions();
    test_options.addOption([]const u8, "zig_exe", b.graph.zig_exe);
    test_options.addOptionPath("zigdep_exe", exe.getEmittedBin());
    // The Zig the console blocks of the README and of docs/ are written
    // for: under another, the test that runs them is skipped.
    test_options.addOption([]const u8, "minimum_zig_version", zon.minimum_zig_version);
    // `zig build test -Dupdate`: a golden list that no longer matches is
    // rewritten to what zigdep reads, to be read as a diff before it is
    // committed.
    test_options.addOption(bool, "update", b.option(bool, "update", "Rewrite the golden lists that no longer match") orelse false);
    const test_module = zigdepModule(b, target, optimize, options);
    test_module.addOptions("test_options", test_options);
    const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = test_module }));
    run_tests.setCwd(b.path("."));
    run_tests.has_side_effects = true;
    const test_step = b.step("test", "Run the tests, zigdep and zigvet over src/, gnarl's check and zig fmt --check");
    test_step.dependOn(&run_tests.step);
    test_step.dependOn(&self.step);
    test_step.dependOn(&lint.step);
    test_step.dependOn(&complexity.step);
    test_step.dependOn(&fmt.step);

    // `zig build history`: the table of what each release's std had, read
    // from what tools/fetch-std put in _std/. `zig build history -- --stats`
    // says per release what was read.
    const history_gen = b.addExecutable(.{
        .name = "history-gen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/history_gen.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    const history = b.addRunArtifact(history_gen);
    history.setCwd(b.path("."));
    history.addArgs(&.{ "_std", "tools/zig-versions.zon", "src/history.bin" });
    history.addPassthruArgs();
    history.has_side_effects = true;
    b.step("history", "Read every release's std in _std/ into the history table").dependOn(&history.step);
    // `zig build history-check`: fails when src/history.bin is not what
    // _std/ gives, for CI to hold the committed table to its sources.
    const history_check = b.addRunArtifact(history_gen);
    history_check.setCwd(b.path("."));
    history_check.addArgs(&.{ "_std", "tools/zig-versions.zon", "src/history.bin", "--check" });
    history_check.has_side_effects = true;
    b.step("history-check", "Fail when src/history.bin is not what _std/ gives").dependOn(&history_check.step);

    // `zig build golden -- <zig exe> <out dir>`: the golden list for the std
    // of another Zig, read by this build: tools/new-zig reads a new
    // release's with it before zigdep builds with that Zig.
    const golden_gen = b.addExecutable(.{
        .name = "golden-gen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/golden_gen.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    const golden = b.addRunArtifact(golden_gen);
    golden.setCwd(b.path("."));
    golden.addPassthruArgs();
    golden.has_side_effects = true;
    b.step("golden", "Write the golden list for another Zig's std (args: <zig exe> <out dir>)").dependOn(&golden.step);

    // `zig build release`: every release binary, built safe so the checks
    // that make a crash a report rather than a wrong answer stay in, into
    // zig-out/release/.
    const release = b.step("release", "Build the release binaries into zig-out/release/");
    for (release_targets) |release_target| {
        const release_exe = b.addExecutable(.{
            .name = "zigdep",
            .root_module = zigdepModule(b, b.resolveTargetQuery(release_target.query), .safe, options),
        });
        // Stripped, so the same tag gives the same bytes on any machine:
        // the debug info holds the absolute paths of the checkout and the
        // caches.
        release_exe.root_module.strip = true;
        const install = b.addInstallArtifact(release_exe, .{
            .dest_dir = .{ .override = .{ .custom = "release" } },
            .dest_sub_path = release_target.name,
            .pdb_dir = .disabled,
        });
        release.dependOn(&install.step);
    }
}

fn zigdepModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    options: *std.Build.Step.Options,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addOptions("build_options", options);
    return module;
}

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const exe = b.addExecutable(.{ .name = "sleepycat", .root_module = mod });
    if (target.result.abi.isAndroid()) {
        exe.pie = true;
        exe.linkage = .dynamic;
        exe.link_z_max_page_size = 16384;
        const prefix = b.graph.environ_map.get("PREFIX") orelse "/data/data/com.termux/files/usr";
        mod.addLibraryPath(b.graph.cwdRelativePath("/system/lib64"));
        mod.addLibraryPath(b.graph.cwdRelativePath(b.fmt("{s}/lib", .{prefix})));
        if (std.Io.Dir.cwd().access(b.graph.io, "libc.txt", .{})) |_| {
            exe.setLibCFile(b.path("libc.txt"));
        } else |_| {}
        exe.bundle_compiler_rt = false;
        const clang_base = b.fmt("{s}/lib/clang", .{prefix});
        var best_rt_dir: ?[]const u8 = null;
        var best_ver: u32 = 0;
        if (std.Io.Dir.openDirAbsolute(b.graph.io, clang_base, .{ .iterate = true })) |tmp| {
            var dir = tmp;
            defer dir.close(b.graph.io);
            var it = dir.iterate();
            while (it.next(b.graph.io) catch null) |entry| {
                if (entry.kind != .directory) continue;
                const ver = std.fmt.parseInt(u32, entry.name, 10) catch continue;
                const rt_dir = b.fmt("{s}/{s}/lib/linux", .{ clang_base, entry.name });
                var rt_dir_obj = std.Io.Dir.openDirAbsolute(b.graph.io, rt_dir, .{}) catch continue;
                defer rt_dir_obj.close(b.graph.io);
                rt_dir_obj.access(b.graph.io, "libclang_rt.builtins-aarch64-android.a", .{}) catch continue;
                if (ver >= best_ver) {
                    best_ver = ver;
                    best_rt_dir = rt_dir;
                }
            }
            if (best_rt_dir) |d| {
                mod.addLibraryPath(b.graph.cwdRelativePath(d));
                mod.linkSystemLibrary("clang_rt.builtins-aarch64-android", .{});
            }
        } else |_| {}
    }
    if (target.result.os.tag == .windows) {
        exe.root_module.linkSystemLibrary("user32", .{});
        exe.root_module.linkSystemLibrary("gdi32", .{});
    }
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    const run_step = b.step("run", "Run sleepycat");
    run_step.dependOn(&run.step);
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("tests/bench.zig"),
        .target = target,
        .optimize = optimize,
    });
    bench_mod.addImport("page_mod", mod);
    const bench = b.addExecutable(.{ .name = "bench", .root_module = bench_mod });
    const bench_run = b.addRunArtifact(bench);
    const bench_step = b.step("bench", "Run benchmarks");
    bench_step.dependOn(&bench_run.step);
    const f11_mod = b.createModule(.{
        .root_source_file = b.path("tests/f11_runner.zig"),
        .target = target,
        .optimize = optimize,
    });
    f11_mod.addImport("page_mod", mod);
    const f11 = b.addExecutable(.{ .name = "f11", .root_module = f11_mod });
    b.installArtifact(f11);
    const f11_run = b.addRunArtifact(f11);
    const suite_path = b.option([]const u8, "test262", "path to test262 checkout");
    if (suite_path) |s| {
        f11_run.addArg("--suite");
        f11_run.addArg(s);
    }
    if (b.option([]const u8, "f11-filter", "test path substring filter")) |s| {
        f11_run.addArg("--filter");
        f11_run.addArg(s);
    }
    if (b.option(usize, "f11-limit", "max tests to run")) |n| {
        f11_run.addArg("--limit");
        f11_run.addArg(b.fmt("{d}", .{n}));
    }
    const f11_step = b.step("f11", "Run test262 conformance harness");
    f11_step.dependOn(&f11_run.step);
    const wpt_mod = b.createModule(.{
        .root_source_file = b.path("tests/wpt_runner.zig"),
        .target = target,
        .optimize = optimize,
    });
    wpt_mod.addImport("page_mod", mod);
    const wpt = b.addExecutable(.{ .name = "wpt", .root_module = wpt_mod });
    b.installArtifact(wpt);
    const wpt_step = b.step("wpt", "Build WPT conformance harness runner");
    wpt_step.dependOn(&wpt.step);
    const test_no_exec = b.option(bool, "test-no-exec", "Compile tests without running them") orelse false;
    const tests = b.addTest(.{ .root_module = mod });
    const smoke_mod = b.createModule(.{
        .root_source_file = b.path("tests/render_smoke.zig"),
        .target = target,
        .optimize = optimize,
    });
    smoke_mod.addImport("page_mod", mod);
    const smoke = b.addExecutable(.{ .name = "render_smoke", .root_module = smoke_mod });
    const smoke_run = b.addRunArtifact(smoke);
    const smoke_step = b.step("smoke", "Run render smoke test");
    smoke_step.dependOn(&smoke_run.step);
    const test_step = b.step("test", "Run unit tests");
    if (test_no_exec) {
        b.installArtifact(tests);
        b.installArtifact(smoke);
        test_step.dependOn(&tests.step);
        test_step.dependOn(&smoke.step);
        test_step.dependOn(b.getInstallStep());
    } else {
        const test_run = b.addRunArtifact(tests);
        test_step.dependOn(&test_run.step);
        test_step.dependOn(&smoke_run.step);
    }
}

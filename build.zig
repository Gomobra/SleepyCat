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
        const prefix = b.graph.environ_map.get("PREFIX") orelse "/data/data/com.termux/files/usr";
        mod.addLibraryPath(b.graph.cwdRelativePath("/system/lib64"));
        mod.addLibraryPath(b.graph.cwdRelativePath(b.fmt("{s}/lib", .{prefix})));
        if (std.Io.Dir.cwd().access(b.graph.io, "libc.txt", .{})) |_| {
            exe.setLibCFile(b.path("libc.txt"));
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
    const test_no_exec = b.option(bool, "test-no-exec", "Compile tests without running them") orelse false;
    const tests = b.addTest(.{ .root_module = mod });
    const test_step = b.step("test", "Run unit tests");
    if (test_no_exec) {
        b.installArtifact(tests);
        test_step.dependOn(&tests.step);
        test_step.dependOn(b.getInstallStep());
    } else {
        const test_run = b.addRunArtifact(tests);
        test_step.dependOn(&test_run.step);
    }
}

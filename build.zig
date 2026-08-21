const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // A statusline is startup-cost bound, so plain `zig build` should hand you
    // the fast binary rather than a debug one. Note that naming a preferred
    // mode replaces `-Doptimize=<mode>` with `-Drelease=true|false`.
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });

    const root = b.createModule(.{
        .root_source_file = b.path("statusline.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{ .name = "statusline", .root_module = root });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Build and run (feed it session JSON on stdin)").dependOn(&run.step);

    // Unit tests run with safety checks on regardless of how the exe is built;
    // ReleaseFast would compile out the overflow and bounds checks that make a
    // failing test say something useful.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("statusline.zig"),
        .target = target,
        .optimize = .Debug,
    });
    const unit = b.addRunArtifact(b.addTest(.{ .root_module = test_mod }));
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&unit.step);

    const smoke = b.addSystemCommand(&.{ "sh", "test/smoke.sh" });
    smoke.addArtifactArg(exe);
    smoke.step.dependOn(b.getInstallStep());
    b.step("smoke", "Run the end-to-end smoke test").dependOn(&smoke.step);
    test_step.dependOn(&smoke.step);

    // Guards the settings.json merge in install.sh — the only code here that
    // writes to a file someone else owns.
    const install_test = b.addSystemCommand(&.{ "sh", "test/install-test.sh" });
    test_step.dependOn(&install_test.step);
}

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // A statusline is startup-cost bound, so the default is the fast one.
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

    const unit = b.addRunArtifact(b.addTest(.{ .root_module = root }));
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&unit.step);

    const smoke = b.addSystemCommand(&.{ "sh", "test/smoke.sh" });
    smoke.addArtifactArg(exe);
    smoke.step.dependOn(b.getInstallStep());
    b.step("smoke", "Run the end-to-end smoke test").dependOn(&smoke.step);
    test_step.dependOn(&smoke.step);
}

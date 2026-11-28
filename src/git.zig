//! Git without git. Nothing here imports the segment layer, so it can be used
//! from anywhere that has an arena and an `Io`.

const std = @import("std");

/// Branch name straight out of `.git/HEAD`. Forking `git symbolic-ref` costs
/// more CPU than this entire program, for a string sitting in a file.
pub fn readBranch(arena: std.mem.Allocator, io: std.Io, start: []const u8) ?[]const u8 {
    var p = start;
    while (true) {
        var git_dir: []const u8 = std.fs.path.join(arena, &.{ p, ".git" }) catch return null;

        // In a worktree or submodule, .git is a file: "gitdir: /real/path".
        if (std.Io.Dir.cwd().readFileAlloc(io, git_dir, arena, .limited(4096))) |body| {
            if (std.mem.indexOfScalar(u8, body, ':')) |i| {
                git_dir = std.mem.trim(u8, body[i + 1 ..], " \n\r\t");
            }
        } else |_| {}

        const head_path = std.fs.path.join(arena, &.{ git_dir, "HEAD" }) catch return null;
        if (std.Io.Dir.cwd().readFileAlloc(io, head_path, arena, .limited(4096))) |head| {
            const t = std.mem.trim(u8, head, " \n\r\t");
            const prefix = "ref: refs/heads/";
            if (std.mem.startsWith(u8, t, prefix)) return t[prefix.len..];
            return if (t.len > 7) t[0..7] else t; // detached: short sha
        } else |_| {}

        p = std.fs.path.dirname(p) orelse return null;
    }
}

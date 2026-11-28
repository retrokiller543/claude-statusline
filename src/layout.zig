//! Lays segments out into lines.

const std = @import("std");
const segments = @import("segments.zig");
const draw = @import("draw.zig");

/// Per-line chrome. Deliberately not exposed as a flag: nobody retunes the
/// separator, and putting it in the spec would make the spec ugly for everyone
/// to serve nobody. Lines past the last entry reuse it.
pub const LineStyle = struct { prefix: []const u8, sep: []const u8 };

pub const line_styles = [_]LineStyle{
    .{ .prefix = "", .sep = " | " },
    .{ .prefix = "⤷ ", .sep = " · " },
    .{ .prefix = "⚙ ", .sep = " · " },
};

/// Renders the whole layout. The trick that makes optional segments free: mark
/// the write position, speculatively emit the separator, run the segment, and
/// rewind over both if the segment turned out to have nothing to say. Falls
/// out of that for free: no orphan separators, and a line whose segments are
/// all empty produces no blank line at all.
pub fn render(c: *segments.Ctx) !void {
    const o = c.out;
    const out = o.w;
    if (o.opt.err) |msg| {
        try draw.fg(o, o.p.red, msg);
        try out.writeByte('\n');
    }

    var lines = std.mem.splitScalar(u8, o.opt.layout, '/');
    var li: usize = 0;
    while (lines.next()) |line| : (li += 1) {
        const st = line_styles[@min(li, line_styles.len - 1)];
        const line_mark = out.end;
        try draw.fg(o, o.p.dim, st.prefix);

        var first = true;
        var segs = std.mem.splitScalar(u8, line, ',');
        while (segs.next()) |raw| {
            const name = std.mem.trim(u8, raw, " \t");
            if (name.len == 0) continue;

            const mark = out.end;
            if (!first) try draw.fg(o, o.p.dim, st.sep);
            const after_sep = out.end;

            if (std.meta.stringToEnum(segments.Seg, name)) |seg| {
                segments.draw(c, seg) catch {};
            } else {
                try draw.fg(o, o.p.red, try std.fmt.bufPrint(&c.buf, "?{s}", .{name}));
            }

            if (out.end == after_sep) out.end = mark else first = false;
        }

        if (first) out.end = line_mark else try out.writeByte('\n');
    }
}

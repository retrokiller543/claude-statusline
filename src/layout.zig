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

        // Only the first `>` splits; anything after it belongs to the right group.
        const split = std.mem.indexOfScalar(u8, line, '>');
        const left = if (split) |at| line[0..at] else line;

        var first = true;
        try group(c, st, left, &first);

        if (split) |at| {
            const mark = out.end;
            var right_first = true;
            try group(c, st, line[at + 1 ..], &right_first);
            if (right_first) {
                out.end = mark;
            } else {
                const right_len = out.end - mark;
                const left_w = draw.visibleWidth(out.buffer[line_mark..mark]);
                const right_w = draw.visibleWidth(out.buffer[mark..out.end]);
                if (rightPad(left_w, right_w, o.opt.columns, o.opt.right_margin)) |n| {
                    try out.splatByteAll(' ', n);
                } else if (!first) {
                    try draw.fg(o, o.p.dim, st.sep);
                }
                // [right | inserted] -> [inserted | right]
                std.mem.rotate(u8, out.buffer[mark..out.end], right_len);
                first = false;
            }
        }

        if (first) out.end = line_mark else try out.writeByte('\n');
    }
}

/// One comma-separated run of segments. `first` is cleared once anything has
/// been written, which is also how the caller learns the group was empty.
fn group(c: *segments.Ctx, st: LineStyle, spec: []const u8, first: *bool) !void {
    const o = c.out;
    const out = o.w;
    var segs = std.mem.splitScalar(u8, spec, ',');
    while (segs.next()) |raw| {
        const name = std.mem.trim(u8, raw, " \t");
        if (name.len == 0) continue;

        const mark = out.end;
        if (!first.*) try draw.fg(o, o.p.dim, st.sep);
        const after_sep = out.end;

        if (std.meta.stringToEnum(segments.Seg, name)) |seg| {
            segments.draw(c, seg) catch {};
        } else {
            try draw.fg(o, o.p.red, try std.fmt.bufPrint(&c.buf, "?{s}", .{name}));
        }

        if (out.end == after_sep) out.end = mark else first.* = false;
    }
}

/// Spaces to put before the right group so it ends at `columns - 4 - margin`
/// (the client reserves 4 columns of its own), or null when there is no width
/// to align to or the two groups would not fit with a gap between them.
pub fn rightPad(left_w: usize, right_w: usize, columns: ?usize, margin: usize) ?usize {
    const cols = columns orelse return null;
    if (cols < 4 + margin) return null;
    const target = cols - 4 - margin;
    if (left_w + 1 + right_w > target) return null;
    return target - left_w - right_w;
}

test rightPad {
    try std.testing.expectEqual(@as(?usize, 66), rightPad(20, 10, 100, 0)); // 100-4-20-10
    try std.testing.expectEqual(@as(?usize, 62), rightPad(20, 10, 100, 4));
    try std.testing.expectEqual(@as(?usize, null), rightPad(20, 10, null, 0));
    try std.testing.expectEqual(@as(?usize, null), rightPad(20, 10, 0, 0)); // no underflow
    try std.testing.expectEqual(@as(?usize, null), rightPad(20, 10, 3, 0));
    try std.testing.expectEqual(@as(?usize, null), rightPad(80, 20, 100, 0)); // doesn't fit
}

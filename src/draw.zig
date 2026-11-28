//! Rendering primitives: everything that turns a number into colored bytes.
//! Each takes an `Out`, so the palette, bar shape and destination travel with
//! the call instead of living in module-level variables.

const std = @import("std");
const theme = @import("theme.zig");
const options = @import("options.zig");
const forge = @import("pr/forge.zig");

/// Where output goes and how it looks.
pub const Out = struct {
    w: *std.Io.Writer,
    p: theme.Palette,
    opt: *const options.Opt,
};

pub fn fg(o: Out, c: theme.Rgb, s: []const u8) !void {
    if (s.len == 0) return;
    try o.w.print("\x1b[38;2;{d};{d};{d}m{s}\x1b[0m", .{ c.r, c.g, c.b, s });
}

/// OSC 8 hyperlink around colored text. Terminals without support print the
/// text alone.
pub fn link(o: Out, url: []const u8, text_color: theme.Rgb, text: []const u8) !void {
    if (!forge.safeUrl(url)) return fg(o, text_color, text);
    try o.w.print("\x1b]8;;{s}\x1b\\", .{url});
    try fg(o, text_color, text);
    try o.w.writeAll("\x1b]8;;\x1b\\");
}

/// Terminal columns the bytes occupy: escape sequences (CSI, OSC) take none,
/// every codepoint takes one, except emoji-presentation ones, which take two.
pub fn visibleWidth(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len) {
            if (s[i + 1] == '[') {
                i += 2;
                while (i < s.len and (s[i] < 0x40 or s[i] > 0x7e)) i += 1;
                i += 1;
            } else if (s[i + 1] == ']') {
                i += 2;
                while (i < s.len) {
                    if (s[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                    i += 1;
                }
            } else i += 2;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + n, s.len);
        const cp = std.unicode.utf8Decode(s[i..end]) catch 0xfffd;
        w += if (isZeroWidth(cp)) 0 else if (isWide(cp)) 2 else 1;
        i = end;
    }
    return w;
}

/// Combining marks, joiners and variation selectors: they ride on the
/// previous cell.
fn isZeroWidth(cp: u21) bool {
    return switch (cp) {
        0x0300...0x036F, 0x1160...0x11FF, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x20D0...0x20FF => true,
        0x200B...0x200F, 0xFE00...0xFE0F, 0xFE20...0xFE2F => true,
        else => false,
    };
}

fn isWide(cp: u21) bool {
    return switch (cp) {
        // East Asian Wide / Fullwidth: Hangul Jamo, CJK radicals through
        // Yi, Hangul syllables, compatibility ideographs, vertical and
        // fullwidth forms, and the supplementary ideographic planes.
        0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF => true,
        0x4E00...0x9FFF, 0xA000...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF => true,
        0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x20000...0x3FFFD => true,
        0x1F000...0x1FAFF => true,
        0x231A, 0x231B, 0x23E9...0x23EC, 0x23F0, 0x23F3 => true, // watch, hourglass, alarm clock, ...
        0x23F1, 0x23F2 => true, // stopwatch, timer
        0x2614, 0x2615, 0x2648...0x2653, 0x267F, 0x2693, 0x26A1, 0x26AA, 0x26AB => true,
        0x26BD, 0x26BE, 0x26C4, 0x26C5, 0x26CE, 0x26D4, 0x26EA, 0x26F2, 0x26F3 => true,
        0x26F5, 0x26FA, 0x26FD, 0x2705, 0x270A, 0x270B, 0x2728, 0x274C, 0x274E => true,
        0x2753...0x2755, 0x2757, 0x2795...0x2797, 0x27B0, 0x27BF => true,
        else => false,
    };
}

/// Park a right-aligned percentage in a fixed 4-column slot, itself centered
/// in the track. Fixed slot rather than centering the label directly, so the
/// digits hold still as the number crosses 9%, 99%, 100%.
pub fn labelCells(cells: []u8, pct: f64) void {
    @memset(cells, ' ');
    var buf: [8]u8 = undefined;
    const lbl = std.fmt.bufPrint(&buf, "{d}%", .{@as(u32, @intFromFloat(@round(pct)))}) catch return;
    if (lbl.len > cells.len) return;
    // Odd margins go to the left, pushing the label right of true center. The
    // bar fills from the left, so the extra column is worth more over there.
    const left = (cells.len -| 4 + 1) / 2;
    const end = @min(left + 4, cells.len);
    const start = end -| lbl.len;
    @memcpy(cells[start..][0..lbl.len], lbl[lbl.len - (end - start) ..]);
}

pub fn level(p: theme.Palette, pct: f64) theme.Rgb {
    return if (pct < 60) p.green else if (pct < 85) p.amber else p.red;
}

/// `[▓▓▓ 19%    ]` or `━━━──────── 19%`, depending on the shape.
pub fn bar(o: Out, pct: f64) !void {
    const lvl = level(o.p, pct);
    const filled: usize = @intFromFloat(@round(pct / 100.0 * @as(f64, @floatFromInt(o.opt.width))));

    try fg(o, o.p.dim, o.opt.bar.open);
    if (o.opt.bar.inside) {
        var cells: [options.max_bar_width]u8 = undefined;
        const track = cells[0..o.opt.width];
        labelCells(track, pct);
        for (track, 0..) |ch, i| {
            const on = i < filled;
            const bgc = if (on) lvl else o.p.slot;
            // Ink flips with the fill so digits stay legible across the seam.
            const fgc = if (on) o.p.ink else o.p.dir;
            try o.w.print("\x1b[48;2;{d};{d};{d};38;2;{d};{d};{d}m{c}", .{
                bgc.r, bgc.g, bgc.b, fgc.r, fgc.g, fgc.b, ch,
            });
        }
        try o.w.writeAll("\x1b[0m");
    } else {
        var utf: [4]u8 = undefined;
        for (0..o.opt.width) |i| {
            const on = i < filled;
            const cp = if (on) o.opt.bar.fill else o.opt.bar.track;
            const n = std.unicode.utf8Encode(cp, &utf) catch 0;
            try fg(o, if (on) lvl else o.p.slot, utf[0..n]);
        }
    }
    try fg(o, o.p.dim, o.opt.bar.close);

    if (!o.opt.bar.inside) {
        var buf: [8]u8 = undefined;
        try fg(o, lvl, try std.fmt.bufPrint(&buf, " {d}%", .{@as(u32, @intFromFloat(@round(pct)))}));
    }
}

/// Seconds as 3d05h / 2h14m / 54m / 12s. Used for both "time left" and
/// "time elapsed" — same shape, different sign of the input.
pub fn dur(buf: []u8, secs_in: i64) ![]const u8 {
    const s = @max(secs_in, 0);
    const d = @divTrunc(s, 86400);
    const h = @divTrunc(@mod(s, 86400), 3600);
    const m = @divTrunc(@mod(s, 3600), 60);
    // Padded by hand: `{d:0>2}` reads the leading 0 as a sign flag on signed
    // integers and renders 5 as "+5" instead of "05".
    if (d > 0) return std.fmt.bufPrint(buf, "{d}d{s}{d}h", .{ d, pad(h), h });
    if (h > 0) return std.fmt.bufPrint(buf, "{d}h{s}{d}m", .{ h, pad(m), m });
    if (m > 0) return std.fmt.bufPrint(buf, "{d}m", .{m});
    return std.fmt.bufPrint(buf, "{d}s", .{@mod(s, 60)});
}

pub fn pad(n: i64) []const u8 {
    return if (n < 10) "0" else "";
}

/// `1.2k` / `83.1k` / `200k` / `1M`. One decimal, dropped when it is a zero —
/// a context window is either 200k or 1M, and "0M" is not a size.
pub fn tokens(buf: []u8, n: f64) ![]const u8 {
    if (n >= 1e6) return std.fmt.bufPrint(buf, "{d}M", .{@round(n / 1e5) / 10});
    return std.fmt.bufPrint(buf, "{d}k", .{@round(n / 1e2) / 10});
}

test dur {
    var b: [24]u8 = undefined;
    try std.testing.expectEqualStrings("0s", try dur(&b, 0));
    try std.testing.expectEqualStrings("0s", try dur(&b, -5)); // clamped, never negative
    try std.testing.expectEqualStrings("42s", try dur(&b, 42));
    try std.testing.expectEqualStrings("54m", try dur(&b, 54 * 60));
    try std.testing.expectEqualStrings("2h14m", try dur(&b, 2 * 3600 + 14 * 60));
    try std.testing.expectEqualStrings("2h05m", try dur(&b, 2 * 3600 + 5 * 60)); // zero-padded, not "+5"
    try std.testing.expectEqualStrings("3d05h", try dur(&b, 3 * 86400 + 5 * 3600));
}

test labelCells {
    var cells: [11]u8 = undefined;

    // The label sits in a fixed 4-wide slot at cells[4..8], right-aligned, so
    // the digits do not shift as the number gains or loses a column.
    labelCells(&cells, 19);
    try std.testing.expectEqualStrings("     19%   ", &cells);
    labelCells(&cells, 5);
    try std.testing.expectEqualStrings("      5%   ", &cells);
    labelCells(&cells, 100);
    try std.testing.expectEqualStrings("    100%   ", &cells);

    // '%' holds its column across every width the flag allows.
    for (4..options.max_bar_width + 1) |n| {
        var wide: [options.max_bar_width]u8 = undefined;
        const t = wide[0..n];
        labelCells(t, 7);
        labelCells(t, 100);
        try std.testing.expect(std.mem.indexOfScalar(u8, t, '%') != null);
    }
}

test tokens {
    var b: [16]u8 = undefined;
    try std.testing.expectEqualStrings("1.2k", try tokens(&b, 1200));
    try std.testing.expectEqualStrings("83.1k", try tokens(&b, 83100));
    try std.testing.expectEqualStrings("200k", try tokens(&b, 200_000)); // not "0M"
    try std.testing.expectEqualStrings("1M", try tokens(&b, 1_000_000));
    try std.testing.expectEqualStrings("1.5M", try tokens(&b, 1_500_000));
    try std.testing.expectEqualStrings("0k", try tokens(&b, 0));
}

test visibleWidth {
    try std.testing.expectEqual(@as(usize, 5), visibleWidth("\x1b[38;2;1;2;3mhello\x1b[0m"));
    try std.testing.expectEqual(@as(usize, 6), visibleWidth("\x1b]8;;https://x\x1b\\PR #42\x1b]8;;\x1b\\")); // OSC 8 link
    try std.testing.expectEqual(@as(usize, 6), visibleWidth("\x1b]8;;https://x\x07PR #42\x1b]8;;\x07")); // BEL-terminated
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("⏰"));
    try std.testing.expectEqual(@as(usize, 3), visibleWidth("━─●"));
    try std.testing.expectEqual(@as(usize, 0), visibleWidth(""));
    try std.testing.expectEqual(@as(usize, 10), visibleWidth("界界界界界")); // CJK
    try std.testing.expectEqual(@as(usize, 4), visibleWidth("ＡＢ")); // fullwidth latin
    try std.testing.expectEqual(@as(usize, 4), visibleWidth("한글")); // hangul syllables
    try std.testing.expectEqual(@as(usize, 1), visibleWidth("e\u{301}")); // combining acute
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("\u{1112}\u{1161}\u{11AB}")); // conjoining jamo: one syllable
}

test "link prints only the text for an unsafe url" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    const o: Out = .{ .w = &aw.writer, .p = undefined, .opt = undefined };
    try link(o, "https://h/\x1b]52;c;AAAA\x07", .{ .r = 1, .g = 2, .b = 3 }, "PR #1");
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "]8;;") == null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "]52") == null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "PR #1") != null);
}

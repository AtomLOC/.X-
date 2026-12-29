// The same program as bench/collatz.xminus.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    var longest: i64 = 0;
    var best: i64 = 0;
    var start: i64 = 1;
    while (start < 3_000_000) : (start += 1) {
        var n = start;
        var steps: i64 = 0;
        while (n != 1) {
            n = if (@rem(n, 2) == 0) @divTrunc(n, 2) else 3 * n + 1;
            steps += 1;
        }
        if (steps > longest) {
            longest = steps;
            best = start;
        }
    }
    var buf: [64]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buf);
    try out.interface.print("{d} {d}\n", .{ best, longest });
    try out.interface.flush();
}

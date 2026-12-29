// The same program as bench/loop.xminus.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    var total: i64 = 0;
    var i: i64 = 0;
    while (i < 400_000_000) : (i += 1) {
        total += @rem(i, 7);
    }
    var buf: [64]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buf);
    try out.interface.print("{d}\n", .{total});
    try out.interface.flush();
}

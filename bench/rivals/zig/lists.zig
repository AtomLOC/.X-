// The same program as bench/lists.xminus.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    var xs: std.ArrayList(i64) = .empty;
    defer xs.deinit(gpa);

    var seed: i64 = 1;
    var i: usize = 0;
    while (i < 1_000_000) : (i += 1) {
        seed = @rem(seed * 1_103_515_245 + 12_345, 2_147_483_648);
        try xs.append(gpa, seed);
    }

    var total: i64 = 0;
    var pass: usize = 0;
    while (pass < 20) : (pass += 1) {
        var j: usize = 0;
        while (j < xs.items.len) : (j += 1) {
            total += @rem(xs.items[j], 1000);
            xs.items[j] += 1;
        }
        for (xs.items) |x| {
            total += @rem(x, 7);
        }
    }
    std.mem.sort(i64, xs.items, {}, std.sort.asc(i64));

    var buf: [128]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buf);
    try out.interface.print("{d} {d} {d}\n", .{ total, xs.items[0], xs.items[xs.items.len - 1] });
    try out.interface.flush();
}

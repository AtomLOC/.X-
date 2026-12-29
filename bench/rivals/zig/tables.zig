// The same program as bench/tables.xminus, using the standard AutoHashMap.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    var t = std.AutoHashMap(i64, i64).init(gpa);
    defer t.deinit();

    var i: i64 = 0;
    while (i < 500_000) : (i += 1) {
        try t.put(i * 7919, i);
    }

    var total: i64 = 0;
    var pass: usize = 0;
    while (pass < 10) : (pass += 1) {
        i = 0;
        while (i < 500_000) : (i += 1) {
            if (t.get(i * 7919)) |v| {
                total += v;
            }
        }
    }

    var buf: [128]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buf);
    try out.interface.print("{d} {d}\n", .{ t.count(), total });
    try out.interface.flush();
}

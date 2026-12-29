// The same program as bench/texts.xminus. Each text is a heap allocation from the C
// allocator, the same kind of allocation Rust and C++ make on Windows.
const std = @import("std");

const Item = struct {
    name: []u8,
    count: i64,
};

fn make(gpa: std.mem.Allocator, n: i64) !Item {
    return Item{ .name = try std.fmt.allocPrint(gpa, "item {d}", .{n}), .count = n };
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    var total: i64 = 0;
    var i: i64 = 0;
    while (i < 1_000_000) : (i += 1) {
        const item = try make(gpa, i);
        defer gpa.free(item.name);
        if (std.mem.eql(u8, item.name, "item 500000")) {
            total += 1_000_000;
        }
        total += item.count;
    }
    var buf: [64]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buf);
    try out.interface.print("{d}\n", .{total});
    try out.interface.flush();
}

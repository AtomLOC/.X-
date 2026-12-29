// The same program as bench/reals.xminus. X- halts when any real it computes becomes
// infinite or "not a number", so every operation's result is checked the same way.
const std = @import("std");

fn finite(v: f64) f64 {
    if (!std.math.isFinite(v)) @panic("a real became infinite or not a number");
    return v;
}

fn fmul(a: f64, b: f64) f64 {
    return finite(a * b);
}

fn fadd(a: f64, b: f64) f64 {
    return finite(a + b);
}

fn fsub(a: f64, b: f64) f64 {
    return finite(a - b);
}

fn escape(cr: f64, ci: f64) i64 {
    var x: f64 = 0.0;
    var y: f64 = 0.0;
    var n: i64 = 0;
    while (n < 500 and fadd(fmul(x, x), fmul(y, y)) <= 4.0) {
        const next_x = fadd(fsub(fmul(x, x), fmul(y, y)), cr);
        y = fadd(fmul(fmul(2.0, x), y), ci);
        x = next_x;
        n += 1;
    }
    return n;
}

pub fn main(init: std.process.Init) !void {
    var total: i64 = 0;
    var row_number: i64 = 0;
    while (row_number < 400) : (row_number += 1) {
        var column: i64 = 0;
        while (column < 600) : (column += 1) {
            const cr = fsub(fmul(@as(f64, @floatFromInt(column)), 0.005), 2.0);
            const ci = fsub(fmul(@as(f64, @floatFromInt(row_number)), 0.006), 1.2);
            total += escape(cr, ci);
        }
    }
    var buf: [64]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buf);
    try out.interface.print("{d}\n", .{total});
    try out.interface.flush();
}

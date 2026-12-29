// The same program as bench/records.xminus. `+%=` is X-'s `wrap+`.
const std = @import("std");

const Body = struct {
    x: i64,
    y: i64,
    vx: i64,
    vy: i64,
};

fn step(b: *Body, pull: i64) void {
    b.vx +%= @divTrunc(pull - b.x, 16);
    b.vy +%= @divTrunc(pull - b.y, 16);
    b.x +%= @divTrunc(b.vx, 8);
    b.y +%= @divTrunc(b.vy, 8);
}

pub fn main(init: std.process.Init) !void {
    var b = Body{ .x = 1000, .y = -500, .vx = 3, .vy = 7 };
    var i: i64 = 0;
    while (i < 30_000_000) : (i += 1) {
        step(&b, @rem(i, 1000));
    }
    var buf: [128]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buf);
    try out.interface.print("Body[x = {d}, y = {d}, vx = {d}, vy = {d}]\n", .{ b.x, b.y, b.vx, b.vy });
    try out.interface.flush();
}

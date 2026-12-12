//! One compile error at a time, with the line it happened on.

const std = @import("std");

pub const Error = error{ Compile, OutOfMemory };

pub const Diag = struct {
    arena: std.mem.Allocator,
    line: u32 = 0,
    message: []const u8 = "",

    pub fn fail(self: *Diag, line: u32, comptime fmt: []const u8, args: anytype) Error {
        self.line = line;
        self.message = try std.fmt.allocPrint(self.arena, fmt, args);
        return error.Compile;
    }
};

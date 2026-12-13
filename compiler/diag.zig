//! One compile error at a time, with the line it happened on.

const std = @import("std");

pub const Error = error{ Compile, OutOfMemory };

/// A line number carries its file in the upper bits, so that an error or a halt
/// can name the right one. File 0 is the one being built.
pub const file_shift = 24;

pub fn lineOf(line: u32) u32 {
    return line & ((1 << file_shift) - 1);
}

pub fn fileOf(line: u32) u32 {
    return line >> file_shift;
}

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

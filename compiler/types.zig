//! The kinds a value can have.

pub const Tag = enum { int, limited, real, truth, text, record, choice, row, list, table, task };

pub const Field = struct { name: []const u8, type: *Type, offset: u32 };

pub const Variant = struct { name: []const u8, fields: []Field };

pub const Type = struct {
    tag: Tag,
    name: []const u8,
    line: u32 = 0,
    /// Integers and limited kinds.
    bits: u8 = 64,
    signed: bool = true,
    low: i128 = 0,
    high: i128 = 0,
    /// The plain integer a limited kind is cut from.
    base: ?*Type = null,
    fields: []Field = &.{},
    variants: []Variant = &.{},
    /// A choice made by the compiler for `maybe K` has K here.
    some: ?*Type = null,
    /// Rows: how many items, and of what kind.
    len: u32 = 0,
    elem: ?*Type = null,
    /// Tables: the kind of the keys, and the hidden record of a key and value.
    key: ?*Type = null,
    entry: ?*Type = null,
    /// Task kinds: what such a task takes and gives.
    shape: ?*@import("check.zig").TaskInfo = null,
    /// Whether a list or table is inside, so copying means copying all of it.
    deep: bool = false,
    /// Size in 64-bit slots.
    words: u32 = 1,
    /// Whether the value owns heap memory and so cannot be copied silently.
    holds: bool = false,
    layout: enum { waiting, working, done } = .done,

    pub fn isInt(self: *const Type) bool {
        return self.tag == .int or self.tag == .limited;
    }

    /// Arithmetic on a limited kind happens in its base kind.
    pub fn plain(self: *Type) *Type {
        return self.base orelse self;
    }
};

fn int(name: []const u8, bits: u8, signed: bool) Type {
    const one: i128 = 1;
    const shift: u7 = @intCast(bits);
    return .{
        .tag = .int,
        .name = name,
        .bits = bits,
        .signed = signed,
        .low = if (signed) -(one << (shift - 1)) else 0,
        .high = if (signed) (one << (shift - 1)) - 1 else (one << shift) - 1,
    };
}

pub var whole = int("whole", 64, true);
pub var whole8 = int("whole8", 8, true);
pub var whole16 = int("whole16", 16, true);
pub var whole32 = int("whole32", 32, true);
pub var natural = int("natural", 64, false);
pub var natural8 = int("natural8", 8, false);
pub var natural16 = int("natural16", 16, false);
pub var natural32 = int("natural32", 32, false);
pub var real: Type = .{ .tag = .real, .name = "real", .bits = 64 };
pub var real32: Type = .{ .tag = .real, .name = "real32", .bits = 32 };
pub var truth: Type = .{ .tag = .truth, .name = "truth" };
pub var text: Type = .{ .tag = .text, .name = "text", .holds = true };

pub const builtins = [_]*Type{ &whole, &whole8, &whole16, &whole32, &natural, &natural8, &natural16, &natural32, &real, &real32, &truth, &text };

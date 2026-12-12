//! The tasks the libraries provide: `math`, `bits`, `program`, `screen.read` and
//! the tasks of `text`. Simple ones are written out here as instructions; the rest
//! call a routine in the backend.

const std = @import("std");
const diag = @import("../diag.zig");
const ast = @import("../ast.zig");
const ir = @import("../ir.zig");
const types = @import("../types.zig");
const root_file = @import("../check.zig");

const Checker = root_file.Checker;
const Error = diag.Error;
const Type = types.Type;
const Value = root_file.Value;
const builtins = root_file.builtins;
const idx = Checker.idx;

const Name = enum {
    sqrt, floor, ceil, round, abs, min, max, pow, sin, cos, tan, atan2, log, exp, pi, random, seed,
    @"and", @"or", xor, not, left, right,
    arg_count, arg, exit,
    slice, find, upper, lower, whole, real, code, letter, split,
    read,
};

/// Call a runtime routine with these slots, one word each.
pub fn callLib(self: *Checker, routine: ir.Lib, args: []const u32, dst: u32) Error!void {
    for (args, 0..) |slot, i| try self.emit(.{ .op = .arg, .a = idx(slot), .imm = @intCast(i) });
    try self.emit(.{ .op = .lib, .dst = idx(dst), .imm = @backingInt(routine) });
}

fn routineValue(self: *Checker, routine: ir.Lib, args: []const u32, gives: *Type) Error!Value {
    const out = try self.temp(gives);
    try self.callLib(routine, args, out.slot);
    return out;
}

/// `some[value]` when the routine gave back a text, `none` when it gave 0.
fn optionalText(self: *Checker, routine: ir.Lib, args: []const u32, line: u32) Error!Value {
    const out = try self.temp(try self.maybeType(&types.text, line));
    try self.callLib(routine, args, out.slot + 1);
    const zero = try self.slots(1);
    try self.setConst(zero, 0);
    try self.emit(.{ .op = .cmp, .sub = @backingInt(ir.Cond.ne), .dst = idx(out.slot), .a = idx(out.slot + 1), .b = idx(zero) });
    return out;
}

/// A routine that writes its value through a pointer and says whether it could.
fn optionalThrough(self: *Checker, routine: ir.Lib, source: u32, kind: *Type, line: u32) Error!Value {
    const out = try self.temp(try self.maybeType(kind, line));
    try self.zeroWords(out.slot, out.type.words);
    const pointer = try self.slots(1);
    try self.emit(.{ .op = .addr, .dst = idx(pointer), .a = idx(out.slot + 1), .imm2 = 1 });
    try self.callLib(routine, &.{ source, pointer }, out.slot);
    return out;
}

/// `maybe` holding `index`, or `none` when it is below zero.
fn maybeIndex(self: *Checker, index: u32, line: u32) Error!Value {
    const out = try self.temp(try self.maybeType(&types.whole, line));
    const zero = try self.slots(1);
    try self.setConst(zero, 0);
    try self.emit(.{ .op = .cmp, .sub = @backingInt(ir.Cond.ge), .dst = idx(out.slot), .a = idx(index), .b = idx(zero) });
    try self.copyWords(out.slot + 1, index, 1);
    return out;
}

/// Part of a text, counted in characters. Outside the text is a halt.
pub fn textPart(self: *Checker, source: u32, from: u32, count: u32, line: u32) Error!Value {
    const out = try self.temp(&types.text);
    try self.callLib(.text_slice, &.{ source, from, count }, out.slot);
    const ok = self.newLabel();
    try self.emit(.{ .op = .jnz, .a = idx(out.slot), .imm = ok });
    try self.halt(line, "outside the text");
    try self.label(ok);
    return out;
}

fn realOp(self: *Checker, how: ir.RealOp, width: u8, dst: u32, a: u32, b: ?u32, line: u32) Error!void {
    try self.emit(.{ .op = .real, .sub = @backingInt(how), .width = width, .dst = idx(dst), .a = idx(a), .b = if (b) |s| idx(s) else -1, .line = line });
}

fn realArg(self: *Checker, e: *const ast.Expr) Error!Value {
    const v = try self.value(e, if (self.isLiteral(e)) &types.real else null, .borrow);
    if (v.type.tag != .real) return self.d.fail(e.line, "this needs a real number, not `{s}`; write `real[...]`", .{v.type.name});
    return v;
}

fn wholeArg(self: *Checker, e: *const ast.Expr) Error!u32 {
    const v = try self.value(e, &types.whole, .borrow);
    return v.slot;
}

const Pair = struct { Value, Value };

/// Two numbers of one kind. A fixed number takes its kind from the other.
fn pair(self: *Checker, a: *const ast.Expr, b: *const ast.Expr, line: u32) Error!Pair {
    var left: Value = undefined;
    var right: Value = undefined;
    if (self.isLiteral(a) and !(Checker.hasReal(a) and self.isLiteral(b))) {
        right = try self.value(b, null, .borrow);
        left = try self.value(a, right.type.plain(), .borrow);
    } else {
        left = try self.value(a, null, .borrow);
        right = try self.value(b, if (self.isLiteral(b)) left.type.plain() else null, .borrow);
    }
    const t = left.type.plain();
    if (t != right.type.plain() or !(t.isInt() or t.tag == .real))
        return self.d.fail(line, "`{s}` and `{s}` cannot be used together here", .{ left.type.name, right.type.name });
    return .{ left, right };
}

/// Whether `a < b`, for two numbers of one kind.
fn less(self: *Checker, a: u32, b: u32, t: *Type) Error!u32 {
    const flag = try self.slots(1);
    try self.emit(.{ .op = if (t.tag == .real) .fcmp else .cmp, .sub = @backingInt(ir.Cond.lt), .sign = @intFromBool(t.signed), .dst = idx(flag), .a = idx(a), .b = idx(b) });
    return flag;
}

const Shape = struct { library: []const u8, count: usize };

fn shapeOf(which: Name) Shape {
    return switch (which) {
        .sqrt, .floor, .ceil, .round, .abs, .sin, .cos, .tan, .log, .exp, .seed => .{ .library = "math", .count = 1 },
        .min, .max, .pow, .atan2, .random => .{ .library = "math", .count = 2 },
        .pi => .{ .library = "math", .count = 0 },
        .not => .{ .library = "bits", .count = 1 },
        .@"and", .@"or", .xor, .left, .right => .{ .library = "bits", .count = 2 },
        .arg_count => .{ .library = "program", .count = 0 },
        .arg, .exit => .{ .library = "program", .count = 1 },
        .upper, .lower, .whole, .real, .code, .letter => .{ .library = "text", .count = 1 },
        .find, .split => .{ .library = "text", .count = 2 },
        .slice => .{ .library = "text", .count = 3 },
        .read => .{ .library = "screen", .count = 0 },
    };
}

/// A call to a library task. Null when the task gives nothing back.
pub fn libraryTask(self: *Checker, library: []const u8, name: []const u8, args: []const ast.Arg, line: u32) Error!?Value {
    for (args) |a| {
        if (a.name != null or a.mode != .read)
            return self.d.fail(line, "`{s}.{s}` is given plain values", .{ library, name });
    }

    // Tasks that are a single instruction in the backend.
    for (&builtins) |*b| {
        if (!std.mem.eql(u8, library, b.library) or !std.mem.eql(u8, name, b.name)) continue;
        const wanted: usize = if (b.takes == null) 0 else 1;
        if (args.len != wanted) return self.d.fail(line, "`{s}.{s}` takes {d} value(s)", .{ library, name, wanted });
        var a: i32 = 0;
        if (b.takes) |t| a = idx((try self.value(args[0].value, t, .borrow)).slot);
        const gives = b.gives orelse {
            try self.emit(.{ .op = b.op, .a = a });
            return null;
        };
        const out = try self.temp(gives);
        try self.emit(.{ .op = b.op, .dst = idx(out.slot), .a = a });
        return out;
    }

    const which = std.meta.stringToEnum(Name, name) orelse
        return self.d.fail(line, "`{s}` has no task called `{s}`", .{ library, name });
    const shape = shapeOf(which);
    if (!std.mem.eql(u8, shape.library, library))
        return self.d.fail(line, "`{s}` has no task called `{s}`", .{ library, name });
    if (args.len != shape.count)
        return self.d.fail(line, "`{s}.{s}` takes {d} value(s), not {d}", .{ library, name, shape.count, args.len });
    if (self.library and std.mem.eql(u8, library, "program"))
        return self.d.fail(line, "a library cannot use `program`; that belongs to the app that loads it", .{});

    switch (which) {
        .sqrt => {
            const v = try realArg(self, args[0].value);
            const out = try self.temp(v.type);
            try realOp(self, .sqrt, v.type.bits, out.slot, v.slot, null, line);
            return out;
        },
        .floor, .ceil, .sin, .cos, .tan, .log, .exp => {
            const v = try realArg(self, args[0].value);
            const routine: ir.Lib = switch (which) {
                .floor => .floor,
                .ceil => .ceil,
                .sin => .sin,
                .cos => .cos,
                .tan => .tan,
                .log => .log,
                else => .exp,
            };
            const out = try routineValue(self, routine, &.{v.slot}, v.type);
            try realOp(self, .check, v.type.bits, out.slot, out.slot, null, line);
            return out;
        },
        .pow, .atan2 => {
            const p = try pair(self, args[0].value, args[1].value, line);
            if (p[0].type.tag != .real) return self.d.fail(line, "`math.{s}` needs real numbers", .{name});
            const t = p[0].type.plain();
            const out = try routineValue(self, if (which == .pow) .pow else .atan2, &.{ p[0].slot, p[1].slot }, t);
            try realOp(self, .check, t.bits, out.slot, out.slot, null, line);
            return out;
        },
        .round => {
            // Halves go away from zero: floor, then step if at least a half was cut.
            const v = try realArg(self, args[0].value);
            const t = v.type;
            const zero = try self.slots(1);
            try self.setConst(zero, 0);
            const size = try self.slots(1);
            try self.copyWords(size, v.slot, 1);
            const negative = try less(self, v.slot, zero, t);
            const positive = self.newLabel();
            try self.jumpIfZero(negative, positive);
            try realOp(self, .neg, t.bits, size, size, null, line);
            try self.label(positive);
            const out = try routineValue(self, .floor, &.{size}, t);
            const cut = try self.slots(1);
            try realOp(self, .sub, 64, cut, size, out.slot, line);
            const half = try self.slots(1);
            try self.setConst(half, @bitCast(@as(f64, 0.5)));
            const below = try less(self, cut, half, t);
            const kept = self.newLabel();
            try self.emit(.{ .op = .jnz, .a = idx(below), .imm = kept });
            const one = try self.slots(1);
            try self.setConst(one, @bitCast(@as(f64, 1.0)));
            try realOp(self, .add, t.bits, out.slot, out.slot, one, line);
            try self.label(kept);
            const done = self.newLabel();
            try self.jumpIfZero(negative, done);
            try realOp(self, .neg, t.bits, out.slot, out.slot, null, line);
            try self.label(done);
            return out;
        },
        .abs => {
            const v = try self.value(args[0].value, null, .borrow);
            const t = v.type.plain();
            if (t.tag != .real and !(t.isInt() and t.signed)) return self.d.fail(line, "`math.abs` needs a signed or real number, not `{s}`", .{v.type.name});
            const out = try self.temp(t);
            try self.copyWords(out.slot, v.slot, 1);
            const zero = try self.slots(1);
            try self.setConst(zero, 0);
            const negative = try less(self, v.slot, zero, t);
            const done = self.newLabel();
            try self.jumpIfZero(negative, done);
            if (t.tag == .real) {
                try realOp(self, .neg, t.bits, out.slot, out.slot, null, line);
            } else {
                try self.emit(.{ .op = .neg, .width = t.bits, .dst = idx(out.slot), .a = idx(out.slot), .line = line });
            }
            try self.label(done);
            return out;
        },
        .min, .max => {
            const p = try pair(self, args[0].value, args[1].value, line);
            const t = p[0].type.plain();
            const out = try self.temp(t);
            try self.copyWords(out.slot, p[0].slot, 1);
            const better = if (which == .min) try less(self, p[1].slot, p[0].slot, t) else try less(self, p[0].slot, p[1].slot, t);
            const done = self.newLabel();
            try self.jumpIfZero(better, done);
            try self.copyWords(out.slot, p[1].slot, 1);
            try self.label(done);
            return out;
        },
        .pi => {
            const out = try self.temp(&types.real);
            try self.setConst(out.slot, @bitCast(@as(f64, std.math.pi)));
            return out;
        },
        .random => {
            const low = try wholeArg(self, args[0].value);
            const high = try wholeArg(self, args[1].value);
            const empty = try less(self, high, low, &types.whole);
            const ok = self.newLabel();
            try self.jumpIfZero(empty, ok);
            try self.halt(line, "there is no number in this range");
            try self.label(ok);
            return try routineValue(self, .random, &.{ low, high }, &types.whole);
        },
        .seed => {
            const n = try wholeArg(self, args[0].value);
            try self.callLib(.seed, &.{n}, try self.slots(1));
            return null;
        },
        .not => {
            const v = try self.value(args[0].value, null, .borrow);
            const t = v.type.plain();
            if (!t.isInt()) return self.d.fail(line, "`bits` work on whole and natural numbers, not `{s}`", .{v.type.name});
            const out = try self.temp(t);
            try self.emit(.{ .op = .bits, .sub = @backingInt(ir.BitOp.not_), .width = t.bits, .sign = @intFromBool(t.signed), .dst = idx(out.slot), .a = idx(v.slot), .b = -1 });
            return out;
        },
        .@"and", .@"or", .xor, .left, .right => {
            var a: Value = undefined;
            var b: u32 = undefined;
            if (which == .left or which == .right) {
                a = try self.value(args[0].value, null, .borrow);
                b = try wholeArg(self, args[1].value);
            } else {
                const p = try pair(self, args[0].value, args[1].value, line);
                a = p[0];
                b = p[1].slot;
            }
            const t = a.type.plain();
            if (!t.isInt()) return self.d.fail(line, "`bits` work on whole and natural numbers, not `{s}`", .{a.type.name});
            const op: ir.BitOp = switch (which) {
                .@"and" => .and_,
                .@"or" => .or_,
                .xor => .xor,
                .left => .left,
                else => .right,
            };
            const out = try self.temp(t);
            try self.emit(.{ .op = .bits, .sub = @backingInt(op), .width = t.bits, .sign = @intFromBool(t.signed), .dst = idx(out.slot), .a = idx(a.slot), .b = idx(b), .line = line });
            return out;
        },
        .arg_count => return try routineValue(self, .arg_count, &.{}, &types.whole),
        .arg => {
            const n = try wholeArg(self, args[0].value);
            return try optionalText(self, .arg, &.{n}, line);
        },
        .exit => {
            const n = try wholeArg(self, args[0].value);
            try self.emit(.{ .op = .range, .a = idx(n), .imm = 0, .imm2 = 255, .line = line });
            try self.callLib(.exit, &.{n}, try self.slots(1));
            return null;
        },
        .read => return try optionalText(self, .read_line, &.{}, line),
        .upper, .lower => {
            const v = try self.value(args[0].value, &types.text, .borrow);
            return try routineValue(self, if (which == .upper) .text_upper else .text_lower, &.{v.slot}, &types.text);
        },
        .slice => {
            const v = try self.value(args[0].value, &types.text, .borrow);
            const from = try wholeArg(self, args[1].value);
            const count = try wholeArg(self, args[2].value);
            return try self.textPart(v.slot, from, count, line);
        },
        .find => {
            const v = try self.value(args[0].value, &types.text, .borrow);
            const wanted = try self.value(args[1].value, &types.text, .borrow);
            const at = try routineValue(self, .text_find, &.{ v.slot, wanted.slot }, &types.whole);
            return try maybeIndex(self, at.slot, line);
        },
        .code => {
            const v = try self.value(args[0].value, &types.text, .borrow);
            const at = try routineValue(self, .text_code, &.{v.slot}, &types.whole);
            return try maybeIndex(self, at.slot, line);
        },
        .letter => {
            const n = try wholeArg(self, args[0].value);
            return try optionalText(self, .text_letter, &.{n}, line);
        },
        .split => {
            const v = try self.value(args[0].value, &types.text, .borrow);
            const at = try self.value(args[1].value, &types.text, .borrow);
            return try routineValue(self, .split, &.{ v.slot, at.slot }, try self.listType(&types.text, line));
        },
        .whole, .real => {
            const v = try self.value(args[0].value, &types.text, .borrow);
            const whole = which == .whole;
            return try optionalThrough(self, if (whole) .text_whole else .text_real, v.slot, if (whole) &types.whole else &types.real, line);
        },
    }
}

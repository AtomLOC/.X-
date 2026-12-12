//! Expressions.

const std = @import("std");
const diag = @import("../diag.zig");
const ast = @import("../ast.zig");
const ir = @import("../ir.zig");
const types = @import("../types.zig");
const root_file = @import("../check.zig");

const Checker = root_file.Checker;
const max_frame_slots = root_file.max_frame_slots;
const Error = diag.Error;
const Type = types.Type;
const TaskInfo = root_file.TaskInfo;
const ForeignInfo = root_file.ForeignInfo;
const ParamInfo = root_file.ParamInfo;
const Builtin = root_file.Builtin;
const How = root_file.How;
const Local = root_file.Local;
const Place = root_file.Place;
const Value = root_file.Value;
const Use = root_file.Use;
const Loop = root_file.Loop;
const idx = Checker.idx;
const max_value_words = root_file.max_value_words;
const builtins = root_file.builtins;
const plain64 = Checker.plain64;
const rootName = Checker.rootName;
const crossing = Checker.crossing;

// ───────────────────────── expressions ─────────────────────────

pub fn value(self: *Checker, e: *const ast.Expr, want: ?*Type, use: Use) Error!Value {
    if (try self.constant(e)) |n| {
        const t = if (want) |w| (if (w.isInt()) w else &types.whole) else &types.whole;
        return self.fit(try self.number(n, t, e.line), want, e.line);
    }
    switch (e.data) {
        .number => unreachable,
        .truth => |b| {
            const v = try self.temp(&types.truth);
            try self.setConst(v.slot, @intFromBool(b));
            return self.fit(v, want, e.line);
        },
        .text => |parts| return self.fit(try self.textValue(parts, e.line), want, e.line),
        .fill => |f| return self.fit(try self.fillRow(f.kind, f.value), want, e.line),
        .name, .field, .index => {
            if (e.data == .field and std.mem.eql(u8, e.data.field.name, "size")) {
                if (try self.place(e.data.field.base)) |base| {
                    if (base.type.tag == .row) return self.fit(try self.number(base.type.len, &types.whole, e.line), want, e.line);
                }
            }
            if (try self.place(e)) |p| {
                if (use == .own and p.type.holds)
                    return self.d.fail(e.line, "`{s}` holds memory and is not copied silently; write `copy` or `move`", .{p.type.name});
                return self.fit(try self.read(p), want, e.line);
            }
            if (e.data == .index) return self.d.fail(e.line, "give the row a name before taking an item from it", .{});
            const f = e.data.field;
            if (f.base.data == .name and self.find(f.base.data.name) == null) {
                if (self.types_by_name.get(f.base.data.name)) |t| return self.fit(try self.variant(t, f.name, &.{}, e.line), want, e.line);
            }
            // A field of a freshly made value.
            const base = try self.value(f.base, null, .borrow);
            const field = try self.fieldOf(base.type, f.name, e.line);
            const out = try self.temp(field.type);
            try self.copyWords(out.slot, base.slot + field.offset, field.type.words);
            try self.counted(.retain, out.slot, field.type);
            return self.fit(out, want, e.line);
        },
        .call => return self.fit(try self.callValue(e), want, e.line),
        .unary => |u| switch (u.op) {
            .not_ => {
                const v = try self.value(u.value, &types.truth, .borrow);
                const out = try self.temp(&types.truth);
                try self.emit(.{ .op = .not_, .dst = idx(out.slot), .a = idx(v.slot) });
                return self.fit(out, want, e.line);
            },
            .neg => {
                const v = try self.value(u.value, if (want) |w| w.plain() else null, .borrow);
                const t = v.type.plain();
                if (!t.isInt() or !t.signed) return self.d.fail(e.line, "`-` needs a signed number, not `{s}`", .{v.type.name});
                const out = try self.temp(t);
                try self.emit(.{ .op = .neg, .dst = idx(out.slot), .a = idx(v.slot), .width = t.bits, .line = e.line });
                return self.fit(out, want, e.line);
            },
            .copy => {
                const p = try self.place(u.value) orelse return self.d.fail(e.line, "`copy` needs a name or a field", .{});
                return self.fit(try self.read(p), want, e.line);
            },
            .move => return self.fit(try self.moveOut(u.value, e.line), want, e.line),
        },
        .binary => return self.fit(try self.binaryValue(e), want, e.line),
    }
}

pub fn moveOut(self: *Checker, e: *const ast.Expr, line: u32) Error!Value {
    if (self.f.promise_limit != null) return self.d.fail(line, "moving a value is not allowed in a promise", .{});
    if (e.data != .name) return self.d.fail(line, "only a whole name can be moved", .{});
    const p = (try self.place(e)).?;
    const local = self.f.locals.items[p.local];
    if (!local.owned()) return self.d.fail(line, "`{s}` is borrowed, so it cannot be moved", .{local.name});
    const out = try self.temp(local.type);
    try self.copyWords(out.slot, local.slot, local.type.words);
    if (local.type.holds) try self.zeroWords(local.slot, local.type.words);
    self.f.locals.items[p.local].moved = line;
    return out;
}

pub fn binaryValue(self: *Checker, e: *const ast.Expr) Error!Value {
    const b = e.data.binary;
    if (b.op == .and_ or b.op == .or_) {
        const out = try self.temp(&types.truth);
        const end = self.newLabel();
        const left = try self.value(b.left, &types.truth, .borrow);
        try self.copyWords(out.slot, left.slot, 1);
        if (b.op == .and_) {
            try self.jumpIfZero(out.slot, end);
        } else {
            try self.emit(.{ .op = .jnz, .a = idx(out.slot), .imm = end });
        }
        // The right side may not run, so it must not leave anything behind.
        const mark = self.f.temps.items.len;
        const right = try self.value(b.right, &types.truth, .borrow);
        try self.copyWords(out.slot, right.slot, 1);
        try self.dropTemps(mark);
        try self.label(end);
        return out;
    }

    // A bare number takes its kind from the other side, so lower that side first.
    const literal_left = try self.constant(b.left) != null;
    var left: Value = undefined;
    var right: Value = undefined;
    if (literal_left) {
        right = try self.value(b.right, null, .borrow);
        left = try self.value(b.left, right.type.plain(), .borrow);
    } else {
        left = try self.value(b.left, null, .borrow);
        right = try self.value(b.right, if (try self.constant(b.right) != null) left.type.plain() else null, .borrow);
    }

    if (left.type.tag == .limited and right.type.tag == .limited and left.type != right.type)
        return self.d.fail(e.line, "`{s}` and `{s}` are different kinds; convert one of them", .{ left.type.name, right.type.name });
    const t = left.type.plain();
    if (t != right.type.plain())
        return self.d.fail(e.line, "`{s}` and `{s}` cannot be used together; convert one of them", .{ left.type.name, right.type.name });

    const cond: ?ir.Cond = switch (b.op) {
        .eq => .eq,
        .ne => .ne,
        .lt => .lt,
        .le => .le,
        .gt => .gt,
        .ge => .ge,
        else => null,
    };
    if (cond) |c| {
        const out = try self.temp(&types.truth);
        const equality = c == .eq or c == .ne;
        if (t.tag == .text and equality) {
            try self.emit(.{ .op = .teq, .dst = idx(out.slot), .a = idx(left.slot), .b = idx(right.slot) });
            if (c == .ne) try self.emit(.{ .op = .not_, .dst = idx(out.slot), .a = idx(out.slot) });
            return out;
        }
        if (!(t.isInt() or (t.tag == .truth and equality)))
            return self.d.fail(e.line, "`{s}` values cannot be compared this way yet", .{t.name});
        try self.emit(.{ .op = .cmp, .sub = @backingInt(c), .sign = @intFromBool(t.signed), .dst = idx(out.slot), .a = idx(left.slot), .b = idx(right.slot) });
        return out;
    }

    if (!t.isInt()) return self.d.fail(e.line, "arithmetic needs numbers, not `{s}`", .{t.name});
    const op: ir.Op = switch (b.op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        .mod => .mod,
        .wrap_add => .wadd,
        .wrap_sub => .wsub,
        .wrap_mul => .wmul,
        else => unreachable,
    };
    if (op == .div or op == .mod) {
        if (try self.constant(b.right)) |n| {
            if (n == 0) return self.d.fail(e.line, "division by zero", .{});
        }
    }
    const out = try self.temp(t);
    try self.emit(.{ .op = op, .width = t.bits, .sign = @intFromBool(t.signed), .dst = idx(out.slot), .a = idx(left.slot), .b = idx(right.slot), .line = e.line });
    return out;
}

pub fn textValue(self: *Checker, parts: []const ast.Part, line: u32) Error!Value {
    const acc = try self.temp(&types.text);
    if (parts.len == 0) {
        try self.literal(acc.slot, "");
        return acc;
    }
    for (parts, 0..) |part, i| {
        const mark = self.f.temps.items.len;
        const piece = try self.temp(&types.text);
        switch (part) {
            .bytes => |b| try self.literal(piece.slot, b),
            .value => |e| {
                const v = try self.value(e, null, .borrow);
                try self.format(piece.slot, v.slot, v.type, line);
            },
        }
        if (i == 0) {
            try self.transfer(acc.slot, piece);
        } else {
            try self.append(acc.slot, piece.slot);
        }
        try self.dropTemps(mark);
    }
    return acc;
}

/// acc = acc + piece, releasing both old texts.
pub fn append(self: *Checker, acc: u32, piece: u32) Error!void {
    const joined = try self.slots(1);
    try self.emit(.{ .op = .concat, .dst = idx(joined), .a = idx(acc), .b = idx(piece) });
    try self.emit(.{ .op = .release, .a = idx(acc) });
    try self.emit(.{ .op = .release, .a = idx(piece) });
    try self.setConst(piece, 0);
    try self.copyWords(acc, joined, 1);
}

pub fn appendLiteral(self: *Checker, acc: u32, bytes: []const u8) Error!void {
    const piece = try self.slots(1);
    try self.literal(piece, bytes);
    try self.append(acc, piece);
}

/// Write the printed form of the value at `src` into the text slot `dst`.
pub fn format(self: *Checker, dst: u32, src: u32, t: *Type, line: u32) Error!void {
    switch (t.tag) {
        .row => return self.d.fail(line, "a whole row cannot be put in a text yet; use its items", .{}),
        .int, .limited => try self.emit(.{ .op = .itos, .dst = idx(dst), .a = idx(src), .sign = @intFromBool(t.signed) }),
        .truth => {
            const no = self.newLabel();
            const end = self.newLabel();
            try self.jumpIfZero(src, no);
            try self.literal(dst, "yes");
            try self.jump(end);
            try self.label(no);
            try self.literal(dst, "no");
            try self.label(end);
        },
        .text => {
            try self.copyWords(dst, src, 1);
            try self.emit(.{ .op = .retain, .a = idx(dst) });
        },
        .record => {
            try self.literal(dst, try std.fmt.allocPrint(self.arena, "{s}[", .{t.name}));
            for (t.fields, 0..) |field, i| {
                const lead = if (i == 0) "" else ", ";
                try self.appendLiteral(dst, try std.fmt.allocPrint(self.arena, "{s}{s} = ", .{ lead, field.name }));
                const piece = try self.slots(1);
                try self.format(piece, src + field.offset, field.type, line);
                try self.append(dst, piece);
            }
            try self.appendLiteral(dst, "]");
        },
        .choice => {
            const end = self.newLabel();
            for (t.variants, 0..) |v, i| {
                const next = self.newLabel();
                const match = try self.tagIs(src, i);
                try self.jumpIfZero(match, next);
                try self.literal(dst, v.name);
                if (v.fields.len != 0) {
                    try self.appendLiteral(dst, "[");
                    for (v.fields, 0..) |field, k| {
                        if (k != 0) try self.appendLiteral(dst, ", ");
                        const piece = try self.slots(1);
                        try self.format(piece, src + field.offset, field.type, line);
                        try self.append(dst, piece);
                    }
                    try self.appendLiteral(dst, "]");
                }
                try self.jump(end);
                try self.label(next);
            }
            try self.halt(line, "broken choice value");
            try self.label(end);
        },
    }
}


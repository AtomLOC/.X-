//! Expressions.

const std = @import("std");
const diag = @import("../diag.zig");
const ast = @import("../ast.zig");
const ir = @import("../ir.zig");
const types = @import("../types.zig");
const root_file = @import("../check.zig");
const nonneg = @import("nonneg.zig");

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

/// Whether a fixed number is written with a fraction, so it decides the kind.
pub fn hasReal(e: *const ast.Expr) bool {
    return switch (e.data) {
        .real => true,
        .unary => |u| hasReal(u.value),
        .binary => |b| hasReal(b.left) or hasReal(b.right),
        else => false,
    };
}

/// A fixed number with no kind of its own, which takes the kind asked for.
pub fn isLiteral(self: *Checker, e: *const ast.Expr) bool {
    return switch (e.data) {
        .number, .real => true,
        .unary => |u| u.op == .neg and self.isLiteral(u.value),
        .binary => |b| switch (b.op) {
            .add, .sub, .mul, .div, .mod => self.isLiteral(b.left) and self.isLiteral(b.right),
            else => false,
        },
        .name => |name| if (self.find(name) != null) false else if (self.consts.get(self.global(name) catch return false)) |k|
            k.type == null and k.value.data != .text and k.value.data != .truth
        else
            false,
        else => false,
    };
}

/// The full name of the fixed value `e` may name: `limit` or `file.limit`.
fn fixedName(self: *Checker, e: *const ast.Expr) Error!?[]const u8 {
    if (e.data == .name and self.find(e.data.name) == null) return try self.global(e.data.name);
    if (e.data == .field) {
        const f = e.data.field;
        if (f.base.data == .name and self.find(f.base.data.name) == null and self.modules.contains(f.base.data.name))
            return try self.member(f.base.data.name, f.name, e.line);
    }
    return null;
}

/// The choice named by `Choice` or `file.Choice`.
fn choiceNamed(self: *Checker, e: *const ast.Expr) Error!?*Type {
    if (e.data == .name and self.find(e.data.name) == null) return self.typeNamed(e.data.name);
    if (try fixedName(self, e)) |full| return self.types_by_name.get(full);
    return null;
}

/// Naming a task where a task kind is wanted makes a value that can be called.
fn taskValue(self: *Checker, e: *const ast.Expr, want: *Type) Error!?Value {
    const full = if (e.data == .name and self.find(e.data.name) == null)
        try self.global(e.data.name)
    else if (try fixedName(self, e)) |found|
        found
    else
        return null;
    const info = self.tasks.get(full) orelse return null;
    if (info.generic) return self.d.fail(e.line, "a generic task cannot be held; write one for the kinds wanted", .{});
    const shape = want.shape.?;
    var same = info.params.len == shape.params.len and info.gives == shape.gives and info.errs == shape.errs;
    if (same) {
        for (info.params, shape.params) |a, b| same = same and a.mode == b.mode and a.type == b.type;
    }
    if (!same) return self.d.fail(e.line, "`{s}` does not take and give what `{s}` says", .{ info.node.name, want.name });
    const out = try self.temp(want);
    try self.emit(.{ .op = .func_addr, .dst = idx(out.slot), .imm = info.index });
    return out;
}

pub fn value(self: *Checker, e: *const ast.Expr, want: ?*Type, use: Use) Error!Value {
    if (want) |w| {
        if (w.tag == .task) {
            if (try taskValue(self, e, w)) |made| return made;
        }
    }
    // A fixed value used by name keeps the kind it states.
    if (try fixedName(self, e)) |full| {
        if (self.consts.get(full)) |k| {
            switch (k.value.data) {
                .real, .text, .truth => return self.fit(try self.value(k.value, k.type orelse want, use), want, e.line),
                else => if (k.type) |t| return self.fit(try self.number((try self.constant(k.value)).?, t, e.line), want, e.line),
            }
        }
    }
    if (try self.constant(e)) |n| {
        const t = if (want) |w| (if (w.isInt() or w.tag == .real) w else &types.whole) else &types.whole;
        return self.fit(try self.number(n, t, e.line), want, e.line);
    }
    switch (e.data) {
        .number => unreachable,
        .real => |x| {
            const t = if (want) |w| (if (w.tag == .real) w else &types.real) else &types.real;
            const v = try self.temp(t);
            const kept: f64 = if (t.bits == 32) @as(f32, @floatCast(x)) else x;
            if (!std.math.isFinite(kept)) return self.d.fail(e.line, "this number is too large for `{s}`", .{t.name});
            try self.setConst(v.slot, @bitCast(kept));
            return self.fit(v, want, e.line);
        },
        .none => {
            const t = want orelse return self.d.fail(e.line, "say which kind of `none` this is, like `~ maybe whole`", .{});
            if (t.some == null) return self.d.fail(e.line, "`none` is not a `{s}`", .{t.name});
            const v = try self.temp(t);
            try self.zeroWords(v.slot, t.words);
            return v;
        },
        .truth => |b| {
            const v = try self.temp(&types.truth);
            try self.setConst(v.slot, @intFromBool(b));
            return self.fit(v, want, e.line);
        },
        .text => |parts| return self.fit(try self.textValue(parts, e.line), want, e.line),
        .fill => |f| return self.fit(try self.fillRow(f.kind, f.value), want, e.line),
        .list => |items| return self.fit(try self.literalList(items, want, e.line), want, e.line),
        .name, .field, .index => {
            // `.size` of a row or text, and `#` on a text.
            if (e.data == .field and std.mem.eql(u8, e.data.field.name, "size")) {
                const base = e.data.field.base;
                if (base.data == .text or base.data == .call or base.data == .index or base.data == .list) {
                    const v = try self.value(base, null, .borrow);
                    if (v.type.tag == .list) {
                        const n = try self.temp(&types.whole);
                        try self.copyWords(n.slot, try self.listSize(v.slot), 1);
                        return self.fit(n, want, e.line);
                    }
                    if (v.type.tag == .table) {
                        const n = try self.temp(&types.whole);
                        try self.copyWords(n.slot, try self.tableSize(v.slot), 1);
                        return self.fit(n, want, e.line);
                    }
                    if (v.type.tag == .text) return self.fit(try self.textSize(v.slot), want, e.line);
                    if (v.type.tag == .row) return self.fit(try self.number(v.type.len, &types.whole, e.line), want, e.line);
                    return self.fit(try self.part(v, try self.fieldOf(v.type, "size", e.line)), want, e.line);
                }
                if (try self.place(base)) |p| {
                    if (p.type.tag == .row) return self.fit(try self.number(p.type.len, &types.whole, e.line), want, e.line);
                    if (p.type.tag == .text) return self.fit(try self.textSize((try self.read(p)).slot), want, e.line);
                    if (p.type.tag == .list or p.type.tag == .table) {
                        const word = try self.wordOf(p);
                        const n = try self.temp(&types.whole);
                        try self.copyWords(n.slot, if (p.type.tag == .list) try self.listSize(word) else try self.tableSize(word), 1);
                        return self.fit(n, want, e.line);
                    }
                }
            }
            if (e.data == .index) {
                const x = e.data.index;
                if (try self.place(x.base)) |base| {
                    if (base.type.tag == .text) return self.fit(try self.letterAt((try self.read(base)).slot, x.at, e.line), want, e.line);
                    const p = try self.item(base, x.at, e.line, false);
                    if (use == .own and p.type.holds)
                        return self.d.fail(e.line, "`{s}` holds memory and is not copied silently; write `copy` or `move`", .{p.type.name});
                    if (p.type.deep) return self.fit(try self.borrowPlace(p), want, e.line);
                    return self.fit(try self.read(p), want, e.line);
                }
                const v = try self.value(x.base, null, .borrow);
                if (v.type.tag != .text) return self.d.fail(e.line, "give the row a name before taking an item from it", .{});
                return self.fit(try self.letterAt(v.slot, x.at, e.line), want, e.line);
            }
            if (try self.place(e)) |p| {
                if (use == .own and p.type.holds)
                    return self.d.fail(e.line, "`{s}` holds memory and is not copied silently; write `copy` or `move`", .{p.type.name});
                if (p.type.deep) return self.fit(try self.borrowPlace(p), want, e.line);
                return self.fit(try self.read(p), want, e.line);
            }
            const f = e.data.field;
            if (try choiceNamed(self, f.base)) |t| return self.fit(try self.variant(t, f.name, &.{}, e.line), want, e.line);
            // A field of a freshly made value.
            const base = try self.value(f.base, null, .borrow);
            const field = try self.fieldOf(base.type, f.name, e.line);
            return self.fit(try self.part(base, field), want, e.line);
        },
        .call => {
            if (self.someArgument(e)) |inner| {
                const kind: ?*Type = if (want) |w| w.some else null;
                const v = try self.value(inner, kind, .own);
                const t = try self.maybeType(v.type, e.line);
                const out = try self.temp(t);
                try self.zeroWords(out.slot, t.words);
                try self.setConst(out.slot, 1);
                try self.transfer(out.slot + 1, v);
                return self.fit(out, want, e.line);
            }
            return self.fit(try self.callValue(e), want, e.line);
        },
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
                if (t.tag == .real) {
                    const out = try self.temp(t);
                    try self.emit(.{ .op = .real, .sub = @backingInt(ir.RealOp.neg), .width = t.bits, .dst = idx(out.slot), .a = idx(v.slot), .b = -1 });
                    return self.fit(out, want, e.line);
                }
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

/// One field of a value that has no name.
pub fn part(self: *Checker, base: Value, field: types.Field) Error!Value {
    const out = try self.temp(field.type);
    try self.copyWords(out.slot, base.slot + field.offset, field.type.words);
    try self.counted(.retain, out.slot, field.type);
    return out;
}

pub fn textSize(self: *Checker, source: u32) Error!Value {
    const out = try self.temp(&types.whole);
    try self.callLib(.text_size, &.{source}, out.slot);
    return out;
}

/// `t#i`: the character at `i`, as a text.
pub fn letterAt(self: *Checker, source: u32, at: *const ast.Expr, line: u32) Error!Value {
    const from = try self.value(at, &types.whole, .borrow);
    const one = try self.slots(1);
    try self.setConst(one, 1);
    return self.textPart(source, from.slot, one, line);
}

/// The value inside `some[...]`, if this expression is one.
pub fn someArgument(self: *Checker, e: *const ast.Expr) ?*const ast.Expr {
    if (e.data != .call) return null;
    const c = e.data.call;
    if (c.target.data != .name or !std.mem.eql(u8, c.target.data.name, "some")) return null;
    if (self.find("some") != null or c.args.len != 1 or c.args[0].name != null or c.args[0].mode != .read) return null;
    return c.args[0].value;
}

pub fn moveOut(self: *Checker, e: *const ast.Expr, line: u32) Error!Value {
    if (self.f.promise_limit != null) return self.d.fail(line, "moving a value is not allowed in a promise", .{});
    if (e.data != .name) return self.d.fail(line, "only a whole name can be moved", .{});
    const p = (try self.place(e)).?;
    const local = self.f.locals.items[p.local];
    if (!local.owned()) return self.d.fail(line, "`{s}` is borrowed, so it cannot be moved", .{local.name});
    try self.unlocked(p.local, self.f.locks.items.len, line);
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

    // `m is none` looks only at which case `m` is.
    if ((b.op == .eq or b.op == .ne) and b.right.data == .none) {
        const v = try self.value(b.left, null, .borrow);
        if (v.type.some == null) return self.d.fail(e.line, "only a `maybe` can be `none`, not `{s}`", .{v.type.name});
        const out = try self.temp(&types.truth);
        const zero = try self.slots(1);
        try self.setConst(zero, 0);
        const c: ir.Cond = if (b.op == .eq) .eq else .ne;
        try self.emit(.{ .op = .cmp, .sub = @backingInt(c), .dst = idx(out.slot), .a = idx(v.slot), .b = idx(zero) });
        return out;
    }

    // A bare number takes its kind from the other side, so lower that side first.
    var left: Value = undefined;
    var right: Value = undefined;
    if (self.isLiteral(b.left) and !(hasReal(b.left) and self.isLiteral(b.right))) {
        right = try self.value(b.right, null, .borrow);
        left = try self.value(b.left, right.type.plain(), .borrow);
    } else {
        left = try self.value(b.left, null, .borrow);
        right = try self.value(b.right, if (self.isLiteral(b.right)) left.type.plain() else null, .borrow);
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
        if (t.tag == .text) {
            // Ordered by the numbers of their characters.
            const order = try self.temp(&types.whole);
            try self.callLib(.text_compare, &.{ left.slot, right.slot }, order.slot);
            const zero = try self.slots(1);
            try self.setConst(zero, 0);
            try self.emit(.{ .op = .cmp, .sub = @backingInt(c), .dst = idx(out.slot), .a = idx(order.slot), .b = idx(zero) });
            return out;
        }
        if (t.tag == .real) {
            try self.emit(.{ .op = .fcmp, .sub = @backingInt(c), .dst = idx(out.slot), .a = idx(left.slot), .b = idx(right.slot) });
            return out;
        }
        if (!(t.isInt() or (t.tag == .truth and equality)))
            return self.d.fail(e.line, "`{s}` values cannot be compared this way yet", .{t.name});
        try self.emit(.{ .op = .cmp, .sub = @backingInt(c), .sign = @intFromBool(t.signed), .dst = idx(out.slot), .a = idx(left.slot), .b = idx(right.slot) });
        return out;
    }

    if (t.tag == .real) {
        const how: ir.RealOp = switch (b.op) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            .div => .div,
            else => return self.d.fail(e.line, "`mod` and the wrapping operators work on whole numbers", .{}),
        };
        const out = try self.temp(t);
        try self.emit(.{ .op = .real, .sub = @backingInt(how), .width = t.bits, .dst = idx(out.slot), .a = idx(left.slot), .b = idx(right.slot), .line = e.line });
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
    // A number that is never below zero, divided by a positive one, gives the same answer
    // either way, and the unsigned sequence is shorter. In a promise, `result` is not the
    // body's own name, so the body's analysis is not used there.
    // For an unsigned division, `imm` is the number's ceiling when a loop counter gives it, else 0.
    var unsigned = false;
    var ceiling: i64 = 0;
    if (op == .div or op == .mod) {
        if (try self.constant(b.right)) |n| {
            if (n == 0) return self.d.fail(e.line, "division by zero", .{});
            unsigned = n > 0 and self.f.promise_limit == null and nonneg.holds(b.left, &self.f.nonneg);
            if (unsigned and b.left.data == .name) {
                if (self.find(b.left.data.name)) |k| ceiling = self.f.locals.items[k].limit orelse 0;
            }
        }
    }
    const out = try self.temp(t);
    try self.emit(.{ .op = op, .width = t.bits, .sign = @intFromBool(t.signed and !unsigned), .dst = idx(out.slot), .a = idx(left.slot), .b = idx(right.slot), .imm = ceiling, .line = e.line });
    return out;
}

pub fn textValue(self: *Checker, parts: []const ast.Part, line: u32) Error!Value {
    const acc = try self.temp(&types.text);
    if (parts.len == 0) {
        try self.literal(acc.slot, "");
        return acc;
    }
    for (parts, 0..) |piece_of, i| {
        const mark = self.f.temps.items.len;
        const piece = try self.temp(&types.text);
        switch (piece_of) {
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
        .task => return self.d.fail(line, "a task cannot be put in a text", .{}),
        .list, .table => return self.d.fail(line, "a whole {s} cannot be put in a text; go through it with `each`", .{if (t.tag == .list) "list" else "table"}),
        .real => {
            const width = try self.slots(1);
            try self.setConst(width, t.bits);
            try self.callLib(.real_text, &.{ src, width }, dst);
        },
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


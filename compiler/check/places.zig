//! Names, the storage they refer to, and fixed numbers.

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

// ───────────────────────── names and places ─────────────────────────

pub fn find(self: *Checker, name: []const u8) ?u32 {
    const locals = self.f.locals.items;
    if (self.f.promise_limit) |limit| {
        if (std.mem.eql(u8, name, "result")) {
            if (self.f.result_local) |r| return @intCast(r);
        }
        for (locals[0..limit], 0..) |local, i| {
            if (std.mem.eql(u8, local.name, name)) return @intCast(i);
        }
        return null;
    }
    var i = locals.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, locals[i].name, name)) return @intCast(i);
    }
    return null;
}

pub fn addLocal(self: *Checker, name: []const u8, t: *Type, how: How, line: u32) Error!u32 {
    for (self.f.locals.items) |local| {
        if (std.mem.eql(u8, local.name, name))
            return self.d.fail(line, "`{s}` already exists here; a name may not hide another", .{name});
        if (std.ascii.eqlIgnoreCase(local.name, name))
            return self.d.fail(line, "`{s}` and `{s}` differ only by case", .{ name, local.name });
    }
    const full = try self.global(name);
    if (self.tasks.contains(full) or (try self.typeNamed(name)) != null or self.foreign.contains(full) or self.consts.contains(full))
        return self.d.fail(line, "`{s}` is already the name of a task, kind or fixed value", .{name});
    if (self.used.contains(name))
        return self.d.fail(line, "`{s}` is the name of a library or a file", .{name});
    if (std.mem.eql(u8, name, "some"))
        return self.d.fail(line, "`some` makes a `maybe`, so it cannot name a value", .{});
    const slot = try self.slots(t.words);
    try self.f.locals.append(self.arena, .{ .name = name, .type = t, .slot = slot, .how = how });
    return @intCast(self.f.locals.items.len - 1);
}

/// Note that a list or table inside this local is being looked into until the
/// statement ends.
pub fn lock(self: *Checker, local: u32) Error!void {
    try self.f.locks.append(self.arena, local);
}

/// Refuse to change a local that was locked before `mark`.
pub fn unlocked(self: *Checker, local: u32, mark: usize, line: u32) Error!void {
    for (self.f.locks.items[0..mark]) |held| {
        if (held == local)
            return self.d.fail(line, "`{s}` cannot change here: something is still looking inside it", .{self.f.locals.items[local].name});
    }
}

/// The value of a place that holds a list or table, looked at without copying.
/// Its owner is locked, and nothing releases what is returned.
pub fn borrowPlace(self: *Checker, p: Place) Error!Value {
    const v: Value = .{ .slot = try self.slots(p.type.words), .type = p.type };
    try self.loadRaw(p, v.slot);
    try self.lock(p.local);
    return v;
}

pub fn usable(self: *Checker, i: u32, line: u32) Error!Local {
    const local = self.f.locals.items[i];
    if (local.moved != 0)
        return self.d.fail(line, "`{s}` was moved on line {d} and cannot be used any more", .{ local.name, diag.lineOf(local.moved) });
    return local;
}

/// The storage an expression names, or null if it is not a name or a field.
pub fn place(self: *Checker, e: *const ast.Expr) Error!?Place {
    switch (e.data) {
        .name => |name| {
            const i = self.find(name) orelse {
                // A fixed value is a value, but it is stored nowhere.
                if (self.consts.contains(try self.global(name))) return null;
                if (self.tasks.contains(try self.global(name))) return self.d.fail(e.line, "`{s}` is a task; call it with `{s}[...]`", .{ name, name });
                return self.d.fail(e.line, "there is nothing called `{s}` here", .{name});
            };
            const local = try self.usable(i, e.line);
            return .{ .indirect = local.how == .change_param, .slot = local.slot, .offset = 0, .type = local.type, .local = i };
        },
        .field => |f| {
            // `Choice.case`, `file.thing` and `file.Choice.case` name no storage.
            if (f.base.data == .name and self.find(f.base.data.name) == null and
                ((try self.typeNamed(f.base.data.name)) != null or self.modules.contains(f.base.data.name))) return null;
            if (f.base.data == .field and f.base.data.field.base.data == .name and
                self.find(f.base.data.field.base.data.name) == null and self.modules.contains(f.base.data.field.base.data.name)) return null;
            var base = try self.place(f.base) orelse return null;
            // `.size` of anything but a record is worked out, not stored.
            if (base.type.tag != .record and std.mem.eql(u8, f.name, "size")) return null;
            const field = try self.fieldOf(base.type, f.name, e.line);
            base.offset += field.offset;
            base.type = field.type;
            return base;
        },
        .index => |x| {
            const base = try self.place(x.base) orelse return null;
            // An item of a text is made when read; it is not stored anywhere.
            if (base.type.tag == .text) return null;
            return try self.item(base, x.at, e.line, false);
        },
        else => return null,
    }
}

/// Whether `at` is a counter that its loop keeps below the size of the list at `list`.
fn staysBelow(self: *Checker, list: u32, at: *const ast.Expr) bool {
    if (at.data != .name) return false;
    const i = self.find(at.data.name) orelse return false;
    const bound = self.f.locals.items[i].below orelse return false;
    return bound == list;
}

/// The place of one item of a row. Outside the row is a compile error when the
/// number is fixed, and a halt when it is only known while running.
pub fn item(self: *Checker, base: Place, at: *const ast.Expr, line: u32, make: bool) Error!Place {
    if (base.type.tag == .list or base.type.tag == .table) {
        // The index may not change the list while its address is being worked out.
        try self.lock(base.local);
        const table = base.type.tag == .table;
        if (!table) {
            if (try self.constant(at)) |n| {
                if (n < 0) return self.d.fail(line, "item {d} is outside a list; the first is item 0", .{n});
            }
        }
        const key = try self.value(at, if (table) base.type.key.? else null, .borrow);
        if (!table and !key.type.isInt()) return self.d.fail(line, "an item number is a whole number, not `{s}`", .{key.type.name});
        _ = try self.usable(base.local, line);
        var out = base;
        out.indirect = true;
        out.offset = 0;
        out.type = if (table) base.type.entry.?.fields[1].type else base.type.elem.?;
        out.slot = if (table) try self.tableItem(base, key, make, line) else try self.listItem(base, key.slot, !table and staysBelow(self, base.local, at), line);
        return out;
    }
    if (base.type.tag != .row) return self.d.fail(line, "`#` needs a row, list or table, not `{s}`", .{base.type.name});
    const elem = base.type.elem.?;
    const len = base.type.len;
    var out = base;
    out.type = elem;
    if (try self.constant(at)) |n| {
        if (n < 0 or n >= len) return self.d.fail(line, "item {d} is outside a row of {d}; the first is item 0", .{ n, len });
        out.offset += @as(u32, @intCast(n)) * elem.words;
        return out;
    }
    const index = try self.value(at, null, .borrow);
    if (!index.type.isInt()) return self.d.fail(line, "an item number is a whole number, not `{s}`", .{index.type.name});
    // Working out the number may have moved the row itself away.
    _ = try self.usable(base.local, line);
    if (index.type.low < 0 or index.type.high >= len) {
        const low = @max(index.type.low, 0);
        const high = @min(index.type.high, len - 1);
        if (low > high) return self.d.fail(line, "a `{s}` is never inside a row of {d}", .{ index.type.name, len });
        try self.emit(.{ .op = .range, .sub = 1, .a = idx(index.slot), .imm = bits(low), .imm2 = bits(high), .sign = @intFromBool(index.type.signed), .line = line });
    }
    const pointer = try self.slots(1);
    if (base.indirect) {
        try self.emit(.{ .op = .addi, .dst = idx(pointer), .a = idx(base.slot), .imm = base.offset });
    } else {
        try self.emit(.{ .op = .addr, .dst = idx(pointer), .a = idx(base.slot), .imm = base.offset, .imm2 = base.type.words });
    }
    try self.emit(.{ .op = .index, .dst = idx(pointer), .a = idx(pointer), .b = idx(index.slot), .imm = elem.words });
    out.indirect = true;
    out.slot = pointer;
    out.offset = 0;
    return out;
}

/// `row[n] of K[value]`: every item starts with the same value.
pub fn fillRow(self: *Checker, ref: ast.TypeRef, first: *const ast.Expr) Error!Value {
    const t = try self.lookupType(ref);
    const elem = t.elem.?;
    const out = try self.temp(t);
    const each_item = try self.value(first, elem, .borrow);
    for (0..t.len) |i| {
        const slot = out.slot + @as(u32, @intCast(i)) * elem.words;
        try self.copyWords(slot, each_item.slot, elem.words);
        try self.counted(.retain, slot, elem);
    }
    return out;
}

pub fn fieldOf(self: *Checker, t: *Type, name: []const u8, line: u32) Error!types.Field {
    if (t.tag == .record) {
        for (t.fields) |field| {
            if (std.mem.eql(u8, field.name, name)) return field;
        }
    }
    return self.d.fail(line, "`{s}` has no field called `{s}`", .{ t.name, name });
}

pub fn loadRaw(self: *Checker, p: Place, dst: u32) Error!void {
    if (!p.indirect) return self.copyWords(dst, p.slot + p.offset, p.type.words);
    var k: u32 = 0;
    while (k < p.type.words) : (k += 1)
        try self.emit(.{ .op = .load, .dst = idx(dst + k), .a = idx(p.slot), .imm = p.offset + k });
}

/// A counted copy of what is stored in a place.
pub fn read(self: *Checker, p: Place) Error!Value {
    const v = try self.temp(p.type);
    try self.loadRaw(p, v.slot);
    try self.counted(.retain, v.slot, p.type);
    return v;
}

/// Put `v` into a place, releasing what was there. `v` is used up.
pub fn store(self: *Checker, p: Place, v: Value) Error!void {
    if (p.type.holds) {
        const old = try self.slots(p.type.words);
        try self.loadRaw(p, old);
        try self.counted(.release, old, p.type);
    }
    if (!p.indirect) {
        try self.copyWords(p.slot + p.offset, v.slot, p.type.words);
    } else {
        var k: u32 = 0;
        while (k < p.type.words) : (k += 1)
            try self.emit(.{ .op = .store, .a = idx(p.slot), .imm = p.offset + k, .b = idx(v.slot + k) });
    }
    if (p.type.holds) try self.zeroWords(v.slot, p.type.words);
}

/// Move `v` into fresh slots such as a new local. `v` is used up.
pub fn transfer(self: *Checker, dst: u32, v: Value) Error!void {
    try self.copyWords(dst, v.slot, v.type.words);
    if (v.type.holds) try self.zeroWords(v.slot, v.type.words);
}

// ───────────────────────── constants and conversions ─────────────────────────

/// The value of an expression made only of numbers, or null.
pub fn constant(self: *Checker, e: *const ast.Expr) Error!?i128 {
    switch (e.data) {
        .number => |n| return n,
        // A fixed whole number used by name.
        .field => |f| {
            if (f.base.data != .name or self.find(f.base.data.name) != null or !self.modules.contains(f.base.data.name)) return null;
            const full = try self.member(f.base.data.name, f.name, e.line) orelse return null;
            const k = self.consts.get(full) orelse return null;
            return switch (k.value.data) {
                .real, .text, .truth => null,
                else => try self.constant(k.value),
            };
        },
        .name => |name| {
            if (self.find(name) != null) return null;
            const k = self.consts.get(try self.global(name)) orelse return null;
            return switch (k.value.data) {
                .real, .text, .truth => null,
                else => try self.constant(k.value),
            };
        },
        .unary => |u| {
            if (u.op != .neg) return null;
            const v = try self.constant(u.value) orelse return null;
            return -v;
        },
        .binary => |b| {
            switch (b.op) {
                .add, .sub, .mul, .div, .mod => {},
                else => return null,
            }
            const l = try self.constant(b.left) orelse return null;
            const r = try self.constant(b.right) orelse return null;
            if ((b.op == .div or b.op == .mod) and r == 0) return self.d.fail(e.line, "division by zero", .{});
            const result = switch (b.op) {
                .add => std.math.add(i128, l, r),
                .sub => std.math.sub(i128, l, r),
                .mul => std.math.mul(i128, l, r),
                .div => std.math.divTrunc(i128, l, r),
                .mod => @as(error{}!i128, @mod(l, if (r < 0) -r else r) + @as(i128, if (r < 0 and @mod(l, -r) != 0) r else 0)),
                else => unreachable,
            } catch return self.d.fail(e.line, "this number is too large", .{});
            // Keep constants within the range of the widest kinds.
            if (result < types.whole.low or result > types.natural.high) return self.d.fail(e.line, "this number is too large", .{});
            return result;
        },
        else => return null,
    }
}

/// The same bits as a signed 64-bit number.
pub fn bits(n: i128) i64 {
    const low: u64 = @truncate(@as(u128, @bitCast(n)));
    return @bitCast(low);
}

pub fn mismatch(self: *Checker, have: *Type, want: *Type, line: u32) Error {
    if (want.tag == .limited) return self.d.fail(line, "this is `{s}`, but `{s}` is needed; write `{s}[...]` to check and convert it", .{ have.name, want.name, want.name });
    if (want.isInt() and have.isInt()) return self.d.fail(line, "this is `{s}`, but `{s}` is needed; write `{s}[...]` to convert it", .{ have.name, want.name, want.name });
    return self.d.fail(line, "this is `{s}`, but `{s}` is needed", .{ have.name, want.name });
}

/// Apply the only silent step allowed: a limited kind used as its own base.
pub fn fit(self: *Checker, v: Value, want: ?*Type, line: u32) Error!Value {
    const w = want orelse return v;
    if (v.type == w) return v;
    if (v.type.base == w) return .{ .slot = v.slot, .type = w };
    return self.mismatch(v.type, w, line);
}

/// `Kind[value]`: a checked change of integer kind.
pub fn convert(self: *Checker, target: *Type, args: []const ast.Arg, line: u32) Error!Value {
    if (args.len != 1 or args[0].name != null or args[0].mode != .read)
        return self.d.fail(line, "`{s}[...]` takes one value", .{target.name});
    if (try self.constant(args[0].value)) |n| return self.number(n, target, line);
    const v = try self.value(args[0].value, if (args[0].value.data == .real and target.tag == .real) target else null, .borrow);
    if (target.tag == .real) {
        if (v.type.tag != .real and !v.type.isInt()) return self.d.fail(line, "`{s}` cannot be made from `{s}`", .{ target.name, v.type.name });
        const out = try self.temp(target);
        if (v.type.tag == .real and !(target.bits == 32 and v.type.bits == 64)) {
            try self.copyWords(out.slot, v.slot, 1);
            return out;
        }
        const how: ir.RealOp = if (v.type.tag == .real) .single else if (v.type.plain().signed) .from_whole else .from_natural;
        try self.emit(.{ .op = .real, .sub = @backingInt(how), .width = target.bits, .dst = idx(out.slot), .a = idx(v.slot), .b = -1, .line = line });
        return out;
    }
    if (v.type.tag == .real) {
        // The fraction is dropped; a number that does not fit is a halt.
        const out = try self.temp(target);
        const signed = target.plain().signed;
        const how: ir.RealOp = if (signed) .to_whole else .to_natural;
        try self.emit(.{ .op = .real, .sub = @backingInt(how), .width = 64, .dst = idx(out.slot), .a = idx(v.slot), .b = -1, .line = line });
        const full_low: i128 = if (signed) types.whole.low else 0;
        const full_high: i128 = if (signed) types.whole.high else types.natural.high;
        if (target.low > full_low or target.high < full_high)
            try self.emit(.{ .op = .range, .a = idx(out.slot), .imm = bits(target.low), .imm2 = bits(target.high), .sign = @intFromBool(signed), .line = line });
        return out;
    }
    if (!v.type.isInt()) return self.d.fail(line, "`{s}` cannot be made from `{s}`", .{ target.name, v.type.name });
    const out = try self.temp(target);
    try self.copyWords(out.slot, v.slot, 1);
    if (v.type.low < target.low or v.type.high > target.high) {
        const low = @max(v.type.low, target.low);
        const high = @min(v.type.high, target.high);
        if (low > high) return self.d.fail(line, "a `{s}` can never fit in `{s}`", .{ v.type.name, target.name });
        try self.emit(.{ .op = .range, .a = idx(out.slot), .imm = bits(low), .imm2 = bits(high), .sign = @intFromBool(v.type.signed), .line = line });
    }
    return out;
}

pub fn number(self: *Checker, n: i128, t: *Type, line: u32) Error!Value {
    if (t.tag == .real) {
        const v = try self.temp(t);
        const x: f64 = if (t.bits == 32) @as(f32, @floatFromInt(n)) else @floatFromInt(n);
        try self.setConst(v.slot, @bitCast(x));
        return v;
    }
    if (!t.isInt()) return self.d.fail(line, "a number is not a `{s}`", .{t.name});
    if (n < t.low or n > t.high) return self.d.fail(line, "{d} does not fit in `{s}` ({d}..{d})", .{ n, t.name, t.low, t.high });
    const v = try self.temp(t);
    try self.setConst(v.slot, bits(n));
    return v;
}


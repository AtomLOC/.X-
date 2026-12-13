//! Calling tasks and making values.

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
const crossing = Checker.crossing;

// ───────────────────────── calls and construction ─────────────────────────

/// A task and what is passed to it; a call written `value.task[...]` has the
/// value put in front.
const Bound = struct {
    info: *TaskInfo,
    args: []const ast.Arg,
    /// The value holding the task, when the call is through one.
    through: ?*const ast.Expr = null,
};

const Callee = union(enum) {
    task: Bound,
    convert: *Type,
    record: *Type,
    variant: struct { type: *Type, name: []const u8 },
    library: struct { name: []const u8, task: []const u8 },
    some,
    foreign: *ForeignInfo,
    /// `value.name[...]` on a list or table.
    method: struct { base: *const ast.Expr, name: []const u8 },
};

/// The kind a name, field or item will have, without working anything out.
pub fn staticType(self: *Checker, e: *const ast.Expr) ?*Type {
    switch (e.data) {
        .name => |name| {
            const i = self.find(name) orelse return null;
            return self.f.locals.items[i].type;
        },
        .field => |f| {
            const base = self.staticType(f.base) orelse return null;
            if (base.tag != .record) return null;
            for (base.fields) |field| {
                if (std.mem.eql(u8, field.name, f.name)) return field.type;
            }
            return null;
        },
        .index => |x| {
            const base = self.staticType(x.base) orelse return null;
            return switch (base.tag) {
                .row, .list => base.elem,
                .table => base.entry.?.fields[1].type,
                else => null,
            };
        },
        .call => |c| {
            if (c.target.data != .name or self.find(c.target.data.name) != null) return null;
            const name = c.target.data.name;
            if (self.tasks.get(self.global(name) catch return null)) |info| return info.gives;
            const t = (self.typeNamed(name) catch return null) orelse return null;
            return t;
        },
        .unary => |u| return if (u.op == .copy or u.op == .move) self.staticType(u.value) else null,
        else => return null,
    }
}

/// The task called `name` inside the record that `e` is, if there is one.
fn inRecord(self: *Checker, e: *const ast.Expr, name: []const u8, line: u32) Error!?*TaskInfo {
    const t = self.staticType(e) orelse return null;
    if (t.tag != .record) return null;
    const full = try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ t.name, name });
    const info = self.tasks.get(full) orelse return null;
    if (!std.mem.eql(u8, info.module, self.module) and !self.public_names.contains(full))
        return self.d.fail(line, "`{s}` is not `public` in `{s}`", .{ name, t.name });
    return info;
}

fn onValue(self: *Checker, info: *TaskInfo, base: *const ast.Expr, args: []const ast.Arg) Error!Callee {
    const all = try self.arena.alloc(ast.Arg, args.len + 1);
    all[0] = .{ .name = null, .mode = info.params[0].mode, .value = @constCast(base) };
    @memcpy(all[1..], args);
    return bind(self, info, all, base.line);
}

/// A generic task is replaced by the copy for the kinds it is given.
fn bind(self: *Checker, info: *TaskInfo, args: []const ast.Arg, line: u32) Error!Callee {
    return .{ .task = .{ .info = try self.concrete(info, args, line), .args = args } };
}

/// A method call. Null when it changes its value and gives nothing back.
pub fn methodValue(self: *Checker, base: *const ast.Expr, name: []const u8, args: []const ast.Arg, line: u32) Error!?Value {
    const containers = @import("containers.zig");
    // Locks held before this call, which a change must not disturb.
    const mark = self.f.locks.items.len;
    if (self.staticType(base)) |t| {
        try self.knownMethod(t, name, args, line);
        const changing = containers.changes(name) or (t.tag == .table and std.mem.eql(u8, name, "remove"));
        const values = try self.methodArgs(t, name, args);
        const p = try self.place(base) orelse return self.d.fail(line, "`{s}` needs a name to work on", .{name});
        if (!changing) return try self.lookingMethod(p.type, try self.wordOf(p), name, values, line);
        const local = self.f.locals.items[p.local];
        if (local.how != .flex and local.how != .change_param)
            return self.d.fail(line, "`{s}` is not flexible, so it cannot change", .{local.name});
        if (self.f.promise_limit != null) return self.d.fail(line, "changing a value is not allowed in a promise", .{});
        try self.unlocked(p.local, mark, line);
        return self.changingMethod(p, name, values, line);
    }
    // On a value with no name, only looking makes sense.
    const v = try self.value(base, null, .borrow);
    try self.knownMethod(v.type, name, args, line);
    if (containers.changes(name)) return self.d.fail(line, "give the {s} a name before changing it", .{v.type.name});
    const values = try self.methodArgs(v.type, name, args);
    return try self.lookingMethod(v.type, v.slot, name, values, line);
}

/// A call of a task held in a value: `order[a, b]`, `sorter.before[a, b]`.
fn held(self: *Checker, target: *const ast.Expr, args: []const ast.Arg) ?Callee {
    const t = self.staticType(target) orelse return null;
    if (t.tag != .task) return null;
    return .{ .task = .{ .info = t.shape.?, .args = args, .through = target } };
}

pub fn callee(self: *Checker, target: *const ast.Expr, args: []const ast.Arg) Error!Callee {
    if (held(self, target, args)) |found| return found;
    switch (target.data) {
        .name => |name| {
            if (self.find(name) == null) {
                const full = try self.global(name);
                if (self.tasks.get(full)) |t| return bind(self, t, args, target.line);
                if (self.foreign.get(full)) |t| return .{ .foreign = t };
                if (try self.typeNamed(name)) |t| return made(self, t, name, target.line);
                if (std.mem.eql(u8, name, "some")) return .some;
                // `draw[thing]` is `thing.draw[]`.
                if (args.len != 0) {
                    if (try inRecord(self, args[0].value, name, target.line)) |t| return bind(self, t, args, target.line);
                }
            }
            return self.d.fail(target.line, "there is no task called `{s}`", .{name});
        },
        .field => |f| {
            if (f.base.data == .name and self.find(f.base.data.name) == null) {
                const base = f.base.data.name;
                // The tasks of `text` need no `use`: it is the kind's own name.
                if (std.mem.eql(u8, base, "text")) return .{ .library = .{ .name = base, .task = f.name } };
                const libraries = [_][]const u8{ "screen", "clock", "math", "bits", "program" };
                for (libraries) |known| {
                    if (!std.mem.eql(u8, base, known)) continue;
                    if (!self.used.contains(base)) return self.d.fail(target.line, "write `use {s}` at the top of the file", .{base});
                    return .{ .library = .{ .name = base, .task = f.name } };
                }
                if (try self.member(base, f.name, target.line)) |full| {
                    if (self.tasks.get(full)) |t| return bind(self, t, args, target.line);
                    if (self.types_by_name.get(full)) |t| return made(self, t, full, target.line);
                    return self.d.fail(target.line, "`{s}` cannot be called", .{full});
                }
                if (try self.typeNamed(base)) |t| return .{ .variant = .{ .type = t, .name = f.name } };
                if (self.consts.contains(try self.global(base))) return .{ .method = .{ .base = f.base, .name = f.name } };
                return self.d.fail(target.line, "there is nothing called `{s}` here", .{base});
            }
            // `file.Choice.case`
            if (f.base.data == .field and f.base.data.field.base.data == .name and self.find(f.base.data.field.base.data.name) == null) {
                const inner = f.base.data.field;
                if (try self.member(inner.base.data.name, inner.name, target.line)) |full| {
                    if (self.types_by_name.get(full)) |t| return .{ .variant = .{ .type = t, .name = f.name } };
                }
            }
            if (try inRecord(self, f.base, f.name, target.line)) |t| return onValue(self, t, f.base, args);
            if (self.staticType(f.base)) |t| {
                if (t.tag == .record) return self.d.fail(target.line, "`{s}` has no task called `{s}`", .{ t.name, f.name });
            }
            return .{ .method = .{ .base = f.base, .name = f.name } };
        },
        else => return self.d.fail(target.line, "this cannot be called", .{}),
    }
}

/// `Kind[...]`: a number turned into another kind, or a record.
fn made(self: *Checker, t: *Type, name: []const u8, line: u32) Error!Callee {
    if (t.isInt() or t.tag == .real) return .{ .convert = t };
    if (t.tag == .record) return .{ .record = t };
    return self.d.fail(line, "`{s}` cannot be made with `[...]`", .{name});
}

/// A call used as a value: anything that cannot fail and gives something back.
pub fn callValue(self: *Checker, e: *const ast.Expr) Error!Value {
    const c = e.data.call;
    switch (try self.callee(c.target, c.args)) {
        .convert => |t| return self.convert(t, c.args, e.line),
        .record => |t| return self.recordValue(t, c.args, e.line),
        .variant => |v| return self.variant(v.type, v.name, c.args, e.line),
        .library => |l| return (try self.libraryTask(l.name, l.task, c.args, e.line)) orelse
            self.d.fail(e.line, "`{s}.{s}` gives nothing back", .{ l.name, l.task }),
        .some => return self.d.fail(e.line, "`some[...]` takes one value", .{}),
        .foreign => |t| return (try self.callForeign(t, c.args, e.line)) orelse
            self.d.fail(e.line, "`{s}` gives nothing back", .{t.node.name}),
        .method => |m| return (try self.methodValue(m.base, m.name, c.args, e.line)) orelse
            self.d.fail(e.line, "`{s}` gives nothing back", .{m.name}),
        .task => |bound| {
            const t = bound.info;
            if (t.errs != null) return self.d.fail(e.line, "`{s}` can fail; use `check` or `attempt`", .{t.node.name});
            const gives = t.gives orelse return self.d.fail(e.line, "`{s}` gives nothing back", .{t.node.name});
            const r = try self.invoke(bound, e.line);
            const out = try self.temp(gives);
            try self.transfer(out.slot, .{ .slot = r.buffer, .type = gives });
            return out;
        },
    }
}

pub fn recordValue(self: *Checker, t: *Type, args: []const ast.Arg, line: u32) Error!Value {
    const out = try self.temp(t);
    const seen = try self.arena.alloc(bool, t.fields.len);
    @memset(seen, false);
    for (args) |arg| {
        const name = arg.name orelse return self.d.fail(line, "name each field: `{s}[field = value]`", .{t.name});
        const field = try self.fieldOf(t, name, line);
        const i = for (t.fields, 0..) |f, i| {
            if (std.mem.eql(u8, f.name, name)) break i;
        } else unreachable;
        if (seen[i]) return self.d.fail(line, "field `{s}` is given twice", .{name});
        seen[i] = true;
        const v = try self.value(arg.value, field.type, .own);
        try self.transfer(out.slot + field.offset, v);
    }
    for (t.fields, seen) |field, was| {
        if (!was) return self.d.fail(line, "field `{s}` of `{s}` has no value", .{ field.name, t.name });
    }
    return out;
}

pub fn variant(self: *Checker, t: *Type, name: []const u8, args: []const ast.Arg, line: u32) Error!Value {
    if (t.tag != .choice) return self.d.fail(line, "`{s}` is not a choice", .{t.name});
    const tag = for (t.variants, 0..) |v, i| {
        if (std.mem.eql(u8, v.name, name)) break i;
    } else return self.d.fail(line, "`{s}` has no case called `{s}`", .{ t.name, name });
    const fields = t.variants[tag].fields;
    if (args.len != fields.len) return self.d.fail(line, "case `{s}` takes {d} value(s), not {d}", .{ name, fields.len, args.len });
    const out = try self.temp(t);
    try self.zeroWords(out.slot, t.words);
    try self.setConst(out.slot, @intCast(tag));
    for (args, fields) |arg, field| {
        if (arg.name != null or arg.mode != .read) return self.d.fail(line, "case values are given in order, without names", .{});
        const v = try self.value(arg.value, field.type, .own);
        try self.transfer(out.slot + field.offset, v);
    }
    return out;
}

pub fn rootName(e: *const ast.Expr) ?[]const u8 {
    return switch (e.data) {
        .name => |n| n,
        .field => |f| rootName(f.base),
        .index => |x| rootName(x.base),
        .unary => |u| if (u.op == .copy or u.op == .move) rootName(u.value) else null,
        else => null,
    };
}

const Invocation = struct { buffer: u32, status: u32 };

/// Pass the arguments and call. The buffer then holds the result or the failure.
pub fn invoke(self: *Checker, bound: Bound, line: u32) Error!Invocation {
    const t = bound.info;
    const args = bound.args;
    if (args.len != t.params.len)
        return self.d.fail(line, "`{s}` takes {d} value(s), not {d}", .{ t.node.name, t.params.len, args.len });

    // One value may not be passed twice if the task could change or consume it.
    for (args, 0..) |a, i| {
        if (t.params[i].mode == .read) continue;
        const root = rootName(a.value) orelse continue;
        for (args, t.params, 0..) |b, p, k| {
            if (k == i or (p.mode == .read and !p.type.holds)) continue;
            const other = rootName(b.value) orelse continue;
            if (std.mem.eql(u8, root, other))
                return self.d.fail(line, "`{s}` is passed twice while one use may change or consume it", .{root});
        }
    }

    const through: ?Value = if (bound.through) |e| try self.value(e, null, .borrow) else null;

    const Passed = struct { slot: u32, words: u32, consumed: bool };
    const passed = try self.arena.alloc(Passed, args.len);
    for (args, t.params, passed) |arg, param, *out| {
        if (arg.name != null) return self.d.fail(line, "task values are given in order, without names", .{});
        if (arg.mode != param.mode) {
            return switch (param.mode) {
                .read => self.d.fail(line, "`{s}` only reads `{s}`; remove the word before the value", .{ t.node.name, param.name }),
                .change => self.d.fail(line, "`{s}` changes `{s}`; write `change` before the value", .{ t.node.name, param.name }),
                .take => self.d.fail(line, "`{s}` consumes `{s}`; write `take` before the value", .{ t.node.name, param.name }),
            };
        }
        switch (param.mode) {
            .read => {
                const v = try self.value(arg.value, param.type, .borrow);
                out.* = .{ .slot = v.slot, .words = param.type.words, .consumed = false };
            },
            .take => {
                const v = if (arg.value.data == .name)
                    try self.fit(try self.moveOut(arg.value, line), param.type, line)
                else
                    try self.value(arg.value, param.type, .own);
                out.* = .{ .slot = v.slot, .words = param.type.words, .consumed = true };
            },
            .change => {
                if (self.f.promise_limit != null) return self.d.fail(line, "changing a value is not allowed in a promise", .{});
                const locks_before = self.f.locks.items.len;
                const p = try self.place(arg.value) orelse return self.d.fail(line, "`change` needs a name or a field", .{});
                const local = self.f.locals.items[p.local];
                if (local.how != .flex and local.how != .change_param)
                    return self.d.fail(line, "`{s}` is not flexible, so it cannot be changed", .{local.name});
                if (p.type != param.type) return self.mismatch(p.type, param.type, line);
                try self.unlocked(p.local, locks_before, line);
                const pointer = try self.slots(1);
                if (p.indirect) {
                    try self.emit(.{ .op = .addi, .dst = idx(pointer), .a = idx(p.slot), .imm = p.offset });
                } else {
                    try self.emit(.{ .op = .addr, .dst = idx(pointer), .a = idx(p.slot), .imm = p.offset, .imm2 = p.type.words });
                }
                out.* = .{ .slot = pointer, .words = 1, .consumed = false };
            },
        }
    }

    const size = @max(1, @max(if (t.gives) |g| g.words else 0, if (t.errs) |g| g.words else 0));
    const buffer = try self.slots(size);
    const pointer = try self.slots(1);
    const status = try self.slots(1);
    try self.emit(.{ .op = .addr, .dst = idx(pointer), .a = idx(buffer), .imm2 = size });
    try self.emit(.{ .op = .arg, .a = idx(pointer), .imm = 0 });
    var word: u32 = 1;
    for (passed) |p| {
        var k: u32 = 0;
        while (k < p.words) : (k += 1) {
            try self.emit(.{ .op = .arg, .a = idx(p.slot + k), .imm = word });
            word += 1;
        }
    }
    // A later value may have moved away one that is about to be changed.
    for (args) |arg| {
        if (arg.mode != .change) continue;
        const i = self.find(rootName(arg.value).?).?;
        if (self.f.locals.items[i].moved != 0)
            return self.d.fail(line, "`{s}` was moved while it was being passed", .{self.f.locals.items[i].name});
    }
    // Ownership of consumed values now belongs to the task being called.
    for (passed) |p| {
        if (p.consumed) try self.zeroWords(p.slot, p.words);
    }
    if (through) |v| {
        try self.emit(.{ .op = .call_ptr, .dst = idx(status), .a = idx(v.slot) });
    } else try self.emit(.{ .op = .call, .dst = idx(status), .imm = t.index });
    return .{ .buffer = buffer, .status = status };
}

/// The call inside `check` or `attempt`.
pub fn failingCall(self: *Checker, e: *const ast.Expr) Error!struct { task: *TaskInfo, call: Invocation } {
    if (e.data == .call) {
        const c = e.data.call;
        switch (try self.callee(c.target, c.args)) {
            .task => |bound| if (bound.info.errs != null)
                return .{ .task = bound.info, .call = try self.invoke(bound, e.line) },
            else => {},
        }
    }
    return self.d.fail(e.line, "`check` and `attempt` are for tasks that can fail", .{});
}

pub fn take(self: *Checker, t: *Type, buffer: u32) Error!Value {
    const out = try self.temp(t);
    try self.transfer(out.slot, .{ .slot = buffer, .type = t });
    return out;
}


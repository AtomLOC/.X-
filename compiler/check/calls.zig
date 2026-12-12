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

const Callee = union(enum) {
    task: *TaskInfo,
    convert: *Type,
    record: *Type,
    variant: struct { type: *Type, name: []const u8 },
    builtin: *const Builtin,
    foreign: *ForeignInfo,
};

pub fn callee(self: *Checker, target: *const ast.Expr) Error!Callee {
    switch (target.data) {
        .name => |name| {
            if (self.find(name) == null) {
                if (self.tasks.get(name)) |t| return .{ .task = t };
                if (self.foreign.get(name)) |t| return .{ .foreign = t };
                if (self.types_by_name.get(name)) |t| {
                    if (t.isInt()) return .{ .convert = t };
                    if (t.tag == .record) return .{ .record = t };
                    return self.d.fail(target.line, "`{s}` cannot be made with `[...]`", .{name});
                }
            }
            return self.d.fail(target.line, "there is no task called `{s}`", .{name});
        },
        .field => |f| {
            if (f.base.data == .name and self.find(f.base.data.name) == null) {
                const base = f.base.data.name;
                if (std.mem.eql(u8, base, "screen") or std.mem.eql(u8, base, "clock")) {
                    const used = if (std.mem.eql(u8, base, "screen")) self.uses_screen else self.uses_clock;
                    if (!used) return self.d.fail(target.line, "write `use {s}` at the top of the file", .{base});
                    for (&builtins) |*b| {
                        if (std.mem.eql(u8, base, b.library) and std.mem.eql(u8, f.name, b.name)) return .{ .builtin = b };
                    }
                    return self.d.fail(target.line, "`{s}` has no task called `{s}` yet", .{ base, f.name });
                }
                if (self.types_by_name.get(base)) |t| return .{ .variant = .{ .type = t, .name = f.name } };
            }
            return self.d.fail(target.line, "calling a task with `.` is not supported by this compiler yet; write `{s}[value, ...]`", .{f.name});
        },
        else => return self.d.fail(target.line, "this cannot be called", .{}),
    }
}

/// A call used as a value: anything that cannot fail and gives something back.
pub fn callValue(self: *Checker, e: *const ast.Expr) Error!Value {
    const c = e.data.call;
    switch (try self.callee(c.target)) {
        .convert => |t| return self.convert(t, c.args, e.line),
        .record => |t| return self.recordValue(t, c.args, e.line),
        .variant => |v| return self.variant(v.type, v.name, c.args, e.line),
        .builtin => |b| {
            if (b.gives == null) return self.d.fail(e.line, "`{s}.{s}` gives nothing back", .{ b.library, b.name });
            return (try self.libraryCall(b, c.args, e.line)).?;
        },
        .foreign => |t| return (try self.callForeign(t, c.args, e.line)) orelse
            self.d.fail(e.line, "`{s}` gives nothing back", .{t.node.name}),
        .task => |t| {
            if (t.errs != null) return self.d.fail(e.line, "`{s}` can fail; use `check` or `attempt`", .{t.node.name});
            const gives = t.gives orelse return self.d.fail(e.line, "`{s}` gives nothing back", .{t.node.name});
            const r = try self.invoke(t, c.args, e.line);
            const out = try self.temp(gives);
            try self.transfer(out.slot, .{ .slot = r.buffer, .type = gives });
            return out;
        },
    }
}

pub fn libraryCall(self: *Checker, b: *const Builtin, args: []const ast.Arg, line: u32) Error!?Value {
    const wanted: usize = if (b.takes == null) 0 else 1;
    if (args.len != wanted or (wanted == 1 and (args[0].name != null or args[0].mode != .read)))
        return self.d.fail(line, "`{s}.{s}` takes {d} value(s)", .{ b.library, b.name, wanted });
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
pub fn invoke(self: *Checker, t: *TaskInfo, args: []const ast.Arg, line: u32) Error!Invocation {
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
                const p = try self.place(arg.value) orelse return self.d.fail(line, "`change` needs a name or a field", .{});
                const local = self.f.locals.items[p.local];
                if (local.how != .flex and local.how != .change_param)
                    return self.d.fail(line, "`{s}` is not flexible, so it cannot be changed", .{local.name});
                if (p.type != param.type) return self.mismatch(p.type, param.type, line);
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
    try self.emit(.{ .op = .call, .dst = idx(status), .imm = t.index });
    return .{ .buffer = buffer, .status = status };
}

/// The call inside `check` or `attempt`.
pub fn failingCall(self: *Checker, e: *const ast.Expr) Error!struct { task: *TaskInfo, call: Invocation } {
    if (e.data == .call) {
        const c = e.data.call;
        switch (try self.callee(c.target)) {
            .task => |t| if (t.errs != null) return .{ .task = t, .call = try self.invoke(t, c.args, e.line) },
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


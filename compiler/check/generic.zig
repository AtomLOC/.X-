//! Generic tasks and skills.
//!
//! A task written `with T that orders` is not built as it stands. Each call works
//! out what `T` is from what is passed, and a copy of the task is checked and
//! built for that kind, so it is as safe as if it had been written out by hand.

const std = @import("std");
const diag = @import("../diag.zig");
const ast = @import("../ast.zig");
const types = @import("../types.zig");
const root_file = @import("../check.zig");

const Checker = root_file.Checker;
const Error = diag.Error;
const Type = types.Type;
const TaskInfo = root_file.TaskInfo;
const ParamInfo = root_file.ParamInfo;
const Binding = root_file.Binding;

/// A task that keeps asking for new kinds of itself would never finish.
const most_copies = 200;

/// Every record that says it `has` a skill has each of its tasks, as written there.
pub fn checkSkills(self: *Checker, r: ast.Record) Error!void {
    const record = self.types_by_name.get(try self.global(r.name)).?;
    for (r.has) |claim| {
        const full = try skillNamed(self, claim.skill, claim.line);
        const skill = self.skills.get(full).?;
        try self.records_with.put(self.arena, try std.fmt.allocPrint(self.arena, "{s} {s}", .{ record.name, full }), {});
        for (skill.node.tasks) |want| {
            const name = try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ record.name, want.name });
            const have = self.tasks.get(name) orelse
                return self.d.fail(claim.line, "`{s}` says it has `{s}` but has no `{s}`", .{ r.name, claim.skill, want.name });
            // The kinds in the skill mean what they mean where it is written.
            const module = self.module;
            self.enterModule(skill.module);
            var same = !have.generic and have.params.len == want.params.len and have.params[0].mode == want.params[0].mode;
            if (same) {
                for (want.params[1..], have.params[1..]) |w, h| same = same and h.mode == w.mode and h.type == try self.lookupType(w.type);
                same = same and have.gives == (if (want.gives) |g| try self.lookupType(g) else null);
                same = same and have.errs == (if (want.errs) |g| try self.lookupType(g) else null);
            }
            self.enterModule(module);
            if (!same) return self.d.fail(have.node.line, "`{s}` is not written the way the skill `{s}` asks", .{ want.name, claim.skill });
            // What a record promises, whoever is handed one can ask of it.
            try self.public_names.put(self.arena, name, {});
        }
    }
}

fn skillNamed(self: *Checker, name: []const u8, line: u32) Error![]const u8 {
    const full = if (std.mem.findScalar(u8, name, '.')) |dot|
        (try self.member(name[0..dot], name[dot + 1 ..], line)) orelse name
    else
        try self.global(name);
    if (!self.skills.contains(full)) return self.d.fail(line, "there is no skill called `{s}`", .{name});
    return full;
}

/// The kind of a value, as far as it can be told without working it out.
fn kindOf(self: *Checker, e: *const ast.Expr) ?*Type {
    if (self.staticType(e)) |t| return t;
    return switch (e.data) {
        .number => &types.whole,
        .real => &types.real,
        .text => &types.text,
        .truth => &types.truth,
        .list => |items| blk: {
            if (items.len == 0) break :blk null;
            const elem = kindOf(self, items[0]) orelse break :blk null;
            break :blk self.listType(elem, e.line) catch null;
        },
        .name => |name| blk: {
            const k = self.consts.get(self.global(name) catch break :blk null) orelse break :blk null;
            break :blk k.type orelse kindOf(self, k.value);
        },
        .unary => |u| if (u.op == .neg) kindOf(self, u.value) else if (u.op == .not_) &types.truth else null,
        else => null,
    };
}

/// Match a written kind against a real one, noting what the open names must be.
fn infer(open: []const ast.Generic, found: []?*Type, ref: ast.TypeRef, t: *Type) void {
    if (ref.list) |inner| {
        if (t.tag == .list) infer(open, found, inner.*, t.elem.?);
    } else if (ref.maybe) |inner| {
        if (t.some) |some| infer(open, found, inner.*, some);
    } else if (ref.row) |row| {
        if (t.tag == .row) infer(open, found, row.elem, t.elem.?);
    } else if (ref.table) |table| {
        if (t.tag == .table) {
            infer(open, found, table.key, t.key.?);
            infer(open, found, table.value, t.entry.?.fields[1].type);
        }
    } else for (open, found) |g, *f| {
        if (std.mem.eql(u8, g.name, ref.name) and f.* == null) f.* = t;
    }
}

fn can(self: *Checker, t: *Type, skill: []const u8, line: u32) Error!bool {
    const eq = std.mem.eql;
    if (eq(u8, skill, "exists")) return true;
    if (eq(u8, skill, "orders")) return t.isInt() or t.tag == .real or t.tag == .text;
    if (eq(u8, skill, "adds")) return t.isInt() or t.tag == .real;
    if (eq(u8, skill, "equals")) return t.isInt() or t.tag == .real or t.tag == .truth or t.tag == .text;
    const full = try skillNamed(self, skill, line);
    return self.records_with.contains(try std.fmt.allocPrint(self.arena, "{s} {s}", .{ t.name, full }));
}

/// `info` itself, or for a generic task the copy that fits `args`.
pub fn concrete(self: *Checker, info: *TaskInfo, args: []const ast.Arg, line: u32) Error!*TaskInfo {
    if (!info.generic) return info;
    const node = info.node;
    if (args.len != node.params.len)
        return self.d.fail(line, "`{s}` takes {d} value(s), not {d}", .{ node.name, node.params.len, args.len });
    const found = try self.arena.alloc(?*Type, node.generics.len);
    @memset(found, null);
    // Named values decide first; a bare number only if nothing else does.
    for ([_]bool{ false, true }) |literals| {
        for (node.params, args) |p, a| {
            const bare = a.value.data == .number or a.value.data == .real;
            if (bare != literals) continue;
            if (kindOf(self, a.value)) |t| infer(node.generics, found, p.type, t.plain());
        }
    }

    const bound = try self.arena.alloc(Binding, node.generics.len);
    var key: std.ArrayList(u8) = .empty;
    try key.print(self.arena, "{s} {s}", .{ info.module, node.name });
    const module = self.module;
    for (node.generics, found, bound) |g, f, *b| {
        const t = f orelse return self.d.fail(line, "`{s}` cannot tell what `{s}` is from this; give the value a name first", .{ node.name, g.name });
        // Skills are named as the task's own file sees them.
        self.enterModule(info.module);
        const fits = try can(self, t, g.skill, g.line);
        self.enterModule(module);
        if (!fits) return self.d.fail(line, "`{s}` needs a `{s}` that {s}, and `{s}` does not", .{ node.name, g.name, g.skill, t.name });
        b.* = .{ .name = g.name, .type = t };
        try key.print(self.arena, " {d}", .{@intFromPtr(t)});
    }
    if (self.copies.get(key.items)) |copy| return copy;
    if (self.copies.count() >= most_copies)
        return self.d.fail(line, "`{s}` asks for too many different kinds; does it call itself with a bigger one each time?", .{node.name});

    const outer = self.bound;
    self.enterModule(info.module);
    self.bound = bound;
    const params = try self.arena.alloc(ParamInfo, node.params.len);
    for (node.params, params) |p, *out| out.* = .{ .mode = p.mode, .name = p.name, .type = try self.lookupType(p.type) };
    const copy = try self.arena.create(TaskInfo);
    copy.* = .{
        .index = @intCast(self.funcs.items.len),
        .module = info.module,
        .node = node,
        .params = params,
        .gives = if (node.gives) |g| try self.lookupType(g) else null,
        .errs = if (node.errs) |e| try self.lookupType(e) else null,
        .bound = bound,
    };
    self.bound = outer;
    self.enterModule(module);
    try self.copies.put(self.arena, key.items, copy);
    try self.all_tasks.append(self.arena, copy);
    try self.funcs.append(self.arena, undefined);
    return copy;
}

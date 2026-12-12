//! Statements and control flow.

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

// ───────────────────────── leaving a task ─────────────────────────

pub fn promises(self: *Checker, result: ?Value) Error!void {
    const info = self.f.task.?;
    if (info.node.promises.len == 0) return;
    const before = self.f.locals.items.len;
    self.f.promise_limit = info.params.len;
    defer {
        self.f.promise_limit = null;
        self.f.result_local = null;
        self.f.locals.shrinkRetainingCapacity(before);
    }
    if (result) |v| {
        // `result` is only looked at here, so it is not an owner.
        try self.f.locals.append(self.arena, .{ .name = "result", .type = v.type, .slot = v.slot, .how = .read_param });
        self.f.result_local = before;
    }
    for (info.node.promises) |p| {
        const mark = self.f.temps.items.len;
        const ok = self.newLabel();
        const v = try self.value(p, &types.truth, .borrow);
        const flag = try self.slots(1);
        try self.copyWords(flag, v.slot, 1);
        try self.dropTemps(mark);
        try self.emit(.{ .op = .jnz, .a = idx(flag), .imm = ok });
        try self.halt(p.line, "a promise was broken");
        try self.label(ok);
    }
}

/// Release everything and return. Pending temporaries stay listed, because the
/// statement continues on other paths.
pub fn leave(self: *Checker, status: i64) Error!void {
    try self.releaseTemps(0);
    try self.releaseLocals(0);
    try self.emit(.{ .op = .ret, .imm = status });
}

pub fn writeResult(self: *Checker, v: Value) Error!void {
    // Parameter slot 0 holds the address the caller wants the value written to.
    var k: u32 = 0;
    while (k < v.type.words) : (k += 1)
        try self.emit(.{ .op = .store, .a = 0, .imm = k, .b = idx(v.slot + k) });
    if (v.type.holds) try self.zeroWords(v.slot, v.type.words);
}

/// The value of `give` or `fail`: an owned local moves out without saying so.
pub fn outgoing(self: *Checker, e: *const ast.Expr, want: *Type) Error!Value {
    if (e.data == .name or e.data == .field or e.data == .index) {
        if (try self.place(e)) |p| {
            if (p.type.holds and !(e.data == .name and self.f.locals.items[p.local].owned()))
                return self.d.fail(e.line, "this value is borrowed or part of another; write `copy` to give back your own", .{});
            return self.fit(try self.read(p), want, e.line);
        }
    }
    return self.value(e, want, .own);
}

// ───────────────────────── statements ─────────────────────────

pub fn snapshot(self: *Checker, n: usize) Error![]u32 {
    const out = try self.arena.alloc(u32, n);
    for (self.f.locals.items[0..n], out) |local, *o| o.* = local.moved;
    return out;
}

pub fn restore(self: *Checker, state: []const u32) void {
    for (self.f.locals.items[0..state.len], state) |*local, moved| local.moved = moved;
}

pub fn merge(into: []u32, from: []const u32) void {
    for (into, from[0..into.len]) |*a, b| {
        if (a.* == 0) a.* = b;
    }
}

/// A new scope. Returns whether control can never pass its end.
pub fn scope(self: *Checker, body: []const ast.Stmt) Error!bool {
    const mark = self.f.locals.items.len;
    const left = try self.sequence(body);
    if (!left) try self.releaseLocals(mark);
    self.f.locals.shrinkRetainingCapacity(mark);
    return left;
}

pub fn sequence(self: *Checker, body: []const ast.Stmt) Error!bool {
    var left = false;
    for (body) |s| {
        if (left) return self.d.fail(s.line, "this line can never run", .{});
        const mark = self.f.temps.items.len;
        left = try self.statement(s);
        if (left) {
            self.f.temps.shrinkRetainingCapacity(mark);
        } else {
            try self.dropTemps(mark);
        }
    }
    return left;
}

/// A condition, with its temporaries already released.
pub fn condition(self: *Checker, e: *const ast.Expr) Error!u32 {
    const mark = self.f.temps.items.len;
    const v = try self.value(e, &types.truth, .borrow);
    const flag = try self.slots(1);
    try self.copyWords(flag, v.slot, 1);
    try self.dropTemps(mark);
    return flag;
}

pub fn statement(self: *Checker, s: ast.Stmt) Error!bool {
    const line = s.line;
    switch (s.data) {
        .bind => |b| {
            try self.bindStatement(b.check, b.source, b.dest, line);
            return false;
        },
        .need => |e| {
            const ok = self.newLabel();
            const flag = try self.condition(e);
            try self.emit(.{ .op = .jnz, .a = idx(flag), .imm = ok });
            try self.halt(line, "a need was not met");
            try self.label(ok);
            return false;
        },
        .when => |w| {
            const end = self.newLabel();
            const n = self.f.locals.items.len;
            var after: ?[]u32 = null;
            var all_left = true;
            for (w.arms) |arm| {
                const next = self.newLabel();
                const flag = try self.condition(arm.condition);
                try self.jumpIfZero(flag, next);
                const before = try self.snapshot(n);
                const left = try self.scope(arm.body);
                if (!left) {
                    all_left = false;
                    const state = try self.snapshot(n);
                    if (after) |a| merge(a, state) else after = state;
                    try self.jump(end);
                }
                self.restore(before);
                try self.label(next);
            }
            var else_left = false;
            if (w.otherwise) |body| else_left = try self.scope(body);
            if (!else_left) {
                const state = try self.snapshot(n);
                if (after) |a| merge(a, state) else after = state;
            }
            try self.label(end);
            if (after) |a| self.restore(a);
            return all_left and else_left;
        },
        .during => |d| {
            const top = self.newLabel();
            const end = self.newLabel();
            try self.label(top);
            const before_condition = try self.snapshot(self.f.locals.items.len);
            const flag = try self.condition(d.condition);
            try self.jumpIfZero(flag, end);
            var loop = try self.openLoop(end, top);
            // The condition runs every round, so a move there repeats too.
            loop.entry = before_condition;
            const left = try self.loopBody(&loop, d.body, line);
            if (!left) try self.jump(top);
            try self.label(end);
            self.restore(loop.exit);
            return false;
        },
        .raw => |body| {
            self.f.raw_depth += 1;
            defer self.f.raw_depth -= 1;
            return self.scope(body);
        },
        .forever => |body| {
            const top = self.newLabel();
            const end = self.newLabel();
            try self.label(top);
            var loop = try self.openLoop(end, top);
            const left = try self.loopBody(&loop, body, line);
            if (!left) try self.jump(top);
            try self.label(end);
            self.restore(loop.exit);
            return !loop.stopped;
        },
        .each => |e| {
            try self.eachStatement(e.name, e.from, e.to, e.inclusive, e.body, line);
            return false;
        },
        .stop, .skip => {
            const loops = self.f.loops.items;
            if (loops.len == 0) return self.d.fail(line, "`stop` and `skip` belong inside a loop", .{});
            const loop = loops[loops.len - 1];
            const state = try self.snapshot(loop.entry.len);
            try self.releaseTemps(loop.temps_mark);
            try self.releaseLocals(loop.locals_mark);
            if (s.data == .stop) {
                loop.stopped = true;
                merge(loop.exit, state);
                try self.jump(loop.stop_label);
            } else {
                try self.checkLoopMoves(loop.entry, state, line);
                try self.jump(loop.skip_label);
            }
            return true;
        },
        .choose => |c| return self.chooseStatement(c.subject, c.arms, c.otherwise, line),
        .attempt => |a| return self.attemptStatement(a, line),
        .give => |maybe_value| {
            const info = self.f.task.?;
            if (info.gives) |gives| {
                const e = maybe_value orelse return self.d.fail(line, "`{s}` gives `{s}`, so `give` needs a value", .{ info.node.name, gives.name });
                const v = try self.outgoing(e, gives);
                try self.promises(v);
                try self.writeResult(v);
            } else {
                if (maybe_value != null) return self.d.fail(line, "`{s}` does not say it `gives` anything", .{info.node.name});
                try self.promises(null);
            }
            try self.leave(0);
            return true;
        },
        .fail => |e| {
            const info = self.f.task.?;
            const errs = info.errs orelse return self.d.fail(line, "`{s}` does not say it can fail; add `else` and a kind", .{info.node.name});
            const v = try self.outgoing(e, errs);
            try self.writeResult(v);
            try self.leave(1);
            return true;
        },
    }
}

pub fn openLoop(self: *Checker, stop_label: i64, skip_label: i64) Error!Loop {
    const n = self.f.locals.items.len;
    return .{
        .stop_label = stop_label,
        .skip_label = skip_label,
        .locals_mark = n,
        .temps_mark = self.f.temps.items.len,
        .entry = try self.snapshot(n),
        .exit = try self.snapshot(n),
    };
}

pub fn checkLoopMoves(self: *Checker, entry: []const u32, state: []const u32, line: u32) Error!void {
    for (entry, state, 0..) |before, after, i| {
        if (before == 0 and after != 0)
            return self.d.fail(after, "`{s}` is moved inside the loop on line {d}, so the next round would use it again", .{ self.f.locals.items[i].name, line });
    }
}

pub fn loopBody(self: *Checker, loop: *Loop, body: []const ast.Stmt, line: u32) Error!bool {
    try self.f.loops.append(self.arena, loop);
    defer _ = self.f.loops.pop();
    const left = try self.scope(body);
    if (!left) try self.checkLoopMoves(loop.entry, try self.snapshot(loop.entry.len), line);
    return left;
}

pub fn eachStatement(self: *Checker, name: []const u8, from: *const ast.Expr, to: *const ast.Expr, inclusive: bool, body: []const ast.Stmt, line: u32) Error!void {
    const mark = self.f.temps.items.len;
    const literal_from = try self.constant(from) != null;
    var first: Value = undefined;
    var last: Value = undefined;
    if (literal_from) {
        last = try self.value(to, null, .borrow);
        first = try self.value(from, last.type.plain(), .borrow);
    } else {
        first = try self.value(from, null, .borrow);
        last = try self.value(to, if (try self.constant(to) != null) first.type.plain() else null, .borrow);
    }
    const t = first.type.plain();
    if (!t.isInt() or t != last.type.plain()) return self.d.fail(line, "a loop counts between two numbers of one kind", .{});
    const end_slot = try self.slots(1);
    try self.copyWords(end_slot, last.slot, 1);

    const top = self.newLabel();
    const step = self.newLabel();
    const end = self.newLabel();
    var loop = try self.openLoop(end, step);
    const before = self.f.locals.items.len;
    const i = try self.addLocal(name, t, .fixed, line);
    const counter = self.f.locals.items[i].slot;
    try self.copyWords(counter, first.slot, 1);
    try self.dropTemps(mark);

    const flag = try self.slots(1);
    const signed: u8 = @intFromBool(t.signed);
    if (inclusive) {
        try self.emit(.{ .op = .cmp, .sub = @backingInt(ir.Cond.le), .sign = signed, .dst = idx(flag), .a = idx(counter), .b = idx(end_slot) });
        try self.jumpIfZero(flag, end);
    }
    try self.label(top);
    if (!inclusive) {
        try self.emit(.{ .op = .cmp, .sub = @backingInt(ir.Cond.lt), .sign = signed, .dst = idx(flag), .a = idx(counter), .b = idx(end_slot) });
        try self.jumpIfZero(flag, end);
    }
    _ = try self.loopBody(&loop, body, line);
    try self.label(step);
    if (inclusive) {
        // Stop on the last value before adding, so the top of a kind is safe.
        try self.emit(.{ .op = .cmp, .sub = @backingInt(ir.Cond.eq), .dst = idx(flag), .a = idx(counter), .b = idx(end_slot) });
        try self.emit(.{ .op = .jnz, .a = idx(flag), .imm = end });
    }
    const one = try self.slots(1);
    try self.setConst(one, 1);
    try self.emit(.{ .op = .add, .width = t.bits, .sign = signed, .dst = idx(counter), .a = idx(counter), .b = idx(one), .line = line });
    try self.jump(top);
    try self.label(end);
    self.f.locals.shrinkRetainingCapacity(before);
    self.restore(loop.exit);
}

pub fn chooseStatement(self: *Checker, subject: *const ast.Expr, arms: []const ast.ChooseArm, otherwise: ?[]const ast.Stmt, line: u32) Error!bool {
    const v = try self.value(subject, null, .borrow);
    const t = v.type;
    if (t.tag != .choice) return self.d.fail(line, "`choose` needs a choice, not `{s}`", .{t.name});
    const covered = try self.arena.alloc(bool, t.variants.len);
    @memset(covered, false);

    const end = self.newLabel();
    const n = self.f.locals.items.len;
    const at_entry = try self.snapshot(n);
    var after: ?[]u32 = null;
    var all_left = true;
    for (arms) |arm| {
        const tag = for (t.variants, 0..) |x, i| {
            if (std.mem.eql(u8, x.name, arm.variant)) break i;
        } else return self.d.fail(arm.line, "`{s}` has no case called `{s}`", .{ t.name, arm.variant });
        if (covered[tag]) return self.d.fail(arm.line, "case `{s}` is handled twice", .{arm.variant});
        covered[tag] = true;
        const fields = t.variants[tag].fields;
        if (arm.binds.len != 0 and arm.binds.len != fields.len)
            return self.d.fail(arm.line, "case `{s}` holds {d} value(s), not {d}", .{ arm.variant, fields.len, arm.binds.len });

        const next = self.newLabel();
        const match = try self.tagIs(v.slot, tag);
        try self.jumpIfZero(match, next);
        self.restore(at_entry);
        for (arm.binds, 0..) |bind_name, k| {
            const i = try self.addLocal(bind_name, fields[k].type, .fixed, arm.line);
            const slot = self.f.locals.items[i].slot;
            try self.copyWords(slot, v.slot + fields[k].offset, fields[k].type.words);
            try self.counted(.retain, slot, fields[k].type);
        }
        const left = try self.sequence(arm.body);
        if (!left) {
            all_left = false;
            try self.releaseLocals(n);
            const state = try self.snapshot(n);
            if (after) |a| merge(a, state) else after = state;
            try self.jump(end);
        }
        self.f.locals.shrinkRetainingCapacity(n);
        try self.label(next);
    }
    self.restore(at_entry);
    if (otherwise) |body| {
        const left = try self.scope(body);
        if (!left) {
            all_left = false;
            const state = try self.snapshot(n);
            if (after) |a| merge(a, state) else after = state;
        }
    } else {
        for (t.variants, covered) |x, was| {
            if (!was) return self.d.fail(line, "`choose` must cover case `{s}`, or have `otherwise`", .{x.name});
        }
        try self.halt(line, "broken choice value");
    }
    try self.label(end);
    if (after) |a| self.restore(a);
    return all_left;
}

/// `attempt` on a `maybe`: the first part runs with the value, the second when
/// there is none.
pub fn attemptMaybe(self: *Checker, a: anytype, line: u32) Error!bool {
    const v = try self.value(a.source, null, .borrow);
    const held = v.type.some orelse return self.d.fail(line, "`attempt` is for tasks that can fail and for `maybe` values", .{});
    if (a.why != null) return self.d.fail(line, "a `maybe` has no reason to name; write `failed` alone", .{});
    const missing = self.newLabel();
    const end = self.newLabel();
    const n = self.f.locals.items.len;
    const at_entry = try self.snapshot(n);
    try self.jumpIfZero(v.slot, missing);

    if (a.name) |name| {
        const i = try self.addLocal(name, held, if (a.flex) .flex else .fixed, line);
        const slot = self.f.locals.items[i].slot;
        try self.copyWords(slot, v.slot + 1, held.words);
        try self.counted(.retain, slot, held);
    }
    const ok_left = try self.sequence(a.ok);
    if (!ok_left) try self.releaseLocals(n);
    self.f.locals.shrinkRetainingCapacity(n);
    var after: ?[]u32 = if (ok_left) null else try self.snapshot(n);
    if (!ok_left) try self.jump(end);

    self.restore(at_entry);
    try self.label(missing);
    const failed_left = try self.sequence(a.failed);
    if (!failed_left) {
        try self.releaseLocals(n);
        const state = try self.snapshot(n);
        if (after) |x| merge(x, state) else after = state;
    }
    self.f.locals.shrinkRetainingCapacity(n);
    try self.label(end);
    if (after) |x| self.restore(x);
    return ok_left and failed_left;
}

pub fn attemptStatement(self: *Checker, a: anytype, line: u32) Error!bool {
    const failing = a.source.data == .call and switch (try self.callee(a.source.data.call.target)) {
        .task => |t| t.errs != null,
        else => false,
    };
    if (!failing) return self.attemptMaybe(a, line);
    const r = try self.failingCall(a.source);
    const failed = self.newLabel();
    const end = self.newLabel();
    const n = self.f.locals.items.len;
    const at_entry = try self.snapshot(n);
    try self.emit(.{ .op = .jnz, .a = idx(r.call.status), .imm = failed });

    if (a.name) |name| {
        const gives = r.task.gives orelse return self.d.fail(line, "`{s}` gives nothing to name", .{r.task.node.name});
        const i = try self.addLocal(name, gives, if (a.flex) .flex else .fixed, line);
        try self.transfer(self.f.locals.items[i].slot, .{ .slot = r.call.buffer, .type = gives });
    } else if (r.task.gives != null) {
        return self.d.fail(line, "`{s}` gives a value; name it with `-> new`", .{r.task.node.name});
    }
    const ok_left = try self.sequence(a.ok);
    if (!ok_left) try self.releaseLocals(n);
    self.f.locals.shrinkRetainingCapacity(n);
    var after: ?[]u32 = if (ok_left) null else try self.snapshot(n);
    if (!ok_left) try self.jump(end);

    self.restore(at_entry);
    try self.label(failed);
    const errs = r.task.errs.?;
    if (a.why) |why| {
        const i = try self.addLocal(why, errs, .fixed, line);
        try self.transfer(self.f.locals.items[i].slot, .{ .slot = r.call.buffer, .type = errs });
    } else {
        _ = try self.take(errs, r.call.buffer);
    }
    const failed_left = try self.sequence(a.failed);
    if (!failed_left) {
        try self.releaseLocals(n);
        const state = try self.snapshot(n);
        if (after) |x| merge(x, state) else after = state;
    }
    self.f.locals.shrinkRetainingCapacity(n);
    try self.label(end);
    if (after) |x| self.restore(x);
    return ok_left and failed_left;
}

pub fn bindStatement(self: *Checker, is_check: bool, source: *const ast.Expr, dest: ?ast.Dest, line: u32) Error!void {
    var want: ?*Type = null;
    var target: ?Place = null;
    if (dest) |d| {
        if (d.type) |ref| {
            if (d.decl == .assign) return self.d.fail(line, "`~` states the kind of a new name only", .{});
            want = try self.lookupType(ref);
        }
        if (d.decl != .assign and d.target.data != .name) return self.d.fail(line, "`new` and `flex` need a single name", .{});
    }

    var produced: ?Value = null;
    if (is_check) {
        const r = try self.failingCall(source);
        const info = self.f.task.?;
        const errs = r.task.errs.?;
        if (info.errs != errs)
            return self.d.fail(line, "`check` passes `{s}` on, so this task must say `else {s}`", .{ errs.name, errs.name });
        const ok = self.newLabel();
        try self.jumpIfZero(r.call.status, ok);
        try self.writeResult(.{ .slot = r.call.buffer, .type = errs });
        try self.leave(1);
        try self.label(ok);
        if (r.task.gives) |gives| produced = try self.take(gives, r.call.buffer);
    } else if (source.data == .call) {
        const c = source.data.call;
        switch (try self.callee(c.target)) {
            .library => |l| {
                produced = try self.libraryTask(l.name, l.task, c.args, line);
                if (produced == null) {
                    if (dest != null) return self.d.fail(line, "`{s}.{s}` gives nothing back", .{ l.name, l.task });
                    return;
                }
            },
            .foreign => |t| if (t.gives == null) {
                if (dest != null) return self.d.fail(line, "`{s}` gives nothing back", .{t.node.name});
                _ = try self.callForeign(t, c.args, line);
                return;
            },
            .task => |t| {
                if (t.errs != null) return self.d.fail(line, "`{s}` can fail; use `check` or `attempt`", .{t.node.name});
                if (t.gives) |gives| {
                    const r = try self.invoke(t, c.args, line);
                    produced = try self.take(gives, r.buffer);
                } else {
                    _ = try self.invoke(t, c.args, line);
                    if (dest != null) return self.d.fail(line, "`{s}` gives nothing back", .{t.node.name});
                    return;
                }
            },
            else => {},
        }
    }

    const d = dest orelse {
        if (is_check and produced == null) return;
        return self.d.fail(line, "this value is not used; give it a name with `->`", .{});
    };

    if (d.decl == .assign) {
        target = try self.assignable(d.target, line);
        want = target.?.type;
    }
    if (produced) |p| {
        produced = try self.fit(p, want, line);
    } else {
        if (is_check) return self.d.fail(line, "this task gives nothing to name", .{});
        produced = try self.value(source, want, .own);
    }
    const v = produced.?;

    if (d.decl == .assign) {
        // The source may have moved the target, so look it up again.
        const local = &self.f.locals.items[target.?.local];
        if (local.moved != 0 and d.target.data != .name) return self.d.fail(line, "`{s}` was moved; assign the whole value", .{local.name});
        local.moved = 0;
        try self.store(target.?, v);
    } else {
        const i = try self.addLocal(d.target.data.name, v.type, if (d.decl == .flex) .flex else .fixed, line);
        try self.transfer(self.f.locals.items[i].slot, v);
    }
}

/// The place on the right of a bare `->`. A moved name may be given a new value.
pub fn assignable(self: *Checker, e: *const ast.Expr, line: u32) Error!Place {
    var root = e;
    while (true) {
        switch (root.data) {
            .field => |f| root = f.base,
            .index => |x| root = x.base,
            else => break,
        }
    }
    if (root.data != .name) return self.d.fail(line, "only a name or a field can receive a value", .{});
    const i = self.find(root.data.name) orelse
        return self.d.fail(line, "there is no name `{s}` here; use `new` or `flex` to make one", .{root.data.name});
    const local = self.f.locals.items[i];
    if (local.how != .flex and local.how != .change_param)
        return self.d.fail(line, "`{s}` is not flexible, so it cannot change", .{local.name});
    if (e.data == .name)
        return .{ .indirect = local.how == .change_param, .slot = local.slot, .offset = 0, .type = local.type, .local = i };
    return (try self.place(e)) orelse self.d.fail(line, "only a name or a field can receive a value", .{});
}


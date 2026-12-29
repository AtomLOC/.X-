//! Names of whole numbers that can never be below zero. Dividing such a number by a
//! positive number gives the same answer either way, and the unsigned division is
//! shorter, so the checker uses it. A name qualifies when every value written to any
//! variable of that name is known to be zero or more: a counter that starts at zero or
//! more, a number that only grows by adding and multiplying, or one that is divided by
//! a positive number. A name is left out when a parameter, a call that may change it,
//! or a loop over other values could set it to anything.

const std = @import("std");
const ast = @import("../ast.zig");

const Allocator = std.mem.Allocator;

/// The names that can never be below zero.
pub const Set = std.StringHashMapUnmanaged(void);

/// What a task writes to each name, gathered before its body is checked.
const Facts = struct {
    arena: Allocator,
    /// Every expression that gives a value to each name.
    values: std.StringHashMapUnmanaged(std.ArrayList(*const ast.Expr)) = .empty,
    /// Names that may take any value, such as parameters and the items of a loop.
    unknown: Set = .empty,

    fn value(self: *Facts, name: []const u8, e: *const ast.Expr) Allocator.Error!void {
        const found = try self.values.getOrPut(self.arena, name);
        if (!found.found_existing) found.value_ptr.* = .empty;
        try found.value_ptr.append(self.arena, e);
    }

    fn giveUp(self: *Facts, name: []const u8) Allocator.Error!void {
        try self.unknown.put(self.arena, name, {});
    }

    fn body(self: *Facts, stmts: []const ast.Stmt) Allocator.Error!void {
        for (stmts) |s| try self.stmt(s);
    }

    fn stmt(self: *Facts, s: ast.Stmt) Allocator.Error!void {
        switch (s.data) {
            .bind => |b| {
                try self.expr(b.source);
                if (b.dest) |d| {
                    try self.expr(d.target);
                    if (d.target.data == .name) try self.value(d.target.data.name, b.source);
                }
            },
            .need => |e| try self.expr(e),
            .when => |w| {
                for (w.arms) |arm| {
                    try self.expr(arm.condition);
                    try self.body(arm.body);
                }
                if (w.otherwise) |o| try self.body(o);
            },
            .each => |e| {
                try self.expr(e.from);
                try self.expr(e.to);
                // The counter starts at `from` and only goes up, so `from` is every value it has.
                try self.value(e.name, e.from);
                try self.body(e.body);
            },
            .each_in => |e| {
                try self.expr(e.source);
                try self.giveUp(e.name);
                try self.body(e.body);
            },
            .during => |d| {
                try self.expr(d.condition);
                try self.body(d.body);
            },
            .forever => |b| try self.body(b),
            .choose => |c| {
                try self.expr(c.subject);
                for (c.arms) |arm| {
                    for (arm.binds) |name| try self.giveUp(name);
                    try self.body(arm.body);
                }
                if (c.otherwise) |o| try self.body(o);
            },
            .attempt => |a| {
                try self.expr(a.source);
                if (a.name) |name| try self.giveUp(name);
                try self.body(a.ok);
                if (a.why) |name| try self.giveUp(name);
                try self.body(a.failed);
            },
            .give => |e| if (e) |x| try self.expr(x),
            .fail => |e| try self.expr(e),
            .raw => |b| try self.body(b),
            .stop, .skip => {},
        }
    }

    fn expr(self: *Facts, e: *const ast.Expr) Allocator.Error!void {
        switch (e.data) {
            .number, .real, .none, .truth, .name => {},
            .list => |items| {
                for (items) |x| try self.expr(x);
            },
            .text => |parts| {
                for (parts) |part| switch (part) {
                    .bytes => {},
                    .value => |v| try self.expr(v),
                };
            },
            .field => |f| try self.expr(f.base),
            .index => |i| {
                try self.expr(i.base);
                try self.expr(i.at);
            },
            .fill => |f| try self.expr(f.value),
            .call => |c| {
                try self.expr(c.target);
                for (c.args) |arg| {
                    // A changing or taken argument may be set to anything by the callee.
                    if (arg.mode != .read and arg.value.data == .name) try self.giveUp(arg.value.data.name);
                    try self.expr(arg.value);
                }
            },
            .unary => |u| {
                // A moved value leaves its name, which then holds nothing known.
                if (u.op == .move and u.value.data == .name) try self.giveUp(u.value.data.name);
                try self.expr(u.value);
            },
            .binary => |b| {
                try self.expr(b.left);
                try self.expr(b.right);
            },
        }
    }
};

/// The names of a task that can never be below zero. `params` and `body` are the task's.
pub fn analyse(arena: Allocator, params: []const ast.Param, body: []const ast.Stmt) Allocator.Error!Set {
    var facts: Facts = .{ .arena = arena };
    for (params) |p| try facts.giveUp(p.name);
    try facts.body(body);

    // Start from every name that is written to, except those that may take any value. Then
    // drop any name with a value that is not known to be zero or more, until none is dropped.
    // Only values written by the task count: the result is sound because each value written
    // to a name, and every name it is computed from, stays zero or more.
    var safe: Set = .empty;
    var names = facts.values.iterator();
    while (names.next()) |entry| {
        if (facts.unknown.contains(entry.key_ptr.*)) continue;
        try safe.put(arena, entry.key_ptr.*, {});
    }
    var dropping = true;
    while (dropping) {
        dropping = false;
        var drop: std.ArrayList([]const u8) = .empty;
        var kept = safe.iterator();
        while (kept.next()) |entry| {
            for (facts.values.get(entry.key_ptr.*).?.items) |e| {
                if (!holds(e, &safe)) {
                    try drop.append(arena, entry.key_ptr.*);
                    break;
                }
            }
        }
        for (drop.items) |name| {
            _ = safe.remove(name);
            dropping = true;
        }
    }
    return safe;
}

/// Whether `e` can only give a number that is zero or more, given the names in `safe`.
pub fn holds(e: *const ast.Expr, safe: *const Set) bool {
    return switch (e.data) {
        // A literal above the largest whole number would read as negative.
        .number => |n| n <= std.math.maxInt(i64),
        .name => |n| safe.contains(n),
        .binary => |b| switch (b.op) {
            .add, .mul => holds(b.left, safe) and holds(b.right, safe),
            // Dividing or taking the rest by a positive number gives zero or more.
            .div, .mod => b.right.data == .number and b.right.data.number > 0 and holds(b.left, safe),
            else => false,
        },
        else => false,
    };
}

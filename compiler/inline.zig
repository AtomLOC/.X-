//! Copies small tasks into the places that call them, before optimising.
//!
//! A call passes values through memory, starts a new frame and saves registers.
//! With the task's instructions written out where it was called, none of that
//! happens, and a `change` argument or a result becomes an ordinary variable that
//! can live in a register. A task that calls itself is opened a couple of levels
//! deep, so it makes far fewer calls. What a program does must not change,
//! including when and where it halts.

const std = @import("std");
const ir = @import("ir.zig");
const optimize = @import("optimize.zig");

/// Tasks longer than this, in instructions, are always called.
const largest_task = 90;
/// Calls stop being opened once the caller reaches these, to keep it something
/// the optimiser will still work on.
const largest_code = 1500;
const most_slots = 3000;
/// A task with a bigger block of its own is called, so the block is not cleared
/// where it is not needed.
const largest_block = 16;
/// How many times over: a call that appears by opening another is opened too.
const rounds = 2;

/// A task as written, before anything is opened inside it.
const Body = struct {
    code: []const ir.Inst,
    nslots: u32,
    nparams: u32,
    nlabels: u32,
    /// Slots that must hold zero whenever the task starts.
    zeros: []const u32,
    /// Per parameter: whether it is an address only ever read or written through.
    direct: []const bool,
    open: bool,
};

/// Whether `b` of this instruction means nothing.
fn oneSided(in: ir.Inst) bool {
    if (in.op == .real) {
        const how: ir.RealOp = @fromBackingInt(@intCast(in.sub));
        return how != .add and how != .sub and how != .mul and how != .div;
    }
    if (in.op == .bits) return @as(ir.BitOp, @fromBackingInt(@intCast(in.sub))) == .not_;
    return false;
}

fn read(arena: std.mem.Allocator, f: ir.Func) !Body {
    const code = f.code[0..f.ncode];
    var open = f.ncode <= largest_task;
    for (code) |in| {
        if (in.op == .leak_check) open = false;
        if (in.op == .addr and in.imm2 > largest_block) open = false;
    }
    const direct = try arena.alloc(bool, f.nparams);
    @memset(direct, true);
    var zeros: []const u32 = &.{};
    if (open) {
        zeros = try optimize.startsAtZero(arena, code, f.nslots, f.nparams, f.nlabels) orelse blk: {
            open = false;
            break :blk &.{};
        };
        for (code) |in| {
            const which = optimize.slotIn(in.op);
            if (which.a and in.op != .load and in.op != .store) refuse(direct, in.a);
            if (which.b and !oneSided(in)) refuse(direct, in.b);
            if (optimize.def(in)) |d| refuse(direct, @intCast(d));
            // Table buckets are not whole words.
            if ((in.op == .load or in.op == .store) and in.width != 64) refuse(direct, in.a);
        }
    }
    return .{ .code = code, .nslots = f.nslots, .nparams = f.nparams, .nlabels = f.nlabels, .zeros = zeros, .direct = direct, .open = open };
}

fn refuse(direct: []bool, slot: i32) void {
    if (slot >= 0 and slot < direct.len) direct[@intCast(slot)] = false;
}

/// Write out the calls that can be, in every task. The tasks themselves stay, for
/// the calls that are left and for hosts.
pub fn apply(arena: std.mem.Allocator, funcs: []ir.Func) !void {
    const bodies = try arena.alloc(Body, funcs.len);
    for (funcs, bodies) |f, *b| b.* = try read(arena, f);
    for (funcs) |*f| {
        var round: u32 = 0;
        while (round < rounds) : (round += 1) {
            if (!try expand(arena, f, bodies)) break;
        }
    }
}

/// One pass over `f`. Returns whether any call was written out.
fn expand(arena: std.mem.Allocator, f: *ir.Func, bodies: []const Body) !bool {
    const code = f.code[0..f.ncode];
    // How often each slot is read, to know whether an address goes anywhere else.
    const reads = try arena.alloc(u32, f.nslots);
    @memset(reads, 0);
    for (code) |in| {
        const which = optimize.slotIn(in.op);
        if (which.a) reads[@intCast(in.a)] += 1;
        if (which.b and !oneSided(in)) reads[@intCast(in.b)] += 1;
    }

    var out: std.ArrayList(ir.Inst) = .empty;
    var gone: std.ArrayList(usize) = .empty;
    var pending: std.ArrayList(usize) = .empty;
    var nslots = f.nslots;
    var nlabels = f.nlabels;
    var changed = false;

    for (code) |in| {
        if (in.op == .arg) try pending.append(arena, out.items.len);
        const callee: ?*const Body = if (in.op == .call) &bodies[@intCast(in.imm)] else null;
        const fits = callee != null and callee.?.open and
            out.items.len + callee.?.code.len <= largest_code and nslots + callee.?.nslots <= most_slots;
        if (!fits) {
            if (in.op == .call or in.op == .call_ptr or in.op == .lib or in.op == .ffi) pending.clearRetainingCapacity();
            try out.append(arena, in);
            continue;
        }
        const body = callee.?;
        changed = true;
        const base: i32 = @intCast(nslots);
        const labels: i64 = nlabels;
        const end: i64 = labels + body.nlabels;
        nslots += body.nslots;
        nlabels += body.nlabels + 1;

        // Where a parameter's address points, when it can be done away with.
        const target = try arena.alloc(?i32, body.nparams);
        @memset(target, null);
        for (pending.items) |at| {
            const word: usize = @intCast(out.items[at].imm);
            const from = out.items[at].a;
            if (body.direct[word] and reads[@intCast(from)] == 1) {
                if (addressOf(out.items, from)) |found| {
                    const addr = out.items[found];
                    target[word] = @intCast(addr.a + addr.imm);
                    try gone.append(arena, found);
                    try gone.append(arena, at);
                    continue;
                }
            }
            out.items[at] = .{ .op = .copy, .dst = base + @as(i32, @intCast(word)), .a = from, .line = out.items[at].line };
        }
        pending.clearRetainingCapacity();

        for (body.zeros) |z| {
            if (z >= body.nparams)
                try out.append(arena, .{ .op = .const_, .dst = base + @as(i32, @intCast(z)), .line = in.line });
        }
        for (body.code, 0..) |old, pos| {
            var new = old;
            const through: ?i32 = if ((old.op == .load or old.op == .store) and old.a >= 0 and old.a < body.nparams) target[@intCast(old.a)] else null;
            if (old.op == .ret) {
                try out.append(arena, .{ .op = .const_, .dst = in.dst, .imm = old.imm, .line = old.line });
                // A return at the very end of the body falls through to the end label anyway.
                if (pos + 1 < body.code.len) try out.append(arena, .{ .op = .jmp, .imm = end, .line = old.line });
                continue;
            }
            if (through) |var_slot| {
                const word = var_slot + @as(i32, @intCast(old.imm));
                new = if (old.op == .load)
                    .{ .op = .copy, .dst = base + old.dst, .a = word, .line = old.line }
                else
                    .{ .op = .copy, .dst = word, .a = base + old.b, .line = old.line };
                try out.append(arena, new);
                continue;
            }
            const which = optimize.slotIn(old.op);
            if (which.a) new.a = base + old.a;
            if (which.b) new.b = if (oneSided(old)) new.a else base + old.b;
            if (optimize.def(old) != null) new.dst = base + old.dst;
            switch (old.op) {
                .label, .jmp, .jz, .jnz, .jcmp => new.imm = labels + old.imm,
                else => {},
            }
            try out.append(arena, new);
        }
        try out.append(arena, .{ .op = .label, .imm = end, .line = in.line });
    }
    if (!changed) return false;

    // Drop the addresses that are no longer wanted.
    std.mem.sort(usize, gone.items, {}, std.sort.asc(usize));
    var n: usize = 0;
    var next: usize = 0;
    for (out.items, 0..) |in, i| {
        if (next < gone.items.len and gone.items[next] == i) {
            next += 1;
            continue;
        }
        out.items[n] = in;
        n += 1;
    }
    f.code = out.items.ptr;
    f.ncode = @intCast(n);
    f.nslots = nslots;
    f.nlabels = nlabels;
    return true;
}

/// The instruction that put an address in `slot`.
fn addressOf(code: []const ir.Inst, slot: i32) ?usize {
    var i = code.len;
    while (i > 0) {
        i -= 1;
        const in = code[i];
        if (optimize.def(in)) |d| {
            if (d == slot) return if (in.op == .addr) i else null;
        }
    }
    return null;
}

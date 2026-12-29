//! Makes the instructions of one task cheaper before they become machine code.
//!
//! The checker is free to use a new slot for every small step. Here constants are
//! folded into the instructions that use them, copies are removed, a comparison
//! and the branch after it become one step, and the busiest slots are given
//! registers. None of this may change what a program does, including when it
//! halts.

const std = @import("std");
const ir = @import("ir.zig");

/// Registers that survive a call, because every task restores what it uses.
const lasting = [_]i8{ 3, 6, 7, 12, 13, 14, 15 }; // rbx rsi rdi r12..r15
/// Registers a call destroys; only for values that do not live across one.
const passing = [_]i8{ 8, 9, 10, 11 };

/// Decimal registers are numbered from 16, so 16 + n means xmm n. The same two
/// groups as above; xmm0 and xmm1 are left to the backend to work in.
const lasting_decimal = [_]i8{ 22, 23, 24, 25, 26, 27, 28, 29, 30, 31 };
const passing_decimal = [_]i8{ 18, 19, 20, 21 };

pub const in_memory: i8 = -1;
pub const unused: i8 = -2;

/// Above these sizes a task is compiled as written, to bound the compiler's own work.
const max_values = 8192;
const max_set_bits = 1 << 24;

pub const Result = struct {
    code: []ir.Inst,
    /// Per slot: a register number, `in_memory` or `unused`.
    regs: []i8,
    /// Slots that are read before anything writes them, so must start at zero.
    zero: []u32,
    /// How many slots, the first ones, need room on the stack.
    nframe: u32,
};

/// The unoptimised form: everything stays in memory and starts at zero.
pub fn plain(arena: std.mem.Allocator, code: []ir.Inst, nslots: u32) !Result {
    const regs = try arena.alloc(i8, nslots);
    @memset(regs, in_memory);
    const zero = try arena.alloc(u32, nslots);
    for (zero, 0..) |*z, i| z.* = @intCast(i);
    return .{ .code = code, .regs = regs, .zero = zero, .nframe = nslots };
}

const Operands = struct {
    items: [2]u32 = undefined,
    len: usize = 0,

    fn add(self: *Operands, operand: i32) void {
        // A negative operand stands for an immediate value.
        if (operand < 0) return;
        self.items[self.len] = @intCast(operand);
        self.len += 1;
    }

    fn slice(self: *const Operands) []const u32 {
        return self.items[0..self.len];
    }
};

fn uses(in: ir.Inst) Operands {
    var out: Operands = .{};
    switch (in.op) {
        .copy, .load, .addi, .neg, .not_, .range, .jz, .jnz, .say, .say_err, .itos, .retain, .release, .arg, .write, .wait, .extend, .cstring, .from_c, .call_ptr => out.add(in.a),
        .store, .add, .sub, .mul, .div, .mod, .wadd, .wsub, .wmul, .cmp, .concat, .teq, .jcmp, .index, .real, .fcmp, .bits => {
            out.add(in.a);
            out.add(in.b);
        },
        .const_, .addr, .label, .jmp, .text, .call, .ret, .halt, .exit, .leak_check, .clear, .home, .key, .millis, .ffi, .lib, .func_addr => {},
    }
    return out;
}

/// Whether `a` and `b` of an instruction name slots. A negative one never does.
pub fn slotIn(op: ir.Op) struct { a: bool, b: bool } {
    return switch (op) {
        .copy, .load, .addi, .neg, .not_, .range, .jz, .jnz, .say, .say_err, .itos, .retain, .release, .arg, .write, .wait, .extend, .cstring, .from_c, .addr, .call_ptr => .{ .a = true, .b = false },
        .store, .add, .sub, .mul, .div, .mod, .wadd, .wsub, .wmul, .cmp, .concat, .teq, .jcmp, .index, .real, .fcmp, .bits => .{ .a = true, .b = true },
        .const_, .label, .jmp, .text, .call, .ret, .halt, .exit, .leak_check, .clear, .home, .key, .millis, .ffi, .lib, .func_addr => .{ .a = false, .b = false },
    };
}

/// Renumber the slots so those held on the stack come first, after the
/// parameters. A slot in a register, or no longer used, then takes no room
/// there, which keeps frames small and lets tasks call deeper.
fn pack(arena: std.mem.Allocator, code: []ir.Inst, regs: []i8, zero: []u32, nparams: u32) !u32 {
    const to = try arena.alloc(u32, regs.len);
    var next: u32 = nparams;
    for (0..nparams) |i| to[i] = @intCast(i);
    // Blocks with their address taken are held, and keep their order.
    for (nparams..regs.len) |i| {
        if (regs[i] != in_memory) continue;
        to[i] = next;
        next += 1;
    }
    const held = next;
    for (nparams..regs.len) |i| {
        if (regs[i] == in_memory) continue;
        to[i] = next;
        next += 1;
    }
    const old = try arena.dupe(i8, regs);
    for (old, to) |r, n| regs[n] = r;
    for (zero) |*z| z.* = to[z.*];
    for (code) |*in| {
        const which = slotIn(in.op);
        if (in.op == .addr) {
            in.a = @intCast(to[@intCast(in.a + in.imm)]);
            in.imm = 0;
        } else if (which.a and in.a >= 0) in.a = @intCast(to[@intCast(in.a)]);
        if (which.b and in.b >= 0) in.b = @intCast(to[@intCast(in.b)]);
        if (def(in.*)) |d| in.dst = @intCast(to[d]);
    }
    return held;
}

pub fn def(in: ir.Inst) ?u32 {
    return switch (in.op) {
        .const_, .copy, .addr, .load, .addi, .add, .sub, .mul, .div, .mod, .wadd, .wsub, .wmul, .neg, .not_, .cmp, .text, .concat, .itos, .teq, .call, .index, .key, .millis, .extend, .cstring, .from_c, .ffi, .real, .fcmp, .bits, .lib, .func_addr, .call_ptr => @intCast(in.dst),
        else => null,
    };
}

fn endsBlock(op: ir.Op) bool {
    return switch (op) {
        .jmp, .jz, .jnz, .jcmp, .ret, .exit, .halt => true,
        else => false,
    };
}

/// Whether the instruction calls something, destroying the passing registers.
fn calls(op: ir.Op) bool {
    return switch (op) {
        .call, .say, .say_err, .concat, .itos, .teq, .retain, .release, .leak_check, .exit, .halt, .write, .clear, .home, .key, .millis, .wait, .cstring, .from_c, .ffi, .lib, .call_ptr => true,
        else => false,
    };
}

const Block = struct {
    first: u32,
    last: u32,
    next: [2]u32 = undefined,
    nnext: u32 = 0,
};

const Set = []u64;

fn has(set: Set, i: u32) bool {
    return set[i / 64] & (@as(u64, 1) << @intCast(i % 64)) != 0;
}
fn put(set: Set, i: u32) void {
    set[i / 64] |= @as(u64, 1) << @intCast(i % 64);
}
fn drop(set: Set, i: u32) void {
    set[i / 64] &= ~(@as(u64, 1) << @intCast(i % 64));
}

/// Which slots still matter at the start and end of each straight run of code.
const Liveness = struct {
    blocks: []Block,
    /// Slot to its position in the sets, or `none`.
    index: []u32,
    values: []u32,
    live_in: []Set,
    live_out: []Set,

    const none = std.math.maxInt(u32);
};

fn analyse(arena: std.mem.Allocator, code: []const ir.Inst, nslots: u32, nlabels: u32, taken: []const bool) !?Liveness {
    const index = try arena.alloc(u32, nslots);
    @memset(index, Liveness.none);
    var values: std.ArrayList(u32) = .empty;
    const Note = struct {
        fn note(a: std.mem.Allocator, list: *std.ArrayList(u32), map: []u32, skip: []const bool, slot: u32) !void {
            if (skip[slot] or map[slot] != Liveness.none) return;
            map[slot] = @intCast(list.items.len);
            try list.append(a, slot);
        }
    };
    for (code) |in| {
        const u = uses(in);
        for (u.slice()) |s| try Note.note(arena, &values, index, taken, s);
        if (def(in)) |s| try Note.note(arena, &values, index, taken, s);
    }

    var blocks: std.ArrayList(Block) = .empty;
    const label_block = try arena.alloc(u32, nlabels);
    @memset(label_block, 0);
    var first: u32 = 0;
    for (code, 0..) |in, i| {
        const here: u32 = @intCast(i);
        if (in.op == .label and here != first) {
            try blocks.append(arena, .{ .first = first, .last = here - 1 });
            first = here;
        }
        if (in.op == .label) label_block[@intCast(in.imm)] = @intCast(blocks.items.len);
        if (endsBlock(in.op) or i + 1 == code.len) {
            try blocks.append(arena, .{ .first = first, .last = here });
            first = here + 1;
        }
    }

    const words = (values.items.len + 63) / 64;
    if (values.items.len > max_values or blocks.items.len * values.items.len > max_set_bits) return null;

    for (blocks.items, 0..) |*b, i| {
        const in = code[b.last];
        switch (in.op) {
            .jmp => {
                b.next[0] = label_block[@intCast(in.imm)];
                b.nnext = 1;
            },
            .jz, .jnz, .jcmp => {
                b.next[0] = label_block[@intCast(in.imm)];
                b.nnext = 1;
                if (i + 1 < blocks.items.len) {
                    b.next[1] = @intCast(i + 1);
                    b.nnext = 2;
                }
            },
            .ret, .exit, .halt => {},
            else => if (i + 1 < blocks.items.len) {
                b.next[0] = @intCast(i + 1);
                b.nnext = 1;
            },
        }
    }

    const live_in = try arena.alloc(Set, blocks.items.len);
    const live_out = try arena.alloc(Set, blocks.items.len);
    for (live_in, live_out) |*in_set, *out_set| {
        in_set.* = try arena.alloc(u64, words);
        out_set.* = try arena.alloc(u64, words);
        @memset(in_set.*, 0);
        @memset(out_set.*, 0);
    }
    const scratch = try arena.alloc(u64, words);
    var changed = true;
    while (changed) {
        changed = false;
        var i = blocks.items.len;
        while (i > 0) {
            i -= 1;
            const b = blocks.items[i];
            for (b.next[0..b.nnext]) |n| {
                for (live_out[i], live_in[n]) |*o, v| o.* |= v;
            }
            @memcpy(scratch, live_out[i]);
            var k = b.last + 1;
            while (k > b.first) {
                k -= 1;
                if (def(code[k])) |s| {
                    if (index[s] != Liveness.none) drop(scratch, index[s]);
                }
                const u = uses(code[k]);
                for (u.slice()) |s| {
                    if (index[s] != Liveness.none) put(scratch, index[s]);
                }
            }
            if (!std.mem.eql(u64, scratch, live_in[i])) {
                @memcpy(live_in[i], scratch);
                changed = true;
            }
        }
    }
    return .{ .blocks = blocks.items, .index = index, .values = values.items, .live_in = live_in, .live_out = live_out };
}

fn invert(c: ir.Cond) ir.Cond {
    return switch (c) {
        .eq => .ne,
        .ne => .eq,
        .lt => .ge,
        .ge => .lt,
        .le => .gt,
        .gt => .le,
    };
}

/// The condition with its two sides swapped.
fn mirror(c: ir.Cond) ir.Cond {
    return switch (c) {
        .eq => .eq,
        .ne => .ne,
        .lt => .gt,
        .gt => .lt,
        .le => .ge,
        .ge => .le,
    };
}

const Pass = struct {
    code: []ir.Inst,
    gone: []bool,
    ndefs: []u32,
    nuses: []u32,
    taken: []const bool,
    changed: bool = false,

    fn count(self: *Pass) void {
        @memset(self.ndefs, 0);
        @memset(self.nuses, 0);
        for (self.code) |in| {
            const u = uses(in);
            for (u.slice()) |s| self.nuses[s] += 1;
            if (def(in)) |s| self.ndefs[s] += 1;
        }
    }

    /// A slot written once, read once and never pointed at.
    fn passingThrough(self: *Pass, s: u32) bool {
        return !self.taken[s] and self.ndefs[s] == 1 and self.nuses[s] == 1;
    }

    fn remove(self: *Pass, i: usize) void {
        self.gone[i] = true;
        self.changed = true;
    }

    fn constants(self: *Pass, live: Liveness, nparams: u32, arena: std.mem.Allocator) !void {
        const value = try arena.alloc(?i64, self.ndefs.len);
        @memset(value, null);
        for (self.code) |in| {
            if (in.op != .const_) continue;
            const s: u32 = @intCast(in.dst);
            if (self.taken[s] or self.ndefs[s] != 1 or s < nparams) continue;
            // A slot that is read before it is written is not the same value everywhere.
            if (live.blocks.len != 0 and has(live.live_in[0], live.index[s])) continue;
            value[s] = in.imm;
        }
        const Known = struct {
            fn of(v: []const ?i64, operand: i32) ?i64 {
                return if (operand < 0) null else v[@intCast(operand)];
            }
        };
        for (self.code, 0..) |*in, i| {
            if (self.gone[i]) continue;
            switch (in.op) {
                .add, .sub, .mul, .div, .mod, .wadd, .wsub, .wmul, .cmp => {
                    const swappable = switch (in.op) {
                        .add, .mul, .wadd, .wmul, .cmp => true,
                        else => false,
                    };
                    if (swappable and Known.of(value, in.a) != null and in.b >= 0 and Known.of(value, in.b) == null) {
                        std.mem.swap(i32, &in.a, &in.b);
                        if (in.op == .cmp) in.sub = @backingInt(mirror(@fromBackingInt(@intCast(in.sub))));
                    }
                    if (Known.of(value, in.b)) |v| {
                        in.b = -1;
                        in.imm2 = v;
                        self.changed = true;
                    }
                },
                .store => if (Known.of(value, in.b)) |v| {
                    in.b = -1;
                    in.imm2 = v;
                    self.changed = true;
                },
                .arg => if (Known.of(value, in.a)) |v| {
                    in.a = -1;
                    in.imm2 = v;
                    self.changed = true;
                },
                .copy => if (Known.of(value, in.a)) |v| {
                    in.* = .{ .op = .const_, .dst = in.dst, .imm = v, .line = in.line };
                    self.changed = true;
                },
                .jz, .jnz => if (Known.of(value, in.a)) |v| {
                    if ((v == 0) == (in.op == .jz)) {
                        in.* = .{ .op = .jmp, .imm = in.imm };
                        self.changed = true;
                    } else self.remove(i);
                },
                else => {},
            }
        }
    }

    /// `t = ...; v = t` becomes `v = ...`, and `t = v; ... t ...` reads v directly.
    fn copies(self: *Pass, outbuf: []const bool) void {
        self.count();
        const code = self.code;
        for (code, 0..) |*in, i| {
            if (self.gone[i] or i + 1 >= code.len or self.gone[i + 1]) continue;
            const t = def(in.*) orelse continue;
            const next = code[i + 1];
            if (next.op == .copy and next.a == @as(i32, @intCast(t)) and self.passingThrough(t)) {
                in.dst = next.dst;
                self.remove(i + 1);
            }
        }
        self.count();
        for (code, 0..) |in, i| {
            if (self.gone[i] or in.op != .copy) continue;
            if (in.a == in.dst) {
                self.remove(i);
                continue;
            }
            const t: u32 = @intCast(in.dst);
            const v = in.a;
            // A result buffer is written only by its call, which comes before this copy.
            if (!self.passingThrough(t) or (self.taken[@intCast(v)] and !outbuf[@intCast(v)])) continue;
            var k = i + 1;
            while (k < code.len) : (k += 1) {
                if (self.gone[k]) continue;
                const user = &code[k];
                if (user.op == .label) break;
                const u = uses(user.*);
                if (std.mem.findScalar(u32, u.slice(), t) != null) {
                    if (user.a == in.dst) user.a = v;
                    switch (user.op) {
                        .store, .add, .sub, .mul, .div, .mod, .wadd, .wsub, .wmul, .cmp, .concat, .teq, .jcmp, .index, .real, .fcmp, .bits => if (user.b == in.dst) {
                            user.b = v;
                        },
                        else => {},
                    }
                    self.remove(i);
                    break;
                }
                if (def(user.*)) |written| {
                    if (written == @as(u32, @intCast(v))) break;
                }
                if (endsBlock(user.op)) break;
            }
        }
    }

    fn branches(self: *Pass) void {
        self.count();
        const code = self.code;
        for (code, 0..) |*in, i| {
            if (self.gone[i] or in.op != .cmp or i + 1 >= code.len or self.gone[i + 1]) continue;
            const next = code[i + 1];
            const flag: u32 = @intCast(in.dst);
            if ((next.op != .jz and next.op != .jnz) or next.a != in.dst or !self.passingThrough(flag)) continue;
            var cond: ir.Cond = @fromBackingInt(@intCast(in.sub));
            if (next.op == .jz) cond = invert(cond);
            in.op = .jcmp;
            in.sub = @backingInt(cond);
            in.imm = next.imm;
            self.remove(i + 1);
        }
    }

    /// An infinity or a result that is no number stays one through `+`, `-` and
    /// `*`. So when such a result only goes into another of those steps in the
    /// same sum, checking that later step is enough.
    fn finiteChecks(self: *Pass) void {
        self.count();
        const code = self.code;
        for (code, 0..) |*in, i| {
            if (!carries(in.*) or !self.passingThrough(@intCast(in.dst))) continue;
            const t: u32 = @intCast(in.dst);
            for (code[i + 1 ..]) |next| {
                const u = uses(next);
                if (std.mem.findScalar(u32, u.slice(), t) != null) {
                    if (carries(next) and next.line == in.line) in.imm = 1;
                    break;
                }
                // Nothing that could be seen from outside may come between.
                if (next.op != .const_ and next.op != .copy and !carries(next)) break;
            }
        }
    }

    fn carries(in: ir.Inst) bool {
        if (in.op != .real) return false;
        const how: ir.RealOp = @fromBackingInt(@intCast(in.sub));
        return how == .add or how == .sub or how == .mul;
    }

    /// Drop results nothing reads. Instructions that can halt are always kept.
    fn dead(self: *Pass) void {
        self.count();
        for (self.code, 0..) |in, i| {
            if (self.gone[i]) continue;
            switch (in.op) {
                .const_, .copy, .addr, .load, .addi, .not_, .cmp, .text => {
                    const s: u32 = @intCast(in.dst);
                    if (!self.taken[s] and self.nuses[s] == 0) self.remove(i);
                },
                else => {},
            }
        }
    }

    fn compact(self: *Pass) void {
        var n: usize = 0;
        for (self.code, self.gone) |in, gone| {
            if (gone) continue;
            self.code[n] = in;
            n += 1;
        }
        self.code = self.code[0..n];
        self.gone = self.gone[0..n];
        @memset(self.gone, false);
    }
};

const Range = struct { from: u32, to: u32 };

const Value = struct {
    slot: u32,
    range: Range,
    weight: u64 = 0,
};

fn busier(_: void, a: Value, b: Value) bool {
    if (a.weight != b.weight) return a.weight > b.weight;
    return a.slot < b.slot;
}

fn widen(r: *Range, at: u32) void {
    r.from = @min(r.from, at);
    r.to = @max(r.to, at);
}

const Want = struct { decimal: u64 = 0, other: u64 = 0 };

/// Count which kind of register each operand of an instruction would rather be
/// in. Copies and constants go either way. A wrong guess costs a move, no more.
fn wanted(in: ir.Inst, weight: u64, live: Liveness, wants: []Want) void {
    const Side = enum { decimal, other, either };
    var sides: [2]Side = .{ .other, .other };
    var result: Side = .other;
    switch (in.op) {
        .copy, .const_ => {
            sides = .{ .either, .either };
            result = .either;
        },
        .fcmp => sides = .{ .decimal, .decimal },
        .real => {
            const how: ir.RealOp = @enumFromInt(in.sub);
            sides = .{ switch (how) {
                .from_whole, .from_natural, .from_bits32 => .other,
                else => .decimal,
            }, .decimal };
            result = switch (how) {
                .to_whole, .to_natural, .to_bits32 => .other,
                else => .decimal,
            };
        },
        else => {},
    }
    const u = uses(in);
    for (u.slice(), 0..) |s, n| {
        const k = live.index[s];
        if (k == Liveness.none) continue;
        switch (sides[n]) {
            .decimal => wants[k].decimal +|= weight,
            .other => wants[k].other +|= weight,
            .either => {},
        }
    }
    if (def(in)) |s| {
        const k = live.index[s];
        if (k == Liveness.none) return;
        switch (result) {
            .decimal => wants[k].decimal +|= weight,
            .other => wants[k].other +|= weight,
            .either => {},
        }
    }
}

/// Give registers to the slots used most, counting uses inside loops for more.
fn allocate(arena: std.mem.Allocator, code: []const ir.Inst, live: Liveness, nparams: u32, regs: []i8) !void {
    const empty: Range = .{ .from = std.math.maxInt(u32), .to = 0 };
    const values = try arena.alloc(Value, live.values.len);
    for (values, live.values) |*v, slot| v.* = .{ .slot = slot, .range = empty };

    // A jump backwards marks a loop.
    const depth = try arena.alloc(i32, code.len + 1);
    @memset(depth, 0);
    var label_at: std.AutoHashMapUnmanaged(i64, u32) = .empty;
    for (code, 0..) |in, i| {
        if (in.op == .label) try label_at.put(arena, in.imm, @intCast(i));
        if (in.op == .jmp or in.op == .jnz or in.op == .jcmp) {
            if (label_at.get(in.imm)) |top| {
                depth[top] += 1;
                depth[i + 1] -= 1;
            }
        }
    }

    const wants = try arena.alloc(Want, live.values.len);
    @memset(wants, .{});

    var call_at: std.ArrayList(u32) = .empty;
    var level: i32 = 0;
    for (code, 0..) |in, i| {
        const here: u32 = @intCast(i);
        level += depth[i];
        const shift: u6 = @intCast(3 * @min(level, 6));
        const weight = @as(u64, 1) << shift;
        if (calls(in.op)) try call_at.append(arena, here);
        wanted(in, weight, live, wants);
        const u = uses(in);
        for (u.slice()) |s| {
            const k = live.index[s];
            if (k == Liveness.none) continue;
            widen(&values[k].range, here);
            values[k].weight +|= weight;
        }
        if (def(in)) |s| {
            const k = live.index[s];
            if (k != Liveness.none) {
                widen(&values[k].range, here);
                values[k].weight +|= weight;
            }
        }
    }
    for (live.blocks, live.live_in, live.live_out) |b, in_set, out_set| {
        for (values, 0..) |*v, k| {
            if (has(in_set, @intCast(k))) widen(&v.range, b.first);
            if (has(out_set, @intCast(k))) widen(&v.range, b.last);
        }
    }
    // Parameters are loaded on entry, so they occupy their register from the start.
    for (values) |*v| {
        if (v.slot < nparams) v.range.from = 0;
    }

    std.mem.sort(Value, values, {}, busier);
    var held: [32]std.ArrayList(Range) = @splat(.empty);
    for (values) |v| {
        const across = for (call_at.items) |at| {
            if (at > v.range.from and at < v.range.to) break true;
        } else false;
        const want = wants[live.index[v.slot]];
        const choices: []const i8 = if (want.decimal > want.other)
            (if (across) &lasting_decimal else &(passing_decimal ++ lasting_decimal))
        else
            (if (across) &lasting else &(passing ++ lasting));
        regs[v.slot] = in_memory;
        for (choices) |r| {
            const list = &held[@intCast(r)];
            const clash = for (list.items) |other| {
                if (v.range.from <= other.to and other.from <= v.range.to) break true;
            } else false;
            if (clash) continue;
            try list.append(arena, v.range);
            regs[v.slot] = r;
            break;
        }
    }
}

/// The slots of a task that must hold zero when it starts: those read before
/// they are written and those whose address is taken, except result buffers
/// (see `outBuffers`). Null if the task is too big to tell.
pub fn startsAtZero(arena: std.mem.Allocator, code: []const ir.Inst, nslots: u32, nparams: u32, nlabels: u32) !?[]const u32 {
    const taken = try takenSlots(arena, code, nslots);
    const live = try analyse(arena, code, nslots, nlabels, taken) orelse return null;
    return try zeroes(arena, live, taken, try outBuffers(arena, code, nslots), nslots, nparams);
}

fn takenSlots(arena: std.mem.Allocator, code: []const ir.Inst, nslots: u32) ![]bool {
    const taken = try arena.alloc(bool, nslots);
    @memset(taken, false);
    for (code) |in| {
        if (in.op != .addr) continue;
        const first: usize = @intCast(in.a + in.imm);
        const words: usize = @intCast(in.imm2);
        @memset(taken[first..][0..words], true);
    }
    return taken;
}

/// The slots a call writes as its result, through the address it is given as its
/// first argument, and that nothing reads before that call. A task that gives a
/// value always writes it before it returns, so these need no zeroing. A slot
/// qualifies only when its address goes to one call and every other use of it
/// comes after that call in the same run of straight code: a run is only ever
/// entered at its start, so the call has always happened first.
fn outBuffers(arena: std.mem.Allocator, code: []const ir.Inst, nslots: u32) ![]bool {
    const run_of = try arena.alloc(u32, code.len);
    var runs: u32 = 0;
    for (code, run_of) |in, *r| {
        if (in.op == .label) runs += 1;
        r.* = runs;
        if (endsBlock(in.op)) runs += 1;
    }

    const uses_of = try arena.alloc(u32, nslots);
    const defs_of = try arena.alloc(u32, nslots);
    @memset(uses_of, 0);
    @memset(defs_of, 0);
    for (code) |in| {
        const u = uses(in);
        for (u.slice()) |s| uses_of[s] += 1;
        if (def(in)) |s| defs_of[s] += 1;
    }

    // Per slot: the call that writes it, plus one, or zero. A slot that is
    // reached any other way is marked bad.
    const writer = try arena.alloc(u32, nslots);
    const bad = try arena.alloc(bool, nslots);
    @memset(writer, 0);
    @memset(bad, false);
    for (code, 0..) |in, i| {
        if (in.op != .addr) continue;
        const first: usize = @intCast(in.a + in.imm);
        const words: usize = @intCast(in.imm2);
        const call_at = outCall(code, run_of, i, uses_of, defs_of) orelse {
            @memset(bad[first..][0..words], true);
            continue;
        };
        for (first..first + words) |s| {
            if (writer[s] != 0) bad[s] = true;
            writer[s] = @intCast(call_at + 1);
        }
    }

    for (code, 0..) |in, k| {
        const u = uses(in);
        var touched: [3]u32 = undefined;
        var n: usize = 0;
        for (u.slice()) |s| {
            touched[n] = s;
            n += 1;
        }
        if (def(in)) |s| {
            touched[n] = s;
            n += 1;
        }
        for (touched[0..n]) |s| {
            if (writer[s] == 0) continue;
            const call_at: usize = writer[s] - 1;
            if (k <= call_at or run_of[k] != run_of[call_at]) bad[s] = true;
        }
    }

    const out = try arena.alloc(bool, nslots);
    for (out, writer, bad) |*o, w, b| o.* = w != 0 and !b;
    return out;
}

/// The call that receives the address made by `code[at]` as its out-pointer, if
/// that address is used nowhere else and the call is in the same run of code.
fn outCall(code: []const ir.Inst, run_of: []const u32, at: usize, uses_of: []const u32, defs_of: []const u32) ?usize {
    const p: u32 = @intCast(code[at].dst);
    if (uses_of[p] != 1 or defs_of[p] != 1) return null;
    var k = at + 1;
    while (k < code.len and run_of[k] == run_of[at]) : (k += 1) {
        if (code[k].op == .arg and code[k].a == @as(i32, @intCast(p))) break;
    } else return null;
    if (code[k].imm != 0) return null;
    var c = k + 1;
    while (c < code.len and run_of[c] == run_of[at]) : (c += 1) {
        switch (code[c].op) {
            .call, .call_ptr => return c,
            .lib, .ffi => return null,
            else => {},
        }
    }
    return null;
}

fn zeroes(arena: std.mem.Allocator, live: Liveness, taken: []const bool, outbuf: []const bool, nslots: u32, nparams: u32) ![]u32 {
    var zero: std.ArrayList(u32) = .empty;
    var s: u32 = nparams;
    while (s < nslots) : (s += 1) {
        const at_entry = live.index[s] != Liveness.none and live.blocks.len != 0 and has(live.live_in[0], live.index[s]);
        if ((taken[s] and !outbuf[s]) or at_entry) try zero.append(arena, s);
    }
    return zero.items;
}

pub fn run(arena: std.mem.Allocator, input: []ir.Inst, nslots: u32, nparams: u32, nlabels: u32) !Result {
    const taken = try takenSlots(arena, input, nslots);

    var pass: Pass = .{
        .code = try arena.dupe(ir.Inst, input),
        .gone = try arena.alloc(bool, input.len),
        .ndefs = try arena.alloc(u32, nslots),
        .nuses = try arena.alloc(u32, nslots),
        .taken = taken,
    };
    @memset(pass.gone, false);

    var rounds: u32 = 0;
    while (rounds < 4) : (rounds += 1) {
        const live = try analyse(arena, pass.code, nslots, nlabels, taken) orelse return plain(arena, input, nslots);
        pass.changed = false;
        pass.count();
        try pass.constants(live, nparams, arena);
        pass.compact();
        pass.copies(try outBuffers(arena, pass.code, nslots));
        pass.compact();
        pass.branches();
        pass.compact();
        pass.dead();
        pass.compact();
        if (!pass.changed) break;
    }
    pass.finiteChecks();

    const live = try analyse(arena, pass.code, nslots, nlabels, taken) orelse return plain(arena, input, nslots);
    const regs = try arena.alloc(i8, nslots);
    for (regs, taken) |*r, is_taken| r.* = if (is_taken) in_memory else unused;
    try allocate(arena, pass.code, live, nparams, regs);

    const zero = try zeroes(arena, live, taken, try outBuffers(arena, pass.code, nslots), nslots, nparams);
    const nframe = try pack(arena, pass.code, regs, zero, nparams);
    return .{ .code = pass.code, .regs = regs, .zero = zero, .nframe = nframe };
}

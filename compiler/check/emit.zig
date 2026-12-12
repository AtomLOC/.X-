//! Writing instructions, and releasing what a value owns.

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

// ───────────────────────── instruction helpers ─────────────────────────

pub fn emit(self: *Checker, inst: ir.Inst) Error!void {
    try self.f.code.append(self.arena, inst);
}

pub fn slots(self: *Checker, n: u32) Error!u32 {
    const first = self.f.nslots;
    if (first + n > max_frame_slots) return self.d.fail(0, "a task uses too much stack; split it up", .{});
    self.f.nslots += n;
    return first;
}

pub fn newLabel(self: *Checker) i64 {
    const n = self.f.nlabels;
    self.f.nlabels += 1;
    return n;
}

pub fn label(self: *Checker, n: i64) Error!void {
    try self.emit(.{ .op = .label, .imm = n });
}

pub fn jump(self: *Checker, n: i64) Error!void {
    try self.emit(.{ .op = .jmp, .imm = n });
}

pub fn jumpIfZero(self: *Checker, slot: u32, n: i64) Error!void {
    try self.emit(.{ .op = .jz, .a = idx(slot), .imm = n });
}

pub fn idx(slot: u32) i32 {
    return @intCast(slot);
}

pub fn setConst(self: *Checker, slot: u32, n: i64) Error!void {
    try self.emit(.{ .op = .const_, .dst = idx(slot), .imm = n });
}

pub fn copyWords(self: *Checker, dst: u32, src: u32, n: u32) Error!void {
    var k: u32 = 0;
    while (k < n) : (k += 1) try self.emit(.{ .op = .copy, .dst = idx(dst + k), .a = idx(src + k) });
}

pub fn zeroWords(self: *Checker, slot: u32, n: u32) Error!void {
    var k: u32 = 0;
    while (k < n) : (k += 1) try self.setConst(slot + k, 0);
}

pub fn stringId(self: *Checker, bytes: []const u8) Error!u32 {
    const entry = try self.string_index.getOrPut(self.arena, bytes);
    if (!entry.found_existing) {
        entry.value_ptr.* = @intCast(self.strings.items.len);
        try self.strings.append(self.arena, .{ .ptr = bytes.ptr, .len = @intCast(bytes.len) });
    }
    return entry.value_ptr.*;
}

pub fn literal(self: *Checker, slot: u32, bytes: []const u8) Error!void {
    try self.emit(.{ .op = .text, .dst = idx(slot), .imm = try self.stringId(bytes) });
}

pub fn halt(self: *Checker, line: u32, reason: []const u8) Error!void {
    try self.emit(.{ .op = .halt, .line = line, .imm = try self.stringId(reason) });
}

/// Retain or release every text inside the value at `slot`.
pub fn counted(self: *Checker, op: ir.Op, slot: u32, t: *Type) Error!void {
    if (!t.holds) return;
    switch (t.tag) {
        .text => try self.emit(.{ .op = op, .a = idx(slot) }),
        .list, .table => try self.ownContainer(op, slot, t),
        .record => for (t.fields) |field| try self.counted(op, slot + field.offset, field.type),
        .row => for (0..t.len) |i| try self.counted(op, slot + @as(u32, @intCast(i)) * t.elem.?.words, t.elem.?),
        .choice => for (t.variants, 0..) |v, i| {
            var any = false;
            for (v.fields) |field| any = any or field.type.holds;
            if (!any) continue;
            const skip = self.newLabel();
            const match = try self.tagIs(slot, i);
            try self.jumpIfZero(match, skip);
            for (v.fields) |field| try self.counted(op, slot + field.offset, field.type);
            try self.label(skip);
        },
        else => unreachable,
    }
}

pub fn tagIs(self: *Checker, choice_slot: u32, tag: usize) Error!u32 {
    const tag_slot = try self.slots(1);
    const match = try self.slots(1);
    try self.setConst(tag_slot, @intCast(tag));
    try self.emit(.{ .op = .cmp, .sub = @backingInt(ir.Cond.eq), .dst = idx(match), .a = idx(choice_slot), .b = idx(tag_slot) });
    return match;
}

/// A slot group that is released at the end of the current statement.
pub fn temp(self: *Checker, t: *Type) Error!Value {
    const v: Value = .{ .slot = try self.slots(t.words), .type = t };
    if (t.holds) try self.f.temps.append(self.arena, v);
    return v;
}

pub fn releaseTemps(self: *Checker, mark: usize) Error!void {
    for (self.f.temps.items[mark..]) |v| {
        try self.counted(.release, v.slot, v.type);
        try self.zeroWords(v.slot, v.type.words);
    }
}

pub fn dropTemps(self: *Checker, mark: usize) Error!void {
    try self.releaseTemps(mark);
    self.f.temps.shrinkRetainingCapacity(mark);
}

pub fn releaseLocals(self: *Checker, mark: usize) Error!void {
    var i = self.f.locals.items.len;
    while (i > mark) {
        i -= 1;
        const local = self.f.locals.items[i];
        if (!local.owned() or !local.type.holds) continue;
        try self.counted(.release, local.slot, local.type);
        try self.zeroWords(local.slot, local.type.words);
    }
}


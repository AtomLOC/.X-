//! Values that cross to and from other languages.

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
const rootName = Checker.rootName;

/// Whether a value is only 64-bit numbers, laid out as other languages lay them out.
pub fn plain64(t: *Type) bool {
    return switch (t.tag) {
        .int, .real => t.bits == 64,
        .record => for (t.fields) |field| {
            if (!plain64(field.type)) break false;
        } else true,
        .row => plain64(t.elem.?),
        else => false,
    };
}

/// The arguments of a `change`, as the address of the value.
pub fn reference(self: *Checker, arg: ast.Arg, want: *Type, line: u32) Error!u32 {
    if (self.f.promise_limit != null) return self.d.fail(line, "changing a value is not allowed in a promise", .{});
    const p = try self.place(arg.value) orelse return self.d.fail(line, "`change` needs a name or a field", .{});
    const local = self.f.locals.items[p.local];
    if (local.how != .flex and local.how != .change_param)
        return self.d.fail(line, "`{s}` is not flexible, so it cannot be changed", .{local.name});
    if (p.type != want) return self.mismatch(p.type, want, line);
    const pointer = try self.slots(1);
    if (p.indirect) {
        try self.emit(.{ .op = .addi, .dst = idx(pointer), .a = idx(p.slot), .imm = p.offset });
    } else {
        try self.emit(.{ .op = .addr, .dst = idx(pointer), .a = idx(p.slot), .imm = p.offset, .imm2 = p.type.words });
    }
    return pointer;
}

/// One value may not be passed twice if the task could change or consume it.
pub fn noSharing(self: *Checker, args: []const ast.Arg, params: []const ParamInfo, line: u32) Error!void {
    for (args, 0..) |a, i| {
        if (params[i].mode == .read) continue;
        const root = rootName(a.value) orelse continue;
        for (args, params, 0..) |b, p, k| {
            if (k == i or (p.mode == .read and !p.type.holds)) continue;
            const other = rootName(b.value) orelse continue;
            if (std.mem.eql(u8, root, other))
                return self.d.fail(line, "`{s}` is passed twice while one use may change or consume it", .{root});
        }
    }
}

/// A later value may have moved away one that is about to be changed.
pub fn stillThere(self: *Checker, args: []const ast.Arg, line: u32) Error!void {
    for (args) |arg| {
        if (arg.mode != .change) continue;
        const i = self.find(rootName(arg.value).?).?;
        if (self.f.locals.items[i].moved != 0)
            return self.d.fail(line, "`{s}` was moved while it was being passed", .{self.f.locals.items[i].name});
    }
}

pub fn extended(self: *Checker, dst: u32, src: u32, t: *Type) Error!void {
    try self.emit(.{ .op = .extend, .sub = @intFromBool(t.tag == .truth), .width = t.bits, .sign = @intFromBool(t.signed), .dst = idx(dst), .a = idx(src) });
}

/// Call into another library. Nothing here can check what that code does.
pub fn callForeign(self: *Checker, t: *ForeignInfo, args: []const ast.Arg, line: u32) Error!?Value {
    if (self.f.raw_depth == 0) return self.d.fail(line, "`{s}` is foreign code; call it inside `raw`", .{t.node.name});
    if (args.len != t.params.len)
        return self.d.fail(line, "`{s}` takes {d} value(s), not {d}", .{ t.node.name, t.params.len, args.len });
    try self.noSharing(args, t.params, line);
    const passed = try self.arena.alloc(u32, args.len);
    for (args, t.params, passed) |arg, param, *out| {
        if (arg.name != null) return self.d.fail(line, "task values are given in order, without names", .{});
        if (arg.mode != param.mode) {
            if (param.mode == .change) return self.d.fail(line, "`{s}` changes `{s}`; write `change` before the value", .{ t.node.name, param.name });
            return self.d.fail(line, "`{s}` only reads `{s}`; remove the word before the value", .{ t.node.name, param.name });
        }
        if (param.mode == .change) {
            out.* = try self.reference(arg, param.type, line);
            continue;
        }
        const v = try self.value(arg.value, param.type, .borrow);
        out.* = v.slot;
        if (param.type.tag == .real and param.type.bits == 32) {
            out.* = try self.slots(1);
            try self.emit(.{ .op = .real, .sub = @backingInt(ir.RealOp.to_bits32), .width = 32, .dst = idx(out.*), .a = idx(v.slot), .b = -1 });
        }
        if (param.type.tag == .text) {
            const copy = try self.temp(&types.text);
            try self.emit(.{ .op = .cstring, .dst = idx(copy.slot), .a = idx(v.slot) });
            out.* = try self.slots(1);
            // The bytes start after the count and the length.
            try self.emit(.{ .op = .addi, .dst = idx(out.*), .a = idx(copy.slot), .imm = 2 });
        }
    }
    try self.stillThere(args, line);

    const import = t.import orelse import: {
        const n: u32 = @intCast(self.imports.items.len);
        const library = t.node.library;
        try self.imports.append(self.arena, .{
            .library = .{ .ptr = library.ptr, .len = @intCast(library.len) },
            .name = .{ .ptr = t.node.name.ptr, .len = @intCast(t.node.name.len) },
        });
        t.import = n;
        break :import n;
    };
    for (passed, 0..) |slot, i| try self.emit(.{ .op = .arg, .a = idx(slot), .imm = @intCast(i) });
    const raw = try self.slots(1);
    const real_result = if (t.gives) |g| g.tag == .real else false;
    try self.emit(.{ .op = .ffi, .sub = @intFromBool(real_result), .dst = idx(raw), .imm = import });

    // A narrow number written by the callee leaves the rest of its slot stale.
    for (t.params, passed) |param, pointer| {
        if (param.mode != .change or param.type.tag != .int or param.type.bits == 64) continue;
        const stale = try self.slots(1);
        try self.emit(.{ .op = .load, .dst = idx(stale), .a = idx(pointer) });
        const clean = try self.slots(1);
        try self.extended(clean, stale, param.type);
        try self.emit(.{ .op = .store, .a = idx(pointer), .b = idx(clean) });
    }

    const gives = t.gives orelse return null;
    const out = try self.temp(gives);
    if (gives.tag == .text) {
        try self.emit(.{ .op = .from_c, .dst = idx(out.slot), .a = idx(raw) });
    } else if (gives.tag == .real) {
        if (gives.bits == 32) {
            try self.emit(.{ .op = .real, .sub = @backingInt(ir.RealOp.from_bits32), .width = 32, .dst = idx(out.slot), .a = idx(raw), .b = -1 });
        } else try self.copyWords(out.slot, raw, 1);
        try self.emit(.{ .op = .real, .sub = @backingInt(ir.RealOp.check), .width = gives.bits, .dst = idx(out.slot), .a = idx(out.slot), .b = -1, .line = line });
    } else {
        try self.extended(out.slot, raw, gives);
    }
    return out;
}

/// How a value of this kind crosses to another language, if it can.
pub fn crossing(t: *Type, mode: ast.Mode) ?ir.Param {
    if (mode == .take) return null;
    if (mode == .change) return if (plain64(t)) .{ .kind = .reference } else null;
    return switch (t.tag) {
        .int => .{ .kind = .number, .width = t.bits, .sign = @intFromBool(t.signed) },
        .real => .{ .kind = .real, .width = t.bits },
        .limited => .{ .kind = .number, .width = t.bits, .sign = @intFromBool(t.signed), .limited = 1, .low = @truncate(t.low), .high = @truncate(t.high) },
        .truth => .{ .kind = .truth },
        .text => .{ .kind = .text },
        else => null,
    };
}

pub fn exports(self: *Checker, program: ast.Program) Error![]ir.Export {
    var out: std.ArrayList(ir.Export) = .empty;
    for (program.tasks) |node| {
        if (!node.public) continue;
        const info = self.tasks.get(node.name).?;
        if (info.generic) return self.d.fail(node.line, "a host cannot call a generic task; make `{s}` private", .{node.name});
        if (std.mem.startsWith(u8, node.name, "xm_"))
            return self.d.fail(node.line, "names starting `xm_` are kept for the library itself", .{});
        if (info.errs != null)
            return self.d.fail(node.line, "a public task cannot fail with `else` yet; give back a number that says what happened", .{});
        if (info.params.len > 64) return self.d.fail(node.line, "a public task takes at most 64 values", .{});
        const params = try self.arena.alloc(ir.Param, info.params.len);
        for (info.params, params) |p, *crossed| {
            crossed.* = crossing(p.type, p.mode) orelse
                return self.d.fail(node.line, "`{s}` cannot come from another language: a number, `truth` or `text` is read, and `change` takes a record or row of `whole` and `natural`", .{p.name});
        }
        var result: ir.Param = .{};
        if (info.gives) |g| result = crossing(g, .read) orelse
            return self.d.fail(node.line, "a public task gives back a number, `truth` or `text`; use `change` for a record or row", .{});
        try out.append(self.arena, .{
            .name = .{ .ptr = node.name.ptr, .len = @intCast(node.name.len) },
            .func = info.index,
            .line = node.line,
            .params = params.ptr,
            .nparams = @intCast(params.len),
            .result = result,
        });
    }
    if (out.items.len == 0) return self.d.fail(1, "a library needs at least one `public task`", .{});
    return out.items;
}


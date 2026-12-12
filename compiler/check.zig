//! Checks a parsed program against the safety rules and turns it into instructions.
//!
//! Ownership is tracked here. Text is reference counted underneath: every value in
//! a slot owns one count, temporaries are released at the end of their statement,
//! and every way out of a block releases what the block declared. A released or
//! moved slot is set to zero, so releasing it again does nothing.

const std = @import("std");
const diag = @import("diag.zig");
const ast = @import("ast.zig");
const ir = @import("ir.zig");
const types = @import("types.zig");
const optimize = @import("optimize.zig");

const Error = diag.Error;
const Type = types.Type;

const max_value_words = 4096;
const max_frame_slots = 200_000;

const ParamInfo = struct { mode: ast.Mode, name: []const u8, type: *Type };

const TaskInfo = struct {
    index: u32,
    node: ast.Task,
    params: []ParamInfo,
    gives: ?*Type,
    errs: ?*Type,
};

/// A task declared in a `foreign` block.
const ForeignInfo = struct {
    node: ast.Foreign,
    params: []ParamInfo,
    gives: ?*Type,
    /// Its place in the import list, once something calls it.
    import: ?u32 = null,
};

const How = enum { fixed, flex, read_param, take_param, change_param };

const Local = struct {
    name: []const u8,
    type: *Type,
    slot: u32,
    how: How,
    /// Line it was moved on, or 0 while it is still usable.
    moved: u32 = 0,

    fn owned(self: Local) bool {
        return self.how == .fixed or self.how == .flex or self.how == .take_param;
    }
};

/// Where a named value or one of its fields is stored.
const Place = struct {
    /// When true, `slot` holds the address of the value instead of the value.
    indirect: bool,
    slot: u32,
    offset: u32,
    type: *Type,
    local: u32,
};

const Value = struct { slot: u32, type: *Type };

/// Whether an expression result is only looked at, or becomes someone's own.
const Use = enum { borrow, own };

const Loop = struct {
    temps_mark: usize,
    stop_label: i64,
    skip_label: i64,
    locals_mark: usize,
    entry: []const u32,
    exit: []u32,
    stopped: bool = false,
};

/// A task a library provides. The backend does the work of each one.
const Builtin = struct { library: []const u8, name: []const u8, op: ir.Op, takes: ?*Type = null, gives: ?*Type = null };

const builtins = [_]Builtin{
    .{ .library = "screen", .name = "say", .op = .say, .takes = &types.text },
    .{ .library = "screen", .name = "write", .op = .write, .takes = &types.text },
    .{ .library = "screen", .name = "clear", .op = .clear },
    .{ .library = "screen", .name = "home", .op = .home },
    .{ .library = "screen", .name = "key", .op = .key, .gives = &types.text },
    .{ .library = "clock", .name = "millis", .op = .millis, .gives = &types.whole },
    .{ .library = "clock", .name = "wait", .op = .wait, .takes = &types.whole },
};

const Function = struct {
    code: std.ArrayList(ir.Inst) = .empty,
    locals: std.ArrayList(Local) = .empty,
    temps: std.ArrayList(Value) = .empty,
    loops: std.ArrayList(*Loop) = .empty,
    nslots: u32 = 0,
    nlabels: u32 = 0,
    nparams: u32 = 0,
    task: ?*TaskInfo = null,
    /// While a promise is checked, only the parameters and `result` can be seen.
    promise_limit: ?usize = null,
    result_local: ?usize = null,
    /// How many `raw` blocks surround the line being checked.
    raw_depth: u32 = 0,
};

pub const Checker = struct {
    arena: std.mem.Allocator,
    d: *diag.Diag,
    types_by_name: std.StringHashMapUnmanaged(*Type) = .empty,
    tasks: std.StringHashMapUnmanaged(*TaskInfo) = .empty,
    globals_folded: std.StringHashMapUnmanaged([]const u8) = .empty,
    strings: std.ArrayList(ir.Str) = .empty,
    string_index: std.StringHashMapUnmanaged(u32) = .empty,
    uses_screen: bool = false,
    uses_clock: bool = false,
    rows: std.ArrayList(*Type) = .empty,
    laid_out: bool = false,
    optimise: bool = true,
    library: bool = false,
    foreign: std.StringHashMapUnmanaged(*ForeignInfo) = .empty,
    imports: std.ArrayList(ir.Import) = .empty,
    f: *Function = undefined,

    // ───────────────────────── declarations ─────────────────────────

    fn declareGlobal(self: *Checker, name: []const u8, line: u32) Error!void {
        const folded = try std.ascii.allocLowerString(self.arena, name);
        if (self.globals_folded.get(folded)) |other| {
            if (std.mem.eql(u8, other, name)) return self.d.fail(line, "`{s}` is declared twice", .{name});
            return self.d.fail(line, "`{s}` and `{s}` differ only by case", .{ name, other });
        }
        try self.globals_folded.put(self.arena, folded, name);
    }

    fn lookupType(self: *Checker, ref: ast.TypeRef) Error!*Type {
        if (ref.row) |row| return self.rowType(try self.lookupType(row.elem), row.len, ref.line);
        return self.types_by_name.get(ref.name) orelse
            self.d.fail(ref.line, "there is no kind called `{s}`", .{ref.name});
    }

    /// There is one type for each length and item kind, so rows compare by pointer.
    fn rowType(self: *Checker, elem: *Type, len: u64, line: u32) Error!*Type {
        if (len == 0 or len > max_value_words) return self.d.fail(line, "a row holds 1 to {d} items", .{max_value_words});
        for (self.rows.items) |t| {
            if (t.elem == elem and t.len == len) return t;
        }
        const t = try self.arena.create(Type);
        t.* = .{
            .tag = .row,
            .name = try std.fmt.allocPrint(self.arena, "row[{d}] of {s}", .{ len, elem.name }),
            .line = line,
            .elem = elem,
            .len = @intCast(len),
            .layout = .waiting,
        };
        try self.rows.append(self.arena, t);
        // Sizes of records are known only once all of them are declared.
        if (self.laid_out) try self.layout(t, 0);
        return t;
    }

    fn declare(self: *Checker, program: ast.Program) Error!void {
        for (types.builtins) |t| {
            try self.declareGlobal(t.name, 0);
            try self.types_by_name.put(self.arena, t.name, t);
        }
        for (program.uses) |module| {
            if (std.mem.eql(u8, module, "screen")) self.uses_screen = true;
            if (std.mem.eql(u8, module, "clock")) self.uses_clock = true;
        }

        for (program.kinds) |k| {
            try self.declareGlobal(k.name, k.line);
            const base = try self.lookupType(k.base);
            if (base.tag != .int) return self.d.fail(k.line, "a limited kind must be cut from a whole or natural kind", .{});
            const low = try self.constant(k.low) orelse return self.d.fail(k.line, "a limit must be a fixed number", .{});
            const high = try self.constant(k.high) orelse return self.d.fail(k.line, "a limit must be a fixed number", .{});
            if (low > high) return self.d.fail(k.line, "the lower limit is above the upper limit", .{});
            if (low < base.low or high > base.high) return self.d.fail(k.line, "these limits do not fit in `{s}`", .{base.name});
            const t = try self.arena.create(Type);
            t.* = .{ .tag = .limited, .name = k.name, .line = k.line, .bits = base.bits, .signed = base.signed, .low = low, .high = high, .base = base };
            try self.types_by_name.put(self.arena, k.name, t);
        }
        for (program.records) |r| {
            try self.declareGlobal(r.name, r.line);
            const t = try self.arena.create(Type);
            t.* = .{ .tag = .record, .name = r.name, .line = r.line, .layout = .waiting };
            try self.types_by_name.put(self.arena, r.name, t);
        }
        for (program.choices) |c| {
            try self.declareGlobal(c.name, c.line);
            const t = try self.arena.create(Type);
            t.* = .{ .tag = .choice, .name = c.name, .line = c.line, .layout = .waiting };
            try self.types_by_name.put(self.arena, c.name, t);
        }
        for (program.records) |r| {
            const t = self.types_by_name.get(r.name).?;
            if (r.fields.len == 0) return self.d.fail(r.line, "a record needs at least one field", .{});
            t.fields = try self.declareFields(r.fields);
        }
        for (program.choices) |c| {
            const t = self.types_by_name.get(c.name).?;
            if (c.variants.len == 0) return self.d.fail(c.line, "a choice needs at least one case", .{});
            const variants = try self.arena.alloc(types.Variant, c.variants.len);
            for (c.variants, variants, 0..) |v, *out, i| {
                for (c.variants[0..i]) |earlier| {
                    if (std.ascii.eqlIgnoreCase(earlier.name, v.name)) return self.d.fail(v.line, "case `{s}` is listed twice", .{v.name});
                }
                out.* = .{ .name = v.name, .fields = try self.declareFields(v.fields) };
            }
            t.variants = variants;
        }
        for (program.records) |r| try self.layout(self.types_by_name.get(r.name).?, 0);
        for (program.choices) |c| try self.layout(self.types_by_name.get(c.name).?, 0);
        self.laid_out = true;
        for (self.rows.items) |t| try self.layout(t, 0);

        for (program.tasks, 0..) |node, i| {
            try self.declareGlobal(node.name, node.line);
            const info = try self.arena.create(TaskInfo);
            const params = try self.arena.alloc(ParamInfo, node.params.len);
            for (node.params, params) |p, *out| out.* = .{ .mode = p.mode, .name = p.name, .type = try self.lookupType(p.type) };
            info.* = .{
                .index = @intCast(i),
                .node = node,
                .params = params,
                .gives = if (node.gives) |g| try self.lookupType(g) else null,
                .errs = if (node.errs) |e| try self.lookupType(e) else null,
            };
            try self.tasks.put(self.arena, node.name, info);
        }

        for (program.foreign) |node| {
            try self.declareGlobal(node.name, node.line);
            const info = try self.arena.create(ForeignInfo);
            const params = try self.arena.alloc(ParamInfo, node.params.len);
            for (node.params, params) |p, *out| {
                const t = try self.lookupType(p.type);
                const ok = switch (p.mode) {
                    .read => (t.tag == .int) or t.tag == .truth or t.tag == .text,
                    .change => t.tag == .int or plain64(t),
                    .take => false,
                };
                if (!ok) return self.d.fail(node.line, "`{s}` cannot be given to another language: a plain number, `truth` or `text` is read, and `change` takes a number or a record or row of `whole` and `natural`", .{p.name});
                out.* = .{ .mode = p.mode, .name = p.name, .type = t };
            }
            const gives = if (node.gives) |g| try self.lookupType(g) else null;
            if (gives) |g| {
                if (!(g.tag == .int or g.tag == .truth or g.tag == .text))
                    return self.d.fail(node.line, "a foreign task gives back a plain number, `truth` or `text`", .{});
            }
            info.* = .{ .node = node, .params = params, .gives = gives };
            try self.foreign.put(self.arena, node.name, info);
        }
    }

    /// Whether a value is only 64-bit numbers, laid out as other languages lay them out.
    fn plain64(t: *Type) bool {
        return switch (t.tag) {
            .int => t.bits == 64,
            .record => for (t.fields) |field| {
                if (!plain64(field.type)) break false;
            } else true,
            .row => plain64(t.elem.?),
            else => false,
        };
    }

    /// The arguments of a `change`, as the address of the value.
    fn reference(self: *Checker, arg: ast.Arg, want: *Type, line: u32) Error!u32 {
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
    fn noSharing(self: *Checker, args: []const ast.Arg, params: []const ParamInfo, line: u32) Error!void {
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
    fn stillThere(self: *Checker, args: []const ast.Arg, line: u32) Error!void {
        for (args) |arg| {
            if (arg.mode != .change) continue;
            const i = self.find(rootName(arg.value).?).?;
            if (self.f.locals.items[i].moved != 0)
                return self.d.fail(line, "`{s}` was moved while it was being passed", .{self.f.locals.items[i].name});
        }
    }

    fn extended(self: *Checker, dst: u32, src: u32, t: *Type) Error!void {
        try self.emit(.{ .op = .extend, .sub = @intFromBool(t.tag == .truth), .width = t.bits, .sign = @intFromBool(t.signed), .dst = idx(dst), .a = idx(src) });
    }

    /// Call into another library. Nothing here can check what that code does.
    fn callForeign(self: *Checker, t: *ForeignInfo, args: []const ast.Arg, line: u32) Error!?Value {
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
        try self.emit(.{ .op = .ffi, .dst = idx(raw), .imm = import });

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
        } else {
            try self.extended(out.slot, raw, gives);
        }
        return out;
    }

    /// How a value of this kind crosses to another language, if it can.
    fn crossing(t: *Type, mode: ast.Mode) ?ir.Param {
        if (mode == .take) return null;
        if (mode == .change) return if (plain64(t)) .{ .kind = .reference } else null;
        return switch (t.tag) {
            .int => .{ .kind = .number, .width = t.bits, .sign = @intFromBool(t.signed) },
            .limited => .{ .kind = .number, .width = t.bits, .sign = @intFromBool(t.signed), .limited = 1, .low = @truncate(t.low), .high = @truncate(t.high) },
            .truth => .{ .kind = .truth },
            .text => .{ .kind = .text },
            else => null,
        };
    }

    fn exports(self: *Checker, program: ast.Program) Error![]ir.Export {
        var out: std.ArrayList(ir.Export) = .empty;
        for (program.tasks) |node| {
            if (!node.public) continue;
            const info = self.tasks.get(node.name).?;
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

    fn declareFields(self: *Checker, fields: []const ast.Field) Error![]types.Field {
        const out = try self.arena.alloc(types.Field, fields.len);
        for (fields, out, 0..) |field, *o, i| {
            for (fields[0..i]) |earlier| {
                if (std.ascii.eqlIgnoreCase(earlier.name, field.name))
                    return self.d.fail(field.type.line, "field `{s}` is listed twice", .{field.name});
            }
            o.* = .{ .name = field.name, .type = try self.lookupType(field.type), .offset = 0 };
        }
        return out;
    }

    /// Works out sizes, and refuses a kind that contains itself.
    fn layout(self: *Checker, t: *Type, depth: u32) Error!void {
        if (t.layout == .done) return;
        if (t.layout == .working) return self.d.fail(t.line, "`{s}` contains itself, so it has no size", .{t.name});
        if (depth > 64) return self.d.fail(t.line, "`{s}` is nested too deeply", .{t.name});
        t.layout = .working;
        var holds = false;
        if (t.tag == .row) {
            const elem = t.elem.?;
            try self.layout(elem, depth + 1);
            const words = @as(u64, elem.words) * t.len;
            if (words > max_value_words) return self.d.fail(t.line, "`{s}` is too large", .{t.name});
            t.words = @intCast(words);
            holds = elem.holds;
        } else if (t.tag == .record) {
            var words: u32 = 0;
            for (t.fields) |*field| {
                try self.layout(field.type, depth + 1);
                field.offset = words;
                words += field.type.words;
                holds = holds or field.type.holds;
                if (words > max_value_words) return self.d.fail(t.line, "`{s}` is too large", .{t.name});
            }
            t.words = words;
        } else {
            var widest: u32 = 0;
            for (t.variants) |v| {
                var words: u32 = 1;
                for (v.fields) |*field| {
                    try self.layout(field.type, depth + 1);
                    field.offset = words;
                    words += field.type.words;
                    holds = holds or field.type.holds;
                    if (words > max_value_words) return self.d.fail(t.line, "`{s}` is too large", .{t.name});
                }
                widest = @max(widest, words);
            }
            t.words = widest;
        }
        t.holds = holds;
        t.layout = .done;
    }

    // ───────────────────────── instruction helpers ─────────────────────────

    fn emit(self: *Checker, inst: ir.Inst) Error!void {
        try self.f.code.append(self.arena, inst);
    }

    fn slots(self: *Checker, n: u32) Error!u32 {
        const first = self.f.nslots;
        if (first + n > max_frame_slots) return self.d.fail(0, "a task uses too much stack; split it up", .{});
        self.f.nslots += n;
        return first;
    }

    fn newLabel(self: *Checker) i64 {
        const n = self.f.nlabels;
        self.f.nlabels += 1;
        return n;
    }

    fn label(self: *Checker, n: i64) Error!void {
        try self.emit(.{ .op = .label, .imm = n });
    }

    fn jump(self: *Checker, n: i64) Error!void {
        try self.emit(.{ .op = .jmp, .imm = n });
    }

    fn jumpIfZero(self: *Checker, slot: u32, n: i64) Error!void {
        try self.emit(.{ .op = .jz, .a = idx(slot), .imm = n });
    }

    fn idx(slot: u32) i32 {
        return @intCast(slot);
    }

    fn setConst(self: *Checker, slot: u32, n: i64) Error!void {
        try self.emit(.{ .op = .const_, .dst = idx(slot), .imm = n });
    }

    fn copyWords(self: *Checker, dst: u32, src: u32, n: u32) Error!void {
        var k: u32 = 0;
        while (k < n) : (k += 1) try self.emit(.{ .op = .copy, .dst = idx(dst + k), .a = idx(src + k) });
    }

    fn zeroWords(self: *Checker, slot: u32, n: u32) Error!void {
        var k: u32 = 0;
        while (k < n) : (k += 1) try self.setConst(slot + k, 0);
    }

    fn stringId(self: *Checker, bytes: []const u8) Error!u32 {
        const entry = try self.string_index.getOrPut(self.arena, bytes);
        if (!entry.found_existing) {
            entry.value_ptr.* = @intCast(self.strings.items.len);
            try self.strings.append(self.arena, .{ .ptr = bytes.ptr, .len = @intCast(bytes.len) });
        }
        return entry.value_ptr.*;
    }

    fn literal(self: *Checker, slot: u32, bytes: []const u8) Error!void {
        try self.emit(.{ .op = .text, .dst = idx(slot), .imm = try self.stringId(bytes) });
    }

    fn halt(self: *Checker, line: u32, reason: []const u8) Error!void {
        try self.emit(.{ .op = .halt, .line = line, .imm = try self.stringId(reason) });
    }

    /// Retain or release every text inside the value at `slot`.
    fn counted(self: *Checker, op: ir.Op, slot: u32, t: *Type) Error!void {
        if (!t.holds) return;
        switch (t.tag) {
            .text => try self.emit(.{ .op = op, .a = idx(slot) }),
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

    fn tagIs(self: *Checker, choice_slot: u32, tag: usize) Error!u32 {
        const tag_slot = try self.slots(1);
        const match = try self.slots(1);
        try self.setConst(tag_slot, @intCast(tag));
        try self.emit(.{ .op = .cmp, .sub = @backingInt(ir.Cond.eq), .dst = idx(match), .a = idx(choice_slot), .b = idx(tag_slot) });
        return match;
    }

    /// A slot group that is released at the end of the current statement.
    fn temp(self: *Checker, t: *Type) Error!Value {
        const v: Value = .{ .slot = try self.slots(t.words), .type = t };
        if (t.holds) try self.f.temps.append(self.arena, v);
        return v;
    }

    fn releaseTemps(self: *Checker, mark: usize) Error!void {
        for (self.f.temps.items[mark..]) |v| {
            try self.counted(.release, v.slot, v.type);
            try self.zeroWords(v.slot, v.type.words);
        }
    }

    fn dropTemps(self: *Checker, mark: usize) Error!void {
        try self.releaseTemps(mark);
        self.f.temps.shrinkRetainingCapacity(mark);
    }

    fn releaseLocals(self: *Checker, mark: usize) Error!void {
        var i = self.f.locals.items.len;
        while (i > mark) {
            i -= 1;
            const local = self.f.locals.items[i];
            if (!local.owned() or !local.type.holds) continue;
            try self.counted(.release, local.slot, local.type);
            try self.zeroWords(local.slot, local.type.words);
        }
    }

    // ───────────────────────── names and places ─────────────────────────

    fn find(self: *Checker, name: []const u8) ?u32 {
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

    fn addLocal(self: *Checker, name: []const u8, t: *Type, how: How, line: u32) Error!u32 {
        for (self.f.locals.items) |local| {
            if (std.mem.eql(u8, local.name, name))
                return self.d.fail(line, "`{s}` already exists here; a name may not hide another", .{name});
            if (std.ascii.eqlIgnoreCase(local.name, name))
                return self.d.fail(line, "`{s}` and `{s}` differ only by case", .{ name, local.name });
        }
        if (self.tasks.contains(name) or self.types_by_name.contains(name) or self.foreign.contains(name))
            return self.d.fail(line, "`{s}` is already the name of a task or kind", .{name});
        if (self.uses_screen and std.mem.eql(u8, name, "screen"))
            return self.d.fail(line, "`screen` is the name of a library", .{});
        if (self.uses_clock and std.mem.eql(u8, name, "clock"))
            return self.d.fail(line, "`clock` is the name of a library", .{});
        const slot = try self.slots(t.words);
        try self.f.locals.append(self.arena, .{ .name = name, .type = t, .slot = slot, .how = how });
        return @intCast(self.f.locals.items.len - 1);
    }

    fn usable(self: *Checker, i: u32, line: u32) Error!Local {
        const local = self.f.locals.items[i];
        if (local.moved != 0)
            return self.d.fail(line, "`{s}` was moved on line {d} and cannot be used any more", .{ local.name, local.moved });
        return local;
    }

    /// The storage an expression names, or null if it is not a name or a field.
    fn place(self: *Checker, e: *const ast.Expr) Error!?Place {
        switch (e.data) {
            .name => |name| {
                const i = self.find(name) orelse {
                    if (self.tasks.contains(name)) return self.d.fail(e.line, "`{s}` is a task; call it with `{s}[...]`", .{ name, name });
                    return self.d.fail(e.line, "there is nothing called `{s}` here", .{name});
                };
                const local = try self.usable(i, e.line);
                return .{ .indirect = local.how == .change_param, .slot = local.slot, .offset = 0, .type = local.type, .local = i };
            },
            .field => |f| {
                if (f.base.data == .name and self.find(f.base.data.name) == null and self.types_by_name.contains(f.base.data.name)) return null;
                var base = try self.place(f.base) orelse return null;
                const field = try self.fieldOf(base.type, f.name, e.line);
                base.offset += field.offset;
                base.type = field.type;
                return base;
            },
            .index => |x| {
                const base = try self.place(x.base) orelse return null;
                return try self.item(base, x.at, e.line);
            },
            else => return null,
        }
    }

    /// The place of one item of a row. Outside the row is a compile error when the
    /// number is fixed, and a halt when it is only known while running.
    fn item(self: *Checker, base: Place, at: *const ast.Expr, line: u32) Error!Place {
        if (base.type.tag != .row) return self.d.fail(line, "`#` needs a row, not `{s}`; lists are not built yet", .{base.type.name});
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
    fn fillRow(self: *Checker, ref: ast.TypeRef, first: *const ast.Expr) Error!Value {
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

    fn fieldOf(self: *Checker, t: *Type, name: []const u8, line: u32) Error!types.Field {
        if (t.tag == .record) {
            for (t.fields) |field| {
                if (std.mem.eql(u8, field.name, name)) return field;
            }
        }
        return self.d.fail(line, "`{s}` has no field called `{s}`", .{ t.name, name });
    }

    fn loadRaw(self: *Checker, p: Place, dst: u32) Error!void {
        if (!p.indirect) return self.copyWords(dst, p.slot + p.offset, p.type.words);
        var k: u32 = 0;
        while (k < p.type.words) : (k += 1)
            try self.emit(.{ .op = .load, .dst = idx(dst + k), .a = idx(p.slot), .imm = p.offset + k });
    }

    /// A counted copy of what is stored in a place.
    fn read(self: *Checker, p: Place) Error!Value {
        const v = try self.temp(p.type);
        try self.loadRaw(p, v.slot);
        try self.counted(.retain, v.slot, p.type);
        return v;
    }

    /// Put `v` into a place, releasing what was there. `v` is used up.
    fn store(self: *Checker, p: Place, v: Value) Error!void {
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
    fn transfer(self: *Checker, dst: u32, v: Value) Error!void {
        try self.copyWords(dst, v.slot, v.type.words);
        if (v.type.holds) try self.zeroWords(v.slot, v.type.words);
    }

    // ───────────────────────── constants and conversions ─────────────────────────

    /// The value of an expression made only of numbers, or null.
    fn constant(self: *Checker, e: *const ast.Expr) Error!?i128 {
        switch (e.data) {
            .number => |n| return n,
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
    fn bits(n: i128) i64 {
        const low: u64 = @truncate(@as(u128, @bitCast(n)));
        return @bitCast(low);
    }

    fn mismatch(self: *Checker, have: *Type, want: *Type, line: u32) Error {
        if (want.tag == .limited) return self.d.fail(line, "this is `{s}`, but `{s}` is needed; write `{s}[...]` to check and convert it", .{ have.name, want.name, want.name });
        if (want.isInt() and have.isInt()) return self.d.fail(line, "this is `{s}`, but `{s}` is needed; write `{s}[...]` to convert it", .{ have.name, want.name, want.name });
        return self.d.fail(line, "this is `{s}`, but `{s}` is needed", .{ have.name, want.name });
    }

    /// Apply the only silent step allowed: a limited kind used as its own base.
    fn fit(self: *Checker, v: Value, want: ?*Type, line: u32) Error!Value {
        const w = want orelse return v;
        if (v.type == w) return v;
        if (v.type.base == w) return .{ .slot = v.slot, .type = w };
        return self.mismatch(v.type, w, line);
    }

    /// `Kind[value]`: a checked change of integer kind.
    fn convert(self: *Checker, target: *Type, args: []const ast.Arg, line: u32) Error!Value {
        if (args.len != 1 or args[0].name != null or args[0].mode != .read)
            return self.d.fail(line, "`{s}[...]` takes one value", .{target.name});
        if (try self.constant(args[0].value)) |n| return self.number(n, target, line);
        const v = try self.value(args[0].value, null, .borrow);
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

    fn number(self: *Checker, n: i128, t: *Type, line: u32) Error!Value {
        if (!t.isInt()) return self.d.fail(line, "a number is not a `{s}`", .{t.name});
        if (n < t.low or n > t.high) return self.d.fail(line, "{d} does not fit in `{s}` ({d}..{d})", .{ n, t.name, t.low, t.high });
        const v = try self.temp(t);
        try self.setConst(v.slot, bits(n));
        return v;
    }

    // ───────────────────────── expressions ─────────────────────────

    fn value(self: *Checker, e: *const ast.Expr, want: ?*Type, use: Use) Error!Value {
        if (try self.constant(e)) |n| {
            const t = if (want) |w| (if (w.isInt()) w else &types.whole) else &types.whole;
            return self.fit(try self.number(n, t, e.line), want, e.line);
        }
        switch (e.data) {
            .number => unreachable,
            .truth => |b| {
                const v = try self.temp(&types.truth);
                try self.setConst(v.slot, @intFromBool(b));
                return self.fit(v, want, e.line);
            },
            .text => |parts| return self.fit(try self.textValue(parts, e.line), want, e.line),
            .fill => |f| return self.fit(try self.fillRow(f.kind, f.value), want, e.line),
            .name, .field, .index => {
                if (e.data == .field and std.mem.eql(u8, e.data.field.name, "size")) {
                    if (try self.place(e.data.field.base)) |base| {
                        if (base.type.tag == .row) return self.fit(try self.number(base.type.len, &types.whole, e.line), want, e.line);
                    }
                }
                if (try self.place(e)) |p| {
                    if (use == .own and p.type.holds)
                        return self.d.fail(e.line, "`{s}` holds memory and is not copied silently; write `copy` or `move`", .{p.type.name});
                    return self.fit(try self.read(p), want, e.line);
                }
                if (e.data == .index) return self.d.fail(e.line, "give the row a name before taking an item from it", .{});
                const f = e.data.field;
                if (f.base.data == .name and self.find(f.base.data.name) == null) {
                    if (self.types_by_name.get(f.base.data.name)) |t| return self.fit(try self.variant(t, f.name, &.{}, e.line), want, e.line);
                }
                // A field of a freshly made value.
                const base = try self.value(f.base, null, .borrow);
                const field = try self.fieldOf(base.type, f.name, e.line);
                const out = try self.temp(field.type);
                try self.copyWords(out.slot, base.slot + field.offset, field.type.words);
                try self.counted(.retain, out.slot, field.type);
                return self.fit(out, want, e.line);
            },
            .call => return self.fit(try self.callValue(e), want, e.line),
            .unary => |u| switch (u.op) {
                .not_ => {
                    const v = try self.value(u.value, &types.truth, .borrow);
                    const out = try self.temp(&types.truth);
                    try self.emit(.{ .op = .not_, .dst = idx(out.slot), .a = idx(v.slot) });
                    return self.fit(out, want, e.line);
                },
                .neg => {
                    const v = try self.value(u.value, if (want) |w| w.plain() else null, .borrow);
                    const t = v.type.plain();
                    if (!t.isInt() or !t.signed) return self.d.fail(e.line, "`-` needs a signed number, not `{s}`", .{v.type.name});
                    const out = try self.temp(t);
                    try self.emit(.{ .op = .neg, .dst = idx(out.slot), .a = idx(v.slot), .width = t.bits, .line = e.line });
                    return self.fit(out, want, e.line);
                },
                .copy => {
                    const p = try self.place(u.value) orelse return self.d.fail(e.line, "`copy` needs a name or a field", .{});
                    return self.fit(try self.read(p), want, e.line);
                },
                .move => return self.fit(try self.moveOut(u.value, e.line), want, e.line),
            },
            .binary => return self.fit(try self.binaryValue(e), want, e.line),
        }
    }

    fn moveOut(self: *Checker, e: *const ast.Expr, line: u32) Error!Value {
        if (self.f.promise_limit != null) return self.d.fail(line, "moving a value is not allowed in a promise", .{});
        if (e.data != .name) return self.d.fail(line, "only a whole name can be moved", .{});
        const p = (try self.place(e)).?;
        const local = self.f.locals.items[p.local];
        if (!local.owned()) return self.d.fail(line, "`{s}` is borrowed, so it cannot be moved", .{local.name});
        const out = try self.temp(local.type);
        try self.copyWords(out.slot, local.slot, local.type.words);
        if (local.type.holds) try self.zeroWords(local.slot, local.type.words);
        self.f.locals.items[p.local].moved = line;
        return out;
    }

    fn binaryValue(self: *Checker, e: *const ast.Expr) Error!Value {
        const b = e.data.binary;
        if (b.op == .and_ or b.op == .or_) {
            const out = try self.temp(&types.truth);
            const end = self.newLabel();
            const left = try self.value(b.left, &types.truth, .borrow);
            try self.copyWords(out.slot, left.slot, 1);
            if (b.op == .and_) {
                try self.jumpIfZero(out.slot, end);
            } else {
                try self.emit(.{ .op = .jnz, .a = idx(out.slot), .imm = end });
            }
            // The right side may not run, so it must not leave anything behind.
            const mark = self.f.temps.items.len;
            const right = try self.value(b.right, &types.truth, .borrow);
            try self.copyWords(out.slot, right.slot, 1);
            try self.dropTemps(mark);
            try self.label(end);
            return out;
        }

        // A bare number takes its kind from the other side, so lower that side first.
        const literal_left = try self.constant(b.left) != null;
        var left: Value = undefined;
        var right: Value = undefined;
        if (literal_left) {
            right = try self.value(b.right, null, .borrow);
            left = try self.value(b.left, right.type.plain(), .borrow);
        } else {
            left = try self.value(b.left, null, .borrow);
            right = try self.value(b.right, if (try self.constant(b.right) != null) left.type.plain() else null, .borrow);
        }

        if (left.type.tag == .limited and right.type.tag == .limited and left.type != right.type)
            return self.d.fail(e.line, "`{s}` and `{s}` are different kinds; convert one of them", .{ left.type.name, right.type.name });
        const t = left.type.plain();
        if (t != right.type.plain())
            return self.d.fail(e.line, "`{s}` and `{s}` cannot be used together; convert one of them", .{ left.type.name, right.type.name });

        const cond: ?ir.Cond = switch (b.op) {
            .eq => .eq,
            .ne => .ne,
            .lt => .lt,
            .le => .le,
            .gt => .gt,
            .ge => .ge,
            else => null,
        };
        if (cond) |c| {
            const out = try self.temp(&types.truth);
            const equality = c == .eq or c == .ne;
            if (t.tag == .text and equality) {
                try self.emit(.{ .op = .teq, .dst = idx(out.slot), .a = idx(left.slot), .b = idx(right.slot) });
                if (c == .ne) try self.emit(.{ .op = .not_, .dst = idx(out.slot), .a = idx(out.slot) });
                return out;
            }
            if (!(t.isInt() or (t.tag == .truth and equality)))
                return self.d.fail(e.line, "`{s}` values cannot be compared this way yet", .{t.name});
            try self.emit(.{ .op = .cmp, .sub = @backingInt(c), .sign = @intFromBool(t.signed), .dst = idx(out.slot), .a = idx(left.slot), .b = idx(right.slot) });
            return out;
        }

        if (!t.isInt()) return self.d.fail(e.line, "arithmetic needs numbers, not `{s}`", .{t.name});
        const op: ir.Op = switch (b.op) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            .div => .div,
            .mod => .mod,
            .wrap_add => .wadd,
            .wrap_sub => .wsub,
            .wrap_mul => .wmul,
            else => unreachable,
        };
        if (op == .div or op == .mod) {
            if (try self.constant(b.right)) |n| {
                if (n == 0) return self.d.fail(e.line, "division by zero", .{});
            }
        }
        const out = try self.temp(t);
        try self.emit(.{ .op = op, .width = t.bits, .sign = @intFromBool(t.signed), .dst = idx(out.slot), .a = idx(left.slot), .b = idx(right.slot), .line = e.line });
        return out;
    }

    fn textValue(self: *Checker, parts: []const ast.Part, line: u32) Error!Value {
        const acc = try self.temp(&types.text);
        if (parts.len == 0) {
            try self.literal(acc.slot, "");
            return acc;
        }
        for (parts, 0..) |part, i| {
            const mark = self.f.temps.items.len;
            const piece = try self.temp(&types.text);
            switch (part) {
                .bytes => |b| try self.literal(piece.slot, b),
                .value => |e| {
                    const v = try self.value(e, null, .borrow);
                    try self.format(piece.slot, v.slot, v.type, line);
                },
            }
            if (i == 0) {
                try self.transfer(acc.slot, piece);
            } else {
                try self.append(acc.slot, piece.slot);
            }
            try self.dropTemps(mark);
        }
        return acc;
    }

    /// acc = acc + piece, releasing both old texts.
    fn append(self: *Checker, acc: u32, piece: u32) Error!void {
        const joined = try self.slots(1);
        try self.emit(.{ .op = .concat, .dst = idx(joined), .a = idx(acc), .b = idx(piece) });
        try self.emit(.{ .op = .release, .a = idx(acc) });
        try self.emit(.{ .op = .release, .a = idx(piece) });
        try self.setConst(piece, 0);
        try self.copyWords(acc, joined, 1);
    }

    fn appendLiteral(self: *Checker, acc: u32, bytes: []const u8) Error!void {
        const piece = try self.slots(1);
        try self.literal(piece, bytes);
        try self.append(acc, piece);
    }

    /// Write the printed form of the value at `src` into the text slot `dst`.
    fn format(self: *Checker, dst: u32, src: u32, t: *Type, line: u32) Error!void {
        switch (t.tag) {
            .row => return self.d.fail(line, "a whole row cannot be put in a text yet; use its items", .{}),
            .int, .limited => try self.emit(.{ .op = .itos, .dst = idx(dst), .a = idx(src), .sign = @intFromBool(t.signed) }),
            .truth => {
                const no = self.newLabel();
                const end = self.newLabel();
                try self.jumpIfZero(src, no);
                try self.literal(dst, "yes");
                try self.jump(end);
                try self.label(no);
                try self.literal(dst, "no");
                try self.label(end);
            },
            .text => {
                try self.copyWords(dst, src, 1);
                try self.emit(.{ .op = .retain, .a = idx(dst) });
            },
            .record => {
                try self.literal(dst, try std.fmt.allocPrint(self.arena, "{s}[", .{t.name}));
                for (t.fields, 0..) |field, i| {
                    const lead = if (i == 0) "" else ", ";
                    try self.appendLiteral(dst, try std.fmt.allocPrint(self.arena, "{s}{s} = ", .{ lead, field.name }));
                    const piece = try self.slots(1);
                    try self.format(piece, src + field.offset, field.type, line);
                    try self.append(dst, piece);
                }
                try self.appendLiteral(dst, "]");
            },
            .choice => {
                const end = self.newLabel();
                for (t.variants, 0..) |v, i| {
                    const next = self.newLabel();
                    const match = try self.tagIs(src, i);
                    try self.jumpIfZero(match, next);
                    try self.literal(dst, v.name);
                    if (v.fields.len != 0) {
                        try self.appendLiteral(dst, "[");
                        for (v.fields, 0..) |field, k| {
                            if (k != 0) try self.appendLiteral(dst, ", ");
                            const piece = try self.slots(1);
                            try self.format(piece, src + field.offset, field.type, line);
                            try self.append(dst, piece);
                        }
                        try self.appendLiteral(dst, "]");
                    }
                    try self.jump(end);
                    try self.label(next);
                }
                try self.halt(line, "broken choice value");
                try self.label(end);
            },
        }
    }

    // ───────────────────────── calls and construction ─────────────────────────

    const Callee = union(enum) {
        task: *TaskInfo,
        convert: *Type,
        record: *Type,
        variant: struct { type: *Type, name: []const u8 },
        builtin: *const Builtin,
        foreign: *ForeignInfo,
    };

    fn callee(self: *Checker, target: *const ast.Expr) Error!Callee {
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
    fn callValue(self: *Checker, e: *const ast.Expr) Error!Value {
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

    fn libraryCall(self: *Checker, b: *const Builtin, args: []const ast.Arg, line: u32) Error!?Value {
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

    fn recordValue(self: *Checker, t: *Type, args: []const ast.Arg, line: u32) Error!Value {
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

    fn variant(self: *Checker, t: *Type, name: []const u8, args: []const ast.Arg, line: u32) Error!Value {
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

    fn rootName(e: *const ast.Expr) ?[]const u8 {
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
    fn invoke(self: *Checker, t: *TaskInfo, args: []const ast.Arg, line: u32) Error!Invocation {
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
    fn failingCall(self: *Checker, e: *const ast.Expr) Error!struct { task: *TaskInfo, call: Invocation } {
        if (e.data == .call) {
            const c = e.data.call;
            switch (try self.callee(c.target)) {
                .task => |t| if (t.errs != null) return .{ .task = t, .call = try self.invoke(t, c.args, e.line) },
                else => {},
            }
        }
        return self.d.fail(e.line, "`check` and `attempt` are for tasks that can fail", .{});
    }

    fn take(self: *Checker, t: *Type, buffer: u32) Error!Value {
        const out = try self.temp(t);
        try self.transfer(out.slot, .{ .slot = buffer, .type = t });
        return out;
    }

    // ───────────────────────── leaving a task ─────────────────────────

    fn promises(self: *Checker, result: ?Value) Error!void {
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
    fn leave(self: *Checker, status: i64) Error!void {
        try self.releaseTemps(0);
        try self.releaseLocals(0);
        try self.emit(.{ .op = .ret, .imm = status });
    }

    fn writeResult(self: *Checker, v: Value) Error!void {
        // Parameter slot 0 holds the address the caller wants the value written to.
        var k: u32 = 0;
        while (k < v.type.words) : (k += 1)
            try self.emit(.{ .op = .store, .a = 0, .imm = k, .b = idx(v.slot + k) });
        if (v.type.holds) try self.zeroWords(v.slot, v.type.words);
    }

    /// The value of `give` or `fail`: an owned local moves out without saying so.
    fn outgoing(self: *Checker, e: *const ast.Expr, want: *Type) Error!Value {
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

    fn snapshot(self: *Checker, n: usize) Error![]u32 {
        const out = try self.arena.alloc(u32, n);
        for (self.f.locals.items[0..n], out) |local, *o| o.* = local.moved;
        return out;
    }

    fn restore(self: *Checker, state: []const u32) void {
        for (self.f.locals.items[0..state.len], state) |*local, moved| local.moved = moved;
    }

    fn merge(into: []u32, from: []const u32) void {
        for (into, from[0..into.len]) |*a, b| {
            if (a.* == 0) a.* = b;
        }
    }

    /// A new scope. Returns whether control can never pass its end.
    fn scope(self: *Checker, body: []const ast.Stmt) Error!bool {
        const mark = self.f.locals.items.len;
        const left = try self.sequence(body);
        if (!left) try self.releaseLocals(mark);
        self.f.locals.shrinkRetainingCapacity(mark);
        return left;
    }

    fn sequence(self: *Checker, body: []const ast.Stmt) Error!bool {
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
    fn condition(self: *Checker, e: *const ast.Expr) Error!u32 {
        const mark = self.f.temps.items.len;
        const v = try self.value(e, &types.truth, .borrow);
        const flag = try self.slots(1);
        try self.copyWords(flag, v.slot, 1);
        try self.dropTemps(mark);
        return flag;
    }

    fn statement(self: *Checker, s: ast.Stmt) Error!bool {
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

    fn openLoop(self: *Checker, stop_label: i64, skip_label: i64) Error!Loop {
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

    fn checkLoopMoves(self: *Checker, entry: []const u32, state: []const u32, line: u32) Error!void {
        for (entry, state, 0..) |before, after, i| {
            if (before == 0 and after != 0)
                return self.d.fail(after, "`{s}` is moved inside the loop on line {d}, so the next round would use it again", .{ self.f.locals.items[i].name, line });
        }
    }

    fn loopBody(self: *Checker, loop: *Loop, body: []const ast.Stmt, line: u32) Error!bool {
        try self.f.loops.append(self.arena, loop);
        defer _ = self.f.loops.pop();
        const left = try self.scope(body);
        if (!left) try self.checkLoopMoves(loop.entry, try self.snapshot(loop.entry.len), line);
        return left;
    }

    fn eachStatement(self: *Checker, name: []const u8, from: *const ast.Expr, to: *const ast.Expr, inclusive: bool, body: []const ast.Stmt, line: u32) Error!void {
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

    fn chooseStatement(self: *Checker, subject: *const ast.Expr, arms: []const ast.ChooseArm, otherwise: ?[]const ast.Stmt, line: u32) Error!bool {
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

    fn attemptStatement(self: *Checker, a: anytype, line: u32) Error!bool {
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

    fn bindStatement(self: *Checker, is_check: bool, source: *const ast.Expr, dest: ?ast.Dest, line: u32) Error!void {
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
                .builtin => |b| if (b.gives == null) {
                    if (dest != null) return self.d.fail(line, "`{s}.{s}` gives nothing back", .{ b.library, b.name });
                    _ = try self.libraryCall(b, c.args, line);
                    return;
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
    fn assignable(self: *Checker, e: *const ast.Expr, line: u32) Error!Place {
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

    // ───────────────────────── whole program ─────────────────────────

    fn finish(self: *Checker) Error!ir.Func {
        const f = self.f;
        const result = if (self.optimise)
            try optimize.run(self.arena, f.code.items, f.nslots, f.nparams, f.nlabels)
        else
            try optimize.plain(self.arena, f.code.items, f.nslots);
        return .{
            .code = result.code.ptr,
            .ncode = @intCast(result.code.len),
            .nslots = f.nslots,
            .nparams = f.nparams,
            .nlabels = f.nlabels,
            .regs = result.regs.ptr,
            .zero = result.zero.ptr,
            .nzero = @intCast(result.zero.len),
        };
    }

    fn task(self: *Checker, info: *TaskInfo) Error!ir.Func {
        var function: Function = .{ .task = info };
        self.f = &function;
        const node = info.node;

        _ = try self.slots(1); // where to write the result
        // Parameter words arrive in the first slots, in order.
        for (info.params) |p| {
            const how: How = switch (p.mode) {
                .read => .read_param,
                .take => .take_param,
                .change => .change_param,
            };
            const before = self.f.nslots;
            const i = try self.addLocal(p.name, p.type, how, node.line);
            if (how == .change_param) {
                // Only the address arrives, so give back the unused slots.
                self.f.nslots = before + 1;
                self.f.locals.items[i].slot = before;
            }
        }
        self.f.nparams = self.f.nslots;

        for (node.needs) |need| {
            const ok = self.newLabel();
            const flag = try self.condition(need);
            try self.emit(.{ .op = .jnz, .a = idx(flag), .imm = ok });
            try self.halt(need.line, "a need was not met");
            try self.label(ok);
        }
        if (!try self.sequence(node.body)) {
            if (info.gives != null) return self.d.fail(node.end_line, "not every path through `{s}` gives a value", .{node.name});
            try self.promises(null);
            try self.leave(0);
        }
        return self.finish();
    }

    /// The code that runs first: call `main`, report a failure, check for leaks.
    fn start(self: *Checker, main_task: *TaskInfo, check_leaks: bool) Error!ir.Func {
        var function: Function = .{};
        self.f = &function;
        const r = try self.invoke(main_task, &.{}, main_task.node.line);
        if (main_task.errs) |errs| {
            const ok = self.newLabel();
            try self.jumpIfZero(r.status, ok);
            const message = try self.slots(1);
            try self.literal(message, "failed: ");
            const why = try self.slots(1);
            try self.format(why, r.buffer, errs, main_task.node.line);
            try self.append(message, why);
            try self.emit(.{ .op = .say_err, .a = idx(message) });
            try self.emit(.{ .op = .exit, .imm = 1 });
            try self.label(ok);
        }
        if (check_leaks) try self.emit(.{ .op = .leak_check });
        try self.emit(.{ .op = .exit, .imm = 0 });
        return self.finish();
    }

    pub fn run(self: *Checker, program: ast.Program, file_name: []const u8, check_leaks: bool) Error!ir.Program {
        try self.declare(program);
        const main_task = self.tasks.get("main");
        if (main_task) |m| {
            if (m.params.len != 0 or m.gives != null)
                return self.d.fail(m.node.line, "`main` takes nothing and gives nothing; write `task main` or `task main else Kind`", .{});
        } else if (!self.library) return self.d.fail(1, "a program needs a `task main`", .{});

        const count = program.tasks.len + @intFromBool(!self.library);
        const funcs = try self.arena.alloc(ir.Func, count);
        for (program.tasks, funcs[0..program.tasks.len]) |node, *out| out.* = try self.task(self.tasks.get(node.name).?);
        if (!self.library) funcs[program.tasks.len] = try self.start(main_task.?, check_leaks);
        const public: []const ir.Export = if (self.library) try self.exports(program) else &.{};

        return .{
            .funcs = funcs.ptr,
            .nfuncs = @intCast(funcs.len),
            .start_func = if (self.library) 0 else @intCast(program.tasks.len),
            .strings = self.strings.items.ptr,
            .nstrings = @intCast(self.strings.items.len),
            .file_name = .{ .ptr = file_name.ptr, .len = @intCast(file_name.len) },
            .library = @intFromBool(self.library),
            .exports = public.ptr,
            .nexports = @intCast(public.len),
            .imports = self.imports.items.ptr,
            .nimports = @intCast(self.imports.items.len),
        };
    }
};

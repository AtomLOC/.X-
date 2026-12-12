//! Kinds: how records, choices and rows are declared and sized.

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

// ───────────────────────── declarations ─────────────────────────

pub fn declareGlobal(self: *Checker, name: []const u8, line: u32) Error!void {
    const folded = try std.ascii.allocLowerString(self.arena, name);
    if (self.globals_folded.get(folded)) |other| {
        if (std.mem.eql(u8, other, name)) return self.d.fail(line, "`{s}` is declared twice", .{name});
        return self.d.fail(line, "`{s}` and `{s}` differ only by case", .{ name, other });
    }
    try self.globals_folded.put(self.arena, folded, name);
}

pub fn lookupType(self: *Checker, ref: ast.TypeRef) Error!*Type {
    if (ref.row) |row| return self.rowType(try self.lookupType(row.elem), row.len, ref.line);
    if (ref.maybe) |inner| return self.maybeType(try self.lookupType(inner.*), ref.line);
    if (ref.list) |inner| return self.listType(try self.lookupType(inner.*), ref.line);
    if (ref.table) |t| return self.tableType(try self.lookupType(t.key), try self.lookupType(t.value), ref.line);
    return self.types_by_name.get(ref.name) orelse
        self.d.fail(ref.line, "there is no kind called `{s}`", .{ref.name});
}

/// There is one type for each length and item kind, so rows compare by pointer.
pub fn rowType(self: *Checker, elem: *Type, len: u64, line: u32) Error!*Type {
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

/// One kind for each item kind, so lists compare by pointer. A list is one word
/// whatever it holds, so a record may hold a list of itself.
pub fn listType(self: *Checker, elem: *Type, line: u32) Error!*Type {
    for (self.lists.items) |t| {
        if (t.tag == .list and t.elem == elem) return t;
    }
    const t = try self.arena.create(Type);
    t.* = .{
        .tag = .list,
        .name = try std.fmt.allocPrint(self.arena, "list of {s}", .{elem.name}),
        .line = line,
        .elem = elem,
        .holds = true,
        .deep = true,
    };
    try self.lists.append(self.arena, t);
    return t;
}

pub fn tableType(self: *Checker, key: *Type, value: *Type, line: u32) Error!*Type {
    if (!(key.isInt() or key.tag == .text))
        return self.d.fail(line, "a table key is a number or a text, not `{s}`", .{key.name});
    for (self.lists.items) |t| {
        if (t.tag == .table and t.key == key and t.entry.?.fields[1].type == value) return t;
    }
    const entry = try self.arena.create(Type);
    const fields = try self.arena.alloc(types.Field, 2);
    fields[0] = .{ .name = "key", .type = key, .offset = 0 };
    fields[1] = .{ .name = "value", .type = value, .offset = 0 };
    entry.* = .{
        .tag = .record,
        .name = try std.fmt.allocPrint(self.arena, "entry of {s} to {s}", .{ key.name, value.name }),
        .line = line,
        .fields = fields,
        .layout = .waiting,
    };
    const t = try self.arena.create(Type);
    t.* = .{
        .tag = .table,
        .name = try std.fmt.allocPrint(self.arena, "table of {s} to {s}", .{ key.name, value.name }),
        .line = line,
        .key = key,
        .entry = entry,
        .holds = true,
        .deep = true,
    };
    try self.lists.append(self.arena, t);
    if (self.laid_out) {
        try self.layout(entry, 0);
    } else try self.entries.append(self.arena, entry);
    return t;
}

pub fn declare(self: *Checker, program: ast.Program) Error!void {
    for (types.builtins) |t| {
        try self.declareGlobal(t.name, 0);
        try self.types_by_name.put(self.arena, t.name, t);
    }
    for (program.uses) |module| try self.used.put(self.arena, module, {});

    // Fixed values first, so limits can be written with them.
    for (program.consts) |k| {
        try self.declareGlobal(k.name, k.line);
        const t: ?*Type = if (k.type) |ref| try self.lookupType(ref) else null;
        var value: *const ast.Expr = k.value;
        if (try self.constant(k.value)) |n| {
            const made = try self.arena.create(ast.Expr);
            if (n < 0) {
                const positive = try self.arena.create(ast.Expr);
                positive.* = .{ .line = k.line, .data = .{ .number = @intCast(-n) } };
                made.* = .{ .line = k.line, .data = .{ .unary = .{ .op = .neg, .value = positive } } };
            } else made.* = .{ .line = k.line, .data = .{ .number = @intCast(n) } };
            value = made;
            if (t) |want| {
                if (want.isInt()) {
                    if (n < want.low or n > want.high) return self.d.fail(k.line, "{d} does not fit in `{s}`", .{ n, want.name });
                } else if (want.tag != .real) return self.d.fail(k.line, "a number is not a `{s}`", .{want.name});
            }
        } else {
            const ok = switch (k.value.data) {
                .real => t == null or t.?.tag == .real,
                .truth => t == null or t.? == &types.truth,
                .text => |parts| (t == null or t.? == &types.text) and for (parts) |part| {
                    if (part != .bytes) break false;
                } else true,
                .unary => |u| u.op == .neg and u.value.data == .real and (t == null or t.?.tag == .real),
                else => false,
            };
            if (!ok) return self.d.fail(k.line, "`{s}` must be a number, a text without braces, `yes` or `no`, of the kind it states", .{k.name});
        }
        try self.consts.put(self.arena, k.name, .{ .value = value, .type = t });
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
    for (self.maybes.items) |t| try self.layout(t, 0);
    for (self.entries.items) |t| try self.layout(t, 0);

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
                .read => t.tag == .int or t.tag == .real or t.tag == .truth or t.tag == .text,
                .change => t.tag == .int or plain64(t),
                .take => false,
            };
            if (!ok) return self.d.fail(node.line, "`{s}` cannot be given to another language: a plain number, `truth` or `text` is read, and `change` takes a number or a record or row of `whole` and `natural`", .{p.name});
            out.* = .{ .mode = p.mode, .name = p.name, .type = t };
        }
        const gives = if (node.gives) |g| try self.lookupType(g) else null;
        if (gives) |g| {
            if (!(g.tag == .int or g.tag == .real or g.tag == .truth or g.tag == .text))
                return self.d.fail(node.line, "a foreign task gives back a plain number, `truth` or `text`", .{});
        }
        info.* = .{ .node = node, .params = params, .gives = gives };
        try self.foreign.put(self.arena, node.name, info);
    }
}

pub fn declareFields(self: *Checker, fields: []const ast.Field) Error![]types.Field {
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
pub fn layout(self: *Checker, t: *Type, depth: u32) Error!void {
    if (t.layout == .done) return;
    if (t.layout == .working) return self.d.fail(t.line, "`{s}` contains itself, so it has no size", .{t.name});
    if (depth > 64) return self.d.fail(t.line, "`{s}` is nested too deeply", .{t.name});
    t.layout = .working;
    var holds = false;
    var deep = false;
    if (t.tag == .row) {
        const elem = t.elem.?;
        try self.layout(elem, depth + 1);
        const words = @as(u64, elem.words) * t.len;
        if (words > max_value_words) return self.d.fail(t.line, "`{s}` is too large", .{t.name});
        t.words = @intCast(words);
        holds = elem.holds;
        deep = elem.deep;
    } else if (t.tag == .record) {
        var words: u32 = 0;
        for (t.fields) |*field| {
            try self.layout(field.type, depth + 1);
            field.offset = words;
            words += field.type.words;
            holds = holds or field.type.holds;
            deep = deep or field.type.deep;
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
                deep = deep or field.type.deep;
                if (words > max_value_words) return self.d.fail(t.line, "`{s}` is too large", .{t.name});
            }
            widest = @max(widest, words);
        }
        t.words = widest;
    }
    t.holds = holds;
    t.deep = deep;
    t.layout = .done;
}


/// `maybe K` is a choice of `none` or `some[value]` that the compiler declares itself.
pub fn maybeType(self: *Checker, elem: *Type, line: u32) Error!*Type {
    for (self.maybes.items) |t| {
        if (t.some == elem) return t;
    }
    const t = try self.arena.create(Type);
    const variants = try self.arena.alloc(types.Variant, 2);
    const fields = try self.arena.alloc(types.Field, 1);
    fields[0] = .{ .name = "value", .type = elem, .offset = 0 };
    variants[0] = .{ .name = "none", .fields = &.{} };
    variants[1] = .{ .name = "some", .fields = fields };
    t.* = .{
        .tag = .choice,
        .name = try std.fmt.allocPrint(self.arena, "maybe {s}", .{elem.name}),
        .line = line,
        .some = elem,
        .variants = variants,
        .layout = .waiting,
    };
    try self.maybes.append(self.arena, t);
    if (self.laid_out) try self.layout(t, 0);
    return t;
}

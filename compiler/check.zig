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
const inliner = @import("inline.zig");
const nonneg_file = @import("check/nonneg.zig");

const Error = diag.Error;
const Type = types.Type;

pub const max_value_words = 4096;
pub const max_frame_slots = 200_000;

pub const ParamInfo = struct { mode: ast.Mode, name: []const u8, type: *Type };

pub const TaskInfo = struct {
    index: u32,
    /// The file it is written in.
    module: []const u8 = "",
    node: ast.Task,
    params: []ParamInfo,
    gives: ?*Type,
    errs: ?*Type,
    /// Left open with `with`: this one is never built, only copies with the kinds filled in.
    generic: bool = false,
    /// What the open names stand for in a copy.
    bound: []const Binding = &.{},
};

pub const Binding = struct { name: []const u8, type: *Type };

/// A skill and where it was written.
pub const SkillInfo = struct { node: ast.Skill, module: []const u8 };

/// A task declared in a `foreign` block.
pub const ForeignInfo = struct {
    node: ast.Foreign,
    params: []ParamInfo,
    gives: ?*Type,
    /// Its place in the import list, once something calls it.
    import: ?u32 = null,
};

pub const How = enum { fixed, flex, read_param, take_param, change_param };

pub const Local = struct {
    name: []const u8,
    type: *Type,
    slot: u32,
    how: How,
    /// Line it was moved on, or 0 while it is still usable.
    moved: u32 = 0,
    /// A counter of `each i in 0 upto xs.size` whose body cannot change `xs`: the local of
    /// that list, so `xs#i` needs no check.
    below: ?u32 = null,
    /// A counter of `each i in 0 upto 400` never reaches this number, so a division by a
    /// constant can use a shorter multiplication.
    limit: ?i64 = null,

    pub fn owned(self: Local) bool {
        return self.how == .fixed or self.how == .flex or self.how == .take_param;
    }
};

/// Where a named value or one of its fields is stored.
pub const Place = struct {
    /// When true, `slot` holds the address of the value instead of the value.
    indirect: bool,
    slot: u32,
    offset: u32,
    type: *Type,
    local: u32,
};

pub const Value = struct { slot: u32, type: *Type };

/// Whether an expression result is only looked at, or becomes someone's own.
pub const Use = enum { borrow, own };

pub const Loop = struct {
    temps_mark: usize,
    stop_label: i64,
    skip_label: i64,
    locals_mark: usize,
    entry: []const u32,
    exit: []u32,
    stopped: bool = false,
};

/// A task a library provides. The backend does the work of each one.
pub const Builtin = struct { library: []const u8, name: []const u8, op: ir.Op, takes: ?*Type = null, gives: ?*Type = null };

pub const builtins = [_]Builtin{
    .{ .library = "screen", .name = "say", .op = .say, .takes = &types.text },
    .{ .library = "screen", .name = "write", .op = .write, .takes = &types.text },
    .{ .library = "screen", .name = "clear", .op = .clear },
    .{ .library = "screen", .name = "home", .op = .home },
    .{ .library = "screen", .name = "key", .op = .key, .gives = &types.text },
    .{ .library = "clock", .name = "millis", .op = .millis, .gives = &types.whole },
    .{ .library = "clock", .name = "wait", .op = .wait, .takes = &types.whole },
};

pub const Function = struct {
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
    /// Locals whose list or table is being looked into, so must not change yet.
    locks: std.ArrayList(u32) = .empty,
    /// Names of the task's own values that are never below zero; see check/nonneg.zig.
    nonneg: nonneg_file.Set = .empty,
};

pub const Constant = struct { value: *const ast.Expr, type: ?*Type };

pub const Checker = struct {
    arena: std.mem.Allocator,
    consts: std.StringHashMapUnmanaged(Constant) = .empty,
    /// What the file being checked names with `use`.
    used: *std.StringHashMapUnmanaged(void) = undefined,
    /// The file being checked; empty for the one being built.
    module: []const u8 = "",
    uses_of: std.StringHashMapUnmanaged(*std.StringHashMapUnmanaged(void)) = .empty,
    /// Every task, in the order their numbers were given out.
    all_tasks: std.ArrayList(*TaskInfo) = .empty,
    /// Every function of the program, by number.
    funcs: std.ArrayList(ir.Func) = .empty,
    skills: std.StringHashMapUnmanaged(SkillInfo) = .empty,
    /// The skills each record says it has, as `record skill`.
    records_with: std.StringHashMapUnmanaged(void) = .empty,
    /// What the open names mean in the generic task being built.
    bound: []const Binding = &.{},
    copies: std.StringHashMapUnmanaged(*TaskInfo) = .empty,
    /// The other files read, and every `public` name in them.
    modules: std.StringHashMapUnmanaged(void) = .empty,
    public_names: std.StringHashMapUnmanaged(void) = .empty,
    /// The `maybe` kinds made so far.
    maybes: std.ArrayList(*Type) = .empty,
    d: *diag.Diag,
    types_by_name: std.StringHashMapUnmanaged(*Type) = .empty,
    tasks: std.StringHashMapUnmanaged(*TaskInfo) = .empty,
    globals_folded: std.StringHashMapUnmanaged([]const u8) = .empty,
    strings: std.ArrayList(ir.Str) = .empty,
    string_index: std.StringHashMapUnmanaged(u32) = .empty,
    rows: std.ArrayList(*Type) = .empty,
    /// The list and table kinds made so far, and the entry records of tables.
    lists: std.ArrayList(*Type) = .empty,
    entries: std.ArrayList(*Type) = .empty,
    /// The small tasks written for lists and tables, and where their numbers start.
    helpers: std.StringHashMapUnmanaged(u32) = .empty,
    laid_out: bool = false,
    optimise: bool = true,
    library: bool = false,
    foreign: std.StringHashMapUnmanaged(*ForeignInfo) = .empty,
    imports: std.ArrayList(ir.Import) = .empty,
    f: *Function = undefined,

    // ───────── check/declare.zig ─────────
    const declare_file = @import("check/declare.zig");
    pub const declareGlobal = declare_file.declareGlobal;
    pub const lookupType = declare_file.lookupType;
    pub const rowType = declare_file.rowType;
    pub const maybeType = declare_file.maybeType;
    pub const declare = declare_file.declare;
    pub const declareFields = declare_file.declareFields;
    pub const layout = declare_file.layout;

    pub const enterModule = declare_file.enterModule;
    pub const global = declare_file.global;
    pub const typeNamed = declare_file.typeNamed;
    pub const member = declare_file.member;
    pub const listType = declare_file.listType;
    pub const tableType = declare_file.tableType;

    // ───────── check/generic.zig ─────────
    const generic_file = @import("check/generic.zig");
    pub const concrete = generic_file.concrete;
    pub const checkSkills = generic_file.checkSkills;

    // ───────── check/containers.zig ─────────
    const containers_file = @import("check/containers.zig");
    pub const ownContainer = containers_file.ownContainer;
    pub const listItem = containers_file.listItem;
    pub const tableItem = containers_file.tableItem;
    pub const listSize = containers_file.listSize;
    pub const tableSize = containers_file.tableSize;
    pub const itemsOf = containers_file.itemsOf;
    pub const wordOf = containers_file.wordOf;
    pub const knownMethod = containers_file.knownMethod;
    pub const methodArgs = containers_file.methodArgs;
    pub const changingMethod = containers_file.changingMethod;
    pub const lookingMethod = containers_file.lookingMethod;
    pub const literalList = containers_file.literalList;

    // ───────── check/foreign.zig ─────────
    const foreign_file = @import("check/foreign.zig");
    pub const plain64 = foreign_file.plain64;
    pub const reference = foreign_file.reference;
    pub const noSharing = foreign_file.noSharing;
    pub const stillThere = foreign_file.stillThere;
    pub const extended = foreign_file.extended;
    pub const callForeign = foreign_file.callForeign;
    pub const crossing = foreign_file.crossing;
    pub const exports = foreign_file.exports;

    // ───────── check/emit.zig ─────────
    const emit_file = @import("check/emit.zig");
    pub const emit = emit_file.emit;
    pub const slots = emit_file.slots;
    pub const newLabel = emit_file.newLabel;
    pub const label = emit_file.label;
    pub const jump = emit_file.jump;
    pub const jumpIfZero = emit_file.jumpIfZero;
    pub const idx = emit_file.idx;
    pub const setConst = emit_file.setConst;
    pub const copyWords = emit_file.copyWords;
    pub const zeroWords = emit_file.zeroWords;
    pub const stringId = emit_file.stringId;
    pub const literal = emit_file.literal;
    pub const halt = emit_file.halt;
    pub const counted = emit_file.counted;
    pub const tagIs = emit_file.tagIs;
    pub const temp = emit_file.temp;
    pub const releaseTemps = emit_file.releaseTemps;
    pub const dropTemps = emit_file.dropTemps;
    pub const releaseLocals = emit_file.releaseLocals;

    // ───────── check/places.zig ─────────
    const places_file = @import("check/places.zig");
    pub const find = places_file.find;
    pub const lock = places_file.lock;
    pub const unlocked = places_file.unlocked;
    pub const borrowPlace = places_file.borrowPlace;
    pub const addLocal = places_file.addLocal;
    pub const usable = places_file.usable;
    pub const place = places_file.place;
    pub const item = places_file.item;
    pub const fillRow = places_file.fillRow;
    pub const fieldOf = places_file.fieldOf;
    pub const loadRaw = places_file.loadRaw;
    pub const read = places_file.read;
    pub const store = places_file.store;
    pub const transfer = places_file.transfer;
    pub const constant = places_file.constant;
    pub const bits = places_file.bits;
    pub const mismatch = places_file.mismatch;
    pub const fit = places_file.fit;
    pub const convert = places_file.convert;
    pub const number = places_file.number;

    // ───────── check/expr.zig ─────────
    pub const isLiteral = expr_file.isLiteral;
    pub const hasReal = expr_file.hasReal;
    const library_file = @import("check/library.zig");
    pub const libraryTask = library_file.libraryTask;
    pub const callLib = library_file.callLib;
    pub const textPart = library_file.textPart;

    const expr_file = @import("check/expr.zig");
    pub const part = expr_file.part;
    pub const textSize = expr_file.textSize;
    pub const letterAt = expr_file.letterAt;
    pub const someArgument = expr_file.someArgument;
    pub const value = expr_file.value;
    pub const moveOut = expr_file.moveOut;
    pub const binaryValue = expr_file.binaryValue;
    pub const textValue = expr_file.textValue;
    pub const append = expr_file.append;
    pub const appendLiteral = expr_file.appendLiteral;
    pub const format = expr_file.format;

    // ───────── check/calls.zig ─────────
    const calls_file = @import("check/calls.zig");
    pub const callee = calls_file.callee;
    pub const callValue = calls_file.callValue;
    pub const recordValue = calls_file.recordValue;
    pub const variant = calls_file.variant;
    pub const rootName = calls_file.rootName;
    pub const staticType = calls_file.staticType;
    pub const methodValue = calls_file.methodValue;
    pub const invoke = calls_file.invoke;
    pub const failingCall = calls_file.failingCall;
    pub const take = calls_file.take;

    // ───────── check/stmt.zig ─────────
    const stmt_file = @import("check/stmt.zig");
    pub const attemptMaybe = stmt_file.attemptMaybe;
    pub const eachItem = stmt_file.eachItem;
    pub const promises = stmt_file.promises;
    pub const leave = stmt_file.leave;
    pub const writeResult = stmt_file.writeResult;
    pub const outgoing = stmt_file.outgoing;
    pub const snapshot = stmt_file.snapshot;
    pub const restore = stmt_file.restore;
    pub const merge = stmt_file.merge;
    pub const scope = stmt_file.scope;
    pub const sequence = stmt_file.sequence;
    pub const condition = stmt_file.condition;
    pub const jumpUnless = stmt_file.jumpUnless;
    pub const statement = stmt_file.statement;
    pub const openLoop = stmt_file.openLoop;
    pub const checkLoopMoves = stmt_file.checkLoopMoves;
    pub const loopBody = stmt_file.loopBody;
    pub const eachStatement = stmt_file.eachStatement;
    pub const chooseStatement = stmt_file.chooseStatement;
    pub const attemptStatement = stmt_file.attemptStatement;
    pub const bindStatement = stmt_file.bindStatement;
    pub const assignable = stmt_file.assignable;

    // ───────────────────────── whole program ─────────────────────────

    pub fn finish(self: *Checker) Error!ir.Func {
        const f = self.f;
        // As written. The optimiser runs once every task is there to be seen.
        const result = try optimize.plain(self.arena, f.code.items, f.nslots);
        return .{
            .code = result.code.ptr,
            .ncode = @intCast(result.code.len),
            .nslots = f.nslots,
            .nparams = f.nparams,
            .nlabels = f.nlabels,
            .regs = result.regs.ptr,
            .zero = result.zero.ptr,
            .nzero = @intCast(result.zero.len),
            .nframe = result.nframe,
        };
    }

    fn optimiseAll(self: *Checker, funcs: []ir.Func) Error!void {
        try inliner.apply(self.arena, funcs);
        for (funcs) |*f| {
            const result = try optimize.run(self.arena, @constCast(f.code[0..f.ncode]), f.nslots, f.nparams, f.nlabels);
            f.code = result.code.ptr;
            f.ncode = @intCast(result.code.len);
            f.regs = result.regs.ptr;
            f.zero = result.zero.ptr;
            f.nzero = @intCast(result.zero.len);
            f.nframe = result.nframe;
        }
    }

    fn task(self: *Checker, info: *TaskInfo) Error!ir.Func {
        var function: Function = .{ .task = info };
        self.f = &function;
        const node = info.node;
        self.enterModule(info.module);
        self.bound = info.bound;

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
        self.f.nonneg = try nonneg_file.analyse(self.arena, node.params, node.body);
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
        self.enterModule("");
        self.bound = &.{};
        const r = try self.invoke(.{ .info = main_task, .args = &.{} }, main_task.node.line);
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

    /// `files` are the programs read, the ones others use first and the one being
    /// built last. `names` are their file names, the one being built first.
    pub fn run(self: *Checker, files: []const ast.Program, names: []const []const u8, check_leaks: bool) Error!ir.Program {
        const program = files[files.len - 1];
        const file_name = names[0];
        // Fixed values are worked out before any task, in a place of their own.
        var outside: Function = .{};
        self.f = &outside;
        try self.declare(files);
        self.enterModule("");
        const main_task = self.tasks.get("main");
        if (main_task) |m| {
            if (m.params.len != 0 or m.gives != null or m.generic)
                return self.d.fail(m.node.line, "`main` takes nothing and gives nothing; write `task main` or `task main else Kind`", .{});
        } else if (!self.library) return self.d.fail(1, "a program needs a `task main`", .{});

        // The code that runs first takes the next number. Copies of generic tasks
        // and the helpers of lists and tables are numbered as they are wanted.
        const start_index: u32 = @intCast(self.funcs.items.len);
        if (!self.library) {
            try self.funcs.append(self.arena, undefined);
            const made = try self.start(main_task.?, check_leaks);
            self.funcs.items[start_index] = made;
        }
        var next: usize = 0;
        while (next < self.all_tasks.items.len) : (next += 1) {
            const info = self.all_tasks.items[next];
            const made = self.task(info) catch |err| {
                if (err == error.Compile and info.bound.len != 0) {
                    for (info.bound) |b|
                        self.d.message = try std.fmt.allocPrint(self.arena, "{s} (where `{s}` is `{s}`)", .{ self.d.message, b.name, b.type.name });
                }
                return err;
            };
            self.funcs.items[info.index] = made;
        }
        self.enterModule("");
        self.bound = &.{};
        const public: []const ir.Export = if (self.library) try self.exports(program) else &.{};
        const funcs = self.funcs.items;
        if (self.optimise) try self.optimiseAll(funcs);

        return .{
            .funcs = funcs.ptr,
            .nfuncs = @intCast(funcs.len),
            .start_func = if (self.library) 0 else start_index,
            .strings = self.strings.items.ptr,
            .nstrings = @intCast(self.strings.items.len),
            .file_name = .{ .ptr = file_name.ptr, .len = @intCast(file_name.len) },
            .library = @intFromBool(self.library),
            .exports = public.ptr,
            .nexports = @intCast(public.len),
            .imports = self.imports.items.ptr,
            .nimports = @intCast(self.imports.items.len),
            .files = blk: {
                const out = try self.arena.alloc(ir.Str, names.len);
                for (names, out) |n, *o| o.* = .{ .ptr = n.ptr, .len = @intCast(n.len) };
                break :blk out.ptr;
            },
            .nfiles = @intCast(names.len),
        };
    }
};

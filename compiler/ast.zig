//! The parsed program.

/// A kind as written: a name, or `row[len] of elem`.
pub const TypeRef = struct { name: []const u8, line: u32, row: ?*const Row = null, maybe: ?*const TypeRef = null, list: ?*const TypeRef = null, table: ?*const Table = null };

pub const Table = struct { key: TypeRef, value: TypeRef };

pub const Row = struct { len: u64, elem: TypeRef };

pub const BinOp = enum { add, sub, mul, div, mod, wrap_add, wrap_sub, wrap_mul, eq, ne, lt, le, gt, ge, and_, or_ };
pub const UnOp = enum { neg, not_, copy, move };

pub const Mode = enum { read, change, take };

pub const Arg = struct {
    name: ?[]const u8,
    mode: Mode,
    value: *Expr,
};

/// A piece of a text literal: plain bytes or a value in braces.
pub const Part = union(enum) {
    bytes: []const u8,
    value: *Expr,
};

pub const Expr = struct {
    /// Levels of expression below and including this one.
    height: u32 = 1,
    line: u32,
    data: union(enum) {
        number: u64,
        real: f64,
        /// The empty `maybe`.
        none,
        /// `{a, b}`
        list: []const *Expr,
        truth: bool,
        text: []const Part,
        name: []const u8,
        field: struct { base: *Expr, name: []const u8 },
        /// `base#at`
        index: struct { base: *Expr, at: *Expr },
        /// `row[n] of K[value]`: a row with every item set to `value`.
        fill: struct { kind: TypeRef, value: *Expr },
        call: struct { target: *Expr, args: []const Arg },
        unary: struct { op: UnOp, value: *Expr },
        binary: struct { op: BinOp, left: *Expr, right: *Expr },
    },
};

pub const Decl = enum { new, flex, assign };

pub const Dest = struct {
    decl: Decl,
    target: *Expr,
    type: ?TypeRef,
};

pub const WhenArm = struct { condition: *Expr, body: []const Stmt, line: u32 };

pub const ChooseArm = struct {
    variant: []const u8,
    binds: []const []const u8,
    body: []const Stmt,
    line: u32,
};

pub const Stmt = struct {
    line: u32,
    data: union(enum) {
        bind: struct { check: bool, source: *Expr, dest: ?Dest },
        need: *Expr,
        when: struct { arms: []const WhenArm, otherwise: ?[]const Stmt },
        each: struct { name: []const u8, from: *Expr, inclusive: bool, to: *Expr, body: []const Stmt },
        /// `each name in source`: over a row, list or table.
        each_in: struct { name: []const u8, source: *Expr, body: []const Stmt },
        during: struct { condition: *Expr, body: []const Stmt },
        forever: []const Stmt,
        choose: struct { subject: *Expr, arms: []const ChooseArm, otherwise: ?[]const Stmt },
        attempt: struct {
            source: *Expr,
            flex: bool,
            name: ?[]const u8,
            ok: []const Stmt,
            why: ?[]const u8,
            failed: []const Stmt,
        },
        give: ?*Expr,
        fail: *Expr,
        /// `raw` ... `/raw`: the only place foreign tasks may be called.
        raw: []const Stmt,
        stop,
        skip,
    },
};

pub const Param = struct { mode: Mode, name: []const u8, type: TypeRef };

pub const Task = struct {
    public: bool = false,
    name: []const u8,
    line: u32,
    params: []const Param,
    gives: ?TypeRef,
    errs: ?TypeRef,
    needs: []const *Expr,
    promises: []const *Expr,
    /// `with T that orders`: the kinds left open.
    generics: []const Generic = &.{},
    body: []const Stmt,
    end_line: u32,
};

pub const Generic = struct { name: []const u8, skill: []const u8, line: u32 };

/// Tasks a record promises to have. The tasks here have no bodies.
pub const Skill = struct { public: bool = false, name: []const u8, line: u32, tasks: []const Task };

pub const Field = struct { name: []const u8, type: TypeRef };

pub const Record = struct { public: bool = false, name: []const u8, line: u32, fields: []const Field, tasks: []const Task = &.{}, has: []const Generic = &.{} };

pub const Variant = struct { name: []const u8, line: u32, fields: []const Field };

pub const Choice = struct { public: bool = false, name: []const u8, line: u32, variants: []const Variant };

pub const Kind = struct { public: bool = false, name: []const u8, line: u32, base: TypeRef = undefined, low: *Expr = undefined, high: *Expr = undefined, shape: ?*const Task = null };

/// A task that lives in another library. It has no body.
pub const Foreign = struct {
    library: []const u8,
    name: []const u8,
    line: u32,
    params: []const Param,
    gives: ?TypeRef,
};

/// `use name`: a library, or the file `name.xminus`.
pub const Use = struct { name: []const u8, line: u32 };

/// `100 -> new limit` at the top of a file.
pub const Const = struct { public: bool = false, name: []const u8, line: u32, value: *Expr, type: ?TypeRef };

/// One file.
pub const Program = struct {
    /// The name other files use for this one; empty for the file being built.
    module: []const u8 = "",
    consts: []const Const = &.{},
    foreign: []const Foreign = &.{},
    uses: []const Use,
    tasks: []const Task,
    records: []const Record,
    skills: []const Skill = &.{},
    choices: []const Choice,
    kinds: []const Kind,
};

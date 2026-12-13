//! The instructions the checker hands to the backend. Mirrors `backend/xir.h`.
//!
//! Every value lives in numbered 64-bit slots of its task's stack frame. A record
//! or choice simply takes several slots in a row.
//!
//! After optimisation a negative `b` (or `a` of `arg`) means the value is in `imm2`.

pub const Op = enum(u8) {
    const_, // dst = imm
    copy, // dst = a
    addr, // dst = address of slot (a + imm)
    load, // dst = word imm past the address in a
    store, // word imm past the address in a = b
    addi, // dst = a + imm words (address arithmetic)
    add, // checked; width and sign say which kind
    sub,
    mul,
    div,
    mod,
    wadd, // wrapping
    wsub,
    wmul,
    neg,
    not_,
    cmp, // sub = Cond
    range, // halt unless imm <= a <= imm2
    label, // imm = label number
    jmp,
    jz,
    jnz,
    text, // dst = literal number imm
    say,
    say_err,
    concat,
    itos,
    teq,
    retain,
    release,
    arg, // outgoing argument word imm = a
    call, // dst = status of task number imm
    ret, // return status imm
    halt, // imm = literal number holding the reason
    exit, // end the program with code imm
    leak_check,
    jcmp, // jump to imm when the Cond in sub holds; made by the optimiser
    index, // dst = a + b items of imm words each (address arithmetic)
    write, // a text with no new line
    clear,
    home, // move to the top left of the screen
    key, // dst = the key pressed, as text
    millis,
    wait,
    extend, // dst = a cut to width bits (sign says how); sub = 1 makes it a truth
    cstring, // dst = a copy of text a ending in a zero byte, for other languages
    from_c, // dst = text copied from the zero-ended bytes at address a
    ffi, // dst = what foreign function number imm gives back (sub = 1: a real)
    real, // dst = a <RealOp in sub> b on reals; width says which real
    fcmp, // dst = whether the Cond in sub holds for two reals
    bits, // dst = a <BitOp in sub> b
    lib, // dst = what runtime routine number imm gives for the outgoing arguments
    func_addr, // dst = the address of task number imm
    call_ptr, // dst = status of the task whose address is a
};

pub const RealOp = enum(u8) { add, sub, mul, div, neg, from_whole, from_natural, to_whole, to_natural, single, to_bits32, from_bits32, check, sqrt };

pub const BitOp = enum(u8) { and_, or_, xor, not_, left, right };

/// Runtime routines reached through `.lib`. Mirrors `XLib` in `backend/xir.h`.
pub const Lib = enum(u8) {
    text_size, text_slice, text_find, text_compare, text_upper, text_lower, text_whole, text_real,
    text_code, text_letter, real_text, read_line, arg_count, arg, exit, random, seed,
    floor, ceil, sin, cos, tan, log, exp, pow, atan2, block, block_free, hash, join, split,
};

pub const Cond = enum(u8) { eq, ne, lt, le, gt, ge };

pub const Inst = extern struct {
    op: Op,
    sub: u8 = 0,
    width: u8 = 64,
    sign: u8 = 1,
    line: u32 = 0,
    dst: i32 = 0,
    a: i32 = 0,
    b: i32 = 0,
    imm: i64 = 0,
    imm2: i64 = 0,
};

pub const Func = extern struct {
    code: [*]const Inst,
    ncode: u32,
    nslots: u32,
    nparams: u32,
    nlabels: u32,
    /// Per slot: the register holding it, -1 for memory, -2 if never used.
    regs: [*]const i8,
    zero: [*]const u32,
    nzero: u32,
    /// How many slots, the first ones, need room on the stack.
    nframe: u32,
};

pub const Str = extern struct { ptr: [*]const u8, len: u32 };

/// A value crossing to or from another language.
pub const Param = extern struct {
    pub const Kind = enum(u8) { none, number, truth, text, reference, real };
    kind: Kind = .none,
    width: u8 = 64,
    sign: u8 = 1,
    /// Whether `low` and `high` must be checked on the way in.
    limited: u8 = 0,
    low: i64 = 0,
    high: i64 = 0,
};

/// A `public task` another language may call.
pub const Export = extern struct {
    name: Str,
    func: u32,
    line: u32,
    params: [*]const Param,
    nparams: u32,
    result: Param,
};

pub const Import = extern struct { library: Str, name: Str };

pub const Program = extern struct {
    funcs: [*]const Func,
    nfuncs: u32,
    start_func: u32,
    strings: [*]const Str,
    nstrings: u32,
    file_name: Str,
    library: u32 = 0,
    exports: [*]const Export = undefined,
    nexports: u32 = 0,
    imports: [*]const Import = undefined,
    nimports: u32 = 0,
    /// The source files, by the number a line carries in its upper bits.
    files: [*]const Str = undefined,
    nfiles: u32 = 0,
};

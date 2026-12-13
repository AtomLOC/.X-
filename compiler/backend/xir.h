// The instructions the backend accepts. Mirrors `compiler/ir.zig`.
#pragma once
#include <stddef.h>
#include <stdint.h>

enum XOp : uint8_t {
    X_CONST, X_COPY, X_ADDR, X_LOAD, X_STORE, X_ADDI,
    X_ADD, X_SUB, X_MUL, X_DIV, X_MOD, X_WADD, X_WSUB, X_WMUL, X_NEG, X_NOT,
    X_CMP, X_RANGE, X_LABEL, X_JMP, X_JZ, X_JNZ,
    X_TEXT, X_SAY, X_SAY_ERR, X_CONCAT, X_ITOS, X_TEQ, X_RETAIN, X_RELEASE,
    X_ARG, X_CALL, X_RET, X_HALT, X_EXIT, X_LEAK_CHECK, X_JCMP,
    X_INDEX, X_WRITE, X_CLEAR, X_HOME, X_KEY, X_MILLIS, X_WAIT,
    X_EXTEND, X_CSTRING, X_FROM_C, X_FFI, X_REAL, X_FCMP, X_BITS, X_LIB, X_FUNC_ADDR, X_CALL_PTR,
};

enum XCond : uint8_t { X_EQ, X_NE, X_LT, X_LE, X_GT, X_GE };

enum XRealOp : uint8_t {
    R_ADD, R_SUB, R_MUL, R_DIV, R_NEG, R_FROM_WHOLE, R_FROM_NATURAL, R_TO_WHOLE, R_TO_NATURAL,
    R_SINGLE, R_TO_BITS32, R_FROM_BITS32, R_CHECK, R_SQRT,
};

enum XBitOp : uint8_t { B_AND, B_OR, B_XOR, B_NOT, B_LEFT, B_RIGHT };

enum XLib : uint8_t {
    L_TEXT_SIZE, L_TEXT_SLICE, L_TEXT_FIND, L_TEXT_COMPARE, L_TEXT_UPPER, L_TEXT_LOWER, L_TEXT_WHOLE, L_TEXT_REAL,
    L_TEXT_CODE, L_TEXT_LETTER, L_REAL_TEXT, L_READ_LINE, L_ARG_COUNT, L_ARG, L_EXIT, L_RANDOM, L_SEED,
    L_FLOOR, L_CEIL, L_SIN, L_COS, L_TAN, L_LOG, L_EXP, L_POW, L_ATAN2, L_BLOCK, L_BLOCK_FREE, L_HASH, L_JOIN, L_SPLIT,
    L_COUNT,
};

struct XInst {
    uint8_t op;
    uint8_t sub;
    uint8_t width;
    uint8_t sign;
    uint32_t line;
    int32_t dst;
    int32_t a;
    int32_t b;
    int64_t imm;
    int64_t imm2;
};

struct XFunc {
    const XInst* code;
    uint32_t ncode;
    uint32_t nslots;
    uint32_t nparams;
    uint32_t nlabels;
    const int8_t* regs;
    const uint32_t* zero;
    uint32_t nzero;
    uint32_t nframe;  // how many slots, the first ones, need room on the stack
};

struct XStr {
    const char* ptr;
    uint32_t len;
};

// What crosses to or from another language.
enum XKind : uint8_t { X_NONE, X_NUMBER, X_TRUTH, X_TEXT_VALUE, X_REFERENCE, X_REAL_VALUE };

struct XParam {
    uint8_t kind;
    uint8_t width;
    uint8_t sign;
    uint8_t limited;
    int64_t low;
    int64_t high;
};

struct XExport {
    XStr name;
    uint32_t func;
    uint32_t line;
    const XParam* params;
    uint32_t nparams;
    XParam result;
};

struct XImport {
    XStr library;
    XStr name;
};

struct XProgram {
    const XFunc* funcs;
    uint32_t nfuncs;
    uint32_t start_func;
    const XStr* strings;
    uint32_t nstrings;
    XStr file_name;
    uint32_t library;  // build a DLL rather than a program
    const XExport* exports;
    uint32_t nexports;
    const XImport* imports;
    uint32_t nimports;
    const XStr* files;  // by the number a line carries above its low 24 bits
    uint32_t nfiles;
};

extern "C" {
// Returns 0 and an image to be freed with x_free, or non-zero.
int x_emit_exe(const XProgram* program, uint8_t** out, size_t* out_len);
void x_free(uint8_t* image);
}

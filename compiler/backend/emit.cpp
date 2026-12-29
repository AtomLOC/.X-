// x86-64 code generation for Windows.
//
// Every slot is a stack word; each instruction loads what it needs into
// registers, works, and stores the result. Nothing stays in a register between
// instructions. That is slow and simple, and it is where an optimiser goes later.
//
// Calls between X- tasks use a private convention: argument words are placed at
// [rsp + 8*i] and the status comes back in rax. Only the runtime routines talk to
// Windows, using the Windows x64 convention.

#include <stdlib.h>
#include <string.h>
#include <algorithm>
#include <string>

#include "image.hpp"
#include "xir.h"

namespace {

enum Reg { RAX, RCX, RDX, RBX, RSP, RBP, RSI, RDI, R8, R9, R10, R11 };

// Condition codes as used in 0F 8x (jump) and 0F 9x (set).
enum CC { O = 0x0, B = 0x2, AE = 0x3, E = 0x4, NE = 0x5, BE = 0x6, A = 0x7, S = 0x8, L = 0xC, GE = 0xD, LE = 0xE, G = 0xF };

// Functions taken from ucrtbase.dll, part of Windows 10 and later, in the order of
// `kCNames`. The older msvcrt.dll rounds decimals wrongly in the last digit.
enum CFunction { C_SNPRINTF, C_STRTOD, C_FLOOR, C_CEIL, C_SIN, C_COS, C_TAN, C_LOG, C_EXP, C_POW, C_ATAN2, C_COUNT };
const char* const kCNames[C_COUNT] = {"__stdio_common_vsprintf", "strtod", "floor", "ceil", "sin", "cos", "tan", "log", "exp", "pow", "atan2"};

enum Runtime { kRelease, kRetain, kAlloc, kConcat, kItos, kTextEq, kWrite, kSay, kHalt, kHaltStack, kLeakCheck, kControl, kKey, kMillis, kWait, kFromC, kToC, kConcatDigits, kRuntimeCount };

constexpr uint32_t kStackReserve = 8u << 20;
constexpr uint32_t kStackMargin = 256u << 10;
constexpr int32_t kStdOut = -11;
constexpr int32_t kStdErr = -12;

// Writable globals.
constexpr uint32_t kHeapSlot = 0;
constexpr uint32_t kStackLimitSlot = 8;
constexpr uint32_t kLiveSlot = 16;
constexpr uint32_t kLockSlot = 24;      // one caller of a DLL at a time
constexpr uint32_t kSavedRspSlot = 32;  // where a halt inside a DLL returns to
constexpr uint32_t kErrorSlot = 40;     // what it says about it
constexpr uint32_t kKeptSlot = 48;      // the text a DLL last gave back
constexpr uint32_t kRandomSlot = 56;

// Short texts that were given back are kept for the next one of the same size, so
// making a text does not have to ask Windows each time. The sizes are those the
// heap would round to anyway, and each list is capped, so this costs no memory
// worth counting.
constexpr int kTextSizes = 3;
constexpr uint32_t kTextSize[kTextSizes] = {32, 48, 64};  // header and characters
constexpr uint32_t kTextKept = 256;                       // of each size
constexpr uint32_t kFreeSlot = 64;                        // the first of each list
constexpr uint32_t kFreeCountSlot = kFreeSlot + 8 * kTextSizes;
constexpr uint32_t kDataSize = kFreeCountSlot + 8 * kTextSizes;
constexpr uint32_t kHostMargin = 64u << 10;  // stack left alone on a host's thread

bool fits32(int64_t v) { return v >= INT32_MIN && v <= INT32_MAX; }

// Multiply-and-shift replacements for division, after Warren, Hacker's Delight.
struct Magic {
    uint64_t multiplier;
    int shift;
    bool add;
};

Magic magic_signed(uint64_t d) {  // d >= 3, not a power of two
    const uint64_t two63 = 1ull << 63;
    uint64_t anc = two63 - 1 - two63 % d;
    int p = 63;
    uint64_t q1 = two63 / anc, r1 = two63 - q1 * anc;
    uint64_t q2 = two63 / d, r2 = two63 - q2 * d;
    uint64_t delta;
    do {
        p++;
        q1 *= 2;
        r1 *= 2;
        if (r1 >= anc) q1++, r1 -= anc;
        q2 *= 2;
        r2 *= 2;
        if (r2 >= d) q2++, r2 -= d;
        delta = d - r2;
    } while (q1 < delta || (q1 == delta && r1 == 0));
    return {q2 + 1, p - 64, false};
}

Magic magic_unsigned(uint64_t d) {  // d >= 3, not a power of two
    const uint64_t two63 = 1ull << 63;
    bool add = false;
    int p = 63;
    uint64_t nc = ~0ull - (0 - d) % d;
    uint64_t q1 = two63 / nc, r1 = two63 - q1 * nc;
    uint64_t q2 = (two63 - 1) / d, r2 = (two63 - 1) - q2 * d;
    uint64_t delta;
    do {
        p++;
        if (r1 >= nc - r1) q1 = 2 * q1 + 1, r1 = 2 * r1 - nc;
        else q1 = 2 * q1, r1 = 2 * r1;
        if (r2 + 1 >= d - r2) {
            if (q2 >= two63 - 1) add = true;
            q2 = 2 * q2 + 1;
            r2 = 2 * r2 + 1 - d;
        } else {
            if (q2 >= two63) add = true;
            q2 = 2 * q2;
            r2 = 2 * r2 + 1;
        }
        delta = d - 1 - r2;
    } while (p < 128 && (q1 < delta || (q1 == delta && r1 == 0)));
    return {q2 + 1, p - 64, add};
}

// A multiplier that gives n / d exactly for every n up to `last`, when the product of n
// and the multiplier fits in 64 bits. For such a number the high half is never needed,
// so the shift is the smallest one that works: n * m >> s is n / d plus less than 1 / d.
bool bounded_magic(uint64_t d, uint64_t last, Magic& out) {  // d >= 3, not a power of two
    for (int s = 1; s < 64; s++) {
        const unsigned __int128 two_s = static_cast<unsigned __int128>(1) << s;
        const unsigned __int128 m = (two_s + d - 1) / d;
        const unsigned __int128 error = m * d - two_s;  // always below d
        if (error * last < two_s && m * last <= ~0ull) {
            out = {static_cast<uint64_t>(m), s, false};
            return true;
        }
    }
    return false;
}

struct Asm {
    Image image;
    Bytes& code = image.text;

    std::vector<uint32_t> labels;  // code offset of each label, or ~0
    struct Jump {
        uint32_t at;
        uint32_t label;
    };
    std::vector<Jump> jumps;

    uint32_t here() const { return static_cast<uint32_t>(code.size()); }

    void byte(uint8_t b) { code.push_back(b); }
    void bytes(std::initializer_list<uint8_t> list) { code.insert(code.end(), list); }
    void imm32(int64_t v) {
        uint32_t u = static_cast<uint32_t>(v);
        for (int i = 0; i < 4; i++) byte(static_cast<uint8_t>(u >> (8 * i)));
    }
    void imm64(uint64_t v) {
        for (int i = 0; i < 8; i++) byte(static_cast<uint8_t>(v >> (8 * i)));
    }

    uint32_t new_label() {
        labels.push_back(~0u);
        return static_cast<uint32_t>(labels.size() - 1);
    }
    void bind(uint32_t label) { labels[label] = here(); }
    // Fill with do-nothing instructions up to a 16 byte boundary.
    void align() {
        static const uint8_t pads[9][9] = {{0x90}, {0x66, 0x90}, {0x0F, 0x1F, 0x00}, {0x0F, 0x1F, 0x40, 0x00},
            {0x0F, 0x1F, 0x44, 0x00, 0x00}, {0x66, 0x0F, 0x1F, 0x44, 0x00, 0x00}, {0x0F, 0x1F, 0x80, 0, 0, 0, 0},
            {0x0F, 0x1F, 0x84, 0x00, 0, 0, 0, 0}, {0x66, 0x0F, 0x1F, 0x84, 0x00, 0, 0, 0, 0}};
        for (uint32_t gap = (16 - here() % 16) % 16; gap > 0;) {
            const uint32_t n = gap > 9 ? 9 : gap;
            code.insert(code.end(), pads[n - 1], pads[n - 1] + n);
            gap -= n;
        }
    }

    void rel_to(uint32_t label) {
        jumps.push_back({here(), label});
        imm32(0);
    }
    void jmp(uint32_t label) {
        byte(0xE9);
        rel_to(label);
    }
    void jcc(CC cc, uint32_t label) {
        bytes({0x0F, static_cast<uint8_t>(0x80 | cc)});
        rel_to(label);
    }
    void call(uint32_t label) {
        byte(0xE8);
        rel_to(label);
    }
    void lea_label(int reg, uint32_t label) {
        byte(static_cast<uint8_t>(0x48 | ((reg >> 3) << 2)));
        byte(0x8D);
        byte(static_cast<uint8_t>(0x05 | ((reg & 7) << 3)));
        rel_to(label);
    }
    void call_reg(int reg) {
        if (reg >= 8) byte(0x41);
        byte(0xFF);
        byte(static_cast<uint8_t>(0xD0 | (reg & 7)));
    }

    void outside(Fixup::Target target, uint32_t offset) {
        image.fixups.push_back({target, here(), offset});
        imm32(0);
    }
    void call_import(Import which) { call_slot(which); }
    void call_slot(uint32_t slot) {
        bytes({0xFF, 0x15});
        outside(Fixup::Iat, slot);
    }

    // op reg, [base + disp32]   with a 64-bit operand
    void mem(uint8_t opcode, int reg, int base, int32_t disp) {
        byte(static_cast<uint8_t>(0x48 | (reg >= 8 ? 4 : 0) | (base >= 8 ? 1 : 0)));
        byte(opcode);
        byte(static_cast<uint8_t>(0x80 | ((reg & 7) << 3) | (base & 7)));
        if ((base & 7) == RSP) byte(0x24);
        imm32(disp);
    }
    // The same with a 32-bit operand; reading one clears the upper half.
    void mem32(uint8_t opcode, int reg, int base, int32_t disp) {
        const uint8_t rex = static_cast<uint8_t>(0x40 | (reg >= 8 ? 4 : 0) | (base >= 8 ? 1 : 0));
        if (rex != 0x40) byte(rex);
        byte(opcode);
        byte(static_cast<uint8_t>(0x80 | ((reg & 7) << 3) | (base & 7)));
        if ((base & 7) == RSP) byte(0x24);
        imm32(disp);
    }
    void load(int reg, int base, int32_t disp) { mem(0x8B, reg, base, disp); }
    void store(int base, int32_t disp, int reg) { mem(0x89, reg, base, disp); }
    void lea(int reg, int base, int32_t disp) { mem(0x8D, reg, base, disp); }

    // op reg, [base + index * 8 + disp32], with a 64-bit operand. The index is never rsp,
    // and mod 10 with a 32-bit displacement is valid for every base, rbp and r13 included.
    void mem_indexed(uint8_t opcode, int reg, int base, int index, int32_t disp) {
        byte(static_cast<uint8_t>(0x48 | (reg >= 8 ? 4 : 0) | (index >= 8 ? 2 : 0) | (base >= 8 ? 1 : 0)));
        byte(opcode);
        byte(static_cast<uint8_t>(0x80 | ((reg & 7) << 3) | 4));  // rm 100: a SIB byte follows
        byte(static_cast<uint8_t>(0xC0 | ((index & 7) << 3) | (base & 7)));
        imm32(disp);
    }
    void load_indexed(int reg, int base, int index, int32_t disp) { mem_indexed(0x8B, reg, base, index, disp); }
    void store_indexed(int base, int index, int32_t disp, int reg) { mem_indexed(0x89, reg, base, index, disp); }

    // op reg, rm   with 64-bit registers, `reg` being the one changed
    void rr(uint8_t opcode, int reg, int rm) {
        byte(static_cast<uint8_t>(0x48 | (reg >= 8 ? 4 : 0) | (rm >= 8 ? 1 : 0)));
        byte(opcode);
        byte(static_cast<uint8_t>(0xC0 | ((reg & 7) << 3) | (rm & 7)));
    }

    // cmovcc reg, rm: copies rm into reg when the condition holds.
    void cmov(CC cc, int reg, int rm) {
        byte(static_cast<uint8_t>(0x48 | (reg >= 8 ? 4 : 0) | (rm >= 8 ? 1 : 0)));
        bytes({0x0F, static_cast<uint8_t>(0x40 | cc), static_cast<uint8_t>(0xC0 | ((reg & 7) << 3) | (rm & 7))});
    }
    // add (0), and (4), sub (5), xor (6) or cmp (7) of a register and an immediate
    void with_imm(int extension, int reg, int64_t v) {
        byte(static_cast<uint8_t>(0x48 | (reg >= 8 ? 1 : 0)));
        bool small = v >= -128 && v <= 127;
        byte(small ? 0x83 : 0x81);
        byte(static_cast<uint8_t>(0xC0 | (extension << 3) | (reg & 7)));
        if (small) byte(static_cast<uint8_t>(v));
        else imm32(v);
    }
    // shr (5) or sar (7) by a fixed count
    void shift(int extension, int reg, int count) {
        byte(static_cast<uint8_t>(0x48 | (reg >= 8 ? 1 : 0)));
        byte(0xC1);
        byte(static_cast<uint8_t>(0xC0 | (extension << 3) | (reg & 7)));
        byte(static_cast<uint8_t>(count));
    }
    void imul(int reg, int rm) {
        byte(static_cast<uint8_t>(0x48 | (reg >= 8 ? 4 : 0) | (rm >= 8 ? 1 : 0)));
        bytes({0x0F, 0xAF, static_cast<uint8_t>(0xC0 | ((reg & 7) << 3) | (rm & 7))});
    }
    void imul_slot(int reg, int32_t disp) {
        byte(static_cast<uint8_t>(0x48 | (reg >= 8 ? 4 : 0)));
        bytes({0x0F, 0xAF, static_cast<uint8_t>(0x84 | ((reg & 7) << 3)), 0x24});
        imm32(disp);
    }
    // An instruction on two registers, one or both of them decimal ones.
    void sse(uint8_t prefix, uint8_t opcode, int reg, int rm, bool wide = false) {
        if (prefix) byte(prefix);
        const uint8_t rex = static_cast<uint8_t>(0x40 | (wide ? 8 : 0) | (reg >= 8 ? 4 : 0) | (rm >= 8 ? 1 : 0));
        if (rex != 0x40) byte(rex);
        bytes({0x0F, opcode, static_cast<uint8_t>(0xC0 | ((reg & 7) << 3) | (rm & 7))});
    }
    // The same with a slot on the stack as the second operand.
    void sse_slot(uint8_t prefix, uint8_t opcode, int reg, int32_t disp) {
        byte(prefix);
        if (reg >= 8) byte(0x44);
        bytes({0x0F, opcode, static_cast<uint8_t>(0x84 | ((reg & 7) << 3)), 0x24});
        imm32(disp);
    }
    void imul_imm(int reg, int rm, int64_t v) {
        rr(0x69, reg, rm);
        imm32(v);
    }
    // lea dst, [base + index * 8], for low-numbered dst and index
    void scaled_address(int dst, int base, int index) {
        byte(static_cast<uint8_t>(0x48 | (base >= 8 ? 1 : 0)));
        byte(0x8D);
        bool needs_offset = (base & 7) == RBP;  // rbp and r13 cannot be a bare base
        byte(static_cast<uint8_t>((needs_offset ? 0x44 : 0x04) | (dst << 3)));
        byte(static_cast<uint8_t>(0xC0 | (index << 3) | (base & 7)));
        if (needs_offset) byte(0);
    }
    void test_reg(int reg) {
        byte(static_cast<uint8_t>(0x48 | (reg >= 8 ? 5 : 0)));
        byte(0x85);
        byte(static_cast<uint8_t>(0xC0 | ((reg & 7) << 3) | (reg & 7)));
    }
    // mov qword [base + disp], a 32-bit immediate widened
    void store_imm(int base, int32_t disp, int64_t v) {
        mem(0xC7, 0, base, disp);
        imm32(v);
    }
    void clear(int reg) {  // xor reg32, reg32
        if (reg >= 8) byte(0x45);
        byte(0x31);
        byte(static_cast<uint8_t>(0xC0 | ((reg & 7) << 3) | (reg & 7)));
    }
    void push(int reg) {
        if (reg >= 8) byte(0x41);
        byte(static_cast<uint8_t>(0x50 | (reg & 7)));
    }
    void pop(int reg) {
        if (reg >= 8) byte(0x41);
        byte(static_cast<uint8_t>(0x58 | (reg & 7)));
    }

    void mov(int dst, int src) {
        byte(static_cast<uint8_t>(0x48 | (src >= 8 ? 4 : 0) | (dst >= 8 ? 1 : 0)));
        byte(0x89);
        byte(static_cast<uint8_t>(0xC0 | ((src & 7) << 3) | (dst & 7)));
    }
    void mov_imm(int reg, int64_t v) {
        if (v >= 0 && v <= 0xFFFFFFFFll) {  // mov r32: the upper half is cleared
            if (reg >= 8) byte(0x41);
            byte(static_cast<uint8_t>(0xB8 | (reg & 7)));
            imm32(v);
        } else if (fits32(v)) {
            byte(static_cast<uint8_t>(0x48 | (reg >= 8 ? 1 : 0)));
            byte(0xC7);
            byte(static_cast<uint8_t>(0xC0 | (reg & 7)));
            imm32(v);
        } else {
            byte(static_cast<uint8_t>(0x48 | (reg >= 8 ? 1 : 0)));
            byte(static_cast<uint8_t>(0xB8 | (reg & 7)));
            imm64(static_cast<uint64_t>(v));
        }
    }

    void rip_load(int reg, Fixup::Target target, uint32_t offset) {
        bytes({static_cast<uint8_t>(0x48 | (reg >= 8 ? 4 : 0)), 0x8B, static_cast<uint8_t>(0x05 | ((reg & 7) << 3))});
        outside(target, offset);
    }
    void rip_store(Fixup::Target target, uint32_t offset, int reg) {
        bytes({static_cast<uint8_t>(0x48 | (reg >= 8 ? 4 : 0)), 0x89, static_cast<uint8_t>(0x05 | ((reg & 7) << 3))});
        outside(target, offset);
    }
    void rip_lea(int reg, Fixup::Target target, uint32_t offset) {
        bytes({static_cast<uint8_t>(0x48 | (reg >= 8 ? 4 : 0)), 0x8D, static_cast<uint8_t>(0x05 | ((reg & 7) << 3))});
        outside(target, offset);
    }

    void test_self(int reg) {  // test reg, reg   (rax or rcx or rdx)
        bytes({0x48, 0x85, static_cast<uint8_t>(0xC0 | (reg << 3) | reg)});
    }
    void cmp_rax_rcx() { bytes({0x48, 0x39, 0xC8}); }
    // Copies rcx bytes from [rsi] to [rdi], eight at a time and then the rest. The runtime
    // copies short texts, and `rep movsb` costs far more than that for a few bytes. Four to
    // seven bytes are two four-byte copies that may overlap. Clobbers rcx, rsi, rdi and r11.
    void copy_bytes() {
        uint32_t words = new_label(), tail = new_label(), bytes_left = new_label(), done = new_label();
        bind(words);
        bytes({0x48, 0x83, 0xF9, 0x08});    // cmp rcx, 8
        jcc(B, tail);
        bytes({0x4C, 0x8B, 0x1E});          // mov r11, [rsi]
        bytes({0x4C, 0x89, 0x1F});          // mov [rdi], r11
        bytes({0x48, 0x83, 0xC6, 0x08});    // add rsi, 8
        bytes({0x48, 0x83, 0xC7, 0x08});    // add rdi, 8
        bytes({0x48, 0x83, 0xE9, 0x08});    // sub rcx, 8
        jmp(words);
        bind(tail);
        bytes({0x48, 0x83, 0xF9, 0x04});    // cmp rcx, 4
        jcc(B, bytes_left);
        bytes({0x44, 0x8B, 0x1E});          // mov r11d, [rsi]
        bytes({0x44, 0x89, 0x1F});          // mov [rdi], r11d
        bytes({0x44, 0x8B, 0x5C, 0x0E, 0xFC});  // mov r11d, [rsi + rcx - 4]
        bytes({0x44, 0x89, 0x5C, 0x0F, 0xFC});  // mov [rdi + rcx - 4], r11d
        bytes({0x48, 0x01, 0xCE});          // add rsi, rcx
        bytes({0x48, 0x01, 0xCF});          // add rdi, rcx
        bytes({0x31, 0xC9});                // xor ecx, ecx
        jmp(done);
        bind(bytes_left);
        bytes({0x48, 0x85, 0xC9});          // test rcx, rcx
        jcc(E, done);
        bytes({0x44, 0x8A, 0x1E});          // mov r11b, [rsi]
        bytes({0x44, 0x88, 0x1F});          // mov [rdi], r11b
        bytes({0x48, 0xFF, 0xC6});          // inc rsi
        bytes({0x48, 0xFF, 0xC7});          // inc rdi
        bytes({0x48, 0xFF, 0xC9});          // dec rcx
        jmp(bytes_left);
        bind(done);
    }
    void sub_rsp(int32_t v) {
        bytes({0x48, 0x81, 0xEC});
        imm32(v);
    }
    void leave_ret() { bytes({0xC9, 0xC3}); }
    void push_frame() { bytes({0x55, 0x48, 0x89, 0xE5}); }  // push rbp; mov rbp, rsp

    bool link() {
        for (const Jump& j : jumps) {
            if (labels[j.label] == ~0u) return false;
            int32_t rel = static_cast<int32_t>(labels[j.label]) - static_cast<int32_t>(j.at + 4);
            memcpy(&code[j.at], &rel, 4);
        }
        return true;
    }
};

// ───────────────────────── read-only data ─────────────────────────

// Texts are laid out as heap texts are: count, length, bytes. A count of -1 marks
// one that is never freed, and is never written to.
uint32_t add_text(Bytes& rdata, const char* ptr, size_t len) {
    while (rdata.size() % 8) rdata.push_back(0);
    uint32_t at = static_cast<uint32_t>(rdata.size());
    for (int i = 0; i < 8; i++) rdata.push_back(0xFF);
    uint64_t n = len;
    for (int i = 0; i < 8; i++) rdata.push_back(static_cast<uint8_t>(n >> (8 * i)));
    rdata.insert(rdata.end(), ptr, ptr + len);
    return at;
}

struct Gen {
    Asm a;
    const XProgram& program;
    std::vector<uint32_t> strings;  // rdata offset of each literal
    uint32_t func_label = 0;        // first of nfuncs labels
    uint32_t runtime_label = 0;     // first of kRuntimeCount labels
    std::vector<uint32_t> halt_heads;  // one for each source file
    uint32_t newline = 0, halt_head = 0, line_mark = 0, colon = 0, oom = 0, too_deep = 0, leaked = 0;
    uint32_t digit_pairs = 0;  // "00" to "99", two characters each, for itos
    uint32_t clear_screen = 0, go_home = 0;
    // The names of keys, spaced evenly so a key code can be turned into an offset.
    uint32_t arrow_names = 0, letter_names = 0, digit_names = 0, escape_name = 0, space_name = 0, enter_name = 0, no_name = 0;

    explicit Gen(const XProgram& p) : program(p) {}

    uint32_t rt(Runtime r) const { return runtime_label + r; }

    uint32_t text(const std::string& s) { return add_text(a.image.rdata, s.data(), s.size()); }

    void data() {
        for (uint32_t i = 0; i < program.nstrings; i++)
            strings.push_back(add_text(a.image.rdata, program.strings[i].ptr, program.strings[i].len));
        std::string file(program.file_name.ptr, program.file_name.len);
        newline = text("\n");
        halt_head = text("halt: " + file);
        for (uint32_t i = 0; i < program.nfiles; i++)
            halt_heads.push_back(text("halt: " + std::string(program.files[i].ptr, program.files[i].len)));
        line_mark = text(":");
        colon = text(": ");
        oom = text("out of memory");
        too_deep = text("tasks are nested too deeply");
        leaked = text("leak: memory was not freed");
        clear_screen = text("\x1b[2J\x1b[H");
        go_home = text("\x1b[H");
        no_name = text("");
        // Each of these takes 24 bytes. Arrows are in Windows key code order.
        arrow_names = text("left");
        text("up");
        text("right");
        text("down");
        letter_names = text("a");
        for (char c = 'b'; c <= 'z'; c++) text(std::string(1, c));
        digit_names = text("0");
        for (char c = '1'; c <= '9'; c++) text(std::string(1, c));
        escape_name = text("escape");
        space_name = text("space");
        enter_name = text("enter");
        digit_pairs = static_cast<uint32_t>(a.image.rdata.size());
        for (int i = 0; i < 100; i++) {
            a.image.rdata.push_back(static_cast<uint8_t>('0' + i / 10));
            a.image.rdata.push_back(static_cast<uint8_t>('0' + i % 10));
        }
    }

    void literal_to(int reg, uint32_t offset) { a.rip_lea(reg, Fixup::RData, offset); }

    // ───────────────────────── runtime ─────────────────────────

    // Frame for a routine that calls Windows: rsp stays 16-byte aligned, [rsp+32]
    // is the fifth argument, and [rbp-8] .. [rbp-80] are locals.
    // Tasks keep values in rsi and rdi, so routines that use them put them back.
    void keep_string_registers() {
        a.store(RBP, -64, RSI);
        a.store(RBP, -72, RDI);
    }
    void return_with_string_registers() {
        a.load(RSI, RBP, -64);
        a.load(RDI, RBP, -72);
        a.leave_ret();
    }

    void runtime_enter(Runtime r) {
        a.bind(rt(r));
        a.push_frame();
        a.sub_rsp(128);
    }

    // Gives up one owner of the text in rcx. A text with more than one owner only has
    // its count lowered here, so the call is made only when the text may be freed.
    void release_text() {
        uint32_t none = a.new_label(), routine = a.new_label();
        a.test_self(RCX);
        a.jcc(E, none);
        a.bytes({0x48, 0x83, 0x39, 0x01});  // cmp qword [rcx], 1
        a.jcc(LE, routine);
        a.bytes({0x48, 0xFF, 0x09});        // dec qword [rcx]
        a.jmp(none);
        a.bind(routine);
        a.call(rt(kRelease));
        a.bind(none);
    }

    // Write the text in rdx to the standard handle in ecx.
    void write_call(int32_t handle, int text_reg) {
        if (text_reg != RDX) a.mov(RDX, text_reg);
        a.byte(0xB9);  // mov ecx, imm32
        a.imm32(handle);
        a.call(rt(kWrite));
    }

    void write_literal(int32_t handle, uint32_t offset) {
        literal_to(RDX, offset);
        write_call(handle, RDX);
    }

    void exit_process(int32_t code) {
        a.byte(0xB9);
        a.imm32(code);
        a.call_import(kExitProcess);
    }

    // If the code in eax is between `first` and `first + count`, return its name.
    void name_from_range(int first, int count, uint32_t names) {
        uint32_t other = a.new_label();
        a.bytes({0x89, 0xC1});                                   // mov ecx, eax
        a.bytes({0x83, 0xE9, static_cast<uint8_t>(first)});      // sub ecx, first
        a.bytes({0x83, 0xF9, static_cast<uint8_t>(count - 1)});  // cmp ecx, count-1
        a.jcc(A, other);
        a.bytes({0x6B, 0xC9, 24});  // imul ecx, ecx, 24
        literal_to(RAX, names);
        a.rr(0x03, RAX, RCX);
        a.leave_ret();
        a.bind(other);
    }
    void name_if_equal(int code, uint32_t name) {
        uint32_t other = a.new_label();
        a.bytes({0x83, 0xF8, static_cast<uint8_t>(code)});  // cmp eax, code
        a.jcc(NE, other);
        literal_to(RAX, name);
        a.leave_ret();
        a.bind(other);
    }
    void test_eax() { a.bytes({0x85, 0xC0}); }

    void console_runtime() {
        // control(rcx = text): send a cursor command, only if output is a console
        uint32_t not_console = a.new_label();
        runtime_enter(kControl);
        a.store(RBP, -16, RCX);
        a.mov_imm(RCX, static_cast<uint32_t>(kStdOut));
        a.call_import(kGetStdHandle);
        a.store(RBP, -8, RAX);
        a.mov(RCX, RAX);
        a.lea(RDX, RBP, -24);
        a.call_import(kGetConsoleMode);
        test_eax();
        a.jcc(E, not_console);
        a.load(RCX, RBP, -8);
        a.bytes({0x8B, 0x55, 0xE8});  // mov edx, [rbp-24]
        a.with_imm(1, RDX, 5);        // or: processed output, escape sequences
        a.call_import(kSetConsoleMode);
        a.load(RDX, RBP, -16);
        write_call(kStdOut, RDX);
        a.bind(not_console);
        a.leave_ret();

        // key() -> rax = the name of a pressed key, or "" if none is waiting.
        // Keys come from the console; input from a file or pipe is read one byte
        // at a time, and counts as `escape` once it has run out.
        uint32_t next = a.new_label(), none = a.new_label(), piped = a.new_label(), closed = a.new_label();
        runtime_enter(kKey);
        a.mov_imm(RCX, static_cast<uint32_t>(-10));  // standard input
        a.call_import(kGetStdHandle);
        a.store(RBP, -8, RAX);
        a.bind(next);
        a.load(RCX, RBP, -8);
        a.lea(RDX, RBP, -16);  // how many events are waiting
        a.call_import(kGetNumberOfConsoleInputEvents);
        test_eax();
        a.jcc(E, piped);
        a.bytes({0x8B, 0x45, 0xF0});  // mov eax, [rbp-16]
        test_eax();
        a.jcc(E, none);
        a.load(RCX, RBP, -8);
        a.lea(RDX, RBP, -48);  // one INPUT_RECORD
        a.bytes({0x41, 0xB8, 1, 0, 0, 0});  // mov r8d, 1
        a.lea(R9, RBP, -16);
        a.call_import(kReadConsoleInputW);
        test_eax();
        a.jcc(E, none);
        a.bytes({0x0F, 0xB7, 0x45, 0xD0});  // movzx eax, word [rbp-48]: event type
        a.bytes({0x83, 0xF8, 0x01});        // a key event?
        a.jcc(NE, next);
        a.bytes({0x8B, 0x45, 0xD4});        // mov eax, [rbp-44]: pressed, not released
        test_eax();
        a.jcc(E, next);
        a.bytes({0x0F, 0xB7, 0x45, 0xDA});  // movzx eax, word [rbp-38]: virtual key
        name_from_range(0x25, 4, arrow_names);
        name_from_range('A', 26, letter_names);
        name_from_range('0', 10, digit_names);
        name_if_equal(0x1B, escape_name);
        name_if_equal(0x20, space_name);
        name_if_equal(0x0D, enter_name);
        a.jmp(next);

        a.bind(piped);
        a.load(RCX, RBP, -8);
        a.lea(RDX, RBP, -56);
        a.bytes({0x41, 0xB8, 1, 0, 0, 0});  // mov r8d, 1
        a.lea(R9, RBP, -16);
        a.store_imm(RSP, 32, 0);
        a.call_import(kReadFile);
        test_eax();
        a.jcc(E, closed);
        a.bytes({0x8B, 0x45, 0xF0});  // bytes read
        test_eax();
        a.jcc(E, closed);
        a.bytes({0x0F, 0xB6, 0x45, 0xC8});  // movzx eax, byte [rbp-56]
        name_from_range('a', 26, letter_names);
        name_from_range('A', 26, letter_names);
        name_from_range('0', 10, digit_names);
        name_if_equal(' ', space_name);
        a.bind(none);
        literal_to(RAX, no_name);
        a.leave_ret();
        a.bind(closed);
        literal_to(RAX, escape_name);
        a.leave_ret();

        runtime_enter(kMillis);
        a.call_import(kGetTickCount64);
        a.leave_ret();

        // wait(rcx = milliseconds); a negative wait is no wait
        uint32_t forward = a.new_label(), sleep = a.new_label();
        runtime_enter(kWait);
        a.test_reg(RCX);
        a.jcc(GE, forward);
        a.clear(RCX);
        a.bind(forward);
        a.mov_imm(RAX, 0x7FFFFFFF);
        a.rr(0x3B, RCX, RAX);
        a.jcc(BE, sleep);
        a.mov(RCX, RAX);
        a.bind(sleep);
        a.call_import(kSleep);
        a.leave_ret();
    }

    // A halt in a program names itself and ends the process. One in a DLL must not
    // take the host down, so it hands the call back with a message instead.
    void halt_call(uint32_t where, const std::string& why, uint32_t reason) {
        // The upper bits of a line say which file it is in.
        const uint32_t file = where >> 24 < program.nfiles ? where >> 24 : 0;
        const uint32_t line = where & 0xFFFFFF;
        if (program.library) {
            std::string message = "halt: " + std::string(program.files[file].ptr, program.files[file].len);
            if (line) message += ":" + std::to_string(line);
            message += ": " + why;
            message += '\0';
            literal_to(RCX, text(message));
        } else {
            literal_to(RCX, reason);
            a.mov_imm(RDX, line);
            literal_to(R8, halt_heads[file]);
        }
        a.call(rt(kHalt));
    }

    void program_halt() {
        // halt(rcx = reason text, rdx = line or 0, r8 = "halt: " and the file)
        uint32_t reason = a.new_label();
        runtime_enter(kHalt);
        a.store(RBP, -24, RCX);
        a.store(RBP, -32, RDX);
        a.store(RBP, -40, R8);
        a.load(RDX, RBP, -40);
        write_call(kStdErr, RDX);
        a.load(RCX, RBP, -32);
        a.test_self(RCX);
        a.jcc(E, reason);
        write_literal(kStdErr, line_mark);
        a.load(RCX, RBP, -32);
        a.bytes({0x31, 0xD2});
        a.call(rt(kItos));
        write_call(kStdErr, RAX);
        a.bind(reason);
        write_literal(kStdErr, colon);
        a.load(RDX, RBP, -24);
        write_call(kStdErr, RDX);
        write_literal(kStdErr, newline);
        exit_process(70);

    }

    // A DLL keeps its texts in a heap of its own. Nothing in it outlives a call
    // except the text kept for the host, so a halt can throw the whole heap away
    // instead of losing what the interrupted tasks held.
    void own_heap() {
        uint32_t have = a.new_label();
        a.rip_load(RAX, Fixup::Data, kHeapSlot);
        a.test_self(RAX);
        a.jcc(NE, have);
        a.bytes({0x31, 0xC9, 0x31, 0xD2, 0x45, 0x31, 0xC0});  // xor ecx, edx, r8d
        a.call_import(kHeapCreate);
        a.rip_store(Fixup::Data, kHeapSlot, RAX);
        a.bind(have);
    }
    void drop_heap() {
        uint32_t none = a.new_label();
        a.rip_load(RCX, Fixup::Data, kHeapSlot);
        a.test_self(RCX);
        a.jcc(E, none);
        a.call_import(kHeapDestroy);
        a.bytes({0x31, 0xC0});
        a.rip_store(Fixup::Data, kHeapSlot, RAX);
        a.rip_store(Fixup::Data, kLiveSlot, RAX);
        a.rip_store(Fixup::Data, kKeptSlot, RAX);
        for (uint32_t slot = kFreeSlot; slot < kDataSize; slot += 8) a.rip_store(Fixup::Data, slot, RAX);
        a.bind(none);
    }

    // DllMain(rcx = module, rdx = reason): give the heap back when unloaded.
    void library_main() {
        uint32_t stay = a.new_label();
        a.test_self(RDX);
        a.jcc(NE, stay);
        a.sub_rsp(40);
        drop_heap();
        a.bytes({0x48, 0x83, 0xC4, 40});  // add rsp, 40
        a.bind(stay);
        a.mov_imm(RAX, 1);
        a.byte(0xC3);
    }

    void library_halt() {
        // halt(rcx = whole message)
        runtime_enter(kHalt);
        a.lea(RAX, RCX, 16);
        a.rip_store(Fixup::Data, kErrorSlot, RAX);
        a.jmp(lib_fail);

        // Drop every frame of the call, as if the export had returned nothing.
        a.bind(lib_fail);
        a.rip_load(RSP, Fixup::Data, kSavedRspSlot);
        a.sub_rsp(40);
        drop_heap();
        unlock();
        a.bytes({0x48, 0x83, 0xC4, 40});  // add rsp, 40
        a.bytes({0x31, 0xC0});            // xor eax, eax
        a.bytes({0x0F, 0x57, 0xC0});      // xorps xmm0, xmm0
        restore_host_decimals();
        restore_host_registers();
    }

    void lock() {
        a.rip_lea(RCX, Fixup::Data, kLockSlot);
        a.call_import(kAcquireLock);
    }
    void unlock() {
        a.rip_lea(RCX, Fixup::Data, kLockSlot);
        a.call_import(kReleaseLock);
    }
    void save_host_registers() {
        for (int reg : {int(RBX), int(RSI), int(RDI), 12, 13, 14, 15}) a.push(reg);
    }
    // A halt skips the tasks' own restoring, so an export keeps the host's
    // xmm6 to xmm15 itself, all 128 bits of each.
    int32_t host_decimal_bytes() const { return host_decimals ? 160 : 0; }
    void move_host_decimals(uint8_t opcode) {
        for (int x = 6; x < 16; x++) {
            if (x >= 8) a.byte(0x44);
            a.bytes({0x0F, opcode, static_cast<uint8_t>(0x84 | ((x & 7) << 3)), 0x24});
            a.imm32(16 * (x - 6));
        }
    }
    void save_host_decimals() {
        if (!host_decimals) return;
        a.sub_rsp(160);
        move_host_decimals(0x11);  // movups [rsp+..], xmm
    }
    void restore_host_decimals() {
        if (!host_decimals) return;
        move_host_decimals(0x10);
        a.bytes({0x48, 0x81, 0xC4});  // add rsp, 160
        a.imm32(160);
    }
    void restore_host_registers() {
        for (int reg : {15, 14, 13, 12, int(RDI), int(RSI), int(RBX)}) a.pop(reg);
        a.pop(RBP);
        a.byte(0xC3);
    }

    // Cut rax to an integer of this width, filling the rest as its sign says.
    void extend_rax(int width, bool sign) {
        if (width == 8 && sign) a.bytes({0x48, 0x0F, 0xBE, 0xC0});
        if (width == 8 && !sign) a.bytes({0x0F, 0xB6, 0xC0});
        if (width == 16 && sign) a.bytes({0x48, 0x0F, 0xBF, 0xC0});
        if (width == 16 && !sign) a.bytes({0x0F, 0xB7, 0xC0});
        if (width == 32 && sign) a.bytes({0x48, 0x63, 0xC0});
        if (width == 32 && !sign) a.bytes({0x89, 0xC0});
    }
    // Other languages pass a truth in the low byte only.
    void truth_rax() { a.bytes({0x84, 0xC0, 0x0F, 0x95, 0xC0, 0x0F, 0xB6, 0xC0}); }

    void text_runtime() {
        // from_c(rcx = zero-ended bytes or null) -> rax = text
        uint32_t scan = a.new_label(), measured = a.new_label();
        runtime_enter(kFromC);
        keep_string_registers();
        a.store(RBP, -8, RCX);
        a.bytes({0x31, 0xC0});  // xor eax, eax
        a.test_self(RCX);
        a.jcc(E, measured);
        a.bind(scan);
        a.bytes({0x80, 0x3C, 0x01, 0x00});  // cmp byte [rcx+rax], 0
        a.jcc(E, measured);
        a.bytes({0x48, 0xFF, 0xC0});  // inc rax
        a.jmp(scan);
        a.bind(measured);
        a.store(RBP, -16, RAX);
        a.mov(RCX, RAX);
        a.call(rt(kAlloc));
        a.lea(RDI, RAX, 16);
        a.load(RSI, RBP, -8);
        a.load(RCX, RBP, -16);
        a.copy_bytes();
        return_with_string_registers();

        // to_c(rcx = text) -> rax = a new text one byte longer, ending in zero
        runtime_enter(kToC);
        keep_string_registers();
        a.store(RBP, -8, RCX);
        a.load(RCX, RCX, 8);
        a.lea(RCX, RCX, 1);
        a.call(rt(kAlloc));
        a.lea(RDI, RAX, 16);
        a.load(RDX, RBP, -8);
        a.lea(RSI, RDX, 16);
        a.load(RCX, RDX, 8);
        a.copy_bytes();
        a.bytes({0xC6, 0x07, 0x00});  // mov byte [rdi], 0
        return_with_string_registers();
    }

#include "runtime_library.hpp"

    // What another language calls: the Windows convention on the outside, a task
    // call on the inside.
    void export_task(const XExport& e) {
        a.image.exports.push_back({std::string(e.name.ptr, e.name.len), a.here()});
        const int32_t n = static_cast<int32_t>(e.nparams);
        const int32_t out = 8 * (n + 1 < 6 ? 6 : n + 1);
        const int32_t result = out, kept = out + 8, low = out + 16, high = out + 24, converted = out + 32;
        const int32_t frame = ((converted + 8 * n + 15) & ~15) + 8;
        stubs.clear();

        const int homes[] = {RCX, RDX, R8, R9};
        for (int i = 0; i < 4; i++) {
            if (i < n && e.params[i].kind == X_REAL_VALUE) {
                // movq [rsp+8+8i], xmm_i: decimals arrive in their own registers.
                a.bytes({0x66, 0x0F, 0xD6, static_cast<uint8_t>(0x44 | (i << 3)), 0x24, static_cast<uint8_t>(8 + 8 * i)});
            } else {
                a.store(RSP, 8 + 8 * i, homes[i]);
            }
        }
        a.push_frame();
        save_host_registers();
        save_host_decimals();
        a.sub_rsp(frame);

        lock();
        a.lea(RAX, RBP, -56 - host_decimal_bytes());
        a.rip_store(Fixup::Data, kSavedRspSlot, RAX);
        a.bytes({0x31, 0xC0});
        a.rip_store(Fixup::Data, kErrorSlot, RAX);
        own_heap();
        // Each thread has its own stack, so the limit is worked out per call.
        a.lea(RCX, RSP, low);
        a.lea(RDX, RSP, high);
        a.call_import(kStackLimits);
        a.load(RAX, RSP, low);
        a.with_imm(0, RAX, kHostMargin);
        a.rip_store(Fixup::Data, kStackLimitSlot, RAX);

        for (int32_t i = 0; i < n; i++) {
            const XParam& p = e.params[i];
            a.load(p.kind == X_TEXT_VALUE ? RCX : RAX, RBP, 16 + 8 * i);
            if (p.kind == X_TEXT_VALUE) {
                a.call(rt(kFromC));
            } else if (p.kind == X_REAL_VALUE) {
                if (p.width == 32) {
                    a.bytes({0x66, 0x0F, 0x6E, 0xC0, 0xF3, 0x0F, 0x5A, 0xC0});  // widen it
                    rax_from_xmm0();
                }
                unless_finite(stub(e.line, "a number was not finite"));
            } else if (p.kind == X_TRUTH) {
                truth_rax();
            } else if (p.kind == X_REFERENCE) {
                uint32_t missing = stub(e.line, "a record or row was not given");
                a.test_self(RAX);
                a.jcc(E, missing);
            } else {
                extend_rax(p.width, p.sign);
                if (p.limited) {
                    uint32_t bad = stub(e.line, "number out of range");
                    a.mov_imm(RCX, p.low);
                    a.cmp_rax_rcx();
                    a.jcc(p.sign ? L : B, bad);
                    a.mov_imm(RCX, p.high);
                    a.cmp_rax_rcx();
                    a.jcc(p.sign ? G : A, bad);
                }
            }
            a.store(RSP, converted + 8 * i, RAX);
        }

        a.store_imm(RSP, result, 0);
        a.lea(RAX, RSP, result);
        a.store(RSP, 0, RAX);
        for (int32_t i = 0; i < n; i++) {
            a.load(RAX, RSP, converted + 8 * i);
            a.store(RSP, 8 * (i + 1), RAX);
        }
        a.call(func_label + e.func);
        for (int32_t i = 0; i < n; i++) {
            if (e.params[i].kind != X_TEXT_VALUE) continue;
            a.load(RCX, RSP, converted + 8 * i);
            a.call(rt(kRelease));
        }

        if (e.result.kind == X_TEXT_VALUE) {
            // The host reads this after the call, so it is kept until the next
            // call that gives back a text.
            a.load(RCX, RSP, result);
            a.call(rt(kToC));
            a.store(RSP, kept, RAX);
            a.load(RCX, RSP, result);
            a.call(rt(kRelease));
            a.rip_load(RCX, Fixup::Data, kKeptSlot);
            a.call(rt(kRelease));
            a.load(RAX, RSP, kept);
            a.rip_store(Fixup::Data, kKeptSlot, RAX);
            a.lea(RAX, RAX, 16);
            a.store(RSP, kept, RAX);
        } else {
            a.load(RAX, RSP, result);
            a.store(RSP, kept, RAX);
        }
        unlock();
        a.load(RAX, RSP, kept);
        if (e.result.kind == X_REAL_VALUE) {
            xmm0_from(RAX);
            if (e.result.width == 32) a.bytes({0xF2, 0x0F, 0x5A, 0xC0});
        }
        a.lea(RSP, RBP, -56 - host_decimal_bytes());
        restore_host_decimals();
        restore_host_registers();

        for (const Stub& s : stubs) {
            a.bind(s.label);
            halt_call(s.line, s.why, s.reason);
        }
    }

    // The two functions every X- DLL offers beside its own tasks.
    void library_exports() {
        a.image.exports.push_back({"xm_error", a.here()});
        a.rip_load(RAX, Fixup::Data, kErrorSlot);
        a.byte(0xC3);

        // Texts in use, not counting the one kept for the host.
        a.image.exports.push_back({"xm_live", a.here()});
        uint32_t none = a.new_label();
        a.rip_load(RAX, Fixup::Data, kLiveSlot);
        a.rip_load(RCX, Fixup::Data, kKeptSlot);
        a.test_self(RCX);
        a.jcc(E, none);
        a.bytes({0x48, 0xFF, 0xC8});  // dec rax
        a.bind(none);
        a.byte(0xC3);
    }

    size_t library_at(const std::string& name) {
        size_t l = 0;
        while (l < a.image.libraries.size() && a.image.libraries[l].name != name) l++;
        if (l == a.image.libraries.size()) a.image.libraries.push_back({name, {}});
        return l;
    }

    // The place of the `index`th function of library `l` among all the imports.
    uint32_t import_slot(size_t l, size_t index) const {
        uint32_t slot = kImportCount + 1;
        for (size_t i = 0; i < l; i++) slot += static_cast<uint32_t>(a.image.libraries[i].functions.size()) + 1;
        return slot + static_cast<uint32_t>(index);
    }

    // Give every function from another library its place in the import tables.
    void foreign_imports() {
        for (uint32_t f = 0; f < program.nfuncs; f++) {
            for (uint32_t i = 0; i < program.funcs[f].ncode; i++) {
                const XInst& in = program.funcs[f].code[i];
                if (in.op == X_LIB && in.imm >= 0 && in.imm < L_COUNT) used_lib[in.imm] = true;
            }
        }
        if (used_lib[L_SPLIT]) used_lib[L_BLOCK] = true;  // split makes a list
        std::vector<std::pair<size_t, size_t>> wanted;
        for (uint32_t i = 0; i < program.nimports; i++) {
            std::string name(program.imports[i].library.ptr, program.imports[i].library.len);
            if (name.find('.') == std::string::npos) name += ".dll";
            size_t l = library_at(name);
            wanted.push_back({l, a.image.libraries[l].functions.size()});
            a.image.libraries[l].functions.push_back(std::string(program.imports[i].name.ptr, program.imports[i].name.len));
        }
        bool c_library = used_lib[L_REAL_TEXT] || used_lib[L_TEXT_REAL];
        for (int r = L_FLOOR; r <= L_ATAN2; r++) c_library = c_library || used_lib[r];
        size_t c = 0, c_first = 0, shell = 0, shell_first = 0;
        if (c_library) {
            c = library_at("ucrtbase.dll");
            c_first = a.image.libraries[c].functions.size();
            for (const char* name : kCNames) a.image.libraries[c].functions.push_back(name);
        }
        const bool arguments = used_lib[L_ARG] || used_lib[L_ARG_COUNT];
        if (arguments) {
            shell = library_at("SHELL32.dll");
            shell_first = a.image.libraries[shell].functions.size();
            a.image.libraries[shell].functions.push_back("CommandLineToArgvW");
        }
        // Every list is complete, so places no longer move.
        foreign_slots.clear();
        for (const auto& w : wanted) foreign_slots.push_back(import_slot(w.first, w.second));
        if (c_library) {
            for (int i = 0; i < C_COUNT; i++) c_slot[i] = import_slot(c, c_first + i);
        }
        if (arguments) shell_slot = import_slot(shell, shell_first);
    }

    // Writes the digits of rcx backwards into [rbp-48 .. rbp-17], with a minus sign in front
    // when rdx is not zero and rcx is negative. Leaves rsi at the first digit and rcx at their count.
    void digit_text() {
        uint32_t positive = a.new_label(), narrow = a.new_label(), pair = a.new_label(), digit = a.new_label();
        uint32_t signed_text = a.new_label(), no_sign = a.new_label();
        a.mov(RAX, RCX);
        a.mov(R9, RDX);                 // signed?
        a.bytes({0x45, 0x31, 0xD2});    // xor r10d, r10d   (negative?)
        a.bytes({0x4D, 0x85, 0xC9});    // test r9, r9
        a.jcc(E, positive);
        a.test_self(RAX);
        a.jcc(GE, positive);
        a.bytes({0x48, 0xF7, 0xD8});    // neg rax: the unsigned result is the magnitude
        a.bytes({0x41, 0xBA});          // mov r10d, 1
        a.imm32(1);
        a.bind(positive);
        a.lea(RSI, RBP, -16);           // one past the last digit
        a.mov(R8, RAX);
        a.shift(5, R8, 32);
        a.jcc(E, narrow);
        // Each digit divides by ten with a multiply and a shift, as a compiler does for a
        // constant: a divide instruction costs far more than the rest of the loop.
        a.mov_imm(R11, static_cast<int64_t>(0xCCCCCCCCCCCCCCCDull));
        a.bind(digit);
        a.bytes({0x49, 0x89, 0xC0});    // mov r8, rax          (the number, before dividing)
        a.bytes({0x49, 0xF7, 0xE3});    // mul r11              (rdx = high half of rax * magic)
        a.bytes({0x48, 0xC1, 0xEA, 0x03});  // shr rdx, 3    (rdx = rax / 10)
        a.bytes({0x48, 0x89, 0xD0});    // mov rax, rdx         (the rest of the number)
        a.bytes({0x48, 0x8D, 0x14, 0x92});  // lea rdx, [rdx + rdx*4]  (5 * quotient)
        a.bytes({0x48, 0x01, 0xD2});    // add rdx, rdx         (10 * quotient)
        a.bytes({0x49, 0x29, 0xD0});    // sub r8, rdx          (r8 = the last digit)
        a.bytes({0x41, 0x80, 0xC0, '0'});   // add r8b, '0'
        a.bytes({0x48, 0xFF, 0xCE});    // dec rsi
        a.bytes({0x44, 0x88, 0x06});    // mov [rsi], r8b
        a.test_self(RAX);
        a.jcc(NE, digit);
        a.jmp(signed_text);
        // Below 2^32 two digits come at a time: the number divided by 100 is a 32-bit
        // multiply and a shift, and the pair of digits comes from a table.
        a.bind(narrow);
        a.rip_lea(R9, Fixup::RData, digit_pairs);
        a.bind(pair);
        a.mov(R8, RAX);
        a.bytes({0x48, 0x69, 0xD0, 0x1F, 0x85, 0xEB, 0x51});  // imul rdx, rax, 0x51EB851F
        a.shift(5, RDX, 37);            // rdx = the number / 100
        a.bytes({0x48, 0x6B, 0xC2, 0x64});  // imul rax, rdx, 100
        a.bytes({0x49, 0x29, 0xC0});    // sub r8, rax          (r8 = the last two digits)
        a.mov(RAX, RDX);                // the rest of the number
        a.bytes({0x47, 0x0F, 0xB7, 0x04, 0x41});  // movzx r8d, word [r9 + r8*2]
        a.bytes({0x48, 0x83, 0xEE, 0x02});  // sub rsi, 2
        a.bytes({0x66, 0x44, 0x89, 0x06});  // mov [rsi], r8w
        a.test_self(RAX);
        a.jcc(NE, pair);
        // A number below ten starts with a zero, which is not written.
        a.bytes({0x80, 0x3E, '0'});     // cmp byte [rsi], '0'
        a.jcc(NE, signed_text);
        a.bytes({0x48, 0xFF, 0xC6});    // inc rsi
        a.bind(signed_text);
        a.bytes({0x4D, 0x85, 0xD2});    // test r10, r10
        a.jcc(E, no_sign);
        a.bytes({0x48, 0xFF, 0xCE});
        a.bytes({0xC6, 0x06, '-'});     // mov byte [rsi], '-'
        a.bind(no_sign);
        a.lea(RCX, RBP, -16);
        a.bytes({0x48, 0x29, 0xF1});    // sub rcx, rsi
    }

    void runtime() {
        // release(rcx = text or null). A text of up to 16 characters that is kept goes back
        // on its list without a frame; any other takes the routine after it.
        uint32_t done = a.new_label(), framed = a.new_label();
        a.bind(rt(kRelease));
        a.test_self(RCX);
        a.jcc(E, done);
        a.bytes({0x48, 0x83, 0x39, 0x00});  // cmp qword [rcx], 0
        a.jcc(L, done);
        a.bytes({0x48, 0xFF, 0x09});  // dec qword [rcx]
        a.jcc(NE, done);
        a.load(R8, RCX, 8);
        a.with_imm(0, R8, 16);
        a.with_imm(7, R8, kTextSize[0]);
        a.jcc(A, framed);
        a.rip_load(RAX, Fixup::Data, kFreeCountSlot);
        a.with_imm(7, RAX, kTextKept);
        a.jcc(AE, framed);
        a.bytes({0x48, 0xFF, 0xC0});  // inc rax
        a.rip_store(Fixup::Data, kFreeCountSlot, RAX);
        a.rip_load(RAX, Fixup::Data, kFreeSlot);
        a.store(RCX, 0, RAX);  // where the count was: the next one kept
        a.rip_store(Fixup::Data, kFreeSlot, RCX);
        a.rip_load(RAX, Fixup::Data, kLiveSlot);
        a.bytes({0x48, 0xFF, 0xC8});  // dec rax
        a.rip_store(Fixup::Data, kLiveSlot, RAX);
        a.bind(done);
        a.byte(0xC3);
        a.bind(framed);
        a.push_frame();
        a.sub_rsp(128);
        a.store(RBP, -8, RCX);
        a.load(R8, RCX, 8);
        a.with_imm(0, R8, 16);
        uint32_t to_heap = a.new_label(), gone = a.new_label();
        for (int k = 0; k < kTextSizes; k++) {
            uint32_t bigger = a.new_label();
            a.with_imm(7, R8, kTextSize[k]);
            a.jcc(A, bigger);
            a.rip_load(RAX, Fixup::Data, kFreeCountSlot + 8 * k);
            a.with_imm(7, RAX, kTextKept);
            a.jcc(AE, to_heap);
            a.bytes({0x48, 0xFF, 0xC0});  // inc rax
            a.rip_store(Fixup::Data, kFreeCountSlot + 8 * k, RAX);
            a.rip_load(RAX, Fixup::Data, kFreeSlot + 8 * k);
            a.store(RCX, 0, RAX);  // where the count was: the next one kept
            a.rip_store(Fixup::Data, kFreeSlot + 8 * k, RCX);
            a.jmp(gone);
            a.bind(bigger);
        }
        a.bind(to_heap);
        a.rip_load(RCX, Fixup::Data, kHeapSlot);
        a.bytes({0x31, 0xD2});  // xor edx, edx
        a.load(R8, RBP, -8);
        a.call_import(kHeapFree);
        a.bind(gone);
        a.rip_load(RAX, Fixup::Data, kLiveSlot);
        a.bytes({0x48, 0xFF, 0xC8});  // dec rax
        a.rip_store(Fixup::Data, kLiveSlot, RAX);
        a.leave_ret();

        // retain(rcx = text or null)
        uint32_t kept = a.new_label();
        runtime_enter(kRetain);
        a.test_self(RCX);
        a.jcc(E, kept);
        a.bytes({0x48, 0x83, 0x39, 0x00});
        a.jcc(L, kept);
        a.bytes({0x48, 0xFF, 0x01});  // inc qword [rcx]
        a.bind(kept);
        a.leave_ret();

        // alloc(rcx = length) -> rax = new text with that length and one owner. A text of up
        // to 16 characters is taken from its list without a frame; any other takes the
        // routine after it.
        uint32_t failed = a.new_label(), alloc_framed = a.new_label();
        a.bind(rt(kAlloc));
        a.lea(R8, RCX, 16);
        a.with_imm(7, R8, kTextSize[0]);
        a.jcc(A, alloc_framed);
        a.rip_load(RAX, Fixup::Data, kFreeSlot);
        a.test_self(RAX);
        a.jcc(E, alloc_framed);
        a.load(R8, RAX, 0);
        a.rip_store(Fixup::Data, kFreeSlot, R8);
        a.rip_load(R8, Fixup::Data, kFreeCountSlot);
        a.bytes({0x49, 0xFF, 0xC8});  // dec r8
        a.rip_store(Fixup::Data, kFreeCountSlot, R8);
        a.store_imm(RAX, 0, 1);
        a.store(RAX, 8, RCX);
        a.rip_load(R8, Fixup::Data, kLiveSlot);
        a.bytes({0x49, 0xFF, 0xC0});  // inc r8
        a.rip_store(Fixup::Data, kLiveSlot, R8);
        a.byte(0xC3);
        a.bind(alloc_framed);
        a.push_frame();
        a.sub_rsp(128);
        a.store(RBP, -8, RCX);
        a.lea(R8, RCX, 16);
        uint32_t from_heap = a.new_label(), made = a.new_label();
        for (int k = 0; k < kTextSizes; k++) {
            uint32_t bigger = a.new_label(), none_kept = a.new_label();
            a.with_imm(7, R8, kTextSize[k]);
            a.jcc(A, bigger);
            a.rip_load(RAX, Fixup::Data, kFreeSlot + 8 * k);
            a.test_self(RAX);
            a.jcc(E, none_kept);
            a.load(RCX, RAX, 0);
            a.rip_store(Fixup::Data, kFreeSlot + 8 * k, RCX);
            a.rip_load(RCX, Fixup::Data, kFreeCountSlot + 8 * k);
            a.bytes({0x48, 0xFF, 0xC9});  // dec rcx
            a.rip_store(Fixup::Data, kFreeCountSlot + 8 * k, RCX);
            a.jmp(made);
            a.bind(none_kept);
            a.mov_imm(R8, kTextSize[k]);  // room for any text of this size
            a.jmp(from_heap);
            a.bind(bigger);
        }
        a.bind(from_heap);
        a.rip_load(RCX, Fixup::Data, kHeapSlot);
        a.bytes({0x31, 0xD2});
        a.call_import(kHeapAlloc);
        a.test_self(RAX);
        a.jcc(E, failed);
        a.bind(made);
        a.mov_imm(RCX, 1);
        a.store(RAX, 0, RCX);
        a.load(RCX, RBP, -8);
        a.store(RAX, 8, RCX);
        a.rip_load(RCX, Fixup::Data, kLiveSlot);
        a.bytes({0x48, 0xFF, 0xC1});  // inc rcx
        a.rip_store(Fixup::Data, kLiveSlot, RCX);
        a.leave_ret();
        a.bind(failed);
        halt_call(0, "out of memory", oom);

        // concat(rcx, rdx) -> rax
        runtime_enter(kConcat);
        keep_string_registers();
        a.store(RBP, -8, RCX);
        a.store(RBP, -16, RDX);
        a.load(RAX, RCX, 8);
        a.load(R8, RDX, 8);
        a.bytes({0x4C, 0x01, 0xC0});  // add rax, r8
        a.mov(RCX, RAX);
        a.call(rt(kAlloc));
        a.store(RBP, -24, RAX);
        a.lea(RDI, RAX, 16);
        a.load(RDX, RBP, -8);
        a.lea(RSI, RDX, 16);
        a.load(RCX, RDX, 8);
        a.copy_bytes();
        a.load(RDX, RBP, -16);
        a.lea(RSI, RDX, 16);
        a.load(RCX, RDX, 8);
        a.copy_bytes();
        a.load(RAX, RBP, -24);
        return_with_string_registers();

        // itos(rcx = value, rdx = signed) -> rax
        runtime_enter(kItos);
        keep_string_registers();
        digit_text();
        a.store(RBP, -8, RCX);
        a.store(RBP, -56, RSI);
        a.call(rt(kAlloc));
        a.lea(RDI, RAX, 16);
        a.load(RSI, RBP, -56);
        a.load(RCX, RBP, -8);
        a.copy_bytes();
        return_with_string_registers();

        // concat_digits(rcx = text, rdx = number, r8 = signed) -> rax = the text followed by
        // the digits of the number. The number gets no text of its own, so nothing frees one.
        runtime_enter(kConcatDigits);
        keep_string_registers();
        a.store(RBP, -8, RCX);
        a.mov(RCX, RDX);
        a.mov(RDX, R8);
        digit_text();
        a.store(RBP, -80, RCX);
        a.store(RBP, -56, RSI);
        a.load(RDX, RBP, -8);
        a.load(RAX, RDX, 8);
        a.rr(0x03, RAX, RCX);           // add rax, rcx
        a.mov(RCX, RAX);
        a.call(rt(kAlloc));
        a.store(RBP, -88, RAX);
        a.lea(RDI, RAX, 16);
        a.load(RDX, RBP, -8);
        a.lea(RSI, RDX, 16);
        a.load(RCX, RDX, 8);
        a.copy_bytes();
        a.load(RSI, RBP, -56);
        a.load(RCX, RBP, -80);
        a.copy_bytes();
        a.load(RAX, RBP, -88);
        return_with_string_registers();

        // text_eq(rcx, rdx) -> rax = 0 or 1. A leaf routine that uses only the volatile
        // registers, and no frame. Texts of eight bytes or more are compared a word at a
        // time, the last word ending the text and overlapping the one before it.
        uint32_t differ = a.new_label(), same = a.new_label(), words = a.new_label(), last = a.new_label(), bytes_left = a.new_label();
        a.bind(rt(kTextEq));
        a.load(RAX, RCX, 8);
        a.load(R8, RDX, 8);
        a.bytes({0x4C, 0x39, 0xC0});        // cmp rax, r8
        a.jcc(NE, differ);
        a.lea(R8, RCX, 16);
        a.lea(R9, RDX, 16);
        a.clear(R10);                       // the offset
        a.with_imm(7, RAX, 8);              // cmp rax, 8
        a.jcc(B, bytes_left);
        a.bind(words);
        a.mov(RCX, R10);
        a.with_imm(0, RCX, 8);
        a.rr(0x3B, RCX, RAX);               // cmp rcx, rax: a whole word left?
        a.jcc(A, last);
        a.bytes({0x4B, 0x8B, 0x14, 0x10});  // mov rdx, [r8 + r10]
        a.bytes({0x4B, 0x3B, 0x14, 0x11});  // cmp rdx, [r9 + r10]
        a.jcc(NE, differ);
        a.with_imm(0, R10, 8);
        a.jmp(words);
        a.bind(last);
        a.mov(R10, RAX);
        a.with_imm(5, R10, 8);              // the offset of the last word
        a.bytes({0x4B, 0x8B, 0x14, 0x10});  // mov rdx, [r8 + r10]
        a.bytes({0x4B, 0x3B, 0x14, 0x11});  // cmp rdx, [r9 + r10]
        a.jcc(NE, differ);
        a.bind(same);
        a.mov_imm(RAX, 1);
        a.byte(0xC3);
        a.bind(bytes_left);
        a.rr(0x3B, R10, RAX);               // cmp r10, rax
        a.jcc(E, same);
        a.bytes({0x43, 0x8A, 0x14, 0x10});  // mov dl, [r8 + r10]
        a.bytes({0x43, 0x3A, 0x14, 0x11});  // cmp dl, [r9 + r10]
        a.jcc(NE, differ);
        a.with_imm(0, R10, 1);
        a.jmp(bytes_left);
        a.bind(differ);
        a.bytes({0x31, 0xC0});              // xor eax, eax
        a.byte(0xC3);

        // write(ecx = which standard handle, rdx = text)
        runtime_enter(kWrite);
        a.store(RBP, -8, RDX);
        a.call_import(kGetStdHandle);
        a.mov(RCX, RAX);
        a.load(RDX, RBP, -8);
        a.load(R8, RDX, 8);
        a.lea(RDX, RDX, 16);
        a.lea(R9, RBP, -16);            // bytes written
        a.mov_imm(RAX, 0);
        a.store(RSP, 32, RAX);          // no overlapped structure
        a.call_import(kWriteFile);
        a.leave_ret();

        // say(rcx = text): the text and a new line on standard output
        runtime_enter(kSay);
        write_call(kStdOut, RCX);
        write_literal(kStdOut, newline);
        a.leave_ret();

        if (program.library) library_halt();
        else program_halt();

        // halt_stack: reached from a prologue, before the frame exists
        a.bind(rt(kHaltStack));
        a.bytes({0x48, 0x83, 0xE4, 0xF0});  // and rsp, -16
        halt_call(0, "tasks are nested too deeply", too_deep);

        uint32_t clean = a.new_label();
        runtime_enter(kLeakCheck);
        a.rip_load(RAX, Fixup::Data, kLiveSlot);
        a.test_self(RAX);
        a.jcc(E, clean);
        write_literal(kStdErr, leaked);
        write_literal(kStdErr, newline);
        exit_process(71);
        a.bind(clean);
        a.leave_ret();
    }

    // ───────────────────────── tasks ─────────────────────────

    struct Stub {
        uint32_t label;
        uint32_t line;
        const char* why;
        uint32_t reason;
    };

    int32_t out_bytes = 0;  // room for outgoing arguments, below the slots
    const XFunc* fn = nullptr;
    std::vector<uint32_t> reads;  // per slot, how many operands of the task name it
    std::vector<bool> reached;    // per slot, whether a pointer to it is ever made
    std::vector<int> saved;  // registers this task must give back unchanged
    std::vector<int> saved_decimals;  // and decimal ones, kept in the frame
    int32_t decimals_at = 0;          // where, from rsp
    bool host_decimals = false;       // whether an export must keep the host's
    std::vector<Stub> stubs;
    std::vector<std::pair<uint32_t, uint32_t>> stub_reasons;  // text -> rdata
    std::vector<uint32_t> foreign_slots;                      // per import, its place in the tables
    uint32_t lib_fail = 0;

    // A slot lives in a register or on the stack, as the optimiser chose.
    // Registers from 16 up are the decimal ones: `xmm_of` gives their number.
    int reg_of(int32_t s) const { return fn->regs[s] >= 0 && fn->regs[s] < 16 ? fn->regs[s] : -1; }
    int xmm_of(int32_t s) const { return fn->regs[s] >= 16 ? fn->regs[s] - 16 : -1; }
    int32_t slot(int32_t s) const { return out_bytes + 8 * s; }
    void get(int reg, int32_t s) {
        int r = reg_of(s);
        if (xmm_of(s) >= 0) a.sse(0x66, 0x7E, xmm_of(s), reg, true);  // movq reg, xmm
        else if (r < 0) a.load(reg, RSP, slot(s));
        else if (r != reg) a.mov(reg, r);
    }
    void put(int32_t s, int reg) {
        int r = fn->regs[s];
        if (r >= 16) {
            a.sse(0x66, 0x6E, r - 16, reg, true);  // movq xmm, reg
        } else if (r >= 0) {
            if (r != reg) a.mov(r, reg);
        } else if (r == -1) {
            a.store(RSP, slot(s), reg);
        }  // otherwise nothing ever reads it
    }
    // Where to build a result for `dst`.
    int work(int32_t dst) const { return reg_of(dst) >= 0 ? reg_of(dst) : RAX; }
    // The register already holding a slot, or `spare` after loading it.
    int in_register(int32_t s, int spare) {
        if (reg_of(s) >= 0) return reg_of(s);
        get(spare, s);
        return spare;
    }

    // The second operand is a slot, or an immediate when `b` is negative.
    void get_b(int reg, const XInst& in) {
        if (in.b < 0) a.mov_imm(reg, in.imm2);
        else get(reg, in.b);
    }

    // Whether the slot released at `i` surely holds zero, which frees nothing: the last
    // write to it is a constant zero, with no label between, and its address is never taken.
    bool holds_zero(uint32_t i) const {
        const int32_t s = fn->code[i].a;
        if (s < 0 || static_cast<uint32_t>(s) >= fn->nslots || reached[static_cast<size_t>(s)]) return false;
        for (uint32_t j = i; j > 0; j--) {
            const XInst& in = fn->code[j - 1];
            if (in.op == X_LABEL) return false;
            if (in.dst == s) return in.op == X_CONST && in.imm == 0;
        }
        return false;
    }

    // Whether the itos at `i` makes the number for the concat right after it, and nothing
    // but releases reads its text. Its text is then never made.
    bool digits_for_concat(uint32_t i) const {
        const XInst& ix = fn->code[i];
        if (ix.op != X_ITOS || ix.dst < 0 || ix.dst == ix.a || i + 1 >= fn->ncode) return false;
        const XInst& cat = fn->code[i + 1];
        if (cat.op != X_CONCAT || cat.b != ix.dst || cat.a == ix.dst || cat.dst == ix.dst) return false;
        if (reached[static_cast<size_t>(ix.dst)]) return false;
        for (uint32_t k = 0; k < fn->ncode; k++) {
            if (k == i || k == i + 1) continue;
            const XInst& in = fn->code[k];
            if ((in.a == ix.dst || in.b == ix.dst) && in.op != X_RELEASE) return false;
        }
        return true;
    }

    // The itos at `i` and the concat after it, in the routine that makes both.
    void concat_digits(uint32_t i) {
        const XInst& ix = fn->code[i];
        const XInst& cat = fn->code[i + 1];
        get(RCX, cat.a);
        get(RDX, ix.a);
        a.mov_imm(R8, ix.sign);
        a.call(rt(kConcatDigits));
        put(cat.dst, RAX);
        a.clear(RAX);
        put(ix.dst, RAX);  // no text was made for the number, so releasing it does nothing
    }

    // An index whose address nothing but the load or store right after it reads is
    // not written down: that instruction reads or writes [base + index * 8] itself.
    // The `addi` that takes the items of a list block just before such an index is
    // folded in too, into the displacement. Emits the instructions and returns how
    // many come after `i`, or 0 when none applies.
    uint32_t folded(uint32_t i) {
        const XInst& head = fn->code[i];
        if (head.op != X_INDEX && head.op != X_ADDI) return 0;
        const bool offset = head.op == X_ADDI;
        const uint32_t k = offset ? i + 1 : i;  // the index
        if (k + 1 >= fn->ncode) return 0;
        const XInst& ix = fn->code[k];
        if (ix.op != X_INDEX || ix.width == 32 || ix.imm != 1 || ix.a < 0 || ix.b < 0) return 0;
        const XInst& use = fn->code[k + 1];
        if ((use.op != X_LOAD && use.op != X_STORE) || use.width == 32 || use.a != ix.dst) return 0;
        if (reads[static_cast<size_t>(ix.dst)] != 1 || reached[static_cast<size_t>(ix.dst)]) return 0;
        if (offset) {
            const size_t d = static_cast<size_t>(head.dst);
            if (ix.a != head.dst || head.a < 0 || reads[d] != 1 || reached[d]) return 0;
        }
        int base = in_register(offset ? head.a : ix.a, RCX);
        int index = in_register(ix.b, RDX);
        const int32_t disp = static_cast<int32_t>(8 * (use.imm + (offset ? head.imm : 0)));
        if (use.op == X_LOAD) {
            int w = work(use.dst);
            a.load_indexed(w, base, index, disp);
            put(use.dst, w);
        } else {
            if (use.b < 0) a.mov_imm(RAX, use.imm2);
            int value = use.b < 0 ? RAX : in_register(use.b, RAX);
            a.store_indexed(base, index, disp, value);
        }
        return k + 1 - i;
    }
    // The condition that holds after ucomisd for a decimal comparison of kind `sub`.
    static CC ordered(uint8_t sub) {
        static const CC table[] = {E, NE, B, BE, A, AE};
        return table[sub];
    }
    // Compares two decimals with ucomisd. No value is ever unordered, so flags say how they compare.
    void compare_decimals(const XInst& in, uint32_t at) {
        const int left = in_decimal(in.a, 0);
        int right = 1;
        if (at > 0 && folds_into_compare(at - 1)) {
            a.mov_imm(RAX, fn->code[at - 1].imm);
            a.sse(0x66, 0x6E, right, RAX, true);  // movq xmm1, rax
        } else {
            right = in_decimal(in.b, 1);
        }
        a.sse(0x66, 0x2E, left, right);
    }
    // A comparison whose flag only the branch right after it reads becomes that branch.
    // Emits both and returns true when it applies.
    bool branch_on_compare(uint32_t i, const std::vector<uint32_t>& local) {
        const XInst& cmp = fn->code[i];
        if (cmp.op != X_FCMP || cmp.sub > X_GE || i + 1 >= fn->ncode) return false;
        const XInst& br = fn->code[i + 1];
        const size_t flag = static_cast<size_t>(cmp.dst);
        if ((br.op != X_JZ && br.op != X_JNZ) || br.a != cmp.dst || reads[flag] != 1 || reached[flag]) return false;
        compare_decimals(cmp, i);
        const CC cc = ordered(cmp.sub);
        a.jcc(br.op == X_JZ ? static_cast<CC>(cc ^ 1) : cc, local[static_cast<size_t>(br.imm)]);  // jump when it fails
        return true;
    }
    // A decimal register holding a slot: its own, or `spare` after loading it.
    int in_decimal(int32_t s, int spare) {
        if (xmm_of(s) >= 0) return xmm_of(s);
        load_decimal(spare, s);
        return spare;
    }
    void load_decimal(int x, int32_t s) {
        if (xmm_of(s) >= 0) {
            if (xmm_of(s) != x) a.sse(0x66, 0x28, x, xmm_of(s));  // movapd
        } else if (reg_of(s) >= 0) {
            a.sse(0x66, 0x6E, x, reg_of(s), true);
        } else {
            a.sse_slot(0xF2, 0x10, x, slot(s));  // movsd
        }
    }
    void store_decimal(int32_t s, int x) {
        if (xmm_of(s) >= 0) {
            if (xmm_of(s) != x) a.sse(0x66, 0x28, xmm_of(s), x);
        } else if (reg_of(s) >= 0) {
            a.sse(0x66, 0x7E, x, reg_of(s), true);
        } else if (fn->regs[s] == -1) {
            a.sse_slot(0xF2, 0x11, x, slot(s));
        }
    }

    // w = w <op> b, for add, subtract and compare.
    void alu(uint8_t opcode, int extension, int w, const XInst& in) {
        if (in.b >= 0) {
            if (reg_of(in.b) >= 0) a.rr(opcode, w, reg_of(in.b));
            else if (xmm_of(in.b) >= 0) { get(RCX, in.b); a.rr(opcode, w, RCX); }
            else a.mem(opcode, w, RSP, slot(in.b));
        } else if (fits32(in.imm2)) {
            a.with_imm(extension, w, in.imm2);
        } else {
            a.mov_imm(RCX, in.imm2);
            a.rr(opcode, w, RCX);
        }
    }
    void signed_multiply(int w, const XInst& in) {
        if (in.b >= 0) {
            if (reg_of(in.b) >= 0) a.imul(w, reg_of(in.b));
            else if (xmm_of(in.b) >= 0) { get(RCX, in.b); a.imul(w, RCX); }
            else a.imul_slot(w, slot(in.b));
        } else if (fits32(in.imm2)) {
            a.imul_imm(w, w, in.imm2);
        } else {
            a.mov_imm(RCX, in.imm2);
            a.imul(w, RCX);
        }
    }
    void compare(const XInst& in) { alu(0x3B, 7, in_register(in.a, RAX), in); }

    uint32_t reason_text(const char* why) {
        uint32_t len = static_cast<uint32_t>(strlen(why));
        for (auto& r : stub_reasons) {
            const uint8_t* at = &a.image.rdata[r.second + 16];
            if (r.first == len && memcmp(at, why, len) == 0) return r.second;
        }
        uint32_t offset = text(why);
        stub_reasons.push_back({len, offset});
        return offset;
    }

    uint32_t stub(uint32_t line, const char* why) {
        uint32_t label = a.new_label();
        stubs.push_back({label, line, why, reason_text(why)});
        return label;
    }

    // Halt unless the value in `reg` fits the integer of this width.
    void fits(int reg, int width, bool sign, uint32_t line) {
        if (width >= 64) return;
        uint32_t bad = stub(line, "number out of range");
        if (sign) {
            int64_t high = (int64_t(1) << (width - 1)) - 1;
            a.mov_imm(RCX, -high - 1);
            a.rr(0x3B, reg, RCX);
            a.jcc(L, bad);
            a.mov_imm(RCX, high);
            a.rr(0x3B, reg, RCX);
            a.jcc(G, bad);
        } else {
            a.mov_imm(RCX, static_cast<int64_t>((uint64_t(1) << width) - 1));
            a.rr(0x3B, reg, RCX);
            a.jcc(A, bad);
        }
    }

    // Division by a fixed number of 2 or more, done with shifts and multiplies,
    // which are many times faster than the divide instruction.
    void divide_by_constant(const XInst& in) {
        const bool sign = in.sign != 0;
        const bool mod = in.op == X_MOD;
        const uint64_t d = static_cast<uint64_t>(in.imm2);
        if ((d & (d - 1)) == 0) {
            int k = 0;
            while ((uint64_t(1) << k) != d) k++;
            // Work in the destination itself: its register is never RAX, RCX or RDX.
            const int w = work(in.dst);
            if (mod || !sign) {
                get(w, in.a);  // n is needed only once
                if (mod) {
                    // With a positive divisor, `mod` is just the low bits.
                    if (fits32(in.imm2 - 1)) {
                        a.with_imm(4, w, in.imm2 - 1);  // and
                    } else {
                        a.mov_imm(RDX, in.imm2 - 1);
                        a.rr(0x23, w, RDX);
                    }
                } else {
                    a.shift(5, w, k);  // shr
                }
            } else {
                // Round toward zero: add d-1 first when n is negative. A conditional move on
                // the sign of n picks the sum, so the quotient is three steps after n, not four.
                get(RCX, in.a);  // n is needed twice
                if (fits32(in.imm2 - 1)) {
                    a.lea(RAX, RCX, static_cast<int32_t>(in.imm2 - 1));  // n + (d - 1)
                } else {
                    a.mov_imm(RAX, in.imm2 - 1);
                    a.rr(0x03, RAX, RCX);
                }
                a.mov(w, RCX);
                a.test_reg(RCX);
                a.cmov(S, w, RAX);
                a.shift(7, w, k);
            }
            put(in.dst, w);
            return;
        }
        get(RCX, in.a);  // n
        if (sign) {
            Magic m = magic_signed(d);
            a.mov_imm(RAX, static_cast<int64_t>(m.multiplier));
            a.bytes({0x48, 0xF7, 0xE9});  // imul rcx
            if (static_cast<int64_t>(m.multiplier) < 0) a.rr(0x03, RDX, RCX);
            a.shift(7, RDX, m.shift);
            a.mov(RAX, RCX);
            a.shift(5, RAX, 63);
            a.rr(0x03, RAX, RDX);  // quotient
        } else {
            Magic m{};
            if (in.imm > 0 && bounded_magic(d, static_cast<uint64_t>(in.imm - 1), m)) {
                // The number is below its ceiling, so the product fits in the low half.
                a.mov_imm(RAX, static_cast<int64_t>(m.multiplier));
                a.imul(RAX, RCX);
                a.shift(5, RAX, m.shift);
            } else {
                m = magic_unsigned(d);
                a.mov_imm(RAX, static_cast<int64_t>(m.multiplier));
                a.bytes({0x48, 0xF7, 0xE1});  // mul rcx
                if (m.add) {
                    a.mov(RAX, RCX);
                    a.rr(0x2B, RAX, RDX);
                    a.shift(5, RAX, 1);
                    a.rr(0x03, RAX, RDX);
                    a.shift(5, RAX, m.shift - 1);
                } else {
                    a.mov(RAX, RDX);
                    a.shift(5, RAX, m.shift);
                }
            }
        }
        if (!mod) {
            put(in.dst, RAX);
            return;
        }
        // remainder = n - quotient * d
        if (fits32(in.imm2)) {
            a.imul_imm(RAX, RAX, in.imm2);
        } else {
            a.mov_imm(RDX, in.imm2);
            a.imul(RAX, RDX);
        }
        a.mov(RDX, RCX);
        a.rr(0x2B, RDX, RAX);
        if (sign) {
            uint32_t settled = a.new_label();
            a.test_reg(RDX);
            a.jcc(GE, settled);
            a.mov_imm(RAX, in.imm2);
            a.rr(0x03, RDX, RAX);
            a.bind(settled);
        }
        put(in.dst, RDX);
    }

    void divide(const XInst& in) {
        const bool sign = in.sign != 0;
        const bool mod = in.op == X_MOD;
        const bool constant = in.b < 0 && (sign ? in.imm2 >= 2 : static_cast<uint64_t>(in.imm2) >= 2);
        if (constant && (sign || in.imm2 > 0)) {
            divide_by_constant(in);
            return;
        }
        get(RAX, in.a);
        get_b(RCX, in);
        a.test_reg(RCX);
        a.jcc(E, stub(in.line, "division by zero"));
        if (!sign) {
            a.bytes({0x31, 0xD2});        // xor edx, edx
            a.bytes({0x48, 0xF7, 0xF1});  // div rcx
            if (mod) a.mov(RAX, RDX);
        } else {
            // Dividing the lowest number by -1 faults in hardware, so -1 is
            // handled without dividing.
            uint32_t ordinary = a.new_label(), done = a.new_label();
            a.bytes({0x48, 0x83, 0xF9, 0xFF});  // cmp rcx, -1
            a.jcc(NE, ordinary);
            if (mod) {
                a.bytes({0x31, 0xC0});  // xor eax, eax
            } else {
                a.bytes({0x48, 0xF7, 0xD8});  // neg rax
                a.jcc(O, stub(in.line, "number overflow"));
            }
            a.jmp(done);
            a.bind(ordinary);
            a.bytes({0x48, 0x99});        // cqo
            a.bytes({0x48, 0xF7, 0xF9});  // idiv rcx
            if (mod) {
                // `mod` takes the sign of the divisor.
                uint32_t settled = a.new_label();
                a.test_reg(RDX);
                a.jcc(E, settled);
                a.mov(RAX, RDX);
                a.rr(0x33, RAX, RCX);  // xor
                a.jcc(GE, settled);
                a.rr(0x03, RDX, RCX);
                a.bind(settled);
                a.mov(RAX, RDX);
            }
            a.bind(done);
        }
        fits(RAX, in.width, sign, in.line);
        put(in.dst, RAX);
    }

    void arithmetic(const XInst& in) {
        const bool sign = in.sign != 0;
        if (in.op == X_DIV || in.op == X_MOD) {
            divide(in);
            return;
        }
        if (in.op == X_WADD || in.op == X_WSUB || in.op == X_WMUL) {
            // A whole-word result needs no narrowing, so it is built where its destination
            // lives, as the checked operations do. Narrower ones are built in rax.
            const bool whole = in.width == 64;
            int w = whole ? work(in.dst) : RAX;
            if (whole && in.b >= 0 && reg_of(in.b) == w) w = RAX;
            get(w, in.a);
            if (in.op == X_WADD) alu(0x03, 0, w, in);
            else if (in.op == X_WSUB) alu(0x2B, 5, w, in);
            else signed_multiply(w, in);  // the low bits do not depend on the sign
            if (!whole) {
                // Keep only the low bits, widened again by the kind's sign.
                switch (in.width) {
                    case 8: a.bytes({0x48, 0x0F, static_cast<uint8_t>(sign ? 0xBE : 0xB6), 0xC0}); break;
                    case 16: a.bytes({0x48, 0x0F, static_cast<uint8_t>(sign ? 0xBF : 0xB7), 0xC0}); break;
                    case 32:
                        if (sign) a.bytes({0x48, 0x63, 0xC0});
                        else a.bytes({0x89, 0xC0});
                        break;
                    default: break;
                }
            }
            put(in.dst, w);
            return;
        }
        if (in.op == X_MUL && !sign) {
            get(RAX, in.a);
            get_b(RCX, in);
            a.bytes({0x48, 0xF7, 0xE1});  // mul rcx
            a.jcc(O, stub(in.line, "number overflow"));
            fits(RAX, in.width, sign, in.line);
            put(in.dst, RAX);
            return;
        }
        // Work straight in the destination unless that would overwrite `b`.
        // A failed check halts, so a half-written destination is never seen.
        int w = work(in.dst);
        if (in.b >= 0 && reg_of(in.b) == w) w = RAX;
        get(w, in.a);
        if (in.op == X_ADD) {
            alu(0x03, 0, w, in);
            a.jcc(sign ? O : B, stub(in.line, "number overflow"));
        } else if (in.op == X_SUB) {
            alu(0x2B, 5, w, in);
            a.jcc(sign ? O : B, stub(in.line, "number overflow"));
        } else {
            signed_multiply(w, in);
            a.jcc(O, stub(in.line, "number overflow"));
        }
        fits(w, in.width, sign, in.line);
        put(in.dst, w);
    }

    void epilogue() {
        for (size_t i = 0; i < saved_decimals.size(); i++)
            a.sse_slot(0xF2, 0x10, saved_decimals[i], decimals_at + static_cast<int32_t>(8 * i));
        if (saved.empty()) {
            a.leave_ret();
            return;
        }
        a.lea(RSP, RBP, -static_cast<int32_t>(8 * saved.size()));
        for (size_t i = saved.size(); i > 0; i--) a.pop(saved[i - 1]);
        a.pop(RBP);
        a.byte(0xC3);
    }

    bool instruction(const XInst& in, const std::vector<uint32_t>& local, uint32_t at) {
        static const CC with_sign[] = {E, NE, L, LE, G, GE};
        static const CC without[] = {E, NE, B, BE, A, AE};
        switch (in.op) {
            case X_CONST: {
                if (folds_into_compare(at)) break;  // the comparison after it loads it
                if (fn->regs[in.dst] == -1 && fits32(in.imm)) {
                    a.store_imm(RSP, slot(in.dst), in.imm);
                    break;
                }
                int w = work(in.dst);
                a.mov_imm(w, in.imm);
                put(in.dst, w);
                break;
            }
            case X_COPY: {
                if (xmm_of(in.a) >= 0 && fn->regs[in.dst] != -2) {
                    store_decimal(in.dst, xmm_of(in.a));
                    break;
                }
                if (xmm_of(in.dst) >= 0) {
                    load_decimal(xmm_of(in.dst), in.a);
                    break;
                }
                if (reg_of(in.a) >= 0) {
                    put(in.dst, reg_of(in.a));
                    break;
                }
                int w = work(in.dst);
                get(w, in.a);
                put(in.dst, w);
                break;
            }
            case X_ADDR: {
                int w = work(in.dst);
                a.lea(w, RSP, slot(in.a + static_cast<int32_t>(in.imm)));
                put(in.dst, w);
                break;
            }
            case X_LOAD: {
                int base = in_register(in.a, RCX);
                int w = work(in.dst);
                if (in.width == 32) a.mem32(0x8B, w, base, static_cast<int32_t>(8 * in.imm));
                else a.load(w, base, static_cast<int32_t>(8 * in.imm));
                put(in.dst, w);
                break;
            }
            case X_STORE: {
                int base = in_register(in.a, RCX);
                int32_t at = static_cast<int32_t>(8 * in.imm);
                if (in.width == 32 && in.b < 0) {
                    a.mem32(0xC7, 0, base, at);
                    a.imm32(in.imm2);
                } else if (in.width == 32) {
                    a.mem32(0x89, in_register(in.b, RAX), base, at);
                } else if (in.b < 0 && fits32(in.imm2)) {
                    a.store_imm(base, at, in.imm2);
                } else if (in.b < 0) {
                    a.mov_imm(RAX, in.imm2);
                    a.store(base, at, RAX);
                } else {
                    a.store(base, at, in_register(in.b, RAX));
                }
                break;
            }
            case X_ADDI: {
                int base = in_register(in.a, RCX);
                int w = work(in.dst);
                a.lea(w, base, static_cast<int32_t>(8 * in.imm));
                put(in.dst, w);
                break;
            }
            case X_ADD: case X_SUB: case X_MUL: case X_DIV: case X_MOD:
            case X_WADD: case X_WSUB: case X_WMUL:
                arithmetic(in);
                break;
            case X_NEG:
                get(RAX, in.a);
                a.bytes({0x48, 0xF7, 0xD8});
                a.jcc(O, stub(in.line, "number overflow"));
                fits(RAX, in.width, true, in.line);
                put(in.dst, RAX);
                break;
            case X_NOT: {
                int w = work(in.dst);
                get(w, in.a);
                a.with_imm(6, w, 1);  // xor w, 1
                put(in.dst, w);
                break;
            }
            case X_CMP: {
                if (in.sub > X_GE) return false;
                CC cc = in.sign ? with_sign[in.sub] : without[in.sub];
                compare(in);
                a.bytes({0x0F, static_cast<uint8_t>(0x90 | cc), 0xC0});  // setcc al
                a.bytes({0x0F, 0xB6, 0xC0});                              // movzx eax, al
                put(in.dst, RAX);
                break;
            }
            case X_JCMP:
                if (in.sub > X_GE) return false;
                compare(in);
                a.jcc(in.sign ? with_sign[in.sub] : without[in.sub], local[static_cast<size_t>(in.imm)]);
                break;
            case X_RANGE: {
                uint32_t bad = stub(in.line, in.sub ? "item outside the row" : "number out of range");
                get(RAX, in.a);
                a.mov_imm(RCX, in.imm);
                a.cmp_rax_rcx();
                a.jcc(in.sign ? L : B, bad);
                a.mov_imm(RCX, in.imm2);
                a.cmp_rax_rcx();
                a.jcc(in.sign ? G : A, bad);
                break;
            }
            case X_LABEL: a.bind(local[static_cast<size_t>(in.imm)]); break;
            case X_JMP: a.jmp(local[static_cast<size_t>(in.imm)]); break;
            case X_JZ:
            case X_JNZ:
                a.test_reg(in_register(in.a, RAX));
                a.jcc(in.op == X_JZ ? E : NE, local[static_cast<size_t>(in.imm)]);
                break;
            case X_TEXT: {
                int w = work(in.dst);
                literal_to(w, strings[static_cast<size_t>(in.imm)]);
                put(in.dst, w);
                break;
            }
            case X_SAY:
                get(RCX, in.a);
                a.call(rt(kSay));
                break;
            case X_SAY_ERR:
                get(RDX, in.a);
                write_call(kStdErr, RDX);
                write_literal(kStdErr, newline);
                break;
            case X_CONCAT:
                get(RCX, in.a);
                get(RDX, in.b);
                a.call(rt(kConcat));
                put(in.dst, RAX);
                break;
            case X_ITOS:
                get(RCX, in.a);
                a.mov_imm(RDX, in.sign);
                a.call(rt(kItos));
                put(in.dst, RAX);
                break;
            case X_TEQ:
                get(RCX, in.a);
                get(RDX, in.b);
                a.call(rt(kTextEq));
                put(in.dst, RAX);
                break;
            case X_RETAIN: {
                get(RCX, in.a);
                uint32_t kept = a.new_label();
                a.test_self(RCX);
                a.jcc(E, kept);
                a.bytes({0x48, 0x83, 0x39, 0x00});  // cmp qword [rcx], 0
                a.jcc(L, kept);
                a.bytes({0x48, 0xFF, 0x01});        // inc qword [rcx]
                a.bind(kept);
                break;
            }
            case X_RELEASE:
                get(RCX, in.a);
                release_text();
                break;
            case X_INDEX: {
                int base = in_register(in.a, RCX);
                get_b(RAX, in);
                if (in.imm != 1) a.imul_imm(RAX, RAX, in.imm);
                if (in.width == 32) {  // items of four bytes
                    a.shift(4, RAX, 2);
                    a.rr(0x03, RAX, base);
                } else {
                    a.scaled_address(RAX, base, RAX);  // rax = base + rax * 8
                }
                put(in.dst, RAX);
                break;
            }
            case X_WRITE:
                get(RDX, in.a);
                write_call(kStdOut, RDX);
                break;
            case X_CLEAR:
            case X_HOME:
                literal_to(RCX, in.op == X_CLEAR ? clear_screen : go_home);
                a.call(rt(kControl));
                break;
            case X_KEY:
                a.call(rt(kKey));
                put(in.dst, RAX);
                break;
            case X_MILLIS:
                a.call(rt(kMillis));
                put(in.dst, RAX);
                break;
            case X_WAIT:
                get(RCX, in.a);
                a.call(rt(kWait));
                break;
            case X_EXTEND:
                get(RAX, in.a);
                if (in.sub) truth_rax();
                else extend_rax(in.width, in.sign);
                put(in.dst, RAX);
                break;
            case X_CSTRING:
            case X_FROM_C:
                get(RCX, in.a);
                a.call(rt(in.op == X_CSTRING ? kToC : kFromC));
                put(in.dst, RAX);
                break;
            case X_FFI:
                // The values are already where the Windows convention wants the
                // fifth and later ones; load the first four into both kinds of
                // register, since a decimal is passed in an xmm one.
                a.load(RCX, RSP, 0);
                a.load(RDX, RSP, 8);
                a.load(R8, RSP, 16);
                a.load(R9, RSP, 24);
                a.bytes({0x66, 0x48, 0x0F, 0x6E, 0xC1});  // movq xmm0, rcx
                a.bytes({0x66, 0x48, 0x0F, 0x6E, 0xCA});  // movq xmm1, rdx
                a.bytes({0x66, 0x49, 0x0F, 0x6E, 0xD0});  // movq xmm2, r8
                a.bytes({0x66, 0x49, 0x0F, 0x6E, 0xD9});  // movq xmm3, r9
                a.call_slot(foreign_slots[static_cast<size_t>(in.imm)]);
                if (in.sub) rax_from_xmm0();
                put(in.dst, RAX);
                break;
            case X_REAL: return real_instruction(in, at);
            case X_BITS: return bit_instruction(in);
            case X_FCMP: {
                if (in.sub > X_GE) return false;
                compare_decimals(in, at);
                a.bytes({0x0F, static_cast<uint8_t>(0x90 | ordered(in.sub)), 0xC0});
                a.bytes({0x0F, 0xB6, 0xC0});
                put(in.dst, RAX);
                break;
            }
            case X_LIB:
                a.load(RCX, RSP, 0);
                a.load(RDX, RSP, 8);
                a.load(R8, RSP, 16);
                a.call(lib(static_cast<int>(in.imm)));
                put(in.dst, RAX);
                break;
            case X_ARG: {
                int32_t at = static_cast<int32_t>(8 * in.imm);
                if (in.a < 0 && fits32(in.imm2)) {
                    a.store_imm(RSP, at, in.imm2);
                } else if (in.a < 0) {
                    a.mov_imm(RAX, in.imm2);
                    a.store(RSP, at, RAX);
                } else {
                    a.store(RSP, at, in_register(in.a, RAX));
                }
                break;
            }
            case X_CALL:
                a.call(func_label + static_cast<uint32_t>(in.imm));
                put(in.dst, RAX);
                break;
            case X_FUNC_ADDR:
                a.lea_label(RAX, func_label + static_cast<uint32_t>(in.imm));
                put(in.dst, RAX);
                break;
            case X_CALL_PTR:
                get(RAX, in.a);
                a.call_reg(RAX);
                put(in.dst, RAX);
                break;
            case X_RET:
                a.mov_imm(RAX, in.imm);
                epilogue();
                break;
            case X_HALT: {
                const XStr& why = program.strings[in.imm];
                halt_call(in.line, std::string(why.ptr, why.len), strings[static_cast<size_t>(in.imm)]);
                break;
            }
            case X_EXIT:
                exit_process(static_cast<int32_t>(in.imm));
                break;
            case X_LEAK_CHECK: a.call(rt(kLeakCheck)); break;
            default: return false;
        }
        return true;
    }

    bool function(uint32_t index) {
        const XFunc& f = program.funcs[index];
        fn = &f;
        uint32_t args = 0;
        for (uint32_t i = 0; i < f.ncode; i++) {
            if (f.code[i].op == X_ARG && f.code[i].imm + 1 > args) args = static_cast<uint32_t>(f.code[i].imm + 1);
            // Room Windows functions expect, and that `.lib` reads its values from.
            if ((f.code[i].op == X_FFI || f.code[i].op == X_LIB) && args < 4) args = 4;
        }
        out_bytes = static_cast<int32_t>(8 * args);

        saved.clear();
        for (int reg : {int(RBX), int(RSI), int(RDI), 12, 13, 14, 15}) {
            for (uint32_t s = 0; s < f.nslots; s++) {
                if (f.regs[s] == reg) {
                    saved.push_back(reg);
                    break;
                }
            }
        }

        saved_decimals.clear();
        for (int x = 6; x < 16; x++) {
            for (uint32_t s = 0; s < f.nslots; s++) {
                if (f.regs[s] == 16 + x) {
                    saved_decimals.push_back(x);
                    break;
                }
            }
        }
        decimals_at = out_bytes + static_cast<int32_t>(8 * f.nframe);

        uint64_t size = (uint64_t(args) + f.nframe + saved_decimals.size()) * 8;
        size = (size + 15) & ~uint64_t(15);
        if (saved.size() % 2) size += 8;  // keep the stack 16-byte aligned
        if (size > kStackReserve / 2) return false;
        int32_t frame = static_cast<int32_t>(size);

        std::vector<uint32_t> local(f.nlabels);
        for (uint32_t& l : local) l = a.new_label();
        stubs.clear();

        // Which slots are named how often, and which a pointer can reach. An index may be
        // folded only into the one instruction that reads it.
        reads.assign(f.nslots, 0);
        reached.assign(f.nslots, false);
        for (uint32_t i = 0; i < f.ncode; i++) {
            const XInst& in = f.code[i];
            if (in.a >= 0 && static_cast<uint32_t>(in.a) < f.nslots) reads[static_cast<size_t>(in.a)] += 1;
            if (in.b >= 0 && static_cast<uint32_t>(in.b) < f.nslots) reads[static_cast<size_t>(in.b)] += 1;
            if (in.op == X_ADDR) {
                const int64_t end = std::min<int64_t>(in.a + in.imm + in.imm2, f.nslots);
                for (int64_t s = in.a + in.imm; s < end; s++) reached[static_cast<size_t>(s)] = true;
            }
        }

        // Where loops begin, so that each can start on a fresh 16 bytes and run
        // at the same speed wherever the code before it ends.
        std::vector<bool> seen(f.nlabels), loops(f.nlabels);
        for (uint32_t i = 0; i < f.ncode; i++) {
            const XInst& in = f.code[i];
            if (in.op == X_LABEL) seen[static_cast<size_t>(in.imm)] = true;
            if ((in.op == X_JMP || in.op == X_JZ || in.op == X_JNZ || in.op == X_JCMP) && seen[static_cast<size_t>(in.imm)])
                loops[static_cast<size_t>(in.imm)] = true;
        }

        a.align();
        a.bind(func_label + index);
        a.push_frame();
        // Stop before running off the stack, with a message instead of a crash.
        a.lea(RAX, RSP, -(frame + 64));
        a.rip_load(RCX, Fixup::Data, kStackLimitSlot);
        a.cmp_rax_rcx();
        a.jcc(B, rt(kHaltStack));
        for (int reg : saved) a.push(reg);
        // Windows grows the stack one page at a time, so touch each page in order.
        if (frame >= 4096) {
            uint32_t page = a.new_label();
            a.mov_imm(RAX, frame / 4096);
            a.bind(page);
            a.sub_rsp(4096);
            a.bytes({0x48, 0x85, 0x24, 0x24});  // test [rsp], rsp
            a.bytes({0x48, 0xFF, 0xC8});        // dec rax
            a.jcc(NE, page);
            if (frame % 4096) a.sub_rsp(frame % 4096);
        } else if (frame) {
            a.sub_rsp(frame);
        }
        for (size_t i = 0; i < saved_decimals.size(); i++)
            a.sse_slot(0xF2, 0x11, saved_decimals[i], decimals_at + static_cast<int32_t>(8 * i));
        // Slots read before they are written start at zero.
        if (f.nzero > 16 && f.nzero == f.nslots && f.nframe == f.nslots) {
            a.push(RDI);  // it may belong to the caller
            a.lea(RDI, RSP, out_bytes + 8);
            a.mov_imm(RCX, f.nslots);
            a.bytes({0x31, 0xC0});        // xor eax, eax
            a.bytes({0xF3, 0x48, 0xAB});  // rep stosq
            a.pop(RDI);
        } else {
            for (uint32_t i = 0; i < f.nzero; i++) {
                int32_t s = static_cast<int32_t>(f.zero[i]);
                if (f.regs[s] >= 16) a.sse(0x66, 0x57, f.regs[s] - 16, f.regs[s] - 16);  // xorpd
                else if (f.regs[s] >= 0) a.clear(f.regs[s]);
                else if (f.regs[s] == -1) a.store_imm(RSP, slot(s), 0);
            }
        }
        for (uint32_t i = 0; i < f.nparams; i++) {
            if (f.regs[i] == -2) continue;
            int w = work(static_cast<int32_t>(i));
            a.load(w, RBP, static_cast<int32_t>(16 + 8 * i));
            put(static_cast<int32_t>(i), w);
        }

        for (uint32_t i = 0; i < f.ncode; i++) {
            const XInst& in = f.code[i];
            if (in.op == X_LABEL && loops[static_cast<size_t>(in.imm)]) a.align();
            if (in.op == X_RELEASE && holds_zero(i)) continue;
            if (digits_for_concat(i)) {  // consumed the next instruction too
                concat_digits(i);
                i++;
                continue;
            }
            if (uint32_t after = folded(i)) {  // consumed the instructions after it too
                i += after;
                continue;
            }
            if (branch_on_compare(i, local)) {  // consumed the next instruction too
                i++;
                continue;
            }
            if (!instruction(in, local, i)) return false;
        }

        for (const Stub& s : stubs) {
            a.bind(s.label);
            halt_call(s.line, s.why, s.reason);
        }
        return true;
    }

    void entry() {
        a.image.entry = a.here();
        a.sub_rsp(40);
        a.call_import(kGetProcessHeap);
        a.rip_store(Fixup::Data, kHeapSlot, RAX);
        a.lea(RAX, RSP, -static_cast<int32_t>(kStackReserve - kStackMargin));
        a.rip_store(Fixup::Data, kStackLimitSlot, RAX);
        a.byte(0xB9);
        a.imm32(65001);  // UTF-8
        a.call_import(kSetConsoleOutputCP);
        a.call(func_label + program.start_func);
        exit_process(0);
    }

    bool run() {
        a.image.data_size = kDataSize;
        a.image.stack_reserve = kStackReserve;
        data();
        // Decided before any code, since the halt path and every export must agree.
        for (uint32_t f = 0; f < program.nfuncs && program.library; f++) {
            for (uint32_t s = 0; s < program.funcs[f].nslots; s++) {
                if (program.funcs[f].regs[s] >= 16 + 6) host_decimals = true;
            }
        }
        foreign_imports();
        func_label = a.new_label();
        for (uint32_t i = 1; i < program.nfuncs; i++) a.new_label();
        runtime_label = a.new_label();
        for (int i = 1; i < kRuntimeCount + L_COUNT; i++) a.new_label();
        lib_fail = a.new_label();
        if (program.library) {
            a.image.dll = true;
            std::string file(program.file_name.ptr, program.file_name.len);
            a.image.name = file.substr(0, file.rfind('.')) + ".dll";
            a.image.entry = a.here();
            library_main();
        } else {
            entry();
        }
        runtime();
        console_runtime();
        text_runtime();
        library_routines();
        for (uint32_t i = 0; i < program.nfuncs; i++) {
            if (!function(i)) return false;
        }
        if (program.library) {
            for (uint32_t i = 0; i < program.nexports; i++) export_task(program.exports[i]);
            library_exports();
        }
        return a.link();
    }
};

}  // namespace

extern "C" int x_emit_exe(const XProgram* program, uint8_t** out, size_t* out_len) {
    Gen gen(*program);
    if (!gen.run()) return 1;
    Bytes file = write_pe(std::move(gen.a.image));
    if (file.empty()) return 2;
    uint8_t* copy = static_cast<uint8_t*>(malloc(file.size()));
    if (!copy) return 3;
    memcpy(copy, file.data(), file.size());
    *out = copy;
    *out_len = file.size();
    return 0;
}

extern "C" void x_free(uint8_t* image) { free(image); }

// The routines behind `.lib` instructions: text, decimals, typed lines, program
// arguments, random numbers and maths. Included inside `Gen` in emit.cpp.
//
// Each takes its values in rcx, rdx and r8 and answers in rax. Only the routines
// a program uses are written into it.

    bool used_lib[L_COUNT] = {};
    uint32_t c_slot[16] = {};
    uint32_t shell_slot = 0;

    uint32_t lib(int routine) const { return runtime_label + kRuntimeCount + static_cast<uint32_t>(routine); }

    void lib_enter(int routine) {
        a.bind(lib(routine));
        a.push_frame();
        a.sub_rsp(128);
    }

    void zero_eax() { a.bytes({0x31, 0xC0}); }
    void call_c(CFunction f) { a.call_slot(c_slot[f]); }
    void xmm0_from(int reg) { a.bytes({0x66, 0x48, 0x0F, 0x6E, static_cast<uint8_t>(0xC0 | reg)}); }
    void xmm1_from(int reg) { a.bytes({0x66, 0x48, 0x0F, 0x6E, static_cast<uint8_t>(0xC8 | reg)}); }
    void rax_from_xmm0() { a.bytes({0x66, 0x48, 0x0F, 0x7E, 0xC0}); }
    void round_to_single() { a.bytes({0xF2, 0x0F, 0x5A, 0xC0, 0xF3, 0x0F, 0x5A, 0xC0}); }

    // Jump to `bad` unless the real in rax is finite. Uses rcx and rdx.
    void unless_finite(uint32_t bad) {
        a.mov(RCX, RAX);
        a.bytes({0x48, 0xD1, 0xE1});  // shl rcx, 1
        a.mov_imm(RDX, static_cast<int64_t>(0xFFE0000000000000ull));
        a.rr(0x3B, RCX, RDX);
        a.jcc(AE, bad);
    }

    // skip(rcx = place, rdx = end, r8 = characters) -> rax = the place after them, or 0
    void skip_characters(uint32_t label) {
        uint32_t loop = a.new_label(), more = a.new_label(), next = a.new_label(), ok = a.new_label(), fail = a.new_label();
        a.bind(label);
        a.bind(loop);
        a.test_reg(R8);
        a.jcc(E, ok);
        a.rr(0x3B, RCX, RDX);
        a.jcc(AE, fail);
        a.bytes({0x48, 0xFF, 0xC1});  // inc rcx
        a.bind(more);
        a.rr(0x3B, RCX, RDX);
        a.jcc(AE, next);
        a.bytes({0x0F, 0xB6, 0x01});  // movzx eax, byte [rcx]
        a.bytes({0x25, 0xC0, 0, 0, 0});
        a.bytes({0x3D, 0x80, 0, 0, 0});
        a.jcc(NE, next);
        a.bytes({0x48, 0xFF, 0xC1});
        a.jmp(more);
        a.bind(next);
        a.bytes({0x49, 0xFF, 0xC8});  // dec r8
        a.jmp(loop);
        a.bind(ok);
        a.mov(RAX, RCX);
        a.byte(0xC3);
        a.bind(fail);
        zero_eax();
        a.byte(0xC3);
    }

    void utf8_byte(int shift, uint8_t lead, bool mask) {
        a.bytes({0x89, 0xC8});  // mov eax, ecx
        if (shift) a.bytes({0xC1, 0xE8, static_cast<uint8_t>(shift)});
        if (mask) a.bytes({0x24, 0x3F});
        a.bytes({0x0C, lead});        // or al, lead
        a.bytes({0x88, 0x07});        // mov [rdi], al
        a.bytes({0x48, 0xFF, 0xC7});  // inc rdi
    }

    // utf8(ecx = character, rdi = where) writes its bytes and moves rdi past them.
    void encode_utf8(uint32_t label) {
        uint32_t two = a.new_label(), three = a.new_label(), four = a.new_label(), last = a.new_label();
        a.bind(label);
        a.bytes({0x81, 0xF9, 0x80, 0, 0, 0});  // cmp ecx, 0x80
        a.jcc(AE, two);
        a.bytes({0x88, 0x0F, 0x48, 0xFF, 0xC7, 0xC3});  // mov [rdi], cl; inc rdi; ret
        a.bind(two);
        a.bytes({0x81, 0xF9, 0x00, 0x08, 0, 0});
        a.jcc(AE, three);
        utf8_byte(6, 0xC0, false);
        a.jmp(last);
        a.bind(three);
        a.bytes({0x81, 0xF9, 0x00, 0x00, 0x01, 0});
        a.jcc(AE, four);
        utf8_byte(12, 0xE0, false);
        utf8_byte(6, 0x80, true);
        a.jmp(last);
        a.bind(four);
        utf8_byte(18, 0xF0, false);
        utf8_byte(12, 0x80, true);
        utf8_byte(6, 0x80, true);
        a.bind(last);
        utf8_byte(0, 0x80, true);
        a.byte(0xC3);
    }

    void text_size_routine() {
        uint32_t loop = a.new_label(), skip = a.new_label(), done = a.new_label();
        lib_enter(L_TEXT_SIZE);
        a.load(RDX, RCX, 8);
        a.lea(RCX, RCX, 16);
        zero_eax();
        a.bind(loop);
        a.test_reg(RDX);
        a.jcc(E, done);
        a.bytes({0x44, 0x0F, 0xB6, 0x01});              // movzx r8d, byte [rcx]
        a.bytes({0x41, 0x81, 0xE0, 0xC0, 0, 0, 0});     // and r8d, 0xC0
        a.bytes({0x41, 0x81, 0xF8, 0x80, 0, 0, 0});     // cmp r8d, 0x80
        a.jcc(E, skip);
        a.bytes({0x48, 0xFF, 0xC0});  // inc rax
        a.bind(skip);
        a.bytes({0x48, 0xFF, 0xC1});  // inc rcx
        a.bytes({0x48, 0xFF, 0xCA});  // dec rdx
        a.jmp(loop);
        a.bind(done);
        a.leave_ret();
    }

    void text_slice_routine() {
        uint32_t fail = a.new_label(), skip = a.new_label();
        lib_enter(L_TEXT_SLICE);
        keep_string_registers();
        a.test_reg(RDX);
        a.jcc(S, fail);
        a.test_reg(R8);
        a.jcc(S, fail);
        a.store(RBP, -8, R8);
        a.load(RAX, RCX, 8);
        a.lea(RCX, RCX, 16);
        a.mov(R8, RDX);
        a.mov(RDX, RCX);
        a.rr(0x03, RDX, RAX);
        a.call(skip);
        a.test_self(RAX);
        a.jcc(E, fail);
        a.store(RBP, -16, RAX);
        a.mov(RCX, RAX);
        a.load(R8, RBP, -8);
        a.call(skip);
        a.test_self(RAX);
        a.jcc(E, fail);
        a.mem(0x2B, RAX, RBP, -16);  // sub rax, start
        a.store(RBP, -24, RAX);
        a.mov(RCX, RAX);
        a.call(rt(kAlloc));
        a.lea(RDI, RAX, 16);
        a.load(RSI, RBP, -16);
        a.load(RCX, RBP, -24);
        a.bytes({0xF3, 0xA4});  // rep movsb
        return_with_string_registers();
        a.bind(fail);
        zero_eax();
        return_with_string_registers();
        skip_characters(skip);
    }

    void text_find_routine() {
        uint32_t loop = a.new_label(), more = a.new_label(), advance = a.new_label(), none = a.new_label(), done = a.new_label();
        lib_enter(L_TEXT_FIND);
        keep_string_registers();
        a.mov(R8, RCX);
        a.with_imm(0, R8, 16);
        a.load(R9, RCX, 8);
        a.rr(0x03, R9, R8);  // the end of the text
        a.mov(R10, RDX);
        a.with_imm(0, R10, 16);
        a.load(R11, RDX, 8);
        zero_eax();
        a.test_reg(R11);
        a.jcc(E, done);
        a.bind(loop);
        a.mov(RCX, R8);
        a.rr(0x03, RCX, R11);
        a.rr(0x3B, RCX, R9);
        a.jcc(A, none);
        a.mov(RSI, R8);
        a.mov(RDI, R10);
        a.mov(RCX, R11);
        a.bytes({0xF3, 0xA6});  // repe cmpsb
        a.jcc(E, done);
        a.bytes({0x49, 0xFF, 0xC0});  // inc r8
        a.bind(more);
        a.rr(0x3B, R8, R9);
        a.jcc(AE, advance);
        a.bytes({0x41, 0x0F, 0xB6, 0x08});  // movzx ecx, byte [r8]
        a.bytes({0x81, 0xE1, 0xC0, 0, 0, 0});
        a.bytes({0x81, 0xF9, 0x80, 0, 0, 0});
        a.jcc(NE, advance);
        a.bytes({0x49, 0xFF, 0xC0});
        a.jmp(more);
        a.bind(advance);
        a.bytes({0x48, 0xFF, 0xC0});  // inc rax
        a.jmp(loop);
        a.bind(none);
        a.mov_imm(RAX, -1);
        a.bind(done);
        return_with_string_registers();
    }

    void text_compare_routine() {
        uint32_t shorter = a.new_label(), lengths = a.new_label(), differ = a.new_label(), less = a.new_label(), same = a.new_label(), done = a.new_label();
        lib_enter(L_TEXT_COMPARE);
        keep_string_registers();
        a.load(R8, RCX, 8);
        a.load(R9, RDX, 8);
        a.lea(RSI, RCX, 16);
        a.lea(RDI, RDX, 16);
        a.mov(RCX, R8);
        a.rr(0x3B, RCX, R9);
        a.jcc(BE, shorter);
        a.mov(RCX, R9);
        a.bind(shorter);
        a.test_reg(RCX);
        a.jcc(E, lengths);
        a.bytes({0xF3, 0xA6});  // repe cmpsb
        a.jcc(NE, differ);
        a.bind(lengths);
        a.rr(0x3B, R8, R9);
        a.jcc(E, same);
        a.bind(differ);
        a.jcc(B, less);
        a.mov_imm(RAX, 1);
        a.jmp(done);
        a.bind(less);
        a.mov_imm(RAX, -1);
        a.jmp(done);
        a.bind(same);
        zero_eax();
        a.bind(done);
        return_with_string_registers();
    }

    void text_case_routine(int routine, char first) {
        uint32_t loop = a.new_label(), keep = a.new_label(), done = a.new_label();
        lib_enter(routine);
        keep_string_registers();
        a.store(RBP, -8, RCX);
        a.load(RCX, RCX, 8);
        a.call(rt(kAlloc));
        a.store(RBP, -16, RAX);
        a.lea(RDI, RAX, 16);
        a.load(RSI, RBP, -8);
        a.load(RCX, RSI, 8);
        a.lea(RSI, RSI, 16);
        a.bind(loop);
        a.test_reg(RCX);
        a.jcc(E, done);
        a.bytes({0x0F, 0xB6, 0x06});  // movzx eax, byte [rsi]
        a.bytes({0x89, 0xC2});        // mov edx, eax
        a.bytes({0x83, 0xEA, static_cast<uint8_t>(first)});
        a.bytes({0x83, 0xFA, 25});
        a.jcc(A, keep);
        a.bytes({0x34, 0x20});  // xor al, 0x20
        a.bind(keep);
        a.bytes({0x88, 0x07});        // mov [rdi], al
        a.bytes({0x48, 0xFF, 0xC6});  // inc rsi
        a.bytes({0x48, 0xFF, 0xC7});  // inc rdi
        a.bytes({0x48, 0xFF, 0xC9});  // dec rcx
        a.jmp(loop);
        a.bind(done);
        a.load(RAX, RBP, -16);
        return_with_string_registers();
    }

    // whole(rcx = text, rdx = where) -> 1 and the number there, or 0. The value
    // is built below zero, so the lowest number fits.
    void text_whole_routine() {
        uint32_t digits = a.new_label(), loop = a.new_label(), store = a.new_label(), fail = a.new_label();
        lib_enter(L_TEXT_WHOLE);
        a.load(R9, RCX, 8);
        a.lea(R8, RCX, 16);
        zero_eax();
        a.bytes({0x45, 0x31, 0xD2});  // xor r10d, r10d
        a.test_reg(R9);
        a.jcc(E, fail);
        a.bytes({0x41, 0x80, 0x38, '-'});
        a.jcc(NE, digits);
        a.bytes({0x41, 0xBA, 1, 0, 0, 0});  // mov r10d, 1
        a.bytes({0x49, 0xFF, 0xC0});        // inc r8
        a.bytes({0x49, 0xFF, 0xC9});        // dec r9
        a.jcc(E, fail);
        a.bind(digits);
        a.bind(loop);
        a.bytes({0x41, 0x0F, 0xB6, 0x08});  // movzx ecx, byte [r8]
        a.bytes({0x83, 0xE9, '0'});
        a.bytes({0x83, 0xF9, 9});
        a.jcc(A, fail);
        a.bytes({0x48, 0x6B, 0xC0, 10});  // imul rax, rax, 10
        a.jcc(O, fail);
        a.bytes({0x48, 0x29, 0xC8});  // sub rax, rcx
        a.jcc(O, fail);
        a.bytes({0x49, 0xFF, 0xC0});
        a.bytes({0x49, 0xFF, 0xC9});
        a.jcc(NE, loop);
        a.test_reg(R10);
        a.jcc(NE, store);
        a.bytes({0x48, 0xF7, 0xD8});  // neg rax
        a.jcc(O, fail);
        a.bind(store);
        a.store(RDX, 0, RAX);
        a.mov_imm(RAX, 1);
        a.leave_ret();
        a.bind(fail);
        zero_eax();
        a.leave_ret();
    }

    void next_byte() {
        a.bytes({0x49, 0xFF, 0xC0});  // inc r8
        a.bytes({0x49, 0xFF, 0xC9});  // dec r9
    }

    // real(rcx = text, rdx = where) -> 1 and the number there, or 0. Only digits
    // with an optional `-`, fraction and exponent are accepted.
    void text_real_routine() {
        uint32_t digits = a.new_label(), mantissa = a.new_label(), exponent = a.new_label(), sign = a.new_label(), power = a.new_label(), ok = a.new_label(), fail = a.new_label();
        lib_enter(L_TEXT_REAL);
        keep_string_registers();
        a.store(RBP, -8, RCX);
        a.store(RBP, -24, RDX);
        a.load(R9, RCX, 8);
        a.lea(R8, RCX, 16);
        a.test_reg(R9);
        a.jcc(E, fail);
        a.bytes({0x41, 0x80, 0x38, '-'});
        a.jcc(NE, mantissa);
        next_byte();
        a.bind(mantissa);
        a.call(digits);
        a.jcc(E, fail);
        a.test_reg(R9);
        a.jcc(E, ok);
        a.bytes({0x41, 0x80, 0x38, '.'});
        a.jcc(NE, exponent);
        next_byte();
        a.call(digits);
        a.jcc(E, fail);
        a.bind(exponent);
        a.test_reg(R9);
        a.jcc(E, ok);
        a.bytes({0x41, 0x0F, 0xB6, 0x08});
        a.bytes({0x83, 0xC9, 0x20});  // or ecx, 0x20
        a.bytes({0x83, 0xF9, 'e'});
        a.jcc(NE, fail);
        next_byte();
        a.jcc(E, fail);
        a.bytes({0x41, 0x80, 0x38, '+'});
        a.jcc(E, sign);
        a.bytes({0x41, 0x80, 0x38, '-'});
        a.jcc(NE, power);
        a.bind(sign);
        next_byte();
        a.bind(power);
        a.call(digits);
        a.jcc(E, fail);
        a.test_reg(R9);
        a.jcc(NE, fail);
        a.bind(ok);
        a.load(RCX, RBP, -8);
        a.call(rt(kToC));
        a.store(RBP, -16, RAX);
        a.lea(RCX, RAX, 16);
        a.bytes({0x31, 0xD2});
        call_c(C_STRTOD);
        rax_from_xmm0();
        a.store(RBP, -32, RAX);
        a.load(RCX, RBP, -16);
        a.call(rt(kRelease));
        a.load(RAX, RBP, -32);
        unless_finite(fail);
        a.load(RDX, RBP, -24);
        a.store(RDX, 0, RAX);
        a.mov_imm(RAX, 1);
        return_with_string_registers();
        a.bind(fail);
        zero_eax();
        return_with_string_registers();

        // At least one digit from r8; the zero flag is set when there is none.
        uint32_t loop = a.new_label(), out = a.new_label();
        a.bind(digits);
        zero_eax();
        a.bind(loop);
        a.test_reg(R9);
        a.jcc(E, out);
        a.bytes({0x41, 0x0F, 0xB6, 0x08});
        a.bytes({0x83, 0xE9, '0'});
        a.bytes({0x83, 0xF9, 9});
        a.jcc(A, out);
        next_byte();
        a.bytes({0xFF, 0xC0});  // inc eax
        a.jmp(loop);
        a.bind(out);
        a.bytes({0x85, 0xC0});
        a.byte(0xC3);
    }

    // code(rcx = text) -> rax = the first character's number, or -1 when empty
    void text_code_routine() {
        uint32_t none = a.new_label(), done = a.new_label(), loop = a.new_label(), two = a.new_label(), three = a.new_label(), rest = a.new_label();
        lib_enter(L_TEXT_CODE);
        a.load(R9, RCX, 8);
        a.test_reg(R9);
        a.jcc(E, none);
        a.bytes({0x0F, 0xB6, 0x41, 0x10});  // movzx eax, byte [rcx+16]
        a.bytes({0x3D, 0x80, 0, 0, 0});
        a.jcc(B, done);
        a.bytes({0x41, 0xBA, 1, 0, 0, 0});  // mov r10d, 1: bytes still to read
        a.bytes({0x3D, 0xE0, 0, 0, 0});
        a.jcc(B, two);
        a.bytes({0x41, 0xBA, 2, 0, 0, 0});
        a.bytes({0x3D, 0xF0, 0, 0, 0});
        a.jcc(B, three);
        a.bytes({0x41, 0xBA, 3, 0, 0, 0});
        a.bytes({0x83, 0xE0, 0x07});
        a.jmp(rest);
        a.bind(two);
        a.bytes({0x83, 0xE0, 0x1F});
        a.jmp(rest);
        a.bind(three);
        a.bytes({0x83, 0xE0, 0x0F});
        a.bind(rest);
        a.rr(0x3B, R10, R9);
        a.jcc(AE, none);
        a.lea(R8, RCX, 17);
        a.bind(loop);
        a.bytes({0x41, 0x0F, 0xB6, 0x10});  // movzx edx, byte [r8]
        a.bytes({0x83, 0xE2, 0x3F});
        a.bytes({0xC1, 0xE0, 0x06});  // shl eax, 6
        a.bytes({0x09, 0xD0});        // or eax, edx
        a.bytes({0x49, 0xFF, 0xC0});  // inc r8
        a.bytes({0x49, 0xFF, 0xCA});  // dec r10
        a.jcc(NE, loop);
        a.bind(done);
        a.leave_ret();
        a.bind(none);
        a.mov_imm(RAX, -1);
        a.leave_ret();
    }

    // letter(rcx = number) -> rax = that character as a text, or 0 if there is none
    void text_letter_routine() {
        uint32_t fail = a.new_label(), encode = a.new_label();
        lib_enter(L_TEXT_LETTER);
        keep_string_registers();
        a.mov_imm(RAX, 0x10FFFF);
        a.rr(0x3B, RCX, RAX);
        a.jcc(A, fail);
        a.bytes({0x89, 0xC8});  // mov eax, ecx
        a.bytes({0x25, 0x00, 0xF8, 0xFF, 0xFF});
        a.bytes({0x3D, 0x00, 0xD8, 0, 0});  // half of a pair is not a character
        a.jcc(E, fail);
        a.store(RBP, -8, RCX);
        a.mov_imm(RCX, 8);
        a.call(rt(kAlloc));
        a.store(RBP, -16, RAX);
        a.lea(RDI, RAX, 16);
        a.load(RCX, RBP, -8);
        a.call(encode);
        a.load(RAX, RBP, -16);
        a.mov(RCX, RDI);
        a.rr(0x2B, RCX, RAX);
        a.with_imm(5, RCX, 16);
        a.store(RAX, 8, RCX);
        return_with_string_registers();
        a.bind(fail);
        zero_eax();
        return_with_string_registers();
        encode_utf8(encode);
    }

    // real_text(rcx = the real, rdx = 32 or 64) -> rax = its shortest exact form
    void real_text_routine() {
        uint32_t format = text(std::string("%.*g\0", 5));
        uint32_t loop = a.new_label(), wide = a.new_label(), start = a.new_label(), narrow = a.new_label(), compare = a.new_label();
        uint32_t done = a.new_label(), scan = a.new_label(), has = a.new_label(), end = a.new_label(), plain = a.new_label();
        lib_enter(L_REAL_TEXT);
        a.store(RBP, -8, RCX);
        a.store(RBP, -24, RDX);
        a.mov_imm(RCX, 48);
        a.call(rt(kAlloc));
        a.store(RBP, -16, RAX);
        a.store_imm(RBP, -32, 15);  // digits to try first
        a.store_imm(RBP, -48, 17);  // and at most
        a.load(RAX, RBP, -24);
        a.with_imm(7, RAX, 32);
        a.jcc(NE, start);
        a.store_imm(RBP, -32, 6);
        a.store_imm(RBP, -48, 9);
        a.bind(start);
        a.bind(loop);
        // vsprintf(options, where, size, format, locale, values)
        a.load(RAX, RBP, -32);
        a.store(RBP, -80, RAX);  // the precision
        a.load(RAX, RBP, -8);
        a.store(RBP, -72, RAX);  // the number
        a.mov_imm(RCX, 2);       // behave as `snprintf` should
        a.load(RDX, RBP, -16);
        a.with_imm(0, RDX, 16);
        a.mov_imm(R8, 40);
        literal_to(R9, format + 16);
        a.store_imm(RSP, 32, 0);
        a.lea(RAX, RBP, -80);
        a.store(RSP, 40, RAX);
        call_c(C_SNPRINTF);
        a.bytes({0x89, 0xC0});  // mov eax, eax
        a.store(RBP, -40, RAX);
        a.load(RAX, RBP, -32);
        a.mem(0x3B, RAX, RBP, -48);
        a.jcc(GE, done);
        a.load(RCX, RBP, -16);
        a.with_imm(0, RCX, 16);
        a.bytes({0x31, 0xD2});
        call_c(C_STRTOD);
        a.load(RAX, RBP, -24);
        a.with_imm(7, RAX, 32);
        a.jcc(NE, wide);
        a.jmp(narrow);
        a.bind(narrow);
        round_to_single();
        a.bind(wide);
        a.bind(compare);
        rax_from_xmm0();
        a.mem(0x3B, RAX, RBP, -8);
        a.jcc(E, done);
        a.load(RAX, RBP, -32);
        a.bytes({0x48, 0xFF, 0xC0});
        a.store(RBP, -32, RAX);
        a.jmp(loop);

        a.bind(done);
        a.load(RAX, RBP, -16);
        a.lea(RCX, RAX, 16);
        a.load(RDX, RBP, -40);
        a.bytes({0x45, 0x31, 0xC0});  // xor r8d, r8d: whether there is a point
        a.bind(scan);
        a.test_reg(RDX);
        a.jcc(E, end);
        a.bytes({0x80, 0x39, '.'});
        a.jcc(NE, plain);
        a.bytes({0x41, 0xFF, 0xC0});  // inc r8d
        a.bind(plain);
        a.bytes({0x80, 0x39, 'e'});
        a.jcc(E, has);
        a.bytes({0x48, 0xFF, 0xC1});  // inc rcx
        a.bytes({0x48, 0xFF, 0xCA});  // dec rdx
        a.jmp(scan);
        a.bind(end);
        a.test_reg(R8);
        a.jcc(NE, has);
        a.bytes({0xC6, 0x01, '.'});
        a.bytes({0xC6, 0x41, 0x01, '0'});
        a.load(RCX, RBP, -40);
        a.with_imm(0, RCX, 2);
        a.store(RBP, -40, RCX);
        a.bind(has);
        a.load(RCX, RBP, -40);
        a.store(RAX, 8, RCX);
        a.leave_ret();
    }

    // read_line() -> rax = the next typed line without its end, or 0 when input
    // has finished. Lines from a console arrive as UTF-16 and are converted.
    void read_line_routine() {
        uint32_t next = a.new_label(), piped = a.new_label(), append = a.new_label(), room = a.new_label(), raw = a.new_label(), stored = a.new_label();
        uint32_t ordinary = a.new_label(), low = a.new_label(), ended = a.new_label(), finish = a.new_label(), closed = a.new_label(), end_key = a.new_label();
        uint32_t encode = a.new_label();
        lib_enter(L_READ_LINE);
        keep_string_registers();
        a.mov_imm(RCX, static_cast<uint32_t>(-10));
        a.call_import(kGetStdHandle);
        a.store(RBP, -8, RAX);
        a.mov(RCX, RAX);
        a.store_imm(RBP, -48, 0);
        a.lea(RDX, RBP, -48);
        a.call_import(kGetConsoleMode);
        a.bytes({0x89, 0xC0});
        a.store(RBP, -40, RAX);  // whether input is a console
        a.mov_imm(RCX, 256);
        a.store(RBP, -32, RCX);  // room
        a.call(rt(kAlloc));
        a.store(RBP, -16, RAX);
        a.store_imm(RBP, -24, 0);  // length
        a.store_imm(RBP, -56, 0);  // first half of a pair

        a.bind(next);
        a.load(RCX, RBP, -8);
        a.store_imm(RBP, -48, 0);
        a.store_imm(RBP, -80, 0);
        a.lea(RDX, RBP, -48);
        a.bytes({0x41, 0xB8, 1, 0, 0, 0});  // mov r8d, 1
        a.lea(R9, RBP, -80);
        a.store_imm(RSP, 32, 0);
        a.load(RAX, RBP, -40);
        a.test_self(RAX);
        a.jcc(E, piped);
        a.call_import(kReadConsoleW);
        a.bytes({0x85, 0xC0});
        a.jcc(E, ended);
        a.load(RAX, RBP, -80);
        a.bytes({0x85, 0xC0});
        a.jcc(E, ended);
        a.load(RCX, RBP, -48);
        a.with_imm(7, RCX, 0x1A);  // Ctrl+Z
        a.jcc(E, end_key);
        a.with_imm(7, RCX, '\r');
        a.jcc(E, next);
        a.with_imm(7, RCX, '\n');
        a.jcc(E, finish);
        a.with_imm(7, RCX, 0xD800);
        a.jcc(B, append);
        a.with_imm(7, RCX, 0xDFFF);
        a.jcc(A, append);
        a.with_imm(7, RCX, 0xDC00);
        a.jcc(AE, low);
        a.store(RBP, -56, RCX);
        a.jmp(next);
        a.bind(low);
        a.load(RAX, RBP, -56);
        a.with_imm(5, RAX, 0xD800);
        a.bytes({0x48, 0xC1, 0xE0, 10});  // shl rax, 10
        a.rr(0x03, RCX, RAX);
        a.with_imm(0, RCX, 0x10000 - 0xDC00);
        a.jmp(append);
        a.bind(end_key);
        a.load(RAX, RBP, -24);
        a.test_self(RAX);
        a.jcc(E, closed);
        a.jmp(next);

        a.bind(piped);
        a.call_import(kReadFile);
        a.bytes({0x85, 0xC0});
        a.jcc(E, ended);
        a.load(RAX, RBP, -80);
        a.bytes({0x85, 0xC0});
        a.jcc(E, ended);
        a.load(RCX, RBP, -48);
        a.with_imm(7, RCX, '\r');
        a.jcc(E, next);
        a.with_imm(7, RCX, '\n');
        a.jcc(E, finish);

        a.bind(append);
        a.store(RBP, -48, RCX);
        a.load(RAX, RBP, -24);
        a.with_imm(0, RAX, 4);
        a.mem(0x3B, RAX, RBP, -32);
        a.jcc(BE, room);
        a.load(RCX, RBP, -32);
        a.rr(0x03, RCX, RCX);
        a.store(RBP, -32, RCX);
        a.call(rt(kAlloc));
        a.store(RBP, -80, RAX);
        a.lea(RDI, RAX, 16);
        a.load(RSI, RBP, -16);
        a.lea(RSI, RSI, 16);
        a.load(RCX, RBP, -24);
        a.bytes({0xF3, 0xA4});
        a.load(RCX, RBP, -16);
        a.call(rt(kRelease));
        a.load(RAX, RBP, -80);
        a.store(RBP, -16, RAX);
        a.bind(room);
        a.load(RDI, RBP, -16);
        a.lea(RDI, RDI, 16);
        a.mem(0x03, RDI, RBP, -24);
        a.load(RCX, RBP, -48);
        a.load(RAX, RBP, -40);
        a.test_self(RAX);
        a.jcc(E, raw);
        a.call(encode);
        a.jmp(stored);
        a.bind(raw);
        a.bytes({0x88, 0x0F, 0x48, 0xFF, 0xC7});  // mov [rdi], cl; inc rdi
        a.bind(stored);
        a.load(RAX, RBP, -16);
        a.lea(RAX, RAX, 16);
        a.rr(0x2B, RDI, RAX);
        a.store(RBP, -24, RDI);
        a.jmp(next);

        a.bind(ended);
        a.load(RAX, RBP, -24);
        a.test_self(RAX);
        a.jcc(E, closed);
        a.bind(finish);
        a.bind(ordinary);
        a.load(RAX, RBP, -16);
        a.load(RCX, RBP, -24);
        a.store(RAX, 8, RCX);
        return_with_string_registers();
        a.bind(closed);
        a.load(RCX, RBP, -16);
        a.call(rt(kRelease));
        zero_eax();
        return_with_string_registers();
        encode_utf8(encode);
    }

    // The program's own arguments, as Windows splits them: rax = the list, the
    // count at [rbp-8].
    void split_command_line() {
        a.store_imm(RBP, -8, 0);
        a.call_import(kGetCommandLineW);
        a.mov(RCX, RAX);
        a.lea(RDX, RBP, -8);
        a.call_slot(shell_slot);
        a.store(RBP, -16, RAX);
    }

    void argument_routines() {
        uint32_t free_list = a.new_label();
        if (used_lib[L_ARG_COUNT]) {
            lib_enter(L_ARG_COUNT);
            split_command_line();
            a.mov(RCX, RAX);
            a.call_import(kLocalFree);
            a.bytes({0x8B, 0x45, 0xF8});  // mov eax, [rbp-8]
            a.bytes({0xFF, 0xC8});        // dec eax
            a.leave_ret();
        }
        if (!used_lib[L_ARG]) return;
        lib_enter(L_ARG);
        a.store(RBP, -24, RCX);
        a.store_imm(RBP, -32, 0);
        split_command_line();
        a.bytes({0x8B, 0x45, 0xF8});
        a.bytes({0xFF, 0xC8});
        a.load(RCX, RBP, -24);
        a.rr(0x3B, RCX, RAX);
        a.jcc(AE, free_list);
        a.load(RAX, RBP, -16);
        a.bytes({0x48, 0x8D, 0x44, 0xC8, 0x08});  // lea rax, [rax+rcx*8+8]
        a.load(RAX, RAX, 0);
        a.store(RBP, -40, RAX);
        for (int pass = 0; pass < 2; pass++) {
            a.mov_imm(RCX, 65001);
            a.bytes({0x31, 0xD2});
            a.load(R8, RBP, -40);
            a.mov_imm(R9, -1);
            if (pass == 0) {
                a.store_imm(RSP, 32, 0);
                a.store_imm(RSP, 40, 0);
            } else {
                a.load(RAX, RBP, -32);
                a.with_imm(0, RAX, 16);
                a.store(RSP, 32, RAX);
                a.load(RAX, RBP, -48);
                a.store(RSP, 40, RAX);
            }
            a.store_imm(RSP, 48, 0);
            a.store_imm(RSP, 56, 0);
            a.call_import(kWideCharToMultiByte);
            if (pass == 0) {
                a.bytes({0x89, 0xC0});
                a.store(RBP, -48, RAX);  // bytes, with the closing zero
                a.mov(RCX, RAX);
                a.call(rt(kAlloc));
                a.store(RBP, -32, RAX);
            }
        }
        a.load(RAX, RBP, -32);
        a.load(RCX, RBP, -48);
        a.bytes({0x48, 0xFF, 0xC9});  // dec rcx
        a.store(RAX, 8, RCX);
        a.bind(free_list);
        a.load(RCX, RBP, -16);
        a.call_import(kLocalFree);
        a.load(RAX, RBP, -32);
        a.leave_ret();
    }

    void xorshift(int extension, int count) {
        a.mov(RCX, RAX);
        a.bytes({0x48, 0xC1, static_cast<uint8_t>(0xC1 | (extension << 3)), static_cast<uint8_t>(count)});
        a.bytes({0x48, 0x31, 0xC8});  // xor rax, rcx
    }

    void random_routines() {
        const int64_t golden = static_cast<int64_t>(0x9E3779B97F4A7C15ull);
        if (used_lib[L_RANDOM]) {
            uint32_t have = a.new_label(), full = a.new_label();
            lib_enter(L_RANDOM);
            a.store(RBP, -8, RCX);
            a.store(RBP, -16, RDX);
            a.rip_load(RAX, Fixup::Data, kRandomSlot);
            a.test_self(RAX);
            a.jcc(NE, have);
            a.lea(RCX, RBP, -24);
            a.call_import(kQueryPerformanceCounter);
            a.load(RAX, RBP, -24);
            a.mov_imm(RCX, golden);
            a.imul(RAX, RCX);
            a.with_imm(1, RAX, 1);  // never zero
            a.bind(have);
            xorshift(4, 13);
            xorshift(5, 7);
            xorshift(4, 17);
            a.rip_store(Fixup::Data, kRandomSlot, RAX);
            a.load(RCX, RBP, -16);
            a.mem(0x2B, RCX, RBP, -8);
            a.bytes({0x48, 0xFF, 0xC1});  // inc rcx: how many there are
            a.test_reg(RCX);
            a.jcc(E, full);
            a.bytes({0x48, 0xF7, 0xE1});  // mul rcx: rdx is below the count
            a.mov(RAX, RDX);
            a.mem(0x03, RAX, RBP, -8);
            a.bind(full);
            a.leave_ret();
        }
        if (used_lib[L_SEED]) {
            lib_enter(L_SEED);
            a.mov(RAX, RCX);
            a.mov_imm(RCX, golden);
            a.imul(RAX, RCX);
            a.with_imm(1, RAX, 1);
            a.rip_store(Fixup::Data, kRandomSlot, RAX);
            a.leave_ret();
        }
    }

    void maths(int routine, CFunction f, bool two) {
        if (!used_lib[routine]) return;
        lib_enter(routine);
        xmm0_from(RCX);
        if (two) xmm1_from(RDX);
        call_c(f);
        rax_from_xmm0();
        a.leave_ret();
    }

    // ───────────────────────── lists and tables ─────────────────────────

    // block(rcx = bytes) -> rax = that many zeroed bytes
    void block_routines() {
        if (used_lib[L_BLOCK]) {
            uint32_t failed = a.new_label();
            lib_enter(L_BLOCK);
            a.mov(R8, RCX);
            a.rip_load(RCX, Fixup::Data, kHeapSlot);
            a.mov_imm(RDX, 8);  // zeroed
            a.call_import(kHeapAlloc);
            a.test_self(RAX);
            a.jcc(E, failed);
            a.rip_load(RCX, Fixup::Data, kLiveSlot);
            a.bytes({0x48, 0xFF, 0xC1});  // inc rcx
            a.rip_store(Fixup::Data, kLiveSlot, RCX);
            a.leave_ret();
            a.bind(failed);
            halt_call(0, "out of memory", oom);
        }
        if (used_lib[L_BLOCK_FREE]) {
            uint32_t done = a.new_label();
            lib_enter(L_BLOCK_FREE);
            a.test_self(RCX);
            a.jcc(E, done);
            a.mov(R8, RCX);
            a.rip_load(RCX, Fixup::Data, kHeapSlot);
            a.bytes({0x31, 0xD2});  // xor edx, edx
            a.call_import(kHeapFree);
            a.rip_load(RAX, Fixup::Data, kLiveSlot);
            a.bytes({0x48, 0xFF, 0xC8});  // dec rax
            a.rip_store(Fixup::Data, kLiveSlot, RAX);
            a.bind(done);
            a.leave_ret();
        }
    }

    // hash(rcx = text) -> rax
    void hash_routine() {
        uint32_t loop = a.new_label(), done = a.new_label();
        lib_enter(L_HASH);
        a.load(R8, RCX, 8);
        a.lea(RCX, RCX, 16);
        a.mov_imm(RAX, static_cast<int64_t>(0xCBF29CE484222325ull));
        a.mov_imm(R9, 0x100000001B3ll);
        a.bind(loop);
        a.test_reg(R8);
        a.jcc(E, done);
        a.bytes({0x0F, 0xB6, 0x11});  // movzx edx, byte [rcx]
        a.bytes({0x48, 0x31, 0xD0});  // xor rax, rdx
        a.imul(RAX, R9);
        a.bytes({0x48, 0xFF, 0xC1});  // inc rcx
        a.bytes({0x49, 0xFF, 0xC8});  // dec r8
        a.jmp(loop);
        a.bind(done);
        a.mov(RDX, RAX);
        a.shift(5, RDX, 32);
        a.rr(0x33, RAX, RDX);
        a.leave_ret();
    }

    // join(rcx = list of texts or 0, rdx = text between) -> rax = one text
    void join_routine() {
        uint32_t sum = a.new_label(), summed = a.new_label(), loop = a.new_label(), first = a.new_label(), done = a.new_label(), empty = a.new_label();
        lib_enter(L_JOIN);
        keep_string_registers();
        a.store(RBP, -8, RCX);
        a.store(RBP, -16, RDX);
        a.test_self(RCX);
        a.jcc(E, empty);
        a.load(R9, RCX, 0);
        a.test_reg(R9);
        a.jcc(E, empty);
        zero_eax();
        a.bytes({0x45, 0x31, 0xD2});  // xor r10d, r10d
        a.bind(sum);
        a.rr(0x3B, R10, R9);
        a.jcc(AE, summed);
        a.mov(R11, R10);
        a.shift(4, R11, 3);
        a.rr(0x03, R11, RCX);
        a.load(R11, R11, 16);
        a.mem(0x03, RAX, R11, 8);
        a.bytes({0x49, 0xFF, 0xC2});  // inc r10
        a.jmp(sum);
        a.bind(summed);
        a.mov(R8, R9);
        a.bytes({0x49, 0xFF, 0xC8});  // dec r8
        a.load(RDX, RBP, -16);
        a.load(RDX, RDX, 8);
        a.imul(R8, RDX);
        a.rr(0x03, RAX, R8);
        a.mov(RCX, RAX);
        a.call(rt(kAlloc));
        a.store(RBP, -24, RAX);
        a.lea(RDI, RAX, 16);
        a.bytes({0x45, 0x31, 0xD2});
        a.load(R8, RBP, -8);
        a.load(R9, R8, 0);
        a.bind(loop);
        a.rr(0x3B, R10, R9);
        a.jcc(AE, done);
        a.test_reg(R10);
        a.jcc(E, first);
        a.load(RSI, RBP, -16);
        a.load(RCX, RSI, 8);
        a.with_imm(0, RSI, 16);
        a.bytes({0xF3, 0xA4});  // rep movsb
        a.bind(first);
        a.mov(RSI, R10);
        a.shift(4, RSI, 3);
        a.rr(0x03, RSI, R8);
        a.load(RSI, RSI, 16);
        a.load(RCX, RSI, 8);
        a.with_imm(0, RSI, 16);
        a.bytes({0xF3, 0xA4});
        a.bytes({0x49, 0xFF, 0xC2});
        a.jmp(loop);
        a.bind(done);
        a.load(RAX, RBP, -24);
        return_with_string_registers();
        a.bind(empty);
        a.bytes({0x31, 0xC9});  // xor ecx, ecx
        a.call(rt(kAlloc));
        return_with_string_registers();
    }

    // split(rcx = text, rdx = separator) -> rax = a new list of the pieces.
    // An empty separator gives each character.
    void split_routine() {
        uint32_t cut = a.new_label(), count = a.new_label(), fill = a.new_label(), some = a.new_label();
        lib_enter(L_SPLIT);
        keep_string_registers();
        a.store(RBP, -8, RCX);
        a.store(RBP, -16, RDX);
        a.store_imm(RBP, -48, 0);  // pieces
        a.store_imm(RBP, -40, 0);  // where the next one starts
        a.load(RAX, RDX, 8);
        a.load(R8, RCX, 8);
        a.rr(0x0B, RAX, R8);  // or
        a.jcc(NE, some);
        zero_eax();  // no characters to give
        return_with_string_registers();
        a.bind(some);
        a.bind(count);
        a.call(cut);
        a.load(RCX, RBP, -48);
        a.bytes({0x48, 0xFF, 0xC1});  // inc rcx
        a.store(RBP, -48, RCX);
        a.store(RBP, -40, RDX);
        a.test_reg(R11);
        a.jcc(NE, count);

        a.load(RCX, RBP, -48);
        a.with_imm(0, RCX, 2);
        a.shift(4, RCX, 3);
        a.call(lib(L_BLOCK));
        a.store(RBP, -24, RAX);
        a.load(RCX, RBP, -48);
        a.store(RAX, 0, RCX);
        a.store(RAX, 8, RCX);
        a.store_imm(RBP, -40, 0);
        a.store_imm(RBP, -32, 0);  // pieces made
        a.bind(fill);
        a.call(cut);
        a.store(RBP, -56, RAX);
        a.store(RBP, -80, RDX);
        a.mov(RCX, RAX);
        a.mem(0x2B, RCX, RBP, -40);
        a.call(rt(kAlloc));
        a.lea(RDI, RAX, 16);
        a.load(RSI, RBP, -8);
        a.with_imm(0, RSI, 16);
        a.mem(0x03, RSI, RBP, -40);
        a.load(RCX, RBP, -56);
        a.mem(0x2B, RCX, RBP, -40);
        a.bytes({0xF3, 0xA4});
        a.load(RCX, RBP, -32);
        a.mov(RDX, RCX);
        a.shift(4, RDX, 3);
        a.mem(0x03, RDX, RBP, -24);
        a.store(RDX, 16, RAX);
        a.bytes({0x48, 0xFF, 0xC1});
        a.store(RBP, -32, RCX);
        a.load(RAX, RBP, -80);
        a.store(RBP, -40, RAX);
        a.mem(0x3B, RCX, RBP, -48);
        a.jcc(B, fill);
        a.load(RAX, RBP, -24);
        return_with_string_registers();

        // cut: the piece from [rbp-40] ends at rax, the next starts at rdx,
        // and r11 says whether there is a next one.
        uint32_t each = a.new_label(), eaten = a.new_label(), search = a.new_label(), found = a.new_label(), none = a.new_label();
        a.bind(cut);
        a.load(R9, RBP, -8);
        a.load(R10, R9, 8);
        a.with_imm(0, R9, 16);
        a.load(RDX, RBP, -16);
        a.load(R8, RDX, 8);
        a.load(RAX, RBP, -40);
        a.test_reg(R8);
        a.jcc(NE, search);
        a.bytes({0x48, 0xFF, 0xC0});  // inc rax
        a.bind(each);
        a.rr(0x3B, RAX, R10);
        a.jcc(AE, eaten);
        a.mov(RCX, R9);
        a.rr(0x03, RCX, RAX);
        a.bytes({0x0F, 0xB6, 0x09});  // movzx ecx, byte [rcx]
        a.bytes({0x81, 0xE1, 0xC0, 0, 0, 0});
        a.bytes({0x81, 0xF9, 0x80, 0, 0, 0});
        a.jcc(NE, eaten);
        a.bytes({0x48, 0xFF, 0xC0});
        a.jmp(each);
        a.bind(eaten);
        a.mov(RDX, RAX);
        a.bytes({0x45, 0x31, 0xDB});  // xor r11d, r11d
        a.rr(0x3B, RAX, R10);
        a.bytes({0x41, 0x0F, 0x92, 0xC3});  // setb r11b
        a.byte(0xC3);
        a.bind(search);
        a.mov(RCX, RAX);
        a.rr(0x03, RCX, R8);
        a.rr(0x3B, RCX, R10);
        a.jcc(A, none);
        a.mov(RSI, R9);
        a.rr(0x03, RSI, RAX);
        a.load(RDI, RBP, -16);
        a.with_imm(0, RDI, 16);
        a.mov(RCX, R8);
        a.bytes({0xF3, 0xA6});  // repe cmpsb
        a.jcc(E, found);
        a.bytes({0x48, 0xFF, 0xC0});
        a.jmp(search);
        a.bind(found);
        a.mov(RDX, RAX);
        a.rr(0x03, RDX, R8);
        a.bytes({0x41, 0xBB, 1, 0, 0, 0});  // mov r11d, 1
        a.byte(0xC3);
        a.bind(none);
        a.mov(RAX, R10);
        a.mov(RDX, R10);
        a.bytes({0x45, 0x31, 0xDB});
        a.byte(0xC3);
    }

    void library_routines() {
        block_routines();
        if (used_lib[L_HASH]) hash_routine();
        if (used_lib[L_JOIN]) join_routine();
        if (used_lib[L_SPLIT]) split_routine();
        if (used_lib[L_TEXT_SIZE]) text_size_routine();
        if (used_lib[L_TEXT_SLICE]) text_slice_routine();
        if (used_lib[L_TEXT_FIND]) text_find_routine();
        if (used_lib[L_TEXT_COMPARE]) text_compare_routine();
        if (used_lib[L_TEXT_UPPER]) text_case_routine(L_TEXT_UPPER, 'a');
        if (used_lib[L_TEXT_LOWER]) text_case_routine(L_TEXT_LOWER, 'A');
        if (used_lib[L_TEXT_WHOLE]) text_whole_routine();
        if (used_lib[L_TEXT_REAL]) text_real_routine();
        if (used_lib[L_TEXT_CODE]) text_code_routine();
        if (used_lib[L_TEXT_LETTER]) text_letter_routine();
        if (used_lib[L_REAL_TEXT]) real_text_routine();
        if (used_lib[L_READ_LINE]) read_line_routine();
        argument_routines();
        if (used_lib[L_EXIT]) {
            lib_enter(L_EXIT);
            a.call_import(kExitProcess);
        }
        random_routines();
        maths(L_FLOOR, C_FLOOR, false);
        maths(L_CEIL, C_CEIL, false);
        maths(L_SIN, C_SIN, false);
        maths(L_COS, C_COS, false);
        maths(L_TAN, C_TAN, false);
        maths(L_LOG, C_LOG, false);
        maths(L_EXP, C_EXP, false);
        maths(L_POW, C_POW, true);
        maths(L_ATAN2, C_ATAN2, true);
    }

    // ───────────────────────── decimals and bits ─────────────────────────

    // Whether slot s holds 2.0 just before instruction `at`: its nearest earlier write, with no
    // label between, is that constant.
    bool holds_two(int32_t s, uint32_t at) const {
        if (s < 0 || reached[static_cast<size_t>(s)]) return false;
        for (uint32_t k = at; k-- > 0;) {
            const XInst& p = fn->code[k];
            if (p.op == X_LABEL) return false;
            if (p.dst == s) return p.op == X_CONST && p.imm == 0x4000000000000000ll;
        }
        return false;
    }

    // Whether instruction k is a decimal constant that only the comparison right after it
    // reads. That comparison loads the constant itself, so its register is left alone.
    bool folds_into_compare(uint32_t k) const {
        const XInst& c = fn->code[k];
        if (c.op != X_CONST || xmm_of(c.dst) < 0 || reads[static_cast<size_t>(c.dst)] != 1 || k + 1 >= fn->ncode) return false;
        return fn->code[k + 1].op == X_FCMP && fn->code[k + 1].b == c.dst;
    }

    // Instructions that write nothing but their destination, so that a decimal register
    // keeps its value across them.
    static bool only_writes_dst(uint8_t op) {
        return op == X_REAL || op == X_FCMP || op == X_CONST || op == X_COPY || op == X_CMP || op == X_JZ ||
               op == X_JNZ || op == X_JCMP;
    }

    // The register holding the same operation on the same two decimal registers, computed
    // earlier in this run of code, if nothing since could have changed it; otherwise -1.
    int earlier_result(const XInst& in, uint32_t at) const {
        if (in.a < 0 || in.b < 0 || xmm_of(in.a) < 0 || xmm_of(in.b) < 0) return -1;
        for (uint32_t k = at; k-- > 0;) {
            const XInst& p = fn->code[k];
            if (p.op == X_LABEL || !only_writes_dst(p.op)) return -1;
            if (p.op != X_REAL || p.sub != in.sub || p.width != in.width || p.a != in.a || p.b != in.b) continue;
            // Its result overwrote an operand, so the operands no longer hold what it read.
            if (p.dst == in.a || p.dst == in.b) return -1;
            const int r = xmm_of(p.dst);
            for (uint32_t j = k + 1; j < at && r >= 0; j++) {
                const XInst& m = fn->code[j];
                if (!only_writes_dst(m.op) || m.dst == in.a || m.dst == in.b) return -1;
                if (m.dst >= 0 && xmm_of(m.dst) == r && !folds_into_compare(j)) return -1;
            }
            return r;
        }
        return -1;
    }

    // Addition and the like stay in decimal registers, where the work is done.
    void real_arithmetic(const XInst& in, uint32_t at) {
        if (in.sub == R_DIV) {
            get(RAX, in.b);
            a.rr(0x03, RAX, RAX);  // drops the sign of zero
            a.jcc(E, stub(in.line, "division by zero"));
        }
        // Work in the destination's own register unless that would lose `b`.
        int w = xmm_of(in.dst);
        if (w < 0 || w == xmm_of(in.b)) w = 0;
        const int again = earlier_result(in, at);
        if (again >= 0) {
            if (w != again) a.sse(0x66, 0x28, w, again);  // movapd: the same value, computed already
        } else {
            // Twice a number is that number added to itself, to the same bits.
            const bool doubles = in.sub == R_MUL && in.b >= 0 && (holds_two(in.a, at) || holds_two(in.b, at));
            if (doubles) {
                load_decimal(w, holds_two(in.a, at) ? in.b : in.a);
                a.sse(0xF2, 0x58, w, w);  // addsd
            } else {
                load_decimal(w, in.a);
                const uint8_t op = in.sub == R_ADD ? 0x58 : in.sub == R_SUB ? 0x5C : in.sub == R_MUL ? 0x59 : 0x5E;
                a.sse(0xF2, op, w, in_decimal(in.b, 1));
            }
            if (in.width == 32) {
                a.sse(0xF2, 0x5A, w, w);
                a.sse(0xF3, 0x5A, w, w);
            }
        }
        // `imm` says a later step of the same sum checks for this one.
        if (!in.imm) {
            a.sse(0x66, 0x7E, w, RAX, true);  // movq rax, w
            a.rr(0x03, RAX, RAX);              // drop the sign
            a.shift(5, RAX, 53);               // leaving the exponent
            a.with_imm(7, RAX, 0x7FF);         // all ones means not finite
            a.jcc(E, stub(in.line, "number overflow"));
        }
        store_decimal(in.dst, w);
    }

    bool real_instruction(const XInst& in, uint32_t at) {
        const bool single = in.width == 32;
        const uint64_t two63 = 0x43E0000000000000ull;
        if (in.sub == R_ADD || in.sub == R_SUB || in.sub == R_MUL || in.sub == R_DIV) {
            real_arithmetic(in, at);
            return true;
        }
        get(RAX, in.a);
        switch (in.sub) {
            case R_NEG:
                a.bytes({0x48, 0x0F, 0xBA, 0xF8, 63});  // btc rax, 63
                break;
            case R_SQRT:
                xmm0_from(RAX);
                a.bytes({0xF2, 0x0F, 0x51, 0xC0});
                if (single) round_to_single();
                rax_from_xmm0();
                unless_finite(stub(in.line, "the result is not a finite number"));
                break;
            case R_FROM_WHOLE:
                a.bytes({0xF2, 0x48, 0x0F, 0x2A, 0xC0});  // cvtsi2sd xmm0, rax
                if (single) round_to_single();
                rax_from_xmm0();
                break;
            case R_FROM_NATURAL: {
                uint32_t big = a.new_label(), done = a.new_label();
                a.test_reg(RAX);
                a.jcc(S, big);
                a.bytes({0xF2, 0x48, 0x0F, 0x2A, 0xC0});
                a.jmp(done);
                a.bind(big);
                // Halve, keeping the lost bit so rounding stays right, then double.
                a.mov(RCX, RAX);
                a.shift(5, RCX, 1);
                a.bytes({0x83, 0xE0, 0x01});  // and eax, 1
                a.rr(0x0B, RCX, RAX);
                a.bytes({0xF2, 0x48, 0x0F, 0x2A, 0xC1});
                a.bytes({0xF2, 0x0F, 0x58, 0xC0});
                a.bind(done);
                if (single) round_to_single();
                rax_from_xmm0();
                break;
            }
            case R_TO_WHOLE: case R_TO_NATURAL: {
                const bool sign = in.sub == R_TO_WHOLE;
                uint32_t bad = stub(in.line, "number out of range");
                xmm0_from(RAX);
                a.mov_imm(RCX, static_cast<int64_t>(sign ? 0xC3E0000000000000ull : 0xBFF0000000000000ull));
                xmm1_from(RCX);
                a.bytes({0x66, 0x0F, 0x2E, 0xC1});  // ucomisd xmm0, xmm1
                a.jcc(sign ? B : BE, bad);
                a.mov_imm(RCX, static_cast<int64_t>(sign ? two63 : 0x43F0000000000000ull));
                xmm1_from(RCX);
                a.bytes({0x66, 0x0F, 0x2E, 0xC1});
                a.jcc(AE, bad);
                if (sign) {
                    a.bytes({0xF2, 0x48, 0x0F, 0x2C, 0xC0});  // cvttsd2si rax, xmm0
                    break;
                }
                uint32_t small = a.new_label(), done = a.new_label();
                a.mov_imm(RCX, static_cast<int64_t>(two63));
                xmm1_from(RCX);
                a.bytes({0x66, 0x0F, 0x2E, 0xC1});
                a.jcc(B, small);
                a.bytes({0xF2, 0x0F, 0x5C, 0xC1});  // subsd
                a.bytes({0xF2, 0x48, 0x0F, 0x2C, 0xC0});
                a.bytes({0x48, 0x0F, 0xBA, 0xF8, 63});
                a.jmp(done);
                a.bind(small);
                a.bytes({0xF2, 0x48, 0x0F, 0x2C, 0xC0});
                a.bind(done);
                break;
            }
            case R_SINGLE:
                xmm0_from(RAX);
                round_to_single();
                rax_from_xmm0();
                unless_finite(stub(in.line, "number overflow"));
                break;
            case R_TO_BITS32:
                xmm0_from(RAX);
                a.bytes({0xF2, 0x0F, 0x5A, 0xC0});  // cvtsd2ss
                a.bytes({0x66, 0x0F, 0x7E, 0xC0});  // movd eax, xmm0
                break;
            case R_FROM_BITS32:
                a.bytes({0x66, 0x0F, 0x6E, 0xC0});  // movd xmm0, eax
                a.bytes({0xF3, 0x0F, 0x5A, 0xC0});  // cvtss2sd
                rax_from_xmm0();
                break;
            case R_CHECK:
                unless_finite(stub(in.line, "the result is not a finite number"));
                break;
            default: return false;
        }
        put(in.dst, RAX);
        return true;
    }

    bool bit_instruction(const XInst& in) {
        get(RAX, in.a);
        if (in.b >= 0) get(RCX, in.b);
        switch (in.sub) {
            case B_AND: a.bytes({0x48, 0x21, 0xC8}); break;
            case B_OR: a.bytes({0x48, 0x09, 0xC8}); break;
            case B_XOR: a.bytes({0x48, 0x31, 0xC8}); break;
            case B_NOT: a.bytes({0x48, 0xF7, 0xD0}); break;
            case B_LEFT: case B_RIGHT:
                a.with_imm(7, RCX, in.width);
                a.jcc(AE, stub(in.line, "the shift is outside the number"));
                a.bytes({0x48, 0xD3, static_cast<uint8_t>(in.sub == B_LEFT ? 0xE0 : in.sign ? 0xF8 : 0xE8)});
                break;
            default: return false;
        }
        extend_rax(in.width, in.sign);
        put(in.dst, RAX);
        return true;
    }

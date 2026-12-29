// Integer and index checks that match X-: a sum, difference or product that does not fit,
// or an index outside a list, stops the program. The check is kept in every benchmark.
#pragma once

#include <cstddef>
#include <cstdint>

[[noreturn]] inline void stop() { __builtin_trap(); }

inline int64_t add(int64_t a, int64_t b) {
    int64_t r;
    if (__builtin_add_overflow(a, b, &r)) stop();
    return r;
}

inline int64_t sub(int64_t a, int64_t b) {
    int64_t r;
    if (__builtin_sub_overflow(a, b, &r)) stop();
    return r;
}

inline int64_t mul(int64_t a, int64_t b) {
    int64_t r;
    if (__builtin_mul_overflow(a, b, &r)) stop();
    return r;
}

// X-'s `wrap+`: addition that wraps around instead of stopping.
inline int64_t wrap_add(int64_t a, int64_t b) {
    return static_cast<int64_t>(static_cast<uint64_t>(a) + static_cast<uint64_t>(b));
}

template <class Seq>
inline auto& at(Seq& s, std::size_t i) {
    if (i >= s.size()) stop();
    return s[i];
}

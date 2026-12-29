// The same program as bench/records.xminus. `wrap_add` is X-'s `wrap+`.
#include <cstdio>

#include "checked.hpp"

struct Body {
    int64_t x, y, vx, vy;
};

static void step(Body& b, int64_t pull) {
    b.vx = wrap_add(b.vx, sub(pull, b.x) / 16);
    b.vy = wrap_add(b.vy, sub(pull, b.y) / 16);
    b.x = wrap_add(b.x, b.vx / 8);
    b.y = wrap_add(b.y, b.vy / 8);
}

int main() {
    Body b{1000, -500, 3, 7};
    for (int64_t i = 0; i < 30000000; ++i) {
        step(b, i % 1000);
    }
    std::printf("Body[x = %lld, y = %lld, vx = %lld, vy = %lld]\n",
                static_cast<long long>(b.x), static_cast<long long>(b.y),
                static_cast<long long>(b.vx), static_cast<long long>(b.vy));
}

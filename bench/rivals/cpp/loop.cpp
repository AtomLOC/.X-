// The same program as bench/loop.xminus.
#include <cstdio>

#include "checked.hpp"

int main() {
    int64_t total = 0;
    for (int64_t i = 0; i < 400000000; ++i) {
        total = add(total, i % 7);
    }
    std::printf("%lld\n", static_cast<long long>(total));
}

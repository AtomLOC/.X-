// The same program as bench/fib.xminus.
#include <cstdio>

#include "checked.hpp"

static int64_t fib(int64_t n) {
    if (n < 2) return n;
    return add(fib(sub(n, 1)), fib(sub(n, 2)));
}

int main() {
    std::printf("%lld\n", static_cast<long long>(fib(35)));
}

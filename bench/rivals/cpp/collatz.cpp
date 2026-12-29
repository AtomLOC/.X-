// The same program as bench/collatz.xminus.
#include <cstdio>

#include "checked.hpp"

int main() {
    int64_t longest = 0;
    int64_t best = 0;
    for (int64_t start = 1; start < 3000000; ++start) {
        int64_t n = start;
        int64_t steps = 0;
        while (n != 1) {
            n = (n % 2 == 0) ? n / 2 : add(mul(3, n), 1);
            steps = add(steps, 1);
        }
        if (steps > longest) {
            longest = steps;
            best = start;
        }
    }
    std::printf("%lld %lld\n", static_cast<long long>(best), static_cast<long long>(longest));
}

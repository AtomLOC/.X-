// The same program as bench/lists.xminus.
#include <algorithm>
#include <cstdio>
#include <vector>

#include "checked.hpp"

int main() {
    std::vector<int64_t> xs;
    int64_t seed = 1;
    for (int i = 0; i < 1000000; ++i) {
        seed = add(mul(seed, 1103515245), 12345) % 2147483648LL;
        xs.push_back(seed);
    }
    int64_t total = 0;
    for (int pass = 0; pass < 20; ++pass) {
        for (std::size_t i = 0; i < xs.size(); ++i) {
            total = add(total, at(xs, i) % 1000);
            at(xs, i) = add(at(xs, i), 1);
        }
        for (int64_t x : xs) {
            total = add(total, x % 7);
        }
    }
    std::sort(xs.begin(), xs.end());
    std::printf("%lld %lld %lld\n", static_cast<long long>(total),
                static_cast<long long>(xs.front()), static_cast<long long>(xs.back()));
}

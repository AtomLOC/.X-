// The same program as bench/tables.xminus, using the standard unordered_map.
#include <cstdio>
#include <unordered_map>

#include "checked.hpp"

int main() {
    std::unordered_map<int64_t, int64_t> t;
    for (int64_t i = 0; i < 500000; ++i) {
        t[mul(i, 7919)] = i;
    }
    int64_t total = 0;
    for (int pass = 0; pass < 10; ++pass) {
        for (int64_t i = 0; i < 500000; ++i) {
            auto it = t.find(mul(i, 7919));
            if (it != t.end()) {
                total = add(total, it->second);
            }
        }
    }
    std::printf("%lld %lld\n", static_cast<long long>(t.size()), static_cast<long long>(total));
}

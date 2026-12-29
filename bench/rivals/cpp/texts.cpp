// The same program as bench/texts.xminus.
#include <cstdio>
#include <string>

#include "checked.hpp"

struct Item {
    std::string name;
    int64_t count;
};

static Item make(int64_t n) {
    return Item{"item " + std::to_string(n), n};
}

int main() {
    int64_t total = 0;
    for (int64_t i = 0; i < 1000000; ++i) {
        Item item = make(i);
        if (item.name == "item 500000") {
            total = add(total, 1000000);
        }
        total = add(total, item.count);
    }
    std::printf("%lld\n", static_cast<long long>(total));
}

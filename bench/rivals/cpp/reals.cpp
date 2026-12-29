// The same program as bench/reals.xminus. X- halts when any real it computes becomes
// infinite or "not a number", so every operation's result is checked the same way.
#include <cmath>
#include <cstdio>

#include "checked.hpp"

static double finite(double v) {
    if (!std::isfinite(v)) stop();
    return v;
}

static double fmul(double a, double b) { return finite(a * b); }
static double fadd(double a, double b) { return finite(a + b); }
static double fsub(double a, double b) { return finite(a - b); }

static int64_t escape(double cr, double ci) {
    double x = 0.0;
    double y = 0.0;
    int64_t n = 0;
    while (n < 500 && fadd(fmul(x, x), fmul(y, y)) <= 4.0) {
        double next_x = fadd(fsub(fmul(x, x), fmul(y, y)), cr);
        y = fadd(fmul(fmul(2.0, x), y), ci);
        x = next_x;
        n = add(n, 1);
    }
    return n;
}

int main() {
    int64_t total = 0;
    for (int64_t row_number = 0; row_number < 400; ++row_number) {
        for (int64_t column = 0; column < 600; ++column) {
            double cr = fsub(fmul(static_cast<double>(column), 0.005), 2.0);
            double ci = fsub(fmul(static_cast<double>(row_number), 0.006), 1.2);
            total = add(total, escape(cr, ci));
        }
    }
    std::printf("%lld\n", static_cast<long long>(total));
}

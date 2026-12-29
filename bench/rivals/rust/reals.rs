// The same program as bench/reals.xminus. X- halts when any real it computes becomes
// infinite or "not a number", so every operation's result is checked the same way.
fn finite(v: f64) -> f64 {
    if v.is_finite() {
        v
    } else {
        panic!("a real became infinite or not a number");
    }
}

fn mul(a: f64, b: f64) -> f64 {
    finite(a * b)
}

fn add(a: f64, b: f64) -> f64 {
    finite(a + b)
}

fn sub(a: f64, b: f64) -> f64 {
    finite(a - b)
}

fn escape(cr: f64, ci: f64) -> i64 {
    let mut x = 0.0f64;
    let mut y = 0.0f64;
    let mut n: i64 = 0;
    while n < 500 && add(mul(x, x), mul(y, y)) <= 4.0 {
        let next_x = add(sub(mul(x, x), mul(y, y)), cr);
        y = add(mul(mul(2.0, x), y), ci);
        x = next_x;
        n += 1;
    }
    n
}

fn main() {
    let mut total: i64 = 0;
    for row_number in 0..400i64 {
        for column in 0..600i64 {
            let cr = sub(mul(column as f64, 0.005), 2.0);
            let ci = sub(mul(row_number as f64, 0.006), 1.2);
            total += escape(cr, ci);
        }
    }
    println!("{}", total);
}

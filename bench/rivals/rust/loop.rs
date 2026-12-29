// The same program as bench/loop.xminus.
fn main() {
    let mut total: i64 = 0;
    for i in 0..400_000_000i64 {
        total += i % 7;
    }
    println!("{}", total);
}

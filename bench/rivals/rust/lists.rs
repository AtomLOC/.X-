// The same program as bench/lists.xminus.
fn main() {
    let mut xs: Vec<i64> = Vec::new();
    let mut seed: i64 = 1;
    for _ in 0..1_000_000 {
        seed = (seed * 1_103_515_245 + 12_345) % 2_147_483_648;
        xs.push(seed);
    }
    let mut total: i64 = 0;
    for _pass in 0..20 {
        for i in 0..xs.len() {
            total += xs[i] % 1000;
            xs[i] += 1;
        }
        for x in &xs {
            total += x % 7;
        }
    }
    xs.sort_unstable();
    println!("{} {} {}", total, xs[0], xs[xs.len() - 1]);
}

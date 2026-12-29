// The same program as bench/collatz.xminus.
fn main() {
    let mut longest: i64 = 0;
    let mut best: i64 = 0;
    for start in 1..3_000_000i64 {
        let mut n = start;
        let mut steps: i64 = 0;
        while n != 1 {
            n = if n % 2 == 0 { n / 2 } else { 3 * n + 1 };
            steps += 1;
        }
        if steps > longest {
            longest = steps;
            best = start;
        }
    }
    println!("{} {}", best, longest);
}

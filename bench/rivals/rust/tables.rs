// The same program as bench/tables.xminus, using the standard HashMap.
use std::collections::HashMap;

fn main() {
    let mut t: HashMap<i64, i64> = HashMap::new();
    for i in 0..500_000i64 {
        t.insert(i * 7919, i);
    }
    let mut total: i64 = 0;
    for _pass in 0..10 {
        for i in 0..500_000i64 {
            if let Some(v) = t.get(&(i * 7919)) {
                total += v;
            }
        }
    }
    println!("{} {}", t.len(), total);
}

// The same program as bench/texts.xminus.
struct Item {
    name: String,
    count: i64,
}

fn make(n: i64) -> Item {
    Item {
        name: format!("item {}", n),
        count: n,
    }
}

fn main() {
    let mut total: i64 = 0;
    for i in 0..1_000_000i64 {
        let item = make(i);
        if item.name == "item 500000" {
            total += 1_000_000;
        }
        total += item.count;
    }
    println!("{}", total);
}

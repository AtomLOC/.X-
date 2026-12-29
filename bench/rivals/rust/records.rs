// The same program as bench/records.xminus. `wrapping_add` is X-'s `wrap+`.
struct Body {
    x: i64,
    y: i64,
    vx: i64,
    vy: i64,
}

fn step(b: &mut Body, pull: i64) {
    b.vx = b.vx.wrapping_add((pull - b.x) / 16);
    b.vy = b.vy.wrapping_add((pull - b.y) / 16);
    b.x = b.x.wrapping_add(b.vx / 8);
    b.y = b.y.wrapping_add(b.vy / 8);
}

fn main() {
    let mut b = Body { x: 1000, y: -500, vx: 3, vy: 7 };
    for i in 0..30_000_000i64 {
        step(&mut b, i % 1000);
    }
    println!("Body[x = {}, y = {}, vx = {}, vy = {}]", b.x, b.y, b.vx, b.vy);
}

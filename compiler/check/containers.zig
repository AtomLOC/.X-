//! Lists and tables.
//!
//! A list is one word: 0 while empty and never filled, or the address of a block
//! `[length][room][items...]`. A table is one word too: 0, or the address of
//! `[entries][index][mask][last]`, where `entries` is a list of key and value
//! pairs, `index` finds them by hash, and `last` is the number of the entry found
//! last (0 when none). A look tries the entry after it first, and a read tries it
//! first, before probing the index.
//!
//! The work is done by small tasks the compiler writes for each item kind the
//! first time it is needed, out of the same instructions as everything else.

const std = @import("std");
const diag = @import("../diag.zig");
const ast = @import("../ast.zig");
const ir = @import("../ir.zig");
const types = @import("../types.zig");
const root_file = @import("../check.zig");

const Checker = root_file.Checker;
const Function = root_file.Function;
const Error = diag.Error;
const Type = types.Type;
const Value = root_file.Value;
const Place = root_file.Place;
const idx = Checker.idx;

// ───────────────────────── small steps ─────────────────────────

fn con(self: *Checker, n: i64) Error!u32 {
    const s = try self.slots(1);
    try self.setConst(s, n);
    return s;
}

fn loadAt(self: *Checker, pointer: u32, word: i64) Error!u32 {
    const s = try self.slots(1);
    try self.emit(.{ .op = .load, .dst = idx(s), .a = idx(pointer), .imm = word });
    return s;
}

fn storeAt(self: *Checker, pointer: u32, word: i64, value: u32) Error!void {
    try self.emit(.{ .op = .store, .a = idx(pointer), .imm = word, .b = idx(value) });
}

fn math(self: *Checker, op: ir.Op, a: u32, b: u32) Error!u32 {
    const s = try self.slots(1);
    try self.emit(.{ .op = op, .width = 64, .sign = 1, .dst = idx(s), .a = idx(a), .b = idx(b) });
    return s;
}

fn add(self: *Checker, a: u32, b: u32) Error!u32 {
    return math(self, .wadd, a, b);
}
fn sub(self: *Checker, a: u32, b: u32) Error!u32 {
    return math(self, .wsub, a, b);
}
fn mul(self: *Checker, a: u32, b: u32) Error!u32 {
    return math(self, .wmul, a, b);
}

fn bitOp(self: *Checker, how: ir.BitOp, a: u32, b: u32) Error!u32 {
    const s = try self.slots(1);
    try self.emit(.{ .op = .bits, .sub = @backingInt(how), .width = 64, .sign = 0, .dst = idx(s), .a = idx(a), .b = idx(b) });
    return s;
}

fn set(self: *Checker, dst: u32, src: u32) Error!void {
    try self.copyWords(dst, src, 1);
}

fn test_(self: *Checker, cond: ir.Cond, signed: bool, a: u32, b: u32) Error!u32 {
    const s = try self.slots(1);
    try self.emit(.{ .op = .cmp, .sub = @backingInt(cond), .sign = @intFromBool(signed), .dst = idx(s), .a = idx(a), .b = idx(b) });
    return s;
}

/// Jump to `target` unless `a cond b`, comparing as signed numbers.
fn unless(self: *Checker, cond: ir.Cond, a: u32, b: u32, target: i64) Error!void {
    try self.jumpIfZero(try test_(self, cond, true, a, b), target);
}

fn jumpIf(self: *Checker, flag: u32, target: i64) Error!void {
    try self.emit(.{ .op = .jnz, .a = idx(flag), .imm = target });
}

/// The address `pointer + index * words`, counted in words.
fn at(self: *Checker, pointer: u32, index: u32, words: u32) Error!u32 {
    const s = try self.slots(1);
    try self.emit(.{ .op = .index, .dst = idx(s), .a = idx(pointer), .b = idx(index), .imm = words });
    return s;
}

fn offset(self: *Checker, pointer: u32, words: i64) Error!u32 {
    const s = try self.slots(1);
    try self.emit(.{ .op = .addi, .dst = idx(s), .a = idx(pointer), .imm = words });
    return s;
}

/// Where the items of a list block begin.
pub fn itemsOf(self: *Checker, block: u32) Error!u32 {
    return offset(self, block, 2);
}

/// How many items the list whose block is in `block` holds.
pub fn listSize(self: *Checker, block: u32) Error!u32 {
    const out = try con(self, 0);
    const done = self.newLabel();
    try self.jumpIfZero(block, done);
    try self.emit(.{ .op = .load, .dst = idx(out), .a = idx(block), .imm = 0 });
    try self.label(done);
    return out;
}

pub fn tableSize(self: *Checker, table: u32) Error!u32 {
    const entries = try con(self, 0);
    const done = self.newLabel();
    try self.jumpIfZero(table, done);
    try self.emit(.{ .op = .load, .dst = idx(entries), .a = idx(table), .imm = 0 });
    try self.label(done);
    return listSize(self, entries);
}

/// A new block of zeroed words.
fn newBlock(self: *Checker, words: u32) Error!u32 {
    const bytes = try mul(self, words, try con(self, 8));
    const s = try self.slots(1);
    try self.callLib(.block, &.{bytes}, s);
    return s;
}

fn free(self: *Checker, pointer: u32) Error!void {
    try self.callLib(.block_free, &.{pointer}, try self.slots(1));
}

/// Copy `count` words from one address to another, lowest first.
fn moveUp(self: *Checker, to: u32, from: u32, count: u32) Error!void {
    const i = try con(self, 0);
    const top = self.newLabel();
    const end = self.newLabel();
    try self.label(top);
    try unless(self, .lt, i, count, end);
    const word = try loadAt(self, try at(self, from, i, 1), 0);
    try storeAt(self, try at(self, to, i, 1), 0, word);
    try set(self, i, try add(self, i, try con(self, 1)));
    try self.jump(top);
    try self.label(end);
}

// ───────────────────────── helper tasks ─────────────────────────

const Helper = struct { function: Function = .{}, previous: *Function, index: u32, key: []const u8 };

/// The number of the helper called `key`, and whether it still has to be written.
fn helperIndex(self: *Checker, key: []const u8) Error!struct { index: u32, missing: bool } {
    if (self.helpers.get(key)) |index| return .{ .index = index, .missing = false };
    const index: u32 = @intCast(self.funcs.items.len);
    try self.helpers.put(self.arena, key, index);
    try self.funcs.append(self.arena, undefined);
    return .{ .index = index, .missing = true };
}

/// Start writing a helper that takes `words` values. They arrive in slots 1 up.
fn open(self: *Checker, h: *Helper, words: u32) Error!void {
    h.previous = self.f;
    self.f = &h.function;
    _ = try self.slots(1 + words);
    self.f.nparams = 1 + words;
}

fn close(self: *Checker, h: *Helper) Error!void {
    try self.emit(.{ .op = .ret, .imm = 0 });
    const made = try self.finish();
    self.funcs.items[h.index] = made;
    self.f = h.previous;
}

/// Give back one word from a helper.
fn give(self: *Checker, value: u32) Error!void {
    try storeAt(self, 0, 0, value);
}

/// Call helper `index`, and return the slot holding what it gave.
fn call(self: *Checker, index: u32, args: []const u32) Error!u32 {
    const buffer = try self.slots(1);
    const pointer = try self.slots(1);
    const status = try self.slots(1);
    try self.setConst(buffer, 0);
    try self.emit(.{ .op = .addr, .dst = idx(pointer), .a = idx(buffer), .imm2 = 1 });
    try self.emit(.{ .op = .arg, .a = idx(pointer), .imm = 0 });
    for (args, 1..) |slot, i| try self.emit(.{ .op = .arg, .a = idx(slot), .imm = @intCast(i) });
    try self.emit(.{ .op = .call, .dst = idx(status), .imm = index });
    return buffer;
}

fn named(self: *Checker, what: []const u8, t: *const Type) Error![]const u8 {
    return std.fmt.allocPrint(self.arena, "{s} {d}", .{ what, @intFromPtr(t) });
}

fn sized(self: *Checker, what: []const u8, words: u32) Error![]const u8 {
    return std.fmt.allocPrint(self.arena, "{s} words {d}", .{ what, words });
}

/// push(address of the list word) gives the address of a new last item.
fn pushHelper(self: *Checker, words: u32) Error!u32 {
    const known = try helperIndex(self, try sized(self, "push", words));
    if (!known.missing) return known.index;
    var h: Helper = .{ .previous = undefined, .index = known.index, .key = "" };
    try open(self, &h, 1);
    const address: u32 = 1;
    const one = try con(self, 1);
    const w = try con(self, words);

    const list = try loadAt(self, address, 0);
    const have = self.newLabel();
    const room = self.newLabel();
    try jumpIf(self, list, have);
    const first = try newBlock(self, try add(self, try con(self, 2), try mul(self, try con(self, 4), w)));
    try storeAt(self, first, 1, try con(self, 4));
    try storeAt(self, address, 0, first);
    try set(self, list, first);
    try self.label(have);

    const len = try loadAt(self, list, 0);
    const cap = try loadAt(self, list, 1);
    try unless(self, .eq, len, cap, room);
    const twice = try add(self, cap, cap);
    const bigger = try newBlock(self, try add(self, try con(self, 2), try mul(self, twice, w)));
    try storeAt(self, bigger, 0, len);
    try storeAt(self, bigger, 1, twice);
    try moveUp(self, try itemsOf(self, bigger), try itemsOf(self, list), try mul(self, len, w));
    try free(self, list);
    try storeAt(self, address, 0, bigger);
    try set(self, list, bigger);
    try self.label(room);

    const item = try at(self, try itemsOf(self, list), len, words);
    try storeAt(self, list, 0, try add(self, len, one));
    try give(self, item);
    try close(self, &h);
    return known.index;
}

/// insert(address of the list word, place) gives the address of the freed item.
fn insertHelper(self: *Checker, words: u32) Error!u32 {
    const push = try pushHelper(self, words);
    const known = try helperIndex(self, try sized(self, "insert", words));
    if (!known.missing) return known.index;
    var h: Helper = .{ .previous = undefined, .index = known.index, .key = "" };
    try open(self, &h, 2);
    const address: u32 = 1;
    const place: u32 = 2;
    _ = try call(self, push, &.{address});
    const list = try loadAt(self, address, 0);
    const items = try itemsOf(self, list);
    const w = try con(self, words);
    const one = try con(self, 1);
    // Shift every word after `place` up by one item, highest first.
    const lowest = try mul(self, place, w);
    const i = try mul(self, try sub(self, try loadAt(self, list, 0), one), w);
    const top = self.newLabel();
    const end = self.newLabel();
    try self.label(top);
    try unless(self, .gt, i, lowest, end);
    try set(self, i, try sub(self, i, one));
    const word = try loadAt(self, try at(self, items, i, 1), 0);
    try storeAt(self, try at(self, items, try add(self, i, w), 1), 0, word);
    try self.jump(top);
    try self.label(end);
    try give(self, try at(self, items, place, words));
    try close(self, &h);
    return known.index;
}

/// remove(block, place): close the gap over an item that was moved out.
fn removeHelper(self: *Checker, words: u32) Error!u32 {
    const known = try helperIndex(self, try sized(self, "remove", words));
    if (!known.missing) return known.index;
    var h: Helper = .{ .previous = undefined, .index = known.index, .key = "" };
    try open(self, &h, 2);
    const list: u32 = 1;
    const place: u32 = 2;
    const items = try itemsOf(self, list);
    const w = try con(self, words);
    const one = try con(self, 1);
    const len = try sub(self, try loadAt(self, list, 0), one);
    const to = try at(self, items, place, words);
    const count = try mul(self, try sub(self, len, place), w);
    try moveUp(self, to, try offset(self, to, words), count);
    const zero = try con(self, 0);
    const last = try at(self, items, len, words);
    for (0..words) |k| try storeAt(self, last, @intCast(k), zero);
    try storeAt(self, list, 0, len);
    try close(self, &h);
    return known.index;
}

/// copy(block, from, count) gives a new block holding those items as they are.
fn copyHelper(self: *Checker, words: u32) Error!u32 {
    const known = try helperIndex(self, try sized(self, "copy", words));
    if (!known.missing) return known.index;
    var h: Helper = .{ .previous = undefined, .index = known.index, .key = "" };
    try open(self, &h, 3);
    const list: u32 = 1;
    const from: u32 = 2;
    const count: u32 = 3;
    const none = self.newLabel();
    try self.jumpIfZero(count, none);
    const w = try con(self, words);
    const made = try newBlock(self, try add(self, try con(self, 2), try mul(self, count, w)));
    try storeAt(self, made, 0, count);
    try storeAt(self, made, 1, count);
    try moveUp(self, try itemsOf(self, made), try at(self, try itemsOf(self, list), from, words), try mul(self, count, w));
    try give(self, made);
    try self.label(none);
    try close(self, &h);
    return known.index;
}

/// Load the item at an address into slots of its own.
pub fn loadItem(self: *Checker, pointer: u32, t: *Type) Error!u32 {
    const slot = try self.slots(t.words);
    var k: u32 = 0;
    while (k < t.words) : (k += 1)
        try self.emit(.{ .op = .load, .dst = idx(slot + k), .a = idx(pointer), .imm = k });
    return slot;
}

pub fn storeItem(self: *Checker, pointer: u32, slot: u32, words: u32) Error!void {
    var k: u32 = 0;
    while (k < words) : (k += 1) try storeAt(self, pointer, k, slot + k);
}

/// Give every item of a block its own copy of what it holds, or release it.
fn eachItemHelper(self: *Checker, op: ir.Op, elem: *Type) Error!u32 {
    const known = try helperIndex(self, try named(self, if (op == .retain) "own" else "release", elem));
    if (!known.missing) return known.index;
    var h: Helper = .{ .previous = undefined, .index = known.index, .key = "" };
    try open(self, &h, 1);
    const list: u32 = 1;
    const end = self.newLabel();
    const top = self.newLabel();
    try self.jumpIfZero(list, end);
    const len = try loadAt(self, list, 0);
    const items = try itemsOf(self, list);
    const i = try con(self, 0);
    const one = try con(self, 1);
    try self.label(top);
    try unless(self, .lt, i, len, end);
    const pointer = try at(self, items, i, elem.words);
    const slot = try loadItem(self, pointer, elem);
    try self.counted(op, slot, elem);
    if (op == .retain) try storeItem(self, pointer, slot, elem.words);
    try set(self, i, try add(self, i, one));
    try self.jump(top);
    try self.label(end);
    try close(self, &h);
    return known.index;
}

/// drop(block): release the items, then the block.
fn listDropHelper(self: *Checker, elem: *Type) Error!u32 {
    const known = try helperIndex(self, try named(self, "drop list", elem));
    if (!known.missing) return known.index;
    var h: Helper = .{ .previous = undefined, .index = known.index, .key = "" };
    try open(self, &h, 1);
    if (elem.holds) _ = try call(self, try eachItemHelper(self, .release, elem), &.{1});
    try free(self, 1);
    try close(self, &h);
    return known.index;
}

/// A new block with copies of `count` items from `from`, owning what they hold.
fn sliceBlock(self: *Checker, list: u32, from: u32, count: u32, elem: *Type) Error!u32 {
    const made = try call(self, try copyHelper(self, elem.words), &.{ list, from, count });
    if (elem.holds) _ = try call(self, try eachItemHelper(self, .retain, elem), &.{made});
    return made;
}

// ───────────────────────── tables ─────────────────────────

/// The bucket a key starts looking in.
fn home(self: *Checker, key: u32, kind: *Type, mask: u32) Error!u32 {
    var hash: u32 = undefined;
    if (kind.tag == .text) {
        hash = try self.slots(1);
        try self.callLib(.hash, &.{key}, hash);
    } else {
        const mixed = try mul(self, key, try con(self, @bitCast(@as(u64, 0x9E3779B97F4A7C15))));
        hash = try bitOp(self, .right, mixed, try con(self, 32));
    }
    return bitOp(self, .and_, hash, mask);
}

fn sameKey(self: *Checker, a: u32, b: u32, kind: *Type) Error!u32 {
    if (kind.tag != .text) return test_(self, .eq, false, a, b);
    const s = try self.slots(1);
    try self.emit(.{ .op = .teq, .dst = idx(s), .a = idx(a), .b = idx(b) });
    return s;
}

/// find(table, key) gives the address of the entry with that key, or 0. It
/// records the entry as the table's last found.
fn findHelper(self: *Checker, t: *Type) Error!u32 {
    const known = try helperIndex(self, try named(self, "find", t));
    if (!known.missing) return known.index;
    var h: Helper = .{ .previous = undefined, .index = known.index, .key = "" };
    try open(self, &h, 2);
    const table: u32 = 1;
    const key: u32 = 2;
    const words = t.entry.?.words;
    const end = self.newLabel();
    const top = self.newLabel();
    const next = self.newLabel();
    try self.jumpIfZero(table, end);
    const entries = try loadAt(self, table, 0);
    const index = try loadAt(self, table, 1);
    const mask = try loadAt(self, table, 2);
    const items = try itemsOf(self, entries);
    const b = try home(self, key, t.key.?, mask);
    const one = try con(self, 1);
    try self.label(top);
    const e = try readBucket(self, try bucketAt(self, index, b));
    try self.jumpIfZero(e, end);
    const pointer = try at(self, items, try sub(self, e, one), words);
    const found = try loadAt(self, pointer, 0);
    try self.jumpIfZero(try sameKey(self, found, key, t.key.?), next);
    try storeAt(self, table, 3, e);
    try give(self, pointer);
    try self.jump(end);
    try self.label(next);
    try set(self, b, try bitOp(self, .and_, try add(self, b, one), mask));
    try self.jump(top);
    try self.label(end);
    try close(self, &h);
    return known.index;
}

/// Like `findHelper`, but first tries the entry the table last found. A look (`ahead`)
/// tries the one after it, which is the next key when the keys are gone through in
/// the order they were added; a read tries that same entry, which a look has just
/// found. A wrong guess only costs the key comparison.
fn guessEntry(self: *Checker, t: *Type, table: u32, key: u32, ahead: bool) Error!u32 {
    const found = try con(self, 0);
    const end = self.newLabel();
    const probe = self.newLabel();
    try self.jumpIfZero(table, end);
    const last = try loadAt(self, table, 3);
    const number = if (ahead) try add(self, last, try con(self, 1)) else last;
    try self.jumpIfZero(number, probe);
    const entries = try loadAt(self, table, 0);
    try unless(self, .le, number, try loadAt(self, entries, 0), probe);
    const words = t.entry.?.words;
    const pointer = try at(self, try offset(self, entries, 2 - @as(i64, words)), number, words);
    const there = try loadAt(self, pointer, 0);
    try self.jumpIfZero(try sameKey(self, there, key, t.key.?), probe);
    try storeAt(self, table, 3, number);
    try set(self, found, pointer);
    try self.jump(end);
    try self.label(probe);
    try set(self, found, try call(self, try findHelper(self, t), &.{ table, key }));
    try self.label(end);
    return found;
}

/// The address of a bucket. A bucket holds an entry number in four bytes.
fn bucketAt(self: *Checker, index: u32, b: u32) Error!u32 {
    const s = try self.slots(1);
    try self.emit(.{ .op = .index, .width = 32, .dst = idx(s), .a = idx(index), .b = idx(b), .imm = 1 });
    return s;
}

fn readBucket(self: *Checker, pointer: u32) Error!u32 {
    const s = try self.slots(1);
    try self.emit(.{ .op = .load, .width = 32, .dst = idx(s), .a = idx(pointer) });
    return s;
}

fn writeBucket(self: *Checker, pointer: u32, number: u32) Error!void {
    try self.emit(.{ .op = .store, .width = 32, .a = idx(pointer), .b = idx(number) });
}

/// Note entry number `number` (counting from 1) in the first free bucket.
fn place_(self: *Checker, index: u32, mask: u32, start: u32, number: u32) Error!void {
    const one = try con(self, 1);
    const top = self.newLabel();
    const free_bucket = self.newLabel();
    try self.label(top);
    const pointer = try bucketAt(self, index, start);
    const there = try readBucket(self, pointer);
    try self.jumpIfZero(there, free_bucket);
    try set(self, start, try bitOp(self, .and_, try add(self, start, one), mask));
    try self.jump(top);
    try self.label(free_bucket);
    try writeBucket(self, pointer, number);
}

/// put(address of the table word, key) gives the address of the value for that
/// key, making a zeroed one if there was none. The key given is used up.
fn putHelper(self: *Checker, t: *Type) Error!u32 {
    const find = try findHelper(self, t);
    const words = t.entry.?.words;
    const push = try pushHelper(self, words);
    const known = try helperIndex(self, try named(self, "put", t));
    if (!known.missing) return known.index;
    var h: Helper = .{ .previous = undefined, .index = known.index, .key = "" };
    try open(self, &h, 2);
    const address: u32 = 1;
    const key: u32 = 2;
    const end = self.newLabel();
    const absent = self.newLabel();
    const table = try loadAt(self, address, 0);
    const found = try call(self, find, &.{ table, key });
    try self.jumpIfZero(found, absent);
    if (t.key.?.tag == .text) try self.emit(.{ .op = .release, .a = idx(key) });
    try give(self, try offset(self, found, 1));
    try self.jump(end);
    try self.label(absent);

    const made = self.newLabel();
    try jumpIf(self, table, made);
    const fresh = try newBlock(self, try con(self, 4));
    try storeAt(self, fresh, 1, try newBlock(self, try con(self, 4)));
    try storeAt(self, fresh, 2, try con(self, 7));
    try storeAt(self, address, 0, fresh);
    try set(self, table, fresh);
    try self.label(made);

    // The list word of the entries is the first word of the table.
    const pointer = try call(self, push, &.{table});
    try storeAt(self, pointer, 0, key);
    const entries = try loadAt(self, table, 0);
    const len = try loadAt(self, entries, 0);
    const items = try itemsOf(self, entries);
    const mask = try loadAt(self, table, 2);
    const index = try loadAt(self, table, 1);
    const one = try con(self, 1);

    // Keep the index under half full, so looking stays short.
    const roomy = self.newLabel();
    const first = try con(self, 0);
    const size = try add(self, mask, one);
    try unless(self, .gt, try add(self, len, len), size, roomy);
    const twice = try add(self, size, size);
    try free(self, index);
    try set(self, index, try newBlock(self, try bitOp(self, .right, twice, one)));
    try set(self, mask, try sub(self, twice, one));
    try storeAt(self, table, 1, index);
    try storeAt(self, table, 2, mask);
    const again = self.newLabel();
    const rebuilt = self.newLabel();
    try self.label(again);
    try unless(self, .lt, first, try sub(self, len, one), rebuilt);
    const old_key = try loadAt(self, try at(self, items, first, words), 0);
    const old_home = try home(self, old_key, t.key.?, mask);
    try set(self, first, try add(self, first, one));
    try place_(self, index, mask, old_home, first);
    try self.jump(again);
    try self.label(rebuilt);
    try self.label(roomy);

    const start = try home(self, key, t.key.?, mask);
    try place_(self, index, mask, start, len);
    try give(self, try offset(self, pointer, 1));
    try self.label(end);
    try close(self, &h);
    return known.index;
}

/// remove(table, key, where to put the entry) gives 1 if there was one.
fn takeHelper(self: *Checker, t: *Type) Error!u32 {
    const known = try helperIndex(self, try named(self, "take", t));
    if (!known.missing) return known.index;
    var h: Helper = .{ .previous = undefined, .index = known.index, .key = "" };
    try open(self, &h, 3);
    const table: u32 = 1;
    const key: u32 = 2;
    const out: u32 = 3;
    const words = t.entry.?.words;
    const end = self.newLabel();
    try self.jumpIfZero(table, end);
    // Entry numbers move when an entry is taken out, so the last found one is forgotten.
    try storeAt(self, table, 3, try con(self, 0));
    const entries = try loadAt(self, table, 0);
    const index = try loadAt(self, table, 1);
    const mask = try loadAt(self, table, 2);
    const items = try itemsOf(self, entries);
    const one = try con(self, 1);
    const zero = try con(self, 0);

    // Find the bucket of this key.
    const b = try home(self, key, t.key.?, mask);
    const e = try con(self, 0);
    const look = self.newLabel();
    const other = self.newLabel();
    const found = self.newLabel();
    try self.label(look);
    try set(self, e, try readBucket(self, try bucketAt(self, index, b)));
    try self.jumpIfZero(e, end);
    const there = try loadAt(self, try at(self, items, try sub(self, e, one), words), 0);
    try self.jumpIfZero(try sameKey(self, there, key, t.key.?), other);
    try self.jump(found);
    try self.label(other);
    try set(self, b, try bitOp(self, .and_, try add(self, b, one), mask));
    try self.jump(look);
    try self.label(found);

    const gone = try sub(self, e, one);
    try moveUp(self, out, try at(self, items, gone, words), try con(self, words));

    // Close the gap in the index: move back whatever would no longer be found.
    const j = try add(self, b, zero);
    const shift = self.newLabel();
    const stays = self.newLabel();
    const closed = self.newLabel();
    try self.label(shift);
    try set(self, j, try bitOp(self, .and_, try add(self, j, one), mask));
    const n = try readBucket(self, try bucketAt(self, index, j));
    try self.jumpIfZero(n, closed);
    const k = try loadAt(self, try at(self, items, try sub(self, n, one), words), 0);
    const start = try home(self, k, t.key.?, mask);
    const from_home = try bitOp(self, .and_, try sub(self, j, start), mask);
    const from_gap = try bitOp(self, .and_, try sub(self, j, b), mask);
    try unless(self, .ge, from_home, from_gap, stays);
    try writeBucket(self, try bucketAt(self, index, b), n);
    try set(self, b, j);
    try self.label(stays);
    try self.jump(shift);
    try self.label(closed);
    try writeBucket(self, try bucketAt(self, index, b), zero);

    // Move the last entry into the hole and tell its bucket.
    const len = try sub(self, try loadAt(self, entries, 0), one);
    const last = try at(self, items, len, words);
    const done = self.newLabel();
    try unless(self, .ne, gone, len, done);
    try moveUp(self, try at(self, items, gone, words), last, try con(self, words));
    const moved_home = try home(self, try loadAt(self, last, 0), t.key.?, mask);
    const old_number = try add(self, len, one);
    const seek = self.newLabel();
    const hit = self.newLabel();
    try self.label(seek);
    const bucket = try bucketAt(self, index, moved_home);
    try self.jumpIfZero(try test_(self, .ne, false, try readBucket(self, bucket), old_number), hit);
    try set(self, moved_home, try bitOp(self, .and_, try add(self, moved_home, one), mask));
    try self.jump(seek);
    try self.label(hit);
    try writeBucket(self, bucket, try add(self, gone, one));
    try self.label(done);
    for (0..words) |w| try storeAt(self, last, @intCast(w), zero);
    try storeAt(self, entries, 0, len);
    try give(self, one);
    try self.label(end);
    try close(self, &h);
    return known.index;
}

fn tableCopyHelper(self: *Checker, t: *Type) Error!u32 {
    const known = try helperIndex(self, try named(self, "copy table", t));
    if (!known.missing) return known.index;
    var h: Helper = .{ .previous = undefined, .index = known.index, .key = "" };
    try open(self, &h, 1);
    const table: u32 = 1;
    const end = self.newLabel();
    try self.jumpIfZero(table, end);
    const made = try newBlock(self, try con(self, 4));
    const entries = try loadAt(self, table, 0);
    const len = try loadAt(self, entries, 0);
    const zero = try con(self, 0);
    try storeAt(self, made, 0, try sliceBlock(self, entries, zero, len, t.entry.?));
    const mask = try loadAt(self, table, 2);
    const one = try con(self, 1);
    const size = try add(self, mask, one);
    // A table emptied by removals has no entries block to copy.
    const words = try bitOp(self, .right, size, one);
    const index = try newBlock(self, words);
    try moveUp(self, index, try loadAt(self, table, 1), words);
    try storeAt(self, made, 1, index);
    try storeAt(self, made, 2, mask);
    try give(self, made);
    try self.label(end);
    try close(self, &h);
    return known.index;
}

fn tableDropHelper(self: *Checker, t: *Type) Error!u32 {
    const known = try helperIndex(self, try named(self, "drop table", t));
    if (!known.missing) return known.index;
    var h: Helper = .{ .previous = undefined, .index = known.index, .key = "" };
    try open(self, &h, 1);
    const table: u32 = 1;
    const end = self.newLabel();
    try self.jumpIfZero(table, end);
    _ = try call(self, try listDropHelper(self, t.entry.?), &.{try loadAt(self, table, 0)});
    try free(self, try loadAt(self, table, 1));
    try free(self, table);
    try self.label(end);
    try close(self, &h);
    return known.index;
}

// ───────────────────────── owning ─────────────────────────

/// What `counted` does for a list or table in `slot`: `.retain` replaces it with
/// a full copy, `.release` frees it.
pub fn ownContainer(self: *Checker, op: ir.Op, slot: u32, t: *Type) Error!void {
    const empty = self.newLabel();
    try self.jumpIfZero(slot, empty);
    if (t.tag == .table) {
        if (op == .retain) {
            try set(self, slot, try call(self, try tableCopyHelper(self, t), &.{slot}));
        } else _ = try call(self, try tableDropHelper(self, t), &.{slot});
    } else {
        const elem = t.elem.?;
        if (op == .retain) {
            const len = try loadAt(self, slot, 0);
            try set(self, slot, try sliceBlock(self, slot, try con(self, 0), len, elem));
        } else _ = try call(self, try listDropHelper(self, elem), &.{slot});
    }
    try self.label(empty);
}

// ───────────────────────── places ─────────────────────────

/// The list or table word named by a place, loaded into a slot.
pub fn wordOf(self: *Checker, p: Place) Error!u32 {
    const s = try self.slots(1);
    var one = p;
    one.type = &types.whole;
    try self.loadRaw(one, s);
    return s;
}

/// The address of the word a place names, so a helper can replace it.
pub fn addressOf(self: *Checker, p: Place) Error!u32 {
    const pointer = try self.slots(1);
    if (p.indirect) {
        try self.emit(.{ .op = .addi, .dst = idx(pointer), .a = idx(p.slot), .imm = p.offset });
    } else {
        try self.emit(.{ .op = .addr, .dst = idx(pointer), .a = idx(p.slot), .imm = p.offset, .imm2 = p.type.words });
    }
    return pointer;
}

fn check(self: *Checker, flag: u32, line: u32, why: []const u8) Error!void {
    const ok = self.newLabel();
    try jumpIf(self, flag, ok);
    try self.halt(line, why);
    try self.label(ok);
}

/// Halt unless `0 <= index < size`.
fn inside(self: *Checker, index: u32, size: u32, line: u32) Error!void {
    try check(self, try test_(self, .lt, false, index, size), line, "item outside the list");
}

/// `list#at`: the address of that item. `known` says the index is already known
/// to be inside the list, so no check is made.
pub fn listItem(self: *Checker, base: Place, index: u32, known: bool, line: u32) Error!u32 {
    const list = try wordOf(self, base);
    if (!known) try inside(self, index, try listSize(self, list), line);
    return at(self, try itemsOf(self, list), index, base.type.elem.?.words);
}

/// `table#key`: the address of its value. With `make`, a missing key is added.
pub fn tableItem(self: *Checker, base: Place, key: Value, make: bool, line: u32) Error!u32 {
    const t = base.type;
    if (make) {
        const mine = try self.slots(1);
        try set(self, mine, key.slot);
        if (t.key.?.tag == .text) try self.emit(.{ .op = .retain, .a = idx(mine) });
        return call(self, try putHelper(self, t), &.{ try addressOf(self, base), mine });
    }
    const found = try guessEntry(self, t, try wordOf(self, base), key.slot, false);
    try check(self, found, line, "the table has no such key");
    return offset(self, found, 1);
}

// ───────────────────────── what can be asked of them ─────────────────────────

const Method = enum { add, insert, remove, sort, slice, join, put, find, has, keys };

/// Whether this method changes the value it is called on.
pub fn changes(name: []const u8) bool {
    const which = std.meta.stringToEnum(Method, name) orelse return false;
    return switch (which) {
        .add, .insert, .remove, .sort, .put => true,
        else => false,
    };
}

fn takes(t: *Type, which: Method) ?usize {
    if (t.tag == .list) return switch (which) {
        .add, .remove, .join => 1,
        .insert, .slice => 2,
        .sort => 0,
        else => null,
    };
    if (t.tag == .table) return switch (which) {
        .put => 2,
        .find, .has, .remove => 1,
        .keys => 0,
        else => null,
    };
    return null;
}

/// Check that `t` has a method of this name taking these values.
pub fn knownMethod(self: *Checker, t: *Type, name: []const u8, args: []const ast.Arg, line: u32) Error!void {
    const which = std.meta.stringToEnum(Method, name) orelse
        return self.d.fail(line, "`{s}` has nothing called `{s}`", .{ t.name, name });
    const wanted = takes(t, which) orelse return self.d.fail(line, "`{s}` has nothing called `{s}`", .{ t.name, name });
    if (args.len != wanted) return self.d.fail(line, "`{s}` takes {d} value(s), not {d}", .{ name, wanted, args.len });
    for (args) |a| {
        if (a.name != null or a.mode != .read) return self.d.fail(line, "`{s}` is given plain values", .{name});
    }
}

/// The values a method is given, worked out before the list itself is found.
pub fn methodArgs(self: *Checker, t: *Type, name: []const u8, args: []const ast.Arg) Error![]Value {
    const which = std.meta.stringToEnum(Method, name).?;
    const out = try self.arena.alloc(Value, args.len);
    for (args, out, 0..) |a, *v, i| {
        var use: root_file.Use = .borrow;
        const want: *Type = switch (which) {
            .add => blk: {
                use = .own;
                break :blk t.elem.?;
            },
            .insert => if (i == 0) &types.whole else blk: {
                use = .own;
                break :blk t.elem.?;
            },
            .remove => if (t.tag == .list) &types.whole else t.key.?,
            .slice => &types.whole,
            .join => &types.text,
            // The table keeps its own count of a key, so none is asked for.
            .put => if (i == 0) t.key.? else blk: {
                use = .own;
                break :blk t.entry.?.fields[1].type;
            },
            .find, .has => t.key.?,
            .sort, .keys => unreachable,
        };
        v.* = try self.value(a.value, want, use);
    }
    return out;
}

/// A method that changes the list or table at `p`. Null when it gives nothing.
pub fn changingMethod(self: *Checker, p: Place, name: []const u8, args: []const Value, line: u32) Error!?Value {
    const t = p.type;
    const which = std.meta.stringToEnum(Method, name).?;
    if (t.tag == .table) switch (which) {
        .put => {
            const made = try call(self, try putHelper(self, t), &.{ try addressOf(self, p), try owned(self, args[0]) });
            const elem = t.entry.?.fields[1].type;
            if (elem.holds) try self.counted(.release, try loadItem(self, made, elem), elem);
            try storeItem(self, made, args[1].slot, elem.words);
            if (elem.holds) try self.zeroWords(args[1].slot, elem.words);
            return null;
        },
        .remove => {
            const entry = t.entry.?;
            const room = try self.slots(entry.words);
            try self.zeroWords(room, entry.words);
            const pointer = try self.slots(1);
            try self.emit(.{ .op = .addr, .dst = idx(pointer), .a = idx(room), .imm2 = entry.words });
            const out = try self.temp(&types.truth);
            try set(self, out.slot, try call(self, try takeHelper(self, t), &.{ try wordOf(self, p), args[0].slot, pointer }));
            try self.counted(.release, room, entry);
            try self.zeroWords(room, entry.words);
            return out;
        },
        else => unreachable,
    };
    const elem = t.elem.?;
    switch (which) {
        .add => {
            const made = try call(self, try pushHelper(self, elem.words), &.{try addressOf(self, p)});
            try storeItem(self, made, args[0].slot, elem.words);
            if (elem.holds) try self.zeroWords(args[0].slot, elem.words);
            return null;
        },
        .insert => {
            const size = try listSize(self, try wordOf(self, p));
            try check(self, try test_(self, .le, false, args[0].slot, size), line, "item outside the list");
            const made = try call(self, try insertHelper(self, elem.words), &.{ try addressOf(self, p), args[0].slot });
            try storeItem(self, made, args[1].slot, elem.words);
            if (elem.holds) try self.zeroWords(args[1].slot, elem.words);
            return null;
        },
        .remove => {
            const list = try wordOf(self, p);
            try inside(self, args[0].slot, try listSize(self, list), line);
            // The item moves out to the caller.
            const out = try self.temp(elem);
            const pointer = try at(self, try itemsOf(self, list), args[0].slot, elem.words);
            var k: u32 = 0;
            while (k < elem.words) : (k += 1)
                try self.emit(.{ .op = .load, .dst = idx(out.slot + k), .a = idx(pointer), .imm = k });
            _ = try call(self, try removeHelper(self, elem.words), &.{ list, args[0].slot });
            return out;
        },
        .sort => {
            const kind = elem.plain();
            if (!(kind.isInt() or kind.tag == .real or kind.tag == .text))
                return self.d.fail(line, "only numbers and texts can be sorted, not `{s}`", .{elem.name});
            _ = try call(self, try sortHelper(self, kind), &.{try wordOf(self, p)});
            return null;
        },
        else => unreachable,
    }
}

/// A key the table may keep: its own count of a text.
fn owned(self: *Checker, v: Value) Error!u32 {
    const mine = try self.slots(1);
    try set(self, mine, v.slot);
    if (v.type.holds) try self.zeroWords(v.slot, 1);
    return mine;
}

/// A method that only looks. `source` holds the list or table word.
pub fn lookingMethod(self: *Checker, t: *Type, source: u32, name: []const u8, args: []const Value, line: u32) Error!Value {
    const which = std.meta.stringToEnum(Method, name).?;
    switch (which) {
        .slice => {
            const size = try listSize(self, source);
            const from = args[0].slot;
            const count = args[1].slot;
            const zero = try con(self, 0);
            const bad = self.newLabel();
            const ok = self.newLabel();
            try unless(self, .ge, from, zero, bad);
            try unless(self, .ge, count, zero, bad);
            try unless(self, .le, from, size, bad);
            try unless(self, .le, count, try sub(self, size, from), bad);
            try self.jump(ok);
            try self.label(bad);
            try self.halt(line, "outside the list");
            try self.label(ok);
            const out = try self.temp(t);
            try set(self, out.slot, try sliceBlock(self, source, from, count, t.elem.?));
            return out;
        },
        .join => {
            if (t.elem.?.tag != .text) return self.d.fail(line, "only a list of text can be joined, not `{s}`", .{t.name});
            const out = try self.temp(&types.text);
            try self.callLib(.join, &.{ source, args[0].slot }, out.slot);
            return out;
        },
        .has => {
            const found = try guessEntry(self, t, source, args[0].slot, true);
            const out = try self.temp(&types.truth);
            try set(self, out.slot, try test_(self, .ne, false, found, try con(self, 0)));
            return out;
        },
        .find => {
            // A copy of the value, if the key is there.
            const elem = t.entry.?.fields[1].type;
            // Copying a whole list here would be a copy nobody asked for.
            if (elem.deep) return self.d.fail(line, "`find` would copy a `{s}`; ask with `has`, then look at the item with `#`", .{elem.name});
            const out = try self.temp(try self.maybeType(elem, line));
            try self.zeroWords(out.slot, out.type.words);
            const found = try guessEntry(self, t, source, args[0].slot, false);
            const absent = self.newLabel();
            try self.jumpIfZero(found, absent);
            try self.setConst(out.slot, 1);
            var k: u32 = 0;
            while (k < elem.words) : (k += 1)
                try self.emit(.{ .op = .load, .dst = idx(out.slot + 1 + k), .a = idx(found), .imm = 1 + k });
            try self.counted(.retain, out.slot + 1, elem);
            try self.label(absent);
            return out;
        },
        .keys => {
            const out = try self.temp(try self.listType(t.key.?, line));
            try set(self, out.slot, try call(self, try keysHelper(self, t), &.{source}));
            return out;
        },
        else => unreachable,
    }
}

fn keysHelper(self: *Checker, t: *Type) Error!u32 {
    const push = try pushHelper(self, 1);
    const known = try helperIndex(self, try named(self, "keys", t));
    if (!known.missing) return known.index;
    var h: Helper = .{ .previous = undefined, .index = known.index, .key = "" };
    try open(self, &h, 1);
    const table: u32 = 1;
    const made = try con(self, 0);
    const address = try self.slots(1);
    try self.emit(.{ .op = .addr, .dst = idx(address), .a = idx(made), .imm2 = 1 });
    const end = self.newLabel();
    const top = self.newLabel();
    try self.jumpIfZero(table, end);
    const entries = try loadAt(self, table, 0);
    const len = try loadAt(self, entries, 0);
    const items = try itemsOf(self, entries);
    const i = try con(self, 0);
    const one = try con(self, 1);
    try self.label(top);
    try unless(self, .lt, i, len, end);
    const key = try loadAt(self, try at(self, items, i, t.entry.?.words), 0);
    if (t.key.?.tag == .text) try self.emit(.{ .op = .retain, .a = idx(key) });
    const room = try call(self, push, &.{address});
    try storeAt(self, room, 0, key);
    try set(self, i, try add(self, i, one));
    try self.jump(top);
    try self.label(end);
    try give(self, made);
    try close(self, &h);
    return known.index;
}

/// Whether the item at `a` comes before the one at `b`.
fn before(self: *Checker, a: u32, b: u32, kind: *Type) Error!u32 {
    const flag = try self.slots(1);
    if (kind.tag == .real) {
        try self.emit(.{ .op = .fcmp, .sub = @backingInt(ir.Cond.lt), .dst = idx(flag), .a = idx(a), .b = idx(b) });
    } else if (kind.tag == .text) {
        const order = try self.slots(1);
        try self.callLib(.text_compare, &.{ a, b }, order);
        try self.emit(.{ .op = .cmp, .sub = @backingInt(ir.Cond.lt), .sign = 1, .dst = idx(flag), .a = idx(order), .b = idx(try con(self, 0)) });
    } else {
        try self.emit(.{ .op = .cmp, .sub = @backingInt(ir.Cond.lt), .sign = @intFromBool(kind.signed), .dst = idx(flag), .a = idx(a), .b = idx(b) });
    }
    return flag;
}

/// Lists of numbers at least this long are sorted by their bits.
const radix_from = 128;

/// Lists of numbers at least this long are sorted with wide digits, which need
/// fewer passes; shorter ones with narrow digits, whose tables are smaller.
const wide_from = 4096;

/// The number changed so that comparing it without a sign puts numbers in order.
fn sortKey(self: *Checker, value: u32, kind: *Type) Error!u32 {
    const top_bit = try con(self, std.math.minInt(i64));
    if (kind.tag == .real) {
        // A negative real has every bit turned over, any other only its sign.
        // The shift brings down zeros, so `sign` is 1 or 0.
        const sign = try bitOp(self, .right, value, try con(self, 63));
        const all = try sub(self, try con(self, 0), sign);
        return bitOp(self, .xor, value, try bitOp(self, .or_, all, top_bit));
    }
    if (kind.signed) return bitOp(self, .xor, value, top_bit);
    return value;
}

/// The digit at `shift` of the sort key of `value`, under `mask`. The key of a signed
/// number has its top bit flipped, which `flip` does: that bit moved down to `shift`.
fn digit(self: *Checker, value: u32, shift: u32, flip: ?u32, mask: u32, kind: *Type) Error!u32 {
    if (kind.tag == .real) return bitOp(self, .and_, try bitOp(self, .right, try sortKey(self, value, kind), shift), mask);
    const moved = try bitOp(self, .right, value, shift);
    return bitOp(self, .and_, if (flip) |f| try bitOp(self, .xor, moved, f) else moved, mask);
}

/// radix sort(items, size): puts `size` numbers at `items` in order of their keys,
/// one digit at a time from the lowest. The numbers are copied into a buffer while
/// every digit that varies is counted, so each pass only moves them: a pass takes
/// them from one array and spreads them into the other in order of its digit. A
/// digit the same for every number is skipped. Digits are `digit_bits` wide.
fn radixSortHelper(self: *Checker, kind: *Type, comptime digit_bits: u32) Error!u32 {
    const digit_count = (64 + digit_bits - 1) / digit_bits;
    const helper_name = try std.fmt.allocPrint(self.arena, "radix sort {d}", .{digit_bits});
    const known = try helperIndex(self, try named(self, helper_name, kind));
    if (!known.missing) return known.index;
    var h: Helper = .{ .previous = undefined, .index = known.index, .key = "" };
    try open(self, &h, 2);
    const items: u32 = 1;
    const size: u32 = 2;
    const end = self.newLabel();
    const one = try con(self, 1);
    const mask = try con(self, (1 << digit_bits) - 1);
    const width = try con(self, digit_bits);
    const buckets = try con(self, 1 << digit_bits);
    const top = try con(self, 64);
    const sign_bit = try con(self, std.math.minInt(i64));

    // The bits that are set in some key and clear in another.
    const some = try con(self, 0);
    const every = try con(self, -1);
    const i = try con(self, 0);
    const look = self.newLabel();
    const looked = self.newLabel();
    try self.label(look);
    try unless(self, .lt, i, size, looked);
    const key = try sortKey(self, try loadAt(self, try at(self, items, i, 1), 0), kind);
    try set(self, some, try bitOp(self, .or_, some, key));
    try set(self, every, try bitOp(self, .and_, every, key));
    try set(self, i, try add(self, i, one));
    try self.jump(look);
    try self.label(looked);
    const varying = try bitOp(self, .xor, some, every);
    try self.jumpIfZero(varying, end);

    // One table of counts for each digit, and the digits that vary.
    const buffer = try newBlock(self, size);
    const tables = try newBlock(self, try con(self, digit_count * (1 << digit_bits)));
    var below: [digit_count]u32 = undefined;
    var used: [digit_count]u32 = undefined;
    var tab: [digit_count]u32 = undefined;
    for (0..digit_count) |k| {
        below[k] = try con(self, @intCast(digit_bits * k));
        used[k] = try bitOp(self, .and_, try bitOp(self, .right, varying, below[k]), mask);
        tab[k] = try offset(self, tables, @intCast((1 << digit_bits) * k));
    }

    // Copy each number into the buffer and count its digits that vary.
    const j = try con(self, 0);
    const copy = self.newLabel();
    const copied = self.newLabel();
    try self.label(copy);
    try unless(self, .lt, j, size, copied);
    const value = try loadAt(self, try at(self, items, j, 1), 0);
    try storeAt(self, try at(self, buffer, j, 1), 0, value);
    const whole_key = try sortKey(self, value, kind);
    for (0..digit_count) |k| {
        const skip = self.newLabel();
        try self.jumpIfZero(used[k], skip);
        const tally = try at(self, tab[k], try bitOp(self, .and_, try bitOp(self, .right, whole_key, below[k]), mask), 1);
        try storeAt(self, tally, 0, try add(self, try loadAt(self, tally, 0), one));
        try self.label(skip);
    }
    try set(self, j, try add(self, j, one));
    try self.jump(copy);
    try self.label(copied);

    // Each pass moves the numbers from `from` to `to`. The copy is the first `from`,
    // so an odd number of passes leaves them in the list.
    const from = try self.slots(1);
    const to = try self.slots(1);
    try set(self, from, buffer);
    try set(self, to, items);
    const table = try self.slots(1);
    try set(self, table, tables);
    const shift = try con(self, 0);
    const digits = self.newLabel();
    const digits_done = self.newLabel();
    const skip_digit = self.newLabel();
    try self.label(digits);
    try unless(self, .lt, shift, top, digits_done);
    try self.jumpIfZero(try bitOp(self, .and_, try bitOp(self, .right, varying, shift), mask), skip_digit);
    const flip: ?u32 = if (kind.tag != .real and kind.signed) try bitOp(self, .right, sign_bit, shift) else null;

    // Where each digit's numbers begin.
    const total = try con(self, 0);
    const b = try con(self, 0);
    const start = self.newLabel();
    const started = self.newLabel();
    try self.label(start);
    try unless(self, .lt, b, buckets, started);
    const cell = try at(self, table, b, 1);
    const held = try loadAt(self, cell, 0);
    try storeAt(self, cell, 0, total);
    try set(self, total, try add(self, total, held));
    try set(self, b, try add(self, b, one));
    try self.jump(start);
    try self.label(started);

    // Move each number to its place, keeping the order within a digit.
    const moved = try con(self, 0);
    const scatter = self.newLabel();
    const scattered = self.newLabel();
    try self.label(scatter);
    try unless(self, .lt, moved, size, scattered);
    const number = try loadAt(self, try at(self, from, moved, 1), 0);
    const e = try digit(self, number, shift, flip, mask, kind);
    const slot = try at(self, table, e, 1);
    const place = try loadAt(self, slot, 0);
    try storeAt(self, try at(self, to, place, 1), 0, number);
    try storeAt(self, slot, 0, try add(self, place, one));
    try set(self, moved, try add(self, moved, one));
    try self.jump(scatter);
    try self.label(scattered);
    const swap = try self.slots(1);
    try set(self, swap, from);
    try set(self, from, to);
    try set(self, to, swap);

    try self.label(skip_digit);
    try set(self, table, try offset(self, table, 1 << digit_bits));
    try set(self, shift, try add(self, shift, width));
    try self.jump(digits);
    try self.label(digits_done);

    const placed = self.newLabel();
    try jumpIf(self, try test_(self, .eq, false, from, items), placed);
    try moveUp(self, items, from, size);
    try self.label(placed);
    try free(self, tables);
    try free(self, buffer);
    try self.label(end);
    try close(self, &h);
    return known.index;
}

/// sort(block): a radix sort for long lists of numbers, which needs a buffer as
/// long as the list, and heapsort for anything else, which needs none.
fn sortHelper(self: *Checker, kind: *Type) Error!u32 {
    const known = try helperIndex(self, try named(self, "sort", kind));
    if (!known.missing) return known.index;
    var h: Helper = .{ .previous = undefined, .index = known.index, .key = "" };
    try open(self, &h, 1);
    const list: u32 = 1;
    const end = self.newLabel();
    try self.jumpIfZero(list, end);
    const items = try itemsOf(self, list);
    const zero = try con(self, 0);
    const one = try con(self, 1);
    const size = try loadAt(self, list, 0);
    if (kind.tag != .text) {
        const short = self.newLabel();
        const narrow = self.newLabel();
        try unless(self, .ge, size, try con(self, radix_from), short);
        try unless(self, .ge, size, try con(self, wide_from), narrow);
        _ = try call(self, try radixSortHelper(self, kind, 11), &.{ items, size });
        try self.jump(end);
        try self.label(narrow);
        _ = try call(self, try radixSortHelper(self, kind, 8), &.{ items, size });
        try self.jump(end);
        try self.label(short);
    }
    // First build the heap (start counts down), then take the largest each time.
    const start = try bitOp(self, .right, size, one);
    const outer = self.newLabel();
    const taking = self.newLabel();
    const sift = self.newLabel();
    try self.label(outer);
    const root = try con(self, 0);
    try unless(self, .gt, start, zero, taking);
    try set(self, start, try sub(self, start, one));
    try set(self, root, start);
    try self.jump(sift);
    try self.label(taking);
    try unless(self, .gt, size, one, end);
    try set(self, size, try sub(self, size, one));
    const top_item = try loadAt(self, items, 0);
    const last_pointer = try at(self, items, size, 1);
    const last_item = try loadAt(self, last_pointer, 0);
    try storeAt(self, items, 0, last_item);
    try storeAt(self, last_pointer, 0, top_item);
    try set(self, root, zero);

    try self.label(sift);
    const child = try add(self, try add(self, root, root), one);
    try unless(self, .lt, child, size, outer);
    const pick = self.newLabel();
    const right = try add(self, child, one);
    try unless(self, .lt, right, size, pick);
    const left_value = try loadAt(self, try at(self, items, child, 1), 0);
    const right_value = try loadAt(self, try at(self, items, right, 1), 0);
    try self.jumpIfZero(try before(self, left_value, right_value, kind), pick);
    try set(self, child, right);
    try self.label(pick);
    const root_pointer = try at(self, items, root, 1);
    const child_pointer = try at(self, items, child, 1);
    const root_value = try loadAt(self, root_pointer, 0);
    const child_value = try loadAt(self, child_pointer, 0);
    try self.jumpIfZero(try before(self, root_value, child_value, kind), outer);
    try storeAt(self, root_pointer, 0, child_value);
    try storeAt(self, child_pointer, 0, root_value);
    try set(self, root, child);
    try self.jump(sift);
    try self.label(end);
    try close(self, &h);
    return known.index;
}

/// `{a, b, c}`, or `{}` for an empty list or table.
pub fn literalList(self: *Checker, items: []const *ast.Expr, want: ?*Type, line: u32) Error!Value {
    if (want) |w| {
        if (w.tag == .table) {
            if (items.len != 0) return self.d.fail(line, "a table starts as `{{}}`; add to it with `put`", .{});
            const out = try self.temp(w);
            try self.setConst(out.slot, 0);
            return out;
        }
        if (w.tag != .list) return self.d.fail(line, "`{{...}}` makes a list, not `{s}`", .{w.name});
    }
    if (items.len == 0 and want == null)
        return self.d.fail(line, "say what this empty list holds, like `~ list of whole`", .{});

    var first: ?Value = null;
    if (want == null) first = try self.value(items[0], null, .own);
    const t = want orelse try self.listType(first.?.type, line);
    const elem = t.elem.?;
    const out = try self.temp(t);
    try self.setConst(out.slot, 0);
    if (items.len == 0) return out;
    const push = try pushHelper(self, elem.words);
    const address = try self.slots(1);
    try self.emit(.{ .op = .addr, .dst = idx(address), .a = idx(out.slot), .imm2 = 1 });
    for (items, 0..) |e, i| {
        const mark = self.f.temps.items.len;
        const v = if (i == 0 and first != null) first.? else try self.value(e, elem, .own);
        const made = try call(self, push, &.{address});
        try storeItem(self, made, v.slot, elem.words);
        if (elem.holds) try self.zeroWords(v.slot, elem.words);
        if (first == null or i != 0) try self.dropTemps(mark);
    }
    return out;
}

# The X- Language — Specification, draft 0.1

X- is a compiled, general-purpose language for servers, applications and GPU work.
Source files end in `.xminus`. The compiler in this folder builds part of the language; section 16
lists what works. Everything else here is still design.

## 1. Goals, and how each is met

| Goal | How the design gets there |
|---|---|
| Simple as Java | No pointers, no lifetime notation, no manual freeing, no headers. One way to do each thing. |
| Fast as Rust | Compiled ahead of time to native code, no garbage collector, values stored inline, generics specialised per type. |
| Safe as Ada | Range-limited number types, checked arithmetic and indexing, contracts, no null, no data races. |
| Vulkan | A built-in `gpu` library, GPU tasks written in X-, and `foreign` access to the raw API. |
| Backend and frontend | One language and one library set for network services and windowed apps. |

Speed is close to Rust on small programs, but not proven beyond them; section 16 has the times.

## 2. The shape of a program

```
use screen

task main
    screen.say["Hello from X-"]
/task
```

- One statement per line. A line continues while a bracket is open or when it ends with
  an operator.
- A block opens with a keyword and closes with `/` plus that keyword: `task` ... `/task`,
  `when` ... `/when`. Indentation is for people; the compiler ignores it.
- `\\` starts a comment that runs to the end of the line.
- Names are letters, digits and `_`, and cannot start with a digit. Case matters.
  Two names in one scope may not differ only by case. Kinds and values are told apart, so
  `account ~ Account` is fine, but a value may not reuse a task's or kind's exact name.

## 3. Values and names

A value flows from the left into a name on the right with `->`.

```
10 -> new limit              \\ fixed: can never change
0 -> flex total              \\ flexible: can change
total + limit -> total       \\ change an existing flexible name
0 -> flex small ~ whole8     \\ ~ states the kind of a value
```

- `new` and `flex` create a name. A bare `->` only changes an existing one, so a
  misspelled name is a compile error and never a silent new variable.
- Every name has a value from the moment it exists.
- A line at the top level, such as `10 -> new limit`, names a value fixed for the whole file.
  It must be written out as a number, a text without braces, `yes` or `no`.
- A name may not hide another name from an outer block.

## 4. Kinds (types)

| Kind | Meaning |
|---|---|
| `whole`, `whole8`, `whole16`, `whole32` | Signed integers; `whole` is 64-bit |
| `natural`, `natural8`, `natural16`, `natural32` | Unsigned integers |
| `real`, `real32` | 64-bit and 32-bit floating point |
| `truth` | `yes` or `no` |
| `text` | UTF-8 text |
| `list of K` | Growable sequence |
| `row[N] of K` | Fixed sequence of N items |
| `table of K to V` | Key and value lookup |
| `maybe K` | `some[value]` or `none` |

### Limited kinds

```
kind Percent = whole 0..100
kind Port    = natural16 1..65535
```

A value outside the limits cannot exist. The compiler rejects what it can prove wrong and
checks the rest where the value is converted: `Percent[n]`.

### Records and choices

```
record Point
    x ~ real
    y ~ real
/record

choice Shape
    circle[radius ~ real]
    box[width ~ real, height ~ real]
/choice

Point[x = 1.0, y = 2.0] -> new origin
Shape.circle[2.5] -> new dot
```

There is no inheritance. Shared behaviour is a `skill`:

```
skill Draws
    task draw[self]
/skill

record Dot has Draws
    at ~ Point

    task draw[self]
        screen.say["dot at {self.at.x}"]
    /task
/record
```

`thing.draw[]` and `draw[thing]` mean the same call.

### Generic tasks

```
task largest[items ~ list of T] gives maybe T with T that orders
    ...
/task
```

## 5. Expressions

- Arithmetic: `+ - * / mod`. Comparison: `is`, `is not`, `< > <= >=`.
- Logic: `and`, `or`, `not`. Only a `truth` can be tested.
- No silent conversion between kinds. Write the kind: `real[count] / 3.0`.
- Item access: `items#0`, counting from zero. Field access: `point.x`.
- List literal: `{1, 2, 3}`. Empty list: `{}`.
- Text holds values in braces: `"total is {total}"`. A text cannot sit inside the braces.
  Inside a text, `\n`, `\t`, `\"`, `\\`, `\{` and `\}` stand for those characters.
- `/` drops the fraction, rounding toward zero. `mod` takes the sign of the right side.
- A limited kind can be used where its base kind is wanted, and arithmetic on it gives the
  base kind. Two different limited kinds do not mix without converting one.

Overflow, division by zero and an out-of-range index stop the program with the file and
line (a **halt**). Nothing wraps or reads stray memory. Where wrapping is wanted, say so:
`a wrap+ b`.

## 6. Control flow

```
when score >= 90
    screen.say["great"]
orwhen score >= 50
    screen.say["fine"]
otherwise
    screen.say["again"]
/when

each i in 0 thru 9           \\ both ends included
/each

each i in 0 upto items.size  \\ upper end excluded
/each

each item in items
/each

during total < 100
    total + 7 -> total
/during

forever
    stop                     \\ leave the loop
    skip                     \\ next round
/forever

choose shape
    on circle[r]
        give 3.14159 * r * r
    on box[w, h]
        give w * h
/choose
```

`choose` must cover every case, or have `otherwise`.

## 7. Tasks

```
task area[shape ~ Shape] gives real
    need yes                 \\ must hold on entry
    promise result >= 0.0    \\ must hold on exit
    ...
/task
```

`give` returns a value, and a caller must use it. Inside `promise`, `result` names it.
`need` and `promise` are contracts (`need` may also sit mid-task): proven ones cost nothing, the
others are checked while running. A debug and a release build check the same things.

### How arguments are passed

| Written | The task may | The caller afterwards |
|---|---|---|
| `a ~ K` | read only | keeps the value |
| `change a ~ K` | read and modify | sees the changes |
| `take a ~ K` | own and consume | can no longer use the name |

The caller repeats the word, so effects are visible where they happen:
`deposit[change account, 50]`.

## 8. Ownership — safety without lifetime notation

1. Every value has exactly one owner and is freed when the owner's block ends.
2. Plain values (numbers, truths, small records of these) are copied by `->`.
3. Values that hold memory or a resource are not copied silently: write `copy x` or
   `move x`. A moved name cannot be used again. `give` and `fail` move a local value out.
4. A task cannot store a borrowed argument or give it back as a reference.
5. One value cannot be passed twice in a call if either use is `change` or `take`.

Because references are never stored, there is nothing to dangle. Linked structures use a
`pool`, which hands out `handle` values:

```
pool of Node -> flex nodes
nodes.add[Node[name = "root"]] -> new root      \\ handle of Node
nodes.find[root]                                \\ maybe Node: none once removed
```

Files, sockets, windows and GPU objects follow rule 1, so they close themselves.

## 9. Failure

A halt means a bug. An expected failure is part of a task's signature.

```
choice ReadError
    missing[path ~ text]
    denied[path ~ text]
/choice

task load[path ~ text] gives text else ReadError
    when not files.exists[path]
        fail ReadError.missing[copy path]
    /when
    check files.read[path] -> new body     \\ on failure, pass it to our caller
    give body
/task

attempt load["notes.txt"] -> new body
    screen.say[body]
failed why
    screen.say["could not load: {why}"]
/attempt
```

A failure that is neither `check`ed nor `attempt`ed is a compile error. A task that can
fail but returns nothing is written `task main else ReadError`.

A `maybe` is opened the same way:

```
attempt users.find[7] -> new user
    screen.say[user.name]
failed
    screen.say["no such user"]
/attempt
```

## 10. Doing things at once

```
together
    spawn fetch[first]  -> new a
    spawn fetch[second] -> new b
/together                      \\ waits for both
screen.say["{a} {b}"]
```

- `spawn` is allowed only inside `together`, so no work outlives its block.
- Spawned work may read outer values or `take` them. It cannot `change` them; lanes and
  `guarded` values are the only exceptions.
- To communicate, use a `lane of K`: `send x into jobs`, `receive jobs -> new job`.
  `receive` gives a `maybe`; it is `none` once the lane is closed and drained.
- To share changing data, declare it `guarded`:

```
guarded Tally[count = 0] -> new tally
hold tally as t
    t.count + 1 -> t.count
/hold
```

These rules make data races impossible to write. They do not prevent deadlock; a `hold`
inside another `hold` is a compile error to remove the most common cause.

## 11. Modules

One file is one module. `use web` imports it. Only names marked `public` are visible
outside.

## 12. The outside world

```
foreign "vulkan-1"
    task vkEnumerateInstanceVersion[out ~ address] gives whole32
/foreign

task version gives natural32
    0 -> flex found ~ natural32
    raw
        vkEnumerateInstanceVersion[address of found] -> new status
        need status is 0
    /raw
    give found
/task
```

`foreign` names a native library. Calling into it, and using `address`, is allowed only in
a `raw` block. The compiler cannot check `raw` code, so it lists every `raw` block in the
build report.

The compiler today takes `change value` where the example writes `address of found`, has no
`address` kind, and does not yet make the build report. A handle or pointer from a library
is held in a `whole`.

### X- inside another program

A file built with `--library` becomes a DLL. Its `public task`s are what other languages
call; `task main` is not needed.

```
public task add[a ~ whole, b ~ whole] gives whole
    give a + b
/task
```

## 13. The GPU

GPU work is written in X- and compiled to SPIR-V by the X- compiler.

```
gpu task double_all[change data ~ gpu list of real32] per i
    data#i * 2.0 -> data#i
/task

check gpu.open[] -> new device
device.upload[{1.0, 2.0, 3.0}] -> flex numbers
run double_all[change numbers] over numbers.size
check numbers.download[] -> new doubled
```

- Stages: `gpu task` (compute), `corner task` (vertex), `dot task` (pixel).
- GPU tasks use numbers, truths, records, rows and `gpu list`. No text, no allocation,
  no recursion.
- An out-of-range index on the GPU skips the access and reports a halt to the CPU.
- The `gpu` library owns every Vulkan object and orders the synchronisation, so buffers
  cannot be freed or read while the GPU is still using them.

## 14. Backend and frontend

| Library | For |
|---|---|
| `screen` | console input and output |
| `files` | the file system |
| `net`, `web` | sockets, HTTP servers and clients |
| `ui` | windows, input and widgets, drawn through Vulkan |
| `gpu` | compute and graphics |
| `clock`, `math` | time and mathematics |

Frontend in draft 0.1 means native desktop apps. Running inside a web browser needs a
second compiler output (WebAssembly and a browser graphics path) and is not designed yet.

## 15. Grammar

`[ ]` in quotes is literal; otherwise `( )` groups, `?` is optional, `*` repeats.

```
file      = use* item*
use       = "use" NAME
item      = "public"? (task | record | choice | skill | kind | foreign) | constant

task      = ("gpu" | "corner" | "dot")? "task" NAME params? result? generic? per?
            contract* statement* "/task"
params    = "[" (param ("," param)*)? "]"
param     = "self" | ("change" | "take")? NAME "~" type
result    = ("gives" type)? ("else" type)?
generic   = "with" NAME "that" NAME ("," NAME "that" NAME)*
per       = "per" NAME
contract  = ("need" | "promise") expr

record    = "record" NAME ("has" NAME ("," NAME)*)? field* task* "/record"
field     = NAME "~" type
choice    = "choice" NAME variant* "/choice"
variant   = NAME ("[" field ("," field)* "]")?
skill     = "skill" NAME signature* "/skill"
signature = "task" NAME params? result?
kind      = "kind" NAME "=" (type (expr ".." expr)? | "task" params result?)
constant  = expr "->" "new" NAME ("~" type)?
foreign   = "foreign" TEXT signature* "/foreign"

statement = bind | "need" expr | when | each | during | forever | choose | attempt | together
          | hold | raw | "give" expr? | "fail" expr | "stop" | "skip"
          | "send" expr "into" expr | "run" call "over" expr | call
bind      = ("check" | "spawn")? source ("->" ("new" | "flex")? target ("~" type)?)?
source    = expr | "receive" expr
when      = "when" expr statement* ("orwhen" expr statement*)*
            ("otherwise" statement*)? "/when"
each      = "each" NAME "in" expr (("thru" | "upto") expr)? statement* "/each"
during    = "during" expr statement* "/during"
forever   = "forever" statement* "/forever"
choose    = "choose" expr ("on" pattern statement*)* ("otherwise" statement*)? "/choose"
attempt   = "attempt" source ("->" ("new" | "flex") NAME)? statement*
            "failed" NAME? statement* "/attempt"
together  = "together" statement* "/together"
hold      = "hold" expr "as" NAME statement* "/hold"
raw       = "raw" statement* "/raw"

type      = NAME ("." NAME)?
          | "list" "of" type | "row" "[" NUMBER "]" "of" type
          | "table" "of" type "to" type | "maybe" type | "gpu" "list" "of" type
          | "lane" "of" type | "pool" "of" type | "guarded" type | "handle" "of" type

expr      = or
or        = and ("or" and)*
and       = not ("and" not)*
not       = "not"? compare
compare   = sum (("is" "not"? | "<" | ">" | "<=" | ">=") sum)?
sum       = term (("+" | "-" | "wrap+" | "wrap-") term)*
term      = unary (("*" | "/" | "mod" | "wrap*") unary)*
unary     = ("-" | "copy" | "move" | "address" "of")? postfix
postfix   = atom ("." NAME | "#" atom | "[" args? "]")*
call      = postfix                      \\ must end in "[" args? "]"
args      = arg ("," arg)*
arg       = (NAME "=" | "change" | "take")? expr
atom      = NAME | NUMBER | TEXT | "yes" | "no" | "none" | "(" expr ")"
          | "{" (expr ("," expr)*)? "}"
          | ("lane" | "pool") "of" type | "guarded" expr
target    = postfix
pattern   = NAME ("[" NAME ("," NAME)* "]")?
```

## 16. What the compiler builds today

Compiler 0.1 is written in Zig and C++. It writes x86-64 machine code and the `.exe` file
itself. It never turns X- into another language, and it uses no LLVM for X- programs.

**Builds:** `task` with `change` and `take` parameters, recursion, `need` and `promise`,
whole, natural and real kinds, `truth`, `text`, limited kinds, records, choices, rows,
`maybe`, lists and tables, fixed values at the top of a file, `when`,
`each` (`thru`, `upto`, `in`), `during`, `forever`, `stop`, `skip`, `choose`, `else` failures with
`check`, `attempt` and `fail`, `copy`, `move`, `public`, `foreign` and `raw`, several files,
tasks inside records, `skill`, generic tasks and tasks held as values.

**Several files.** `use stock` reads `stock.xminus` from the folder of the file being built.
Each file has its own names. Only what is marked `public` there can be named, always with
the file in front: `stock.total[x]`, `stock.Item[...]`, `item ~ stock.Item`. Files may not
use one another in a circle back to the file being built. A compile error or a halt names the
file it happened in. A program is at most 200 files.

**Tasks inside records.** They come after the fields, and take `self`, `change self` or
`take self` first. `dot.draw[]` and `draw[dot]` are the same call. The dotted form passes the
value the way `self` says; the plain form repeats the word, as any call does:
`grow[change ring]`. A record's task cannot share its name with a field or with a task in
the same file.

**Skills.** `skill Draws` lists tasks, each starting with `self`, without bodies.
`record Dot has Draws` must then contain each one, written the same way.

**Generic tasks.** `task largest[items ~ list of T] gives maybe T with T that orders` is
written once. Each call works out `T` from what it is given, and a copy of the task is
checked and built for that kind. A task is therefore checked only for the kinds it is used
with. `T` must be able to do what it says:

| `with T that` | `T` is |
|---|---|
| `orders` | a number or a text, so `<` and `>` work |
| `adds` | a number |
| `equals` | a number, `truth` or a text, so `is` works |
| `exists` | anything |
| a skill, such as `Draws` | a record that `has` it |

A number written by hand decides `T` only if no named value does. A host cannot call a
generic task.

**Tasks as values.** `kind Order = task[a ~ whole, b ~ whole] gives truth` names what a task
takes and gives. Naming a matching task where an `Order` is wanted gives a value that can be
stored, passed and called: `sort_by[change xs, falling]`, `before[a, b]`. The kinds, the
words `change` and `take`, the result and the failure must all match. A generic task, a
`foreign` task and a record's task cannot be held, and such a value cannot be compared,
printed or passed out of a DLL.

**Rows.** `row[8] of whole[0]` makes a row of eight items, each starting at 0. Items are
`r#0` to `r#7`, and `r.size` is 8. A fixed item number outside the row does not compile;
any other one is checked while running. An item number worked out by a task or a sum goes
in brackets: `r#(i + 1)`. A row holds at most 4096 values.

**Lists.** `list of K` grows as needed. Write one as `{1, 2, 3}`, or `{}` where the kind is
known: `{} -> flex names ~ list of text`. Items are `xs#0` up to `xs#(xs.size - 1)`.

| Written | Does |
|---|---|
| `xs.add[v]` | puts `v` at the end |
| `xs.insert[at, v]` | puts `v` before the item at `at`; `xs.size` means the end |
| `xs.remove[at]` | takes the item out and gives it |
| `xs.sort[]` | smallest first; lists of numbers or texts only |
| `xs.slice[from, count]` | a new list copied from part of this one |
| `words.join[between]` | one text made from a list of text |
| `text.split[t, by]` | the pieces of `t` between each `by`; an empty `by` gives each character |

**Tables.** `table of K to V` looks values up by a key, which is a number or a text. It
starts as `{}`.

| Written | Does |
|---|---|
| `v -> t#key`, `t.put[key, v]` | sets the value of `key`, adding the key if needed |
| `t#key` | the value; halts if the key is not there |
| `t.has[key]` | whether the key is there |
| `t.find[key]` | `maybe V`, a copy of the value; not for values that hold lists or tables |
| `t.remove[key]` | takes the key out; `yes` if it was there |
| `t.keys[]` | a new list of the keys, in no promised order |
| `t.size` | how many keys |

Table hashing is not seeded, so someone who chooses the keys can make a table slow. Keep
that in mind before using one for keys that arrive from strangers.

**Going through.** `each x in items` visits a row, a list, or the keys of a table. `x` is
looked at where it is and cannot be changed; to change items, loop over their numbers.

**A list or table has one owner.** `copy` copies everything inside, however deep, and
`move` hands it over. A record or choice that holds one follows the same rule. While
something is looking inside a list or table (a loop over it, an item passed to a task, a
name bound from inside it with `choose` or `attempt`), it cannot change: such a program
does not compile.

Records and choices may hold lists of themselves (`record Node` with `kids ~ list of Node`),
which is how trees are built. A whole list or table cannot be put in a text, nor cross into
a DLL or a `foreign` task.

**Libraries**, each named with `use` at the top of the file:

| Task | Does |
|---|---|
| `screen.say[text]` | writes a line |
| `screen.write[text]` | writes without ending the line |
| `screen.clear[]`, `screen.home[]` | clears the screen, or returns to its top left |
| `screen.key[]` | gives a waiting key press, or `""` if there is none |
| `clock.millis[]` | gives milliseconds since the computer started |
| `clock.wait[n]` | waits `n` milliseconds |

| `screen.read[]` | waits for a typed line: `maybe text`, `none` once input has finished |
| `program.arg_count[]`, `program.arg[i]` | how many arguments the program was given, and each as `maybe text` |
| `program.exit[code]` | ends the program with a code from 0 to 255 |
| `math.abs`, `math.min`, `math.max` | work on signed and real numbers (`min`, `max` on any number) |
| `math.sqrt`, `pow`, `floor`, `ceil`, `round`, `sin`, `cos`, `tan`, `atan2`, `log`, `exp`, `pi` | real numbers; `round` takes halves away from zero |
| `math.random[low, high]`, `math.seed[n]` | a whole number from `low` to `high`, both included; not for secrets |
| `bits.and`, `or`, `xor`, `not`, `left`, `right` | the bits of whole and natural numbers |

**Text** needs no `use`. Sizes and places count characters, not bytes.

| Written | Gives |
|---|---|
| `t.size`, `t#i` | how many characters, and the one at `i` as a text |
| `text.slice[t, from, count]` | part of `t` |
| `text.find[t, part]` | `maybe whole`: where `part` first starts |
| `text.upper[t]`, `text.lower[t]` | changes the letters `a` to `z` only |
| `text.whole[t]`, `text.real[t]` | `maybe whole`, `maybe real`: the number `t` spells, or `none` |
| `text.code[t]`, `text.letter[n]` | a character's number, and the character with a number |
| `<`, `>`, `<=`, `>=` | order by character numbers |

`t#i` and `text.slice` halt outside the text.

**Real numbers** are never infinite or "not a number": a result that would be, and division
by zero, halts. Whole and real do not mix without `real[n]` or `whole[x]`; `whole[x]` drops
the fraction and halts if the result does not fit. A real prints with as few digits as give
the same number back, always with a `.` or an `e` (numbers below about 2.2e-308 may show
more digits than needed).

**`maybe K`** is `some[value]` or `none`. Get the value with `attempt` (its `failed` has no
reason to name) or `choose` (`on some[x]`, `on none`), or ask `m is none`.

A shift by less than 0 or by at least the number's width halts, as does `math.random` when
`high` is below `low`.

A key is `a` to `z`, `0` to `9`, `up`, `down`, `left`, `right`, `space`, `enter` or
`escape`. When input comes from a file or pipe, each `screen.key[]` reads one character of
it, and gives `escape` once it has run out.

**Libraries made with `--library`.** Calls use the standard Windows x64 C convention.

| In X- | For the host | Allowed as |
|---|---|---|
| `whole`, `natural` and their sized forms, limited kinds | the integer of that width (`int64_t` for `whole`) | value, result |
| `truth` | a one-byte bool | value, result |
| `real`, `real32` | `double`, `float` | value, result |
| `text` | a pointer to UTF-8 ending in a zero byte | value, result |
| `change` on a record or row of `whole` and `natural` | a pointer to 64-bit integers, in order | value |

- A limited value out of range, a broken `need`, or any other halt does not end the host.
  The call returns 0, `xm_error()` gives the message, and everything the call allocated is
  freed. A `change` value may be left partly updated.
- `xm_error()` returns null when the last call succeeded.
- A returned text stays valid until the next call into the library. Do not free it.
- Calls from several threads are safe and run one at a time. `xm_error` and a returned text
  belong to the last call by any thread, so a threaded host that reads them holds its own
  lock around the call and the read.
- `xm_live()` gives the number of texts still held, for tests.
- A public task takes at most 64 values and cannot use `else` or `take`.
- A real that is infinite or "not a number" is refused like any other broken rule.
- A library cannot use `program`.

**Calling other libraries.** `foreign "name"` lists tasks in `name.dll`, called only inside
`raw`. They may read numbers, `truth` and `text`, use `change` on a number or on a record or
row of `whole` and `natural`, and give back a number, `truth` or `text`. A given-back text
is copied and the library's own memory is not freed. A wrong declaration can crash the
program: the compiler cannot check it. A missing function stops the program as it starts.

**Not yet:** files and networking, dates, doing things at once, `address`, GPU tasks, and
other libraries. The compiler says so when a program uses one.

**Differences from the design:** every contract and limit is checked while running, except
those made only of fixed numbers. Text is reference counted underneath, which the program
cannot observe.

**Optimiser.** Constants are folded into the instructions that use them, extra copies are
removed, a comparison and its branch become one step, the busiest values are kept in
registers, and division by a fixed number is done with multiplication. It never removes a
safety check. `--no-optimize` turns it off.

**Speed and memory.** The programs in `bench/` are timed against the same programs written
in Rust, C++, Zig and Blood (`bench/compare.ps1`, with the rival versions in `bench/rivals/`).
Each column is total run time, best of seven, including process start. Every build keeps its
checks on (overflow, index and non-finite real), and every build must print the same result.
Timed on 29 December 2026 on an Intel Core 7 350 with Rust 1.101.0, Zig 0.17.0, clang 23.1.5
and Blood 0.0.26. Timings on this machine move by about ten percent between runs, so read the
table for the order of the results, not the last digit.

| Program | Work | X- | Rust | C++ | Zig | Blood |
|---|---|---:|---:|---:|---:|---:|
| `fib` | recursive calls | 26.6 ms | 37.3 ms | 35.5 ms | 35.5 ms | 36.3 ms |
| `loop` | 400 million checked additions | 149.7 ms | 242.3 ms | 251.2 ms | 267.8 ms | 244.4 ms |
| `collatz` | branches and halving | 562.6 ms | 554.5 ms | 549.4 ms | 554.4 ms | 557.0 ms |
| `records` | 30 million calls changing a record | 90.4 ms | 90.5 ms | 97.5 ms | 95.3 ms | 95.5 ms |
| `texts` | a million short-lived texts | 14.2 ms | 71.9 ms | 16.6 ms | 83.5 ms | 19.8 ms |
| `reals` | 26 million steps of decimal arithmetic | 65.2 ms | 67.0 ms | 68.6 ms | 66.9 ms | 71.5 ms |
| `lists` | a million items grown, read 40 million times, sorted | 47.4 ms | 51.7 ms | 101.2 ms | 126.1 ms | 100.5 ms |
| `tables` | 500,000 keys added, 5 million lookups and reads | 27.2 ms | 192.0 ms | 256.2 ms | 114.5 ms | 40.9 ms |

Peak working set, in MB: X- 3.1 on the first six programs, 19.3 for `lists` and 14.7 for
`tables`; Rust 4.1, 12.7 and 30.4; C++ 3.7, 15.7 and 34.4; Zig 4.1, 19.4 and 30.1; Blood 4.1,
19.9 and 21.2. About 3.1 MB is what an empty program takes on the test machine.

X- is the fastest of the five on seven of the eight programs. The exception is `collatz`, where
C++ is about 2 percent ahead of X-, and all four compilers are within a few percent of each
other. Its loop is limited by the unpredictable branch on each step's parity and by the chain
of dependent steps, so a version with the branch removed did not help in a measurement. `records`
ties Rust (90.4 and 90.5 ms), and `reals` is within about 3 percent of every rival; in an earlier
run Zig was 1 percent ahead there. The `lists` win costs memory: its sort uses a second buffer,
so X- peaks at 19.3 MB where Rust peaks at 12.7 MB. The `tables` result is not a like-for-like
win: Rust's standard table uses a seeded hash that resists chosen keys, and X-'s simpler one
does not.
The Rust, C++ and Zig `reals` programs check every real result as X- does; before that they
checked only the stored ones, which made them look faster than they were.

The gaps have known causes. A call passes its values and its result through memory. Every
element access checks that the list exists and that the index is in range. Signed division by
a constant takes a longer sequence unless the compiler can see that the number is never below
zero. It can for a name whose every value is zero or more: a counter from zero, a sum or
product of such numbers, or such a number divided by a positive one.

How it gets there: short texts that are given back are kept and reused; a list of numbers
is sorted where it is, a byte at a time, and short runs are put in order by insertion; a
table's index takes four bytes a bucket; loops start on 16-byte boundaries; a sum of decimals
is checked for an infinite result once, at the step where any earlier one would still show;
a number that is never below zero divides and takes remainders without the sign correction;
a loop counter that stops before a number divides by a constant with a shorter multiplication
that is exact for every counter value below the end; a loop from zero up to a list's size reads its items without a range check while the body
leaves the list alone; an index read or written straight away is one instruction; and wrapping
arithmetic is done in place. Short tasks are copied into the places that call them, a task
that calls itself two levels deep, and only the variables that are not in registers take room
on the stack. `--no-optimize` does none of this.

These programs cannot show how X- does on large arrays, where Rust can process several
items per instruction. A task with more than 8192 values is left unoptimised.

## 17. Still to decide

1. Whether a browser frontend is required, or native apps are enough.
2. Packages: how third-party code is named, fetched and verified.
3. Calling X- from other programs.
4. Whether contracts should be provable ahead of time across a whole program, as a
   stricter optional mode.

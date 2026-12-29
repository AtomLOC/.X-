# X-

A small compiled language that aims to be simple, fast and safe. The design is in
[SPEC.md](SPEC.md). The compiler is version 0.1 and builds part of it (SPEC section 16).

```
use screen

task main
    screen.say["Hello from X-"]
/task
```

It has whole and decimal numbers, text, records, choices, rows, `maybe`, typed input,
program arguments, lists, tables, `math`, `bits` and `text` tools, several files, tasks inside
records, skills, generic tasks and tasks passed as values.

## Use

Needs Zig 0.17.0 and Windows on x86-64.

```powershell
zig build --release=safe
```

```powershell
./zig-out/bin/xminus.exe build examples/safety.xminus
```

```powershell
./examples/safety.exe
```

`xminus check file.xminus` checks without building. `-o name.exe` picks the output name.
`--check-leaks` makes the built program fail if any memory is left over. `--no-optimize` turns
the optimiser off; a program must behave the same either way.

A program that breaks a safety rule while running stops with exit code 70 and a line such
as `halt: sums.xminus:9: number overflow`. An unhandled failure from `main` exits with 1.

## X- as an app's second language

```powershell
./zig-out/bin/xminus.exe build tests/library/shapes.xminus --library
```

That makes `shapes.dll`. Any language that can load a Windows DLL can call its
`public task`s. A rule broken inside the library returns to the host with a message from
`xm_error()` instead of ending the app. SPEC section 16 has the types and the rules.

## X- as an app's main language

```
foreign "kernel32"
    task GetTickCount64 gives natural
/foreign

task main
    raw
        GetTickCount64[] -> new ticks
    /raw
/task
```

X- calls other libraries, including X- DLLs, this way.

## Snake

```powershell
./zig-out/bin/xminus.exe build games/snake.xminus
```

```powershell
./games/snake.exe
```

Steer with the arrow keys or WASD. Q or Escape quits, R starts again after a crash.

## Tests

```powershell
zig build test
```

Each program in `tests/` states what it expects in its first comment lines, and is built
both with and without the optimiser.

## Layout

| Path | Contents |
|---|---|
| `compiler/lexer.zig`, `parser.zig`, `ast.zig` | source text to syntax tree |
| `compiler/check.zig`, `check/`, `types.zig` | safety rules, ownership, lowering to instructions |
| `compiler/ir.zig`, `backend/xir.h` | the instructions passed from Zig to C++ |
| `compiler/inline.zig` | copying short tasks into their callers |
| `compiler/optimize.zig` | folding, copy removal, register allocation |
| `compiler/backend/emit.cpp`, `runtime_library.hpp` | x86-64 machine code and the small runtime |
| `compiler/backend/pe.cpp` | the Windows `.exe` or `.dll` file |
| `examples/` | `hello`, `safety`, `marks`, `words` and `inventory` (with `stock`) build today; the other three need features not built yet |
| `bench/` | the programs timed in SPEC section 16; `compare.ps1` times them against `rivals/`, the same programs in Rust, C++, Zig and Blood |
| `games/` | `snake.xminus`, a game written in X- |

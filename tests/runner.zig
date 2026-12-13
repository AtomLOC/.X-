//! Runs every `.xminus` file in the given folders against the expectations in its
//! first comment lines:
//!
//!   \\ > text      a line the program must print
//!   \\ ! text      text that must appear in the error output
//!   \\ exit N      the program's exit code, when not 0
//!   \\ < text      a line the program is given as input
//!
//! Files in a folder named `reject` must fail to compile with the `!` message.

const std = @import("std");

const Expect = struct {
    out: []const u8,
    in: []const u8,
    err: []const u8,
    code: u8,
};

fn expectations(arena: std.mem.Allocator, source: []const u8) !Expect {
    var out: std.ArrayList(u8) = .empty;
    var in: std.ArrayList(u8) = .empty;
    var err: []const u8 = "";
    var code: u8 = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line, "\\\\")) break;
        const rest = std.mem.trimStart(u8, line[2..], " ");
        if (std.mem.startsWith(u8, rest, "<")) {
            // `< ` with nothing after it is an empty line.
            try in.appendSlice(arena, std.mem.trimStart(u8, rest[1..], " "));
            try in.append(arena, '\n');
        } else if (std.mem.startsWith(u8, rest, "> ")) {
            try out.appendSlice(arena, rest[2..]);
            try out.append(arena, '\n');
        } else if (std.mem.startsWith(u8, rest, "! ")) {
            err = rest[2..];
        } else if (std.mem.startsWith(u8, rest, "exit ")) {
            code = try std.fmt.parseInt(u8, rest[5..], 10);
        }
    }
    return .{ .out = out.items, .in = in.items, .err = err, .code = code };
}

fn exitCode(term: std.process.Child.Term) ?u8 {
    return switch (term) {
        .exited => |c| @truncate(c),
        else => null,
    };
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) return 2;
    const compiler = args[1];
    const cwd = std.Io.Dir.cwd();
    const work = ".zig-cache/xminus-tests";
    try cwd.createDirPath(io, work);

    var passed: u32 = 0;
    var failed: u32 = 0;
    // Each program is built both ways: the optimiser must not change what it does.
    for ([_][]const u8{ "--check-leaks", "--no-optimize" }) |mode| {
        // Libraries first, so that the programs calling them find them beside themselves.
        for ([_]bool{ true, false }) |libraries| {
            for (args[2..]) |folder| {
                var dir = try cwd.openDir(io, folder, .{ .iterate = true });
                defer dir.close(io);
                var walker = try dir.walk(arena);
                defer walker.deinit();
                while (try walker.next(io)) |entry| {
                    if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".xminus")) continue;
                    // A `part_` file is only there for another test to `use`.
                    if (std.mem.startsWith(u8, entry.basename, "part_")) continue;
                    const library = std.mem.startsWith(u8, entry.path, "library");
                    if (library != libraries) continue;
                    const path = try std.fs.path.join(arena, &.{ folder, entry.path });
                    const source = try cwd.readFileAlloc(io, path, arena, .limited(1 << 20));
                    const want = try expectations(arena, source);
                    const rejects = std.mem.startsWith(u8, entry.path, "reject") or std.mem.startsWith(u8, entry.basename, "reject_");
                    // An example with no expectations is not a test yet.
                    if (!library and !rejects and want.out.len == 0 and want.err.len == 0 and want.code == 0) continue;

                    const stem = entry.basename[0 .. entry.basename.len - ".xminus".len];
                    const output = try std.fmt.allocPrint(arena, "{s}/{s}.{s}", .{ work, stem, if (library) "dll" else "exe" });
                    var command: std.ArrayList([]const u8) = .empty;
                    try command.appendSlice(arena, &.{ compiler, "build", path, "-o", output, "--check-leaks", mode });
                    if (library) try command.append(arena, "--library");
                    const built = try std.process.run(arena, io, .{ .argv = command.items });

                    const problem: ?[]const u8 = problem: {
                        if (rejects) {
                            if (want.err.len == 0) break :problem "it states no expected error";
                            if (exitCode(built.term) != 1) break :problem "it was not rejected";
                            if (std.mem.find(u8, built.stderr, want.err) == null) break :problem built.stderr;
                            break :problem null;
                        }
                        if (exitCode(built.term) != 0) break :problem built.stderr;
                        if (library) break :problem null;
                        // Input is given through the shell's `<`, which wants backslashes.
                        var start: []const []const u8 = &.{output};
                        if (want.in.len != 0) {
                            const given = try std.fmt.allocPrint(arena, "{s}/{s}.in", .{ work, stem });
                            try cwd.writeFile(io, .{ .sub_path = given, .data = want.in });
                            start = try arena.dupe([]const u8, &.{
                                "cmd", "/d", "/c", try std.mem.replaceOwned(u8, arena, output, "/", "\\"),
                                "<",   try std.mem.replaceOwned(u8, arena, given, "/", "\\"),
                            });
                        }
                        const ran = try std.process.run(arena, io, .{ .argv = start });
                        const out = try std.mem.replaceOwned(u8, arena, ran.stdout, "\r\n", "\n");
                        if (!std.mem.eql(u8, out, want.out)) break :problem try std.fmt.allocPrint(arena, "printed:\n{s}expected:\n{s}", .{ out, want.out });
                        if (exitCode(ran.term) != want.code) break :problem try std.fmt.allocPrint(arena, "exit code {?d}, expected {d}: {s}", .{ exitCode(ran.term), want.code, ran.stderr });
                        if (std.mem.find(u8, ran.stderr, want.err) == null) break :problem ran.stderr;
                        if (want.code == 0 and ran.stderr.len != 0) break :problem ran.stderr;
                        break :problem null;
                    };
                    if (problem) |why| {
                        failed += 1;
                        std.debug.print("FAIL {s} {s}\n{s}\n", .{ path, mode, why });
                    } else passed += 1;
                }
            }
        }
    }
    std.debug.print("{d} passed, {d} failed\n", .{ passed, failed });
    return if (failed == 0 and passed != 0) 0 else 1;
}

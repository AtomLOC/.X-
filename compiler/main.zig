//! `xminus build file.xminus` turns X- straight into a Windows program.
//! No other programming language is produced on the way.

const std = @import("std");
const diag = @import("diag.zig");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const check = @import("check.zig");
const ir = @import("ir.zig");

extern fn x_emit_exe(program: *const ir.Program, out: *[*]u8, out_len: *usize) c_int;
extern fn x_free(image: [*]u8) void;

const max_source = 8 * 1024 * 1024;

const usage =
    \\usage: xminus build <file.xminus> [-o <file.exe>] [--library] [--check-leaks] [--no-optimize]
    \\       xminus check <file.xminus> [--library]
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var command: ?[]const u8 = null;
    var input: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var check_leaks = false;
    var optimise = true;
    var library = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-o") and i + 1 < args.len) {
            i += 1;
            output = args[i];
        } else if (std.mem.eql(u8, arg, "--library")) {
            library = true;
        } else if (std.mem.eql(u8, arg, "--no-optimize")) {
            optimise = false;
        } else if (std.mem.eql(u8, arg, "--check-leaks")) {
            check_leaks = true;
        } else if (command == null) {
            command = arg;
        } else if (input == null) {
            input = arg;
        } else {
            std.debug.print(usage, .{});
            return 2;
        }
    }
    const verb = command orelse "";
    const building = std.mem.eql(u8, verb, "build");
    if (input == null or !(building or std.mem.eql(u8, verb, "check"))) {
        std.debug.print(usage, .{});
        return 2;
    }
    const path = input.?;
    if (!std.mem.endsWith(u8, path, ".xminus")) {
        std.debug.print("error: X- source files end in .xminus\n", .{});
        return 2;
    }

    const cwd = std.Io.Dir.cwd();
    var source: []const u8 = cwd.readFileAlloc(io, path, arena, .limited(max_source)) catch |err| {
        std.debug.print("error: cannot read {s}: {s}\n", .{ path, @errorName(err) });
        return 1;
    };
    if (std.mem.startsWith(u8, source, "\xEF\xBB\xBF")) source = source[3..];

    const file_name = std.fs.path.basename(path);
    var d: diag.Diag = .{ .arena = arena };
    const program = compile(arena, &d, source, file_name, check_leaks, optimise, library) catch |err| switch (err) {
        error.Compile => {
            if (d.line == 0)
                std.debug.print("{s}: error: {s}\n", .{ path, d.message })
            else
                std.debug.print("{s}:{d}: error: {s}\n", .{ path, d.line, d.message });
            return 1;
        },
        error.OutOfMemory => return err,
    };
    if (!building) return 0;

    var image: [*]u8 = undefined;
    var len: usize = 0;
    const status = x_emit_exe(&program, &image, &len);
    if (status != 0) {
        std.debug.print("error: the program could not be turned into machine code (backend status {d})\n", .{status});
        return 1;
    }
    defer x_free(image);

    const out_path = output orelse try std.fmt.allocPrint(arena, "{s}.{s}", .{ path[0 .. path.len - ".xminus".len], if (library) "dll" else "exe" });
    cwd.writeFile(io, .{ .sub_path = out_path, .data = image[0..len] }) catch |err| {
        std.debug.print("error: cannot write {s}: {s}\n", .{ out_path, @errorName(err) });
        return 1;
    };
    return 0;
}

fn compile(arena: std.mem.Allocator, d: *diag.Diag, source: []const u8, file_name: []const u8, check_leaks: bool, optimise: bool, library: bool) diag.Error!ir.Program {
    const tokens = try lexer.lex(arena, d, source, 1);
    var p: parser.Parser = .{ .arena = arena, .d = d, .tokens = tokens };
    const tree = try p.program();
    var checker: check.Checker = .{ .arena = arena, .d = d, .optimise = optimise, .library = library };
    return checker.run(tree, file_name, check_leaks);
}

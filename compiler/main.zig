//! `xminus build file.xminus` turns X- straight into a Windows program.
//! No other programming language is produced on the way.

const std = @import("std");
const diag = @import("diag.zig");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const check = @import("check.zig");
const ast = @import("ast.zig");
const ir = @import("ir.zig");

extern fn x_emit_exe(program: *const ir.Program, out: *[*]u8, out_len: *usize) c_int;
extern fn x_free(image: [*]u8) void;

const max_source = 8 * 1024 * 1024;
const max_files = 200;
const libraries = [_][]const u8{ "screen", "clock", "math", "bits", "program", "text" };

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
    var d: diag.Diag = .{ .arena = arena };
    var sources: Sources = .{ .arena = arena, .io = io, .d = &d, .folder = std.fs.path.dirname(path) orelse "." };
    const program = compile(&sources, path, check_leaks, optimise, library) catch |err| switch (err) {
        error.Compile => {
            const file = diag.fileOf(d.line);
            const where = if (file < sources.paths.items.len) sources.paths.items[file] else path;
            if (diag.lineOf(d.line) == 0)
                std.debug.print("{s}: error: {s}\n", .{ where, d.message })
            else
                std.debug.print("{s}:{d}: error: {s}\n", .{ where, diag.lineOf(d.line), d.message });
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

/// The file being built and every file it uses, each read once.
const Sources = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    d: *diag.Diag,
    folder: []const u8,
    /// Indexed by the number a line carries.
    paths: std.ArrayList([]const u8) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    /// The files others use come before them.
    trees: std.ArrayList(ast.Program) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    fn load(self: *Sources, path: []const u8, module: []const u8, asked_on: u32) diag.Error!void {
        if (self.paths.items.len >= max_files) return self.d.fail(asked_on, "a program is at most {d} files", .{max_files});
        var source: []const u8 = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.arena, .limited(max_source)) catch |err| {
            if (module.len != 0 and err == error.FileNotFound)
                return self.d.fail(asked_on, "there is no library called `{s}` and no file `{s}.xminus` here", .{ module, module });
            return self.d.fail(asked_on, "cannot read {s}: {s}", .{ path, @errorName(err) });
        };
        if (std.mem.startsWith(u8, source, "\xEF\xBB\xBF")) source = source[3..];
        const id: u32 = @intCast(self.paths.items.len);
        try self.paths.append(self.arena, path);
        try self.names.append(self.arena, std.fs.path.basename(path));

        const tokens = try lexer.lex(self.arena, self.d, source, (id << diag.file_shift) + 1);
        var p: parser.Parser = .{ .arena = self.arena, .d = self.d, .tokens = tokens };
        var tree = try p.program();
        tree.module = module;

        for (tree.uses) |u| {
            const builtin = for (libraries) |known| {
                if (std.mem.eql(u8, u.name, known)) break true;
            } else false;
            if (builtin or self.seen.contains(u.name)) continue;
            if (std.mem.eql(u8, u.name, std.fs.path.stem(self.paths.items[0])))
                return self.d.fail(u.line, "the file being built cannot be used by another", .{});
            try self.seen.put(self.arena, u.name, {});
            const next = try std.fmt.allocPrint(self.arena, "{s}/{s}.xminus", .{ self.folder, u.name });
            try self.load(next, u.name, u.line);
        }
        try self.trees.append(self.arena, tree);
    }
};

fn compile(sources: *Sources, path: []const u8, check_leaks: bool, optimise: bool, library: bool) diag.Error!ir.Program {
    try sources.load(path, "", 0);
    var checker: check.Checker = .{ .arena = sources.arena, .d = sources.d, .optimise = optimise, .library = library };
    return checker.run(sources.trees.items, sources.names.items, check_leaks);
}

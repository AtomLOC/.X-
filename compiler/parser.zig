//! Tokens to syntax tree, by recursive descent with one token of lookahead.

const std = @import("std");
const diag = @import("diag.zig");
const lexer = @import("lexer.zig");
const ast = @import("ast.zig");

const Error = diag.Error;
const Tag = lexer.Tag;
const Token = lexer.Token;

/// Limit on nesting, so hostile source cannot exhaust the compiler's stack.
const max_depth = 200;

pub const Parser = struct {
    arena: std.mem.Allocator,
    d: *diag.Diag,
    tokens: []const Token,
    pos: usize = 0,
    depth: u32 = 0,

    fn peek(self: *Parser) Token {
        return self.tokens[self.pos];
    }

    fn peekAt(self: *Parser, n: usize) Token {
        return self.tokens[@min(self.pos + n, self.tokens.len - 1)];
    }

    fn advance(self: *Parser) Token {
        const t = self.tokens[self.pos];
        if (t.tag != .eof) self.pos += 1;
        return t;
    }

    fn accept(self: *Parser, tag: Tag) bool {
        if (self.peek().tag != tag) return false;
        _ = self.advance();
        return true;
    }

    fn expect(self: *Parser, tag: Tag, what: []const u8) Error!Token {
        const t = self.peek();
        if (t.tag != tag) return self.d.fail(t.line, "expected {s}{s}", .{ what, try self.found(t) });
        return self.advance();
    }

    fn found(self: *Parser, t: Token) Error![]const u8 {
        return switch (t.tag) {
            .newline => ", but the line ends here",
            .eof => ", but the file ends here",
            .close => try std.fmt.allocPrint(self.arena, ", found `/{s}`", .{t.lexeme}),
            .text => ", found a text",
            else => try std.fmt.allocPrint(self.arena, ", found `{s}`", .{t.lexeme}),
        };
    }

    fn endLine(self: *Parser) Error!void {
        if (self.peek().tag == .eof) return;
        _ = try self.expect(.newline, "the end of the line");
    }

    fn name(self: *Parser, what: []const u8) Error![]const u8 {
        return (try self.expect(.name, what)).lexeme;
    }

    fn isWord(self: *Parser, word: []const u8) bool {
        const t = self.peek();
        return t.tag == .name and std.mem.eql(u8, t.lexeme, word);
    }

    fn create(self: *Parser, line: u32, data: @FieldType(ast.Expr, "data")) Error!*ast.Expr {
        const e = try self.arena.create(ast.Expr);
        e.* = .{ .line = line, .data = data };
        const below: u32 = switch (e.data) {
            .number, .real, .none, .truth, .name => 0,
            .list => |items| blk: {
                var tallest: u32 = 0;
                for (items) |item| tallest = @max(tallest, item.height);
                break :blk tallest;
            },
            .text => |parts| blk: {
                var most: u32 = 0;
                for (parts) |part| switch (part) {
                    .value => |v| most = @max(most, v.height),
                    .bytes => {},
                };
                break :blk most;
            },
            .field => |f| f.base.height,
            .index => |x| @max(x.base.height, x.at.height),
            .fill => |x| x.value.height,
            .call => |c| blk: {
                var most: u32 = c.target.height;
                for (c.args) |a| most = @max(most, a.value.height);
                break :blk most;
            },
            .unary => |u| u.value.height,
            .binary => |b| @max(b.left.height, b.right.height),
        };
        e.height = below + 1;
        if (e.height > max_depth * 2) return self.d.fail(line, "this expression is too long; split it up", .{});
        return e;
    }

    fn enter(self: *Parser) Error!void {
        self.depth += 1;
        if (self.depth > max_depth) return self.d.fail(self.peek().line, "this is nested too deeply", .{});
    }

    fn closeBlock(self: *Parser, word: []const u8, opened: u32) Error!void {
        const t = self.peek();
        if (t.tag != .close or !std.mem.eql(u8, t.lexeme, word))
            return self.d.fail(t.line, "expected `/{s}` to close the block opened on line {d}{s}", .{ word, diag.lineOf(opened), try self.found(t) });
        _ = self.advance();
        try self.endLine();
    }

    pub fn program(self: *Parser) Error!ast.Program {
        var uses: std.ArrayList(ast.Use) = .empty;
        var tasks: std.ArrayList(ast.Task) = .empty;
        var records: std.ArrayList(ast.Record) = .empty;
        var skills: std.ArrayList(ast.Skill) = .empty;
        var choices: std.ArrayList(ast.Choice) = .empty;
        var kinds: std.ArrayList(ast.Kind) = .empty;
        var foreign: std.ArrayList(ast.Foreign) = .empty;
        var consts: std.ArrayList(ast.Const) = .empty;

        while (true) {
            while (self.accept(.newline)) {}
            const public = self.accept(.kw_public);
            const t = self.peek();
            switch (t.tag) {
                .eof => break,
                .kw_use => {
                    _ = self.advance();
                    const module = try self.name("a module name");
                    try uses.append(self.arena, .{ .name = module, .line = t.line });
                    try self.endLine();
                },
                .kw_task => {
                    var node = try self.task(null);
                    node.public = public;
                    try tasks.append(self.arena, node);
                },
                .kw_foreign => try self.foreignBlock(&foreign),
                .kw_record => {
                    var node = try self.record();
                    node.public = public;
                    try records.append(self.arena, node);
                },
                .kw_choice => {
                    var node = try self.choice();
                    node.public = public;
                    try choices.append(self.arena, node);
                },
                .kw_kind => {
                    var node = try self.kind();
                    node.public = public;
                    try kinds.append(self.arena, node);
                },
                .kw_skill => {
                    var node = try self.skill();
                    node.public = public;
                    try skills.append(self.arena, node);
                },
                .number, .real_number, .text, .kw_yes, .kw_no, .minus, .lparen => {
                    var node = try self.constantLine();
                    node.public = public;
                    try consts.append(self.arena, node);
                },
                else => {
                    if (self.isWord("gpu") or self.isWord("corner") or self.isWord("dot"))
                        return self.d.fail(t.line, "GPU tasks are not supported by this compiler yet", .{});
                    if (t.tag == .name) {
                        var node = try self.constantLine();
                        node.public = public;
                        try consts.append(self.arena, node);
                        continue;
                    }
                    return self.d.fail(t.line, "expected `task`, `record`, `choice`, `kind` or `use`{s}", .{try self.found(t)});
                },
            }
        }
        return .{
            .uses = uses.items,
            .tasks = tasks.items,
            .records = records.items,
            .skills = skills.items,
            .choices = choices.items,
            .kinds = kinds.items,
            .foreign = foreign.items,
            .consts = consts.items,
        };
    }

    fn constantLine(self: *Parser) Error!ast.Const {
        const line = self.peek().line;
        const value = try self.expr();
        _ = try self.expect(.arrow, "`->` (only tasks, kinds, records, choices and fixed values go at the top of a file)");
        if (!self.accept(.kw_new)) return self.d.fail(line, "a value at the top of a file is fixed; write `new`", .{});
        const const_name = try self.name("a name");
        var type_ref: ?ast.TypeRef = null;
        if (self.accept(.tilde)) type_ref = try self.typeRef();
        try self.endLine();
        return .{ .name = const_name, .line = line, .value = value, .type = type_ref };
    }

    /// `foreign "library"` followed by task lines without bodies, then `/foreign`.
    fn foreignBlock(self: *Parser, out: *std.ArrayList(ast.Foreign)) Error!void {
        const line = self.advance().line;
        const quoted = self.advance();
        if (quoted.tag != .text) return self.d.fail(line, "expected the library's name in quotes", .{});
        const library = std.mem.trim(u8, quoted.lexeme, "\"");
        // A bare name only: a path would let source choose any file on the machine.
        if (library.len == 0 or library.len > 200) return self.d.fail(line, "this is not a usable library name", .{});
        for (library) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.'))
                return self.d.fail(line, "a library is named without a path, like `\"kernel32\"`", .{});
        }
        try self.endLine();
        while (true) {
            while (self.accept(.newline)) {}
            if (self.peek().tag != .kw_task) break;
            const task_line = self.advance().line;
            const task_name = try self.name("a task name");
            var params: std.ArrayList(ast.Param) = .empty;
            if (self.accept(.lbracket)) {
                while (self.peek().tag != .rbracket) {
                    var mode: ast.Mode = .read;
                    if (self.accept(.kw_change)) mode = .change else if (self.accept(.kw_take)) mode = .take;
                    const param_name = try self.name("a parameter name");
                    _ = try self.expect(.tilde, "`~` and a kind");
                    try params.append(self.arena, .{ .mode = mode, .name = param_name, .type = try self.typeRef() });
                    if (!self.accept(.comma)) break;
                }
                _ = try self.expect(.rbracket, "`]`");
            }
            var gives: ?ast.TypeRef = null;
            if (self.accept(.kw_gives)) gives = try self.typeRef();
            try self.endLine();
            try out.append(self.arena, .{ .library = library, .name = task_name, .line = task_line, .params = params.items, .gives = gives });
        }
        try self.closeBlock("foreign", line);
    }

    fn typeRef(self: *Parser) Error!ast.TypeRef {
        const t = try self.expect(.name, "a kind");
        if (std.mem.eql(u8, t.lexeme, "maybe")) {
            try self.enter();
            defer self.depth -= 1;
            const inner = try self.arena.create(ast.TypeRef);
            inner.* = try self.typeRef();
            return .{ .name = "maybe", .line = t.line, .maybe = inner };
        }
        if (std.mem.eql(u8, t.lexeme, "row")) {
            try self.enter();
            defer self.depth -= 1;
            _ = try self.expect(.lbracket, "`[` and the number of items");
            const count = try self.expect(.number, "the number of items");
            const len = std.fmt.parseInt(u64, count.lexeme, 10) catch
                return self.d.fail(count.line, "this is not a usable number of items", .{});
            _ = try self.expect(.rbracket, "`]`");
            if (!self.isWord("of")) return self.d.fail(t.line, "expected `of` and the kind of each item", .{});
            _ = self.advance();
            const row = try self.arena.create(ast.Row);
            row.* = .{ .len = len, .elem = try self.typeRef() };
            return .{ .name = "row", .line = t.line, .row = row };
        }
        if (std.mem.eql(u8, t.lexeme, "list") and self.isWord("of")) {
            try self.enter();
            defer self.depth -= 1;
            _ = self.advance();
            const elem = try self.arena.create(ast.TypeRef);
            elem.* = try self.typeRef();
            return .{ .name = "list", .line = t.line, .list = elem };
        }
        if (std.mem.eql(u8, t.lexeme, "table") and self.isWord("of")) {
            try self.enter();
            defer self.depth -= 1;
            _ = self.advance();
            const table = try self.arena.create(ast.Table);
            table.key = try self.typeRef();
            if (!self.isWord("to")) return self.d.fail(t.line, "expected `to` and the kind each key leads to", .{});
            _ = self.advance();
            table.value = try self.typeRef();
            return .{ .name = "table", .line = t.line, .table = table };
        }
        const unsupported = [_][]const u8{ "lane", "pool", "guarded", "handle", "address", "gpu" };
        for (unsupported) |u| {
            if (std.mem.eql(u8, t.lexeme, u))
                return self.d.fail(t.line, "`{s}` is not supported by this compiler yet", .{u});
        }
        // `file.Kind`
        if (self.accept(.dot)) {
            const inner = try self.name("a kind name");
            return .{ .name = try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ t.lexeme, inner }), .line = t.line };
        }
        return .{ .name = t.lexeme, .line = t.line };
    }

    /// A task. `owner` is the record it is written in, if it is.
    fn task(self: *Parser, owner: ?[]const u8) Error!ast.Task {
        const line = self.advance().line;
        const task_name = try self.name("a task name");
        var params: std.ArrayList(ast.Param) = .empty;
        if (self.accept(.lbracket)) {
            while (self.peek().tag != .rbracket) {
                var mode: ast.Mode = .read;
                if (self.accept(.kw_change)) mode = .change else if (self.accept(.kw_take)) mode = .take;
                const param_name = try self.name("a parameter name");
                if (std.mem.eql(u8, param_name, "self")) {
                    const record_name = owner orelse return self.d.fail(line, "`self` is the value a task inside a record works on", .{});
                    if (params.items.len != 0) return self.d.fail(line, "`self` comes first", .{});
                    try params.append(self.arena, .{ .mode = mode, .name = param_name, .type = .{ .name = record_name, .line = line } });
                } else {
                    _ = try self.expect(.tilde, "`~` and a kind");
                    try params.append(self.arena, .{ .mode = mode, .name = param_name, .type = try self.typeRef() });
                }
                if (!self.accept(.comma)) break;
            }
            _ = try self.expect(.rbracket, "`]`");
        }
        if (owner != null and (params.items.len == 0 or !std.mem.eql(u8, params.items[0].name, "self")))
            return self.d.fail(line, "a task inside a record starts with `self`: `task {s}[self]`", .{task_name});
        var gives: ?ast.TypeRef = null;
        var errs: ?ast.TypeRef = null;
        if (self.accept(.kw_gives)) gives = try self.typeRef();
        if (self.accept(.kw_else)) errs = try self.typeRef();
        var generics: std.ArrayList(ast.Generic) = .empty;
        if (self.isWord("with")) {
            _ = self.advance();
            while (true) {
                const open = try self.name("a name for the kind");
                if (!self.isWord("that")) return self.d.fail(line, "say what `{s}` can do: `with {s} that orders`", .{ open, open });
                _ = self.advance();
                try generics.append(self.arena, .{ .name = open, .skill = try self.skillName(), .line = line });
                if (!self.accept(.comma)) break;
            }
        }
        if (self.isWord("per")) return self.d.fail(line, "GPU tasks are not supported by this compiler yet", .{});
        try self.endLine();

        var needs: std.ArrayList(*ast.Expr) = .empty;
        var promises: std.ArrayList(*ast.Expr) = .empty;
        var body: std.ArrayList(ast.Stmt) = .empty;
        // `need` and `promise` lines at the top are the task's contract.
        while (true) {
            while (self.accept(.newline)) {}
            if (self.accept(.kw_need)) {
                try needs.append(self.arena, try self.expr());
            } else if (self.accept(.kw_promise)) {
                try promises.append(self.arena, try self.expr());
            } else break;
            try self.endLine();
        }
        try self.statements(&body);
        const end_line = self.peek().line;
        try self.closeBlock("task", line);
        return .{
            .name = task_name,
            .line = line,
            .params = params.items,
            .gives = gives,
            .errs = errs,
            .needs = needs.items,
            .promises = promises.items,
            .generics = generics.items,
            .body = body.items,
            .end_line = end_line,
        };
    }

    /// `Draws` or `file.Draws`.
    fn skillName(self: *Parser) Error![]const u8 {
        const first = try self.name("a skill");
        if (!self.accept(.dot)) return first;
        return std.fmt.allocPrint(self.arena, "{s}.{s}", .{ first, try self.name("a skill") });
    }

    /// `skill Draws`, then task lines without bodies, then `/skill`.
    fn skill(self: *Parser) Error!ast.Skill {
        const line = self.advance().line;
        const skill_name = try self.name("a skill name");
        try self.endLine();
        var tasks: std.ArrayList(ast.Task) = .empty;
        while (true) {
            while (self.accept(.newline)) {}
            if (self.peek().tag != .kw_task) break;
            const task_line = self.advance().line;
            const task_name = try self.name("a task name");
            var params: std.ArrayList(ast.Param) = .empty;
            _ = try self.expect(.lbracket, "`[self`");
            while (self.peek().tag != .rbracket) {
                var mode: ast.Mode = .read;
                if (self.accept(.kw_change)) mode = .change else if (self.accept(.kw_take)) mode = .take;
                const param_name = try self.name("a parameter name");
                if (params.items.len == 0) {
                    if (!std.mem.eql(u8, param_name, "self")) return self.d.fail(task_line, "a task of a skill starts with `self`", .{});
                    try params.append(self.arena, .{ .mode = mode, .name = param_name, .type = .{ .name = skill_name, .line = task_line } });
                } else {
                    _ = try self.expect(.tilde, "`~` and a kind");
                    try params.append(self.arena, .{ .mode = mode, .name = param_name, .type = try self.typeRef() });
                }
                if (!self.accept(.comma)) break;
            }
            _ = try self.expect(.rbracket, "`]`");
            if (params.items.len == 0) return self.d.fail(task_line, "a task of a skill starts with `self`", .{});
            var gives: ?ast.TypeRef = null;
            var errs: ?ast.TypeRef = null;
            if (self.accept(.kw_gives)) gives = try self.typeRef();
            if (self.accept(.kw_else)) errs = try self.typeRef();
            try self.endLine();
            try tasks.append(self.arena, .{ .name = task_name, .line = task_line, .params = params.items, .gives = gives, .errs = errs, .needs = &.{}, .promises = &.{}, .body = &.{}, .end_line = task_line });
        }
        try self.closeBlock("skill", line);
        return .{ .name = skill_name, .line = line, .tasks = tasks.items };
    }

    fn field(self: *Parser) Error!ast.Field {
        const field_name = try self.name("a field name");
        _ = try self.expect(.tilde, "`~` and a kind");
        return .{ .name = field_name, .type = try self.typeRef() };
    }

    fn record(self: *Parser) Error!ast.Record {
        const line = self.advance().line;
        const record_name = try self.name("a record name");
        var has: std.ArrayList(ast.Generic) = .empty;
        if (self.isWord("has")) {
            _ = self.advance();
            while (true) {
                try has.append(self.arena, .{ .name = record_name, .skill = try self.skillName(), .line = line });
                if (!self.accept(.comma)) break;
            }
        }
        try self.endLine();
        var fields: std.ArrayList(ast.Field) = .empty;
        while (true) {
            while (self.accept(.newline)) {}
            if (self.peek().tag != .name) break;
            try fields.append(self.arena, try self.field());
            try self.endLine();
        }
        var tasks: std.ArrayList(ast.Task) = .empty;
        while (true) {
            while (self.accept(.newline)) {}
            const public = self.accept(.kw_public);
            if (self.peek().tag != .kw_task) {
                if (public) return self.d.fail(self.peek().line, "expected `task` after `public`", .{});
                break;
            }
            var node = try self.task(record_name);
            node.public = public;
            try tasks.append(self.arena, node);
        }
        if (self.peek().tag == .name)
            return self.d.fail(self.peek().line, "the fields of a record come before its tasks", .{});
        try self.closeBlock("record", line);
        return .{ .name = record_name, .line = line, .fields = fields.items, .tasks = tasks.items, .has = has.items };
    }

    fn choice(self: *Parser) Error!ast.Choice {
        const line = self.advance().line;
        const choice_name = try self.name("a choice name");
        try self.endLine();
        var variants: std.ArrayList(ast.Variant) = .empty;
        while (true) {
            while (self.accept(.newline)) {}
            if (self.peek().tag != .name) break;
            const v = self.advance();
            var fields: std.ArrayList(ast.Field) = .empty;
            if (self.accept(.lbracket)) {
                while (self.peek().tag != .rbracket) {
                    try fields.append(self.arena, try self.field());
                    if (!self.accept(.comma)) break;
                }
                _ = try self.expect(.rbracket, "`]`");
            }
            try variants.append(self.arena, .{ .name = v.lexeme, .line = v.line, .fields = fields.items });
            try self.endLine();
        }
        try self.closeBlock("choice", line);
        return .{ .name = choice_name, .line = line, .variants = variants.items };
    }

    fn kind(self: *Parser) Error!ast.Kind {
        const line = self.advance().line;
        const kind_name = try self.name("a kind name");
        _ = try self.expect(.assign, "`=`");
        if (self.accept(.kw_task)) return .{ .name = kind_name, .line = line, .shape = try self.shape(kind_name, line) };
        const base = try self.typeRef();
        const low = try self.expr();
        _ = try self.expect(.dotdot, "`..`");
        const high = try self.expr();
        try self.endLine();
        return .{ .name = kind_name, .line = line, .base = base, .low = low, .high = high };
    }

    /// `task[a ~ whole, b ~ whole] gives truth`: what a task of this kind takes and gives.
    fn shape(self: *Parser, kind_name: []const u8, line: u32) Error!*const ast.Task {
        var params: std.ArrayList(ast.Param) = .empty;
        _ = try self.expect(.lbracket, "`[` and what such a task takes");
        while (self.peek().tag != .rbracket) {
            var mode: ast.Mode = .read;
            if (self.accept(.kw_change)) mode = .change else if (self.accept(.kw_take)) mode = .take;
            const param_name = try self.name("a parameter name");
            _ = try self.expect(.tilde, "`~` and a kind");
            try params.append(self.arena, .{ .mode = mode, .name = param_name, .type = try self.typeRef() });
            if (!self.accept(.comma)) break;
        }
        _ = try self.expect(.rbracket, "`]`");
        var gives: ?ast.TypeRef = null;
        var errs: ?ast.TypeRef = null;
        if (self.accept(.kw_gives)) gives = try self.typeRef();
        if (self.accept(.kw_else)) errs = try self.typeRef();
        try self.endLine();
        const out = try self.arena.create(ast.Task);
        out.* = .{ .name = kind_name, .line = line, .params = params.items, .gives = gives, .errs = errs, .needs = &.{}, .promises = &.{}, .body = &.{}, .end_line = line };
        return out;
    }

    /// Statements up to a closer or a word that starts the next arm.
    fn statements(self: *Parser, out: *std.ArrayList(ast.Stmt)) Error!void {
        while (true) {
            while (self.accept(.newline)) {}
            switch (self.peek().tag) {
                .close, .eof, .kw_orwhen, .kw_otherwise, .kw_failed => return,
                else => {},
            }
            if (self.isWord("on") and (self.peekAt(1).tag == .name or self.peekAt(1).tag == .kw_none)) return;
            try out.append(self.arena, try self.statement());
        }
    }

    fn block(self: *Parser) Error![]const ast.Stmt {
        var list: std.ArrayList(ast.Stmt) = .empty;
        try self.statements(&list);
        return list.items;
    }

    fn statement(self: *Parser) Error!ast.Stmt {
        try self.enter();
        defer self.depth -= 1;
        const t = self.peek();
        const line = t.line;
        switch (t.tag) {
            .kw_need => {
                _ = self.advance();
                const e = try self.expr();
                try self.endLine();
                return .{ .line = line, .data = .{ .need = e } };
            },
            .kw_promise => return self.d.fail(line, "`promise` belongs at the top of a task", .{}),
            .kw_when => {
                _ = self.advance();
                var arms: std.ArrayList(ast.WhenArm) = .empty;
                var arm_line = line;
                while (true) {
                    const condition = try self.expr();
                    try self.endLine();
                    try arms.append(self.arena, .{ .condition = condition, .body = try self.block(), .line = arm_line });
                    arm_line = self.peek().line;
                    if (!self.accept(.kw_orwhen)) break;
                }
                var otherwise: ?[]const ast.Stmt = null;
                if (self.accept(.kw_otherwise)) {
                    try self.endLine();
                    otherwise = try self.block();
                }
                try self.closeBlock("when", line);
                return .{ .line = line, .data = .{ .when = .{ .arms = arms.items, .otherwise = otherwise } } };
            },
            .kw_each => {
                _ = self.advance();
                const loop_name = try self.name("a name for the loop value");
                _ = try self.expect(.kw_in, "`in`");
                const from = try self.expr();
                var inclusive = false;
                if (self.accept(.kw_thru)) {
                    inclusive = true;
                } else if (!self.accept(.kw_upto)) {
                    try self.endLine();
                    const items = try self.block();
                    try self.closeBlock("each", line);
                    return .{ .line = line, .data = .{ .each_in = .{ .name = loop_name, .source = from, .body = items } } };
                }
                const to = try self.expr();
                try self.endLine();
                const body = try self.block();
                try self.closeBlock("each", line);
                return .{ .line = line, .data = .{ .each = .{ .name = loop_name, .from = from, .inclusive = inclusive, .to = to, .body = body } } };
            },
            .kw_during => {
                _ = self.advance();
                const condition = try self.expr();
                try self.endLine();
                const body = try self.block();
                try self.closeBlock("during", line);
                return .{ .line = line, .data = .{ .during = .{ .condition = condition, .body = body } } };
            },
            .kw_forever => {
                _ = self.advance();
                try self.endLine();
                const body = try self.block();
                try self.closeBlock("forever", line);
                return .{ .line = line, .data = .{ .forever = body } };
            },
            .kw_choose => return self.chooseStatement(),
            .kw_attempt => return self.attemptStatement(),
            .kw_give => {
                _ = self.advance();
                var value: ?*ast.Expr = null;
                if (self.peek().tag != .newline and self.peek().tag != .eof) value = try self.expr();
                try self.endLine();
                return .{ .line = line, .data = .{ .give = value } };
            },
            .kw_fail => {
                _ = self.advance();
                const e = try self.expr();
                try self.endLine();
                return .{ .line = line, .data = .{ .fail = e } };
            },
            .kw_stop => {
                _ = self.advance();
                try self.endLine();
                return .{ .line = line, .data = .stop };
            },
            .kw_skip => {
                _ = self.advance();
                try self.endLine();
                return .{ .line = line, .data = .skip };
            },
            .kw_raw => {
                _ = self.advance();
                try self.endLine();
                const body = try self.block();
                try self.closeBlock("raw", line);
                return .{ .line = line, .data = .{ .raw = body } };
            },
            .kw_together, .kw_spawn, .kw_hold, .kw_send, .kw_receive, .kw_run => return self.d.fail(line, "`{s}` is not supported by this compiler yet", .{t.lexeme}),
            else => return self.bindStatement(),
        }
    }

    fn bindStatement(self: *Parser) Error!ast.Stmt {
        const line = self.peek().line;
        const check = self.accept(.kw_check);
        const source = try self.expr();
        var dest: ?ast.Dest = null;
        if (self.accept(.arrow)) {
            var decl: ast.Decl = .assign;
            if (self.accept(.kw_new)) decl = .new else if (self.accept(.kw_flex)) decl = .flex;
            const target = try self.postfix();
            var type_ref: ?ast.TypeRef = null;
            if (self.accept(.tilde)) type_ref = try self.typeRef();
            dest = .{ .decl = decl, .target = target, .type = type_ref };
        }
        try self.endLine();
        return .{ .line = line, .data = .{ .bind = .{ .check = check, .source = source, .dest = dest } } };
    }

    fn chooseStatement(self: *Parser) Error!ast.Stmt {
        const line = self.advance().line;
        const subject = try self.expr();
        try self.endLine();
        var arms: std.ArrayList(ast.ChooseArm) = .empty;
        var otherwise: ?[]const ast.Stmt = null;
        while (true) {
            while (self.accept(.newline)) {}
            if (self.isWord("on")) {
                const arm_line = self.advance().line;
                const variant = if (self.peek().tag == .kw_none) self.advance().lexeme else try self.name("a case name");
                var binds: std.ArrayList([]const u8) = .empty;
                if (self.accept(.lbracket)) {
                    while (self.peek().tag != .rbracket) {
                        try binds.append(self.arena, try self.name("a name"));
                        if (!self.accept(.comma)) break;
                    }
                    _ = try self.expect(.rbracket, "`]`");
                }
                try self.endLine();
                try arms.append(self.arena, .{ .variant = variant, .binds = binds.items, .body = try self.block(), .line = arm_line });
            } else if (self.accept(.kw_otherwise)) {
                try self.endLine();
                otherwise = try self.block();
                break;
            } else break;
        }
        try self.closeBlock("choose", line);
        return .{ .line = line, .data = .{ .choose = .{ .subject = subject, .arms = arms.items, .otherwise = otherwise } } };
    }

    fn attemptStatement(self: *Parser) Error!ast.Stmt {
        const line = self.advance().line;
        const source = try self.expr();
        var flex = false;
        var bound: ?[]const u8 = null;
        if (self.accept(.arrow)) {
            if (self.accept(.kw_flex)) {
                flex = true;
            } else _ = try self.expect(.kw_new, "`new` or `flex`");
            bound = try self.name("a name");
        }
        try self.endLine();
        const ok = try self.block();
        _ = try self.expect(.kw_failed, "`failed`");
        var why: ?[]const u8 = null;
        if (self.peek().tag == .name) why = self.advance().lexeme;
        try self.endLine();
        const failed = try self.block();
        try self.closeBlock("attempt", line);
        return .{ .line = line, .data = .{ .attempt = .{ .source = source, .flex = flex, .name = bound, .ok = ok, .why = why, .failed = failed } } };
    }

    pub fn expr(self: *Parser) Error!*ast.Expr {
        try self.enter();
        defer self.depth -= 1;
        return self.orExpr();
    }

    fn binary(self: *Parser, op: ast.BinOp, line: u32, left: *ast.Expr, right: *ast.Expr) Error!*ast.Expr {
        return self.create(line, .{ .binary = .{ .op = op, .left = left, .right = right } });
    }

    /// A long chain like `a + a + a ...` makes a deep tree, so chains are bounded too.
    fn chain(self: *Parser, count: *u32) Error!void {
        count.* += 1;
        if (count.* > max_depth) return self.d.fail(self.peek().line, "this expression is too long; split it up", .{});
    }

    fn orExpr(self: *Parser) Error!*ast.Expr {
        var left = try self.andExpr();
        var n: u32 = 0;
        while (self.peek().tag == .kw_or) {
            try self.chain(&n);
            const line = self.advance().line;
            left = try self.binary(.or_, line, left, try self.andExpr());
        }
        return left;
    }

    fn andExpr(self: *Parser) Error!*ast.Expr {
        var left = try self.notExpr();
        var n: u32 = 0;
        while (self.peek().tag == .kw_and) {
            try self.chain(&n);
            const line = self.advance().line;
            left = try self.binary(.and_, line, left, try self.notExpr());
        }
        return left;
    }

    fn notExpr(self: *Parser) Error!*ast.Expr {
        if (self.peek().tag == .kw_not) {
            try self.enter();
            defer self.depth -= 1;
            const line = self.advance().line;
            return self.create(line, .{ .unary = .{ .op = .not_, .value = try self.notExpr() } });
        }
        return self.compare();
    }

    fn compare(self: *Parser) Error!*ast.Expr {
        const left = try self.sum();
        const t = self.peek();
        const op: ast.BinOp = switch (t.tag) {
            .kw_is => .eq,
            .less => .lt,
            .greater => .gt,
            .less_equal => .le,
            .greater_equal => .ge,
            else => return left,
        };
        _ = self.advance();
        var real_op = op;
        if (op == .eq and self.accept(.kw_not)) real_op = .ne;
        return self.binary(real_op, t.line, left, try self.sum());
    }

    fn sum(self: *Parser) Error!*ast.Expr {
        var left = try self.term();
        var n: u32 = 0;
        while (true) {
            const t = self.peek();
            const op: ast.BinOp = switch (t.tag) {
                .plus => .add,
                .minus => .sub,
                .wrap_plus => .wrap_add,
                .wrap_minus => .wrap_sub,
                else => return left,
            };
            try self.chain(&n);
            _ = self.advance();
            left = try self.binary(op, t.line, left, try self.term());
        }
    }

    fn term(self: *Parser) Error!*ast.Expr {
        var left = try self.unary();
        var n: u32 = 0;
        while (true) {
            const t = self.peek();
            const op: ast.BinOp = switch (t.tag) {
                .star => .mul,
                .slash => .div,
                .kw_mod => .mod,
                .wrap_star => .wrap_mul,
                else => return left,
            };
            try self.chain(&n);
            _ = self.advance();
            left = try self.binary(op, t.line, left, try self.unary());
        }
    }

    fn unary(self: *Parser) Error!*ast.Expr {
        const t = self.peek();
        const op: ast.UnOp = switch (t.tag) {
            .minus => .neg,
            .kw_copy => .copy,
            .kw_move => .move,
            else => return self.postfix(),
        };
        try self.enter();
        defer self.depth -= 1;
        _ = self.advance();
        return self.create(t.line, .{ .unary = .{ .op = op, .value = try self.unary() } });
    }

    fn postfix(self: *Parser) Error!*ast.Expr {
        var e = try self.atom();
        var n: u32 = 0;
        while (true) {
            const t = self.peek();
            switch (t.tag) {
                .dot => {
                    try self.chain(&n);
                    _ = self.advance();
                    // `choice.check` is allowed: any word can follow a dot.
                    const word = self.advance();
                    if (word.lexeme.len == 0 or !(std.ascii.isAlphabetic(word.lexeme[0]) or word.lexeme[0] == '_'))
                        return self.d.fail(word.line, "expected a name after `.`", .{});
                    e = try self.create(t.line, .{ .field = .{ .base = e, .name = word.lexeme } });
                },
                .lbracket => {
                    try self.chain(&n);
                    _ = self.advance();
                    var args: std.ArrayList(ast.Arg) = .empty;
                    while (self.peek().tag != .rbracket) {
                        var arg_name: ?[]const u8 = null;
                        var mode: ast.Mode = .read;
                        if (self.peek().tag == .name and self.peekAt(1).tag == .assign) {
                            arg_name = self.advance().lexeme;
                            _ = self.advance();
                        } else if (self.accept(.kw_change)) {
                            mode = .change;
                        } else if (self.accept(.kw_take)) {
                            mode = .take;
                        }
                        try args.append(self.arena, .{ .name = arg_name, .mode = mode, .value = try self.expr() });
                        if (!self.accept(.comma)) break;
                    }
                    _ = try self.expect(.rbracket, "`]`");
                    e = try self.create(t.line, .{ .call = .{ .target = e, .args = args.items } });
                },
                .hash => {
                    try self.chain(&n);
                    _ = self.advance();
                    // Only a name, number or bracketed value follows, so `a#i.x` is `(a#i).x`.
                    const at = try self.atom();
                    e = try self.create(t.line, .{ .index = .{ .base = e, .at = at } });
                },
                else => return e,
            }
        }
    }

    fn atom(self: *Parser) Error!*ast.Expr {
        const t = self.advance();
        switch (t.tag) {
            .name => {
                if (!std.mem.eql(u8, t.lexeme, "row") or self.peek().tag != .lbracket)
                    return self.create(t.line, .{ .name = t.lexeme });
                self.pos -= 1;
                const kind_ref = try self.typeRef();
                _ = try self.expect(.lbracket, "`[` and the value each item starts with");
                const value = try self.expr();
                _ = try self.expect(.rbracket, "`]`");
                return self.create(t.line, .{ .fill = .{ .kind = kind_ref, .value = value } });
            },
            .number => {
                var value: u64 = 0;
                for (t.lexeme) |c| {
                    if (c == '_') continue;
                    const times = @mulWithOverflow(value, 10);
                    const plus = @addWithOverflow(times[0], c - '0');
                    if (times[1] != 0 or plus[1] != 0) return self.d.fail(t.line, "this number is too large", .{});
                    value = plus[0];
                }
                return self.create(t.line, .{ .number = value });
            },
            .kw_yes => return self.create(t.line, .{ .truth = true }),
            .kw_no => return self.create(t.line, .{ .truth = false }),
            .text => return self.textLiteral(t),
            .lparen => {
                const e = try self.expr();
                _ = try self.expect(.rparen, "`)`");
                return e;
            },
            .kw_none => return self.create(t.line, .none),
            .real_number => {
                var digits: std.ArrayList(u8) = .empty;
                for (t.lexeme) |c| {
                    if (c != '_') try digits.append(self.arena, c);
                }
                const value = std.fmt.parseFloat(f64, digits.items) catch return self.d.fail(t.line, "this is not a usable number", .{});
                if (!std.math.isFinite(value)) return self.d.fail(t.line, "this number is too large", .{});
                return self.create(t.line, .{ .real = value });
            },
            .lbrace => {
                var items: std.ArrayList(*ast.Expr) = .empty;
                while (self.peek().tag != .rbrace) {
                    try items.append(self.arena, try self.expr());
                    if (!self.accept(.comma)) break;
                }
                _ = try self.expect(.rbrace, "`}`");
                return self.create(t.line, .{ .list = items.items });
            },
            else => return self.d.fail(t.line, "expected a value{s}", .{try self.found(t)}),
        }
    }

    fn textLiteral(self: *Parser, t: Token) Error!*ast.Expr {
        var parts: std.ArrayList(ast.Part) = .empty;
        var bytes: std.ArrayList(u8) = .empty;
        const s = t.lexeme;
        var i: usize = 0;
        while (i < s.len) {
            const c = s[i];
            if (c == '\\') {
                if (i + 1 >= s.len) return self.d.fail(t.line, "`\\` at the end of a text", .{});
                const out: u8 = switch (s[i + 1]) {
                    'n' => '\n',
                    't' => '\t',
                    '\\', '"', '{', '}' => s[i + 1],
                    else => return self.d.fail(t.line, "unknown escape `\\{c}`", .{s[i + 1]}),
                };
                try bytes.append(self.arena, out);
                i += 2;
                continue;
            }
            if (c == '}') return self.d.fail(t.line, "`}}` with no `{{` before it; write `\\}}` for a plain brace", .{});
            if (c == '{') {
                const end = std.mem.findScalarPos(u8, s, i + 1, '}') orelse
                    return self.d.fail(t.line, "`{{` is never closed; write `\\{{` for a plain brace", .{});
                if (bytes.items.len != 0) {
                    try parts.append(self.arena, .{ .bytes = try bytes.toOwnedSlice(self.arena) });
                }
                const tokens = try lexer.lex(self.arena, self.d, s[i + 1 .. end], t.line);
                var inner: Parser = .{ .arena = self.arena, .d = self.d, .tokens = tokens, .depth = self.depth };
                const value = try inner.expr();
                try inner.endLine();
                try parts.append(self.arena, .{ .value = value });
                i = end + 1;
                continue;
            }
            try bytes.append(self.arena, c);
            i += 1;
        }
        if (bytes.items.len != 0) try parts.append(self.arena, .{ .bytes = try bytes.toOwnedSlice(self.arena) });
        return self.create(t.line, .{ .text = parts.items });
    }
};

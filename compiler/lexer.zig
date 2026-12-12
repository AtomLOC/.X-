//! Source text to tokens. Lines matter; indentation does not.

const std = @import("std");
const diag = @import("diag.zig");
const Error = diag.Error;

pub const Tag = enum {
    name,
    number,
    /// A number with a fraction part.
    real_number,
    text,
    newline,
    /// `/word` at the start of a line; `lexeme` is the word.
    close,
    eof,

    arrow,
    lbracket,
    rbracket,
    lparen,
    rparen,
    lbrace,
    rbrace,
    comma,
    dot,
    dotdot,
    hash,
    tilde,
    plus,
    minus,
    star,
    slash,
    assign,
    less,
    greater,
    less_equal,
    greater_equal,
    wrap_plus,
    wrap_minus,
    wrap_star,

    kw_use,
    kw_public,
    kw_task,
    kw_record,
    kw_choice,
    kw_skill,
    kw_kind,
    kw_foreign,
    kw_gives,
    kw_else,
    kw_need,
    kw_promise,
    kw_new,
    kw_flex,
    kw_when,
    kw_orwhen,
    kw_otherwise,
    kw_each,
    kw_in,
    kw_thru,
    kw_upto,
    kw_during,
    kw_forever,
    kw_stop,
    kw_skip,
    kw_choose,
    kw_attempt,
    kw_failed,
    kw_together,
    kw_spawn,
    kw_hold,
    kw_raw,
    kw_give,
    kw_fail,
    kw_send,
    kw_receive,
    kw_run,
    kw_check,
    kw_change,
    kw_take,
    kw_copy,
    kw_move,
    kw_is,
    kw_not,
    kw_and,
    kw_or,
    kw_mod,
    kw_yes,
    kw_no,
    kw_none,
};

pub const Token = struct {
    tag: Tag,
    lexeme: []const u8,
    line: u32,
};

fn keyword(word: []const u8) ?Tag {
    inline for (@typeInfo(Tag).@"enum".field_names) |field_name| {
        if (comptime std.mem.startsWith(u8, field_name, "kw_")) {
            if (std.mem.eql(u8, word, field_name[3..])) return @field(Tag, field_name);
        }
    }
    return null;
}

/// A line that ends with one of these continues on the next.
fn continues(tag: Tag) bool {
    return switch (tag) {
        .arrow, .comma, .plus, .minus, .star, .slash, .assign, .less, .greater, .less_equal, .greater_equal, .wrap_plus, .wrap_minus, .wrap_star, .kw_and, .kw_or, .kw_not, .kw_is, .kw_mod => true,
        else => false,
    };
}

pub fn lex(arena: std.mem.Allocator, d: *diag.Diag, source: []const u8, first_line: u32) Error![]Token {
    var out: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    var line: u32 = first_line;
    var depth: u32 = 0;
    var line_start = true;

    while (i < source.len) {
        const c = source[i];
        if (c == ' ' or c == '\t' or c == '\r') {
            i += 1;
            continue;
        }
        if (c == '\\' and i + 1 < source.len and source[i + 1] == '\\') {
            while (i < source.len and source[i] != '\n') i += 1;
            continue;
        }
        if (c == '\n') {
            const last: ?Tag = if (out.items.len == 0) null else out.items[out.items.len - 1].tag;
            if (depth == 0 and last != null and last.? != .newline and !continues(last.?)) {
                try out.append(arena, .{ .tag = .newline, .lexeme = "", .line = line });
                line_start = true;
            }
            line += 1;
            i += 1;
            continue;
        }

        const start = i;
        const at_line_start = line_start;
        line_start = false;

        if (std.ascii.isAlphabetic(c) or c == '_') {
            while (i < source.len and (std.ascii.isAlphanumeric(source[i]) or source[i] == '_')) i += 1;
            const word = source[start..i];
            if (std.mem.eql(u8, word, "wrap") and i < source.len) {
                const tag: ?Tag = switch (source[i]) {
                    '+' => .wrap_plus,
                    '-' => .wrap_minus,
                    '*' => .wrap_star,
                    else => null,
                };
                if (tag) |t| {
                    i += 1;
                    try out.append(arena, .{ .tag = t, .lexeme = source[start..i], .line = line });
                    continue;
                }
            }
            try out.append(arena, .{ .tag = keyword(word) orelse .name, .lexeme = word, .line = line });
            continue;
        }
        if (std.ascii.isDigit(c)) {
            while (i < source.len and (std.ascii.isDigit(source[i]) or source[i] == '_')) i += 1;
            var tag: Tag = .number;
            if (i + 1 < source.len and source[i] == '.' and std.ascii.isDigit(source[i + 1])) {
                tag = .real_number;
                i += 1;
                while (i < source.len and (std.ascii.isDigit(source[i]) or source[i] == '_')) i += 1;
                // An exponent: `2.5e8`, `1.0e-3`.
                if (i + 1 < source.len and source[i] == 'e') {
                    var k = i + 1;
                    if (k + 1 < source.len and (source[k] == '+' or source[k] == '-')) k += 1;
                    if (std.ascii.isDigit(source[k])) {
                        i = k;
                        while (i < source.len and std.ascii.isDigit(source[i])) i += 1;
                    }
                }
            }
            if (i < source.len and std.ascii.isAlphabetic(source[i]))
                return d.fail(line, "a number cannot run into a name", .{});
            try out.append(arena, .{ .tag = tag, .lexeme = source[start..i], .line = line });
            continue;
        }
        if (c == '"') {
            var open = false;
            i += 1;
            while (true) {
                if (i >= source.len or source[i] == '\n') return d.fail(line, "this text has no closing quote", .{});
                if (source[i] == '\\') {
                    i += 2;
                    continue;
                }
                if (source[i] == '{') open = true;
                if (source[i] == '}') open = false;
                if (source[i] == '"') {
                    if (open) return d.fail(line, "a text cannot sit inside `{{...}}`; give the value a name first", .{});
                    break;
                }
                i += 1;
            }
            try out.append(arena, .{ .tag = .text, .lexeme = source[start + 1 .. i], .line = line });
            i += 1;
            continue;
        }
        if (c == '/' and at_line_start and i + 1 < source.len and std.ascii.isAlphabetic(source[i + 1])) {
            i += 1;
            while (i < source.len and std.ascii.isAlphabetic(source[i])) i += 1;
            try out.append(arena, .{ .tag = .close, .lexeme = source[start + 1 .. i], .line = line });
            continue;
        }

        const next: u8 = if (i + 1 < source.len) source[i + 1] else 0;
        var len: usize = 1;
        const tag: Tag = switch (c) {
            '-' => if (next == '>') blk: {
                len = 2;
                break :blk .arrow;
            } else .minus,
            '<' => if (next == '=') blk: {
                len = 2;
                break :blk .less_equal;
            } else .less,
            '>' => if (next == '=') blk: {
                len = 2;
                break :blk .greater_equal;
            } else .greater,
            '.' => if (next == '.') blk: {
                len = 2;
                break :blk .dotdot;
            } else .dot,
            '[' => .lbracket,
            ']' => .rbracket,
            '(' => .lparen,
            ')' => .rparen,
            '{' => .lbrace,
            '}' => .rbrace,
            ',' => .comma,
            '#' => .hash,
            '~' => .tilde,
            '+' => .plus,
            '*' => .star,
            '/' => .slash,
            '=' => .assign,
            else => return d.fail(line, "unexpected character `{c}`", .{c}),
        };
        switch (tag) {
            .lbracket, .lparen, .lbrace => depth += 1,
            .rbracket, .rparen, .rbrace => {
                if (depth == 0) return d.fail(line, "closing bracket with nothing open", .{});
                depth -= 1;
            },
            else => {},
        }
        i += len;
        try out.append(arena, .{ .tag = tag, .lexeme = source[start..i], .line = line });
    }
    if (depth != 0) return d.fail(line, "a bracket is still open at the end of the file", .{});
    if (out.items.len != 0 and out.items[out.items.len - 1].tag != .newline)
        try out.append(arena, .{ .tag = .newline, .lexeme = "", .line = line });
    try out.append(arena, .{ .tag = .eof, .lexeme = "", .line = line });
    return out.toOwnedSlice(arena);
}

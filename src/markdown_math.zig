//! Formulas in the notation of TeX, such as `x_1 \le \frac{a}{2}`, as tokens of the inline parser.
//! They are shown as one line of text: commands become Unicode characters, variables are italic,
//! and a fraction is `a/2`.
//!
//! The converter reads a formula once. Arguments that are open wait on a stack, so there is no
//! recursion. It gives up on a command that it does not know, and on what one line cannot show,
//! such as a matrix. The viewer then shows the source.

const std = @import("std");
const assert = std.debug.assert;
const inline_parser = @import("markdown_inline.zig");
const Token = inline_parser.Token;
const Style = inline_parser.Style;

/// Arguments that can be open at the same time.
const frames_max = 16;

const Error = error{Unsupported};

/// What a part of a formula is. As in TeX, this decides about the space between two parts.
const Class = enum {
    none,
    ordinary,
    /// A function such as `\log`, or a sum.
    operator,
    binary,
    relation,
    open,
    close,
    punctuation,
    fraction,
};

const Symbol = struct { value: []const u8, class: Class, italic: bool = false };

/// Commands and their characters, in pairs.
const symbol_groups = [_]struct { class: Class, italic: bool = false, pairs: []const u8 }{
    .{ .class = .ordinary, .italic = true, .pairs =
    \\alpha α beta β gamma γ delta δ epsilon ϵ varepsilon ε zeta ζ eta η theta θ vartheta ϑ
    \\iota ι kappa κ lambda λ mu μ nu ν xi ξ pi π rho ρ varrho ϱ sigma σ varsigma ς tau τ
    \\upsilon υ phi ϕ varphi φ chi χ psi ψ omega ω ell ℓ
    },
    .{ .class = .ordinary, .pairs =
    \\Gamma Γ Delta Δ Theta Θ Lambda Λ Xi Ξ Pi Π Sigma Σ Upsilon Υ Phi Φ Psi Ψ Omega Ω
    \\infty ∞ partial ∂ nabla ∇ forall ∀ exists ∃ neg ¬ lnot ¬ emptyset ∅ varnothing ∅ hbar ℏ
    \\Re ℜ Im ℑ aleph ℵ angle ∠ top ⊤ bot ⊥ dagger † prime ′ degree ° dots … ldots …
    \\cdots ⋯ vdots ⋮ vert | lvert | rvert | | ‖ Vert ‖ lVert ‖ rVert ‖ % % $ $ # # & & _ _
    },
    .{ .class = .operator, .pairs =
    \\sum ∑ prod ∏ int ∫ iint ∬ oint ∮ bigcup ⋃ bigcap ⋂ arccos arccos arcsin arcsin
    \\arctan arctan arg arg cos cos cosh cosh cot cot det det dim dim exp exp gcd gcd inf inf
    \\ker ker lim lim ln ln log log max max min min Pr Pr sin sin sinh sinh sup sup tan tan
    \\tanh tanh
    },
    .{ .class = .binary, .pairs =
    \\times × cdot · div ÷ pm ± mp ∓ ast ∗ star ⋆ circ ∘ bullet • oplus ⊕ ominus ⊖ otimes ⊗
    \\odot ⊙ circledast ⊛ cup ∪ cap ∩ setminus ∖ wedge ∧ land ∧ vee ∨ lor ∨
    },
    .{ .class = .relation, .pairs =
    \\le ≤ leq ≤ ge ≥ geq ≥ lt < gt > ne ≠ neq ≠ approx ≈ equiv ≡ sim ∼ simeq ≃ cong ≅
    \\propto ∝ ll ≪ gg ≫ lesssim ≲ gtrsim ≳ in ∈ notin ∉ ni ∋ subset ⊂ subseteq ⊆ supset ⊃
    \\supseteq ⊇ mid ∣ parallel ∥ perp ⊥ models ⊨ vdash ⊢ to → rightarrow → gets ← leftarrow ←
    \\leftrightarrow ↔ Rightarrow ⇒ implies ⟹ Leftarrow ⇐ Leftrightarrow ⇔ iff ⟺ mapsto ↦
    \\longrightarrow ⟶ uparrow ↑ downarrow ↓
    },
    .{ .class = .open, .pairs = "{ { lbrace { langle ⟨ lfloor ⌊ lceil ⌈" },
    .{ .class = .close, .pairs = "} } rbrace } rangle ⟩ rfloor ⌋ rceil ⌉" },
};

const symbols: std.StaticStringMap(Symbol) = .initComptime(list: {
    @setEvalBranchQuota(100_000);
    const Entry = struct { []const u8, Symbol };
    var list: []const Entry = &.{};
    for (symbol_groups) |group| {
        var words = std.mem.tokenizeAny(u8, group.pairs, " \n");
        while (words.next()) |name| {
            list = list ++ &[_]Entry{.{ name, .{
                .value = words.next().?,
                .class = group.class,
                .italic = group.italic,
            } }};
        }
    }
    break :list list;
});

/// Commands that change what follows them.
const Command = enum {
    frac,
    dfrac,
    tfrac,
    sqrt,
    text,
    textrm,
    mathrm,
    operatorname,
    mathbf,
    boldsymbol,
    mathbb,
    mathcal,
    left,
    right,
    big,
    Big,
    bigl,
    bigr,
    Bigl,
    Bigr,
    displaystyle,
};

const letters_double = "𝔸𝔹ℂ𝔻𝔼𝔽𝔾ℍ𝕀𝕁𝕂𝕃𝕄ℕ𝕆ℙℚℝ𝕊𝕋𝕌𝕍𝕎𝕏𝕐ℤ";
const letters_script = "𝒜ℬ𝒞𝒟ℰℱ𝒢ℋℐ𝒥𝒦ℒℳ𝒩𝒪𝒫𝒬ℛ𝒮𝒯𝒰𝒱𝒲𝒳𝒴𝒵";

const Kind = enum {
    group,
    upright,
    bold,
    operator,
    subscript,
    superscript,
    root,
    numerator,
    denominator,
};

/// A group in braces, or the argument of a command or a script.
const Frame = struct {
    kind: Kind,
    /// An argument without braces is one part.
    single: bool,
    /// The token before the content. In a root or a fraction, it is where a parenthesis can go.
    token: u32,
    /// What stands before the frame.
    before: Class,
    /// Parts in the frame. Parentheses are one part, together with a function before them.
    part_count: u32 = 0,
    parentheses: u32 = 0,
};

/// Returns the number of tokens that the formula became, or null when the source must be shown.
pub fn convert(formula: []const u8, tokens: []Token) ?u32 {
    var converter: Converter = .{ .text = formula, .tokens = tokens };
    converter.run() catch |err| switch (err) {
        error.Unsupported => return null,
    };
    assert(converter.frame_count == 0);
    return converter.token_count;
}

const Converter = struct {
    text: []const u8,
    position: u32 = 0,
    tokens: []Token,
    token_count: u32 = 0,
    frames: [frames_max]Frame = undefined,
    frame_count: u32 = 0,
    /// The last part of the innermost frame.
    before: Class = .none,
    space_last: bool = false,
    italic: bool = false,

    fn run(converter: *Converter) Error!void {
        while (converter.position < converter.text.len) {
            try converter.part_read();
            // The part can end the argument that it is, and the arguments that this one ends.
            while (converter.frame_top()) |frame| {
                if (!frame.single or frame.part_count == 0) break;
                try converter.frame_close();
            }
        }
        if (converter.frame_count > 0) return error.Unsupported;
        try converter.italic_set(false);
    }

    fn part_read(converter: *Converter) Error!void {
        const start = converter.position;
        const byte = converter.text[start];
        if (byte == '{') return converter.frame_open(.group);
        converter.position += 1;
        switch (byte) {
            ' ' => {},
            '~' => try converter.space_add(" "),
            '\\' => try converter.command_read(),
            '}' => {
                const frame = converter.frame_top() orelse return error.Unsupported;
                if (frame.single) return error.Unsupported;
                try converter.frame_close();
            },
            '_' => try converter.frame_open(.subscript),
            '^' => if (!try converter.degree_read()) try converter.frame_open(.superscript),
            '\'' => try converter.symbol_add("′"),
            '#', '$', '&' => return error.Unsupported,
            'a'...'z', 'A'...'Z', '0'...'9', '.' => try converter.word_read(start),
            else => try converter.character_read(start),
        }
    }

    /// Reads a run of letters, or a number. As an argument, only its first character counts.
    fn word_read(converter: *Converter, start: u32) Error!void {
        const text = converter.text;
        const letters = std.ascii.isAlphabetic(text[start]);
        const single = if (converter.frame_top()) |frame| frame.single else false;
        var end = converter.position;
        while (!single and end < text.len) : (end += 1) {
            const byte = text[end];
            if (letters and !std.ascii.isAlphabetic(byte)) break;
            if (letters or std.ascii.isDigit(byte) or byte == '.') continue;
            if (byte != ',' or end + 1 == text.len) break;
            if (!std.ascii.isDigit(text[end - 1]) or !std.ascii.isDigit(text[end + 1])) break;
        }
        converter.position = end;
        try converter.part_add(.ordinary, letters, text[start..end]);
    }

    fn character_read(converter: *Converter, start: u32) Error!void {
        const text = converter.text;
        var end = converter.position;
        while (text[start] >= 0x80 and end < text.len and text[end] >= 0x80) end += 1;
        converter.position = end;
        const value = text[start..end];
        const class: Class = switch (text[start]) {
            '-' => return converter.part_add(.binary, false, "−"),
            '*' => return converter.part_add(.binary, false, "∗"),
            '+' => .binary,
            '=', '<', '>' => .relation,
            '(', '[' => .open,
            ')', ']' => .close,
            ',', ';' => .punctuation,
            // A ratio such as `4:3` has no space.
            ':' => if (start > 0 and text[start - 1] == ' ')
                .relation
            else if (end < text.len and text[end] == ' ')
                .punctuation
            else
                .ordinary,
            else => for (symbols.values()) |symbol| {
                if (std.mem.eql(u8, symbol.value, value)) break symbol.class;
            } else .ordinary,
        };
        try converter.part_add(class, false, value);
    }

    fn command_read(converter: *Converter) Error!void {
        const name = command_name(converter.text[converter.position..]);
        converter.position += @intCast(name.len);
        if (space_find(name)) |space| return converter.space_add(space);
        if (symbols.get(name)) |symbol| {
            return converter.part_add(symbol.class, symbol.italic, symbol.value);
        }
        switch (std.meta.stringToEnum(Command, name) orelse return error.Unsupported) {
            .frac, .dfrac, .tfrac => try converter.frame_open(.numerator),
            .sqrt => try converter.frame_open(.root),
            .mathrm => try converter.frame_open(.upright),
            .operatorname => try converter.frame_open(.operator),
            .mathbf, .boldsymbol => try converter.frame_open(.bold),
            .text, .textrm => try converter.words_read(),
            .mathbb => try converter.letters_read(letters_double),
            .mathcal => try converter.letters_read(letters_script),
            .left, .right, .big, .Big, .bigl, .bigr, .Bigl, .Bigr => {
                // The delimiter after the command is a part like any other, except for a dot, which
                // stands for none.
                converter.spaces_skip();
                const text = converter.text;
                const none = converter.position < text.len and text[converter.position] == '.';
                converter.position += @intFromBool(none);
            },
            .displaystyle => {},
        }
    }

    fn words_read(converter: *Converter) Error!void {
        const words = try converter.argument_read();
        if (words.len == 0) return;
        try converter.space_before(if (words[0] == ' ') .none else .ordinary);
        try converter.italic_set(false);
        var parts = std.mem.splitSequence(u8, words, "--");
        while (parts.next()) |part| {
            var pieces = std.mem.splitScalar(u8, part, '\\');
            while (pieces.next()) |piece| try converter.symbol_add(piece);
            if (parts.index != null) try converter.symbol_add("–");
        }
        converter.space_last = words[words.len - 1] == ' ';
        converter.part_count(.ordinary);
    }

    /// Writes the capital letters of an argument in another alphabet.
    fn letters_read(converter: *Converter, alphabet: []const u8) Error!void {
        for (try converter.argument_read()) |letter| {
            if (!std.ascii.isUpper(letter)) return error.Unsupported;
            var characters: std.unicode.Utf8Iterator = .{ .bytes = alphabet, .i = 0 };
            for (0..letter - 'A') |_| _ = characters.nextCodepointSlice();
            try converter.part_add(.ordinary, false, characters.nextCodepointSlice().?);
        }
    }

    /// Reads an argument in braces that has no commands in it. Escaped characters keep their
    /// backslash.
    fn argument_read(converter: *Converter) Error![]const u8 {
        converter.spaces_skip();
        const rest = converter.text[converter.position..];
        if (rest.len == 0 or rest[0] != '{') return error.Unsupported;
        var end: u32 = 1;
        while (end < rest.len and rest[end] != '}') : (end += 1) {
            if (rest[end] == '{' or rest[end] == '$') return error.Unsupported;
            if (rest[end] != '\\') continue;
            end += 1;
            if (end == rest.len or !std.ascii.isPunctuation(rest[end])) return error.Unsupported;
        }
        if (end >= rest.len) return error.Unsupported;
        converter.position += end + 1;
        return rest[1..end];
    }

    /// A raised ring is the sign for degrees.
    fn degree_read(converter: *Converter) Error!bool {
        const rest = converter.text[converter.position..];
        for ([_][]const u8{ "\\circ", "{\\circ}" }) |ring| {
            if (!std.mem.startsWith(u8, rest, ring)) continue;
            if (rest.len > ring.len and std.ascii.isAlphabetic(rest[ring.len])) continue;
            converter.position += @intCast(ring.len);
            try converter.symbol_add("°");
            return true;
        }
        return false;
    }

    fn spaces_skip(converter: *Converter) void {
        const text = converter.text;
        while (converter.position < text.len and text[converter.position] == ' ') {
            converter.position += 1;
        }
    }

    fn frame_top(converter: *Converter) ?*Frame {
        if (converter.frame_count == 0) return null;
        return &converter.frames[converter.frame_count - 1];
    }

    fn frame_open(converter: *Converter, kind: Kind) Error!void {
        if (converter.frame_count == frames_max) return error.Unsupported;
        switch (kind) {
            .subscript, .superscript, .denominator => {},
            .numerator => try converter.space_before(.fraction),
            .operator => try converter.space_before(.operator),
            .group, .upright, .bold => try converter.space_before(.ordinary),
            .root => {
                try converter.space_before(.ordinary);
                try converter.symbol_add("√");
            },
        }
        converter.spaces_skip();
        const text = converter.text;
        const braces = converter.position < text.len and text[converter.position] == '{';
        converter.position += @intFromBool(braces);
        try converter.italic_set(false);
        converter.frames[converter.frame_count] = .{
            .kind = kind,
            .single = !braces,
            .token = converter.token_count,
            .before = converter.before,
        };
        converter.frame_count += 1;
        converter.before = .none;
        switch (kind) {
            .group, .upright, .operator => {},
            .bold => try converter.style_add(.style_start, .strong),
            .subscript => try converter.style_add(.style_start, .subscript),
            .superscript => try converter.style_add(.style_start, .superscript),
            .root, .numerator, .denominator => try converter.symbol_add(""),
        }
    }

    fn frame_close(converter: *Converter) Error!void {
        try converter.italic_set(false);
        converter.frame_count -= 1;
        const frame = converter.frames[converter.frame_count];
        converter.before = frame.before;
        switch (frame.kind) {
            .group, .upright => converter.part_count(.ordinary),
            .operator => converter.part_count(.operator),
            .bold => {
                try converter.style_add(.style_end, .strong);
                converter.part_count(.ordinary);
            },
            .subscript => try converter.style_add(.style_end, .subscript),
            .superscript => try converter.style_add(.style_end, .superscript),
            .root => {
                try converter.parentheses_add(&frame);
                converter.part_count(.ordinary);
            },
            .numerator => {
                try converter.parentheses_add(&frame);
                try converter.symbol_add("/");
                try converter.frame_open(.denominator);
            },
            .denominator => {
                try converter.parentheses_add(&frame);
                converter.part_count(.fraction);
            },
        }
    }

    /// One line needs parentheses where a fraction bar or a root spans several parts.
    fn parentheses_add(converter: *Converter, frame: *const Frame) Error!void {
        if (frame.part_count == 0) return error.Unsupported;
        if (frame.part_count == 1) return;
        converter.tokens[frame.token].destination = "(";
        try converter.symbol_add(")");
    }

    fn part_add(
        converter: *Converter,
        class_source: Class,
        italic: bool,
        value: []const u8,
    ) Error!void {
        const operand_before = switch (converter.before) {
            .ordinary, .close, .fraction => true,
            else => false,
        };
        // An operator with a part on one side only is a sign, as in `-1`, or a mark, as in
        // `10\times`.
        const single = class_source == .binary and !(operand_before and converter.operand_next());
        const class = if (single) .ordinary else class_source;
        try converter.space_before(class);
        try converter.italic_set(italic and !converter.inside(&.{ .upright, .bold, .operator }));
        try converter.symbol_add(value);
        converter.part_count(class);
        if (single and !operand_before) converter.before = .none;
    }

    /// Counts the part that was added to the innermost frame.
    fn part_count(converter: *Converter, class: Class) void {
        if (converter.frame_top()) |frame| {
            const argument = class == .open and converter.before == .operator;
            if (frame.parentheses == 0 and !argument) {
                // A fraction in a fraction or in a root always needs parentheses.
                frame.part_count += if (class == .fraction) 2 else 1;
            }
            if (class == .open) frame.parentheses += 1;
            if (class == .close) frame.parentheses -|= 1;
        }
        converter.before = class;
    }

    /// Whether an operator can apply to what follows it.
    fn operand_next(converter: *const Converter) bool {
        const rest = std.mem.trimStart(u8, converter.text[converter.position..], " ");
        if (rest.len == 0 or std.mem.indexOfScalar(u8, "})],;=<>/", rest[0]) != null) return false;
        // The minus in `10\times - 20\times` is an operator, and the one in `2 \times -1` a sign.
        if (std.mem.startsWith(u8, rest, "- ")) return false;
        if (std.mem.startsWith(u8, rest, "\\text{ ")) return false;
        if (rest[0] != '\\') return true;
        const name = command_name(rest[1..]);
        if (space_find(name) != null or std.mem.eql(u8, name, "right")) return false;
        const symbol = symbols.get(name) orelse return true;
        return symbol.class != .relation and symbol.class != .close;
    }

    /// Adds the space between the last part and one of this class. Scripts have less of it.
    fn space_before(converter: *Converter, class: Class) Error!void {
        const before = converter.before;
        if (converter.space_last or before == .none or before == .open) return;
        const spaced = switch (class) {
            .none, .close, .punctuation => false,
            .operator => true,
            .open => switch (before) {
                .relation, .binary, .punctuation, .fraction => true,
                else => false,
            },
            .ordinary => before != .ordinary and before != .close,
            .binary, .fraction => true,
            .relation => before != .relation,
        };
        const script = converter.inside(&.{ .subscript, .superscript });
        if (!spaced or (script and before != .operator and class != .operator)) return;
        try converter.space_add(" ");
    }

    fn inside(converter: *const Converter, kinds: []const Kind) bool {
        for (converter.frames[0..converter.frame_count]) |frame| {
            if (std.mem.indexOfScalar(Kind, kinds, frame.kind) != null) return true;
        }
        return false;
    }

    fn space_add(converter: *Converter, space: []const u8) Error!void {
        try converter.symbol_add(space);
        converter.space_last = true;
    }

    fn italic_set(converter: *Converter, italic: bool) Error!void {
        if (converter.italic == italic) return;
        converter.italic = italic;
        try converter.style_add(if (italic) .style_start else .style_end, .emphasis);
    }

    fn symbol_add(converter: *Converter, value: []const u8) Error!void {
        try converter.token_add(.{ .kind = .symbol, .start = 0, .end = 0, .destination = value });
        converter.space_last = false;
    }

    fn style_add(converter: *Converter, kind: @FieldType(Token, "kind"), style: Style) Error!void {
        try converter.token_add(.{ .kind = kind, .start = 0, .end = 0, .style = style });
    }

    fn token_add(converter: *Converter, token: Token) Error!void {
        if (converter.token_count == converter.tokens.len) return error.Unsupported;
        converter.tokens[converter.token_count] = token;
        converter.token_count += 1;
    }
};

/// The name of a command after its backslash: letters, or one other character.
fn command_name(rest: []const u8) []const u8 {
    var end: usize = 0;
    while (end < rest.len and std.ascii.isAlphabetic(rest[end])) end += 1;
    return rest[0..@max(end, @min(rest.len, 1))];
}

fn space_find(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "quad")) return "\u{2003}";
    if (std.mem.eql(u8, name, "qquad")) return "\u{2003}\u{2003}";
    if (name.len != 1) return null;
    if (name[0] == '!') return "";
    return if (std.mem.indexOfScalar(u8, " ,:;", name[0]) != null) " " else null;
}

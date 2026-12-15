package graphql

import "core:math"
import "core:strconv"
import "core:strings"

// ---------------------------------------------------------------------------
// AST (private)
// ---------------------------------------------------------------------------

@(private)
Ast_Kind :: enum u8 {
	Var,
	Null,
	Bool,
	Int,
	Float,
	String,
	Enum,
	List,
	Object,
}

@(private)
Ast_Value :: struct {
	kind:   Ast_Kind,
	b:      bool,
	i:      i64,
	f:      f64,
	s:      string, // String, Enum, Var name
	items:  []Ast_Value,
	fields: []Ast_Field,
}

@(private)
Ast_Field :: struct {
	name:  string,
	value: Ast_Value,
}

@(private)
Ast_Arg :: struct {
	name:  string,
	value: Ast_Value,
}

@(private)
Ast_Dir :: struct {
	name: string, // "skip" or "include"
	args: []Ast_Arg,
}

@(private)
Sel_Kind :: enum u8 {
	Field,
	Spread,
	Inline,
}

@(private)
Ast_Sel :: struct {
	kind:     Sel_Kind,
	alias:    string,
	has_alias: bool,
	name:     string, // field name or fragment name
	cond:     string, // inline fragment type condition
	has_cond: bool,
	args:     []Ast_Arg,
	dirs:     []Ast_Dir,
	sels:     []Ast_Sel,
	has_set:  bool,
}

// Parsed type reference.
@(private)
Ast_Type :: struct {
	name: string,
	wrap: []Wrapper,
}

@(private)
Ast_Var :: struct {
	name:        string,
	type:        Ast_Type,
	default:     Ast_Value,
	has_default: bool,
}

@(private)
Ast_Op :: struct {
	kind:     Op_Kind,
	name:     string,
	has_name: bool,
	vars:     []Ast_Var,
	has_dirs: bool,
	sels:     []Ast_Sel,
}

@(private)
Ast_Fragment :: struct {
	name:     string,
	cond:     string,
	has_dirs: bool,
	sels:     []Ast_Sel,
}

@(private)
Ast_Doc :: struct {
	ops:       []Ast_Op,
	fragments: []Ast_Fragment,
}

// ---------------------------------------------------------------------------
// Lexer
// ---------------------------------------------------------------------------

@(private)
Tok_Kind :: enum u8 {
	Eof,
	Bang,
	Dollar,
	Amp,
	Paren_L,
	Paren_R,
	Spread,
	Colon,
	Eq,
	At,
	Brack_L,
	Brack_R,
	Brace_L,
	Brace_R,
	Pipe,
	Name,
	Int,
	Float,
	String,
}

@(private)
Token :: struct {
	kind: Tok_Kind,
	text: string, // slice of the source
}

@(private)
is_name_start :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_'
}

@(private)
is_name_cont :: proc(b: u8) -> bool {
	return is_name_start(b) || is_digit(b)
}

@(private)
lex :: proc(c: ^Ctx, src: string) -> (toks: []Token, ok: bool) {
	out := make([dynamic]Token)
	pos := 0
	n := len(src)
	// Optional BOM.
	if strings.has_prefix(src, "\xef\xbb\xbf") {
		pos = 3
	}
	for pos < n {
		if failed(c) {
			return nil, false
		}
		ch := src[pos]
		switch ch {
		case ' ', '\t', '\n', '\r', ',':
			pos += 1
			continue
		case '#':
			for pos < n && src[pos] != '\n' && src[pos] != '\r' {
				pos += 1
			}
			if !charge(c, .Tokens, 1) {
				return nil, false
			}
			continue
		}
		if !charge(c, .Tokens, 1) {
			return nil, false
		}
		start := pos
		kind: Tok_Kind
		switch {
		case ch == '!': kind = .Bang; pos += 1
		case ch == '$': kind = .Dollar; pos += 1
		case ch == '&': kind = .Amp; pos += 1
		case ch == '(': kind = .Paren_L; pos += 1
		case ch == ')': kind = .Paren_R; pos += 1
		case ch == ':': kind = .Colon; pos += 1
		case ch == '=': kind = .Eq; pos += 1
		case ch == '@': kind = .At; pos += 1
		case ch == '[': kind = .Brack_L; pos += 1
		case ch == ']': kind = .Brack_R; pos += 1
		case ch == '{': kind = .Brace_L; pos += 1
		case ch == '}': kind = .Brace_R; pos += 1
		case ch == '|': kind = .Pipe; pos += 1
		case ch == '.':
			if pos + 2 < n && src[pos + 1] == '.' && src[pos + 2] == '.' {
				kind = .Spread
				pos += 3
			} else {
				return nil, fail(c, .Syntax)
			}
		case is_name_start(ch):
			kind = .Name
			for pos < n && is_name_cont(src[pos]) {
				pos += 1
			}
		case ch == '-' || is_digit(ch):
			kind = .Int
			if ch == '-' {
				pos += 1
			}
			if pos >= n || !is_digit(src[pos]) {
				return nil, fail(c, .Syntax)
			}
			if src[pos] == '0' {
				pos += 1
				if pos < n && is_digit(src[pos]) {
					return nil, fail(c, .Syntax)
				}
			} else {
				for pos < n && is_digit(src[pos]) {
					pos += 1
				}
			}
			if pos < n && src[pos] == '.' {
				kind = .Float
				pos += 1
				if pos >= n || !is_digit(src[pos]) {
					return nil, fail(c, .Syntax)
				}
				for pos < n && is_digit(src[pos]) {
					pos += 1
				}
			}
			if pos < n && (src[pos] == 'e' || src[pos] == 'E') {
				kind = .Float
				pos += 1
				if pos < n && (src[pos] == '+' || src[pos] == '-') {
					pos += 1
				}
				if pos >= n || !is_digit(src[pos]) {
					return nil, fail(c, .Syntax)
				}
				for pos < n && is_digit(src[pos]) {
					pos += 1
				}
			}
			if pos < n && (is_name_start(src[pos]) || src[pos] == '.') {
				return nil, fail(c, .Syntax)
			}
		case ch == '"':
			if strings.has_prefix(src[pos:], "\"\"\"") {
				return nil, fail(c, .Unsupported)
			}
			kind = .String
			pos += 1
			closed := false
			for pos < n {
				b := src[pos]
				if b == '"' {
					pos += 1
					closed = true
					break
				}
				if b == '\n' || b == '\r' {
					return nil, fail(c, .Syntax)
				}
				if b == '\\' {
					if pos + 1 >= n {
						return nil, fail(c, .Syntax)
					}
					e := src[pos + 1]
					switch e {
					case '"', '\\', '/', 'b', 'f', 'n', 'r', 't': pos += 2
					case 'u':
						if _, hok := hex4(src[pos + 2:]); !hok {
							return nil, fail(c, .Syntax)
						}
						pos += 6
					case: return nil, fail(c, .Syntax)
					}
					continue
				}
				pos += 1
			}
			if !closed {
				return nil, fail(c, .Syntax)
			}
		case:
			return nil, fail(c, .Syntax)
		}
		append(&out, Token{kind, src[start:pos]})
	}
	append(&out, Token{.Eof, ""})
	if failed(c) {
		return nil, false
	}
	return out[:], true
}

// Decodes a lexed string literal (quotes included) into its value.
@(private)
decode_gql_string :: proc(c: ^Ctx, lit: string) -> (string, bool) {
	body := lit[1:len(lit) - 1]
	if strings.index_byte(body, '\\') < 0 {
		return body, true
	}
	sb := strings.builder_make_len_cap(0, len(body))
	i := 0
	for i < len(body) {
		ch := body[i]
		if ch != '\\' {
			strings.write_byte(&sb, ch)
			i += 1
			continue
		}
		e := body[i + 1]
		i += 2
		switch e {
		case '"': strings.write_byte(&sb, '"')
		case '\\': strings.write_byte(&sb, '\\')
		case '/': strings.write_byte(&sb, '/')
		case 'b': strings.write_byte(&sb, 8)
		case 'f': strings.write_byte(&sb, 12)
		case 'n': strings.write_byte(&sb, '\n')
		case 'r': strings.write_byte(&sb, '\r')
		case 't': strings.write_byte(&sb, '\t')
		case 'u':
			r, _ := hex4(body[i:])
			i += 4
			if r >= 0xD800 && r <= 0xDBFF {
				if i + 6 > len(body) || body[i] != '\\' || body[i + 1] != 'u' {
					return "", fail(c, .Syntax)
				}
				lo, ok := hex4(body[i + 2:])
				if !ok || lo < 0xDC00 || lo > 0xDFFF {
					return "", fail(c, .Syntax)
				}
				i += 6
				r = 0x10000 + ((r - 0xD800) << 10) + (lo - 0xDC00)
			} else if r >= 0xDC00 && r <= 0xDFFF {
				return "", fail(c, .Syntax)
			}
			strings.write_rune(&sb, rune(r))
		}
	}
	return strings.to_string(sb), !failed(c)
}

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

@(private)
Parser :: struct {
	c:    ^Ctx,
	toks: []Token,
	pos:  int,
}

@(private)
peek :: proc(p: ^Parser) -> Token {return p.toks[p.pos]}

@(private)
advance :: proc(p: ^Parser) -> Token {
	t := p.toks[p.pos]
	if t.kind != .Eof {
		p.pos += 1
	}
	return t
}

@(private)
expect :: proc(p: ^Parser, k: Tok_Kind) -> (Token, bool) {
	if p.toks[p.pos].kind != k {
		return {}, fail(p.c, .Syntax)
	}
	return advance(p), true
}

@(private)
peek_is_name :: proc(p: ^Parser, s: string) -> bool {
	t := p.toks[p.pos]
	return t.kind == .Name && t.text == s
}

@(private)
SDL_WORDS :: [?]string{"schema", "type", "interface", "union", "enum", "input", "scalar", "directive", "extend"}

@(private)
parse_document :: proc(c: ^Ctx, toks: []Token) -> (doc: Ast_Doc, ok: bool) {
	p := Parser{c, toks, 0}
	ops := make([dynamic]Ast_Op)
	frags := make([dynamic]Ast_Fragment)
	for peek(&p).kind != .Eof {
		if failed(c) {
			return {}, false
		}
		t := peek(&p)
		if t.kind == .Brace_L {
			sels, sok := parse_selection_set(&p, 1)
			if !sok {
				return {}, false
			}
			append(&ops, Ast_Op{kind = .Query, sels = sels})
			continue
		}
		if t.kind != .Name {
			return {}, fail(c, .Syntax)
		}
		switch t.text {
		case "query", "mutation":
			op, ook := parse_operation(&p)
			if !ook {
				return {}, false
			}
			append(&ops, op)
		case "subscription":
			return {}, fail(c, .Unsupported)
		case "fragment":
			f, fok := parse_fragment(&p)
			if !fok {
				return {}, false
			}
			append(&frags, f)
		case:
			for w in SDL_WORDS {
				if t.text == w {
					return {}, fail(c, .Unsupported)
				}
			}
			return {}, fail(c, .Syntax)
		}
	}
	if failed(c) {
		return {}, false
	}
	return Ast_Doc{ops[:], frags[:]}, true
}

@(private)
parse_operation :: proc(p: ^Parser) -> (op: Ast_Op, ok: bool) {
	kw := advance(p)
	op.kind = kw.text == "query" ? .Query : .Mutation
	if peek(p).kind == .Name {
		op.name = advance(p).text
		op.has_name = true
	}
	if peek(p).kind == .Paren_L {
		advance(p)
		vars := make([dynamic]Ast_Var)
		for {
			if failed(p.c) {
				return {}, false
			}
			if !within(p.c, .Container_Entries, len(vars) + 1, p.c.limits.container_entries) {
				return {}, false
			}
			if _, dok := expect(p, .Dollar); !dok {
				return {}, false
			}
			nt, nok := expect(p, .Name)
			if !nok {
				return {}, false
			}
			if _, cok := expect(p, .Colon); !cok {
				return {}, false
			}
			ty, tok := parse_type(p)
			if !tok {
				return {}, false
			}
			v := Ast_Var {
				name = nt.text,
				type = ty,
			}
			if peek(p).kind == .Eq {
				advance(p)
				val, vok := parse_value(p, 1)
				if !vok {
					return {}, false
				}
				v.default = val
				v.has_default = true
			}
			if peek(p).kind == .At {
				dirs, dok := parse_directives(p)
				if !dok {
					return {}, false
				}
				_ = dirs
				return {}, fail(p.c, .Validation)
			}
			append(&vars, v)
			if peek(p).kind == .Paren_R {
				advance(p)
				break
			}
		}
		op.vars = vars[:]
	}
	if peek(p).kind == .At {
		_, dok := parse_directives(p)
		if !dok {
			return {}, false
		}
		return {}, fail(p.c, .Validation)
	}
	sels, sok := parse_selection_set(p, 1)
	if !sok {
		return {}, false
	}
	op.sels = sels
	return op, true
}

@(private)
parse_fragment :: proc(p: ^Parser) -> (f: Ast_Fragment, ok: bool) {
	advance(p)
	nt, nok := expect(p, .Name)
	if !nok || nt.text == "on" {
		return {}, fail(p.c, .Syntax)
	}
	if !peek_is_name(p, "on") {
		return {}, fail(p.c, .Syntax)
	}
	advance(p)
	ct, cok := expect(p, .Name)
	if !cok {
		return {}, false
	}
	if peek(p).kind == .At {
		if _, dok := parse_directives(p); !dok {
			return {}, false
		}
		return {}, fail(p.c, .Validation)
	}
	sels, sok := parse_selection_set(p, 1)
	if !sok {
		return {}, false
	}
	return Ast_Fragment{name = nt.text, cond = ct.text, sels = sels}, true
}

@(private)
parse_type :: proc(p: ^Parser) -> (t: Ast_Type, ok: bool) {
	// Count the opening brackets, then the name, then the closers; each closer
	// may be followed by '!' which makes that list level non-null.
	depth := 0
	for peek(p).kind == .Brack_L {
		advance(p)
		depth += 1
		if !within(p.c, .Depth, depth, p.c.limits.depth) {
			return {}, false
		}
	}
	nt, nok := expect(p, .Name)
	if !nok {
		return {}, false
	}
	// Build suffix: after the name an optional '!' wraps the name; then each
	// ']' closes one list and may be followed by '!' wrapping that list.
	// Collect, innermost first, which levels are non-null.
	inner_nn := false
	if peek(p).kind == .Bang {
		advance(p)
		inner_nn = true
	}
	level_nn := make([dynamic]bool, 0, depth)
	for _ in 0 ..< depth {
		if _, cok := expect(p, .Brack_R); !cok {
			return {}, false
		}
		nn := false
		if peek(p).kind == .Bang {
			advance(p)
			nn = true
		}
		append(&level_nn, nn)
	}
	// Assemble outermost-first. level_nn[depth-1] belongs to the outermost list.
	out := make([dynamic]Wrapper)
	for i := depth - 1; i >= 0; i -= 1 {
		if level_nn[i] {
			append(&out, Wrapper.Non_Null)
		}
		append(&out, Wrapper.List)
	}
	if inner_nn {
		append(&out, Wrapper.Non_Null)
	}
	return Ast_Type{nt.text, out[:]}, !failed(p.c)
}

@(private)
parse_directives :: proc(p: ^Parser) -> (dirs: []Ast_Dir, ok: bool) {
	out := make([dynamic]Ast_Dir)
	for peek(p).kind == .At {
		advance(p)
		nt, nok := expect(p, .Name)
		if !nok {
			return nil, false
		}
		if nt.text != "skip" && nt.text != "include" {
			return nil, fail(p.c, .Unsupported)
		}
		d := Ast_Dir {
			name = nt.text,
		}
		if peek(p).kind == .Paren_L {
			args, aok := parse_arguments(p)
			if !aok {
				return nil, false
			}
			d.args = args
		}
		append(&out, d)
		if failed(p.c) {
			return nil, false
		}
	}
	return out[:], true
}

@(private)
parse_arguments :: proc(p: ^Parser) -> (args: []Ast_Arg, ok: bool) {
	advance(p) // (
	out := make([dynamic]Ast_Arg)
	for {
		if failed(p.c) {
			return nil, false
		}
		if !within(p.c, .Container_Entries, len(out) + 1, p.c.limits.container_entries) {
			return nil, false
		}
		nt, nok := expect(p, .Name)
		if !nok {
			return nil, false
		}
		if _, cok := expect(p, .Colon); !cok {
			return nil, false
		}
		v, vok := parse_value(p, 1)
		if !vok {
			return nil, false
		}
		append(&out, Ast_Arg{nt.text, v})
		if peek(p).kind == .Paren_R {
			advance(p)
			break
		}
	}
	return out[:], true
}

@(private)
parse_value :: proc(p: ^Parser, depth: int) -> (v: Ast_Value, ok: bool) {
	if !within(p.c, .Depth, depth, p.c.limits.depth) || failed(p.c) {
		return {}, false
	}
	t := advance(p)
	switch t.kind {
	case .Dollar:
		nt, nok := expect(p, .Name)
		if !nok {
			return {}, false
		}
		return Ast_Value{kind = .Var, s = nt.text}, true
	case .Int:
		if !charge(p.c, .Input_Nodes, 1) {
			return {}, false
		}
		i, iok := strconv.parse_i64_of_base(t.text, 10)
		if !iok {
			// Beyond i64: keep as a float so coercion rejects it for Int.
			f, fok := strconv.parse_f64(t.text)
			if !fok || math.is_inf(f) {
				return {}, fail(p.c, .Coercion)
			}
			return Ast_Value{kind = .Float, f = f}, true
		}
		return Ast_Value{kind = .Int, i = i}, true
	case .Float:
		if !charge(p.c, .Input_Nodes, 1) {
			return {}, false
		}
		f, fok := strconv.parse_f64(t.text)
		if !fok || math.is_inf(f) || math.is_nan(f) {
			return {}, fail(p.c, .Coercion)
		}
		return Ast_Value{kind = .Float, f = f}, true
	case .String:
		if !charge(p.c, .Input_Nodes, 1) {
			return {}, false
		}
		s, sok := decode_gql_string(p.c, t.text)
		if !sok {
			return {}, false
		}
		return Ast_Value{kind = .String, s = s}, true
	case .Name:
		if !charge(p.c, .Input_Nodes, 1) {
			return {}, false
		}
		switch t.text {
		case "true": return Ast_Value{kind = .Bool, b = true}, true
		case "false": return Ast_Value{kind = .Bool, b = false}, true
		case "null": return Ast_Value{kind = .Null}, true
		}
		return Ast_Value{kind = .Enum, s = t.text}, true
	case .Brack_L:
		if !charge(p.c, .Input_Nodes, 1) {
			return {}, false
		}
		items := make([dynamic]Ast_Value)
		for peek(p).kind != .Brack_R {
			if failed(p.c) || peek(p).kind == .Eof {
				return {}, fail(p.c, .Syntax)
			}
			if !within(p.c, .Container_Entries, len(items) + 1, p.c.limits.container_entries) {
				return {}, false
			}
			item, iok := parse_value(p, depth + 1)
			if !iok {
				return {}, false
			}
			append(&items, item)
		}
		advance(p)
		return Ast_Value{kind = .List, items = items[:]}, true
	case .Brace_L:
		if !charge(p.c, .Input_Nodes, 1) {
			return {}, false
		}
		fields := make([dynamic]Ast_Field)
		for peek(p).kind != .Brace_R {
			if failed(p.c) || peek(p).kind == .Eof {
				return {}, fail(p.c, .Syntax)
			}
			if !within(p.c, .Container_Entries, len(fields) + 1, p.c.limits.container_entries) {
				return {}, false
			}
			nt, nok := expect(p, .Name)
			if !nok {
				return {}, false
			}
			if _, cok := expect(p, .Colon); !cok {
				return {}, false
			}
			item, iok := parse_value(p, depth + 1)
			if !iok {
				return {}, false
			}
			append(&fields, Ast_Field{nt.text, item})
		}
		advance(p)
		return Ast_Value{kind = .Object, fields = fields[:]}, true
	case .Eof, .Bang, .Amp, .Paren_L, .Paren_R, .Spread, .Colon, .Eq, .At, .Brack_R, .Brace_R, .Pipe:
		return {}, fail(p.c, .Syntax)
	}
	return {}, fail(p.c, .Syntax)
}

@(private)
parse_selection_set :: proc(p: ^Parser, depth: int) -> (sels: []Ast_Sel, ok: bool) {
	if !within(p.c, .Depth, depth, p.c.limits.depth) {
		return nil, false
	}
	if _, bok := expect(p, .Brace_L); !bok {
		return nil, false
	}
	out := make([dynamic]Ast_Sel)
	for {
		if failed(p.c) {
			return nil, false
		}
		if !charge(p.c, .Sel_Src, 1) {
			return nil, false
		}
		s: Ast_Sel
		t := peek(p)
		if t.kind == .Spread {
			advance(p)
			nt := peek(p)
			if nt.kind == .Name && nt.text != "on" {
				advance(p)
				s.kind = .Spread
				s.name = nt.text
				dirs, dok := parse_directives(p)
				if !dok {
					return nil, false
				}
				s.dirs = dirs
			} else {
				s.kind = .Inline
				if nt.kind == .Name {
					advance(p)
					ct, cok := expect(p, .Name)
					if !cok {
						return nil, false
					}
					s.cond = ct.text
					s.has_cond = true
				}
				dirs, dok := parse_directives(p)
				if !dok {
					return nil, false
				}
				s.dirs = dirs
				children, cok := parse_selection_set(p, depth + 1)
				if !cok {
					return nil, false
				}
				s.sels = children
				s.has_set = true
			}
		} else if t.kind == .Name {
			advance(p)
			s.kind = .Field
			name := t.text
			if peek(p).kind == .Colon {
				advance(p)
				nt, nok := expect(p, .Name)
				if !nok {
					return nil, false
				}
				s.alias = name
				s.has_alias = true
				name = nt.text
				if !charge(p.c, .Alias_Src, 1) {
					return nil, false
				}
				if strings.has_prefix(s.alias, "__") {
					return nil, fail(p.c, .Unsupported)
				}
			}
			if strings.has_prefix(name, "__") {
				return nil, fail(p.c, .Unsupported)
			}
			s.name = name
			if peek(p).kind == .Paren_L {
				args, aok := parse_arguments(p)
				if !aok {
					return nil, false
				}
				s.args = args
			}
			dirs, dok := parse_directives(p)
			if !dok {
				return nil, false
			}
			s.dirs = dirs
			if peek(p).kind == .Brace_L {
				children, cok := parse_selection_set(p, depth + 1)
				if !cok {
					return nil, false
				}
				s.sels = children
				s.has_set = true
			}
		} else {
			return nil, fail(p.c, .Syntax)
		}
		append(&out, s)
		if peek(p).kind == .Brace_R {
			advance(p)
			break
		}
	}
	return out[:], !failed(p.c)
}

package graphql

import "core:math"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// ---------------------------------------------------------------------------
// Strict JSON envelope decoder
// ---------------------------------------------------------------------------

@(private)
Json :: struct {
	c:   ^Ctx,
	s:   string,
	pos: int,
}

@(private)
json_ws :: proc(p: ^Json) {
	for p.pos < len(p.s) {
		switch p.s[p.pos] {
		case ' ', '\t', '\n', '\r': p.pos += 1
		case: return
		}
	}
}

@(private)
hex4 :: proc(s: string) -> (r: u32, ok: bool) {
	if len(s) < 4 {
		return 0, false
	}
	for i in 0 ..< 4 {
		ch := s[i]
		d: u32
		switch ch {
		case '0' ..= '9': d = u32(ch - '0')
		case 'a' ..= 'f': d = u32(ch - 'a') + 10
		case 'A' ..= 'F': d = u32(ch - 'A') + 10
		case: return 0, false
		}
		r = r * 16 + d
	}
	return r, true
}

// Decodes the body of a JSON-style string whose opening quote is at p.pos.
// Borrows from the input when no escape is present.
@(private)
json_string :: proc(p: ^Json) -> (string, bool) {
	if p.pos >= len(p.s) || p.s[p.pos] != '"' {
		return "", fail(p.c, .Bad_Request)
	}
	p.pos += 1
	start := p.pos
	for p.pos < len(p.s) {
		ch := p.s[p.pos]
		if ch == '"' {
			out := p.s[start:p.pos]
			p.pos += 1
			return out, true
		}
		if ch < 0x20 {
			return "", fail(p.c, .Bad_Request)
		}
		if ch == '\\' {
			break
		}
		p.pos += 1
	}
	if p.pos >= len(p.s) {
		return "", fail(p.c, .Bad_Request)
	}
	// Slow path with escapes.
	sb := strings.builder_make_len_cap(0, p.pos - start + 16)
	strings.write_string(&sb, p.s[start:p.pos])
	for p.pos < len(p.s) {
		ch := p.s[p.pos]
		switch {
		case ch == '"':
			p.pos += 1
			return strings.to_string(sb), !failed(p.c)
		case ch < 0x20:
			return "", fail(p.c, .Bad_Request)
		case ch == '\\':
			p.pos += 1
			if p.pos >= len(p.s) {
				return "", fail(p.c, .Bad_Request)
			}
			e := p.s[p.pos]
			p.pos += 1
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
				r, ok := hex4(p.s[p.pos:])
				if !ok {
					return "", fail(p.c, .Bad_Request)
				}
				p.pos += 4
				if r >= 0xD800 && r <= 0xDBFF {
					if p.pos + 6 > len(p.s) || p.s[p.pos] != '\\' || p.s[p.pos + 1] != 'u' {
						return "", fail(p.c, .Bad_Request)
					}
					lo, ok2 := hex4(p.s[p.pos + 2:])
					if !ok2 || lo < 0xDC00 || lo > 0xDFFF {
						return "", fail(p.c, .Bad_Request)
					}
					p.pos += 6
					r = 0x10000 + ((r - 0xD800) << 10) + (lo - 0xDC00)
				} else if r >= 0xDC00 && r <= 0xDFFF {
					return "", fail(p.c, .Bad_Request)
				}
				strings.write_rune(&sb, rune(r))
			case: return "", fail(p.c, .Bad_Request)
			}
		case:
			strings.write_byte(&sb, ch)
			p.pos += 1
		}
	}
	return "", fail(p.c, .Bad_Request)
}

@(private)
is_digit :: proc(b: u8) -> bool {return b >= '0' && b <= '9'}

@(private)
json_number :: proc(p: ^Json) -> (Value, bool) {
	start := p.pos
	s := p.s
	if p.pos < len(s) && s[p.pos] == '-' {
		p.pos += 1
	}
	if p.pos >= len(s) || !is_digit(s[p.pos]) {
		return {}, fail(p.c, .Bad_Request)
	}
	if s[p.pos] == '0' {
		p.pos += 1
	} else {
		for p.pos < len(s) && is_digit(s[p.pos]) {
			p.pos += 1
		}
	}
	is_float := false
	if p.pos < len(s) && s[p.pos] == '.' {
		is_float = true
		p.pos += 1
		if p.pos >= len(s) || !is_digit(s[p.pos]) {
			return {}, fail(p.c, .Bad_Request)
		}
		for p.pos < len(s) && is_digit(s[p.pos]) {
			p.pos += 1
		}
	}
	if p.pos < len(s) && (s[p.pos] == 'e' || s[p.pos] == 'E') {
		is_float = true
		p.pos += 1
		if p.pos < len(s) && (s[p.pos] == '+' || s[p.pos] == '-') {
			p.pos += 1
		}
		if p.pos >= len(s) || !is_digit(s[p.pos]) {
			return {}, fail(p.c, .Bad_Request)
		}
		for p.pos < len(s) && is_digit(s[p.pos]) {
			p.pos += 1
		}
	}
	text := s[start:p.pos]
	if !is_float {
		if i, ok := strconv.parse_i64_of_base(text, 10); ok {
			return v_int(i), true
		}
	}
	f, ok := strconv.parse_f64(text)
	if !ok || math.is_inf(f) || math.is_nan(f) {
		return {}, fail(p.c, .Bad_Request)
	}
	return v_float(f), true
}

// Parses any JSON value. `depth` is this value's depth (first node is 1).
// `charge_nodes` charges each node against input_value_nodes.
@(private)
json_value :: proc(p: ^Json, depth: int, charge_nodes: bool) -> (Value, bool) {
	if !within(p.c, .Depth, depth, p.c.limits.depth) {
		return {}, false
	}
	if charge_nodes && !charge(p.c, .Input_Nodes, 1) {
		return {}, false
	}
	json_ws(p)
	if failed(p.c) || p.pos >= len(p.s) {
		return {}, fail(p.c, .Bad_Request)
	}
	ch := p.s[p.pos]
	switch {
	case ch == '{':
		p.pos += 1
		fields := make([dynamic]Field_Value)
		json_ws(p)
		if p.pos < len(p.s) && p.s[p.pos] == '}' {
			p.pos += 1
			return v_obj(fields[:]), !failed(p.c)
		}
		for {
			json_ws(p)
			if !within(p.c, .Container_Entries, len(fields) + 1, p.c.limits.container_entries) {
				return {}, false
			}
			key, ok := json_string(p)
			if !ok {
				return {}, false
			}
			for f in fields {
				if f.name == key {
					return {}, fail(p.c, .Bad_Request)
				}
			}
			json_ws(p)
			if p.pos >= len(p.s) || p.s[p.pos] != ':' {
				return {}, fail(p.c, .Bad_Request)
			}
			p.pos += 1
			val: Value
			val, ok = json_value(p, depth + 1, charge_nodes)
			if !ok {
				return {}, false
			}
			append(&fields, Field_Value{key, val})
			json_ws(p)
			if p.pos >= len(p.s) {
				return {}, fail(p.c, .Bad_Request)
			}
			if p.s[p.pos] == ',' {
				p.pos += 1
				continue
			}
			if p.s[p.pos] == '}' {
				p.pos += 1
				return v_obj(fields[:]), !failed(p.c)
			}
			return {}, fail(p.c, .Bad_Request)
		}
	case ch == '[':
		p.pos += 1
		items := make([dynamic]Value)
		json_ws(p)
		if p.pos < len(p.s) && p.s[p.pos] == ']' {
			p.pos += 1
			return v_list(items[:]), !failed(p.c)
		}
		for {
			if !within(p.c, .Container_Entries, len(items) + 1, p.c.limits.container_entries) {
				return {}, false
			}
			val, ok := json_value(p, depth + 1, charge_nodes)
			if !ok {
				return {}, false
			}
			append(&items, val)
			json_ws(p)
			if p.pos >= len(p.s) {
				return {}, fail(p.c, .Bad_Request)
			}
			if p.s[p.pos] == ',' {
				p.pos += 1
				continue
			}
			if p.s[p.pos] == ']' {
				p.pos += 1
				return v_list(items[:]), !failed(p.c)
			}
			return {}, fail(p.c, .Bad_Request)
		}
	case ch == '"':
		s, ok := json_string(p)
		return v_str(s), ok
	case ch == 't':
		if strings.has_prefix(p.s[p.pos:], "true") {
			p.pos += 4
			return v_bool(true), true
		}
	case ch == 'f':
		if strings.has_prefix(p.s[p.pos:], "false") {
			p.pos += 5
			return v_bool(false), true
		}
	case ch == 'n':
		if strings.has_prefix(p.s[p.pos:], "null") {
			p.pos += 4
			return v_null(), true
		}
	case ch == '-' || is_digit(ch):
		return json_number(p)
	}
	return {}, fail(p.c, .Bad_Request)
}

@(private)
Envelope :: struct {
	query:        string,
	operation:    string,
	has_operation: bool,
	variables:    Value, // Object or Absent
}

@(private)
decode_envelope :: proc(c: ^Ctx, body: string) -> (env: Envelope, ok: bool) {
	if !within(c, .Body_Bytes, len(body), c.limits.body_bytes) {
		return {}, false
	}
	if !utf8.valid_string(body) {
		return {}, fail(c, .Bad_Request)
	}
	p := Json{c, body, 0}
	json_ws(&p)
	if p.pos >= len(body) || body[p.pos] != '{' {
		return {}, fail(c, .Bad_Request)
	}
	p.pos += 1
	seen_query, seen_op, seen_vars: bool
	json_ws(&p)
	if p.pos < len(body) && body[p.pos] == '}' {
		return {}, fail(c, .Bad_Request)
	}
	count := 0
	for {
		json_ws(&p)
		key, kok := json_string(&p)
		if !kok {
			return {}, false
		}
		json_ws(&p)
		if p.pos >= len(body) || body[p.pos] != ':' {
			return {}, fail(c, .Bad_Request)
		}
		p.pos += 1
		json_ws(&p)
		count += 1
		switch key {
		case "query":
			if seen_query {
				return {}, fail(c, .Bad_Request)
			}
			seen_query = true
			s, sok := json_string(&p)
			if !sok {
				return {}, false
			}
			env.query = s
		case "operationName":
			if seen_op {
				return {}, fail(c, .Bad_Request)
			}
			seen_op = true
			if strings.has_prefix(body[p.pos:], "null") {
				p.pos += 4
			} else {
				s, sok := json_string(&p)
				if !sok {
					return {}, false
				}
				env.operation = s
				env.has_operation = true
			}
		case "variables":
			if seen_vars {
				return {}, fail(c, .Bad_Request)
			}
			seen_vars = true
			if strings.has_prefix(body[p.pos:], "null") {
				p.pos += 4
			} else {
				if p.pos >= len(body) || body[p.pos] != '{' {
					return {}, fail(c, .Bad_Request)
				}
				// The variables map is a structural level; each value starts at depth 1.
				p.pos += 1
				fields := make([dynamic]Field_Value)
				json_ws(&p)
				if p.pos < len(body) && body[p.pos] == '}' {
					p.pos += 1
				} else {
					for {
						json_ws(&p)
						if !within(c, .Container_Entries, len(fields) + 1, c.limits.container_entries) {
							return {}, false
						}
						name, nok := json_string(&p)
						if !nok {
							return {}, false
						}
						for f in fields {
							if f.name == name {
								return {}, fail(c, .Bad_Request)
							}
						}
						json_ws(&p)
						if p.pos >= len(body) || body[p.pos] != ':' {
							return {}, fail(c, .Bad_Request)
						}
						p.pos += 1
						val, vok := json_value(&p, 1, true)
						if !vok {
							return {}, false
						}
						append(&fields, Field_Value{name, val})
						json_ws(&p)
						if p.pos >= len(body) {
							return {}, fail(c, .Bad_Request)
						}
						if body[p.pos] == ',' {
							p.pos += 1
							continue
						}
						if body[p.pos] == '}' {
							p.pos += 1
							break
						}
						return {}, fail(c, .Bad_Request)
					}
				}
				env.variables = v_obj(fields[:])
			}
		case:
			return {}, fail(c, .Bad_Request)
		}
		json_ws(&p)
		if p.pos >= len(body) {
			return {}, fail(c, .Bad_Request)
		}
		if body[p.pos] == ',' {
			p.pos += 1
			continue
		}
		if body[p.pos] == '}' {
			p.pos += 1
			break
		}
		return {}, fail(c, .Bad_Request)
	}
	json_ws(&p)
	if p.pos != len(body) || !seen_query || failed(c) {
		return {}, fail(c, .Bad_Request)
	}
	return env, true
}

// ---------------------------------------------------------------------------
// Bounded output buffer and JSON encoding
// ---------------------------------------------------------------------------

@(private)
Out :: struct {
	data:  [dynamic]byte,
	limit: int,
	over:  bool, // response_bytes would be exceeded
	provisional: bool,
	oom: bool,
}

@(private)
out_put :: proc(o: ^Out, s: string) -> bool {
	if o.oom {return false}
	if o.over {
		return o.provisional
	}
	if o.limit < 0 || !budget_can_charge(u64(o.limit), u64(len(o.data)), u64(len(s))) {
		o.over = true
		return o.provisional
	}
	if _, err := append(&o.data, s); err != nil {
		o.oom = true
		return false
	}
	return true
}

@(private)
out_byte :: proc(o: ^Out, b: byte) -> bool {
	if o.oom {return false}
	if o.over {
		return o.provisional
	}
	if o.limit < 0 || !budget_can_charge(u64(o.limit), u64(len(o.data)), 1) {
		o.over = true
		return o.provisional
	}
	if _, err := append(&o.data, b); err != nil {
		o.oom = true
		return false
	}
	return true
}

@(private)
out_string :: proc(o: ^Out, s: string) -> bool {
	HEX := "0123456789abcdef"
	if !out_byte(o, '"') {
		return false
	}
	if o.over {return o.provisional}
	run := 0
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch >= 0x20 && ch != '"' && ch != '\\' {
			continue
		}
		if !out_put(o, s[run:i]) {
			return false
		}
		if o.over {return o.provisional}
		run = i + 1
		ok: bool
		switch ch {
		case '"': ok = out_put(o, "\\\"")
		case '\\': ok = out_put(o, "\\\\")
		case '\n': ok = out_put(o, "\\n")
		case '\r': ok = out_put(o, "\\r")
		case '\t': ok = out_put(o, "\\t")
		case:
			tmp := [6]byte{'\\', 'u', '0', '0', HEX[ch >> 4], HEX[ch & 15]}
			ok = out_put(o, string(tmp[:]))
		}
		if !ok {
			return false
		}
		if o.over {return o.provisional}
	}
	if !out_put(o, s[run:]) {
		return false
	}
	return out_byte(o, '"')
}

@(private)
out_int :: proc(o: ^Out, i: i64) -> bool {
	buf: [24]byte
	return out_put(o, strconv.write_int(buf[:], i, 10))
}

@(private)
out_float :: proc(o: ^Out, f: f64) -> bool {
	buf: [40]byte
	s := strconv.write_float(buf[:], f, 'g', -1, 64)
	return out_put(o, s)
}

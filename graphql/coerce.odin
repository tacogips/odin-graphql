package graphql

import "core:math"
import "core:strconv"
import "core:unicode/utf8"

// ---------------------------------------------------------------------------
// Schema lookups
// ---------------------------------------------------------------------------

// Mounted server: borrowed schema, host context and default limits.
Server :: struct {
	schema:    Schema,
	authorize: Authorize_Proc,
	host:      rawptr,
	limits:    Limits,
}

// A raw output depth allowance for a Query field with a true Boolean argument.
// Depth must be in 1..=MAX_DEPTH_LIMIT.
Root_Result_Depth :: struct {
	field:    string,
	argument: string,
	depth:    int,
}

// A frozen mount created by mount_with_result_depths. The host keeps its
// borrowed rules and schema immutable and their storage stable until the last
// synchronous use of any copy.
Result_Depth_Server :: struct {
	server: Server,
	rules:  []Root_Result_Depth,
}

@(private)
is_builtin_scalar :: proc(name: string) -> bool {
	switch name {
	case "Int", "Float", "String", "Boolean", "ID", "JSON": return true
	}
	return false
}

@(private)
find_type :: proc(s: ^Schema, name: string) -> (^Type_Def, bool) {
	for i in 0 ..< len(s.types) {
		if s.types[i].name == name {
			return &s.types[i], true
		}
	}
	return nil, false
}

@(private)
find_root :: proc(s: ^Schema, kind: Op_Kind, name: string) -> (^Root, bool) {
	roots := kind == .Query ? s.queries : s.mutations
	for i in 0 ..< len(roots) {
		if roots[i].name == name {
			return &roots[i], true
		}
	}
	return nil, false
}

@(private)
is_nn :: proc(t: Type_Ref) -> bool {return len(t.wrap) > 0 && t.wrap[0] == .Non_Null}

@(private)
strip_nn :: proc(t: Type_Ref) -> Type_Ref {
	if is_nn(t) {
		return Type_Ref{t.name, t.wrap[1:]}
	}
	return t
}

@(private)
is_list_type :: proc(t: Type_Ref) -> bool {return len(strip_nn(t).wrap) > 0}

// Element type of a (possibly non-null) list type.
@(private)
peel_list :: proc(t: Type_Ref) -> Type_Ref {
	s := strip_nn(t)
	return Type_Ref{s.name, s.wrap[1:]}
}

// ---------------------------------------------------------------------------
// Value helpers
// ---------------------------------------------------------------------------

@(private)
value_equal :: proc(a, b: Value) -> bool {
	if a.kind != b.kind {
		return false
	}
	switch a.kind {
	case .Absent, .Null: return true
	case .Bool: return a.b == b.b
	case .Int: return a.i == b.i
	case .Float: return a.f == b.f
	case .String, .Enum: return a.s == b.s
	case .List:
		if len(a.items) != len(b.items) {
			return false
		}
		for i in 0 ..< len(a.items) {
			if !value_equal(a.items[i], b.items[i]) {
				return false
			}
		}
		return true
	case .Object:
		if len(a.fields) != len(b.fields) {
			return false
		}
		for f in a.fields {
			o, ok := value_get(b, f.name)
			if !ok || !value_equal(f.value, o) {
				return false
			}
		}
		return true
	}
	return false
}

@(private)
count_nodes :: proc(v: Value) -> int {
	n := 1
	switch v.kind {
	case .List: for it in v.items {n += count_nodes(it)}
	case .Object: for f in v.fields {n += count_nodes(f.value)}
	case .Absent, .Null, .Bool, .Int, .Float, .String, .Enum:
	}
	return n
}

// ---------------------------------------------------------------------------
// Coercion
// ---------------------------------------------------------------------------

// Coerces `v` to input type `t`. `json_mode` selects JSON variable semantics
// (enums arrive as strings); otherwise enums are Enum values (literals and
// schema defaults). Failures record the first error in `c`.
@(private)
coerce_value :: proc(c: ^Ctx, srv: ^Server, v: Value, t: Type_Ref, json_mode: bool, depth: int) -> (Value, bool) {
	if !within(c, .Depth, depth, c.limits.depth) || failed(c) {
		return {}, false
	}
	nn := is_nn(t)
	if v.kind == .Absent || v.kind == .Null {
		if nn {
			return {}, fail(c, .Coercion)
		}
		return v_null(), true
	}
	inner := strip_nn(t)
	if len(inner.wrap) > 0 {
		elem := Type_Ref{inner.name, inner.wrap[1:]}
		if v.kind == .List {
			if !within(c, .Container_Entries, len(v.items), c.limits.container_entries) {
				return {}, false
			}
			items := make([]Value, len(v.items))
			if len(items) != len(v.items) {
				return {}, fail(c, .Internal)
			}
			for it, i in v.items {
				r, ok := coerce_value(c, srv, it, elem, json_mode, depth + 1)
				if !ok {
					return {}, false
				}
				items[i] = r
			}
			out := v_list(items)
			out.implicit_list = v.implicit_list
			return out, true
		}
		// Singleton to list.
		if !charge(c, .Input_Nodes, 1) {
			return {}, false
		}
		r, ok := coerce_value(c, srv, v, elem, json_mode, depth + 1)
		if !ok {
			return {}, false
		}
		items := make([]Value, 1)
		if len(items) != 1 {
			return {}, fail(c, .Internal)
		}
		items[0] = r
		out := v_list(items)
		out.implicit_list = true
		return out, true
	}
	switch inner.name {
	case "Int":
		if v.kind == .Int && v.i >= i64(min(i32)) && v.i <= i64(max(i32)) {
			return v, true
		}
		return {}, fail(c, .Coercion)
	case "Float":
		if v.kind == .Int {
			return v_float(f64(v.i)), true
		}
		if v.kind == .Float && !math.is_inf(v.f) && !math.is_nan(v.f) {
			return v, true
		}
		return {}, fail(c, .Coercion)
	case "String":
		if v.kind == .String {
			return v, true
		}
		return {}, fail(c, .Coercion)
	case "Boolean":
		if v.kind == .Bool {
			return v, true
		}
		return {}, fail(c, .Coercion)
	case "ID":
		if v.kind == .String {
			return v, true
		}
		if v.kind == .Int {
			buf: [24]byte
			s := strconv.write_int(buf[:], v.i, 10)
			return v_str(clone_string(s)), !failed(c)
		}
		return {}, fail(c, .Coercion)
	case "JSON":
		return coerce_json_any(c, v, depth)
	}
	td, found := find_type(&srv.schema, inner.name)
	if !found {
		return {}, fail(c, .Internal)
	}
	switch td.kind {
	case .Enum:
		ok_kind := json_mode ? v.kind == .String : v.kind == .Enum
		if ok_kind {
			for m in td.values {
				if m == v.s {
					return v_enum(v.s), true
				}
			}
		}
		return {}, fail(c, .Coercion)
	case .Input_Object:
		if v.kind != .Object {
			return {}, fail(c, .Coercion)
		}
		if !within(c, .Container_Entries, len(v.fields), c.limits.container_entries) {
			return {}, false
		}
		for f in v.fields {
			known := false
			for d in td.inputs {
				if d.name == f.name {
					known = true
					break
				}
			}
			if !known {
				return {}, fail(c, .Coercion)
			}
		}
		out := make([dynamic]Field_Value, 0, len(td.inputs))
		for d in td.inputs {
			sv, present := value_get(v, d.name)
			if present && sv.kind != .Absent {
				r, ok := coerce_value(c, srv, sv, d.type, json_mode, depth + 1)
				if !ok {
					return {}, false
				}
				append(&out, Field_Value{d.name, r})
			} else if d.has_default {
				if !charge(c, .Input_Nodes, count_nodes(d.default)) {
					return {}, false
				}
				r, ok := coerce_value(c, srv, d.default, d.type, false, depth + 1)
				if !ok {
					return {}, false
				}
				append(&out, Field_Value{d.name, r})
			} else if is_nn(d.type) {
				return {}, fail(c, .Coercion)
			}
		}
		if failed(c) {
			return {}, false
		}
		return v_obj(out[:]), true
	case .JSON_Object:
		if v.kind != .Object || !opaque_strict(c, v, depth) {
			return {}, fail(c, .Coercion)
		}
		return coerce_json_any(c, v, depth)
	case .Object:
	}
	return {}, fail(c, .Internal)
}

@(private)
clone_string :: proc(s: string) -> string {
	b := make([]byte, len(s))
	copy(b, s)
	return string(b)
}

// Opaque finite JSON-like value. Enum literals become strings.
@(private)
coerce_json_any :: proc(c: ^Ctx, v: Value, depth: int) -> (Value, bool) {
	if !within(c, .Depth, depth, c.limits.depth) {
		return {}, false
	}
	switch v.kind {
	case .Absent, .Null: return v_null(), true
	case .Bool, .Int, .String: return v, true
	case .Float:
		if math.is_inf(v.f) || math.is_nan(v.f) {
			return {}, fail(c, .Coercion)
		}
		return v, true
	case .Enum: return v_str(v.s), true
	case .List:
		items := make([]Value, len(v.items))
		if len(items) != len(v.items) {return {}, fail(c, .Internal)}
		for it, i in v.items {
			r, ok := coerce_json_any(c, it, depth + 1)
			if !ok {
				return {}, false
			}
			items[i] = r
		}
		out := v_list(items)
		out.implicit_list = v.implicit_list
		return out, !failed(c)
	case .Object:
		fields := make([]Field_Value, len(v.fields))
		if len(fields) != len(v.fields) {return {}, fail(c, .Internal)}
		for f, i in v.fields {
			r, ok := coerce_json_any(c, f.value, depth + 1)
			if !ok {
				return {}, false
			}
			fields[i] = Field_Value{f.name, r}
		}
		return v_obj(fields), !failed(c)
	}
	return {}, fail(c, .Coercion)
}

// What wire decoding guarantees but a host-built tree may lack, checked for
// object scalars: valid UTF-8, finite numbers and unique keys at every depth.
// Depth and container width are checked before descent and record their own
// Resource_Limit. A content violation only returns false, so the caller chooses
// the error. Allocates nothing.
@(private)
opaque_strict :: proc(c: ^Ctx, v: Value, depth: int) -> bool {
	if !within(c, .Depth, depth, c.limits.depth) {
		return false
	}
	switch v.kind {
	case .Absent, .Null, .Bool, .Int:
	case .Float:
		return !math.is_inf(v.f) && !math.is_nan(v.f)
	case .String, .Enum:
		return utf8.valid_string(v.s)
	case .List:
		if !within(c, .Container_Entries, len(v.items), c.limits.container_entries) {
			return false
		}
		for it in v.items {
			if !opaque_strict(c, it, depth + 1) {
				return false
			}
		}
	case .Object:
		if !within(c, .Container_Entries, len(v.fields), c.limits.container_entries) {
			return false
		}
		for f, i in v.fields {
			if !utf8.valid_string(f.name) {
				return false
			}
			for earlier in v.fields[:i] {
				if earlier.name == f.name {
					return false
				}
			}
			if !opaque_strict(c, f.value, depth + 1) {
				return false
			}
		}
	}
	return true
}

// Static variable-to-location compatibility.
@(private)
types_compatible :: proc(var: Type_Ref, var_nonnull_default: bool, loc: Type_Ref, loc_has_default: bool) -> bool {
	if is_nn(loc) && !is_nn(var) && !(var_nonnull_default || loc_has_default) {
		return false
	}
	v := strip_nn(var)
	l := strip_nn(loc)
	if len(l.wrap) > 0 {
		if len(v.wrap) == 0 {
			return false
		}
		return types_compatible(Type_Ref{v.name, v.wrap[1:]}, false, Type_Ref{l.name, l.wrap[1:]}, false)
	}
	if len(v.wrap) > 0 {
		return false
	}
	return v.name == l.name
}

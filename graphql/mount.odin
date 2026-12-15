package graphql

// Schema validation and server construction.

// Borrows `schema`, `host` and the callbacks until the last execute_json call.
// Validation scratch memory is released before returning.
mount :: proc(schema: Schema, authorize: Authorize_Proc, host: rawptr, limits: Limits) -> (srv: Server, err: Config_Error) {
	if validate_limits(limits) != .None {
		return {}, .Invalid_Limits
	}
	if authorize == nil {
		return {}, .No_Authorize
	}
	ra: Req_Arena
	req_arena_init(&ra, context.allocator)
	defer req_arena_destroy(&ra)
	context.allocator = req_arena_allocator(&ra)
	srv = Server {
		schema    = schema,
		authorize = authorize,
		host      = host,
		limits    = limits,
	}
	err = validate_schema(&srv)
	if ra.oom {
		return {}, .Out_Of_Memory
	}
	if err != .None {
		return {}, err
	}
	return srv, .None
}

@(private)
valid_name :: proc(s: string) -> bool {
	if len(s) == 0 || !is_name_start(s[0]) {
		return false
	}
	for i in 1 ..< len(s) {
		if !is_name_cont(s[i]) {
			return false
		}
	}
	return true
}

@(private)
check_name :: proc(s: string) -> Config_Error {
	if !valid_name(s) {
		return .Bad_Name
	}
	if len(s) >= 2 && s[0] == '_' && s[1] == '_' {
		return .Reserved_Name
	}
	return .None
}

@(private)
Type_Class :: enum u8 {
	None,
	Scalar,
	Enum,
	Object,
	Input,
}

@(private)
type_class :: proc(s: ^Schema, name: string) -> Type_Class {
	if is_builtin_scalar(name) {
		return .Scalar
	}
	td, found := find_type(s, name)
	if !found {
		return .None
	}
	switch td.kind {
	case .Object: return .Object
	case .Enum: return .Enum
	case .Input_Object: return .Input
	}
	return .None
}

@(private)
check_ref :: proc(srv: ^Server, t: Type_Ref, input: bool) -> Config_Error {
	lists := 0
	for i in 0 ..< len(t.wrap) {
		if t.wrap[i] == .List {
			lists += 1
		}
		if t.wrap[i] == .Non_Null && i > 0 && t.wrap[i - 1] == .Non_Null {
			return .Bad_Type_Ref
		}
	}
	if lists > srv.limits.depth || len(t.wrap) > 2 * srv.limits.depth + 1 {
		return .Bad_Type_Ref
	}
	cls := type_class(&srv.schema, t.name)
	switch cls {
	case .None: return .Bad_Type_Ref
	case .Scalar, .Enum: return .None
	case .Object: return input ? .Position_Mismatch : .None
	case .Input: return input ? .None : .Position_Mismatch
	}
	return .Bad_Type_Ref
}

@(private)
check_input_fields :: proc(srv: ^Server, fields: []Input_Field) -> Config_Error {
	for i in 0 ..< len(fields) {
		f := &fields[i]
		if e := check_name(f.name); e != .None {
			return e
		}
		for k in 0 ..< i {
			if fields[k].name == f.name {
				return .Duplicate
			}
		}
		if e := check_ref(srv, f.type, true); e != .None {
			return e
		}
	}
	return .None
}

@(private)
check_defaults :: proc(srv: ^Server, fields: []Input_Field) -> Config_Error {
	for f in fields {
		if !f.has_default {
			continue
		}
		if f.default.kind == .Absent {
			return .Bad_Default
		}
		c: Ctx
		ra := Req_Arena{}
		ctx_init(&c, srv.limits, &ra)
		if !charge(&c, .Input_Nodes, count_nodes(f.default)) {
			return .Bad_Default
		}
		if _, ok := coerce_value(&c, srv, f.default, f.type, false, 1); !ok {
			return .Bad_Default
		}
	}
	return .None
}

@(private)
validate_schema :: proc(srv: ^Server) -> Config_Error {
	s := &srv.schema
	if len(s.queries) == 0 {
		return .No_Query_Roots
	}
	// Type names.
	for i in 0 ..< len(s.types) {
		t := &s.types[i]
		if e := check_name(t.name); e != .None {
			return e
		}
		if is_builtin_scalar(t.name) || t.name == "Query" || t.name == "Mutation" {
			return .Reserved_Name
		}
		for k in 0 ..< i {
			if s.types[k].name == t.name {
				return .Duplicate
			}
		}
	}
	// Type bodies.
	for i in 0 ..< len(s.types) {
		t := &s.types[i]
		switch t.kind {
		case .Object:
			if len(t.fields) == 0 {
				return .Empty_Type
			}
			for k in 0 ..< len(t.fields) {
				f := &t.fields[k]
				if e := check_name(f.name); e != .None {
					return e
				}
				for j in 0 ..< k {
					if t.fields[j].name == f.name {
						return .Duplicate
					}
				}
				if e := check_ref(srv, f.type, false); e != .None {
					return e
				}
			}
		case .Input_Object:
			if len(t.inputs) == 0 {
				return .Empty_Type
			}
			if e := check_input_fields(srv, t.inputs); e != .None {
				return e
			}
		case .Enum:
			if len(t.values) == 0 {
				return .Empty_Type
			}
			for k in 0 ..< len(t.values) {
				v := t.values[k]
				if e := check_name(v); e != .None {
					return e
				}
				if v == "true" || v == "false" || v == "null" {
					return .Bad_Enum_Value
				}
				for j in 0 ..< k {
					if t.values[j] == v {
						return .Duplicate
					}
				}
			}
		}
	}
	// Roots.
	for kind in Op_Kind {
		roots := kind == .Query ? s.queries : s.mutations
		for i in 0 ..< len(roots) {
			r := &roots[i]
			if e := check_name(r.name); e != .None {
				return e
			}
			for k in 0 ..< i {
				if roots[k].name == r.name {
					return .Duplicate
				}
			}
			if r.resolve == nil {
				return .Missing_Resolver
			}
			if e := check_ref(srv, r.result, false); e != .None {
				return e
			}
			if e := check_input_fields(srv, r.args); e != .None {
				return e
			}
		}
	}
	// Defaults, after all references are known to resolve.
	for i in 0 ..< len(s.types) {
		if s.types[i].kind == .Input_Object {
			if e := check_defaults(srv, s.types[i].inputs); e != .None {
				return e
			}
		}
	}
	for kind in Op_Kind {
		roots := kind == .Query ? s.queries : s.mutations
		for r in roots {
			if e := check_defaults(srv, r.args); e != .None {
				return e
			}
		}
	}
	// Cycles among input types.
	n := len(s.types)
	for mode in 0 ..< 2 {
		color := make([]u8, n)
		for i in 0 ..< n {
			if s.types[i].kind == .Input_Object && color[i] == 0 {
				if input_cycle(s, i, mode, color) {
					if mode == 0 {
						return .Input_Cycle
					}
					return .Bad_Default
				}
			}
		}
	}
	return .None
}

// mode 0: impossible required cycles; mode 1: expanding default cycles.
@(private)
input_cycle :: proc(s: ^Schema, idx: int, mode: int, color: []u8) -> bool {
	color[idx] = 1
	for f in s.types[idx].inputs {
		follow := false
		if mode == 0 {
			follow = len(f.type.wrap) == 1 && f.type.wrap[0] == .Non_Null && !f.has_default
		} else {
			follow = f.has_default && f.default.kind != .Null
		}
		if !follow {
			continue
		}
		for j in 0 ..< len(s.types) {
			if s.types[j].name == f.type.name && s.types[j].kind == .Input_Object {
				if color[j] == 1 {
					return true
				}
				if color[j] == 0 && input_cycle(s, j, mode, color) {
					return true
				}
			}
		}
	}
	color[idx] = 2
	return false
}

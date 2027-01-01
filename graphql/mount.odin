package graphql

// Schema validation and server construction.

// Borrows `schema`, `host` and the callbacks until the last execute_json call.
// Validation scratch memory is released before returning. Releasing it only
// frees: it never allocates or resizes through context.allocator.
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
	err = validate_schema(&srv, &ra)
	if ra.oom {
		return {}, .Out_Of_Memory
	}
	if err != .None {
		return {}, err
	}
	return srv, .None
}

// Mounts a server and borrows its rules without allocating further validation
// scratch. Schema and rules, including backing storage, strings and defaults,
// must remain stable and immutable through the last synchronous use of any
// copy. Host and callbacks are borrowed for the same lifetime as in mount.
mount_with_result_depths :: proc(schema: Schema, authorize: Authorize_Proc, host: rawptr, limits: Limits, rules: []Root_Result_Depth) -> (Result_Depth_Server, Config_Error) {
	srv, err := mount(schema, authorize, host, limits)
	if err != .None {
		return {}, err
	}
	for rule, i in rules {
		if rule.depth < 1 || rule.depth > MAX_DEPTH_LIMIT {
			return {}, .Invalid_Limits
		}
		for earlier in rules[:i] {
			if earlier.field == rule.field {
				return {}, .Duplicate
			}
		}
		root, found := find_root(&srv.schema, .Query, rule.field)
		if !found {
			return {}, .Bad_Name
		}
		arg: ^Input_Field
		for j in 0 ..< len(root.args) {
			if root.args[j].name == rule.argument {
				arg = &root.args[j]
				break
			}
		}
		if arg == nil {
			return {}, .Bad_Name
		}
		result := strip_nn(root.result)
		input := strip_nn(arg.type)
		if result.name != "JSON" || len(result.wrap) != 0 || input.name != "Boolean" || len(input.wrap) != 0 {
			return {}, .Bad_Type_Ref
		}
	}
	return Result_Depth_Server{server = srv, rules = rules}, .None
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
	case .JSON_Object: return .Scalar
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
check_defaults :: proc(srv: ^Server, fields: []Input_Field, ra: ^Req_Arena) -> Config_Error {
	for f in fields {
		if !f.has_default {
			continue
		}
		if f.default.kind == .Absent {
			return .Bad_Default
		}
		c: Ctx
		ctx_init(&c, srv.limits, ra)
		// Bound the recursion by `depth` before anything walks the default.
		n, nested := count_nodes_within(f.default, 1, srv.limits.depth)
		if !nested || !charge(&c, .Input_Nodes, n) {
			return .Bad_Default
		}
		if _, ok := coerce_value(&c, srv, f.default, f.type, false, 1); !ok {
			if ra.oom {
				return .Out_Of_Memory
			}
			return .Bad_Default
		}
	}
	return .None
}

// Node count of a host default, refusing nesting deeper than `max_depth`.
@(private)
count_nodes_within :: proc(v: Value, depth, max_depth: int) -> (n: int, ok: bool) {
	if depth > max_depth {
		return 0, false
	}
	n = 1
	switch v.kind {
	case .List:
		for it in v.items {
			k, kok := count_nodes_within(it, depth + 1, max_depth)
			if !kok {
				return 0, false
			}
			n += k
		}
	case .Object:
		for f in v.fields {
			k, kok := count_nodes_within(f.value, depth + 1, max_depth)
			if !kok {
				return 0, false
			}
			n += k
		}
	case .Absent, .Null, .Bool, .Int, .Float, .String, .Enum:
	}
	return n, true
}

// True when applying the default constructs at least one input object, which
// is what makes a default cycle expand without bound. `[]` and `null` do not.
@(private)
default_instantiates :: proc(v: Value, depth, max_depth: int) -> bool {
	if depth > max_depth {
		return true // too deep to accept; the cycle check reports it
	}
	switch v.kind {
	case .Object: return true
	case .List:
		for it in v.items {
			if default_instantiates(it, depth + 1, max_depth) {
				return true
			}
		}
	case .Absent, .Null, .Bool, .Int, .Float, .String, .Enum:
	}
	return false
}

@(private)
validate_schema :: proc(srv: ^Server, ra: ^Req_Arena) -> Config_Error {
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
		case .JSON_Object:
			if len(t.fields) > 0 || len(t.inputs) > 0 || len(t.values) > 0 {
				return .Bad_Type_Ref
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
	// Cycles among input types come first: an expanding default cycle must be
	// rejected before any default is coerced, or coercion would recurse into it.
	n := len(s.types)
	for cycle in Input_Cycle_Kind {
		color := make([]Visit, n)
		if len(color) != n || ra.oom {
			return .Out_Of_Memory
		}
		for i in 0 ..< n {
			if s.types[i].kind == .Input_Object && color[i] == .Unseen {
				if input_cycle(s, i, cycle, color, srv.limits.depth) {
					if cycle == .Required {
						return .Input_Cycle
					}
					return .Bad_Default
				}
			}
		}
	}
	// Defaults, after all references are known to resolve.
	for i in 0 ..< len(s.types) {
		if s.types[i].kind == .Input_Object {
			if e := check_defaults(srv, s.types[i].inputs, ra); e != .None {
				return e
			}
		}
	}
	for kind in Op_Kind {
		roots := kind == .Query ? s.queries : s.mutations
		for r in roots {
			if e := check_defaults(srv, r.args, ra); e != .None {
				return e
			}
		}
	}
	return .None
}

// Depth-first search state. The zero value means unseen.
@(private)
Visit :: enum u8 {
	Unseen,
	Visiting,
	Done,
}

// Checked in declaration order.
@(private)
Input_Cycle_Kind :: enum u8 {
	Required, // no finite value can satisfy the types
	Expanding_Default, // applying defaults never terminates
}

@(private)
input_cycle :: proc(s: ^Schema, idx: int, cycle: Input_Cycle_Kind, color: []Visit, max_depth: int) -> bool {
	color[idx] = .Visiting
	for f in s.types[idx].inputs {
		follow := false
		if cycle == .Required {
			follow = len(f.type.wrap) == 1 && f.type.wrap[0] == .Non_Null && !f.has_default
		} else {
			follow = f.has_default && default_instantiates(f.default, 1, max_depth)
		}
		if !follow {
			continue
		}
		for j in 0 ..< len(s.types) {
			if s.types[j].name == f.type.name && s.types[j].kind == .Input_Object {
				if color[j] == .Visiting {
					return true
				}
				if color[j] == .Unseen && input_cycle(s, j, cycle, color, max_depth) {
					return true
				}
			}
		}
	}
	color[idx] = .Done
	return false
}

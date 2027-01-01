package graphql

import "core:math"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:unicode/utf8"

// ---------------------------------------------------------------------------
// Public entry points
// ---------------------------------------------------------------------------

validate_limits :: proc(l: Limits) -> Config_Error {
	vals := [?]int {
		l.body_bytes,
		l.document_bytes,
		l.tokens,
		l.depth,
		l.container_entries,
		l.input_value_nodes,
		l.selections,
		l.aliases,
		l.root_fields,
		l.fragment_expansions,
		l.result_nodes,
		l.projected_nodes,
		l.response_bytes,
	}
	for v in vals {
		if v <= 0 || v > MAX_LIMIT {
			return .Invalid_Limits
		}
	}
	if l.depth > MAX_DEPTH_LIMIT || l.response_bytes < MIN_RESPONSE_BYTES {
		return .Invalid_Limits
	}
	return .None
}

// Executes one JSON request. `body` and `principal` are borrowed. The returned
// response is owned by the caller and must be released with destroy_response.
// Request scratch is released by freeing only: once release starts, nothing is
// allocated or resized through `allocator`.
execute_json :: proc(
	server: ^Server,
	principal: rawptr,
	body: []byte,
	limits: Limits,
	allocator := context.allocator,
) -> (
	resp: Response,
	err: Exec_Error,
) {
	return execute_json_policy(server, principal, body, limits, allocator, false, nil)
}

// Executes only an operation with one included root occurrence and no aliases,
// including aliases in skipped selections and reachable fragments. Mutation
// response size failures can occur after effects; bound or preflight output.
// Response ownership and scratch release are as for execute_json.
execute_single_json :: proc(server: ^Server, principal: rawptr, body: []byte, limits: Limits, allocator := context.allocator) -> (Response, Exec_Error) {
	return execute_json_policy(server, principal, body, limits, allocator, true, nil)
}

// Executes a JSON request with the mount's result-depth rules. Limits are the
// request's execution limits. Response ownership and scratch release are as
// for execute_json.
execute_json_with_result_depths :: proc(server: ^Result_Depth_Server, principal: rawptr, body: []byte, limits: Limits, allocator := context.allocator) -> (Response, Exec_Error) {
	return execute_json_policy(&server.server, principal, body, limits, allocator, false, server.rules)
}

// Applies the mount's result-depth rules with execute_single_json's policy.
// Response ownership and scratch release are as for execute_json.
execute_single_json_with_result_depths :: proc(server: ^Result_Depth_Server, principal: rawptr, body: []byte, limits: Limits, allocator := context.allocator) -> (Response, Exec_Error) {
	return execute_json_policy(&server.server, principal, body, limits, allocator, true, server.rules)
}

@(private)
execute_json_policy :: proc(server: ^Server, principal: rawptr, body: []byte, limits: Limits, allocator: mem.Allocator, single: bool, rules: []Root_Result_Depth) -> (Response, Exec_Error) {
	if validate_limits(limits) != .None {
		return {}, .Invalid_Limits
	}
	ra: Req_Arena
	req_arena_init(&ra, allocator)
	defer req_arena_destroy(&ra)
	context.allocator = req_arena_allocator(&ra)
	c: Ctx
	ctx_init(&c, limits, &ra)
	r := run_pipeline(&c, server, principal, string(body), single, rules)
	if ra.oom {
		return {}, .Out_Of_Memory
	}
	out, aerr := make([]byte, len(r.body), allocator)
	if aerr != nil {
		return {}, .Out_Of_Memory
	}
	copy(out, r.body)
	r.body = out
	return r, .None
}

// ---------------------------------------------------------------------------
// Pipeline
// ---------------------------------------------------------------------------

@(private)
Exec_Err :: struct {
	code: Error_Code,
	path: []Path_Seg,
}

@(private)
Path_Seg :: struct {
	key:      string,
	index:    int,
	is_index: bool,
}

@(private)
Res :: enum u8 {
	Ok,
	Bubble,
	Terminal,
}

@(private)
Exec :: struct {
	c:         ^Ctx,
	srv:       ^Server,
	principal: rawptr,
	rules:     []Root_Result_Depth,
	o:         Out,
	errs:      [dynamic]Exec_Err,
	path:      [dynamic]Path_Seg,
	err_bytes: int, // bytes the final `,"errors":[...]` section will occupy
}

// `{"data":` plus the closing `}` around the assembled response.
@(private)
DATA_WRAPPER_BYTES :: 9
// `,"errors":[` plus the closing `]`.
@(private)
ERRORS_WRAPPER_BYTES :: 12

@(private)
error_json :: proc(o: ^Out, code: Error_Code, limit: Limit_Kind, path: []Path_Seg) {
	out_put(o, "{\"message\":")
	out_string(o, error_message(code))
	if len(path) > 0 {
		out_put(o, ",\"path\":[")
		for seg, i in path {
			if i > 0 {
				out_put(o, ",")
			}
			if seg.is_index {
				out_int(o, i64(seg.index))
			} else {
				out_string(o, seg.key)
			}
		}
		out_put(o, "]")
	}
	out_put(o, ",\"extensions\":{\"code\":")
	out_string(o, error_code_name(code))
	if code == .Resource_Limit && limit != .None {
		out_put(o, ",\"limit\":")
		out_string(o, limit_name(limit))
	}
	out_put(o, "}}")
}

// Errors-only envelope; never exceeds MIN_RESPONSE_BYTES.
@(private)
rejected_response :: proc(code: Error_Code, limit: Limit_Kind, with_null_data: bool) -> Response {
	o := Out {
		limit = MIN_RESPONSE_BYTES,
	}
	out_put(&o, with_null_data ? "{\"data\":null,\"errors\":[" : "{\"errors\":[")
	error_json(&o, code, limit, nil)
	out_put(&o, "]}")
	if o.oom || o.over {
		delete(o.data)
		return {}
	}
	return Response{body = o.data[:], outcome = with_null_data ? .Failed : .Rejected, code = code, limit = limit}
}

// Builds a fixed errors-only response (transport-level failures). The body is
// owned by the caller; release it with destroy_response using `allocator`.
// A zero response with nil body signals allocation failure.
error_response :: proc(code: Error_Code, limit := Limit_Kind.None, allocator := context.allocator) -> Response {
	context.allocator = allocator
	return rejected_response(code, limit, false)
}

@(private)
run_pipeline :: proc(c: ^Ctx, srv: ^Server, principal: rawptr, body: string, single: bool, rules: []Root_Result_Depth) -> Response {
	env, ok := decode_envelope(c, body)
	if !ok {
		return rejected_response(c.code, c.limit, false)
	}
	if !within(c, .Document_Bytes, len(env.query), c.limits.document_bytes) {
		return rejected_response(c.code, c.limit, false)
	}
	toks, lok := lex(c, env.query)
	if !lok {
		return rejected_response(c.code, c.limit, false)
	}
	doc, pok := parse_document(c, toks)
	if !pok {
		return rejected_response(c.code, c.limit, false)
	}
	sel, sok := select_operation(c, &doc, env)
	if !sok || !check_fragments(c, srv, &doc) {
		return rejected_response(c.code, c.limit, false)
	}
	planned := make([]Planned_Op, len(doc.ops))
	if len(planned) != len(doc.ops) {
		fail(c, .Internal)
		return rejected_response(c.code, c.limit, false)
	}
	for i in 0 ..< len(doc.ops) {
		p, pk := plan_op(c, srv, &doc, &doc.ops[i], env.variables)
		if !pk {
			return rejected_response(c.code, c.limit, false)
		}
		planned[i] = p
	}

	// All-root authorization, before any resolver.
	lc: Lifecycle
	lifecycle_init(&lc)
	total := 0
	for p in planned {
		total += len(p.root.children)
	}
	// An illegal lifecycle transition is an engine defect: fail closed.
	if !lifecycle_begin(&lc, total, c.limits.root_fields) {
		fail(c, .Internal)
		return rejected_response(c.code, c.limit, false)
	}
	for p, oi in planned {
		for ch, key in p.root.children {
			dec := call_authorize(c, srv, principal, p.kind, ch.field, ch.args)
			included := oi == sel && ch.first_seq >= 0
			if !lifecycle_check(&lc, key, true, dec == .Allow, included, 1) {
				fail(c, .Internal)
				return rejected_response(c.code, c.limit, false)
			}
			if lc.phase == .Rejected {
				if lc.failure == .Resource_Limit {
					fail(c, .Resource_Limit, .Root_Fields)
				} else {
					fail(c, .Forbidden)
				}
				return rejected_response(c.code, c.limit, false)
			}
		}
	}
	if single && (planned[sel].root_occurrences != 1 || planned[sel].included_roots != 1 || planned[sel].has_alias) {
		fail(c, .Validation)
		return rejected_response(c.code, c.limit, false)
	}
	if !lifecycle_seal(&lc) {
		fail(c, .Internal)
	}
	if failed(c) {
		return rejected_response(c.code, c.limit, false)
	}
	return execute_plan(c, srv, principal, planned[sel], &lc, rules)
}

@(private)
select_operation :: proc(c: ^Ctx, doc: ^Ast_Doc, env: Envelope) -> (int, bool) {
	for i in 0 ..< len(doc.ops) {
		if !doc.ops[i].has_name && len(doc.ops) > 1 {
			return 0, fail(c, .Validation)
		}
		if doc.ops[i].has_name {
			for k in 0 ..< i {
				if doc.ops[k].has_name && doc.ops[k].name == doc.ops[i].name {
					return 0, fail(c, .Validation)
				}
			}
		}
	}
	if len(doc.ops) == 0 {
		return 0, fail(c, .Operation_Selection)
	}
	if !env.has_operation {
		if len(doc.ops) != 1 {
			return 0, fail(c, .Operation_Selection)
		}
		return 0, true
	}
	for i in 0 ..< len(doc.ops) {
		if doc.ops[i].has_name && doc.ops[i].name == env.operation {
			return i, true
		}
	}
	return 0, fail(c, .Operation_Selection)
}

@(private)
collect_spreads :: proc(sels: []Ast_Sel, out: ^[dynamic]string) {
	for s in sels {
		if s.kind == .Spread {
			append(out, s.name)
		}
		collect_spreads(s.sels, out)
	}
}

@(private)
check_fragments :: proc(c: ^Ctx, srv: ^Server, doc: ^Ast_Doc) -> bool {
	n := len(doc.fragments)
	for i in 0 ..< n {
		for k in 0 ..< i {
			if doc.fragments[k].name == doc.fragments[i].name {
				return fail(c, .Validation)
			}
		}
	}
	edges := make([][dynamic]int, n)
	if len(edges) != n {
		return fail(c, .Internal)
	}
	names := make([dynamic]string)
	for i in 0 ..< len(doc.ops) {
		clear(&names)
		collect_spreads(doc.ops[i].sels, &names)
		for nm in names {
			if find_fragment(doc, nm) < 0 {
				return fail(c, .Validation)
			}
		}
	}
	for i in 0 ..< n {
		clear(&names)
		collect_spreads(doc.fragments[i].sels, &names)
		for nm in names {
			fi := find_fragment(doc, nm)
			if fi < 0 {
				return fail(c, .Validation)
			}
			append(&edges[i], fi)
		}
	}
	// Iterative three-colour DFS over every fragment, reachable or not.
	color := make([]Visit, n)
	if len(color) != n {return fail(c, .Internal)}
	stack_node := make([dynamic]int)
	stack_edge := make([dynamic]int)
	for root in 0 ..< n {
		if color[root] != .Unseen {
			continue
		}
		color[root] = .Visiting
		append(&stack_node, root)
		append(&stack_edge, 0)
		for len(stack_node) > 0 {
			if failed(c) {
				return false
			}
			top := len(stack_node) - 1
			node := stack_node[top]
			ei := stack_edge[top]
			if ei < len(edges[node]) {
				stack_edge[top] += 1
				next := edges[node][ei]
				if color[next] == .Visiting {
					return fail(c, .Validation)
				}
				if color[next] == .Unseen {
					color[next] = .Visiting
					append(&stack_node, next)
					append(&stack_edge, 0)
				}
			} else {
				color[node] = .Done
				pop(&stack_node)
				pop(&stack_edge)
			}
		}
	}
	// Every fragment must be reachable from some operation.
	reach := make([]bool, n)
	if len(reach) != n {return fail(c, .Internal)}
	work := make([dynamic]int)
	for i in 0 ..< len(doc.ops) {
		clear(&names)
		collect_spreads(doc.ops[i].sels, &names)
		for nm in names {
			fi := find_fragment(doc, nm)
			if !reach[fi] {
				reach[fi] = true
				append(&work, fi)
			}
		}
	}
	for len(work) > 0 {
		f := pop(&work)
		for e in edges[f] {
			if !reach[e] {
				reach[e] = true
				append(&work, e)
			}
		}
	}
	for i in 0 ..< n {
		if !reach[i] {
			return fail(c, .Validation)
		}
		cond := doc.fragments[i].cond
		if cond != "Query" && cond != "Mutation" {
			td, found := find_type(&srv.schema, cond)
			if !found || td.kind != .Object {
				return fail(c, .Validation)
			}
		}
	}
	return !failed(c)
}

// ---------------------------------------------------------------------------
// Execution and projection
// ---------------------------------------------------------------------------

@(private)
ex_put :: proc(e: ^Exec, s: string) -> bool {
	if out_put(&e.o, s) {
		return true
	}
	if e.o.over {
		fail(e.c, .Resource_Limit, .Response_Bytes)
	}
	return false
}

@(private)
ex_byte :: proc(e: ^Exec, b: byte) -> bool {
	if out_byte(&e.o, b) {
		return true
	}
	if e.o.over {
		fail(e.c, .Resource_Limit, .Response_Bytes)
	}
	return false
}

@(private)
ex_string :: proc(e: ^Exec, s: string) -> bool {
	if out_string(&e.o, s) {
		return true
	}
	if e.o.over {
		fail(e.c, .Resource_Limit, .Response_Bytes)
	}
	return false
}

@(private)
record_error :: proc(e: ^Exec, code: Error_Code) {
	// Charge the error's final size now: the data section plus the wrapper and
	// the errors section must fit response_bytes before any later root starts.
	sized := Out {
		limit = e.c.limits.response_bytes,
	}
	error_json(&sized, code, .None, e.path[:])
	if sized.over {
		e.o.over = true
		fail(e.c, .Resource_Limit, .Response_Bytes)
		return
	}
	if len(e.errs) == 0 {
		e.err_bytes = ERRORS_WRAPPER_BYTES
	} else {
		e.err_bytes += 1 // separating comma
	}
	e.err_bytes += len(sized.data)
	append(&e.errs, Exec_Err{code, slice.clone(e.path[:])})
	// Later writes see the tightened limit. The bytes already written are
	// compared once the root finishes (see execute_plan), because a failed
	// subtree can still be trimmed away before then.
	e.o.limit = e.c.limits.response_bytes - DATA_WRAPPER_BYTES - e.err_bytes
}

@(private)
inspect_raw :: proc(e: ^Exec, v: Value, depth, ceiling: int) -> bool {
	if !within(e.c, .Depth, depth, ceiling) || !charge(e.c, .Result_Nodes, 1) {
		return false
	}
	switch v.kind {
	case .List:
		if !within(e.c, .Container_Entries, len(v.items), e.c.limits.container_entries) {
			return false
		}
		for it in v.items {
			if !inspect_raw(e, it, depth + 1, ceiling) {
				return false
			}
		}
	case .Object:
		if !within(e.c, .Container_Entries, len(v.fields), e.c.limits.container_entries) {
			return false
		}
		for f in v.fields {
			if !inspect_raw(e, f.value, depth + 1, ceiling) {
				return false
			}
		}
	case .Absent, .Null, .Bool, .Int, .Float, .String, .Enum:
	}
	return true
}

// Writes opaque JSON. Returns Bubble for a non-finite float or invalid UTF-8.
@(private)
write_json_any :: proc(e: ^Exec, v: Value) -> Res {
	switch v.kind {
	case .Absent, .Null: return leaf_res(e, out_put(&e.o, "null"))
	case .Bool: return leaf_res(e, out_put(&e.o, v.b ? "true" : "false"))
	case .Int: return leaf_res(e, out_int(&e.o, v.i))
	case .Float:
		if math.is_nan(v.f) || math.is_inf(v.f) {
			return Res.Bubble
		}
		return leaf_res(e, out_float(&e.o, v.f))
	case .String, .Enum:
		if !utf8.valid_string(v.s) {
			return Res.Bubble
		}
		return leaf_res(e, out_string(&e.o, v.s))
	case .List:
		if !ex_byte(e, '[') {
			return Res.Terminal
		}
		for it, i in v.items {
			if i > 0 && !ex_byte(e, ',') {
				return Res.Terminal
			}
			if !charge(e.c, .Projected, 1) {
				return Res.Terminal
			}
			r := write_json_any(e, it)
			if r != Res.Ok {
				return r
			}
		}
		return leaf_res(e, out_byte(&e.o, ']'))
	case .Object:
		if !ex_byte(e, '{') {
			return Res.Terminal
		}
		for f, i in v.fields {
			if i > 0 && !ex_byte(e, ',') {
				return Res.Terminal
			}
			if !utf8.valid_string(f.name) {
				return Res.Bubble
			}
			if !ex_string(e, f.name) || !ex_byte(e, ':') {
				return Res.Terminal
			}
			if !charge(e.c, .Projected, 1) {
				return Res.Terminal
			}
			r := write_json_any(e, f.value)
			if r != Res.Ok {
				return r
			}
		}
		return leaf_res(e, out_byte(&e.o, '}'))
	}
	return Res.Bubble
}

// Writes a typed leaf. Returns Bubble on a shape or type mismatch.
@(private)
write_leaf :: proc(e: ^Exec, node: ^Pnode, name: string, v: Value) -> Res {
	if node.named_kind == .Enum {
		if v.kind == .Enum || v.kind == .String {
			td, found := find_type(&e.srv.schema, name)
			if found {
				for m in td.values {
					if m == v.s {
						return leaf_res(e, out_string(&e.o, v.s))
					}
				}
			}
		}
		return Res.Bubble
	}
	switch name {
	case "Int":
		if v.kind == .Int && v.i >= i64(min(i32)) && v.i <= i64(max(i32)) {
			return leaf_res(e, out_int(&e.o, v.i))
		}
	case "Float":
		if v.kind == .Int {
			return leaf_res(e, out_float(&e.o, f64(v.i)))
		}
		if v.kind == .Float && !math.is_nan(v.f) && !math.is_inf(v.f) {
			return leaf_res(e, out_float(&e.o, v.f))
		}
	case "String":
		if v.kind == .String && utf8.valid_string(v.s) {
			return leaf_res(e, out_string(&e.o, v.s))
		}
	case "Boolean":
		if v.kind == .Bool {
			return leaf_res(e, out_put(&e.o, v.b ? "true" : "false"))
		}
	case "ID":
		if v.kind == .String && utf8.valid_string(v.s) {
			return leaf_res(e, out_string(&e.o, v.s))
		}
		if v.kind == .Int {
			buf: [24]byte
			return leaf_res(e, out_string(&e.o, strconv.write_int(buf[:], v.i, 10)))
		}
	case "JSON":
		return write_json_any(e, v)
	}
	return Res.Bubble
}

// Writes an object-scalar leaf. inspect_raw has already bounded the raw tree,
// so only its shape and content can fail here.
@(private)
write_json_object :: proc(e: ^Exec, v: Value) -> Res {
	if v.kind != .Object || !opaque_strict(e.c, v, 1) {
		return .Bubble
	}
	return write_json_any(e, v)
}

@(private)
complete :: proc(e: ^Exec, v: Value, t: Type_Ref, node: ^Pnode) -> Res {
	if !charge(e.c, .Projected, 1) {
		return .Terminal
	}
	nn := is_nn(t)
	inner := strip_nn(t)
	mark := len(e.o.data)
	if v.kind == .Absent || v.kind == .Null {
		if nn {
			record_error(e, .Internal)
			if failed(e.c) {return .Terminal}
			return .Bubble
		}
		return leaf_res(e, out_put(&e.o, "null"))
	}
	bad := false
	if len(inner.wrap) > 0 {
		if v.kind != .List {
			record_error(e, .Internal)
			if failed(e.c) {return .Terminal}
			bad = true
		} else {
			elem := Type_Ref{inner.name, inner.wrap[1:]}
			if !ex_byte(e, '[') {
				return .Terminal
			}
			for it, i in v.items {
				if i > 0 && !ex_byte(e, ',') {
					return .Terminal
				}
				append(&e.path, Path_Seg{index = i, is_index = true})
				if e.c.arena.oom {return .Terminal}
				r := complete(e, it, elem, node)
				pop(&e.path)
				if r == .Terminal {
					return .Terminal
				}
				if r == .Bubble {
					bad = true
					break
				}
			}
			if !bad && !ex_byte(e, ']') {
				return .Terminal
			}
		}
	} else if node.named_kind == .Object {
		if v.kind != .Object {
			record_error(e, .Internal)
			if failed(e.c) {return .Terminal}
			bad = true
		} else {
			if !ex_byte(e, '{') {
				return .Terminal
			}
			sort_children(node)
			first := true
			for ch in node.children {
				if ch.first_seq < 0 {
					break
				}
				if !first && !ex_byte(e, ',') {
					return .Terminal
				}
				first = false
				if !ex_string(e, ch.key) || !ex_byte(e, ':') {
					return .Terminal
				}
				fv, _ := value_get(v, ch.field)
				append(&e.path, Path_Seg{key = ch.key})
				if e.c.arena.oom {return .Terminal}
				r := complete(e, fv, ch.ftype, ch)
				pop(&e.path)
				if r == .Terminal {
					return .Terminal
				}
				if r == .Bubble {
					bad = true
					break
				}
			}
			if !bad && !ex_byte(e, '}') {
				return .Terminal
			}
		}
	} else {
		r := node.named_kind == .JSON_Object ? write_json_object(e, v) : write_leaf(e, node, inner.name, v)
		if r == .Terminal {
			return .Terminal
		}
		if r == .Bubble {
			record_error(e, .Internal)
			if failed(e.c) {return .Terminal}
			bad = true
		}
	}
	if bad {
		if nn {
			return .Bubble
		}
		resize(&e.o.data, mark)
		return leaf_res(e, out_put(&e.o, "null"))
	}
	return .Ok
}

@(private)
exec_root :: proc(e: ^Exec, node: ^Pnode, kind: Op_Kind, first: bool) -> Res {
	root, found := find_root(&e.srv.schema, kind, node.field)
	if !found {
		fail(e.c, .Internal)
		return .Terminal
	}
	v, rerr := call_resolve(e.c, e.srv, e.principal, root, kind, node.field, node.rargs)
	if e.c.arena.oom {return .Terminal}
	if rerr != .None && is_nn(node.ftype) {
		// The whole data section becomes null: write nothing for this root so a
		// near-full buffer cannot replace the resolver failure.
		append(&e.path, Path_Seg{key = node.key})
		if e.c.arena.oom {return .Terminal}
		record_error(e, .Resolver)
		if failed(e.c) {return .Terminal}
		pop(&e.path)
		return .Bubble
	}
	e.o.provisional = rerr == .None && is_nn(node.ftype)
	defer e.o.provisional = false
	if !first && !ex_byte(e, ',') {
		return .Terminal
	}
	if !ex_string(e, node.key) || !ex_byte(e, ':') {
		return .Terminal
	}
	append(&e.path, Path_Seg{key = node.key})
	if e.c.arena.oom {return .Terminal}
	defer pop(&e.path)
	if rerr != .None {
		record_error(e, .Resolver)
		if failed(e.c) {return .Terminal}
		if is_nn(node.ftype) {
			return .Bubble
		}
		return leaf_res(e, out_put(&e.o, "null"))
	}
	ceiling := e.c.limits.depth
	if kind == .Query {
		for rule in e.rules {
			if rule.field != node.field {
				continue
			}
			if rule.depth >= 1 && rule.depth <= MAX_DEPTH_LIMIT {
				arg, present := value_get(node.rargs, rule.argument)
				if present && arg.kind == .Bool && arg.b {
					ceiling = max(ceiling, rule.depth)
				}
			}
			break
		}
	}
	if !inspect_raw(e, v, 1, ceiling) {
		return .Terminal
	}
	return complete(e, v, node.ftype, node)
}

@(private)
execute_plan :: proc(c: ^Ctx, srv: ^Server, principal: rawptr, op: Planned_Op, lc: ^Lifecycle, rules: []Root_Result_Depth) -> Response {
	e := Exec {
		c         = c,
		srv       = srv,
		principal = principal,
		rules     = rules,
		o         = Out{limit = c.limits.response_bytes - DATA_WRAPPER_BYTES},
	}
	ex_byte(&e, '{')
	data_null := false
	first := true
	for len(lc.calls) < len(lc.planned_keys) && lc.failure == .None {
		key := lc.planned_keys[len(lc.calls)]
		node := op.root.children[key]
		r := exec_root(&e, node, op.kind, first)
		first = false
		if r == .Bubble {
			data_null = true
		}
		if c.arena.oom {return {}}
		if !data_null && r != .Terminal && e.o.over {
			fail(c, .Resource_Limit, .Response_Bytes)
			r = .Terminal
		}
		// Errors recorded by this root tighten the data limit; the root's final
		// bytes and the closing brace must still fit before another resolver
		// may start.
		if !data_null && r != .Terminal && (e.o.limit < 0 || !budget_can_charge(u64(e.o.limit), u64(len(e.o.data)), 1)) {
			e.o.over = true
			fail(c, .Resource_Limit, .Response_Bytes)
			r = .Terminal
		}
		if _, dok := lifecycle_dispatch(lc, 0, r != .Ok); !dok {
			fail(c, .Internal)
			break
		}
		if c.arena.oom {return {}}
	}
	if !lifecycle_finish(lc) {
		fail(c, .Internal)
	}
	if c.code == .Resource_Limit {
		return rejected_response(c.code, c.limit, true)
	}
	if failed(c) {
		return rejected_response(.Internal, .None, true)
	}
	if !data_null {
		// A null data section discards e.o; nothing more is written to it.
		ex_byte(&e, '}')
		if e.o.over {
			return rejected_response(.Resource_Limit, .Response_Bytes, true)
		}
	}

	// Assemble data and errors within response_bytes.
	f := Out {
		limit = c.limits.response_bytes,
	}
	out_put(&f, "{\"data\":")
	if data_null {
		out_put(&f, "null")
	} else {
		out_put(&f, string(e.o.data[:]))
	}
	first_code := Error_Code.None
	if len(e.errs) > 0 {
		first_code = e.errs[0].code
		out_put(&f, ",\"errors\":[")
		for er, i in e.errs {
			if i > 0 {
				out_put(&f, ",")
			}
			error_json(&f, er.code, .None, er.path)
		}
		out_put(&f, "]")
	}
	out_put(&f, "}")
	if f.over {
		return rejected_response(.Resource_Limit, .Response_Bytes, true)
	}
	outcome := Outcome.Data
	if data_null {
		outcome = .Failed
	} else if len(e.errs) > 0 {
		outcome = .Partial
	}
	return Response{body = f.data[:], outcome = outcome, code = first_code}
}

// Maps a bounded write result to a Res, recording response_bytes exhaustion.
@(private)
leaf_res :: proc(e: ^Exec, ok: bool) -> Res {
	if ok {
		return Res.Ok
	}
	if e.o.over {
		fail(e.c, .Resource_Limit, .Response_Bytes)
	}
	return Res.Terminal
}

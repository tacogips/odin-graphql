package tests

import gql ".."
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

depth_case_Limits :: gql.Limits{32768, 8192, 4096, 12, 128, 2048, 512, 128, 64, 128, 2048, 4096, 65536}
depth_case_Deep :: `{"query":"{ deep(extend: true) }"}`

depth_case_Event :: struct {
	phase: string,
	kind: gql.Op_Kind,
	field, toggle: string,
}

depth_case_Host :: struct {
	events: [80]depth_case_Event,
	n: int,
	callback_contract_broken: bool,
	caller: mem.Allocator,
	deny: string,
	value, other, tree: gql.Value,
	error_field: string,
	ticks: int,
	fail: ^Fail_Alloc,
	scratch_refused: bool,
}

depth_case_record :: proc(h: ^depth_case_Host, principal: rawptr, phase: string, kind: gql.Op_Kind, field: string, args: gql.Value) {
	if principal != &principal_token || context.allocator != h.caller || h.n >= len(h.events) {
		h.callback_contract_broken = true
		return
	}
	v, found := gql.value_get(args, "extend")
	toggle := "-"
	if found {
		switch v.kind {
		case .Bool: toggle = v.b ? "T" : "F"
		case .Null: toggle = "N"
		case .Absent, .Int, .Float, .String, .Enum, .List, .Object: toggle = "?"
		}
	}
	h.events[h.n] = {phase, kind, field, toggle}
	h.n += 1
}

depth_case_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	h := cast(^depth_case_Host)host
	depth_case_record(h, principal, "a", kind, field, args)
	return field == h.deny ? .Deny : .Allow
}

depth_case_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	h := cast(^depth_case_Host)host
	depth_case_record(h, principal, "r", kind, field, args)
	if arena == h.caller || arena.procedure == nil {h.callback_contract_broken = true}
	if h.fail != nil && field == h.error_field {
		h.fail.left = 0
		// A scratch request larger than an arena block, after actual dispatch.
		_, err := make([]byte, 1024 * 1024, arena)
		h.scratch_refused = err == .Out_Of_Memory
	}
	if field == h.error_field {return h.value, .Failed}
	switch field {
	case "other": return h.other, .None
	case "tree": return h.tree, .None
	case "small": return gql.v_int(1), .None
	case "tick":
		h.ticks += 1
		return gql.v_int(i64(h.ticks)), .None
	case "echo":
		v, _ := gql.value_get(args, "input")
		return v, .None
	}
	return h.value, .None
}

depth_case_types := [?]gql.Type_Def{
	{name = "Tree", kind = .Object, fields = {{"child", gql.ty("Tree")}, {"n", gql.ty("Int")}}},
	{name = "Opaque", kind = .JSON_Object},
	{name = "Options", kind = .Input_Object, inputs = {{name = "extend", type = gql.ty("Boolean")}}},
}

depth_case_optional := [1]gql.Input_Field{{"extend", gql.ty("Boolean"), {}, false}}
depth_case_queries := [?]gql.Root{
	{"deep", depth_case_optional[:], gql.ty("JSON"), depth_case_resolve},
	{"other", depth_case_optional[:], gql.ty("JSON"), depth_case_resolve},
	{"plain", depth_case_optional[:], gql.ty("JSON"), depth_case_resolve},
	{"required", {{name = "extend", type = gql.ty_nn("Boolean")}}, gql.ty_nn("JSON"), depth_case_resolve},
	{"on", {{name = "extend", type = gql.ty_nn("Boolean"), default = {kind = .Bool, b = true}, has_default = true}}, gql.ty_nn("JSON"), depth_case_resolve},
	{"off", {{name = "extend", type = gql.ty("Boolean"), default = {kind = .Bool}, has_default = true}}, gql.ty("JSON"), depth_case_resolve},
	{"nullableOn", {{name = "extend", type = gql.ty("Boolean"), default = {kind = .Bool, b = true}, has_default = true}}, gql.ty("JSON"), depth_case_resolve},
	{"small", nil, gql.ty("Int"), depth_case_resolve},
	{"tree", depth_case_optional[:], gql.ty("Tree"), depth_case_resolve},
	{"list", depth_case_optional[:], gql.ty_nn_list_nn_items("JSON"), depth_case_resolve},
	{"opaque", depth_case_optional[:], gql.ty("Opaque"), depth_case_resolve},
	{"badArg", {{name = "extend", type = gql.ty("String")}}, gql.ty("JSON"), depth_case_resolve},
	{"listArg", {{name = "extend", type = gql.ty_nn_list_nn_items("Boolean")}}, gql.ty("JSON"), depth_case_resolve},
	{"nestedArg", {{name = "opts", type = gql.ty("Options")}}, gql.ty("JSON"), depth_case_resolve},
	{"echo", {{name = "input", type = gql.ty("JSON")}}, gql.ty("JSON"), depth_case_resolve},
}

depth_case_mutations := [?]gql.Root{
	{"deep", depth_case_optional[:], gql.ty("JSON"), depth_case_resolve},
	{"mutationOnly", depth_case_optional[:], gql.ty("JSON"), depth_case_resolve},
	{"tick", nil, gql.ty_nn("Int"), depth_case_resolve},
}

depth_case_schema :: proc() -> gql.Schema {
	return {depth_case_types[:], depth_case_queries[:], depth_case_mutations[:]}
}

depth_case_mount :: proc(t: ^testing.T, h: ^depth_case_Host, rules: []gql.Root_Result_Depth, limits := depth_case_Limits, schema: ^gql.Schema = nil) -> (gql.Result_Depth_Server, bool) {
	config := depth_case_schema() if schema == nil else schema^
	server, err := gql.mount_with_result_depths(config, depth_case_authorize, h, limits, rules)
	testing.expect_value(t, err, gql.Config_Error.None)
	return server, err == .None
}

depth_case_events :: proc(t: ^testing.T, h: ^depth_case_Host, want: string, loc := #caller_location) {
	b := strings.builder_make(context.temp_allocator)
	for e, i in h.events[:h.n] {
		if i > 0 {strings.write_byte(&b, ' ')}
		if e.kind == .Mutation {strings.write_byte(&b, 'm')}
		fmt.sbprintf(&b, "%s:%s:%s", e.phase, e.field, e.toggle)
	}
	testing.expect_value(t, strings.to_string(b), want, loc = loc)
	testing.expect(t, !h.callback_contract_broken, "callback principal or allocator contract", loc = loc)
}

depth_case_expect :: proc(
	t: ^testing.T, server: ^gql.Result_Depth_Server, h: ^depth_case_Host,
	body, want, events: string, outcome := gql.Outcome.Data, code := gql.Error_Code.None, limit := gql.Limit_Kind.None,
	limits := depth_case_Limits, single := false, old := false, loc := #caller_location,
) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)
	h.n = 0
	h.caller = a
	defer h.caller = {}
	resp: gql.Response
	err: gql.Exec_Error
	if old {
		exec := gql.execute_single_json if single else gql.execute_json
		resp, err = exec(&server.server, &principal_token, transmute([]byte)body, limits, a)
	} else {
		exec := gql.execute_single_json_with_result_depths if single else gql.execute_json_with_result_depths
		resp, err = exec(server, &principal_token, transmute([]byte)body, limits, a)
	}
	testing.expect_value(t, err, gql.Exec_Error.None, loc = loc)
	testing.expectf(t, string(resp.body) == want, "request %s\n got: %s\nwant: %s", body, string(resp.body), want, loc = loc)
	testing.expect_value(t, resp.outcome, outcome, loc = loc)
	testing.expect_value(t, resp.code, code, loc = loc)
	testing.expect_value(t, resp.limit, limit, loc = loc)
	depth_case_events(t, h, events, loc)
	testing.expect_value(t, len(track.allocation_map), 1, loc = loc)
	_, live := track.allocation_map[raw_data(resp.body)]
	testing.expect(t, live, "response is owned by the caller allocator", loc = loc)
	gql.destroy_response(&resp, a)
	testing.expect_value(t, len(track.allocation_map), 0, loc = loc)
	testing.expect_value(t, len(track.bad_free_array), 0, loc = loc)
}

depth_case_query :: proc(document: string) -> string {
	// Callers supply JSON-safe document text. Copy the braces verbatim.
	return strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator)
}

depth_case_list_wire :: proc(levels: int, leaf := "7") -> string {
	return fmt.tprintf("%s%s%s", strings.repeat("[", levels - 1, context.temp_allocator), leaf, strings.repeat("]", levels - 1, context.temp_allocator))
}

depth_case_chain :: proc(levels: int, leaf: gql.Value, object := false, mixed := false) -> gql.Value {
	v := leaf
	for i in 0 ..< levels - 1 {
		if object || (mixed && i % 2 == 0) {
			v = obj(fv("v", v))
		} else {
			v = list(v)
		}
	}
	return v
}

depth_case_data :: proc(key, wire: string) -> string {
	return strings.concatenate({`{"data":{"`, key, `":`, wire, `}}`}, context.temp_allocator)
}

depth_case_limited :: proc(
	t: ^testing.T, server: ^gql.Result_Depth_Server, h: ^depth_case_Host,
	body, events: string, limit := gql.Limit_Kind.Depth, limits := depth_case_Limits, single := false, old := false, loc := #caller_location,
) {
	depth_case_expect(t, server, h, body, failed_limit(gql.limit_name(limit)), events, .Failed, .Resource_Limit, limit, limits, single, old, loc)
}

depth_case_refused :: proc(
	t: ^testing.T, server: ^gql.Result_Depth_Server, h: ^depth_case_Host,
	body: string, code: gql.Error_Code, limit := gql.Limit_Kind.None, events := "", limits := depth_case_Limits, single := false, loc := #caller_location,
) {
	depth_case_expect(t, server, h, body, rejected(gql.error_code_name(code), gql.limit_name(limit)), events, .Rejected, code, limit, limits, single, loc = loc)
}

@(test)
depth_case_compatibility :: proc(t: ^testing.T) {
	// Positional layouts and original procedure types are part of the old API.
	mount: proc(gql.Schema, gql.Authorize_Proc, rawptr, gql.Limits) -> (gql.Server, gql.Config_Error) = gql.mount
	ordinary: proc(^gql.Server, rawptr, []byte, gql.Limits, mem.Allocator) -> (gql.Response, gql.Exec_Error) = gql.execute_json
	single_exec: proc(^gql.Server, rawptr, []byte, gql.Limits, mem.Allocator) -> (gql.Response, gql.Exec_Error) = gql.execute_single_json
	testing.expect(t, ordinary != nil && single_exec != nil)
	testing.expect_value(t, gql.default_limits().depth, 32)
	h: depth_case_Host
	schema := depth_case_schema()
	shallow := depth_case_Limits
	shallow.depth = 2
	base, err := mount(schema, depth_case_authorize, &h, shallow)
	testing.expect_value(t, err, gql.Config_Error.None)
	if err != .None {return}
	positional := gql.Server{schema, depth_case_authorize, &h, shallow}
	testing.expect_value(t, base.limits, positional.limits)
	legacy := gql.Result_Depth_Server{base, nil}
	unmatched := [?]gql.Root_Result_Depth{{"other", "extend", 256}}
	low := [?]gql.Root_Result_Depth{{"deep", "extend", 1}}
	high := [?]gql.Root_Result_Depth{{"deep", "extend", 13}}
	empty: [0]gql.Root_Result_Depth
	for rules in ([?][]gql.Root_Result_Depth{nil, empty[:], unmatched[:], low[:], high[:]}) {
		s, ok := depth_case_mount(t, &h, rules, shallow)
		if !ok {return}
		for single in ([?]bool{false, true}) {
			ev :: "a:deep:T r:deep:T"
			h.value = depth_case_chain(12, gql.v_int(7))
			want := depth_case_data("deep", depth_case_list_wire(12))
			depth_case_expect(t, &legacy, &h, depth_case_Deep, want, ev, single = single, old = true)
			depth_case_expect(t, &s, &h, depth_case_Deep, want, ev, single = single)
			h.value = depth_case_chain(13, gql.v_int(7))
			depth_case_limited(t, &legacy, &h, depth_case_Deep, ev, single = single, old = true)
			depth_case_limited(t, &s, &h, depth_case_Deep, ev, single = single, old = true)
			if len(rules) > 0 && rules[0].field == "deep" && rules[0].depth == 13 {
				depth_case_expect(t, &s, &h, depth_case_Deep, depth_case_data("deep", depth_case_list_wire(13)), ev, single = single)
			} else {
				depth_case_limited(t, &s, &h, depth_case_Deep, ev, single = single)
			}
			invalid := depth_case_Limits
			invalid.depth = 257
			exec := gql.execute_single_json_with_result_depths if single else gql.execute_json_with_result_depths
			h.n = 0
			// An invalid limit precedes parsing this malformed body and any allocation.
			fail := Fail_Alloc{backing = context.allocator}
			a := mem.Allocator{procedure = fail_alloc_proc, data = &fail}
			resp, e := exec(&s, &principal_token, nil, invalid, a)
			testing.expect_value(t, e, gql.Exec_Error.Invalid_Limits)
			testing.expect(t, resp.body == nil && resp.outcome == .Data && resp.code == .None && resp.limit == .None)
			testing.expect(t, !fail.failed)
			testing.expect_value(t, h.n, 0)
			malformed :: `{"query":"{ deep(extend: 1) }"}`
			for old in ([?]bool{false, true}) {
				depth_case_expect(t, &s, &h, malformed, rejected("COERCION"), "", .Rejected, .Coercion, single = single, old = old)
			}
		}
	}
	// Execution limits also override a wider mount for ordinary output.
	s, ok := depth_case_mount(t, &h, high[:], gql.DEFAULT_LIMITS)
	if !ok {return}
	depth_case_limited(t, &s, &h, depth_case_query("{ plain(extend: true) }"), "a:plain:T r:plain:T")
	depth_case_expect(t, &s, &h, depth_case_Deep, depth_case_data("deep", depth_case_list_wire(13)), "a:deep:T r:deep:T")
}

depth_case_empty_mount :: proc(t: ^testing.T, s: gql.Result_Depth_Server, loc := #caller_location) {
	testing.expect(t, s.rules == nil && s.server.schema.types == nil && s.server.schema.queries == nil &&
		s.server.schema.mutations == nil && s.server.authorize == nil && s.server.host == nil &&
		s.server.limits == (gql.Limits{}), "failed mount must return a zero wrapper", loc = loc)
}

@(test)
depth_case_registration :: proc(t: ^testing.T) {
	h: depth_case_Host
	cases := [?]struct{field, arg: string, limit: int, err: gql.Config_Error}{
		{"deep", "extend", 1, .None},
		{"on", "extend", 256, .None},
		{"deep", "extend", 0, .Invalid_Limits},
		{"deep", "extend", -1, .Invalid_Limits},
		{"deep", "extend", 257, .Invalid_Limits},
		{"deep", "extend", max(int), .Invalid_Limits},
		{"deep", "extend", min(int), .Invalid_Limits},
		{"absent", "extend", 13, .Bad_Name},
		{"Deep", "extend", 13, .Bad_Name},
		{"__schema", "extend", 13, .Bad_Name},
		{"*", "extend", 13, .Bad_Name},
		{"", "extend", 13, .Bad_Name},
		{"deep", "", 13, .Bad_Name},
		{"deep", "Extend", 13, .Bad_Name},
		{"deep", "__extend", 13, .Bad_Name},
		{"mutationOnly", "extend", 13, .Bad_Name},
		{"nestedArg", "extend", 13, .Bad_Name},
		{"nestedArg", "opts", 13, .Bad_Type_Ref},
		{"tree", "extend", 13, .Bad_Type_Ref},
		{"list", "extend", 13, .Bad_Type_Ref},
		{"opaque", "extend", 13, .Bad_Type_Ref},
		{"badArg", "extend", 13, .Bad_Type_Ref},
		{"listArg", "extend", 13, .Bad_Type_Ref},
	}
	for c in cases {
		rules := [?]gql.Root_Result_Depth{{c.field, c.arg, c.limit}}
		s, err := gql.mount_with_result_depths(depth_case_schema(), depth_case_authorize, &h, depth_case_Limits, rules[:])
		testing.expectf(t, err == c.err, "%s.%s with %d: got %v, want %v", c.field, c.arg, c.limit, err, c.err)
		if c.err != .None {
			depth_case_empty_mount(t, s)
		} else if err == .None {
			testing.expect_value(t, len(s.rules), 1)
			testing.expect(t, raw_data(s.rules) == raw_data(rules[:]), "mount borrows the registration")
		}
	}

	args := [?]gql.Input_Field{
		{name = "extend", type = gql.ty("Boolean")},
		{name = "also", type = gql.ty_nn("Boolean")},
	}
	queries := [?]gql.Root{{"deep", args[:], gql.ty("JSON"), depth_case_resolve}}
	schema := gql.Schema{queries = queries[:]}
	valid := gql.Root_Result_Depth{"deep", "extend", 13}
	for candidate in ([?]gql.Root_Result_Depth{valid, {"deep", "also", 14}}) {
		rules := [?]gql.Root_Result_Depth{valid, candidate}
		s, err := gql.mount_with_result_depths(schema, depth_case_authorize, &h, depth_case_Limits, rules[:])
		testing.expect_value(t, err, gql.Config_Error.Duplicate)
		depth_case_empty_mount(t, s)
	}
	bad_name := gql.Root_Result_Depth{"missing", "extend", 13}
	bad_limit := gql.Root_Result_Depth{"deep", "extend", 257}
	for first_name in ([?]bool{true, false}) {
		rules := [3]gql.Root_Result_Depth{valid, bad_limit, bad_name}
		if first_name {rules[1], rules[2] = rules[2], rules[1]}
		s, err := gql.mount_with_result_depths(schema, depth_case_authorize, &h, depth_case_Limits, rules[:])
		testing.expect_value(t, err, gql.Config_Error.Bad_Name if first_name else .Invalid_Limits)
		depth_case_empty_mount(t, s)
	}
	testing.expect_value(t, h.n, 0)
}

@(test)
depth_case_mount_precedence :: proc(t: ^testing.T) {
	h: depth_case_Host
	bad := [?]gql.Root_Result_Depth{{"deep", "extend", -1}}
	required_cycle := [?]gql.Type_Def{
		{name = "Recursive", kind = .Input_Object, inputs = {{name = "next", type = gql.ty_nn("Recursive")}}},
	}
	default_cycle := [?]gql.Type_Def{
		{name = "Recursive", kind = .Input_Object, inputs = {{name = "next", type = gql.ty("Recursive"), default = {kind = .Object}, has_default = true}}},
	}
	// Use a root whose references resolve in both cycle-only schemas.
	cycle_queries := [?]gql.Root{depth_case_queries[0]}
	bad_ref := [?]gql.Root{{"deep", depth_case_optional[:], gql.ty("MissingType"), depth_case_resolve}}
	bad_default := [?]gql.Root{
		{"deep", {{name = "extend", type = gql.ty("Boolean"), default = {kind = .Int, i = 7}, has_default = true}}, gql.ty("JSON"), depth_case_resolve},
	}
	invalid := depth_case_Limits
	invalid.depth = 0
	cases := [?]struct{schema: gql.Schema, auth: gql.Authorize_Proc, limits: gql.Limits, err: gql.Config_Error}{
		{{}, nil, invalid, .Invalid_Limits},
		{{}, nil, depth_case_Limits, .No_Authorize},
		{{}, depth_case_authorize, depth_case_Limits, .No_Query_Roots},
		{{queries = bad_ref[:]}, depth_case_authorize, depth_case_Limits, .Bad_Type_Ref},
		{{queries = bad_default[:]}, depth_case_authorize, depth_case_Limits, .Bad_Default},
		{{required_cycle[:], cycle_queries[:], nil}, depth_case_authorize, depth_case_Limits, .Input_Cycle},
		{{default_cycle[:], cycle_queries[:], nil}, depth_case_authorize, depth_case_Limits, .Bad_Default},
	}
	for c in cases {
		_, baseline := gql.mount(c.schema, c.auth, &h, c.limits)
		testing.expect_value(t, baseline, c.err)
		s, err := gql.mount_with_result_depths(c.schema, c.auth, &h, c.limits, bad[:])
		testing.expect_value(t, err, c.err)
		depth_case_empty_mount(t, s)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)
	fail := Fail_Alloc{backing = mem.tracking_allocator(&track)}
	a := mem.Allocator{procedure = fail_alloc_proc, data = &fail}
	s: gql.Result_Depth_Server
	err: gql.Config_Error
	{
		context.allocator = a
		s, err = gql.mount_with_result_depths(depth_case_schema(), depth_case_authorize, &h, depth_case_Limits, bad[:])
	}
	testing.expect(t, fail.failed)
	testing.expect_value(t, err, gql.Config_Error.Out_Of_Memory)
	depth_case_empty_mount(t, s)
	life_clean(t, &track, 0)
	testing.expect_value(t, h.n, 0)
}

// Base digest depth 3; a child list and its containing object add two levels per edge.
depth_case_edges :: proc(edges: int) -> gql.Value {
	v := obj(fv("digest", obj(fv("value", gql.v_int(7)))))
	for _ in 0 ..< edges {v = obj(fv("children", list(v)))}
	return v
}

depth_case_edges_wire :: proc(edges: int) -> string {
	return fmt.tprintf("%s%s%s",
		strings.repeat(`{"children":[`, edges, context.temp_allocator), `{"digest":{"value":7}}`,
		strings.repeat("]}", edges, context.temp_allocator))
}

@(test)
depth_case_exact_raw_depth :: proc(t: ^testing.T) {
	h: depth_case_Host
	rules := [?]gql.Root_Result_Depth{{"deep", "extend", 131}, {"other", "extend", 256}}
	s, ok := depth_case_mount(t, &h, rules[:])
	if !ok {return}
	on :: "a:deep:T r:deep:T"
	off :: "a:deep:F r:deep:F"
	false_body :: `{"query":"{ deep(extend: false) }"}`
	for single in ([?]bool{false, true}) {
		h.value = depth_case_chain(12, gql.v_int(7))
		depth_case_expect(t, &s, &h, false_body, depth_case_data("deep", depth_case_list_wire(12)), off, single = single)
		h.value = depth_case_chain(13, gql.v_int(7))
		depth_case_limited(t, &s, &h, false_body, off, single = single)

		h.value = depth_case_edges(4)
		want := depth_case_data("deep", depth_case_edges_wire(4))
		depth_case_expect(t, &s, &h, false_body, want, off, single = single)
		depth_case_expect(t, &s, &h, depth_case_Deep, want, on, single = single)
		h.value = depth_case_edges(5)
		depth_case_limited(t, &s, &h, false_body, off, single = single)
		depth_case_expect(t, &s, &h, depth_case_Deep, depth_case_data("deep", depth_case_edges_wire(5)), on, single = single)

		h.value = depth_case_edges(64)
		depth_case_expect(t, &s, &h, depth_case_Deep, depth_case_data("deep", depth_case_edges_wire(64)), on, single = single)
		// One object outside the depth-131 edge fixture makes a 132nd level.
		h.value = obj(fv("extra", h.value))
		depth_case_limited(t, &s, &h, depth_case_Deep, on, single = single)

		h.other = depth_case_chain(256, gql.v_null(), object = true)
		other_body :: `{"query":"{ other(extend: true) }"}`
		wire := fmt.tprintf("%snull%s", strings.repeat(`{"v":`, 255, context.temp_allocator), strings.repeat("}", 255, context.temp_allocator))
		depth_case_expect(t, &s, &h, other_body, depth_case_data("other", wire), "a:other:T r:other:T", single = single)
		h.other = obj(fv("v", h.other))
		depth_case_limited(t, &s, &h, other_body, "a:other:T r:other:T", single = single)
	}

	// The last object value descends past two shallow siblings. Empty and null
	// leaves each consume a level, just as the mixed list/object containers do.
	small_rule := [?]gql.Root_Result_Depth{{"deep", "extend", 13}}
	mixed, mounted := depth_case_mount(t, &h, small_rule[:])
	if !mounted {return}
	for leaf in ([?]struct{value: gql.Value, wire: string}{{list(), "[]"}, {obj(), "{}"}, {gql.v_null(), "null"}, {{}, "null"}}) {
		h.value = obj(fv("first", gql.v_int(1)), fv("second", list()), fv("last", depth_case_chain(12, leaf.value, mixed = true)))
		wire := strings.concatenate({
			strings.repeat(`{"v":[`, 5, context.temp_allocator),
			`{"v":`, leaf.wire, `}`, strings.repeat("]}", 5, context.temp_allocator),
		}, context.temp_allocator)
		value_wire := strings.concatenate({`{"first":1,"second":[],"last":`, wire, `}`}, context.temp_allocator)
		depth_case_expect(t, &mixed, &h, depth_case_Deep, depth_case_data("deep", value_wire), on)
		h.value = obj(fv("first", gql.v_int(1)), fv("second", list()), fv("last", depth_case_chain(13, leaf.value, mixed = true)))
		depth_case_limited(t, &mixed, &h, depth_case_Deep, on)
	}
}

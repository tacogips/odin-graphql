package tests

// Regression tests for review.md F1 to F9 (round 2). Expected bodies and byte
// counts are derived by hand in comments; none depends on the code under test.

import gql ".."
import "../transport"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:testing"

// ---------------------------------------------------------------------------
// F3: duplicate keys in any object literal
// ---------------------------------------------------------------------------

@(test)
duplicate_literal_keys_are_rejected :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	// JSON scalar, nested in a list, an input object, and the merge probe where
	// `{x:1,x:1}` used to compare equal to `{x:1,x:2}`.
	expect_body(t, &f, `{"query":"{ echo(v: {a: 1, a: 2}) }"}`, rejected("VALIDATION"))
	expect_body(t, &f, `{"query":"{ echo(v: [{a: 1, b: {c: 1, c: 1}}]) }"}`, rejected("VALIDATION"))
	expect_body(
		t,
		&f,
		`{"query":"mutation { exportWorkflowDefinition(input: {workflowName: \"a\", workflowName: \"b\"}) { wroteToSource } }"}`,
		rejected("VALIDATION"),
	)
	expect_body(t, &f, `{"query":"{ a: echo(v: {x: 1, x: 1}) a: echo(v: {x: 1, x: 2}) }"}`, rejected("VALIDATION"))
	expect_calls(t, &f, 0)
	testing.expect_value(t, len(f.host.policy), 0)

	expect_body(t, &f, `{"query":"{ echo(v: {a: 1, b: 1}) }"}`, `{"data":{"echo":{"a":1,"b":1}}}`)
	expect_calls(t, &f, 1)
}

@(test)
nonnull_nested_pressure :: proc(t: ^testing.T) {
	f: Fixture
	f.host = host_make()
	defer host_destroy(&f.host)
	roots := [3]gql.Root{{name = "next", result = gql.ty("Int"), resolve = resolve}, {name = "rows", result = gql.ty_nn_list_nn_items("Row"), resolve = resolve}, {name = "item", result = gql.ty_nn("Item"), resolve = resolve}}
	schema := make_schema(false)
	schema.queries = roots[:]
	err: gql.Config_Error
	f.server, err = gql.mount(schema, authorize, &f.host, gql.default_limits())
	testing.expect_value(t, err, gql.Config_Error.None)
	alias := strings.repeat("a", 496, context.temp_allocator)
	query := strings.concatenate({`{"query":"{ `, alias, `: next b: rows { count: n } z: item { id } }"}`}, context.temp_allocator)
	got, resp := run(t, &f, query, small_response())
	testing.expect_value(t, got, `{"data":null,"errors":[{"message":"Internal error","path":["b",1,"count"],"extensions":{"code":"INTERNAL"}}]}`)
	testing.expect_value(t, resp.code, gql.Error_Code.Internal)
	testing.expect_value(t, resp.outcome, gql.Outcome.Failed)
	testing.expect_value(t, resp.limit, gql.Limit_Kind.None)
	expect_calls(t, &f, 2)
	testing.expect_value(t, f.host.calls[0], "Query:next")
	testing.expect_value(t, f.host.calls[1], "Query:rows")
	host_reset(&f.host)
	long_key := strings.repeat("k", 512, context.temp_allocator)
	query = strings.concatenate({`{"query":"{ b: rows { `, long_key, `: n } z: item { id } }"}`}, context.temp_allocator)
	got, resp = run(t, &f, query, small_response())
	testing.expect_value(t, got, null_data("RESOURCE_LIMIT", "response_bytes"))
	testing.expect_value(t, resp.outcome, gql.Outcome.Failed)
	testing.expect_value(t, resp.code, gql.Error_Code.Resource_Limit)
	testing.expect_value(t, resp.limit, gql.Limit_Kind.Response_Bytes)
	expect_calls(t, &f, 1)
	testing.expect_value(t, f.host.calls[0], "Query:rows")
	host_reset(&f.host)
	query = strings.concatenate({`{"query":"{ `, alias, `: next b: rows { count: n } z: item { id } }"}`}, context.temp_allocator)
	limits := small_response()
	limits.projected_nodes = 2
	got, resp = run(t, &f, query, limits)
	testing.expect_value(t, got, null_data("RESOURCE_LIMIT", "projected_nodes"))
	testing.expect_value(t, resp.limit, gql.Limit_Kind.Projected_Nodes)
	expect_calls(t, &f, 2)
	testing.expect_value(t, f.host.calls[0], "Query:next")
	testing.expect_value(t, f.host.calls[1], "Query:rows")
	host_reset(&f.host)
	query = strings.concatenate({`{"query":"{ `, alias, `: next b: item { id } z: rows { n } }"}`}, context.temp_allocator)
	got, resp = run(t, &f, query, small_response())
	testing.expect_value(t, got, null_data("RESOURCE_LIMIT", "response_bytes"))
	testing.expect_value(t, resp.outcome, gql.Outcome.Failed)
	testing.expect_value(t, resp.code, gql.Error_Code.Resource_Limit)
	testing.expect_value(t, resp.limit, gql.Limit_Kind.Response_Bytes)
	expect_calls(t, &f, 2)
	testing.expect_value(t, f.host.calls[0], "Query:next")
	testing.expect_value(t, f.host.calls[1], "Query:item")
	host_reset(&f.host)
	alias = strings.repeat("a", 470, context.temp_allocator)
	query = strings.concatenate({`{"query":"{ `, alias, `: next b: item { id } }"}`}, context.temp_allocator)
	got, resp = run(t, &f, query, small_response())
	testing.expect_value(t, got, strings.concatenate({`{"data":{"`, alias, `":-1,"b":{"id":"7"}}}`}, context.temp_allocator))
	testing.expect_value(t, resp.code, gql.Error_Code.None)
	expect_calls(t, &f, 2)
}

// ---------------------------------------------------------------------------
// F4: a reused variable is borrowed, not copied per use
// ---------------------------------------------------------------------------

// Peak bytes held by the allocator while `copies` root fields all use $l.
reuse_peak :: proc(t: ^testing.T, f: ^Fixture, copies: int) -> int {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"query":"query($l: [String]) {`)
	for i in 0 ..< copies {
		fmt.sbprintf(&sb, " a%d: color(l: $l)", i)
	}
	strings.write_string(&sb, ` }","variables":{"l":[`)
	for i in 0 ..< 900 {
		strings.write_string(&sb, i == 0 ? `"x"` : `,"x"`)
	}
	strings.write_string(&sb, `]}}`)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)
	resp, err := gql.execute_json(&f.server, &principal_token, transmute([]byte)strings.to_string(sb), gql.default_limits(), a)
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect_value(t, resp.outcome, gql.Outcome.Data)
	gql.destroy_response(&resp, a)
	testing.expectf(t, len(track.allocation_map) == 0, "%d leaked allocations", len(track.allocation_map))
	testing.expect_value(t, len(track.bad_free_array), 0)
	return int(track.peak_memory_allocated)
}

@(test)
reused_variable_does_not_amplify_arena :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	one := reuse_peak(t, &f, 1)
	many := reuse_peak(t, &f, 40)
	// A copy of 900 Values is about 86 KiB; 39 extra copies would add over 3 MiB.
	// Borrowing leaves only per-root bookkeeping (well under 512 KiB).
	testing.expectf(t, many < one + 512 * 1024, "peak grew from %d to %d bytes with 40 uses of one variable", one, many)
	expect_calls(t, &f, 41)
}

@(test)
variable_inside_literal_is_charged_per_copy :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	build :: proc(uses: int) -> string {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, `{"query":"query($v: JSON) {`)
		for i in 0 ..< uses {
			fmt.sbprintf(&sb, " a%d: echo(v: [$v])", i)
		}
		strings.write_string(&sb, ` }","variables":{"v":[`)
		for i in 0 ..< 900 {
			strings.write_string(&sb, i == 0 ? `0` : `,0`)
		}
		strings.write_string(&sb, `]}}`)
		return strings.to_string(sb)
	}
	// One copy: 901 decoded nodes plus 901 for the embedded copy fits 10000.
	_, one := run(t, &f, build(1))
	testing.expect_value(t, one.outcome, gql.Outcome.Data)
	expect_calls(t, &f, 1)
	host_reset(&f.host)
	// Twenty copies cost about 18000 nodes: refused before any resolver runs.
	got, _ := run(t, &f, build(20))
	testing.expect_value(t, got, rejected("RESOURCE_LIMIT", "input_value_nodes"))
	expect_calls(t, &f, 0)
}

// ---------------------------------------------------------------------------
// F6: response_bytes accounting
// ---------------------------------------------------------------------------

small_response :: proc() -> gql.Limits {
	l := gql.default_limits()
	l.response_bytes = 512
	return l
}

null_data :: proc(code, limit: string) -> string {
	// Same envelope as rejected(), plus the leading "data":null member.
	return strings.concatenate({`{"data":null,`, rejected(code, limit)[1:]}, context.temp_allocator)
}

@(test)
wrapper_bytes_are_reserved_before_later_roots :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	// Root 1 data is `{"<500 a>":1` = 1 + 502 + 1 + 1 = 505 bytes. That fits 512
	// on its own but not 512 - 9 = 503 once `{"data":` and `}` are reserved, so
	// the second mutation must never start.
	alias := strings.repeat("a", 500, context.temp_allocator)
	query := strings.concatenate({`{"query":"mutation { `, alias, `: next b: next }"}`}, context.temp_allocator)
	got, resp := run(t, &f, query, small_response())
	testing.expect_value(t, got, null_data("RESOURCE_LIMIT", "response_bytes"))
	testing.expect_value(t, resp.outcome, gql.Outcome.Failed)
	testing.expect_value(t, resp.limit, gql.Limit_Kind.Response_Bytes)
	testing.expect_value(t, f.host.counter, 1)
	expect_calls(t, &f, 1)
}

@(test)
nonnull_root_failure_is_not_replaced_by_buffer_pressure :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	resolver_failure := `{"data":null,"errors":[{"message":"Resolver failed","path":["boomNN"],"extensions":{"code":"RESOLVER"}}]}`
	// `{"<496 a>":-1` is 1 + 498 + 1 + 2 = 502 bytes; with the closing brace it
	// is 503, exactly the data allowance of 512 - 9. The failing non-null root
	// writes nothing and the third root never starts.
	near := strings.repeat("a", 496, context.temp_allocator)
	query := strings.concatenate({`{"query":"{ `, near, `: next boomNN z: item { id } }"}`}, context.temp_allocator)
	got, resp := run(t, &f, query, small_response())
	testing.expect_value(t, got, resolver_failure)
	testing.expect_value(t, resp.outcome, gql.Outcome.Failed)
	testing.expect_value(t, resp.code, gql.Error_Code.Resolver)
	expect_calls(t, &f, 2)

	// One byte more and the first root alone cannot fit: stop before boomNN.
	host_reset(&f.host)
	over := strings.repeat("a", 497, context.temp_allocator)
	query = strings.concatenate({`{"query":"{ `, over, `: next boomNN z: item { id } }"}`}, context.temp_allocator)
	got, resp = run(t, &f, query, small_response())
	testing.expect_value(t, got, null_data("RESOURCE_LIMIT", "response_bytes"))
	expect_calls(t, &f, 1)
}

@(test)
error_bytes_are_charged_before_later_roots :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	// The error object for `boom` is 78 bytes and its section wrapper 12, so the
	// data section may hold 512 - 9 - 12 - 78 = 413 bytes. With a key of L
	// bytes the data `{"<L>":-1,"boom":null}` is L + 19 bytes: L = 394 fits
	// exactly and the whole response is exactly 512 bytes.
	fit := strings.repeat("a", 394, context.temp_allocator)
	query := strings.concatenate({`{"query":"{ `, fit, `: next boom }"}`}, context.temp_allocator)
	got, resp := run(t, &f, query, small_response())
	testing.expect_value(t, resp.outcome, gql.Outcome.Partial)
	testing.expect_value(t, len(got), 512)
	testing.expect(t, strings.has_suffix(got, `,"errors":[{"message":"Resolver failed","path":["boom"],"extensions":{"code":"RESOLVER"}}]}`))
	expect_calls(t, &f, 2)

	// One byte more: the error pushes the total over, so the third root must not
	// run (it would have been dispatched before the final assembly failed).
	host_reset(&f.host)
	over := strings.repeat("a", 395, context.temp_allocator)
	query = strings.concatenate({`{"query":"{ `, over, `: next boom z: next }"}`}, context.temp_allocator)
	got, resp = run(t, &f, query, small_response())
	testing.expect_value(t, got, null_data("RESOURCE_LIMIT", "response_bytes"))
	testing.expect_value(t, resp.limit, gql.Limit_Kind.Response_Bytes)
	expect_calls(t, &f, 2)
}

// ---------------------------------------------------------------------------
// F9: coverage gaps
// ---------------------------------------------------------------------------

@(test)
nonnull_root_failure_halts_dispatch :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	resp := expect_body(
		t,
		&f,
		`{"query":"{ item { id } boomNN z: item { id } }"}`,
		`{"data":null,"errors":[{"message":"Resolver failed","path":["boomNN"],"extensions":{"code":"RESOLVER"}}]}`,
	)
	testing.expect_value(t, resp.outcome, gql.Outcome.Failed)
	expect_calls(t, &f, 2)
	testing.expect_value(t, f.host.calls[1], "Query:boomNN")

	host_reset(&f.host)
	resp = expect_body(
		t,
		&f,
		`{"query":"{ badNN z: item { id } }"}`,
		`{"data":null,"errors":[{"message":"Internal error","path":["badNN"],"extensions":{"code":"INTERNAL"}}]}`,
	)
	testing.expect_value(t, resp.outcome, gql.Outcome.Failed)
	testing.expect_value(t, resp.code, gql.Error_Code.Internal)
	expect_calls(t, &f, 1)
}

@(test)
omitted_variable_in_literal_uses_default_and_null_suppresses_it :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	q :: `mutation($w: Boolean) { exportWorkflowDefinition(input: {workflowName: \"a\", writeToSource: $w}) { wroteToSource } }`
	prefix :: `{"data":{"exportWorkflowDefinition":{"wroteToSource":`
	expect_body(t, &f, `{"query":"` + q + `"}`, prefix + `false}}}`) // omitted: schema default
	expect_body(t, &f, `{"query":"` + q + `","variables":{"w":null}}`, prefix + `null}}}`) // explicit null wins
	expect_body(t, &f, `{"query":"` + q + `","variables":{"w":true}}`, prefix + `true}}}`)
	expect_calls(t, &f, 3)
}

@(test)
unselected_operation_variables_are_coerced :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	// Design: every operation is validated and coerced so that authorization
	// sees all coerced roots. A missing required variable of the unselected
	// operation rejects the request before any resolver or policy call.
	expect_body(
		t,
		&f,
		`{"query":"query A($x: Int!) { color(i: $x) } query B { item { id } }","operationName":"B"}`,
		rejected("COERCION"),
	)
	expect_calls(t, &f, 0)
	testing.expect_value(t, len(f.host.policy), 0)
	expect_body(
		t,
		&f,
		`{"query":"query A($x: Int!) { color(i: $x) } query B { item { id } }","operationName":"B","variables":{"x":1}}`,
		`{"data":{"item":{"id":"7"}}}`,
	)
	// Both operations were authorized, only B ran.
	testing.expect_value(t, len(f.host.policy), 2)
	expect_calls(t, &f, 1)
}

error_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	return .Error
}

@(test)
authorize_error_fails_closed :: proc(t: ^testing.T) {
	h := host_make()
	defer host_destroy(&h)
	srv, merr := gql.mount(make_schema(), error_authorize, &h, gql.default_limits())
	testing.expect_value(t, merr, gql.Config_Error.None)
	if merr != .None {return}
	resp, err := gql.execute_json(&srv, &principal_token, transmute([]byte)string(`{"query":"{ item { id } }"}`), gql.default_limits())
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect_value(t, string(resp.body), rejected("FORBIDDEN"))
	testing.expect_value(t, resp.outcome, gql.Outcome.Rejected)
	testing.expect_value(t, len(h.calls), 0)
	gql.destroy_response(&resp, context.allocator)
}

// ---------------------------------------------------------------------------
// F1/F5: mount
// ---------------------------------------------------------------------------

mount_ok_root :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	return gql.v_int(1), .None
}

mount_allow :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	return .Allow
}

@(test)
mount_default_cycle_and_depth :: proc(t: ^testing.T) {
	roots := [1]gql.Root{{name = "a", result = gql.ty("Int"), resolve = mount_ok_root}}
	lim := gql.default_limits()
	try :: proc(types: []gql.Type_Def, roots: []gql.Root, l: gql.Limits) -> gql.Config_Error {
		_, err := gql.mount({types = types, queries = roots}, mount_allow, nil, l)
		return err
	}

	// `[]` instantiates no Node, so a recursive empty default is not expanding.
	empty := [1]gql.Type_Def{{name = "Node", kind = .Input_Object, inputs = {{name = "children", type = gql.ty_list_nn_items("Node"), default = gql.v_list(nil), has_default = true}}}}
	testing.expect_value(t, try(empty[:], roots[:], lim), gql.Config_Error.None)
	invalid := roots
	invalid[0].result = gql.ty("Node")
	testing.expect_value(t, try(empty[:], invalid[:], lim), gql.Config_Error.Position_Mismatch)
	shallow := lim
	shallow.depth = 1
	invalid[0].result = gql.Type_Ref{name = "Int", wrap = {.List, .List}}
	testing.expect_value(t, try(nil, invalid[:], shallow), gql.Config_Error.Bad_Type_Ref)
	// `[{}]` builds a Node whose default builds another: expanding.
	one := [1]gql.Value{gql.v_obj(nil)}
	expanding := [1]gql.Type_Def{{name = "Node", kind = .Input_Object, inputs = {{name = "children", type = gql.ty_list_nn_items("Node"), default = gql.v_list(one[:]), has_default = true}}}}
	testing.expect_value(t, try(expanding[:], roots[:], lim), gql.Config_Error.Bad_Default)

	// A host default nested far beyond `depth` is refused without deep recursion.
	deep := gql.v_int(1)
	for _ in 0 ..< 5000 {
		cell := make([]gql.Value, 1, context.temp_allocator)
		cell[0] = deep
		deep = gql.v_list(cell)
	}
	deep_root := [1]gql.Root{{name = "a", args = {{name = "i", type = gql.ty("Int"), default = deep, has_default = true}}, result = gql.ty("Int"), resolve = mount_ok_root}}
	testing.expect_value(t, try(nil, deep_root[:], lim), gql.Config_Error.Bad_Default)
}

@(test)
mount_allocation_failure_sweep :: proc(t: ^testing.T) {
	// Coercing the default needs more than the initial 16 KiB arena block.
	wide: [512]gql.Value
	for &v in wide {v = gql.v_int(3)}
	roots := [1]gql.Root {
		{name = "a", args = {{name = "n", type = gql.ty("Node")}, {name = "i", type = gql.ty_list("Int"), default = gql.v_list(wide[:]), has_default = true}}, result = gql.ty("Int"), resolve = mount_ok_root},
	}
	types := [2]gql.Type_Def {
		{name = "Node", kind = .Input_Object, inputs = {{name = "children", type = gql.ty_list_nn_items("Node"), default = gql.v_list(nil), has_default = true}, {name = "tag", type = gql.ty("String"), default = gql.v_str("t"), has_default = true}}},
		{name = "Other", kind = .Input_Object, inputs = {{name = "x", type = gql.ty("Int")}}},
	}

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)

	failures := 0
	completed := false
	saved := context.allocator
	for n in 0 ..< 200 {
		fa := Fail_Alloc {
			backing = mem.tracking_allocator(&track),
			left    = n,
		}
		context.allocator = mem.Allocator {
			procedure = fail_alloc_proc,
			data      = &fa,
		}
		server, err := gql.mount({types = types[:], queries = roots[:]}, mount_allow, nil, gql.default_limits())
		context.allocator = saved
		testing.expect_value(t, fa.failed, err != .None)
		if err != .None {
			failures += 1
			testing.expectf(t, err == .Out_Of_Memory, "n=%d: got %v, want Out_Of_Memory", n, err)
			testing.expect(t, server.authorize == nil)
		} else {
			testing.expect(t, server.authorize != nil)
		}
		testing.expectf(t, len(track.allocation_map) == 0, "n=%d: %d leaked allocations", n, len(track.allocation_map))
		testing.expect_value(t, len(track.bad_free_array), 0)
		if !fa.failed {
			completed = true
			break
		}
	}
	testing.expect(t, failures > 1)
	testing.expect(t, completed, "sweep never reached a failure-free run")
}

// ---------------------------------------------------------------------------
// F2/F7/F9: transport
// ---------------------------------------------------------------------------

@(test)
transport_requires_server_and_identify :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)
	// Both checks happen before accept, so nothing needs to connect.
	_, err := transport.serve_one(r.listener, nil, identify, &r.identity, gql.default_limits())
	testing.expect_value(t, err, transport.Serve_Error.Invalid_Config)
	_, err = transport.serve_one(r.listener, &f.server, nil, &r.identity, gql.default_limits())
	testing.expect_value(t, err, transport.Serve_Error.Invalid_Config)
}

@(test)
transport_allocation_failure_sweep :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)

	request := post(`{"query":"{ item { id } }"}`)
	failures := 0
	completed := false
	for n in 0 ..< 400 {
		client, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.port})
		testing.expect(t, derr == nil)
		if derr != nil {return}
		net.send_tcp(client, transmute([]byte)request)
		fa := Fail_Alloc {
			backing = mem.tracking_allocator(&track),
			left    = n,
		}
		a := mem.Allocator {
			procedure = fail_alloc_proc,
			data      = &fa,
		}
		status, serr := transport.serve_one(r.listener, &f.server, identify, &r.identity, gql.default_limits(), a)
		buf := make([dynamic]byte, context.temp_allocator)
		chunk: [1024]byte
		for {
			count, rerr := net.recv_tcp(client, chunk[:])
			if rerr != nil || count <= 0 {break}
			append(&buf, ..chunk[:count])
		}
		net.close(client)
		head, body := split_reply(t, string(buf[:]))
		expect_status_line(t, head, status)
		testing.expect_value(t, fa.failed, serr != .None)
		if serr != .None {
			failures += 1
			// Even when the request allocator is exhausted the reply is a
			// complete, valid 500 with the fixed INTERNAL body.
			testing.expectf(t, status == 500 && serr == .Out_Of_Memory, "n=%d: status %d err %v", n, status, serr)
			testing.expectf(t, body == rejected("INTERNAL"), "n=%d: body %q", n, body)
		} else {
			testing.expectf(t, status == 200 && serr == .None, "n=%d: status %d err %v", n, status, serr)
			testing.expectf(t, body == `{"data":{"item":{"id":"7"}}}`, "n=%d: body %q", n, body)
		}
		testing.expectf(t, len(track.allocation_map) == 0, "n=%d: %d leaked allocations", n, len(track.allocation_map))
		testing.expect_value(t, len(track.bad_free_array), 0)
		if !fa.failed {
			completed = true
			break
		}
	}
	testing.expect(t, failures > 0)
	testing.expect(t, completed, "sweep never reached a failure-free run")
}

@(test)
transport_internal_failure_maps_to_500 :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)

	status, reply := exchange(t, &r, &f, {post(`{"query":"{ badNN }"}`)})
	testing.expect_value(t, status, 500)
	head, body := split_reply(t, reply)
	testing.expect(t, strings.has_prefix(head, "HTTP/1.1 500 Internal Server Error\r\n"))
	testing.expect_value(t, body, `{"data":null,"errors":[{"message":"Internal error","path":["badNN"],"extensions":{"code":"INTERNAL"}}]}`)

	// A non-null resolver failure is a RESOLVER error: the request still succeeded.
	status, reply = exchange(t, &r, &f, {post(`{"query":"{ boomNN }"}`)})
	testing.expect_value(t, status, 200)
	_, body = split_reply(t, reply)
	testing.expect_value(t, body, `{"data":null,"errors":[{"message":"Resolver failed","path":["boomNN"],"extensions":{"code":"RESOLVER"}}]}`)
}

// Cases A, B and C over real loopback HTTP; each reply must equal the bytes
// execute_json produces for the same body.
@(test)
transport_cases_a_b_c_over_tcp :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)

	Case :: struct {
		body, want: string,
	}
	cases := [?]Case {
		{`{"query":"` + A_DOC + `","operationName":"Read"}`, `{"data":{"alias":{"id":"fixture"}}}`},
		{`{"query":"` + A_DOC + `","operationName":"Run"}`, `{"data":{"runPluginAction":{"accepted":true}}}`},
		{
			`{"query":"mutation { exportWorkflowDefinition(input: {workflowName: \"demo\"}) { files {path content} wroteToSource } }"}`,
			`{"data":{"exportWorkflowDefinition":{"files":[{"path":"a","content":"x"}],"wroteToSource":false}}}`,
		},
		{`{"query":"` + C_DOC + `","variables":{"show":true}}`, `{"data":{"z":{"b":"L","id":"7"}}}`},
		{`{"query":"` + C_DOC + `","variables":{"show":false}}`, `{"data":{"z":{"id":"7"},"a":{"id":"7"}}}`},
	}
	for c, i in cases {
		status, reply := exchange(t, &r, &f, {post(c.body)})
		testing.expectf(t, status == 200, "case %d: status %d", i, status)
		_, body := split_reply(t, reply)
		testing.expectf(t, body == c.want, "case %d: body %s", i, body)
		direct, _ := run(t, &f, c.body)
		testing.expectf(t, direct == body, "case %d: transport differs from execute_json: %s", i, direct)
	}
}

@(test)
nonnull_completion_under_prefix_pressure :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)
	alias := strings.repeat("a", 496, context.temp_allocator)
	query := strings.concatenate({`{"query":"{ `, alias, `: next }"}`}, context.temp_allocator)
	got, resp := run(t, &f, query, small_response())
	testing.expect_value(t, got, strings.concatenate({`{"data":{"`, alias, `":-1}}`}, context.temp_allocator))
	testing.expect_value(t, len(got), 512)
	expect_calls(t, &f, 1)
	host_reset(&f.host)
	query = strings.concatenate({`{"query":"{ `, alias, `: next badNN z: item { id } }"}`}, context.temp_allocator)
	got, resp = run(t, &f, query, small_response())
	testing.expect_value(t, got, `{"data":null,"errors":[{"message":"Internal error","path":["badNN"],"extensions":{"code":"INTERNAL"}}]}`)
	testing.expect_value(t, resp.outcome, gql.Outcome.Failed)
	testing.expect_value(t, resp.code, gql.Error_Code.Internal)
	testing.expect_value(t, resp.limit, gql.Limit_Kind.None)
	expect_calls(t, &f, 2)
	testing.expect_value(t, f.host.calls[0], "Query:next")
	testing.expect_value(t, f.host.calls[1], "Query:badNN")
}

@(test)
error_response_allocation_failure_sweep :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)
	codes := [2]gql.Error_Code{.Bad_Request, .Resource_Limit}
	for code in codes {
		limit := code == .Resource_Limit ? gql.Limit_Kind.Body_Bytes : .None
		failures := 0
		succeeded := false
		for n in 0 ..< 100 {
			fa := Fail_Alloc{backing = mem.tracking_allocator(&track), left = n}
			a := mem.Allocator{procedure = fail_alloc_proc, data = &fa}
			resp := gql.error_response(code, limit, a)
			if fa.failed {
				failures += 1
				testing.expect(t, resp.body == nil)
				testing.expect_value(t, resp.code, gql.Error_Code.None)
				testing.expect_value(t, resp.limit, gql.Limit_Kind.None)
				testing.expect_value(t, resp.outcome, gql.Outcome(0))
			} else {
				succeeded = true
				want := code == .Resource_Limit ? rejected("RESOURCE_LIMIT", "body_bytes") : rejected("BAD_REQUEST")
				testing.expect_value(t, string(resp.body), want)
				testing.expect_value(t, resp.code, code)
				testing.expect_value(t, resp.limit, limit)
				testing.expect_value(t, resp.outcome, gql.Outcome.Rejected)
				gql.destroy_response(&resp, a)
				testing.expect(t, resp.body == nil)
			}
			testing.expect_value(t, len(track.allocation_map), 0)
			testing.expect_value(t, len(track.bad_free_array), 0)
			if !fa.failed {break}
		}
		testing.expect(t, failures > 1)
		testing.expect(t, succeeded)
	}
}

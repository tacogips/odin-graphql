package tests

import gql ".."
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

expect_calls :: proc(t: ^testing.T, f: ^Fixture, n: int, loc := #caller_location) {
	testing.expectf(t, len(f.host.calls) == n, "resolver calls: got %d want %d", len(f.host.calls), n, loc = loc)
}

// ---------------------------------------------------------------------------
// A. Service preflight fixture
// ---------------------------------------------------------------------------

A_DOC :: `query Read($id: String = \"fixture\") { ...Root }\nmutation Run { runPluginAction(id: \"fixture\", action: \"a\", workflow: \"noko/a\") { accepted } }\nfragment Root on Query { alias: plugin(id: $id) { id } }`

@(test)
case_a_read_and_run :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	expect_body(t, &f, `{"query":"` + A_DOC + `","operationName":"Read"}`, `{"data":{"alias":{"id":"fixture"}}}`)
	testing.expect_value(t, len(f.host.policy), 2)
	testing.expect_value(t, f.host.policy[0], "Query:plugin")
	testing.expect_value(t, f.host.policy[1], "Mutation:runPluginAction")
	expect_calls(t, &f, 1)

	host_reset(&f.host)
	expect_body(t, &f, `{"query":"` + A_DOC + `","operationName":"Run"}`, `{"data":{"runPluginAction":{"accepted":true}}}`)
	expect_calls(t, &f, 1)
	testing.expect_value(t, f.host.calls[0], "Mutation:runPluginAction")
}

@(test)
case_a_selection_and_policy :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	expect_body(t, &f, `{"query":"` + A_DOC + `"}`, rejected("OPERATION_SELECTION"))
	expect_body(t, &f, `{"query":"` + A_DOC + `","operationName":"Nope"}`, rejected("OPERATION_SELECTION"))
	expect_calls(t, &f, 0)

	f.host.run_grant = false
	expect_body(t, &f, `{"query":"` + A_DOC + `","operationName":"Read"}`, rejected("FORBIDDEN"))
	expect_calls(t, &f, 0)

	f.host.run_grant = true
	expect_body(t, &f, `{"query":"` + A_DOC + `","operationName":"Run","variables":{"id":"other"}}`, rejected("FORBIDDEN"))
	expect_calls(t, &f, 0)

	// A denied root under @skip is still authorized.
	expect_body(
		t,
		&f,
		`{"query":"{ plugin(id: \"fixture\") { id } x: plugin(id: \"other\") @skip(if: true) { id } }"}`,
		rejected("FORBIDDEN"),
	)
	expect_calls(t, &f, 0)

	// Aliased __typename inside a fragment is explicitly unsupported.
	expect_body(t, &f, `{"query":"query Q { ...F }\nfragment F on Query { a: __typename }"}`, rejected("UNSUPPORTED"))
	expect_calls(t, &f, 0)
}

// ---------------------------------------------------------------------------
// B. Service definition fixtures
// ---------------------------------------------------------------------------

@(test)
case_b_definition :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	expect_body(
		t,
		&f,
		`{"query":"mutation { exportWorkflowDefinition(input: {workflowName: \"demo\"}) { files {path content} wroteToSource } }"}`,
		`{"data":{"exportWorkflowDefinition":{"files":[{"path":"a","content":"x"}],"wroteToSource":false}}}`,
	)
	expect_calls(t, &f, 1)
	expect_body(
		t,
		&f,
		`{"query":"{ workflowDefinitionHistory(workflowName: \"demo\", limit: 2) { actor reason operation retained } }"}`,
		`{"data":{"workflowDefinitionHistory":[{"actor":"u1","reason":"r1","operation":"save","retained":true},{"actor":"u2","reason":null,"operation":"edit","retained":false}]}}`,
	)
}

// ---------------------------------------------------------------------------
// C. Independent schema: directives, merging, serial mutations
// ---------------------------------------------------------------------------

C_DOC :: `query Q($show: Boolean!) { z: item { ... on Item @include(if: $show) { b: label } id } a: item @skip(if: $show) { id } }`

@(test)
case_c_directives :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	expect_body(t, &f, `{"query":"` + C_DOC + `","variables":{"show":true}}`, `{"data":{"z":{"b":"L","id":"7"}}}`)
	expect_calls(t, &f, 1)
	host_reset(&f.host)
	expect_body(t, &f, `{"query":"` + C_DOC + `","variables":{"show":false}}`, `{"data":{"z":{"id":"7"},"a":{"id":"7"}}}`)
	expect_calls(t, &f, 2)
	host_reset(&f.host)
	expect_body(t, &f, `{"query":"{ a: item @skip(if: true) { id } }"}`, `{"data":{}}`)
	expect_calls(t, &f, 0)
}

@(test)
case_c_merging :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	expect_body(
		t,
		&f,
		`{"query":"{ a: item { id } ...F }\nfragment F on Query { a: item { label } }"}`,
		`{"data":{"a":{"id":"7","label":"L"}}}`,
	)
	expect_calls(t, &f, 1)
	host_reset(&f.host)
	expect_body(t, &f, `{"query":"{ a: item { id } a: plugin(id: \"fixture\") { id } }"}`, rejected("VALIDATION"))
	expect_body(t, &f, `{"query":"{ item { id } x: item @skip(if: true) { nope } }"}`, rejected("UNKNOWN_FIELD"))
	expect_calls(t, &f, 0)
	// Same name in query and mutation resolves per kind.
	expect_body(t, &f, `{"query":"{ next }"}`, `{"data":{"next":-1}}`)
}

@(test)
case_c_serial_mutations :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	expect_body(t, &f, `{"query":"mutation { a: next b: next }"}`, `{"data":{"a":1,"b":2}}`)
	testing.expect_value(t, f.host.counter, 2)
	host_reset(&f.host)
	expect_body(t, &f, `{"query":"mutation { a: next b: next(by: \"x\") }"}`, rejected("COERCION"))
	testing.expect_value(t, f.host.counter, 0)
	expect_calls(t, &f, 0)
}

// ---------------------------------------------------------------------------
// D. Negative and boundary matrix
// ---------------------------------------------------------------------------

@(test)
case_d_rejections :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	Case :: struct {
		body, code: string,
	}
	cases := [?]Case {
		{`[]`, "BAD_REQUEST"},
		{`{}`, "BAD_REQUEST"},
		{`{"query":"{ next }","x":1}`, "BAD_REQUEST"},
		{`{"query":"{ next }","query":"{ next }"}`, "BAD_REQUEST"},
		{`{"query":"{ next }"} x`, "BAD_REQUEST"},
		{`{"query":"{ next }","variables":[]}`, "BAD_REQUEST"},
		{`{"query":"{ item { id }"}`, "SYNTAX"},
		{`{"query":"{ __typename }"}`, "UNSUPPORTED"},
		{`{"query":"subscription { next }"}`, "UNSUPPORTED"},
		{`{"query":"type A { a: Int }"}`, "UNSUPPORTED"},
		{`{"query":"{ item @defer { id } }"}`, "UNSUPPORTED"},
		{`{"query":"{ color(l: \"\"\"x\"\"\") }"}`, "UNSUPPORTED"},
		{`{"query":""}`, "OPERATION_SELECTION"},
		{`{"query":"{ item { id } }\nfragment A on Item { ...B }\nfragment B on Item { ...A }"}`, "VALIDATION"},
		{`{"query":"{ item { id } }\nfragment A on Item { id }"}`, "VALIDATION"},
		{`{"query":"{ ...Z }"}`, "VALIDATION"},
		{`{"query":"query A { next } query A { next }"}`, "VALIDATION"},
		{`{"query":"query { next } query B { next }"}`, "VALIDATION"},
		{`{"query":"{ item }"}`, "VALIDATION"},
		{`{"query":"{ next { x } }"}`, "VALIDATION"},
		{`{"query":"{ item { id(x: 1) } }"}`, "VALIDATION"},
		{`{"query":"{ color(i: $z) }"}`, "VALIDATION"},
		{`{"query":"query($a: Int) { item { id } }"}`, "VALIDATION"},
		{`{"query":"query($a: Int, $b: Int = $a) { color(i: $b) }"}`, "VALIDATION"},
		{`{"query":"{ item @skip { id } }"}`, "VALIDATION"},
		{`{"query":"{ item @skip(if: true) @skip(if: false) { id } }"}`, "VALIDATION"},
		{`{"query":"{ color(zzz: 1) }"}`, "VALIDATION"},
		{`{"query":"{ color(i: 1, i: 2) }"}`, "VALIDATION"},
		{`{"query":"{ item { ... on Plugin { id } } }"}`, "VALIDATION"},
		{`{"query":"{ color(i: 3000000000) }"}`, "COERCION"},
		{`{"query":"{ color(c: \"RED\") }"}`, "COERCION"},
		{`{"query":"{ color(c: BLUE) }"}`, "COERCION"},
		{`{"query":"query($i: Int!) { color(i: $i) }"}`, "COERCION"},
		{`{"query":"query($i: Int) { color(i: $i) }","variables":{"i":2147483648}}`, "COERCION"},
		{`{"query":"query($l: [String]) { color(l: $l) }","variables":{"l":["a",1]}}`, "COERCION"},
		{`{"query":"{ nope }"}`, "UNKNOWN_FIELD"},
		{`{"query":"{ item { nope } }"}`, "UNKNOWN_FIELD"},
	}
	for c in cases {
		got, _ := run(t, &f, c.body)
		testing.expectf(t, got == rejected(c.code), "%s\n got:  %s\n want: %s", c.body, got, rejected(c.code))
	}
	expect_calls(t, &f, 0)
}

@(test)
case_d_accepted_coercions :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	ok := `{"data":{"color":1}}`
	expect_body(t, &f, `{"query":"query($c: Color) { color(c: $c) }","variables":{"c":"RED"}}`, ok)
	expect_body(t, &f, `{"query":"{ color(c: GREEN, l: \"single\", i: 5) }"}`, ok)
	expect_body(t, &f, `{"query":"query($i: Int) { color(i: $i) }","variables":{"i":2147483647}}`, ok)
	expect_body(t, &f, `{"query":"query($i: Int) { color(i: $i) }","variables":{"i":null}}`, ok)
	expect_body(t, &f, `{"query":"query($i: Int = 4) { color(i: $i) }"}`, ok)
	expect_body(t, &f, `{"query":"query($i: Int = 4) { color(i: $i) }","variables":{"unused":1}}`, ok)
}

@(test)
case_d_execution_errors :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	expect_body(
		t,
		&f,
		`{"query":"{ boom }"}`,
		`{"data":{"boom":null},"errors":[{"message":"Resolver failed","path":["boom"],"extensions":{"code":"RESOLVER"}}]}`,
	)
	expect_body(
		t,
		&f,
		`{"query":"{ bad }"}`,
		`{"data":{"bad":null},"errors":[{"message":"Internal error","path":["bad"],"extensions":{"code":"INTERNAL"}}]}`,
	)
	// Non-null violation at list index 1 propagates to the nullable root.
	expect_body(
		t,
		&f,
		`{"query":"{ rows { n } }"}`,
		`{"data":{"rows":null},"errors":[{"message":"Internal error","path":["rows",1,"n"],"extensions":{"code":"INTERNAL"}}]}`,
	)
	expect_body(t, &f, `{"query":"{ pair { a b } }"}`, `{"data":{"pair":{"a":1,"b":null}}}`)
	expect_body(t, &f, `{"query":"{ text }"}`, `{"data":{"text":"\"\\\n\t\u0001é"}}`)
	// Extra members the resolver returned are never projected.
	expect_body(t, &f, `{"query":"{ plugin(id: \"fixture\") { id } }"}`, `{"data":{"plugin":{"id":"fixture"}}}`)
}

@(test)
case_d_hidden_equals_absent :: proc(t: ^testing.T) {
	with: Fixture
	without: Fixture
	if !fixture_init(t, &with) || !fixture_init(t, &without, false) {return}
	defer host_destroy(&with.host)
	defer host_destroy(&without.host)

	want := rejected("UNKNOWN_FIELD")
	a, _ := run(t, &with, `{"query":"{ nope }"}`)
	b, _ := run(t, &with, `{"query":"mutation { nope }"}`)
	c, _ := run(t, &without, `{"query":"mutation { nope }"}`)
	d, _ := run(t, &without, `{"query":"mutation { next }"}`)
	for got in ([?]string{a, b, c, d}) {
		testing.expect_value(t, got, want)
	}
}

limits_with :: proc(set: proc(l: ^gql.Limits)) -> gql.Limits {
	l := gql.default_limits()
	set(&l)
	return l
}

@(test)
case_d_limits :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	q := `{"query":"{ item { id } }"}`
	ok := `{"data":{"item":{"id":"7"}}}`
	// tokens: { item { id } } is 6 lexemes; comments count as well.
	expect_body(t, &f, q, ok, limits_with(proc(l: ^gql.Limits) {l.tokens = 6}))
	expect_body(t, &f, q, rejected("RESOURCE_LIMIT", "tokens"), limits_with(proc(l: ^gql.Limits) {l.tokens = 5}))
	expect_body(
		t,
		&f,
		`{"query":"{ item { id } } # c"}`,
		rejected("RESOURCE_LIMIT", "tokens"),
		limits_with(proc(l: ^gql.Limits) {l.tokens = 6}),
	)
	// document_bytes: "{ item { id } }" is 15 bytes.
	expect_body(t, &f, q, ok, limits_with(proc(l: ^gql.Limits) {l.document_bytes = 15}))
	expect_body(t, &f, q, rejected("RESOURCE_LIMIT", "document_bytes"), limits_with(proc(l: ^gql.Limits) {l.document_bytes = 14}))
	// body_bytes
	expect_body(t, &f, q, ok, limits_with(proc(l: ^gql.Limits) {l.body_bytes = 27}))
	expect_body(t, &f, q, rejected("RESOURCE_LIMIT", "body_bytes"), limits_with(proc(l: ^gql.Limits) {l.body_bytes = 26}))
	// depth of parsed selections
	expect_body(t, &f, q, ok, limits_with(proc(l: ^gql.Limits) {l.depth = 2}))
	expect_body(t, &f, q, rejected("RESOURCE_LIMIT", "depth"), limits_with(proc(l: ^gql.Limits) {l.depth = 1}))
	// selections: item, id = 2
	expect_body(t, &f, q, ok, limits_with(proc(l: ^gql.Limits) {l.selections = 2}))
	expect_body(t, &f, q, rejected("RESOURCE_LIMIT", "selections"), limits_with(proc(l: ^gql.Limits) {l.selections = 1}))
	expect_calls(t, &f, 5)
	host_reset(&f.host)
	// aliases
	aq := `{"query":"{ a: item { id } b: item { id } }"}`
	expect_body(t, &f, aq, rejected("RESOURCE_LIMIT", "aliases"), limits_with(proc(l: ^gql.Limits) {l.aliases = 1}))
	// root_fields counts expanded roots before merging
	expect_body(t, &f, aq, rejected("RESOURCE_LIMIT", "root_fields"), limits_with(proc(l: ^gql.Limits) {l.root_fields = 1}))
	expect_calls(t, &f, 0)
	// fragment expansions count repeats
	fq := `{"query":"{ ...F ...F }\nfragment F on Query { item { id } }"}`
	expect_body(t, &f, fq, `{"data":{"item":{"id":"7"}}}`, limits_with(proc(l: ^gql.Limits) {l.fragment_expansions = 2}))
	expect_body(t, &f, fq, rejected("RESOURCE_LIMIT", "fragment_expansions"), limits_with(proc(l: ^gql.Limits) {l.fragment_expansions = 1}))
}

@(test)
case_d_result_and_output_limits :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	big := `{"query":"{ big }"}`
	// big returns a list of 50 ints: 51 raw nodes and 51 projected nodes.
	expect_body(
		t,
		&f,
		big,
		`{"data":null,"errors":[{"message":"Resource limit exceeded","extensions":{"code":"RESOURCE_LIMIT","limit":"result_nodes"}}]}`,
		limits_with(proc(l: ^gql.Limits) {l.result_nodes = 50}),
	)
	expect_calls(t, &f, 1)
	host_reset(&f.host)
	expect_body(
		t,
		&f,
		big,
		`{"data":null,"errors":[{"message":"Resource limit exceeded","extensions":{"code":"RESOURCE_LIMIT","limit":"projected_nodes"}}]}`,
		limits_with(proc(l: ^gql.Limits) {l.projected_nodes = 50}),
	)
	got, resp := run(t, &f, big, limits_with(proc(l: ^gql.Limits) {l.projected_nodes = 51; l.result_nodes = 51}))
	testing.expect_value(t, resp.outcome, gql.Outcome.Data)
	testing.expectf(t, strings.has_prefix(got, `{"data":{"big":[0,1,2,`), "got %s", got)

	// response_bytes: {"data":{"echo":"..."}} adds 20 bytes around the string.
	small := limits_with(proc(l: ^gql.Limits) {l.response_bytes = 512})
	fit := fmt.tprintf("%s%s%s", `{"query":"query($v: JSON) { echo(v: $v) }","variables":{"v":"`, strings.repeat("a", 492, context.temp_allocator), `"}}`)
	over := fmt.tprintf("%s%s%s", `{"query":"query($v: JSON) { echo(v: $v) }","variables":{"v":"`, strings.repeat("a", 493, context.temp_allocator), `"}}`)
	got, resp = run(t, &f, fit, small)
	testing.expect_value(t, resp.outcome, gql.Outcome.Data)
	testing.expect_value(t, len(got), 512)
	got, resp = run(t, &f, over, small)
	testing.expect_value(
		t,
		got,
		`{"data":null,"errors":[{"message":"Resource limit exceeded","extensions":{"code":"RESOURCE_LIMIT","limit":"response_bytes"}}]}`,
	)
	testing.expect_value(t, resp.limit, gql.Limit_Kind.Response_Bytes)
}

@(test)
case_d_variable_depth :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	nest :: proc(k: int) -> string {
		return fmt.tprintf("%s1%s", strings.repeat("[", k, context.temp_allocator), strings.repeat("]", k, context.temp_allocator))
	}
	mk :: proc(v: string) -> string {
		return fmt.tprintf("%s%s%s", `{"query":"query($v: JSON) { echo(v: $v) }","variables":{"v":`, v, `}}`)
	}
	ok31 := nest(31)
	expect_body(t, &f, mk(ok31), fmt.tprintf("%s%s%s", `{"data":{"echo":`, ok31, `}}`))
	expect_body(t, &f, mk(nest(32)), rejected("RESOURCE_LIMIT", "depth"))
}

@(test)
case_d_budget_arithmetic :: proc(t: ^testing.T) {
	MAXV :: max(u64)
	testing.expect(t, gql.budget_can_charge(10, 0, 10))
	testing.expect(t, gql.budget_can_charge(10, 10, 0))
	testing.expect(t, !gql.budget_can_charge(10, 10, 1))
	testing.expect(t, !gql.budget_can_charge(10, 11, 0))
	testing.expect(t, !gql.budget_can_charge(MAXV, MAXV, 1))
	testing.expect(t, !gql.budget_can_charge(MAXV, 1, MAXV))
	testing.expect(t, gql.budget_can_charge(MAXV, 0, MAXV))
	testing.expect_value(t, gql.budget_next_used(10, 4, 6), u64(10))
	testing.expect_value(t, gql.budget_next_used(10, 4, 7), u64(4))
}

@(test)
case_d_mount_rejections :: proc(t: ^testing.T) {
	ok_root := proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
		return {}, .None
	}
	base_root := gql.Root {
		name    = "a",
		result  = gql.ty("Int"),
		resolve = ok_root,
	}
	roots := [1]gql.Root{base_root}
	allow :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {return .Allow}

	try :: proc(s: gql.Schema, a: gql.Authorize_Proc, l: gql.Limits) -> gql.Config_Error {
		_, err := gql.mount(s, a, nil, l)
		return err
	}
	lim := gql.default_limits()
	testing.expect_value(t, try({queries = roots[:]}, allow, lim), gql.Config_Error.None)
	testing.expect_value(t, try({queries = roots[:]}, nil, lim), gql.Config_Error.No_Authorize)
	testing.expect_value(t, try({}, allow, lim), gql.Config_Error.No_Query_Roots)
	bad_lim := lim
	bad_lim.response_bytes = 10
	testing.expect_value(t, try({queries = roots[:]}, allow, bad_lim), gql.Config_Error.Invalid_Limits)
	bad_lim = lim
	bad_lim.tokens = 0
	testing.expect_value(t, try({queries = roots[:]}, allow, bad_lim), gql.Config_Error.Invalid_Limits)

	nores := [1]gql.Root{{name = "a", result = gql.ty("Int")}}
	testing.expect_value(t, try({queries = nores[:]}, allow, lim), gql.Config_Error.Missing_Resolver)
	reserved := [1]gql.Root{{name = "__a", result = gql.ty("Int"), resolve = ok_root}}
	testing.expect_value(t, try({queries = reserved[:]}, allow, lim), gql.Config_Error.Reserved_Name)
	dup := [2]gql.Root{base_root, base_root}
	testing.expect_value(t, try({queries = dup[:]}, allow, lim), gql.Config_Error.Duplicate)

	// Object type used as an argument type.
	objs := [1]gql.Type_Def{{name = "O", kind = .Object, fields = {{"x", gql.ty("Int")}}}}
	obj_arg := [1]gql.Root{{name = "a", args = {{name = "o", type = gql.ty("O")}}, result = gql.ty("Int"), resolve = ok_root}}
	testing.expect_value(t, try({types = objs[:], queries = obj_arg[:]}, allow, lim), gql.Config_Error.Position_Mismatch)

	// Required input cycle and expanding default cycle.
	req_cycle := [2]gql.Type_Def {
		{name = "A", kind = .Input_Object, inputs = {{name = "b", type = gql.ty_nn("B")}}},
		{name = "B", kind = .Input_Object, inputs = {{name = "a", type = gql.ty_nn("A")}}},
	}
	testing.expect_value(t, try({types = req_cycle[:], queries = roots[:]}, allow, lim), gql.Config_Error.Input_Cycle)
	exp_cycle := [1]gql.Type_Def {
		{
			name = "A",
			kind = .Input_Object,
			inputs = {{name = "next", type = gql.ty("A"), default = gql.v_obj(nil), has_default = true}},
		},
	}
	testing.expect_value(t, try({types = exp_cycle[:], queries = roots[:]}, allow, lim), gql.Config_Error.Bad_Default)

	// Invalid default and double non-null.
	bad_default := [1]gql.Root{{name = "a", args = {{name = "i", type = gql.ty("Int"), default = gql.v_str("x"), has_default = true}}, result = gql.ty("Int"), resolve = ok_root}}
	testing.expect_value(t, try({queries = bad_default[:]}, allow, lim), gql.Config_Error.Bad_Default)
	nn_wrap := [2]gql.Wrapper{.Non_Null, .Non_Null}
	double_nn := [1]gql.Root{{name = "a", result = {"Int", nn_wrap[:]}, resolve = ok_root}}
	testing.expect_value(t, try({queries = double_nn[:]}, allow, lim), gql.Config_Error.Bad_Type_Ref)

	// Empty enum, reserved enum value, built-in name collision.
	empty_enum := [1]gql.Type_Def{{name = "E", kind = .Enum}}
	testing.expect_value(t, try({types = empty_enum[:], queries = roots[:]}, allow, lim), gql.Config_Error.Empty_Type)
	true_enum := [1]gql.Type_Def{{name = "E", kind = .Enum, values = {"true"}}}
	testing.expect_value(t, try({types = true_enum[:], queries = roots[:]}, allow, lim), gql.Config_Error.Bad_Enum_Value)
	collide := [1]gql.Type_Def{{name = "Int", kind = .Enum, values = {"A"}}}
	testing.expect_value(t, try({types = collide[:], queries = roots[:]}, allow, lim), gql.Config_Error.Reserved_Name)

	// Invalid limits are also rejected by execute_json.
	srv, err := gql.mount({queries = roots[:]}, allow, nil, lim)
	testing.expect_value(t, err, gql.Config_Error.None)
	_, xerr := gql.execute_json(&srv, nil, transmute([]byte)string(`{"query":"{ a }"}`), bad_lim)
	testing.expect_value(t, xerr, gql.Exec_Error.Invalid_Limits)
}

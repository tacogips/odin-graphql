// Boundary, ordering and allocator-contract tests. Every expected body and
// every boundary value was derived by hand from the design's counting rules
// (see tests.md for the arithmetic) and not by running the engine.
package tests

import gql ".."
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

// Default limits with one limit replaced. `v` must be >= 1.
with_limit :: proc(k: gql.Limit_Kind, v: int) -> gql.Limits {
	l := gql.default_limits()
	switch k {
	case .None:
	case .Body_Bytes: l.body_bytes = v
	case .Document_Bytes: l.document_bytes = v
	case .Tokens: l.tokens = v
	case .Depth: l.depth = v
	case .Container_Entries: l.container_entries = v
	case .Input_Value_Nodes: l.input_value_nodes = v
	case .Selections: l.selections = v
	case .Aliases: l.aliases = v
	case .Root_Fields: l.root_fields = v
	case .Fragment_Expansions: l.fragment_expansions = v
	case .Result_Nodes: l.result_nodes = v
	case .Projected_Nodes: l.projected_nodes = v
	case .Response_Bytes: l.response_bytes = v
	}
	return l
}

// Terminal failure after at least one resolver ran: data is null.
failed_limit :: proc(name: string) -> string {
	return fmt.tprintf("%s%s%s", `{"data":null,"errors":[{"message":"Resource limit exceeded","extensions":{"code":"RESOURCE_LIMIT","limit":"`, name, `"}}]}`)
}

Bound_Case :: struct {
	name:  string,
	body:  string,
	kind:  gql.Limit_Kind,
	at:    int, // smallest passing value; at-1 must be refused before any resolver
	want:  string, // exact body at `at`
	calls: int, // resolver calls at `at`
}

DIAMOND :: `{ ...A ...B }\nfragment A on Query { ...C }\nfragment B on Query { ...C }\nfragment C on Query { item { id } }`
ITEM_7 :: `{"data":{"item":{"id":"7"}}}`
COLOR_1 :: `{"data":{"color":1}}`

@(test)
boundary_exact_and_one_over :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	cases := [?]Bound_Case {
		// input_value_nodes: Int + enum name = 2 literals.
		{"literals", `{"query":"{ color(i: 5, c: RED) }"}`, .Input_Value_Nodes, 2, COLOR_1, 1},
		// list + two strings = 3.
		{"list literal", `{"query":"{ color(l: [\"a\",\"b\"]) }"}`, .Input_Value_Nodes, 3, COLOR_1, 1},
		// the directive's `true` literal is counted too: 5 and true.
		{"directive literal", `{"query":"{ color(i: 5) @include(if: true) }"}`, .Input_Value_Nodes, 2, COLOR_1, 1},
		// a String literal plus the one-element list it is wrapped into.
		{"singleton wrapping", `{"query":"{ color(l: \"x\") }"}`, .Input_Value_Nodes, 2, COLOR_1, 1},
		// variables are charged per decoded JSON node: list + two strings.
		{"variable nodes", `{"query":"query($l: [String]) { color(l: $l) }","variables":{"l":["a","b"]}}`, .Input_Value_Nodes, 3, COLOR_1, 1},
		// the schema default `by: 1` is charged once per root occurrence.
		{"default per root", `{"query":"mutation { a: next b: next }"}`, .Input_Value_Nodes, 2, `{"data":{"a":1,"b":2}}`, 2},
		// object + string literal, plus the writeToSource default.
		{
			"input object default",
			`{"query":"mutation { exportWorkflowDefinition(input: {workflowName: \"demo\"}) { wroteToSource } }"}`,
			.Input_Value_Nodes,
			3,
			`{"data":{"exportWorkflowDefinition":{"wroteToSource":false}}}`,
			1,
		},
		// container_entries is a per-container maximum.
		{"argument count", `{"query":"{ color(i: 1, c: RED) }"}`, .Container_Entries, 2, COLOR_1, 1},
		{"list literal width", `{"query":"{ color(l: [\"a\",\"b\",\"c\"]) }"}`, .Container_Entries, 3, COLOR_1, 1},
		{
			"variable list width",
			`{"query":"query($l: [String]) { color(l: $l) }","variables":{"l":["a","b","c"]}}`,
			.Container_Entries,
			3,
			COLOR_1,
			1,
		},
		{
			"variables map width",
			`{"query":"query($a: Int, $b: Int) { x: color(i: $a) y: color(i: $b) }","variables":{"a":1,"b":2}}`,
			.Container_Entries,
			2,
			`{"data":{"x":1,"y":1}}`,
			2,
		},
		// root_fields counts occurrences before merging: two `a` merge into one call.
		{"merged roots", `{"query":"{ a: item { id } a: item { id } }"}`, .Root_Fields, 2, `{"data":{"a":{"id":"7"}}}`, 1},
		{"nested aliases", `{"query":"{ item { a: id b: id } }"}`, .Aliases, 2, `{"data":{"item":{"a":"7","b":"7"}}}`, 1},
		// depth: operation, fragment body, item body.
		{"fragment depth", `{"query":"{ ...F }\nfragment F on Query { item { id } }"}`, .Depth, 3, ITEM_7, 1},
		// depth: list, list, Int.
		{"literal depth", `{"query":"{ echo(v: [[1]]) }"}`, .Depth, 3, `{"data":{"echo":[[1]]}}`, 1},
		// diamond: ...A ...B ...C ...C = 4 expansions; 4 spreads + 2*(item,id) = 8 selections;
		// item is reached twice = 2 root occurrences. Parsed selections are only 6.
		{"diamond selections", `{"query":"` + DIAMOND + `"}`, .Selections, 8, ITEM_7, 1},
		{"diamond expansions", `{"query":"` + DIAMOND + `"}`, .Fragment_Expansions, 4, ITEM_7, 1},
		{"diamond roots", `{"query":"` + DIAMOND + `"}`, .Root_Fields, 2, ITEM_7, 1},
	}
	for c in cases {
		host_reset(&f.host)
		got, resp := run(t, &f, c.body, with_limit(c.kind, c.at))
		testing.expectf(t, got == c.want, "%s at %d\n got:  %s\n want: %s", c.name, c.at, got, c.want)
		testing.expectf(t, len(f.host.calls) == c.calls, "%s at %d: %d resolver calls, want %d", c.name, c.at, len(f.host.calls), c.calls)

		host_reset(&f.host)
		got, resp = run(t, &f, c.body, with_limit(c.kind, c.at - 1))
		want := rejected("RESOURCE_LIMIT", gql.limit_name(c.kind))
		testing.expectf(t, got == want, "%s at %d\n got:  %s\n want: %s", c.name, c.at - 1, got, want)
		testing.expectf(t, resp.limit == c.kind && resp.outcome == .Rejected, "%s: metadata %v %v", c.name, resp.limit, resp.outcome)
		testing.expectf(t, len(f.host.calls) == 0, "%s: %d resolver calls after refusal", c.name, len(f.host.calls))
	}
}

// Limits that trip only after a resolver has run: the response is the fixed
// `data: null` failure and no later root is dispatched.
@(test)
boundary_after_dispatch :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	Case :: struct {
		name:  string,
		body:  string,
		kind:  gql.Limit_Kind,
		at:    int,
		want:  string,
		calls: int, // resolver calls at `at - 1`
	}
	// plugin returns {id, secret}: 3 raw nodes, 2 projected (root + id).
	plugin := `{"query":"{ plugin(id: \"fixture\") { id } }"}`
	plugin_ok := `{"data":{"plugin":{"id":"fixture"}}}`
	// repeated aliases are projected each time: root + a + b = 3.
	aliased := `{"query":"{ item { a: id b: id } }"}`
	aliased_ok := `{"data":{"item":{"a":"7","b":"7"}}}`

	big_ok := strings.builder_make(context.temp_allocator)
	strings.write_string(&big_ok, `{"data":{"big":[`)
	for i in 0 ..< 50 {
		if i > 0 {strings.write_byte(&big_ok, ',')}
		fmt.sbprintf(&big_ok, "%d", i)
	}
	strings.write_string(&big_ok, `]}}`)

	cases := [?]Case {
		{"hidden member counts as result", plugin, .Result_Nodes, 3, plugin_ok, 1},
		{"projection", plugin, .Projected_Nodes, 2, plugin_ok, 1},
		{"repeated alias projection", aliased, .Projected_Nodes, 3, aliased_ok, 1},
		{"hidden list width", `{"query":"{ big }"}`, .Container_Entries, 50, strings.to_string(big_ok), 1},
	}
	for c in cases {
		host_reset(&f.host)
		at_limit, _ := run(t, &f, c.body, with_limit(c.kind, c.at))
		testing.expectf(t, at_limit == c.want, "%s at %d\n at_limit:  %s\n want: %s", c.name, c.at, at_limit, c.want)

		host_reset(&f.host)
		got, resp := run(t, &f, c.body, with_limit(c.kind, c.at - 1))
		want := failed_limit(gql.limit_name(c.kind))
		testing.expectf(t, got == want, "%s at %d\n got:  %s\n want: %s", c.name, c.at - 1, got, want)
		testing.expectf(t, resp.outcome == .Failed && resp.limit == c.kind, "%s: metadata %v %v", c.name, resp.outcome, resp.limit)
		testing.expectf(t, len(f.host.calls) == c.calls, "%s: %d resolver calls, want %d", c.name, len(f.host.calls), c.calls)
	}

	// result_nodes is cumulative across roots (3 raw nodes per item) and the
	// failing root is the last one dispatched.
	three := `{"query":"{ a: item { id } b: item { id } c: item { id } }"}`
	prefix := [?]struct {
		limit, calls: int,
	}{{2, 1}, {3, 2}, {5, 2}, {8, 3}}
	for p in prefix {
		host_reset(&f.host)
		got, _ := run(t, &f, three, with_limit(.Result_Nodes, p.limit))
		testing.expectf(t, got == failed_limit("result_nodes"), "limit %d: %s", p.limit, got)
		testing.expectf(t, len(f.host.calls) == p.calls, "limit %d: %d resolver calls, want %d", p.limit, len(f.host.calls), p.calls)
	}
	host_reset(&f.host)
	got, _ := run(t, &f, three, with_limit(.Result_Nodes, 9))
	testing.expect_value(t, got, `{"data":{"a":{"id":"7"},"b":{"id":"7"},"c":{"id":"7"}}}`)
	expect_calls(t, &f, 3)
}

// Output escaping can multiply size: a control byte costs six output bytes.
@(test)
boundary_escaped_output_bytes :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	doc :: proc(n: int) -> string {
		return fmt.tprintf("%s%s%s", `{"query":"query($v: JSON) { echo(v: $v) }","variables":{"v":"`, strings.repeat(`\u0001`, n, context.temp_allocator), `"}}`)
	}
	lim := with_limit(.Response_Bytes, 512)
	// 17 bytes of `{"data":{"echo":"`, 80 * 6 escaped bytes, 3 bytes of `"}}` = 500.
	want := fmt.tprintf("%s%s%s", `{"data":{"echo":"`, strings.repeat(`\u0001`, 80, context.temp_allocator), `"}}`)
	got, resp := run(t, &f, doc(80), lim)
	testing.expect_value(t, got, want)
	testing.expect_value(t, len(got), 500)
	testing.expect_value(t, resp.outcome, gql.Outcome.Data)
	// 85 * 6 + 20 = 530 > 512.
	got, resp = run(t, &f, doc(85), lim)
	testing.expect_value(t, got, failed_limit("response_bytes"))
	testing.expect_value(t, resp.limit, gql.Limit_Kind.Response_Bytes)
}

// 2^n expansions from n+1 tiny fragments: refused by the expansion budget
// before any resolver runs, while the equivalent 2^n-1 document is accepted.
@(test)
boundary_fragment_bomb :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	chain :: proc(n: int) -> string {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"query":"{ ...F0 }`)
		for i in 0 ..< n {
			fmt.sbprintf(&sb, " fragment F%d on Query %s ...F%d ...F%d }", i, "{", i + 1, i + 1)
		}
		fmt.sbprintf(&sb, " fragment F%d on Query %s", n, `{ item { id } }"}`)
		return strings.to_string(sb)
	}
	// Keep the selection and root budgets out of the way so only expansions can trip.
	lim := gql.default_limits()
	lim.selections = 100000
	lim.root_fields = 100000
	// n = 8: 1 + 2 + ... + 2^8 = 511 expansions. n = 9: 1023 > 1000.
	expect_body(t, &f, chain(8), ITEM_7, lim)
	expect_calls(t, &f, 1)
	host_reset(&f.host)
	expect_body(t, &f, chain(9), rejected("RESOURCE_LIMIT", "fragment_expansions"), lim)
	expect_calls(t, &f, 0)
}

// ---------------------------------------------------------------------------
// Deterministic ordering and partial failure
// ---------------------------------------------------------------------------

@(test)
ordering_is_first_included_occurrence :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	// Response keys follow source order, expanded through fragments.
	expect_body(
		t,
		&f,
		`{"query":"{ b: item { id } ...F }\nfragment F on Query { a: item { id } }"}`,
		`{"data":{"b":{"id":"7"},"a":{"id":"7"}}}`,
	)
	expect_calls(t, &f, 2)

	// Merged children keep the order of their first occurrence.
	host_reset(&f.host)
	expect_body(t, &f, `{"query":"{ item { label id } item { id label } }"}`, `{"data":{"item":{"label":"L","id":"7"}}}`)
	expect_calls(t, &f, 1)

	// A skipped first occurrence does not fix the position: `b` precedes `a`,
	// and the skipped branch contributes no members.
	host_reset(&f.host)
	expect_body(
		t,
		&f,
		`{"query":"{ a: item @skip(if: true) { id } b: item { id } a: item { label } }"}`,
		`{"data":{"b":{"id":"7"},"a":{"label":"L"}}}`,
	)
	expect_calls(t, &f, 2)
}

@(test)
nullable_resolver_failure_does_not_stop_later_roots :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	resp := expect_body(
		t,
		&f,
		`{"query":"{ boom x: item { id } }"}`,
		`{"data":{"boom":null,"x":{"id":"7"}},"errors":[{"message":"Resolver failed","path":["boom"],"extensions":{"code":"RESOLVER"}}]}`,
	)
	testing.expect_value(t, resp.outcome, gql.Outcome.Partial)
	testing.expect_value(t, resp.code, gql.Error_Code.Resolver)
	expect_calls(t, &f, 2)
}

// ---------------------------------------------------------------------------
// Allocator contract for host callbacks
// ---------------------------------------------------------------------------

Lazy_Host :: struct {
	log:          [dynamic]string, // zero value: the allocator is chosen on first append
	arena_is_ctx: bool,
}

lazy_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	h := cast(^Lazy_Host)host
	append(&h.log, strings.clone(field))
	return .Allow
}

lazy_resolve :: proc(
	host, principal: rawptr,
	kind: gql.Op_Kind,
	field: string,
	args: gql.Value,
	arena: mem.Allocator,
) -> (
	gql.Value,
	gql.Resolver_Error,
) {
	h := cast(^Lazy_Host)host
	append(&h.log, strings.clone(field))
	h.arena_is_ctx = arena.data == context.allocator.data
	return gql.v_int(3), .None
}

// Whatever a host callback retains must outlive the request: callbacks run
// under the caller's allocator, and the request arena only reaches a resolver
// through its explicit `arena` argument.
@(test)
callbacks_do_not_inherit_request_arena :: proc(t: ^testing.T) {
	h: Lazy_Host
	defer {
		for s in h.log {delete(s)}
		delete(h.log)
	}
	roots := [1]gql.Root{{name = "n", result = gql.ty("Int"), resolve = lazy_resolve}}
	srv, merr := gql.mount({queries = roots[:]}, lazy_authorize, &h, gql.default_limits())
	testing.expect_value(t, merr, gql.Config_Error.None)
	if merr != .None {return}

	token: int
	resp, err := gql.execute_json(&srv, &token, transmute([]byte)string(`{"query":"{ n }"}`), gql.default_limits())
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect_value(t, string(resp.body), `{"data":{"n":3}}`)
	gql.destroy_response(&resp, context.allocator)

	// The request arena is gone; the retained log must still be intact.
	testing.expect_value(t, len(h.log), 2)
	if len(h.log) == 2 {
		testing.expect_value(t, h.log[0], "n")
		testing.expect_value(t, h.log[1], "n")
	}
	testing.expect(t, h.log.allocator.data == context.allocator.data, "retained log must use the caller's allocator")
	testing.expect(t, !h.arena_is_ctx, "the resolver arena must be distinct from the callback allocator")
}

// ---------------------------------------------------------------------------
// Allocator failure sweeps over more documents
// ---------------------------------------------------------------------------

// Fails the nth allocation request for n = 0, 1, ... until a run completes
// without hitting the injected failure. Every run either returns the baseline
// bytes or Out_Of_Memory, and leaves nothing allocated.
sweep_oom :: proc(t: ^testing.T, f: ^Fixture, body: string, loc := #caller_location) {
	baseline, berr := gql.execute_json(&f.server, &principal_token, transmute([]byte)body, gql.default_limits())
	testing.expect_value(t, berr, gql.Exec_Error.None, loc = loc)
	want := strings.clone(string(baseline.body), context.temp_allocator)
	gql.destroy_response(&baseline, context.allocator)
	host_reset(&f.host)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)

	failures := 0
	completed := false
	for n in 0 ..< 5000 {
		fa := Fail_Alloc {
			backing = mem.tracking_allocator(&track),
			left    = n,
		}
		a := mem.Allocator {
			procedure = fail_alloc_proc,
			data      = &fa,
		}
		resp, err := gql.execute_json(&f.server, &principal_token, transmute([]byte)body, gql.default_limits(), a)
		host_reset(&f.host)
		testing.expect_value(t, fa.failed, err != .None, loc = loc)
		if err == .None {
			testing.expect_value(t, len(track.allocation_map), 1, loc = loc)
			_, live := track.allocation_map[raw_data(resp.body)]
			testing.expect(t, live, loc = loc)
			testing.expectf(t, string(resp.body) == want, "n=%d: wrong body %s", n, string(resp.body), loc = loc)
			gql.destroy_response(&resp, a)
		} else {
			failures += 1
			testing.expect_value(t, err, gql.Exec_Error.Out_Of_Memory, loc = loc)
			testing.expect(t, resp.body == nil, loc = loc)
		}
		testing.expectf(t, len(track.allocation_map) == 0, "n=%d: %d leaked allocations", n, len(track.allocation_map), loc = loc)
		testing.expect_value(t, len(track.bad_free_array), 0, loc = loc)
		if !fa.failed {
			completed = true
			break
		}
	}
	testing.expect(t, completed, "sweep did not reach a failure-free run", loc = loc)
	testing.expect(t, failures > 0, "no allocation failure was ever injected", loc = loc)
}

@(test)
allocator_failure_sweep_documents :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	// Static rejection, partial failure, nested JSON variables.
	sweep_oom(t, &f, `{"query":"{ item }"}`)
	sweep_oom(t, &f, `{"query":"{ boom x: item { id } big }"}`)
	sweep_oom(
		t,
		&f,
		`{"query":"query($v: JSON) { echo(v: $v) }","variables":{"v":{"a":[1,2,{"b":null}],"c":"é"}}}`,
	)

	// A wide document needs many arena blocks, so the sweep reaches failures
	// deep in the pipeline and not only at the first block.
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"query":"{ item {`)
	for i in 0 ..< 250 {
		fmt.sbprintf(&sb, " f%d: id", i)
	}
	strings.write_string(&sb, ` } }"}`)
	sweep_oom(t, &f, strings.to_string(sb))
}

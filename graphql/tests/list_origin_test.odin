// Input list origin. A synthetic schema whose resolvers describe each input
// list as E[...] (explicit) or I[...] (implicit). Expectations are handwritten.
package tests

import gql ".."
import "../transport"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:testing"

Origin_Host :: struct {
	auths: int,
	calls: int,
}

@(private = "file")
wrap_ll := [2]gql.Wrapper{.List, .List}
@(private = "file")
d2_items := [1]gql.Value{{kind = .Int, i = 6}}

@(private = "file")
origin_types := [?]gql.Type_Def {
	{
		name = "Opts",
		kind = .Input_Object,
		inputs = {
			{name = "tags", type = gql.ty_list_nn_items("String")},
			{name = "deep", type = gql.Type_Ref{"Int", wrap_ll[:]}},
			{name = "d1", type = gql.ty_list("Int"), default = {kind = .Int, i = 5}, has_default = true},
			{name = "d2", type = gql.ty_list("Int"), default = {kind = .List, items = d2_items[:]}, has_default = true},
		},
	},
}

@(private = "file")
origin_roots := [?]gql.Root {
	{
		name = "probe",
		args = {
			{name = "params", type = gql.ty_list_nn_items("String")},
			{name = "deps", type = gql.Type_Ref{"Int", wrap_ll[:]}},
			{name = "opts", type = gql.ty("Opts")},
			{name = "d1", type = gql.ty_list("Int"), default = {kind = .Int, i = 5}, has_default = true},
			{name = "d2", type = gql.ty_list("Int"), default = {kind = .List, items = d2_items[:]}, has_default = true},
			{name = "j", type = gql.ty("JSON")},
		},
		result = gql.ty("String"),
		resolve = origin_resolve,
	},
	{
		name = "catalog",
		args = {{name = "params", type = gql.ty_list_nn_items("String")}, {name = "dependencies", type = gql.ty_list_nn_items("String")}},
		result = gql.ty("String"),
		resolve = origin_resolve,
	},
}

@(private = "file")
describe :: proc(b: ^strings.Builder, v: gql.Value) {
	switch v.kind {
	case .Absent: strings.write_string(b, "_")
	case .Null: strings.write_string(b, "n")
	case .Bool: strings.write_string(b, v.b ? "true" : "false")
	case .Int: fmt.sbprintf(b, "%d", v.i)
	case .Float: fmt.sbprintf(b, "%g", v.f)
	case .String, .Enum: strings.write_string(b, v.s)
	case .List:
		strings.write_string(b, gql.list_was_implicit(v) ? "I[" : "E[")
		for it, i in v.items {
			if i > 0 {strings.write_byte(b, ',')}
			describe(b, it)
		}
		strings.write_byte(b, ']')
	case .Object:
		strings.write_byte(b, '{')
		for f, i in v.fields {
			if i > 0 {strings.write_byte(b, ',')}
			strings.write_string(b, f.name)
			strings.write_byte(b, '=')
			describe(b, f.value)
		}
		strings.write_byte(b, '}')
	}
}

@(private = "file")
origin_resolve :: proc(
	host, principal: rawptr,
	kind: gql.Op_Kind,
	field: string,
	args: gql.Value,
	arena: mem.Allocator,
) -> (
	gql.Value,
	gql.Resolver_Error,
) {
	h := cast(^Origin_Host)host
	h.calls += 1
	if field == "catalog" {
		// The host guard handed to Noko.
		for name in ([2]string{"params", "dependencies"}) {
			v, present := gql.value_get(args, name)
			if present && gql.list_was_implicit(v) {
				return gql.v_str("reject"), .None
			}
		}
		return gql.v_str("ok"), .None
	}
	b := strings.builder_make(arena)
	describe(&b, args)
	return gql.v_str(strings.to_string(b)), .None
}

@(private = "file")
origin_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	h := cast(^Origin_Host)host
	h.auths += 1
	return .Allow
}

@(private = "file")
origin_fixture :: proc(t: ^testing.T, f: ^Fixture, h: ^Origin_Host) -> bool {
	err: gql.Config_Error
	f.server, err = gql.mount(gql.Schema{types = origin_types[:], queries = origin_roots[:]}, origin_authorize, h, gql.DEFAULT_LIMITS)
	testing.expect_value(t, err, gql.Config_Error.None)
	return err == .None
}

@(private = "file")
body_of :: proc(query: string, vars := "") -> string {
	if vars == "" {
		return strings.concatenate({`{"query":"`, query, `"}`}, context.temp_allocator)
	}
	return strings.concatenate({`{"query":"`, query, `","variables":`, vars, `}`}, context.temp_allocator)
}

@(private = "file")
probe_want :: proc(desc: string) -> string {
	return strings.concatenate({`{"data":{"probe":"`, desc, `"}}`}, context.temp_allocator)
}

// Runs a request through execute_json and expects one probe response.
@(private = "file")
expect_probe :: proc(t: ^testing.T, f: ^Fixture, query, vars, desc: string, loc := #caller_location) {
	got, _ := run(t, f, body_of(query, vars))
	want := probe_want(desc)
	testing.expectf(t, got == want, "origin mismatch\n got:  %s\n want: %s", got, want, loc = loc)
}

@(test)
list_origin_constructors_and_non_lists :: proc(t: ^testing.T) {
	items := [1]gql.Value{gql.v_int(1)}
	testing.expect(t, !gql.list_was_implicit(gql.v_list(items[:])))
	testing.expect(t, !gql.list_was_implicit(gql.v_list(nil)))
	testing.expect(t, !gql.list_was_implicit(gql.v_int(1)))
	testing.expect(t, !gql.list_was_implicit(gql.v_null()))
	testing.expect(t, !gql.list_was_implicit(gql.Value{}))
	testing.expect(t, !gql.list_was_implicit(gql.v_obj(nil)))
	marked := gql.v_list(items[:])
	marked.implicit_list = true
	testing.expect(t, gql.list_was_implicit(marked))
	copied := marked
	testing.expect(t, gql.list_was_implicit(copied))
	scalar := gql.v_int(1)
	scalar.implicit_list = true
	testing.expect(t, !gql.list_was_implicit(scalar))
	// Equality, defaults and constructors ignore the bit.
	testing.expect(t, gql.v_list(items[:]).kind == .List)
}

@(test)
list_origin_literals :: proc(t: ^testing.T) {
	f: Fixture
	h: Origin_Host
	if !origin_fixture(t, &f, &h) {return}
	expect_probe(t, &f, `{ probe }`, "", "{d1=I[5],d2=E[6]}")
	expect_probe(t, &f, `{ probe(params: [\"a\"], deps: [[1],[],[2]]) }`, "", "{params=E[a],deps=E[E[1],E[],E[2]],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, `{ probe(params: \"a\", deps: 7) }`, "", "{params=I[a],deps=I[I[7]],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, `{ probe(deps: [7, [8], []]) }`, "", "{deps=E[I[7],E[8],E[]],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, `{ probe(deps: [[7]]) }`, "", "{deps=E[E[7]],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, `{ probe(deps: []) }`, "", "{deps=E[],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, `{ probe(deps: [null]) }`, "", "{deps=E[n],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, `{ probe(deps: null, params: null) }`, "", "{params=n,deps=n,d1=I[5],d2=E[6]}")
	expect_probe(t, &f, `{ probe(params: []) }`, "", "{params=E[],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, `{ probe(j: [1, [2], {a: [3]}]) }`, "", "{d1=I[5],d2=E[6],j=E[1,E[2],{a=E[3]}]}")
	// Escaped multibyte text in a literal and in a JSON variable.
	expect_probe(t, &f, `{ probe(params: \"\\u00e9\\u20ac\") }`, "", "{params=I[é€],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, `{ probe(params: [\"\\u00e9\"]) }`, "", "{params=E[é],d1=I[5],d2=E[6]}")
	esc := `query($p: [String!]) { probe(params: $p) }`
	expect_probe(t, &f, esc, `{"p":"\u00e9\u20ac"}`, "{params=I[é€],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, esc, `{"p":["\u00e9"]}`, "{params=E[é],d1=I[5],d2=E[6]}")
}

@(test)
list_origin_variables :: proc(t: ^testing.T) {
	f: Fixture
	h: Origin_Host
	if !origin_fixture(t, &f, &h) {return}
	q := `query($p: [String!], $d: [[Int]]) { probe(params: $p, deps: $d) }`
	expect_probe(t, &f, q, `{"p":["x"],"d":[1,[2]]}`, "{params=E[x],deps=E[I[1],E[2]],d1=I[5],d2=E[6]}")
	// Escaped multibyte text survives with its origin.
	expect_probe(t, &f, q, `{"p":"é€","d":3}`, "{params=I[é€],deps=I[I[3]],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, q, `{"p":["é"],"d":[]}`, "{params=E[é],deps=E[],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, q, `{"p":null,"d":null}`, "{params=n,deps=n,d1=I[5],d2=E[6]}")
	expect_probe(t, &f, q, `{}`, "{d1=I[5],d2=E[6]}")
	// Variable inside a nested object literal.
	nested := `query($p: [String!], $d: [[Int]]) { probe(opts: {tags: $p, deep: $d}) }`
	expect_probe(t, &f, nested, `{"p":"a","d":[4]}`, "{opts={tags=I[a],deep=E[I[4]],d1=I[5],d2=E[6]},d1=I[5],d2=E[6]}")
	expect_probe(t, &f, nested, `{"p":["a"],"d":4}`, "{opts={tags=E[a],deep=I[I[4]],d1=I[5],d2=E[6]},d1=I[5],d2=E[6]}")
	// Variable inside a list literal. The wrapper is explicit and the child keeps its origin.
	inner := `query($d: [Int]) { probe(deps: [$d, 9]) }`
	expect_probe(t, &f, inner, `{"d":5}`, "{deps=E[I[5],I[9]],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, inner, `{"d":[5]}`, "{deps=E[E[5],I[9]],d1=I[5],d2=E[6]}")
	// A whole-object variable.
	obj_q := `query($o: Opts) { probe(opts: $o) }`
	expect_probe(t, &f, obj_q, `{"o":{"tags":"a","deep":[1,[2]]}}`, "{opts={tags=I[a],deep=E[I[1],E[2]],d1=I[5],d2=E[6]},d1=I[5],d2=E[6]}")
	expect_probe(t, &f, obj_q, `{"o":{"d1":[5],"d2":6}}`, "{opts={d1=E[5],d2=I[6]},d1=I[5],d2=E[6]}")
	// Reuse across aliases, argument positions and nested re-coercion.
	got, _ := run(t, &f, body_of(`query($p: [String!]) { a: probe(params: $p) b: probe(params: $p, opts: {tags: $p}) }`, `{"p":"x"}`))
	testing.expect_value(
		t,
		got,
		`{"data":{"a":"{params=I[x],d1=I[5],d2=E[6]}","b":"{params=I[x],opts={tags=I[x],d1=I[5],d2=E[6]},d1=I[5],d2=E[6]}"}}`,
	)
	got, _ = run(t, &f, body_of(`query($p: [String!]) { a: probe(params: $p) b: probe(params: $p, opts: {tags: $p}) }`, `{"p":["x"]}`))
	testing.expect_value(
		t,
		got,
		`{"data":{"a":"{params=E[x],d1=I[5],d2=E[6]}","b":"{params=E[x],opts={tags=E[x],d1=I[5],d2=E[6]},d1=I[5],d2=E[6]}"}}`,
	)
	// Opaque JSON copies keep explicit origin.
	jq := `query($j: JSON) { probe(j: [$j]) }`
	expect_probe(t, &f, jq, `{"j":[1,{"a":[2]}]}`, "{d1=I[5],d2=E[6],j=E[E[1,{a=E[2]}]]}")
	expect_probe(t, &f, `query($j: JSON) { probe(j: $j) }`, `{"j":5}`, "{d1=I[5],d2=E[6],j=5}")
	// An incompatible scalar variable declaration is still rejected.
	bad, _ := run(t, &f, body_of(`query($i: Int) { probe(params: $i) }`, `{"i":1}`))
	testing.expect_value(t, bad, rejected("VALIDATION"))
	bad, _ = run(t, &f, body_of(`query($i: Int) { probe(deps: [$i]) }`, `{"i":1}`))
	testing.expect_value(t, bad, rejected("VALIDATION"))
	testing.expect_value(t, h.calls, 17)
}

@(test)
list_origin_defaults :: proc(t: ^testing.T) {
	f: Fixture
	h: Origin_Host
	if !origin_fixture(t, &f, &h) {return}
	// Argument defaults.
	expect_probe(t, &f, `{ probe(d1: [5], d2: 6) }`, "", "{d1=E[5],d2=I[6]}")
	expect_probe(t, &f, `{ probe(d1: null, d2: null) }`, "", "{d1=n,d2=n}")
	expect_probe(t, &f, `{ probe(d1: [], d2: []) }`, "", "{d1=E[],d2=E[]}")
	// Input-field defaults.
	expect_probe(t, &f, `{ probe(opts: {}) }`, "", "{opts={d1=I[5],d2=E[6]},d1=I[5],d2=E[6]}")
	expect_probe(t, &f, `{ probe(opts: {d1: [5], d2: null}) }`, "", "{opts={d1=E[5],d2=n},d1=I[5],d2=E[6]}")
	expect_probe(t, &f, `{ probe(opts: {d1: 4, d2: 3}) }`, "", "{opts={d1=I[4],d2=I[3]},d1=I[5],d2=E[6]}")
	// Variable defaults, scalar and bracketed.
	sq := `query($p: [String!] = \"z\") { probe(params: $p) }`
	expect_probe(t, &f, sq, "", "{params=I[z],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, sq, `{"p":["q"]}`, "{params=E[q],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, sq, `{"p":"q"}`, "{params=I[q],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, sq, `{"p":null}`, "{params=n,d1=I[5],d2=E[6]}")
	bq := `query($p: [String!] = [\"z\"]) { probe(params: $p) }`
	expect_probe(t, &f, bq, "", "{params=E[z],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, bq, `{"p":"q"}`, "{params=I[q],d1=I[5],d2=E[6]}")
	// Nested variable default inside an object literal.
	dq := `query($d: [[Int]] = 1) { probe(opts: {deep: $d}) }`
	expect_probe(t, &f, dq, "", "{opts={deep=I[I[1]],d1=I[5],d2=E[6]},d1=I[5],d2=E[6]}")
	// Absent variable drops the member so its default applies.
	aq := `query($d: [Int]) { probe(opts: {d1: $d}) }`
	expect_probe(t, &f, aq, "", "{opts={d1=I[5],d2=E[6]},d1=I[5],d2=E[6]}")
	expect_probe(t, &f, aq, `{"d":[1]}`, "{opts={d1=E[1],d2=E[6]},d1=I[5],d2=E[6]}")
}

@(test)
list_origin_merged_selections :: proc(t: ^testing.T) {
	f: Fixture
	h: Origin_Host
	if !origin_fixture(t, &f, &h) {return}
	// Included implicit occurrence wins in either order, one call each.
	imp := "{params=I[a],d1=I[5],d2=E[6]}"
	exp := "{params=E[a],d1=I[5],d2=E[6]}"
	cases := [?]struct {
		q:    string,
		vars: string,
		want: string,
	} {
		{`{ probe(params: [\"a\"]) probe(params: \"a\") }`, "", imp},
		{`{ probe(params: \"a\") probe(params: [\"a\"]) }`, "", imp},
		{`{ probe(params: [\"a\"]) probe(params: [\"a\"]) }`, "", exp},
		{`{ probe(params: \"a\") probe(params: \"a\") }`, "", imp},
		{`{ probe(params: [\"a\"]) probe(params: \"a\") @skip(if: true) }`, "", exp},
		{`{ probe(params: \"a\") @skip(if: true) probe(params: [\"a\"]) }`, "", exp},
		{`{ probe(params: \"a\") probe(params: [\"a\"]) @skip(if: true) }`, "", imp},
		{`{ probe(params: [\"a\"]) @skip(if: true) probe(params: \"a\") }`, "", imp},
		{`{ ...F probe(params: [\"a\"]) } fragment F on Query { probe(params: \"a\") }`, "", imp},
		{`{ probe(params: [\"a\"]) ...F } fragment F on Query { probe(params: \"a\") }`, "", imp},
		{`{ probe(params: [\"a\"]) ...F @skip(if: true) } fragment F on Query { probe(params: \"a\") }`, "", exp},
		{`query($p: [String!]) { probe(params: $p) probe(params: [\"a\"]) }`, `{"p":"a"}`, imp},
		{`query($p: [String!]) { probe(params: [\"a\"]) probe(params: $p) }`, `{"p":"a"}`, imp},
		{`query($p: [String!]) { probe(params: [\"a\"]) probe(params: $p) }`, `{"p":["a"]}`, exp},
		{`query($p: [String!] = \"a\") { probe(params: [\"a\"]) probe(params: $p) }`, "", imp},
	}
	for c in cases {
		expect_probe(t, &f, c.q, c.vars, c.want)
	}
	testing.expect_value(t, h.calls, len(cases))
	testing.expect_value(t, h.auths, len(cases))

	// Nested paths are ORed independently.
	h = {}
	expect_probe(t, &f, `{ probe(deps: [7, [8]]) probe(deps: [[7], 8]) }`, "", "{deps=E[I[7],I[8]],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, `{ probe(deps: [[7], 8]) probe(deps: [[7], [8]]) }`, "", "{deps=E[E[7],I[8]],d1=I[5],d2=E[6]}")
	expect_probe(t, &f, `{ probe(opts: {tags: \"a\"}) probe(opts: {tags: [\"a\"]}) }`, "", "{opts={tags=I[a],d1=I[5],d2=E[6]},d1=I[5],d2=E[6]}")
	expect_probe(t, &f, `{ probe probe(d1: [5]) }`, "", "{d1=I[5],d2=E[6]}")
	expect_probe(t, &f, `{ probe(d1: [5]) probe }`, "", "{d1=I[5],d2=E[6]}")
	expect_probe(t, &f, `{ probe(d1: [5]) probe(d1: [5]) }`, "", "{d1=E[5],d2=E[6]}")
	testing.expect_value(t, h.calls, 6)

	// Aliases stay independent.
	got, _ := run(t, &f, body_of(`{ a: probe(params: \"a\") b: probe(params: [\"a\"]) }`))
	testing.expect_value(t, got, `{"data":{"a":"{params=I[a],d1=I[5],d2=E[6]}","b":"{params=E[a],d1=I[5],d2=E[6]}"}}`)

	// Unequal values still conflict and nothing runs.
	h = {}
	got, _ = run(t, &f, body_of(`{ probe(params: [\"a\"]) probe(params: [\"b\"]) }`))
	testing.expect_value(t, got, rejected("VALIDATION"))
	testing.expect_value(t, h.calls, 0)

	// All occurrences skipped means no resolver.
	got, _ = run(t, &f, body_of(`{ probe(params: \"a\") @skip(if: true) }`))
	testing.expect_value(t, h.calls, 0)
	testing.expect(t, !strings.contains(got, "probe(") && !strings.contains(got, "I["))

	// The caller's literal order of authorization is unchanged.
	h = {}
	_, _ = run(t, &f, body_of(`{ probe(params: [\"a\"]) probe(params: \"a\") }`))
	testing.expect_value(t, h.auths, 1)
}

@(private = "file")
catalog_want :: proc(w: string) -> string {
	return strings.concatenate({`{"data":{"catalog":"`, w, `"}}`}, context.temp_allocator)
}

@(private = "file")
strict_cases := [?]struct {
	query: string,
	want:  string,
} {
	{`{ catalog(params: [\"a\"], dependencies: [\"b\"]) }`, "ok"},
	{`{ catalog(params: [], dependencies: []) }`, "ok"},
	{`{ catalog(params: [\"a\"]) }`, "ok"},
	{`{ catalog(params: null, dependencies: null) }`, "ok"},
	{`{ catalog }`, "ok"},
	{`{ catalog(params: \"a\", dependencies: [\"b\"]) }`, "reject"},
	{`{ catalog(params: [\"a\"], dependencies: \"b\") }`, "reject"},
	{`{ catalog(params: \"a\") }`, "reject"},
	{`{ catalog(dependencies: \"b\") }`, "reject"},
}

@(test)
list_origin_strict_guard_direct :: proc(t: ^testing.T) {
	f: Fixture
	h: Origin_Host
	if !origin_fixture(t, &f, &h) {return}
	for c in strict_cases {
		got, _ := run(t, &f, body_of(c.query))
		testing.expect_value(t, got, catalog_want(c.want))
		resp, err := gql.execute_single_json(&f.server, &principal_token, transmute([]byte)body_of(c.query), gql.default_limits())
		testing.expect_value(t, err, gql.Exec_Error.None)
		testing.expect_value(t, string(resp.body), catalog_want(c.want))
		gql.destroy_response(&resp, context.allocator)
	}
	// Variable-supplied singleton, borrowed through the direct variable path.
	got, _ := run(t, &f, body_of(`query($p: [String!]) { catalog(params: $p) }`, `{"p":"a"}`))
	testing.expect_value(t, got, `{"data":{"catalog":"reject"}}`)
	got, _ = run(t, &f, body_of(`query($p: [String!]) { catalog(params: $p) }`, `{"p":["a"]}`))
	testing.expect_value(t, got, `{"data":{"catalog":"ok"}}`)
	// Merged equivalents reject when any included occurrence is implicit.
	got, _ = run(t, &f, body_of(`{ catalog(params: [\"a\"]) catalog(params: \"a\") }`))
	testing.expect_value(t, got, `{"data":{"catalog":"reject"}}`)
}

@(private = "file")
origin_executor :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	return gql.execute_single_json(cast(^gql.Server)ctx, principal, body, limits, allocator)
}

@(test)
list_origin_loopback_transport :: proc(t: ^testing.T) {
	f: Fixture
	h: Origin_Host
	if !origin_fixture(t, &f, &h) {return}
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)
	for c in strict_cases {
		for route in 0 ..< 2 {
			client, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.port})
			testing.expect(t, derr == nil)
			if derr != nil {return}
			net.send_tcp(client, transmute([]byte)post(body_of(c.query)))
			status: int
			serr: transport.Serve_Error
			if route == 0 {
				status, serr = transport.serve_one(r.listener, &f.server, identify, &r.identity, gql.DEFAULT_LIMITS)
			} else {
				status, serr = transport.serve_one_with_executor(r.listener, origin_executor, &f.server, identify, &r.identity, gql.DEFAULT_LIMITS)
			}
			testing.expect_value(t, serr, transport.Serve_Error.None)
			testing.expect_value(t, status, 200)
			buf := make([dynamic]byte, context.temp_allocator)
			chunk: [2048]byte
			for {
				n, rerr := net.recv_tcp(client, chunk[:])
				if rerr != nil || n <= 0 {break}
				append(&buf, ..chunk[:n])
			}
			net.close(client)
			_, body := split_reply(t, string(buf[:]))
			testing.expect_value(t, body, catalog_want(c.want))
		}
	}
	// Nested substitution through the real server.
	nested := body_of(`query($p: [String!]) { probe(opts: {tags: $p}) }`, `{"p":"é"}`)
	client, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.port})
	testing.expect(t, derr == nil)
	if derr != nil {return}
	net.send_tcp(client, transmute([]byte)post(nested))
	_, serr := transport.serve_one(r.listener, &f.server, identify, &r.identity, gql.DEFAULT_LIMITS)
	testing.expect_value(t, serr, transport.Serve_Error.None)
	buf := make([dynamic]byte, context.temp_allocator)
	chunk: [2048]byte
	for {
		n, rerr := net.recv_tcp(client, chunk[:])
		if rerr != nil || n <= 0 {break}
		append(&buf, ..chunk[:n])
	}
	net.close(client)
	_, body := split_reply(t, string(buf[:]))
	testing.expect_value(t, body, probe_want("{opts={tags=I[é],d1=I[5],d2=E[6]},d1=I[5],d2=E[6]}"))
}

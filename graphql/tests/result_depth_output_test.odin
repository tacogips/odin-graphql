package tests

import gql ".."
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"

@(test)
depth_case_cumulative_nodes :: proc(t: ^testing.T) {
	h := depth_case_Host{value = depth_case_chain(131, gql.v_int(7))}
	rules := [?]gql.Root_Result_Depth{{"deep", "extend", 131}}
	s, ok := depth_case_mount(t, &h, rules[:])
	if !ok {return}

	// A singleton list contributes its own node and exactly one child.
	// 130 lists + one leaf = 131 each; two aliases consume 262 each.
	wire := depth_case_list_wire(131)
	both :: `{"query":"{ a: deep(extend: true) b: deep(extend: true) }"}`
	prefix :: "a:deep:T a:deep:T r:deep:T r:deep:T"
	exact := depth_case_Limits
	exact.result_nodes, exact.projected_nodes = 262, 262
	want := strings.concatenate({`{"data":{"a":`, wire, `,"b":`, wire, `}}`}, context.temp_allocator)
	depth_case_expect(t, &s, &h, both, want, prefix, limits = exact)
	for over in ([?]gql.Limit_Kind{.Result_Nodes, .Projected_Nodes}) {
		limits := exact
		if over == .Result_Nodes {limits.result_nodes = 261} else {limits.projected_nodes = 261}
		depth_case_limited(t, &s, &h, depth_case_query("{ a: deep(extend: true) b: deep(extend: true) small }"),
			"a:deep:T a:deep:T a:small:- r:deep:T r:deep:T", over, limits)
	}
	exact.result_nodes, exact.projected_nodes = 131, 131
	depth_case_expect(t, &s, &h, depth_case_Deep, depth_case_data("deep", wire), "a:deep:T r:deep:T", limits = exact, single = true)
	h.value = list(h.value)
	// The depth-132 child is also the first node that could exceed the raw budget.
	depth_case_limited(t, &s, &h, depth_case_Deep, "a:deep:T r:deep:T", .Depth, exact, single = true)
}

@(test)
depth_case_raw_width_and_hidden_members :: proc(t: ^testing.T) {
	h: depth_case_Host
	rules := [?]gql.Root_Result_Depth{{"deep", "extend", 14}}
	s, ok := depth_case_mount(t, &h, rules[:])
	if !ok {return}
	limits := depth_case_Limits
	for width in 128 ..= 129 {
		fields := make([]gql.Field_Value, width, context.temp_allocator)
		items := make([]gql.Value, width, context.temp_allocator)
		wire := strings.builder_make(context.temp_allocator)
		for i in 0 ..< width {
			key := fmt.tprintf("k%d", i)
			fields[i] = fv(key, gql.v_int(i64(i)))
			items[i] = gql.v_int(i64(i))
			if i > 0 {strings.write_byte(&wire, ',')}
			fmt.sbprintf(&wire, `"k%d":%d`, i, i)
		}
		list_wire := strings.builder_make(context.temp_allocator)
		for i in 0 ..< width {
			if i > 0 {strings.write_byte(&list_wire, ',')}
			fmt.sbprintf(&list_wire, "%d", i)
		}
		for shape in ([?]struct{value: gql.Value, literal: string}{
			{gql.v_list(items), fmt.tprintf("[%s]", strings.to_string(list_wire))},
			{gql.v_obj(fields), strings.concatenate({"{", strings.to_string(wire), "}"}, context.temp_allocator)},
		}) {
			// The wide container is at depth 13, its leaves at depth 14.
			h.value = depth_case_chain(13, shape.value)
			if width == 128 {
				depth_case_expect(t, &s, &h, depth_case_Deep, depth_case_data("deep", depth_case_list_wire(13, shape.literal)), "a:deep:T r:deep:T")
			} else {
				depth_case_limited(t, &s, &h, depth_case_query("{ deep(extend: true) small }"),
					"a:deep:T a:small:- r:deep:T", .Container_Entries)
				// Twelve preceding lists consume all raw nodes. The wide node
				// fails its unit charge before its 129 entries are examined.
				limits.result_nodes = 12
				depth_case_limited(t, &s, &h, depth_case_Deep, "a:deep:T r:deep:T", .Result_Nodes, limits)
			}
		}
	}

	// tree contributes four raw nodes (itself, n, hidden list, hidden leaf)
	// and three projected nodes (itself and the two visible aliases of n).
	h.tree = obj(fv("n", gql.v_int(7)), fv("hidden", list(gql.v_int(8))))
	body :: `{"query":"{ tree(extend: true) { a: n b: n } }"}`
	limits = depth_case_Limits
	limits.result_nodes, limits.projected_nodes = 4, 3
	depth_case_expect(t, &s, &h, body, `{"data":{"tree":{"a":7,"b":7}}}`, "a:tree:T r:tree:T", limits = limits)
	limits.result_nodes = 3
	depth_case_limited(t, &s, &h, body, "a:tree:T r:tree:T", .Result_Nodes, limits)
	limits.result_nodes, limits.projected_nodes = 4, 2
	depth_case_limited(t, &s, &h, body, "a:tree:T r:tree:T", .Projected_Nodes, limits)
	h.tree = obj(fv("n", gql.v_int(7)), fv("hidden", depth_case_chain(12, gql.v_int(8))))
	depth_case_limited(t, &s, &h, body, "a:tree:T r:tree:T")
}

@(test)
depth_case_escaped_and_reserved_bytes :: proc(t: ^testing.T) {
	h: depth_case_Host
	rules := [?]gql.Root_Result_Depth{{"deep", "extend", 14}}
	s, ok := depth_case_mount(t, &h, rules[:])
	if !ok {return}

	// 12 singleton lists (24 bytes), one object and punctuation (7 bytes),
	// key newline, quote, backslash (6 bytes), and 80 escaped control bytes
	// (480 bytes). The deep response envelope adds another 18 bytes.
	text := strings.repeat("\x01", 80, context.temp_allocator)
	escaped := strings.repeat(`\u0001`, 80, context.temp_allocator)
	h.value = depth_case_chain(13, obj(fv("\n\"\\", gql.v_str(text))))
	escaped_obj := strings.concatenate({`{"\n\"\\":"`, escaped, `"}`}, context.temp_allocator)
	wire := depth_case_list_wire(13, escaped_obj)
	want := depth_case_data("deep", wire)
	testing.expect_value(t, len(want), 535)
	limits := depth_case_Limits
	limits.response_bytes = 535
	depth_case_expect(t, &s, &h, depth_case_Deep, want, "a:deep:T r:deep:T", limits = limits, single = true)
	limits.response_bytes = 534
	depth_case_limited(t, &s, &h, depth_case_query("{ deep(extend: true) small }"),
		"a:deep:T a:small:- r:deep:T", .Response_Bytes, limits)

	// A prior nullable failure reserves the errors section. The largest
	// accepted body below costs 512 bytes with its final braces and error.
	h.error_field = "plain"
	h.value = depth_case_chain(13, gql.v_str(strings.repeat("x", 364, context.temp_allocator)))
	wire = depth_case_list_wire(13, fmt.tprintf(`"%s"`, strings.repeat("x", 364, context.temp_allocator)))
	want = strings.concatenate({
		`{"data":{"plain":null,"deep":`, wire,
		`},"errors":[{"message":"Resolver failed","path":["plain"],"extensions":{"code":"RESOLVER"}}]}`,
	}, context.temp_allocator)
	testing.expect_value(t, len(want), 512)
	limits.response_bytes = 512
	depth_case_expect(t, &s, &h, depth_case_query("{ plain deep(extend: true) }"), want,
		"a:plain:- a:deep:T r:plain:- r:deep:T", .Partial, .Resolver, limits = limits)
	h.value = depth_case_chain(13, gql.v_str(strings.repeat("x", 365, context.temp_allocator)))
	depth_case_limited(t, &s, &h, depth_case_query("{ plain deep(extend: true) small }"),
		"a:plain:- a:deep:T a:small:- r:plain:- r:deep:T", .Response_Bytes, limits)
}

@(test)
depth_case_resolver_errors_and_invalid_values :: proc(t: ^testing.T) {
	h := depth_case_Host{value = depth_case_chain(15, gql.v_int(7))}
	rules := [?]gql.Root_Result_Depth{{"deep", "extend", 14}, {"required", "extend", 14}}
	s, ok := depth_case_mount(t, &h, rules[:])
	if !ok {return}

	h.error_field = "deep"
	depth_case_expect(t, &s, &h, depth_case_query("{ fail: deep(extend: true) small }"),
		`{"data":{"fail":null,"small":1},"errors":[{"message":"Resolver failed","path":["fail"],"extensions":{"code":"RESOLVER"}}]}`,
		"a:deep:T a:small:- r:deep:T r:small:-", .Partial, .Resolver)
	depth_case_expect(t, &s, &h, depth_case_Deep,
		`{"data":{"deep":null},"errors":[{"message":"Resolver failed","path":["deep"],"extensions":{"code":"RESOLVER"}}]}`,
		"a:deep:T r:deep:T", .Partial, .Resolver, single = true)

	h.error_field = "required"
	depth_case_expect(t, &s, &h, depth_case_query("{ small fail: required(extend: true) after: small }"),
		`{"data":null,"errors":[{"message":"Resolver failed","path":["fail"],"extensions":{"code":"RESOLVER"}}]}`,
		"a:small:- a:required:T a:small:- r:small:- r:required:T", .Failed, .Resolver)

	h.error_field = ""
	h.value = gql.v_null()
	depth_case_expect(t, &s, &h, depth_case_Deep, `{"data":{"deep":null}}`, "a:deep:T r:deep:T", single = true)
	depth_case_expect(t, &s, &h, depth_case_query("{ required(extend: true) }"),
		`{"data":null,"errors":[{"message":"Internal error","path":["required"],"extensions":{"code":"INTERNAL"}}]}`,
		"a:required:T r:required:T", .Failed, .Internal, single = true)

	for leaf in ([?]gql.Value{
		gql.v_str("\xff"), gql.v_float(math.nan_f64()), gql.v_float(math.inf_f64(-1)),
		obj(fv("\xff", gql.v_int(7))),
	}) {
		h.value = depth_case_chain(13, leaf)
		depth_case_expect(t, &s, &h, depth_case_query("{ x: deep(extend: true) small }"),
			`{"data":{"x":null,"small":1},"errors":[{"message":"Internal error","path":["x"],"extensions":{"code":"INTERNAL"}}]}`,
			"a:deep:T a:small:- r:deep:T r:small:-", .Partial, .Internal)
	}

	// Prior mutation effects are visible even though the ordinary (same-name)
	// deep mutation aborts the response and prevents the trailing effect.
	h.value = depth_case_chain(13, gql.v_int(7))
	depth_case_limited(t, &s, &h, depth_case_query("mutation { first: tick deep(extend: true) last: tick }"),
		"ma:tick:- ma:deep:T ma:tick:- mr:tick:- mr:deep:T")
	testing.expect_value(t, h.ticks, 1)
	depth_case_expect(t, &s, &h, depth_case_query("mutation { tick }"), `{"data":{"tick":2}}`, "ma:tick:- mr:tick:-", single = true)
	testing.expect_value(t, h.ticks, 2)
}

@(test)
depth_case_preinspection_and_provisional_bytes :: proc(t: ^testing.T) {
	h := depth_case_Host{value = depth_case_chain(15, gql.v_int(7))}
	rules := [?]gql.Root_Result_Depth{{"deep", "extend", 14}, {"required", "extend", 14}}
	s, ok := depth_case_mount(t, &h, rules[:])
	if !ok {return}

	limits := depth_case_Limits
	limits.response_bytes = 512
	// The first field alone fills the response, including the final brace.
	// There is room for the next comma in the data buffer, but not its key.
	alias := strings.repeat("a", 497, context.temp_allocator)
	deep_body := strings.concatenate({`{"query":"{ `, alias, `: small deep(extend: true) z: small }"}`}, context.temp_allocator)
	depth_case_limited(t, &s, &h, deep_body,
		"a:small:- a:deep:T a:small:- r:small:- r:deep:T", .Response_Bytes, limits)

	body := strings.concatenate({`{"query":"{ `, alias, `: small required(extend: true) z: small }"}`}, context.temp_allocator)
	events :: "a:small:- a:required:T a:small:- r:small:- r:required:T"
	h.error_field = "required"
	depth_case_expect(t, &s, &h, body,
		`{"data":null,"errors":[{"message":"Resolver failed","path":["required"],"extensions":{"code":"RESOLVER"}}]}`,
		events, .Failed, .Resolver, limits = limits)
	h.error_field = ""
	// Non-null provisional output preserves the result's first actual error,
	// even when the response key would overflow the provisional data section.
	depth_case_limited(t, &s, &h, body, events, .Depth, limits)
	h.value = depth_case_chain(13, gql.v_str("\xff"))
	depth_case_expect(t, &s, &h, body,
		`{"data":null,"errors":[{"message":"Internal error","path":["required"],"extensions":{"code":"INTERNAL"}}]}`,
		events, .Failed, .Internal, limits = limits)
	h.value = depth_case_chain(13, gql.v_int(7))
	depth_case_limited(t, &s, &h, body, events, .Response_Bytes, limits)
}

@(test)
depth_case_sticky_scratch_failure :: proc(t: ^testing.T) {
	h := depth_case_Host{value = depth_case_chain(15, gql.v_int(7)), error_field = "required"}
	rules := [?]gql.Root_Result_Depth{{"required", "extend", 14}}
	s, ok := depth_case_mount(t, &h, rules[:])
	if !ok {return}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)
	fail := Fail_Alloc{backing = mem.tracking_allocator(&track), left = max(int)}
	a := mem.Allocator{procedure = fail_alloc_proc, data = &fail}
	h.caller = a
	h.fail = &fail
	body: string : `{"query":"{ small required(extend: true) z: small }"}`
	resp, err := gql.execute_json_with_result_depths(&s, &principal_token, transmute([]byte)body, depth_case_Limits, a)
	defer gql.destroy_response(&resp, a)
	testing.expect(t, h.scratch_refused && fail.failed)
	testing.expect_value(t, err, gql.Exec_Error.Out_Of_Memory)
	testing.expect(t, resp.body == nil && resp.outcome == .Data && resp.code == .None && resp.limit == .None)
	depth_case_events(t, &h, "a:small:- a:required:T a:small:- r:small:- r:required:T")
	life_clean(t, &track, 0)
}

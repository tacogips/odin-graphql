package tests

import gql ".."
import "core:fmt"
import "core:strings"
import "core:testing"

@(test)
depth_case_arguments :: proc(t: ^testing.T) {
	h := depth_case_Host{value = depth_case_chain(13, gql.v_int(7))}
	rules := [?]gql.Root_Result_Depth{
		{"deep", "extend", 13}, {"on", "extend", 13}, {"off", "extend", 13},
		{"required", "extend", 13}, {"nullableOn", "extend", 13},
	}
	s, ok := depth_case_mount(t, &h, rules[:])
	if !ok {return}
	cases := [?]struct{body, field, arg: string, code: gql.Error_Code}{
		{depth_case_Deep, "deep", "T", .None},
		{`{"query":"{ deep(extend: false) }"}`, "deep", "F", .Resource_Limit},
		{`{"query":"{ deep }"}`, "deep", "-", .Resource_Limit},
		{`{"query":"{ deep(extend: null) }"}`, "deep", "N", .Resource_Limit},
		{`{"query":"{ on }"}`, "on", "T", .None},
		{`{"query":"{ off }"}`, "off", "F", .Resource_Limit},
		{`{"query":"{ nullableOn(extend: null) }"}`, "nullableOn", "N", .Resource_Limit},
		{`{"query":"{ required(extend: true) }"}`, "required", "T", .None},
		{`{"query":"{ required }"}`, "", "", .Coercion},
		{`{"query":"{ required(extend: null) }"}`, "", "", .Coercion},
		{`{"query":"{ on(extend: null) }"}`, "", "", .Coercion},
		{`{"query":"query($b: Boolean!) { required(extend: $b) }","variables":{"b":true}}`, "required", "T", .None},
		{`{"query":"query($b: Boolean!) { required(extend: $b) }","variables":{"b":false}}`, "required", "F", .Resource_Limit},
		{`{"query":"query($b: Boolean!) { required(extend: $b) }"}`, "", "", .Coercion},
		{`{"query":"query($b: Boolean!) { required(extend: $b) }","variables":{"b":null}}`, "", "", .Coercion},
		{`{"query":"query($b: Boolean) { deep(extend: $b) }"}`, "deep", "-", .Resource_Limit},
		{`{"query":"query($b: Boolean) { on(extend: $b) }"}`, "on", "T", .None},
		{`{"query":"query($b: Boolean) { off(extend: $b) }"}`, "off", "F", .Resource_Limit},
		{`{"query":"query($b: Boolean = true) { off(extend: $b) }"}`, "off", "T", .None},
		{`{"query":"query($b: Boolean = false) { on(extend: $b) }"}`, "on", "F", .Resource_Limit},
		{`{"query":"query($b: Boolean = false) { on(extend: $b) }","variables":{"b":true}}`, "on", "T", .None},
		{`{"query":"query($b: Boolean = true) { on(extend: $b) }","variables":{"b":false}}`, "on", "F", .Resource_Limit},
		{`{"query":"query($b: Boolean = true) { nullableOn(extend: $b) }","variables":{"b":null}}`, "nullableOn", "N", .Resource_Limit},
		{`{"query":"query($b: Boolean) { on(extend: $b) }","variables":{"b":null}}`, "", "", .Coercion},
		{`{"query":"query($b: Boolean = null) { nullableOn(extend: $b) }"}`, "nullableOn", "N", .Resource_Limit},
		{`{"query":"query($b: Boolean = true) { required(extend: $b) }"}`, "required", "T", .None},
		{`{"query":"query($b: Boolean) { required(extend: $b) }","variables":{"b":true}}`, "", "", .Validation},
		{`{"query":"query($b: JSON) { deep(extend: $b) }","variables":{"b":true}}`, "", "", .Validation},
		{`{"query":"query($b: Boolean) { deep(extend: $b) }","variables":{"b":"true"}}`, "", "", .Coercion},
		{`{"query":"query($b: Boolean) { deep(extend: $b) }","variables":{"b":1}}`, "", "", .Coercion},
		{`{"query":"{ deep(extend: \"true\") }"}`, "", "", .Coercion},
		{`{"query":"{ deep(extend: 1) }"}`, "", "", .Coercion},
		{`{"query":"{ deep(extend: true, extend: true) }"}`, "", "", .Validation},
		{`{"query":"{ deep(extension: true) }"}`, "", "", .Validation},
		{`{"query":"query($extend: Boolean!){ deep @include(if: $extend) }","variables":{"extend":true}}`, "deep", "-", .Resource_Limit},
	}
	for c in cases {
		for single in ([?]bool{false, true}) {
			ev := fmt.tprintf("a:%s:%s r:%s:%s", c.field, c.arg, c.field, c.arg)
			switch c.code {
			case .None:
				depth_case_expect(t, &s, &h, c.body, depth_case_data(c.field, depth_case_list_wire(13)), ev, single = single)
			case .Resource_Limit:
				depth_case_limited(t, &s, &h, c.body, ev, single = single)
			case .Coercion, .Validation:
				depth_case_refused(t, &s, &h, c.body, c.code, single = single)
			case .Bad_Request, .Unauthenticated, .Syntax, .Unsupported, .Operation_Selection, .Unknown_Field, .Forbidden, .Resolver, .Internal:
				testing.expect(t, false, "unexpected fixture code")
			}
		}
	}
}

depth_case_fragment_chain :: proc(levels: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "{ ...F1 }")
	for i in 1 ..< levels {
		fmt.sbprintf(&b, " fragment F%d", i)
		strings.write_string(&b, " on Query { ")
		if i == levels - 1 {
			strings.write_string(&b, "deep(extend: true)")
		} else {
			fmt.sbprintf(&b, "...F%d", i + 1)
		}
		strings.write_string(&b, " }")
	}
	return strings.to_string(b)
}

@(test)
depth_case_input_depth_isolation :: proc(t: ^testing.T) {
	h := depth_case_Host{value = depth_case_chain(13, gql.v_int(7))}
	rules := [?]gql.Root_Result_Depth{{"deep", "extend", 131}}
	s, ok := depth_case_mount(t, &h, rules[:])
	if !ok {return}
	for level in 12 ..= 13 {
		wire := depth_case_list_wire(level)
		deep_wire := depth_case_list_wire(13)
		echo_wire := strings.concatenate({`{"data":{"deep":`, deep_wire, `,"echo":`, wire, `}}`}, context.temp_allocator)
		bodies := [?]struct{request, want, events: string}{
			{strings.concatenate({`{"query":"query($x: JSON){ deep(extend: true) echo(input: $x) }","variables":{"x":`, wire, `}}`}, context.temp_allocator),
			 echo_wire, "a:deep:T a:echo:- r:deep:T r:echo:-"},
			{strings.concatenate({`{"query":"{ deep(extend: true) }","variables":{"unused":`, wire, `}}`}, context.temp_allocator),
			 depth_case_data("deep", deep_wire), "a:deep:T r:deep:T"},
			{strings.concatenate({`{"query":"{ deep(extend: true) echo(input: `, wire, `) }"}`}, context.temp_allocator),
			 echo_wire, "a:deep:T a:echo:- r:deep:T r:echo:-"},
			{strings.concatenate({`{"query":"query($x: JSON = `, wire, `){ deep(extend: true) echo(input: $x) }"}`}, context.temp_allocator),
			 echo_wire, "a:deep:T a:echo:- r:deep:T r:echo:-"},
			{depth_case_query(depth_case_fragment_chain(level)),
			 depth_case_data("deep", deep_wire), "a:deep:T r:deep:T"},
		}
		for c in bodies {
			if level == 12 {
				depth_case_expect(t, &s, &h, c.request, c.want, c.events)
			} else {
				depth_case_refused(t, &s, &h, c.request, .Resource_Limit, .Depth)
			}
		}

		// Set depth = operation plus the tree's selection set plus each child set.
		open := strings.repeat("child { ", level - 2, context.temp_allocator)
		close := strings.repeat(" }", level - 2, context.temp_allocator)
		selection := strings.concatenate({"tree { ", open, "n", close, " }"}, context.temp_allocator)
		body := strings.concatenate({`{"query":"{ deep(extend: true) tree @skip(if: true) { `, open, "n", close, ` } }"}`}, context.temp_allocator)
		selected := strings.concatenate({`{"query":"{ deep(extend: true) `, selection, ` }"}`}, context.temp_allocator)
		h.tree = obj(fv("n", gql.v_int(7)))
		for _ in 0 ..< level - 2 {h.tree = obj(fv("child", h.tree))}
		if level == 12 {
			tree_wire := fmt.tprintf("%s%s%s",
				strings.repeat(`{"child":`, 10, context.temp_allocator), `{"n":7}`, strings.repeat("}", 10, context.temp_allocator))
			want := strings.concatenate({`{"data":{"deep":`, deep_wire, `,"tree":`, tree_wire, `}}`}, context.temp_allocator)
			depth_case_expect(t, &s, &h, selected, want, "a:deep:T a:tree:- r:deep:T r:tree:-")
		} else {
			depth_case_refused(t, &s, &h, selected, .Resource_Limit, .Depth)
		}
		unselected := strings.concatenate({
			`{"query":"query Main { deep(extend: true) } query Extra { `, selection, ` }","operationName":"Main"}`,
		}, context.temp_allocator)
		for request in ([?]string{body, unselected}) {
			if level == 12 {
				depth_case_expect(t, &s, &h, request, depth_case_data("deep", deep_wire), "a:deep:T a:tree:- r:deep:T")
			} else {
				depth_case_refused(t, &s, &h, request, .Resource_Limit, .Depth)
			}
		}

		// Mount validates the host default against its own limit and execution
		// separately coerces it with the ordinary (smaller) request limit.
		default_queries := [?]gql.Root{
			depth_case_queries[0],
			{"echo", {{name = "input", type = gql.ty("JSON"), default = depth_case_chain(level, gql.v_int(7)), has_default = true}}, gql.ty("JSON"), depth_case_resolve},
		}
		schema := gql.Schema{queries = default_queries[:]}
		bound, mount_err := gql.mount_with_result_depths(schema, depth_case_authorize, &h, depth_case_Limits, rules[:])
		testing.expect_value(t, mount_err, gql.Config_Error.None if level == 12 else .Bad_Default)
		if level == 13 {depth_case_empty_mount(t, bound)}
		defaults, mounted := depth_case_mount(t, &h, rules[:], gql.DEFAULT_LIMITS, &schema)
		if !mounted {return}
		default_body :: `{"query":"{ deep(extend: true) echo }"}`
		if level == 12 {
			depth_case_expect(t, &defaults, &h, default_body, echo_wire, "a:deep:T a:echo:- r:deep:T r:echo:-")
		} else {
			depth_case_refused(t, &defaults, &h, default_body, .Resource_Limit, .Depth)
		}
	}
}

@(test)
depth_case_admission_and_source_quotas :: proc(t: ^testing.T) {
	h := depth_case_Host{value = depth_case_chain(13, gql.v_int(7))}
	rules := [?]gql.Root_Result_Depth{{"deep", "extend", 131}}
	s, ok := depth_case_mount(t, &h, rules[:])
	if !ok {return}
	for body in ([?]string{
		`{"query":"{ deep(extend: true) ...F } fragment F on Query { ...F }"}`,
		`{"query":"{ deep(extend: true) } fragment F on Query { ...G } fragment G on Query { ...F }"}`,
		`{"query":"{ deep(extend: true) ...Missing @skip(if: true) }"}`,
		`{"query":"{ deep(extend: true) } fragment Unused on Query { small }"}`,
		`{"query":"query Main { deep(extend: true) } query Extra { ...Missing }","operationName":"Main"}`,
	}) {
		depth_case_refused(t, &s, &h, body, .Validation)
	}
	depth_case_refused(t, &s, &h, `{"query":"{ deep(extend: true) ghost @skip(if: true) }"}`, .Unknown_Field)
	depth_case_refused(t, &s, &h, `{"query":"query Main { deep(extend: true) } query Extra { ghost }","operationName":"Main"}`, .Unknown_Field)
	depth_case_refused(t, &s, &h, `{"query":"{ deep(extend: true) echo(input: {x: 1, x: 2}) }"}`, .Validation)
	depth_case_refused(t, &s, &h, `{"query":"{ deep(extend: true) }","variables":{"x":1,"x":2}}`, .Bad_Request)

	// Two F spreads plus two G spreads, eight expanded selections and four
	// root occurrences. Both deep occurrences merge to one dispatch.
	diamond :: `{"query":"{ ...F ...F } fragment F on Query { deep(extend: true) ...G } fragment G on Query { small @skip(if: true) }"}`
	// ...G expands once per F, and even the skipped small occurrences count.
	for boundary in ([?]struct{kind: gql.Limit_Kind, exact: int}{
		{.Fragment_Expansions, 4}, {.Selections, 8}, {.Root_Fields, 4},
	}) {
		exact := with_limit(boundary.kind, boundary.exact)
		exact.depth = 12
		depth_case_expect(t, &s, &h, diamond, depth_case_data("deep", depth_case_list_wire(13)), "a:deep:T a:small:- r:deep:T", limits = exact)
		over := with_limit(boundary.kind, boundary.exact - 1)
		over.depth = 12
		depth_case_refused(t, &s, &h, diamond, .Resource_Limit, boundary.kind, limits = over)
	}
	doc :: "{ deep(extend: true) }"
	for boundary in ([?]struct{kind: gql.Limit_Kind, exact: int}{
		{.Body_Bytes, len(depth_case_Deep)}, {.Document_Bytes, len(doc)}, {.Tokens, 8}, {.Input_Value_Nodes, 1},
	}) {
		exact := with_limit(boundary.kind, boundary.exact)
		exact.depth = 12
		depth_case_expect(t, &s, &h, depth_case_Deep, depth_case_data("deep", depth_case_list_wire(13)), "a:deep:T r:deep:T", limits = exact)
		if boundary.exact > 1 {
			over := with_limit(boundary.kind, boundary.exact - 1)
			over.depth = 12
			depth_case_refused(t, &s, &h, depth_case_Deep, .Resource_Limit, boundary.kind, limits = over)
		}
	}
	// Source alias accounting includes the skipped occurrence. The depth
	// registration changes neither source nor expanded admission limits.
	alias_body := depth_case_query("{ a: deep(extend: true) b: small @skip(if: true) }")
	limits := depth_case_Limits
	limits.aliases = 2
	depth_case_expect(t, &s, &h, alias_body, depth_case_data("a", depth_case_list_wire(13)), "a:deep:T a:small:- r:deep:T", limits = limits)
	limits.aliases = 1
	depth_case_refused(t, &s, &h, alias_body, .Resource_Limit, .Aliases, limits = limits)
	limits = depth_case_Limits
	limits.input_value_nodes = 1
	depth_case_refused(t, &s, &h, depth_case_query("{ deep(extend: true) small @skip(if: true) }"), .Resource_Limit, .Input_Value_Nodes, limits = limits)

	// Both faults are present. Envelope depth precedes malformed GraphQL.
	first := strings.concatenate({`{"query":"?","variables":{"unused":`, depth_case_list_wire(13), `}}`}, context.temp_allocator)
	depth_case_refused(t, &s, &h, first, .Resource_Limit, .Depth)
}

@(test)
depth_case_root_and_mount_isolation :: proc(t: ^testing.T) {
	h := depth_case_Host{value = depth_case_chain(13, gql.v_int(7)), other = depth_case_chain(14, gql.v_int(7))}
	rules := [?]gql.Root_Result_Depth{{"deep", "extend", 13}, {"other", "extend", 14}}
	schema := depth_case_schema()
	s, ok := depth_case_mount(t, &h, rules[:], schema = &schema)
	if !ok {return}
	empty, mounted := depth_case_mount(t, &h, nil, schema = &schema)
	if !mounted {return}
	copy_of_mount := s
	for single in ([?]bool{false, true}) {
		depth_case_expect(t, &copy_of_mount, &h, depth_case_Deep, depth_case_data("deep", depth_case_list_wire(13)), "a:deep:T r:deep:T", single = single)
		depth_case_limited(t, &empty, &h, depth_case_Deep, "a:deep:T r:deep:T", single = single)
		depth_case_expect(t, &s, &h, depth_case_Deep, depth_case_data("deep", depth_case_list_wire(13)), "a:deep:T r:deep:T", single = single)
	}
	depth_case_expect(t, &s, &h, depth_case_query("{ renamed: deep(extend: true) }"),
		depth_case_data("renamed", depth_case_list_wire(13)), "a:deep:T r:deep:T")
	depth_case_limited(t, &s, &h, depth_case_query("{ deep: plain(extend: true) small }"),
		"a:plain:T a:small:- r:plain:T")
	depth_case_limited(t, &s, &h, depth_case_query("{ a: deep(extend: true) b: deep(extend: false) small }"),
		"a:deep:T a:deep:F a:small:- r:deep:T r:deep:F")
	depth_case_limited(t, &s, &h, depth_case_query("{ b: deep(extend: false) a: deep(extend: true) small }"),
		"a:deep:F a:deep:T a:small:- r:deep:F")
	depth_case_limited(t, &s, &h, depth_case_query("{ other(extend: true) plain(extend: true) small }"),
		"a:other:T a:plain:T a:small:- r:other:T r:plain:T")
	depth_case_limited(t, &s, &h, depth_case_query("{ plain(extend: true) other(extend: true) small }"),
		"a:plain:T a:other:T a:small:- r:plain:T")

	for reverse in ([?]bool{false, true}) {
		w13, w14 := depth_case_list_wire(13), depth_case_list_wire(14)
		if reverse {
			want := strings.concatenate({`{"data":{"other":`, w14, `,"deep":`, w13, `}}`}, context.temp_allocator)
			depth_case_expect(t, &s, &h, depth_case_query("{ other(extend: true) deep(extend: true) }"),
				want, "a:other:T a:deep:T r:other:T r:deep:T")
		} else {
			want := strings.concatenate({`{"data":{"deep":`, w13, `,"other":`, w14, `}}`}, context.temp_allocator)
			depth_case_expect(t, &s, &h, depth_case_query("{ deep(extend: true) other(extend: true) }"),
				want, "a:deep:T a:other:T r:deep:T r:other:T")
		}
	}
	// Re-run one result with the other root's deeper shape, without changing its registration.
	h.value = h.other
	depth_case_limited(t, &s, &h, depth_case_query("{ other(extend: true) deep(extend: true) }"),
		"a:other:T a:deep:T r:other:T r:deep:T")
	h.value = depth_case_chain(13, gql.v_int(7))
	depth_case_expect(t, &s, &h,
		`{"query":"query($b: Boolean!) { deep(extend: true) ...F } fragment F on Query { deep(extend: $b) }","variables":{"b":true}}`,
		depth_case_data("deep", depth_case_list_wire(13)), "a:deep:T r:deep:T")
	depth_case_refused(t, &s, &h, depth_case_query("{ a: deep(extend: true) a: deep(extend: false) @skip(if: true) }"), .Validation)
	want := strings.concatenate({`{"data":{"small":1,"deep":`, depth_case_list_wire(13), `}}`}, context.temp_allocator)
	depth_case_expect(t, &s, &h, depth_case_query("{ deep(extend: true) @skip(if: true) small deep(extend: true) }"),
		want, "a:small:- a:deep:T r:small:- r:deep:T")
	depth_case_expect(t, &s, &h, depth_case_query("{ deep(extend: true) @skip(if: true) }"),
		`{"data":{}}`, "a:deep:T")

	// Only the selected operation dispatches, but the other is still planned
	// and authorized. An unselected opt-in cannot widen selected false.
	depth_case_limited(t, &s, &h,
		`{"query":"query Main { deep(extend: false) } query Extra { deep(extend: true) }","operationName":"Main"}`,
		"a:deep:F a:deep:T r:deep:F")
	h.deny = "small"
	depth_case_refused(t, &s, &h, depth_case_query("{ deep(extend: true) small @skip(if: true) }"), .Forbidden, events = "a:deep:T a:small:-")
	depth_case_refused(t, &s, &h,
		`{"query":"query Main { deep(extend: true) } query Extra { small }","operationName":"Main"}`,
		.Forbidden, events = "a:deep:T a:small:-", single = true)
	depth_case_refused(t, &s, &h, depth_case_query("{ deep(extend: true) small }"), .Forbidden, events = "a:deep:T a:small:-", single = true)
	h.deny = ""
	depth_case_limited(t, &s, &h, depth_case_query("mutation { deep(extend: true) }"), "ma:deep:T mr:deep:T", single = true)

	cases := [?]struct{body, events: string}{
		{"{ deep(extend: true) deep(extend: true) }", "a:deep:T"},
		{"{ deep(extend: true) deep(extend: true) @skip(if: true) }", "a:deep:T"},
		{"{ deep(extend: true) alias: small @skip(if: true) }", "a:deep:T a:small:-"},
		{"{ deep(extend: true) ...F @skip(if: true) } fragment F on Query { alias: small }", "a:deep:T a:small:-"},
		{"{ deep(extend: true) small }", "a:deep:T a:small:-"},
		{"{ deep(extend: true) @skip(if: true) }", "a:deep:T"},
	}
	for c in cases {
		depth_case_refused(t, &s, &h, depth_case_query(c.body), .Validation, events = c.events, single = true)
	}
	depth_case_expect(t, &s, &h, depth_case_query("{ ...F } fragment F on Query { deep(extend: true) }"),
		depth_case_data("deep", depth_case_list_wire(13)), "a:deep:T r:deep:T", single = true)
}

@(test)
depth_case_opaque_input_isolation :: proc(t: ^testing.T) {
	h := depth_case_Host{value = depth_case_chain(13, gql.v_int(7))}
	queries := [?]gql.Root{
		depth_case_queries[0],
		{"echo", {{name = "input", type = gql.ty("Opaque")}}, gql.ty("JSON"), depth_case_resolve},
	}
	schema := gql.Schema{types = depth_case_types[:], queries = queries[:]}
	rules := [?]gql.Root_Result_Depth{{"deep", "extend", 131}}
	s, ok := depth_case_mount(t, &h, rules[:], schema = &schema)
	if !ok {return}
	for level in 12 ..= 13 {
		// The opaque object contributes the first level; its value supplies the rest.
		wire := strings.concatenate({`{"v":`, depth_case_list_wire(level - 1), `}`}, context.temp_allocator)
		body := strings.concatenate({
			`{"query":"query($x: Opaque){ deep(extend: true) echo(input: $x) }","variables":{"x":`, wire, `}}`,
		}, context.temp_allocator)
		if level == 12 {
			want := strings.concatenate({`{"data":{"deep":`, depth_case_list_wire(13), `,"echo":`, wire, `}}`}, context.temp_allocator)
			depth_case_expect(t, &s, &h, body, want, "a:deep:T a:echo:- r:deep:T r:echo:-")
		} else {
			depth_case_refused(t, &s, &h, body, .Resource_Limit, .Depth)
		}
	}
	depth_case_refused(t, &s, &h,
		`{"query":"query($x: Opaque){ deep(extend: true) echo(input: $x) @skip(if: true) }","variables":{"x":[7]}}`,
		.Coercion)
}

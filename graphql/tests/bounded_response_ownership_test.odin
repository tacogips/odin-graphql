package tests

import gql ".."
import "core:mem"
import "core:strings"
import "core:testing"

raw_adapt_true_body :: `{"query":"query($wide: Boolean!) { payload(wide: $wide) }","variables":{"wide":true}}`
raw_adapt_false_body :: `{"query":"{ payload(wide: false) }"}`
raw_adapt_alias_body :: `{"query":"{ alias: payload(wide: true) }"}`
raw_adapt_leaf :: string("arena-owned leaf")

raw_adapt_Host :: struct {
	events: [8]byte,
	event_count: int,
	valid: bool,
	wide: bool,
	allocator: mem.Allocator,
}

raw_adapt_Fixture :: struct {
	host: raw_adapt_Host,
	default_items: [64]gql.Value,
	args: [2]gql.Input_Field,
	queries: [1]gql.Root,
	rules: [1]gql.Root_Result_Depth,
	schema: gql.Schema,
	limits: gql.Limits,
	mounted: gql.Result_Depth_Server,
}

raw_adapt_Case :: struct {
	request, response, events: string,
	wide: bool,
	outcome: gql.Outcome,
	code: gql.Error_Code,
	limit: gql.Limit_Kind,
}

raw_adapt_event :: proc(h: ^raw_adapt_Host, event: byte) {
	if h.event_count < len(h.events) {
		h.events[h.event_count] = event
		h.event_count += 1
	} else {
		h.valid = false
	}
}

raw_adapt_check_args :: proc(h: ^raw_adapt_Host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) {
	wide, has_wide := gql.value_get(args, "wide")
	pad, has_pad := gql.value_get(args, "pad")
	h.valid = h.valid && principal == &principal_token && kind == .Query &&
		field == "payload" && context.allocator == h.allocator &&
		has_wide && wide.kind == .Bool && wide.b == h.wide &&
		has_pad && pad.kind == .List && len(pad.items) == 64
	for item in pad.items {
		h.valid = h.valid && item.kind == .Int && item.i == 7
	}
}

raw_adapt_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	h := cast(^raw_adapt_Host)host
	raw_adapt_event(h, 'A')
	raw_adapt_check_args(h, principal, kind, field, args)
	return .Allow
}

raw_adapt_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	h := cast(^raw_adapt_Host)host
	raw_adapt_event(h, 'R')
	raw_adapt_check_args(h, principal, kind, field, args)
	h.valid = h.valid && arena != h.allocator
	leaf, leaf_err := make([]byte, len(raw_adapt_leaf), arena)
	if leaf_err != nil {return {}, .Failed}
	copy(leaf, transmute([]byte)raw_adapt_leaf)
	value := gql.v_str(string(leaf))
	// Twelve singleton lists plus the string have depth and node count 13.
	// Distinct out-of-band scratch allocations exercise record-array growth.
	for _ in 0 ..< 12 {
		items, err := make([]gql.Value, 2, arena)
		if err != nil {return {}, .Failed}
		items[0] = value
		value = gql.v_list(items[:1])
	}
	return value, .None
}

raw_adapt_init :: proc(f: ^raw_adapt_Fixture) {
	for &item in f.default_items {item = gql.v_int(7)}
	f.args = {
		{name = "wide", type = gql.ty_nn("Boolean")},
		{name = "pad", type = gql.ty_list("Int"), default = gql.v_list(f.default_items[:]), has_default = true},
	}
	f.queries = {{name = "payload", result = gql.ty("JSON"), args = f.args[:], resolve = raw_adapt_resolve}}
	f.rules = {{"payload", "wide", 13}}
	f.schema = {queries = f.queries[:]}
	f.limits = gql.default_limits()
	f.limits.depth = 12
	f.limits.result_nodes = 13
	f.limits.projected_nodes = 13
	f.limits.response_bytes = 512
}

raw_adapt_success :: proc(request: string, alias := false) -> raw_adapt_Case {
	name := "alias" if alias else "payload"
	wire := strings.concatenate({
		`{"data":{"`, name, `":[[[[[[[[[[[["arena-owned leaf"]]]]]]]]]]]]}}`,
	}, context.temp_allocator)
	return {request, wire, "AR", true, .Data, .None, .None}
}

raw_adapt_depth_failure :: proc(request: string, wide: bool) -> raw_adapt_Case {
	return {request, null_data("RESOURCE_LIMIT", "depth"), "AR", wide, .Failed, .Resource_Limit, .Depth}
}

raw_adapt_mount :: proc(f: ^raw_adapt_Fixture, allocator: mem.Allocator) -> (gql.Result_Depth_Server, gql.Config_Error) {
	context.allocator = allocator
	// Execution depth must come from the forwarded limits, not this mount.
	mount_limits := f.limits
	mount_limits.depth = 14
	return gql.mount_with_result_depths(f.schema, raw_adapt_authorize, &f.host, mount_limits, f.rules[:])
}

raw_adapt_expect_response :: proc(t: ^testing.T, response: gql.Response, c: raw_adapt_Case) {
	testing.expect_value(t, string(response.body), c.response)
	testing.expect_value(t, response.outcome, c.outcome)
	testing.expect_value(t, response.code, c.code)
	testing.expect_value(t, response.limit, c.limit)
}

raw_adapt_expect_oom_response :: proc(t: ^testing.T, response: gql.Response) {
	testing.expect(t, response.body == nil)
	testing.expect_value(t, response.outcome, gql.Outcome.Data)
	testing.expect_value(t, response.code, gql.Error_Code.None)
	testing.expect_value(t, response.limit, gql.Limit_Kind.None)
}

raw_adapt_expect_owned :: proc(t: ^testing.T, track: ^mem.Tracking_Allocator, probe: ^Life_Probe, response: gql.Response, prior_live: int) {
	testing.expect(t, len(response.body) > 0)
	testing.expect_value(t, len(track.allocation_map), prior_live + 1)
	entry, live := track.allocation_map[raw_data(response.body)]
	testing.expect(t, live)
	testing.expect_value(t, entry.size, len(response.body))
	testing.expect(t, entry.mode == .Alloc || entry.mode == .Alloc_Non_Zeroed)
	testing.expect(t, raw_data(response.body) == probe.last, "allocator grew after allocating the final copy")
}

raw_adapt_exec :: proc(f: ^raw_adapt_Fixture, standard, single: bool, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	if standard {return gql.execute_json(&f.mounted.server, principal, body, limits, allocator)}
	if single {return gql.execute_single_json_with_result_depths(&f.mounted, principal, body, limits, allocator)}
	return gql.execute_json_with_result_depths(&f.mounted, principal, body, limits, allocator)
}

raw_adapt_direct_run :: proc(t: ^testing.T, f: ^raw_adapt_Fixture, track: ^mem.Tracking_Allocator, c: raw_adapt_Case, single: bool, left: int) -> Life_Probe {
	probe := life_probe(mem.tracking_allocator(track), left)
	allocator := life_allocator(&probe)
	f.host = {valid = true, wide = c.wide, allocator = allocator}
	response, err := raw_adapt_exec(f, false, single, &principal_token, transmute([]byte)c.request, f.limits, allocator)
	f.host.allocator = {}
	events := string(f.host.events[:f.host.event_count])
	testing.expect(t, f.host.valid)
	if probe.fa.failed {
		testing.expect_value(t, err, gql.Exec_Error.Out_Of_Memory)
		raw_adapt_expect_oom_response(t, response)
		testing.expectf(t, strings.has_prefix(c.events, events), "ordinal %d: events %q", left, events)
	} else {
		testing.expect_value(t, err, gql.Exec_Error.None)
		raw_adapt_expect_response(t, response, c)
		raw_adapt_expect_owned(t, track, &probe, response, 0)
		testing.expect_value(t, events, c.events)
	}
	attempts := probe.attempts
	gql.destroy_response(&response, allocator)
	testing.expect_value(t, probe.attempts, attempts)
	life_clean(t, track, left)
	return probe
}

@(test)
raw_adapt_mount_and_direct_allocation_ordinals :: proc(t: ^testing.T) {
	f: raw_adapt_Fixture
	raw_adapt_init(&f)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)
	backing := mem.tracking_allocator(&track)

	base := life_probe(backing)
	mounted, mount_err := raw_adapt_mount(&f, life_allocator(&base))
	testing.expect_value(t, mount_err, gql.Config_Error.None)
	testing.expect(t, !base.fa.failed && base.attempts > 0)
	life_clean(t, &track, -1)
	if testing.failed(t) {return}
	f.mounted = mounted
	for k in 0 ..= base.attempts {
		probe := life_probe(backing, k)
		r, err := raw_adapt_mount(&f, life_allocator(&probe))
		testing.expectf(t, probe.fa.failed == (k < base.attempts), "mount ordinal %d of %d", k, base.attempts)
		if k < base.attempts {
			testing.expect_value(t, err, gql.Config_Error.Out_Of_Memory)
			testing.expect(t, r.server.authorize == nil && r.server.host == nil && r.rules == nil)
		} else {
			testing.expect_value(t, err, gql.Config_Error.None)
			testing.expect(t, r.server.host == &f.host && raw_data(r.rules) == raw_data(f.rules[:]))
			f.mounted = r
		}
		life_clean(t, &track, k)
		if testing.failed(t) {return}
	}
	testing.expect_value(t, f.host.event_count, 0)

	cases := [?]raw_adapt_Case{raw_adapt_success(raw_adapt_true_body), raw_adapt_depth_failure(raw_adapt_false_body, false)}
	policies := [?]bool{false, true}
	for single in policies {
		for c in cases {
			run := raw_adapt_direct_run(t, &f, &track, c, single, max(int))
			testing.expect(t, !run.fa.failed && run.attempts > 0 && run.resize_at >= 0)
			if testing.failed(t) {return}
			for k in 0 ..= run.attempts {
				probe := raw_adapt_direct_run(t, &f, &track, c, single, k)
				testing.expectf(t, probe.fa.failed == (k < run.attempts), "direct single=%v ordinal %d of %d", single, k, run.attempts)
				if testing.failed(t) {return}
			}
		}
	}
}

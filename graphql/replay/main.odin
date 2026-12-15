package main

// Replays ITF traces of specs/admission.qnt against the production lifecycle
// transitions (graphql/lifecycle.odin), the same procedures execute_json uses.
// Only decoded actions and inputs are fed to the implementation; every
// observable is compared against the independent expected state.
//
// Usage: replay TRACE...   exit 0 all pass, 1 a trace failed, 2 usage, 3 leak.

import "core:mem"
import "core:os"
import gql ".."
import q "../../vendor/raven/quint-odin"

FIELDS :: []string {
	"phase", "root_count", "cursor", "limit", "used", "planned_keys", "calls", "failure", "op",
	"a_key", "a_valid", "a_authorized", "a_included", "a_cost", "a_terminal", "a_root_count", "a_limit",
}

Action :: struct {
	op:         string, // borrowed from the per-step arena; used only within the step
	key:        int,
	valid:      bool,
	authorized: bool,
	included:   bool,
	cost:       int,
	terminal:   bool,
	root_count: int,
	limit:      int,
}

Expected :: struct {
	phase:        string,
	root_count:   int,
	cursor:       int,
	limit:        int,
	used:         int,
	planned_keys: []int,
	calls:        []int,
	failure:      string,
}

decode_int_list :: proc(v: q.Value, a: mem.Allocator) -> (out: []int, err: q.Decode_Error) {
	l := q.expect_list(v) or_return
	out = make([]int, len(l), a)
	for item, i in l {
		x, e := q.expect_int(item, int)
		if e != nil {
			return nil, q.in_index(e, i)
		}
		out[i] = x
	}
	return out, nil
}

@(private = "file")
get_int :: proc(row: q.Record, name: string) -> (int, q.Decode_Error) {
	x, e := q.expect_int(q.field_value(row, name), int)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	return x, nil
}

@(private = "file")
get_bool :: proc(row: q.Record, name: string) -> (bool, q.Decode_Error) {
	x, e := q.expect_bool(q.field_value(row, name))
	if e != nil {
		return false, q.in_field(e, name)
	}
	return x, nil
}

@(private = "file")
get_string :: proc(row: q.Record, name: string) -> (string, q.Decode_Error) {
	x, e := q.expect_string(q.field_value(row, name))
	if e != nil {
		return "", q.in_field(e, name)
	}
	return x, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (r: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, FIELDS) or_return
	r.op = get_string(row, "op") or_return
	r.key = get_int(row, "a_key") or_return
	r.valid = get_bool(row, "a_valid") or_return
	r.authorized = get_bool(row, "a_authorized") or_return
	r.included = get_bool(row, "a_included") or_return
	r.cost = get_int(row, "a_cost") or_return
	r.terminal = get_bool(row, "a_terminal") or_return
	r.root_count = get_int(row, "a_root_count") or_return
	r.limit = get_int(row, "a_limit") or_return
	return r, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, FIELDS) or_return
	r.phase = get_string(row, "phase") or_return
	r.root_count = get_int(row, "root_count") or_return
	r.cursor = get_int(row, "cursor") or_return
	r.limit = get_int(row, "limit") or_return
	r.used = get_int(row, "used") or_return
	r.failure = get_string(row, "failure") or_return
	pk, e1 := decode_int_list(q.field_value(row, "planned_keys"), a)
	if e1 != nil {
		return r, q.in_field(e1, "planned_keys")
	}
	r.planned_keys = pk
	cs, e2 := decode_int_list(q.field_value(row, "calls"), a)
	if e2 != nil {
		return r, q.in_field(e2, "calls")
	}
	r.calls = cs
	return r, nil
}

apply_init :: proc(l: ^gql.Lifecycle, a: Action) -> bool {
	if a.op != "init" {
		return false
	}
	gql.lifecycle_init(l)
	return true
}

apply_step :: proc(l: ^gql.Lifecycle, a: Action) -> bool {
	switch a.op {
	case "begin":
		return gql.lifecycle_begin(l, a.root_count, a.limit)
	case "check":
		return gql.lifecycle_check(l, a.key, a.valid, a.authorized, a.included, a.cost)
	case "seal":
		return gql.lifecycle_seal(l)
	case "dispatch":
		_, ok := gql.lifecycle_dispatch(l, a.cost, a.terminal)
		return ok
	case "finish":
		return gql.lifecycle_finish(l)
	}
	return false
}

phase_name :: proc(p: gql.Phase) -> string {
	switch p {
	case .Initial: return "initial"
	case .Checking: return "checking"
	case .Ready: return "ready"
	case .Running: return "running"
	case .Rejected: return "rejected"
	case .Finished: return "finished"
	}
	return "?"
}

failure_name :: proc(f: gql.Lifecycle_Failure) -> string {
	switch f {
	case .None: return "none"
	case .Validation: return "validation"
	case .Forbidden: return "forbidden"
	case .Resource_Limit: return "resource_limit"
	case .Execution_Error: return "execution_error"
	}
	return "?"
}

compare :: proc(l: ^gql.Lifecycle, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	q.check_field(diffs, "phase", e.phase, phase_name(l.phase))
	q.check_field(diffs, "root_count", e.root_count, l.root_count)
	q.check_field(diffs, "cursor", e.cursor, l.cursor)
	q.check_field(diffs, "limit", e.limit, l.limit)
	q.check_field(diffs, "used", e.used, l.used)
	q.check_list(diffs, "planned_keys", e.planned_keys, l.planned_keys[:])
	q.check_list(diffs, "calls", e.calls, l.calls[:])
	q.check_field(diffs, "failure", e.failure, failure_name(l.failure))
	return len(diffs) == 0
}

action_name :: proc(a: Action) -> string {
	return a.op
}

cleanup :: proc(l: ^gql.Lifecycle) {
	gql.lifecycle_destroy(l)
}

main :: proc() {
	driver := q.Driver(gql.Lifecycle, Expected, Action) {
		name            = "graphql-admission",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}

package main

import "core:mem"
import "core:os"
import "core:fmt"
import q "../../../vendor/raven/quint-odin"
import gql "../.."

// The case identifier and mode come from the recorded input, never its expected state.
Observation :: struct {
 outcome: gql.Outcome,
 code: gql.Error_Code,
 err: gql.Exec_Error,
 calls: int,
 writes: int,
}

Counters :: struct { calls, writes: int }

// lifetime: static, borrowed by the response writer for the length of one request.
item_fields := [?]gql.Field_Value{{name = "id", value = {kind = .Int, i = 1}}}

resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
 c := cast(^Counters)host
 c.calls += 1
 if kind == .Mutation { c.writes += 1 }
 if field == "item" { return gql.v_obj(item_fields[:]), .None }
 return gql.v_int(1), .None
}

authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
 return .Allow
}

roots := [?]gql.Root {{name = "next", result = gql.ty("Int"), resolve = resolve}, {name = "item", result = gql.ty("Item"), resolve = resolve}}
types := [?]gql.Type_Def {{name = "Item", kind = .Object, fields = {{"id", gql.ty("Int")}}}}

// Run a fresh server and counters for each recorded input.
run_case :: proc(case_input: string, single_mode: bool) -> (Observation, bool) {
 body: string
 switch case_input {
 case "positive": body = `{"query":"mutation { next }"}`
 case "duplicate": body = `{"query":"mutation { next next }"}`
 case "skipped_fragment_alias": body = `{"query":"mutation { item { id ...F @skip(if: true) } } fragment F on Item { renamed: id }"}`
 case "late_invalid": body = `{"query":"mutation { next missing }"}`
 case: return {}, false
 }
 counters: Counters
 schema := gql.Schema{types = types[:], queries = roots[:], mutations = roots[:]}
 server, config_err := gql.mount(schema, authorize, &counters, gql.default_limits())
 if config_err != .None {return {}, false}
 principal: int
 response: gql.Response
 err: gql.Exec_Error
 if single_mode {
  response, err = gql.execute_single_json(&server, &principal, transmute([]byte)body, gql.default_limits())
 } else {
  response, err = gql.execute_json(&server, &principal, transmute([]byte)body, gql.default_limits())
 }
 result := Observation{response.outcome, response.code, err, counters.calls, counters.writes}
 gql.destroy_response(&response, context.allocator)
 return result, true
}

Row :: struct { op, case_input, phase, outcome: string, single_mode: bool, calls, writes: int }
State :: struct { result: Observation, ran: bool }
decode :: proc(row: q.Record, a: mem.Allocator) -> (r: Row, err: q.Decode_Error) {
 r.op = q.expect_string(q.field_value(row, "op")) or_return
 r.case_input = q.expect_string(q.field_value(row, "case_input")) or_return
 r.phase = q.expect_string(q.field_value(row, "phase")) or_return
 r.outcome = q.expect_string(q.field_value(row, "outcome")) or_return
 r.single_mode = q.expect_bool(q.field_value(row, "single_mode")) or_return
 r.calls = q.expect_int(q.field_value(row, "calls"), int) or_return
 r.writes = q.expect_int(q.field_value(row, "writes"), int) or_return
 return r, nil
}
init :: proc(s: ^State, r: Row) -> bool { return r.op == "init" }
step :: proc(s: ^State, r: Row) -> bool {
 if r.phase == "denied" || r.phase == "finished" {
  result, ok := run_case(r.case_input, r.single_mode)
  if !ok { return false }
  s.result = result
  s.ran = true
 }
 return true
}
compare :: proc(s: ^State, r: Row, diffs: ^[dynamic]q.Field_Diff) -> bool {
 if !s.ran { return true }
 if s.result.calls != r.calls { fmt.println("CALL_COUNT_MISMATCH") }
 q.check_field(diffs, "calls", r.calls, s.result.calls)
 q.check_field(diffs, "writes", r.writes, s.result.writes)
 expected := gql.Outcome.Rejected
 if r.outcome == "success" { expected = .Data }
 q.check_field(diffs, "outcome", expected, s.result.outcome)
 code := gql.Error_Code.None
 if r.outcome == "policy" { code = .Validation }
 if r.outcome == "validation" { code = .Unknown_Field }
 q.check_field(diffs, "code", code, s.result.code)
 q.check_field(diffs, "execution_error", gql.Exec_Error.None, s.result.err)
 if len(diffs) == 0 {
  fmt.println("PASS", r.case_input)
 }
 return len(diffs) == 0
}
name :: proc(r: Row) -> string { return r.op }
main :: proc() {
 driver := q.Driver(State, Row, Row){name = "single-policy", decode_action = decode, decode_expected = decode, apply_init = init, apply_step = step, compare = compare, action_name = name}
 os.exit(q.run_cli(driver))
}

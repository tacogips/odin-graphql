package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import gql "../.."

// Replays graphql/specs/list_origin.qnt through mounted public execution.
// Kinds, routes and inclusion are inputs. The engine observation is compared
// with the independent history at every started step and with the modeled
// merge at the resolved step.

Counters :: struct {
 calls: int,
 bit: bool,
}

resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
 c := cast(^Counters)host
 c.calls += 1
 opts, _ := gql.value_get(args, "opts")
 tags, _ := gql.value_get(opts, "tags")
 c.bit = gql.list_was_implicit(tags)
 return gql.v_int(1), .None
}

authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
 return .Allow
}

types := [?]gql.Type_Def {{name = "Opts", kind = .Input_Object, inputs = {{name = "tags", type = gql.ty_list_nn_items("String")}}}}
roots := [?]gql.Root {{name = "probe", args = {{name = "opts", type = gql.ty("Opts")}}, result = gql.ty("Int"), resolve = resolve}}

Occ :: struct {
 kind, route: string,
 inc: bool,
}

// Joins literal syntax and values without format directives. Braces and
// percent signs in GraphQL and JSON text must never reach a format string.
cat :: proc(parts: ..string) -> (string, bool) {
 joined, err := strings.concatenate(parts, context.temp_allocator)
 return joined, err == nil
}

// Appends one selection plus its variable declaration and value.
occurrence :: proc(o: Occ, tag: string, sels, decls, vars: ^[dynamic]string) -> bool {
 // The query text sits inside a JSON string, so its quotes are escaped.
 lit := o.kind == "list" ? `[\"a\"]` : `\"a\"`
 js := o.kind == "list" ? `["a"]` : `"a"`
 skip := o.inc ? "" : " @skip(if: true)"
 switch o.route {
 case "literal":
  sel := cat("probe(opts: {tags: ", lit, "})", skip) or_return
  append(sels, sel)
 case "variable":
  sel := cat("probe(opts: $o", tag, ")", skip) or_return
  decl := cat("$o", tag, ": Opts") or_return
  value := cat(`"o`, tag, `":{"tags":`, js, "}") or_return
  append(sels, sel)
  append(decls, decl)
  append(vars, value)
 case "nested":
  sel := cat("probe(opts: {tags: $p", tag, "})", skip) or_return
  decl := cat("$p", tag, ": [String!]") or_return
  value := cat(`"p`, tag, `":`, js) or_return
  append(sels, sel)
  append(decls, decl)
  append(vars, value)
 case:
  return false
 }
 return true
}

Observation :: struct {
 calls: int,
 bit: bool,
 outcome: gql.Outcome,
 err: gql.Exec_Error,
}

run_case :: proc(a: Occ, b_present: bool, b: Occ) -> (Observation, bool) {
 sels := make([dynamic]string, context.temp_allocator)
 decls := make([dynamic]string, context.temp_allocator)
 vars := make([dynamic]string, context.temp_allocator)
 if !occurrence(a, "a", &sels, &decls, &vars) { return {}, false }
 if b_present && !occurrence(b, "b", &sels, &decls, &vars) { return {}, false }
 joined_sels, sels_err := strings.join(sels[:], " ", context.temp_allocator)
 if sels_err != nil { return {}, false }
 head := ""
 if len(decls) > 0 {
  joined_decls, decls_err := strings.join(decls[:], ", ", context.temp_allocator)
  if decls_err != nil { return {}, false }
  head_ok: bool
  head, head_ok = cat("query(", joined_decls, ") ")
  if !head_ok { return {}, false }
 }
 query, query_ok := cat(head, "{ ", joined_sels, " }")
 if !query_ok { return {}, false }
 body, body_ok := cat(`{"query":"`, query, `"`)
 if !body_ok { return {}, false }
 if len(vars) > 0 {
  joined_vars, vars_err := strings.join(vars[:], ",", context.temp_allocator)
  if vars_err != nil { return {}, false }
  body, body_ok = cat(body, `,"variables":{`, joined_vars, "}")
  if !body_ok { return {}, false }
 }
 body, body_ok = cat(body, "}")
 if !body_ok { return {}, false }
 counters: Counters
 schema := gql.Schema{types = types[:], queries = roots[:]}
 server, config_err := gql.mount(schema, authorize, &counters, gql.default_limits())
 if config_err != .None { return {}, false }
 principal: int
 response, err := gql.execute_json(&server, &principal, transmute([]byte)body, gql.default_limits())
 result := Observation{counters.calls, counters.bit, response.outcome, err}
 gql.destroy_response(&response, context.allocator)
 return result, true
}

Row :: struct {
 op, phase, a_kind, a_route, b_kind, b_route: string,
 a_inc, b_present, b_inc, observed, hist: bool,
}
State :: struct { result: Observation, ran: bool }

decode :: proc(row: q.Record, a: mem.Allocator) -> (r: Row, err: q.Decode_Error) {
 r.op = q.expect_string(q.field_value(row, "op")) or_return
 r.phase = q.expect_string(q.field_value(row, "phase")) or_return
 r.a_kind = q.expect_string(q.field_value(row, "a_kind")) or_return
 r.a_route = q.expect_string(q.field_value(row, "a_route")) or_return
 r.b_kind = q.expect_string(q.field_value(row, "b_kind")) or_return
 r.b_route = q.expect_string(q.field_value(row, "b_route")) or_return
 r.a_inc = q.expect_bool(q.field_value(row, "a_inc")) or_return
 r.b_present = q.expect_bool(q.field_value(row, "b_present")) or_return
 r.b_inc = q.expect_bool(q.field_value(row, "b_inc")) or_return
 r.observed = q.expect_bool(q.field_value(row, "observed")) or_return
 r.hist = q.expect_bool(q.field_value(row, "hist")) or_return
 return r, nil
}

// Runs the engine for every state after the start and keeps the observation.
run_row :: proc(s: ^State, r: Row) -> bool {
 s.ran = false
 if r.phase == "start" { return true }
 result, ok := run_case(Occ{r.a_kind, r.a_route, r.a_inc}, r.b_present, Occ{r.b_kind, r.b_route, r.b_inc})
 if !ok { return false }
 s.result = result
 s.ran = true
 return true
}
init :: proc(s: ^State, r: Row) -> bool { return r.op == "init" && run_row(s, r) }
step :: proc(s: ^State, r: Row) -> bool { return run_row(s, r) }

compare :: proc(s: ^State, r: Row, diffs: ^[dynamic]q.Field_Diff) -> bool {
 if !s.ran {
  // Start state. Nothing may have run and the model holds no origin yet.
  q.check_field(diffs, "observed", false, r.observed)
  return len(diffs) == 0
 }
 want_calls := 0
 if r.a_inc || (r.b_present && r.b_inc) { want_calls = 1 }
 q.check_field(diffs, "calls", want_calls, s.result.calls)
 q.check_field(diffs, "engine_error", gql.Exec_Error.None, s.result.err)
 q.check_field(diffs, "outcome", gql.Outcome.Data, s.result.outcome)
 q.check_field(diffs, "history", r.hist, s.result.bit)
 if r.phase == "resolved" { q.check_field(diffs, "observed", r.observed, s.result.bit) }
 if len(diffs) > 0 {
  fmt.println("ORIGIN_MISMATCH")
 } else if r.phase == "resolved" {
  fmt.println("PASS resolved", r.a_kind, r.a_route, r.a_inc, r.b_present, r.b_kind, r.b_route, r.b_inc, r.observed)
 }
 return len(diffs) == 0
}
name :: proc(r: Row) -> string { return r.op }
main :: proc() {
 driver := q.Driver(State, Row, Row){name = "list-origin", decode_action = decode, decode_expected = decode, apply_init = init, apply_step = step, compare = compare, action_name = name}
 os.exit(q.run_cli(driver))
}

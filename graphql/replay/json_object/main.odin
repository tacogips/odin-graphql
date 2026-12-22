package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import gql "../.."

// Replays graphql/specs/json_object.qnt through mount and public execution.
// Only the decoded inputs drive the engine. Outcome, code and resolver calls
// are compared with the model at init and at every step.

Host :: struct {
 calls: int,
 reply: string,
}

duplicate_fields := [?]gql.Field_Value {{"k", {kind = .Int, i = 1}}, {"k", {kind = .Int, i = 2}}}
object_fields := [?]gql.Field_Value {{"k", {kind = .Int, i = 1}}}

resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
 h := cast(^Host)host
 h.calls += 1
 switch h.reply {
 case "object": return gql.v_obj(object_fields[:]), .None
 case "string": return gql.v_str("{}"), .None
 case "duplicate": return gql.v_obj(duplicate_fields[:]), .None
 }
 return {}, .Failed
}

authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
 return .Allow
}

types := [?]gql.Type_Def {
 {name = "JSONObject", kind = .JSON_Object},
 {name = "MetadataObject", kind = .JSON_Object},
}
roots := [?]gql.Root {
 {name = "jsonObject", args = {{name = "v", type = gql.ty_nn("JSONObject")}}, result = gql.ty_nn("JSONObject"), resolve = resolve},
 {name = "metadataObject", args = {{name = "v", type = gql.ty_nn("MetadataObject")}}, result = gql.ty_nn("MetadataObject"), resolve = resolve},
}

Row :: struct {
 op, phase, reg, declared, target, shape, reply, outcome, code: string,
 calls: int,
}

Observation :: struct {
 calls: int,
 outcome, code: string,
}

State :: struct { seen: Observation }

outcome_name :: proc(o: gql.Outcome) -> string {
 switch o {
 case .Data: return "data"
 case .Partial: return "partial"
 case .Rejected: return "rejected"
 case .Failed: return "failed"
 }
 return "unknown"
}

request_body :: proc(r: Row) -> (string, bool) {
 value: string
 switch r.shape {
 case "object": value = `{"k":1}`
 case "string": value = `"{}"`
 case "list": value = `[{}]`
 case "number": value = `7`
 case: return "", false
 }
 root: string
 switch r.target {
 case "JSONObject": root = "jsonObject"
 case "MetadataObject": root = "metadataObject"
 case: return "", false
 }
 body, err := strings.concatenate({`{"query":"query($v: `, r.declared, `!) { r: `, root, `(v: $v) }","variables":{"v":`, value, `}}`}, context.temp_allocator)
 return body, err == nil
}

run_case :: proc(r: Row) -> (Observation, bool) {
 host := Host{reply = r.reply}
 schema := gql.Schema{queries = roots[:]}
 switch r.reg {
 case "scalar": schema.types = types[:]
 case "omitted":
 case: return {}, false
 }
 server, config_err := gql.mount(schema, authorize, &host, gql.default_limits())
 if config_err == .Bad_Type_Ref { return Observation{host.calls, "unmounted", "BAD_TYPE_REF"}, true }
 if config_err != .None { return {}, false }
 body, ok := request_body(r)
 if !ok { return {}, false }
 principal: int
 response, err := gql.execute_json(&server, &principal, transmute([]byte)body, gql.default_limits())
 if err != .None { return {}, false }
 code := response.code == .None ? "NONE" : gql.error_code_name(response.code)
 result := Observation{host.calls, outcome_name(response.outcome), code}
 gql.destroy_response(&response, context.allocator)
 return result, true
}

decode :: proc(row: q.Record, a: mem.Allocator) -> (r: Row, err: q.Decode_Error) {
 r.op = q.expect_string(q.field_value(row, "op")) or_return
 r.phase = q.expect_string(q.field_value(row, "phase")) or_return
 r.reg = q.expect_string(q.field_value(row, "reg")) or_return
 r.declared = q.expect_string(q.field_value(row, "declared")) or_return
 r.target = q.expect_string(q.field_value(row, "target")) or_return
 r.shape = q.expect_string(q.field_value(row, "shape")) or_return
 r.reply = q.expect_string(q.field_value(row, "reply")) or_return
 r.outcome = q.expect_string(q.field_value(row, "outcome")) or_return
 r.code = q.expect_string(q.field_value(row, "code")) or_return
 r.calls = q.expect_int(q.field_value(row, "calls"), int) or_return
 return r, nil
}

// Before the request nothing may have run.
init :: proc(s: ^State, r: Row) -> bool {
 s.seen = Observation{0, "pending", "NONE"}
 return r.op == "init" && r.phase == "start"
}

step :: proc(s: ^State, r: Row) -> bool {
 if r.phase != "done" { return false }
 seen, ok := run_case(r)
 s.seen = seen
 return ok
}

compare :: proc(s: ^State, r: Row, diffs: ^[dynamic]q.Field_Diff) -> bool {
 q.check_field(diffs, "outcome", r.outcome, s.seen.outcome)
 q.check_field(diffs, "code", r.code, s.seen.code)
 calls_ok := r.calls == s.seen.calls
 q.check_field(diffs, "calls", r.calls, s.seen.calls)
 if !calls_ok {
  fmt.println("CALL_COUNT_MISMATCH")
 } else if len(diffs) == 0 && r.phase == "done" {
  fmt.println("PASS submitted", r.reg, r.declared, r.target, r.shape, r.reply, r.code)
 }
 return len(diffs) == 0
}

name :: proc(r: Row) -> string { return r.op }

main :: proc() {
 driver := q.Driver(State, Row, Row){name = "json-object", decode_action = decode, decode_expected = decode, apply_init = init, apply_step = step, compare = compare, action_name = name}
 os.exit(q.run_cli(driver))
}

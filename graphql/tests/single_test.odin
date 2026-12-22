package tests

import gql ".."
import "core:testing"
import "core:mem"

@(test)
single_policy_prevents_dispatch :: proc(t: ^testing.T) {
 f: Fixture
 if !fixture_init(t, &f) {return}
 defer host_destroy(&f.host)
 cases := [?]string {
  `{"query":"mutation { next next }"}`,
  `{"query":"mutation { next exportWorkflowDefinition(input: {workflowName: \"a\", writeToSource: true}) { wroteToSource } }"}`,
  `{"query":"{ next item { id } }"}`,
  `{"query":"{ item { ... on Item { x: id } } }"}`,
  `{"query":"mutation { next next @skip(if: true) }"}`,
  `{"query":"mutation { next @skip(if: true) }"}`,
  `{"query":"mutation { next: next }"}`,
  `{"query":"mutation($skip: Boolean!) { exportWorkflowDefinition(input: {workflowName: \"a\", writeToSource: true}) { wroteToSource x: wroteToSource @skip(if: $skip) } }", "variables":{"skip":true}}`,
  `{"query":"{ item { id: id } }"}`,
  `{"query":"{ item { ...F @skip(if: true) id } } fragment F on Item { x: id }"}`,
  `{"query":"mutation { ...F ...F } fragment F on Mutation { next }"}`,
 }
 for body in cases {
  host_reset(&f.host)
  resp, err := gql.execute_single_json(&f.server, &principal_token, transmute([]byte)body, gql.default_limits())
  testing.expect_value(t, err, gql.Exec_Error.None)
  testing.expect_value(t, resp.outcome, gql.Outcome.Rejected)
  testing.expect_value(t, resp.code, gql.Error_Code.Validation)
  testing.expect_value(t, string(resp.body), rejected("VALIDATION"))
  testing.expect_value(t, len(f.host.calls), 0)
  testing.expect_value(t, f.host.counter, i64(0))
  gql.destroy_response(&resp, context.allocator)
 }
 resp, err := gql.execute_single_json(&f.server, &principal_token, transmute([]byte)string(`{"query":"mutation { next }"}`), gql.default_limits())
 testing.expect_value(t, err, gql.Exec_Error.None)
 testing.expect_value(t, f.host.counter, i64(1))
 gql.destroy_response(&resp, context.allocator)
}

@(test)
single_policy_variables_and_general_api :: proc(t: ^testing.T) {
 f: Fixture
 if !fixture_init(t, &f) {return}
 defer host_destroy(&f.host)
 body := `{"query":"mutation M($n: Int) { ...F } fragment F on Mutation { next(by: $n) }", "variables":{"n":2}}`
 resp, err := gql.execute_single_json(&f.server, &principal_token, transmute([]byte)body, gql.default_limits())
 testing.expect_value(t, err, gql.Exec_Error.None)
 testing.expect_value(t, f.host.counter, i64(2))
 testing.expect_value(t, len(f.host.calls), 1)
 testing.expect_value(t, string(resp.body), `{"data":{"next":2}}`)
 gql.destroy_response(&resp, context.allocator)
 host_reset(&f.host)
 general := `{"query":"mutation { a: next b: next }"}`
 resp, err = gql.execute_json(&f.server, &principal_token, transmute([]byte)general, gql.default_limits())
 testing.expect_value(t, err, gql.Exec_Error.None)
 testing.expect_value(t, f.host.counter, i64(2))
 testing.expect_value(t, len(f.host.calls), 2)
 gql.destroy_response(&resp, context.allocator)
}

@(test)
single_policy_values_and_selected_operation :: proc(t: ^testing.T) {
 f: Fixture
 if !fixture_init(t, &f) {return}
 defer host_destroy(&f.host)
 body := `{"query":"mutation { exportWorkflowDefinition(input: {workflowName: \"a:b\"}) { wroteToSource } }"}`
 resp, err := gql.execute_single_json(&f.server, &principal_token, transmute([]byte)body, gql.default_limits())
 testing.expect_value(t, err, gql.Exec_Error.None)
 testing.expect_value(t, resp.outcome, gql.Outcome.Data)
 gql.destroy_response(&resp, context.allocator)
 host_reset(&f.host)
 body = `{"query":"query A { x: item { id } } query B { item { id } }","operationName":"B"}`
 resp, err = gql.execute_single_json(&f.server, &principal_token, transmute([]byte)body, gql.default_limits())
 testing.expect_value(t, err, gql.Exec_Error.None)
 testing.expect_value(t, string(resp.body), `{"data":{"item":{"id":"7"}}}`)
 gql.destroy_response(&resp, context.allocator)
 host_reset(&f.host)
 body = `{"query":"{ a: item { id } b: item { id } }"}`
 resp, err = gql.execute_json(&f.server, &principal_token, transmute([]byte)body, gql.default_limits())
 testing.expect_value(t, err, gql.Exec_Error.None)
 testing.expect_value(t, string(resp.body), `{"data":{"a":{"id":"7"},"b":{"id":"7"}}}`)
 gql.destroy_response(&resp, context.allocator)
}

@(test)
single_policy_invalid_operation_no_dispatch :: proc(t: ^testing.T) {
 f: Fixture
 if !fixture_init(t, &f) {return}
 defer host_destroy(&f.host)
 cases := [?]struct {body: string, code: gql.Error_Code, text: string} {
  {`{"query":"mutation { next missing }"}`, .Unknown_Field, "UNKNOWN_FIELD"},
  {`{"query":"mutation { exportWorkflowDefinition(input: {workflowName: \"a\", writeToSource: true}) { wroteToSource missing } }"}`, .Unknown_Field, "UNKNOWN_FIELD"},
  {`{"query":"{ item { id missing } }"}`, .Unknown_Field, "UNKNOWN_FIELD"},
  {`{"query":"mutation($n: Int) { next(by: $n) }", "variables":{"n":"invalid"}}`, .Coercion, "COERCION"},
 }
 for c in cases {
  host_reset(&f.host)
  resp, err := gql.execute_single_json(&f.server, &principal_token, transmute([]byte)c.body, gql.default_limits())
  testing.expect_value(t, err, gql.Exec_Error.None)
  testing.expect_value(t, resp.outcome, gql.Outcome.Rejected)
  testing.expect_value(t, resp.code, c.code)
  testing.expect_value(t, string(resp.body), rejected(c.text))
  testing.expect_value(t, len(f.host.calls), 0)
  testing.expect_value(t, f.host.counter, i64(0))
  gql.destroy_response(&resp, context.allocator)
 }
}

@(test)
single_authorization_and_limit_precedence :: proc(t: ^testing.T) {
 f: Fixture
 if !fixture_init(t, &f) {return}
 defer host_destroy(&f.host)
 body := `{"query":"{ next item { id } }"}`
 resp, err := gql.execute_single_json(&f.server, nil, transmute([]byte)body, gql.default_limits())
 testing.expect_value(t, err, gql.Exec_Error.None)
 testing.expect_value(t, resp.outcome, gql.Outcome.Rejected)
 testing.expect_value(t, resp.code, gql.Error_Code.Forbidden)
 testing.expect_value(t, string(resp.body), rejected("FORBIDDEN"))
 testing.expect_value(t, len(f.host.calls), 0)
 testing.expect_value(t, f.host.counter, i64(0))
 gql.destroy_response(&resp, context.allocator)
 host_reset(&f.host)
 limits := gql.default_limits()
 limits.root_fields = 1
 resp, err = gql.execute_single_json(&f.server, &principal_token, transmute([]byte)body, limits)
 testing.expect_value(t, err, gql.Exec_Error.None)
 testing.expect_value(t, resp.outcome, gql.Outcome.Rejected)
 testing.expect_value(t, resp.code, gql.Error_Code.Resource_Limit)
 testing.expect_value(t, string(resp.body), rejected("RESOURCE_LIMIT", "root_fields"))
 testing.expect_value(t, len(f.host.calls), 0)
 testing.expect_value(t, f.host.counter, i64(0))
 gql.destroy_response(&resp, context.allocator)
 host_reset(&f.host)
 limits = gql.default_limits()
 limits.aliases = 1
 body = `{"query":"{ a: next b: item { id } }"}`
 resp, err = gql.execute_single_json(&f.server, &principal_token, transmute([]byte)body, limits)
 testing.expect_value(t, err, gql.Exec_Error.None)
 testing.expect_value(t, resp.outcome, gql.Outcome.Rejected)
 testing.expect_value(t, resp.code, gql.Error_Code.Resource_Limit)
 testing.expect_value(t, string(resp.body), rejected("RESOURCE_LIMIT", "aliases"))
 testing.expect_value(t, len(f.host.calls), 0)
 testing.expect_value(t, f.host.counter, i64(0))
 gql.destroy_response(&resp, context.allocator)
 limits.body_bytes = 0
 resp, err = gql.execute_single_json(&f.server, &principal_token, transmute([]byte)body, limits)
 testing.expect_value(t, err, gql.Exec_Error.Invalid_Limits)
 testing.expect(t, resp.body == nil)
 testing.expect_value(t, len(f.host.calls), 0)
 testing.expect_value(t, f.host.counter, i64(0))
}

@(test)
single_allocator_denial_and_release :: proc(t: ^testing.T) {
 f: Fixture
 if !fixture_init(t, &f) {return}
 defer host_destroy(&f.host)
 track: mem.Tracking_Allocator
 mem.tracking_allocator_init(&track, context.allocator)
 track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
 defer mem.tracking_allocator_destroy(&track)
 body := `{"query":"mutation { next next }"}`
 failures := 0
 completed := false
 for n in 0 ..< 5000 {
  fa := Fail_Alloc{backing = mem.tracking_allocator(&track), left = n}
  a := mem.Allocator{procedure = fail_alloc_proc, data = &fa}
  resp, err := gql.execute_single_json(&f.server, &principal_token, transmute([]byte)body, gql.default_limits(), a)
  testing.expect_value(t, fa.failed, err != .None)
  if err == .None {
   testing.expect_value(t, len(track.allocation_map), 1)
   _, live := track.allocation_map[raw_data(resp.body)]
   testing.expect(t, live)
   testing.expect_value(t, resp.outcome, gql.Outcome.Rejected)
   testing.expect_value(t, resp.code, gql.Error_Code.Validation)
   testing.expect_value(t, string(resp.body), rejected("VALIDATION"))
   gql.destroy_response(&resp, a)
  } else {
   failures += 1
   testing.expect_value(t, err, gql.Exec_Error.Out_Of_Memory)
   testing.expect(t, resp.body == nil)
  }
  testing.expect_value(t, len(f.host.calls), 0)
  testing.expect_value(t, f.host.counter, i64(0))
  testing.expect_value(t, len(track.allocation_map), 0)
  testing.expect_value(t, len(track.bad_free_array), 0)
  host_reset(&f.host)
  if !fa.failed {completed = true; break}
 }
 testing.expect(t, completed)
 testing.expect(t, failures > 0)
 body = `{"query":"mutation { next }"}`
 a := mem.tracking_allocator(&track)
 resp, err := gql.execute_single_json(&f.server, &principal_token, transmute([]byte)body, gql.default_limits(), a)
 testing.expect_value(t, err, gql.Exec_Error.None)
 testing.expect_value(t, resp.outcome, gql.Outcome.Data)
 testing.expect_value(t, string(resp.body), `{"data":{"next":1}}`)
 _, owned := track.allocation_map[raw_data(resp.body)]
 testing.expect(t, owned)
 gql.destroy_response(&resp, a)
 testing.expect_value(t, len(track.allocation_map), 0)
 testing.expect_value(t, len(track.bad_free_array), 0)
}

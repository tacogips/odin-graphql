package tests

import gql ".."
import "../transport"
import "core:net"
import "core:testing"
import "core:time"
import "core:mem"

// Strings in these values are borrowed from the trace and expire with it.
Dispatch_Expected :: struct {
 phase: string,
 status, calls, auth_calls: int,
 order: []string,
}

// Callback observations are collected independently of the expected trace row.
Dispatch_Observation :: struct {
 auth_calls, calls: int,
 order: [2]string,
 order_len: int,
 principal_matches, body_matches, limits_match: bool,
 status: int,
 serve_error: transport.Serve_Error,
 response: string,
}
Dispatch_Identity_Context :: struct {
 observation: ^Dispatch_Observation,
 allow: bool,
}
Dispatch_Executor_Context :: struct {
 observation: ^Dispatch_Observation,
 expected_body: string,
 expected_limits: gql.Limits,
 fail: bool,
}

dispatch_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
 id := cast(^Dispatch_Identity_Context)ctx
 o := id.observation
 o.auth_calls += 1
 if o.order_len < len(o.order) {o.order[o.order_len] = "identity"; o.order_len += 1}
 return &principal_token, id.allow
}

dispatch_execute :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
 executor := cast(^Dispatch_Executor_Context)ctx
 o := executor.observation
 o.calls += 1
 if o.order_len < len(o.order) {o.order[o.order_len] = "execute"; o.order_len += 1}
 o.principal_matches = principal == &principal_token
 o.body_matches = string(body) == executor.expected_body
 o.limits_match = limits == executor.expected_limits
 if executor.fail {return {}, .Out_Of_Memory}
 bytes, err := make([]byte, len(`{"data":{}}`), allocator)
 if err != nil {return {}, .Out_Of_Memory}
 payload: string = `{"data":{}}`
 copy(bytes, transmute([]byte)payload)
 return {body = bytes}, .None
}

// Runs a complete request against the production listener. The returned response
// is allocated with the caller's allocator and must be deleted by the caller.
observe_dispatch_request :: proc(t: ^testing.T, request, body: string, allow, fail: bool, limits: gql.Limits, allocator: mem.Allocator) -> (o: Dispatch_Observation) {
 r: Rig
 if !rig_open(t, &r) {return}
 defer rig_close(&r)
 client, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.port})
 testing.expect(t, err == nil)
 if err != nil {return}
 defer net.close(client)
 net.set_option(client, .Receive_Timeout, 5 * time.Second)
 net.set_option(client, .Send_Timeout, 5 * time.Second)
 _, send_err := net.send_tcp(client, transmute([]byte)request)
 testing.expect(t, send_err == nil)
 if send_err != nil {return}
 identity := Dispatch_Identity_Context{observation = &o, allow = allow}
 executor := Dispatch_Executor_Context{observation = &o, expected_body = body, expected_limits = limits, fail = fail}
 o.status, o.serve_error = transport.serve_one_with_executor(r.listener, dispatch_execute, &executor, dispatch_identify, &identity, limits, allocator)
 reply := make([dynamic]byte, allocator)
 chunk: [2048]byte
 for {
  n, recv_err := net.recv_tcp(client, chunk[:])
  if recv_err != nil || n <= 0 {break}
  append(&reply, ..chunk[:n])
 }
 o.response = string(reply[:])
 return
}

// Compare a completed loopback request with a terminal trace observation.
// The row number is included so a corrupted trace identifies the failing state.
compare_dispatch_terminal :: proc(t: ^testing.T, row_index: int, expected: Dispatch_Expected, actual: Dispatch_Observation) {
 testing.expectf(t, expected.phase == "terminal", "row %d: expected terminal phase, got %s", row_index, expected.phase)
 testing.expectf(t, actual.calls == expected.calls, "row %d: dispatch count mismatch: expected %d, actual %d", row_index, expected.calls, actual.calls)
 testing.expectf(t, actual.auth_calls == expected.auth_calls, "row %d: identity count mismatch: expected %d, actual %d", row_index, expected.auth_calls, actual.auth_calls)
 testing.expectf(t, actual.status == expected.status, "row %d: terminal status mismatch: expected %d, actual %d", row_index, expected.status, actual.status)
 testing.expectf(t, actual.order_len == len(expected.order), "row %d: callback order length mismatch: expected %d, actual %d", row_index, len(expected.order), actual.order_len)
 for i in 0 ..< min(actual.order_len, len(expected.order)) {
  testing.expectf(t, actual.order[i] == expected.order[i], "row %d: callback order mismatch at %d: expected %s, actual %s", row_index, i, expected.order[i], actual.order[i])
 }
}

@(test)
test_dispatch_terminal_observation :: proc(t: ^testing.T) {
 body := `{"query":"{ next }"}`
 actual := observe_dispatch_request(t, post(body), body, true, false, gql.default_limits(), context.allocator)
 defer delete(actual.response)
 expected := Dispatch_Expected{phase = "terminal", status = 200, calls = 1, auth_calls = 1, order = []string{"identity", "execute"}}
 compare_dispatch_terminal(t, 0, expected, actual)
 testing.expect(t, actual.principal_matches && actual.body_matches && actual.limits_match)
}

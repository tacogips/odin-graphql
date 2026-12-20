package main

import gql "../.."
import "../../transport"
import "core:net"
import "core:time"
import "core:strconv"
import "core:mem"
import "core:os"
import "core:fmt"
import q "../../../vendor/raven/quint-odin"

Action :: struct { op, input: string }
Expected :: struct { phase: string, status, calls, auth_calls: int, order: []string }
State :: struct {
 phase: string,
 status: int,
 observation: Live_Observation,
}

FIELDS :: []string{"phase", "status", "calls", "auth_calls", "order", "op", "input"}

decode_action :: proc(row: q.Record, allocator: mem.Allocator) -> (action: Action, err: q.Decode_Error) {
 q.require_exact_fields(row, FIELDS) or_return
 action.op = q.expect_string(q.field_value(row, "op")) or_return
 action.input = q.expect_string(q.field_value(row, "input")) or_return
 valid := false
 switch action.op {
 case "init", "dispatch", "stutter": valid = action.input == "none"
 case "preflight": valid = action.input == "ok" || action.input == "bad" || action.input == "large"
 case "identity": valid = action.input == "allow" || action.input == "deny"
 case "body": valid = action.input == "complete" || action.input == "missing" || action.input == "truncated"
 case "finish": valid = action.input == "success" || action.input == "rejection" || action.input == "error"
 }
 if !valid { return {}, q.Decode_Fault{.Type_Mismatch, "invalid dispatch action or input", 0} }
 return action, nil
}

decode_expected :: proc(row: q.Record, allocator: mem.Allocator) -> (expected: Expected, err: q.Decode_Error) {
 expected.phase = q.expect_string(q.field_value(row, "phase")) or_return
 switch expected.phase {
 case "preflight", "identity", "body", "admitted", "executing", "terminal":
 case: return {}, q.Decode_Fault{.Type_Mismatch, "invalid phase", 0}
 }
 expected.status = q.expect_int(q.field_value(row, "status"), int) or_return
 expected.calls = q.expect_int(q.field_value(row, "calls"), int) or_return
 expected.auth_calls = q.expect_int(q.field_value(row, "auth_calls"), int) or_return
 if expected.status < 0 || expected.calls < 0 || expected.auth_calls < 0 {
  return {}, q.Decode_Fault{.Type_Mismatch, "negative observation", 0}
 }
 items := q.expect_list(q.field_value(row, "order")) or_return
 expected.order = make([]string, len(items), allocator)
 defer if err != nil { delete(expected.order, allocator) }
 for item, i in items {
  name, e := q.expect_string(item)
  if e != nil { return {}, q.in_index(e, i) }
  if name != "identity" && name != "execute" { return {}, q.Decode_Fault{.Type_Mismatch, "invalid order entry", 0} }
  expected.order[i] = name
 }
 return expected, nil
}

recording: Live_Observation
record_trace: q.Trace
record_actions: []Action
record_index: int

replay_dispatch :: proc(state: ^State, action: Action) -> bool {
 if record_index >= len(record_actions) { fmt.eprintln("missing recorded action"); return false }
 recorded := record_actions[record_index]
 if action.op != recorded.op || action.input != recorded.input { fmt.eprintf("recorded action mismatch: %v vs %v\n", action, recorded); return false }
 phase := state.phase
 switch action.op {
 case "init": if phase != "" { return false }; phase = "preflight"
 case "preflight":
  if phase != "preflight" { return false }
  phase = "identity" if action.input == "ok" else "terminal"
 case "identity":
  if phase != "identity" { return false }
  phase = "body" if action.input == "allow" else "terminal"
 case "body":
  if phase != "body" { return false }
  phase = "admitted" if action.input == "complete" else "terminal"
 case "dispatch": if phase != "admitted" { return false }; phase = "executing"
 case "finish": if phase != "executing" { return false }; phase = "terminal"
 case "stutter": if phase != "terminal" { return false }
 case: return false
 }
 snapshot: Phase_Snapshot
 switch phase {
 case "preflight": snapshot = recording.preflight
 case "identity": snapshot = recording.identity
 case "body": snapshot = recording.body
 case "admitted": snapshot = recording.admitted
 case "executing": snapshot = recording.executing
 case "terminal": snapshot = recording.terminal
 }
 if !snapshot.seen { fmt.eprintf("missing live snapshot for phase %s\n", phase); return false }
 if phase == "terminal" && action.op != "stutter" {
  valid_status := false
  switch action.op {
  case "preflight": valid_status = (action.input == "bad" && snapshot.status == 400) || (action.input == "large" && snapshot.status == 413)
  case "identity": valid_status = action.input == "deny" && snapshot.status == 401
  case "body": valid_status = action.input != "complete" && snapshot.status == 400
  case "finish": valid_status = (action.input == "success" && snapshot.status == 200) || (action.input == "rejection" && snapshot.status == 400) || (action.input == "error" && snapshot.status == 500)
  }
  if !valid_status { return false }
 }
 record_index += 1
 state.phase = phase
 state.status = snapshot.status
 state.observation.calls = snapshot.calls
 state.observation.auth_calls = snapshot.auth_calls
 state.observation.order = snapshot.order
 state.observation.order_len = snapshot.order_len
 return true
}

prepare_request :: proc(path: string) -> bool {
 derr, oerr := q.read_trace(&record_trace, path, context.allocator)
 if derr != nil || oerr != nil { return false }
 record_actions = make([]Action, len(record_trace.states))
 record_index = 0
 preflight, identity, body, finish := "ok", "allow", "complete", "success"
 for value, i in record_trace.states {
  row, ok := value.(q.Record)
  if !ok { return false }
  action, err := decode_action(row, context.allocator)
  if err != nil { return false }
  record_actions[i] = action
  switch action.op {
  case "preflight": preflight = action.input
  case "identity": identity = action.input
  case "body": body = action.input
  case "finish": finish = action.input
  }
 }
 recording = {}
 recording.allow = identity == "allow"
 recording.rejection = finish == "rejection"
 recording.fail = finish == "error"
 request := "POST /graphql HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}"
 if body == "missing" { request = "POST /graphql HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: 0\r\n\r\n" }
 if body == "truncated" { request = "POST /graphql HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{" }
 if preflight == "bad" { request = "POST /graphql HTTP/1.1\r\nHost: localhost\r\nContent-Length: nope\r\n\r\n" }
 if preflight == "large" { request = "POST /graphql HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: 999999999\r\n\r\n" }
 probe_zero_body = body == "missing"
 probe_truncated = body == "truncated"
 _, ok := observe_live_request(request, &recording)
 return ok
}
apply_init :: proc(state: ^State, action: Action) -> bool {
 if action.op != "init" { return false }
 return replay_dispatch(state, action)
}
apply_step :: proc(state: ^State, action: Action) -> bool {
 if action.op == "init" { return false }
 return replay_dispatch(state, action)
}
compare :: proc(state: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
 ok := q.check_field(diffs, "phase", expected.phase, state.phase)
 if !q.check_field(diffs, "status", expected.status, state.status) { ok = false }
 if !q.check_field(diffs, "DISPATCH_COUNT_MISMATCH", expected.calls, state.observation.calls) { ok = false }
 if !q.check_field(diffs, "auth_calls", expected.auth_calls, state.observation.auth_calls) { ok = false }
 if !q.check_list(diffs, "order", expected.order, state.observation.order[:state.observation.order_len]) { ok = false }
 return ok
}
action_name :: proc(action: Action) -> string { return action.op }
main :: proc() {
 if len(os.args) != 2 { os.exit(1) }
 if !prepare_request(os.args[1]) {
  delete(record_actions)
  q.destroy_trace(&record_trace)
  os.exit(1)
 }
 driver := q.Driver(State, Expected, Action){name = "http-dispatch", decode_action = decode_action, decode_expected = decode_expected, apply_init = apply_init, apply_step = apply_step, compare = compare, action_name = action_name}
 result := q.run_cli(driver)
 delete(record_actions)
 q.destroy_trace(&record_trace)
 os.exit(result)
}

// Callback counts are recorded at entry to the actual transport callbacks.
Phase_Snapshot :: struct {
 seen: bool,
 status, calls, auth_calls: int,
 order: [2]string,
 order_len: int,
}

Live_Observation :: struct {
 preflight, identity, body, admitted, executing, terminal: Phase_Snapshot,
 auth_calls, calls: int,
 order: [2]string,
 order_len: int,
 allow, fail, rejection: bool,
}

capture_snapshot :: proc(observation: ^Live_Observation, snapshot: ^Phase_Snapshot, status: int = 0) {
 snapshot^ = {seen = true, status = status, calls = observation.calls,
              auth_calls = observation.auth_calls, order = observation.order,
              order_len = observation.order_len}
}

live_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
 observation := cast(^Live_Observation)ctx
 capture_snapshot(observation, &observation.identity)
 observation.auth_calls += 1
 if observation.order_len < len(observation.order) {
  observation.order[observation.order_len] = "identity"
  observation.order_len += 1
 }
 if observation.allow && probe_zero_body { capture_snapshot(observation, &observation.body) }
 return ctx, observation.allow
}

live_execute :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
 observation := cast(^Live_Observation)ctx
 capture_snapshot(observation, &observation.admitted)
 observation.calls += 1
 if len(body) != 2 || body[0] != '{' || body[1] != '}' {
  probe_failed = true
  return {}, .Out_Of_Memory
 }
 if observation.order_len < len(observation.order) {
  observation.order[observation.order_len] = "execute"
  observation.order_len += 1
 }
 capture_snapshot(observation, &observation.executing)
 if observation.fail { return {}, .Out_Of_Memory }
 payload := `{"data":{}}`
 bytes, err := make([]byte, len(payload), allocator)
 if err != nil { return {}, .Out_Of_Memory }
 copy(bytes, transmute([]byte)payload)
 if observation.rejection {
  return {body = bytes, outcome = .Rejected, code = .Bad_Request}, .None
 }
 return {body = bytes}, .None
}

// The observer runs synchronously at receive boundaries on the accepted socket.
probe_client: net.TCP_Socket
probe_observation: ^Live_Observation
probe_remainder: string
probe_zero_body, probe_truncated, probe_failed, probe_header_released, probe_body_released, probe_eof_sent: bool

send_fragment :: proc(fragment: string) -> bool {
 remaining := transmute([]byte)fragment
 for len(remaining) > 0 {
  n, err := net.send_tcp(probe_client, remaining)
  if err != nil || n <= 0 { return false }
  remaining = remaining[n:]
 }
 return true
}

when transport.RECV_OBSERVER_ENABLED {
 receive_boundary :: proc(boundary: transport.Recv_Boundary, got, want: int) {
  switch boundary {
  case .Header:
   if probe_header_released { return }
   capture_snapshot(probe_observation, &probe_observation.preflight)
   probe_header_released = true
   if !send_fragment(probe_remainder) { probe_failed = true; _ = net.shutdown(probe_client, .Send) }
  case .Body:
   if want != 2 || got > 1 { probe_failed = true; _ = net.shutdown(probe_client, .Send); return }
   if got == 1 && !probe_body_released {
    capture_snapshot(probe_observation, &probe_observation.body)
    if probe_observation.calls != 0 { probe_failed = true }
    probe_body_released = true
    if probe_truncated {
     if net.shutdown(probe_client, .Send) != nil { probe_failed = true } else { probe_eof_sent = true }
    } else if !send_fragment("}") {
     probe_failed = true
     _ = net.shutdown(probe_client, .Send)
    }
   }
  }
 }
}

observe_live_request :: proc(request: string, observation: ^Live_Observation) -> (int, bool) {
 when !transport.RECV_OBSERVER_ENABLED { return 0, false }
 listener, port, err := transport.listen(0)
 if err != nil { return 0, false }
 defer transport.close_listener(listener)
 client, dial_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
 if dial_err != nil { return 0, false }
 defer net.close(client)
 net.set_option(client, .Receive_Timeout, 5 * time.Second)
 net.set_option(client, .Send_Timeout, 5 * time.Second)
 // Split inside the terminator so a real accepted connection must read again.
 split := -1
 for i in 0..<len(request)-3 {
  if request[i:i+4] == "\r\n\r\n" { split = i; break }
 }
 if split <= 0 { return 0, false }
 probe_client = client
 probe_observation = observation
 probe_remainder = request[split:]
 if len(probe_remainder) > 4 { probe_remainder = probe_remainder[:5] }
 probe_failed = false
 probe_header_released = false
 probe_body_released = false
 probe_eof_sent = false
 when transport.RECV_OBSERVER_ENABLED {
  transport.recv_observer = receive_boundary
  defer transport.recv_observer = nil
 }
 if !send_fragment(request[:split]) { return 0, false }
 served_status, serve_err := transport.serve_one_with_executor(listener, live_execute, observation, live_identify, observation, gql.default_limits())
 if probe_failed || !probe_header_released || (observation.allow && observation.auth_calls > 0 && !probe_zero_body && !probe_body_released) { return 0, false }
 if probe_truncated && observation.allow && observation.auth_calls > 0 && (!probe_eof_sent || served_status != 400 || observation.calls != 0) { return 0, false }
 if serve_err != .None && serve_err != .Out_Of_Memory { return 0, false }
 reply: [1024]byte
 received := 0
 for received < 12 {
  n, recv_err := net.recv_tcp(client, reply[received:])
  if recv_err != nil || n <= 0 { return 0, false }
  received += n
 }
 status, ok := strconv.parse_int(string(reply[9:12]), 10)
 if !ok || int(status) != served_status { return 0, false }
 capture_snapshot(observation, &observation.terminal, int(status))
 return int(status), true
}

package main

import gql "../.."
import "../../transport"
import "core:net"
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

// Probe request framing shared by every synthetic loopback request.
REQUEST_PREFIX :: "POST /graphql HTTP/1.1\r\nHost: localhost\r\n"
REQUEST_JSON_TYPE :: "Content-Type: application/json\r\n"
REQUEST_COMPLETE :: REQUEST_PREFIX + REQUEST_JSON_TYPE + "Content-Length: 2\r\n\r\n{}"
REQUEST_EMPTY_BODY :: REQUEST_PREFIX + REQUEST_JSON_TYPE + "Content-Length: 0\r\n\r\n"
REQUEST_TRUNCATED_BODY :: REQUEST_PREFIX + REQUEST_JSON_TYPE + "Content-Length: 2\r\n\r\n{"
REQUEST_BAD_LENGTH :: REQUEST_PREFIX + "Content-Length: nope\r\n\r\n"
REQUEST_OVERSIZED :: REQUEST_PREFIX + REQUEST_JSON_TYPE + "Content-Length: 999999999\r\n\r\n"

PROBE_BODY_LEN :: 2 // the "{}" payload
PROBE_BODY_FIRST_BYTES :: 1 // bytes delivered before the observer releases the rest
PROBE_BODY_TAIL :: "}"
PROBE_HEADER_TAIL_LEN :: 5 // "\r\n\r\n" plus the first body byte, split across writes
STATUS_LINE_PREFIX_LEN :: 12 // "HTTP/1.1 NNN"
STATUS_CODE_OFFSET :: 9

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
  if !terminal_status_matches(action, snapshot.status) { return false }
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

// Terminal HTTP status each terminating action must observe.
terminal_status_matches :: proc(action: Action, status: int) -> bool {
 switch action.op {
 case "preflight":
  bad := action.input == "bad" && status == 400
  large := action.input == "large" && status == 413
  return bad || large
 case "identity": return action.input == "deny" && status == 401
 case "body": return action.input != "complete" && status == 400
 case "finish":
  success := action.input == "success" && status == 200
  rejection := action.input == "rejection" && status == 400
  failure := action.input == "error" && status == 500
  return success || rejection || failure
 }
 return false
}

prepare_request :: proc(path: string) -> bool {
 derr, oerr := q.read_trace(&record_trace, path, context.allocator)
 if derr != nil || oerr != nil { return false }
 actions, alloc_err := make([]Action, len(record_trace.states))
 if alloc_err != nil { return false }
 record_actions = actions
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
 request := REQUEST_COMPLETE
 if body == "missing" { request = REQUEST_EMPTY_BODY }
 if body == "truncated" { request = REQUEST_TRUNCATED_BODY }
 if preflight == "bad" { request = REQUEST_BAD_LENGTH }
 if preflight == "large" { request = REQUEST_OVERSIZED }
 _, ok := observe_live_request(request, &recording, body == "missing", body == "truncated")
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

// Serves one live request for the trace, then replays the trace against it.
// lifetime: record_trace owns every string of record_actions; both end here.
replay_trace :: proc(path: string) -> bool {
 defer {
  delete(record_actions)
  record_actions = nil
  q.destroy_trace(&record_trace)
  record_trace = {}
 }
 if !prepare_request(path) { fmt.eprintfln("cannot observe a live request for %s", path); return false }
 driver := q.Driver(State, Expected, Action){name = "http-dispatch", decode_action = decode_action, decode_expected = decode_expected, apply_init = apply_init, apply_step = apply_step, compare = compare, action_name = action_name}
 return q.run_suite(q.Suite(State, Expected, Action){driver = driver, traces = {path}}, os.args[0]).failed == 0
}

// Usage: http_dispatch TRACE...   exit 0 all pass, 1 a trace failed, 2 usage, 3 memory error.
main :: proc() {
 os.exit(run_traces())
}

run_traces :: proc() -> int {
 if len(os.args) < 2 { fmt.eprintln("usage: http_dispatch TRACE..."); return 2 }
 track: mem.Tracking_Allocator
 backing := context.allocator
 mem.tracking_allocator_init(&track, backing)
 // lifetime: run_traces owns track until all replay data is released.
 context.allocator = mem.tracking_allocator(&track)
 defer {
  context.allocator = backing
  mem.tracking_allocator_destroy(&track)
 }
 passed := 0
 for path in os.args[1:] {
  if !replay_trace(path) { break }
  passed += 1
 }
 if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 {
  fmt.eprintfln("memory error: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
  for _, entry in track.allocation_map { fmt.eprintfln("  leak %d bytes at %v", entry.size, entry.location) }
  return 3
 }
 if passed != len(os.args) - 1 { return 1 }
 fmt.printfln("Replayed %d traces (http-dispatch) leaks=0 bad_frees=0", passed)
 return 0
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
 if observation.allow && probe.zero_body { capture_snapshot(observation, &observation.body) }
 return ctx, observation.allow
}

live_execute :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
 observation := cast(^Live_Observation)ctx
 capture_snapshot(observation, &observation.admitted)
 observation.calls += 1
 if string(body) != "{}" {
  probe.failed = true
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
Probe_State :: struct {
 client: net.TCP_Socket,
 observation: ^Live_Observation,
 remainder: string,
 zero_body, truncated, failed, header_released, body_released, eof_sent: bool,
}
probe: Probe_State

send_fragment :: proc(fragment: string) -> bool {
 remaining := transmute([]byte)fragment
 for len(remaining) > 0 {
  n, err := net.send_tcp(probe.client, remaining)
  if err != nil || n <= 0 { return false }
  remaining = remaining[n:]
 }
 return true
}

when transport.RECV_OBSERVER_ENABLED {
 receive_boundary :: proc(boundary: transport.Recv_Boundary, got, want: int) {
  switch boundary {
  case .Header:
   if probe.header_released { return }
   capture_snapshot(probe.observation, &probe.observation.preflight)
   probe.header_released = true
   if !send_fragment(probe.remainder) { probe.failed = true; _ = net.shutdown(probe.client, .Send) }
  case .Body:
   if want != PROBE_BODY_LEN || got > PROBE_BODY_FIRST_BYTES { probe.failed = true; _ = net.shutdown(probe.client, .Send); return }
   if got == PROBE_BODY_FIRST_BYTES && !probe.body_released {
    capture_snapshot(probe.observation, &probe.observation.body)
    if probe.observation.calls != 0 { probe.failed = true }
    probe.body_released = true
    if probe.truncated {
     if net.shutdown(probe.client, .Send) != nil { probe.failed = true } else { probe.eof_sent = true }
    } else if !send_fragment(PROBE_BODY_TAIL) {
     probe.failed = true
     _ = net.shutdown(probe.client, .Send)
    }
   }
  }
 }
}

observe_live_request :: proc(request: string, observation: ^Live_Observation, zero_body, truncated: bool) -> (int, bool) {
 when !transport.RECV_OBSERVER_ENABLED { return 0, false }
 listener, port, err := transport.listen(0)
 if err != nil { return 0, false }
 defer transport.close_listener(listener)
 client, dial_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
 if dial_err != nil { return 0, false }
 defer net.close(client)
 net.set_option(client, .Receive_Timeout, transport.IO_TIMEOUT)
 net.set_option(client, .Send_Timeout, transport.IO_TIMEOUT)
 // Split inside the terminator so a real accepted connection must read again.
 split := -1
 for i in 0..<len(request)-3 {
  if request[i:i+4] == "\r\n\r\n" { split = i; break }
 }
 if split <= 0 { return 0, false }
 remainder := request[split:]
 if len(remainder) > len("\r\n\r\n") { remainder = remainder[:PROBE_HEADER_TAIL_LEN] }
 // lifetime: the caller owns observation and request through this synchronous probe.
 probe = Probe_State{client = client, observation = observation, remainder = remainder, zero_body = zero_body, truncated = truncated}
 defer probe = {}
 when transport.RECV_OBSERVER_ENABLED {
  transport.recv_observer = receive_boundary
  defer transport.recv_observer = nil
 }
 if !send_fragment(request[:split]) { return 0, false }
 served_status, serve_err := transport.serve_one_with_executor(listener, live_execute, observation, live_identify, observation, gql.default_limits())
 identity_admitted := observation.allow && observation.auth_calls > 0
 body_expected := identity_admitted && !probe.zero_body
 if probe.failed || !probe.header_released { return 0, false }
 if body_expected && !probe.body_released { return 0, false }
 if probe.truncated && identity_admitted {
  truncation_observed := probe.eof_sent && served_status == 400 && observation.calls == 0
  if !truncation_observed { return 0, false }
 }
 if serve_err != .None && serve_err != .Out_Of_Memory { return 0, false }
 reply: [1024]byte
 received := 0
 for received < STATUS_LINE_PREFIX_LEN {
  n, recv_err := net.recv_tcp(client, reply[received:])
  if recv_err != nil || n <= 0 { return 0, false }
  received += n
 }
 status, ok := strconv.parse_int(string(reply[STATUS_CODE_OFFSET:STATUS_LINE_PREFIX_LEN]), 10)
 if !ok || int(status) != served_status { return 0, false }
 capture_snapshot(observation, &observation.terminal, int(status))
 return int(status), true
}

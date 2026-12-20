package tests

import gql ".."
import "../transport"
import "core:mem"
import "core:net"
import "core:strings"
import "core:testing"

Executor_Observation :: struct {
 calls: int,
 principal: rawptr,
 body_matches: bool,
 limits: gql.Limits,
 allocator: mem.Allocator,
}

owned_response_executor :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
 calls := cast(^int)ctx
 calls^ += 1
 size := limits.response_bytes + 1
 if calls^ == 3 {size = 2}
 bytes, err := make([]byte, size, allocator)
 if err != nil {return {}, .Out_Of_Memory}
 if calls^ == 1 {return {body = bytes}, .Out_Of_Memory}
 return {body = bytes}, .None
}

@(test)
transport_executor_owned_response_cleanup :: proc(t: ^testing.T) {
 r: Rig
 if !rig_open(t, &r) {return}
 defer rig_close(&r)
 track: mem.Tracking_Allocator
 mem.tracking_allocator_init(&track, context.allocator)
 defer mem.tracking_allocator_destroy(&track)
 allocator := mem.tracking_allocator(&track)
 calls := 0
 for i in 0..<3 {
  client, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.port})
  testing.expect(t, err == nil)
  if err != nil {return}
  net.send_tcp(client, transmute([]byte)post("abc"))
  status, serve_err := transport.serve_one_with_executor(r.listener, owned_response_executor, &calls, identify, &r.identity, gql.default_limits(), allocator)
  testing.expect_value(t, status, 200 if i == 2 else 500)
  if i == 2 {testing.expect_value(t, serve_err, transport.Serve_Error.None)}
  if i == 0 {testing.expect_value(t, serve_err, transport.Serve_Error.Out_Of_Memory)}
  if i == 1 {testing.expect_value(t, serve_err, transport.Serve_Error.None)}
  testing.expect_value(t, calls, i + 1)
  testing.expect_value(t, len(track.allocation_map), 0)
  if i == 1 {
   reply := make([dynamic]byte, context.temp_allocator)
   chunk: [2048]byte
   for {
    n, recv_err := net.recv_tcp(client, chunk[:])
    if recv_err != nil || n <= 0 {break}
    append(&reply, ..chunk[:n])
   }
   head, body := split_reply(t, string(reply[:]))
   testing.expect(t, strings.has_prefix(head, "HTTP/1.1 500 Internal Server Error\r\n"))
   testing.expect_value(t, body, `{"errors":[{"message":"Internal error","extensions":{"code":"INTERNAL"}}]}`)
   testing.expect(t, len(body) <= gql.default_limits().response_bytes)
  }
  net.close(client)
 }
}

observe_executor :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
 o := cast(^Executor_Observation)ctx
 o.calls += 1
 o.principal = principal
 o.body_matches = string(body) == "abc"
 o.limits = limits
 o.allocator = allocator
 return {}, .Out_Of_Memory
}

@(test)
transport_executor_admission_and_terminal_error :: proc(t: ^testing.T) {
 r: Rig
 if !rig_open(t, &r) {return}
 defer rig_close(&r)
 limits := gql.default_limits()
 limits.body_bytes = 777
 limits.tokens = 123
 limits.response_bytes = 512
 track: mem.Tracking_Allocator
 mem.tracking_allocator_init(&track, context.allocator)
 defer mem.tracking_allocator_destroy(&track)
 allocator := mem.tracking_allocator(&track)
 o: Executor_Observation
 _, err := transport.serve_one_with_executor(r.listener, nil, &o, identify, &r.identity, limits)
 testing.expect_value(t, err, transport.Serve_Error.Invalid_Config)
 _, err = transport.serve_one_with_executor(r.listener, observe_executor, &o, nil, nil, limits)
 testing.expect_value(t, err, transport.Serve_Error.Invalid_Config)
 invalid := limits
 invalid.body_bytes = 0
 _, err = transport.serve_one_with_executor(r.listener, observe_executor, &o, identify, &r.identity, invalid)
 testing.expect_value(t, err, transport.Serve_Error.Invalid_Limits)
 for i in 0..<6 {
  client, e := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.port})
  testing.expect(t, e == nil)
  if e != nil {return}
  body := "abc"
  if i == 1 {body = ""}
  r.identity.allow = i != 0
  request := post(body)
  if i == 0 {request = "POST /graphql HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: 3\r\n\r\n"}
  if i == 2 {request = "POST /graphql HTTP/1.1\r\nHost: x\r\nContent-Length: +3\r\n\r\nabc"}
  if i == 3 {request = "POST /graphql HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: 778\r\n\r\n"}
  if i == 4 {request = "POST /graphql HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 3\r\n\r\nabc"}
  // Bytes beyond Content-Length must never reach the executor or trigger it again.
  if i == 5 {request = "POST /graphql HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: 3\r\n\r\nabcsurplus"}
  net.send_tcp(client, transmute([]byte)request)
  status, serr := transport.serve_one_with_executor(r.listener, observe_executor, &o, identify, &r.identity, limits, allocator)
  if i == 0 {testing.expect_value(t, status, 401)}
  if i == 1 {testing.expect_value(t, status, 400)}
  if i == 2 {testing.expect_value(t, status, 400)}
  if i == 3 {testing.expect_value(t, status, 413)}
  if i == 4 {testing.expect_value(t, status, 400)}
  if i == 5 {
   testing.expect_value(t, status, 500)
   testing.expect_value(t, serr, transport.Serve_Error.Out_Of_Memory)
   testing.expect(t, o.principal == &principal_token)
   testing.expect(t, o.body_matches)
   testing.expect(t, o.limits == limits)
   testing.expect(t, o.allocator == allocator)
  }
  testing.expect_value(t, o.calls, 1 if i == 5 else 0)
  net.close(client)
 }
}

Strict_Executor_Context :: struct {
 server: ^gql.Server,
 calls: int,
}

strict_transport_executor :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
 s := cast(^Strict_Executor_Context)ctx
 s.calls += 1
 return gql.execute_single_json(s.server, principal, body, limits, allocator)
}

@(test)
transport_strict_mutations :: proc(t: ^testing.T) {
 f: Fixture
 if !fixture_init(t, &f) {return}
 defer host_destroy(&f.host)
 r: Rig
 if !rig_open(t, &r) {return}
 defer rig_close(&r)
 s := Strict_Executor_Context{server = &f.server}
 cases := [?]struct {body: string, status: int, effects: i64} {
  {`{"query":"mutation { next: next }"}`, 200, 0},
  {`{"query":"mutation { next }"}`, 200, 1},
 }
 for c, i in cases {
  client, e := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.port})
  testing.expect(t, e == nil)
  if e != nil {return}
  net.send_tcp(client, transmute([]byte)post(c.body))
  status, err := transport.serve_one_with_executor(r.listener, strict_transport_executor, &s, identify, &r.identity, gql.default_limits())
  testing.expect_value(t, err, transport.Serve_Error.None)
  testing.expect_value(t, status, c.status)
  testing.expect_value(t, s.calls, i + 1)
  testing.expect_value(t, f.host.counter, c.effects)
  testing.expect_value(t, len(f.host.calls), int(c.effects))
  reply := make([dynamic]byte, context.temp_allocator)
  chunk: [2048]byte
  for {
   n, recv_err := net.recv_tcp(client, chunk[:])
   if recv_err != nil || n <= 0 {break}
   append(&reply, ..chunk[:n])
  }
  _, response_body := split_reply(t, string(reply[:]))
  if i == 0 {testing.expect(t, strings.contains(response_body, `"errors"`))}
  if i == 1 {testing.expect(t, strings.contains(response_body, `"data"`))}
  net.close(client)
 }
}

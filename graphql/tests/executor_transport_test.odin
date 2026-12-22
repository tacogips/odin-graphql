package tests

import gql ".."
import "../transport"
import "core:fmt"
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

Cleanup_Case :: struct {
 name: string,
 oversized: bool, // response one byte over the limit; otherwise a 2-byte body
 exec_error: gql.Exec_Error,
 status: int,
 serve_error: transport.Serve_Error,
 check_internal_reply: bool,
}

// Typed executor context: the case under test and the executor call count.
Cleanup_Context :: struct {
 current: ^Cleanup_Case,
 calls: int,
}

cleanup_cases := [?]Cleanup_Case {
 {"executor error with owned body", true, .Out_Of_Memory, 500, .Out_Of_Memory, false},
 {"oversized owned body", true, .None, 500, .None, true},
 {"valid owned body", false, .None, 200, .None, false},
}

owned_response_executor :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
 cc := cast(^Cleanup_Context)ctx
 cc.calls += 1
 size := 2
 if cc.current.oversized {size = limits.response_bytes + 1}
 bytes, err := make([]byte, size, allocator)
 if err != nil {return {}, .Out_Of_Memory}
 return {body = bytes}, cc.current.exec_error
}

@(test)
transport_executor_owned_response_cleanup :: proc(t: ^testing.T) {
 r: Rig
 if !rig_open(t, &r) {return}
 defer rig_close(&r)
 track: mem.Tracking_Allocator
 mem.tracking_allocator_init(&track, context.allocator)
 track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
 defer mem.tracking_allocator_destroy(&track)
 allocator := mem.tracking_allocator(&track)
 cc: Cleanup_Context
 for &c in cleanup_cases {
  cc = {current = &c}
  client, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.port})
  testing.expect(t, err == nil)
  if err != nil {return}
  net.send_tcp(client, transmute([]byte)post("abc"))
  status, serve_err := transport.serve_one_with_executor(r.listener, owned_response_executor, &cc, identify, &r.identity, gql.default_limits(), allocator)
  testing.expectf(t, status == c.status, "%s: status %d want %d", c.name, status, c.status)
  testing.expectf(t, serve_err == c.serve_error, "%s: serve error %v", c.name, serve_err)
  testing.expectf(t, cc.calls == 1, "%s: executor calls %d", c.name, cc.calls)
  testing.expectf(t, len(track.allocation_map) == 0, "%s: leaked allocations", c.name)
  testing.expectf(t, len(track.bad_free_array) == 0, "%s: bad frees", c.name)
  if c.check_internal_reply {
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
 track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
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
 Admission_Case :: struct {
  name: string,
  request: string,
  identity_allows: bool,
  status: int,
  reaches_executor: bool, // only the admitted request may call the executor
 }
 cases := [?]Admission_Case {
  {"identity refused before body", "POST /graphql HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: 3\r\n\r\n", false, 401, false},
  {"empty body", post(""), true, 400, false},
  {"signed content length", "POST /graphql HTTP/1.1\r\nHost: x\r\nContent-Length: +3\r\n\r\nabc", true, 400, false},
  {"declared body over limit", "POST /graphql HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: 778\r\n\r\n", true, 413, false},
  {"missing host", "POST /graphql HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 3\r\n\r\nabc", true, 400, false},
  // Bytes beyond Content-Length must never reach the executor or trigger it again.
  {"surplus bytes after body", "POST /graphql HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: 3\r\n\r\nabcsurplus", true, 500, true},
 }
 for c in cases {
  client, e := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.port})
  testing.expect(t, e == nil)
  if e != nil {return}
  r.identity.allow = c.identity_allows
  o = {}
  net.send_tcp(client, transmute([]byte)c.request)
  status, serr := transport.serve_one_with_executor(r.listener, observe_executor, &o, identify, &r.identity, limits, allocator)
  testing.expectf(t, status == c.status, "%s: status %d want %d", c.name, status, c.status)
  testing.expectf(t, o.calls == (1 if c.reaches_executor else 0), "%s: executor calls %d", c.name, o.calls)
  if c.reaches_executor {
   testing.expect_value(t, serr, transport.Serve_Error.Out_Of_Memory)
   testing.expect(t, o.principal == &principal_token)
   testing.expect(t, o.body_matches)
   testing.expect(t, o.limits == limits)
   testing.expect(t, o.allocator == allocator)
  } else {
   testing.expectf(t, serr == .None, "%s: serve error %v", c.name, serr)
  }
  testing.expectf(t, len(track.allocation_map) == 0, "%s: leaked allocations", c.name)
  testing.expectf(t, len(track.bad_free_array) == 0, "%s: bad frees", c.name)
  net.close(client)
 }
}

// ---------------------------------------------------------------------------
// Both public routes (serve_one and serve_one_with_executor) must give the same
// observable reply for the same request.
// ---------------------------------------------------------------------------

Route :: enum {
 Standard,
 Executor,
}

Counting_Identity :: struct {
 allow: bool,
 calls: int,
}

counting_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
 id := cast(^Counting_Identity)ctx
 id.calls += 1
 return &principal_token, id.allow
}

Delegating_Executor :: struct {
 server: ^gql.Server,
 calls: int,
}

delegating_executor :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
 d := cast(^Delegating_Executor)ctx
 d.calls += 1
 return gql.execute_json(d.server, principal, body, limits, allocator)
}

// Serves one connection through the chosen public route.
serve_route :: proc(route: Route, r: ^Rig, f: ^Fixture, exec: ^Delegating_Executor, id: ^Counting_Identity, limits: gql.Limits) -> (int, transport.Serve_Error) {
 switch route {
 case .Standard: return transport.serve_one(r.listener, &f.server, counting_identify, id, limits)
 case .Executor: return transport.serve_one_with_executor(r.listener, delegating_executor, exec, counting_identify, id, limits)
 }
 return 0, .Invalid_Config
}

@(test)
transport_routes_agree_on_requests :: proc(t: ^testing.T) {
 f: Fixture
 if !fixture_init(t, &f) {return}
 defer host_destroy(&f.host)
 r: Rig
 if !rig_open(t, &r) {return}
 defer rig_close(&r)

 query := `{"query":"{ item { id } }"}`
 full := post(query)
 mid_terminator := strings.index(full, "\r\n\r\n") + 2
 Request_Case :: struct {
  name: string,
  chunks: []string,
  identity_allows: bool,
  status: int,
  body: string,
  identity_calls: int,
  executor_calls: int, // executor-route callbacks
  resolver_calls: int, // resolver calls on either route
 }
 cases := [?]Request_Case {
  {"empty body", {post("")}, true, 400, rejected("BAD_REQUEST"), 1, 0, 0},
  {"empty body, identity refused", {post("")}, false, 401, rejected("UNAUTHENTICATED"), 1, 0, 0},
  {"refused identity never reads the body", {full[:strings.index(full, "\r\n\r\n") + 4]}, false, 401, rejected("UNAUTHENTICATED"), 1, 0, 0},
  {"split inside the header terminator", {full[:mid_terminator], full[mid_terminator:]}, true, 200, `{"data":{"item":{"id":"7"}}}`, 1, 1, 1},
  {"split body", {full[:len(full) - 10], full[len(full) - 10:]}, true, 200, `{"data":{"item":{"id":"7"}}}`, 1, 1, 1},
  {"three writes", {full[:20], full[20:21], full[21:]}, true, 200, `{"data":{"item":{"id":"7"}}}`, 1, 1, 1},
  {"malformed json", {post(`{"query":`)}, true, 400, rejected("BAD_REQUEST"), 1, 1, 0},
  {"missing content type", {"POST /graphql HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\n{}"}, true, 415, rejected("BAD_REQUEST"), 0, 0, 0},
 }
 for route in Route {
  for c in cases {
   exec := Delegating_Executor{server = &f.server}
   id := Counting_Identity{allow = c.identity_allows}
   host_reset(&f.host)
   status, reply := serve_chunks(t, route, &r, &f, &exec, &id, c.chunks)
   head, body := split_reply(t, reply)
   testing.expectf(t, status == c.status, "%v/%s: status %d want %d", route, c.name, status, c.status)
   testing.expectf(t, strings.has_prefix(head, fmt.tprintf("HTTP/1.1 %d ", c.status)), "%v/%s: head %q", route, c.name, head)
   testing.expectf(t, !strings.contains(head, "Allow:"), "%v/%s: unexpected Allow in %q", route, c.name, head)
   testing.expectf(t, body == c.body, "%v/%s: body %s", route, c.name, body)
   testing.expectf(t, id.calls == c.identity_calls, "%v/%s: identity calls %d", route, c.name, id.calls)
   // Unexpected-call guard: only a request that is admitted to execution may reach it.
   testing.expectf(t, exec.calls == (c.executor_calls if route == .Executor else 0), "%v/%s: executor calls %d", route, c.name, exec.calls)
   testing.expectf(t, len(f.host.calls) == c.resolver_calls, "%v/%s: resolver calls %d", route, c.name, len(f.host.calls))
  }
 }
}

// Dials, writes each chunk, serves one connection on `route` and reads the reply to EOF.
serve_chunks :: proc(t: ^testing.T, route: Route, r: ^Rig, f: ^Fixture, exec: ^Delegating_Executor, id: ^Counting_Identity, chunks: []string) -> (int, string) {
 client, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.port})
 testing.expect(t, derr == nil)
 if derr != nil {return 0, ""}
 defer net.close(client)
 for c in chunks {
  net.send_tcp(client, transmute([]byte)c)
 }
 status, serr := serve_route(route, r, f, exec, id, gql.default_limits())
 testing.expect_value(t, serr, transport.Serve_Error.None)
 reply := make([dynamic]byte, context.temp_allocator)
 chunk: [2048]byte
 for {
  n, recv_err := net.recv_tcp(client, chunk[:])
  if recv_err != nil || n <= 0 {break}
  append(&reply, ..chunk[:n])
 }
 return status, string(reply[:])
}

@(test)
transport_routes_reject_invalid_configuration :: proc(t: ^testing.T) {
 f: Fixture
 if !fixture_init(t, &f) {return}
 defer host_destroy(&f.host)
 r: Rig
 if !rig_open(t, &r) {return}
 defer rig_close(&r)
 exec := Delegating_Executor{server = &f.server}
 id := Counting_Identity{allow = true}
 bad_limits := gql.default_limits()
 bad_limits.body_bytes = 0

 // No client is dialed: every case must fail before accept, with nothing written.
 Config_Case :: struct {
  name: string,
  run: proc(r: ^Rig, f: ^Fixture, exec: ^Delegating_Executor, id: ^Counting_Identity, limits: gql.Limits) -> (int, transport.Serve_Error),
  limits: gql.Limits,
  want: transport.Serve_Error,
 }
 cases := [?]Config_Case {
  {"standard nil server", proc(r: ^Rig, f: ^Fixture, exec: ^Delegating_Executor, id: ^Counting_Identity, limits: gql.Limits) -> (int, transport.Serve_Error) {
    return transport.serve_one(r.listener, nil, counting_identify, id, limits)
   }, gql.default_limits(), .Invalid_Config},
  {"standard nil identify", proc(r: ^Rig, f: ^Fixture, exec: ^Delegating_Executor, id: ^Counting_Identity, limits: gql.Limits) -> (int, transport.Serve_Error) {
    return transport.serve_one(r.listener, &f.server, nil, nil, limits)
   }, gql.default_limits(), .Invalid_Config},
  {"standard invalid limits", proc(r: ^Rig, f: ^Fixture, exec: ^Delegating_Executor, id: ^Counting_Identity, limits: gql.Limits) -> (int, transport.Serve_Error) {
    return transport.serve_one(r.listener, &f.server, counting_identify, id, limits)
   }, bad_limits, .Invalid_Limits},
  {"executor nil executor", proc(r: ^Rig, f: ^Fixture, exec: ^Delegating_Executor, id: ^Counting_Identity, limits: gql.Limits) -> (int, transport.Serve_Error) {
    return transport.serve_one_with_executor(r.listener, nil, exec, counting_identify, id, limits)
   }, gql.default_limits(), .Invalid_Config},
  {"executor nil identify", proc(r: ^Rig, f: ^Fixture, exec: ^Delegating_Executor, id: ^Counting_Identity, limits: gql.Limits) -> (int, transport.Serve_Error) {
    return transport.serve_one_with_executor(r.listener, delegating_executor, exec, nil, nil, limits)
   }, gql.default_limits(), .Invalid_Config},
  {"executor invalid limits", proc(r: ^Rig, f: ^Fixture, exec: ^Delegating_Executor, id: ^Counting_Identity, limits: gql.Limits) -> (int, transport.Serve_Error) {
    return transport.serve_one_with_executor(r.listener, delegating_executor, exec, counting_identify, id, limits)
   }, bad_limits, .Invalid_Limits},
 }
 for c in cases {
  status, err := c.run(&r, &f, &exec, &id, c.limits)
  testing.expectf(t, status == 0, "%s: status %d", c.name, status)
  testing.expectf(t, err == c.want, "%s: error %v want %v", c.name, err, c.want)
 }
 testing.expect_value(t, exec.calls, 0)
 testing.expect_value(t, id.calls, 0)
 expect_calls(t, &f, 0)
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

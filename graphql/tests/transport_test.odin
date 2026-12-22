package tests

import gql ".."
import "../transport"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:testing"

Identity :: struct {
	allow: bool,
}

identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	id := cast(^Identity)ctx
	return &principal_token, id.allow
}

Rig :: struct {
	listener: net.TCP_Socket,
	port:     int,
	identity: Identity,
}

rig_open :: proc(t: ^testing.T, r: ^Rig) -> bool {
	err: net.Network_Error
	r.listener, r.port, err = transport.listen(0)
	testing.expect(t, err == nil)
	r.identity.allow = true
	return err == nil
}

rig_close :: proc(r: ^Rig) {
	transport.close_listener(r.listener)
}

post :: proc(body: string, extra := "", path := "/graphql", method := "POST", ctype := "application/json") -> string {
	return fmt.tprintf(
		"%s %s HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: %s\r\n%sContent-Length: %d\r\n\r\n%s",
		method,
		path,
		ctype,
		extra,
		len(body),
		body,
	)
}

// Sends `chunks` over a real loopback connection (one thread: the kernel
// completes the handshake before accept), serves one request and reads the
// reply to EOF.
exchange :: proc(
	t: ^testing.T,
	r: ^Rig,
	f: ^Fixture,
	chunks: []string,
	limits := gql.DEFAULT_LIMITS,
	close_before_serve := false,
) -> (
	status: int,
	reply: string,
) {
	client, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.port})
	testing.expect(t, derr == nil)
	if derr != nil {return 0, ""}
	defer if !close_before_serve {net.close(client)}
	for c in chunks {
		net.send_tcp(client, transmute([]byte)c)
	}
	if close_before_serve {
		net.close(client)
	}
	st, serr := transport.serve_one(r.listener, &f.server, identify, &r.identity, limits)
	testing.expect_value(t, serr, transport.Serve_Error.None)
	if close_before_serve {
		return st, ""
	}
	buf := make([dynamic]byte, context.temp_allocator)
	chunk: [2048]byte
	for {
		n, rerr := net.recv_tcp(client, chunk[:])
		if rerr != nil || n <= 0 {break}
		append(&buf, ..chunk[:n])
	}
	return st, string(buf[:])
}

// Splits a raw reply into head and body and checks the declared length.
split_reply :: proc(t: ^testing.T, reply: string) -> (head, body: string) {
	i := strings.index(reply, "\r\n\r\n")
	testing.expectf(t, i >= 0, "no header terminator in %q", reply)
	if i < 0 {return "", ""}
	head = reply[:i]
	body = reply[i + 4:]
	testing.expectf(t, strings.contains(head, fmt.tprintf("Content-Length: %d", len(body))), "length mismatch: %q", reply)
	testing.expect(t, strings.contains(head, "Connection: close"))
	testing.expect(t, strings.contains(head, "Content-Type: application/json"))
	return
}

@(test)
transport_success :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)

	status, reply := exchange(t, &r, &f, {post(`{"query":"{ item { id } }"}`)})
	testing.expect_value(t, status, 200)
	head, body := split_reply(t, reply)
	testing.expect(t, strings.has_prefix(head, "HTTP/1.1 200 OK\r\n"))
	testing.expect_value(t, body, `{"data":{"item":{"id":"7"}}}`)
	expect_calls(t, &f, 1)

	// The same request through execute_json yields the same bytes.
	direct, _ := run(t, &f, `{"query":"{ item { id } }"}`)
	testing.expect_value(t, direct, body)
}

@(test)
transport_multibyte_and_split_writes :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)

	body := `{"query":"query($v: JSON) { echo(v: $v) }","variables":{"v":"héllo ✓"}}`
	raw := post(body)
	// Many small writes, including inside the multibyte sequences.
	chunks := make([dynamic]string, context.temp_allocator)
	for i := 0; i < len(raw); i += 7 {
		append(&chunks, raw[i:min(i + 7, len(raw))])
	}
	status, reply := exchange(t, &r, &f, chunks[:])
	testing.expect_value(t, status, 200)
	_, got := split_reply(t, reply)
	testing.expect_value(t, got, `{"data":{"echo":"héllo ✓"}}`)
}

@(test)
transport_rejections :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)

	q := `{"query":"{ item { id } }"}`
	Case :: struct {
		name:   string,
		chunks: []string,
		status: int,
		code:   string,
		allow:  bool,
	}
	small := gql.default_limits()
	_ = small
	cases := [?]Case {
		{"wrong path", {post(q, "", "/other")}, 404, "BAD_REQUEST", false},
		{"query string", {post(q, "", "/graphql?x=1")}, 404, "BAD_REQUEST", false},
		{"trailing slash", {post(q, "", "/graphql/")}, 404, "BAD_REQUEST", false},
		{"wrong method", {post(q, "", "/graphql", "PUT")}, 405, "BAD_REQUEST", true},
		{"wrong media type", {post(q, "", "/graphql", "POST", "text/plain")}, 415, "BAD_REQUEST", false},
		{"wrong charset", {post(q, "", "/graphql", "POST", "application/json; charset=latin1")}, 415, "BAD_REQUEST", false},
		{"duplicate length", {post(q, "Content-Length: 3\r\n")}, 400, "BAD_REQUEST", false},
		{"signed length", {"POST /graphql HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: +3\r\n\r\nabc"}, 400, "BAD_REQUEST", false},
		{"missing length", {"POST /graphql HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\r\n"}, 400, "BAD_REQUEST", false},
		{"transfer encoding", {post(q, "Transfer-Encoding: chunked\r\n")}, 400, "BAD_REQUEST", false},
		{"expect", {post(q, "Expect: 100-continue\r\n")}, 400, "BAD_REQUEST", false},
		{"http 1.0", {"POST /graphql HTTP/1.0\r\nHost: x\r\nContent-Length: 0\r\n\r\n"}, 400, "BAD_REQUEST", false},
		{"missing host", {"POST /graphql HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 0\r\n\r\n"}, 400, "BAD_REQUEST", false},
		{"bare lf", {"POST /graphql HTTP/1.1\nHost: x\r\n\r\n"}, 400, "BAD_REQUEST", false},
		{"obs-fold", {"POST /graphql HTTP/1.1\r\nHost: x\r\n folded\r\nContent-Length: 0\r\n\r\n"}, 400, "BAD_REQUEST", false},
		{"bad json", {post(`{"query":`)}, 400, "BAD_REQUEST", false},
	}
	for c in cases {
		status, reply := exchange(t, &r, &f, c.chunks)
		testing.expectf(t, status == c.status, "%s: status %d want %d", c.name, status, c.status)
		head, body := split_reply(t, reply)
		testing.expectf(t, strings.has_prefix(head, fmt.tprintf("HTTP/1.1 %d ", c.status)), "%s: head %q", c.name, head)
		testing.expectf(t, strings.contains(head, "Allow: POST") == c.allow, "%s: allow header in %q", c.name, head)
		testing.expectf(t, body == rejected(c.code), "%s: body %s", c.name, body)
	}
	expect_calls(t, &f, 0)

	// The listener still serves a good request after all the rejections.
	status, reply := exchange(t, &r, &f, {post(q)})
	testing.expect_value(t, status, 200)
	_, body := split_reply(t, reply)
	testing.expect_value(t, body, `{"data":{"item":{"id":"7"}}}`)
}

@(test)
transport_body_limit_identity_and_pipelining :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)
	q := `{"query":"{ item { id } }"}`

	// Oversized declared body is refused before any body byte is read.
	lim := gql.default_limits()
	lim.body_bytes = 10
	status, reply := exchange(t, &r, &f, {post(q)}, lim)
	testing.expect_value(t, status, 413)
	_, body := split_reply(t, reply)
	testing.expect_value(t, body, rejected("RESOURCE_LIMIT", "body_bytes"))

	// Identity refusal: 401 and no authorization or resolver call.
	r.identity.allow = false
	status, reply = exchange(t, &r, &f, {post(q)})
	testing.expect_value(t, status, 401)
	_, body = split_reply(t, reply)
	testing.expect_value(t, body, rejected("UNAUTHENTICATED"))
	testing.expect_value(t, len(f.host.policy), 0)
	expect_calls(t, &f, 0)
	r.identity.allow = true

	// A pipelined second request is never executed.
	status, reply = exchange(t, &r, &f, {strings.concatenate({post(q), post(q)}, context.temp_allocator)})
	testing.expect_value(t, status, 200)
	_, body = split_reply(t, reply)
	testing.expect_value(t, body, `{"data":{"item":{"id":"7"}}}`)
	expect_calls(t, &f, 1)

	// Truncated body: the peer closes early, the server answers 400 and exits.
	host_reset(&f.host)
	raw := post(q)
	status, _ = exchange(t, &r, &f, {raw[:len(raw) - 5]}, gql.default_limits(), true)
	testing.expect_value(t, status, 400)
	expect_calls(t, &f, 0)
}

// ---------------------------------------------------------------------------
// Allocator failure injection
// ---------------------------------------------------------------------------

Fail_Alloc :: struct {
	backing: mem.Allocator,
	left:    int,
	failed:  bool,
}

fail_alloc_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, align: int,
	old: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	f := cast(^Fail_Alloc)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left <= 0 {
			f.failed = true
			return nil, .Out_Of_Memory
		}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, align, old, old_size, loc)
}

@(test)
allocator_failure_sweep :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)

	body := `{"query":"query Q($show: Boolean!) { z: item { ... on Item @include(if: $show) { b: label } id } a: item @skip(if: $show) { id } rows { n } }","variables":{"show":true},"operationName":"Q"}`
	baseline, berr := gql.execute_json(&f.server, &principal_token, transmute([]byte)body, gql.default_limits())
	testing.expect_value(t, berr, gql.Exec_Error.None)
	want := strings.clone(string(baseline.body), context.temp_allocator)
	gql.destroy_response(&baseline, context.allocator)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)

	failures := 0
	completed := false
	for n in 0 ..< 400 {
		fa := Fail_Alloc {
			backing = mem.tracking_allocator(&track),
			left    = n,
		}
		a := mem.Allocator {
			procedure = fail_alloc_proc,
			data      = &fa,
		}
		resp, err := gql.execute_json(&f.server, &principal_token, transmute([]byte)body, gql.default_limits(), a)
		testing.expect_value(t, fa.failed, err != .None)
		if err == .None {
			testing.expect_value(t, len(track.allocation_map), 1)
			_, live := track.allocation_map[raw_data(resp.body)]
			testing.expect(t, live)
			testing.expectf(t, string(resp.body) == want, "n=%d: wrong body %s", n, string(resp.body))
			gql.destroy_response(&resp, a)
		} else {
			failures += 1
			testing.expect_value(t, err, gql.Exec_Error.Out_Of_Memory)
			testing.expect(t, resp.body == nil)
		}
		testing.expectf(t, len(track.allocation_map) == 0, "n=%d: %d leaked allocations", n, len(track.allocation_map))
		testing.expect_value(t, len(track.bad_free_array), 0)
		if !fa.failed {
			completed = true
			break
		}
	}
	testing.expect(t, failures > 0)
	testing.expect(t, completed, "sweep did not reach a failure-free run")
}

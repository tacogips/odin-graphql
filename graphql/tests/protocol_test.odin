// Protocol and end-to-end tests over real loopback TCP. Requests are raw bytes
// written by the test; expected statuses and bodies are handwritten.
package tests

import gql ".."
import "../transport"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

Token_Identity :: struct {
	secret:        string,
	nil_principal: bool, // admit the caller but supply no principal
}

// Host identity policy: a caller is known by its X-Token header.
identify_token :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	id := cast(^Token_Identity)ctx
	for h in headers {
		if strings.equal_fold(h.name, "x-token") && h.value == id.secret {
			if id.nil_principal {
				return nil, true
			}
			return &principal_token, true
		}
	}
	return nil, false
}

// Like `exchange` for one pre-built request and a caller-chosen identity proc.
exchange_with :: proc(
	t: ^testing.T,
	r: ^Rig,
	f: ^Fixture,
	raw: string,
	idp: transport.Identify_Proc,
	ctx: rawptr,
	limits := gql.DEFAULT_LIMITS,
) -> (
	status: int,
	reply: string,
) {
	client, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.port})
	testing.expect(t, derr == nil)
	if derr != nil {return 0, ""}
	defer net.close(client)
	net.send_tcp(client, transmute([]byte)raw)
	st, serr := transport.serve_one(r.listener, &f.server, idp, ctx, limits)
	testing.expect_value(t, serr, transport.Serve_Error.None)
	buf := make([dynamic]byte, context.temp_allocator)
	chunk: [2048]byte
	for {
		n, rerr := net.recv_tcp(client, chunk[:])
		if rerr != nil || n <= 0 {break}
		append(&buf, ..chunk[:n])
	}
	return st, string(buf[:])
}

QUERY_ITEM :: `{"query":"{ item { id } }"}`

@(test)
transport_identity_header_and_principal :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)
	id := Token_Identity {
		secret = "s3",
	}

	// Header name matching is case-insensitive and values are trimmed.
	status, reply := exchange_with(t, &r, &f, post(QUERY_ITEM, "x-TOKEN:  s3 \r\n"), identify_token, &id)
	testing.expect_value(t, status, 200)
	_, body := split_reply(t, reply)
	testing.expect_value(t, body, ITEM_7)
	expect_calls(t, &f, 1)

	// Missing and wrong tokens: 401, and neither authorize nor a resolver ran.
	host_reset(&f.host)
	for extra in ([?]string{"", "X-Token: nope\r\n", "X-Tokens: s3\r\n"}) {
		status, reply = exchange_with(t, &r, &f, post(QUERY_ITEM, extra), identify_token, &id)
		testing.expectf(t, status == 401, "%q: status %d", extra, status)
		_, body = split_reply(t, reply)
		testing.expect_value(t, body, rejected("UNAUTHENTICATED"))
	}
	testing.expect_value(t, len(f.host.policy), 0)
	expect_calls(t, &f, 0)

	// An admitted caller with no principal still goes through authorization,
	// which denies it: a GraphQL-level FORBIDDEN on a 200 and no resolver call.
	id.nil_principal = true
	status, reply = exchange_with(t, &r, &f, post(QUERY_ITEM, "X-Token: s3\r\n"), identify_token, &id)
	testing.expect_value(t, status, 200)
	_, body = split_reply(t, reply)
	testing.expect_value(t, body, rejected("FORBIDDEN"))
	testing.expect_value(t, len(f.host.policy), 1)
	expect_calls(t, &f, 0)
}

@(test)
transport_body_limit_is_inclusive :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)

	lim := gql.default_limits()
	lim.body_bytes = len(QUERY_ITEM)
	status, reply := exchange_with(t, &r, &f, post(QUERY_ITEM), identify, &r.identity, lim)
	testing.expect_value(t, status, 200)
	_, body := split_reply(t, reply)
	testing.expect_value(t, body, ITEM_7)

	host_reset(&f.host)
	lim.body_bytes = len(QUERY_ITEM) - 1
	status, reply = exchange_with(t, &r, &f, post(QUERY_ITEM), identify, &r.identity, lim)
	testing.expect_value(t, status, 413)
	_, body = split_reply(t, reply)
	testing.expect_value(t, body, rejected("RESOURCE_LIMIT", "body_bytes"))
	expect_calls(t, &f, 0)
}

@(test)
transport_framing_edges :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)

	Case :: struct {
		name:   string,
		raw:    string,
		status: int,
		body:   string,
	}
	n := len(QUERY_ITEM)
	cases := [?]Case {
		// Only Content-Length bytes are the body; the rest is never parsed.
		{
			"declared shorter than sent",
			fmt.tprintf("POST /graphql HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: 5\r\n\r\n%s", QUERY_ITEM),
			400,
			rejected("BAD_REQUEST"),
		},
		{"empty body", post(""), 400, rejected("BAD_REQUEST")},
		{
			"mixed-case names and media type",
			fmt.tprintf("POST /graphql HTTP/1.1\r\nhost: x\r\ncontent-type: Application/JSON; Charset=\"UTF-8\"\r\ncontent-length: %d\r\n\r\n%s", n, QUERY_ITEM),
			200,
			ITEM_7,
		},
		{"utf-8 charset", post(QUERY_ITEM, "", "/graphql", "POST", "application/json; charset=utf-8"), 200, ITEM_7},
		// GraphQL-level failures keep 200; only an unusable envelope is a 400.
		{"graphql error is 200", post(`{"query":"{ nope }"}`), 200, rejected("UNKNOWN_FIELD")},
		{"validation error is 200", post(`{"query":"{ item }"}`), 200, rejected("VALIDATION")},
		{"envelope error is 400", post(`{}`), 400, rejected("BAD_REQUEST")},
		{"unknown envelope member", post(`{"query":"{ item { id } }","extensions":{}}`), 400, rejected("BAD_REQUEST")},
	}
	for c in cases {
		host_reset(&f.host)
		status, reply := exchange_with(t, &r, &f, c.raw, identify, &r.identity)
		testing.expectf(t, status == c.status, "%s: status %d want %d", c.name, status, c.status)
		_, body := split_reply(t, reply)
		testing.expectf(t, body == c.body, "%s:\n got:  %s\n want: %s", c.name, body, c.body)
	}
}

// Real end-to-end: serial mutations over TCP, the request the example sends.
@(test)
transport_mutations_over_tcp :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)

	status, reply := exchange_with(t, &r, &f, post(`{"query":"mutation { a: next(by: 2) b: next }","operationName":null}`), identify, &r.identity)
	testing.expect_value(t, status, 200)
	_, body := split_reply(t, reply)
	testing.expect_value(t, body, `{"data":{"a":2,"b":3}}`)
	testing.expect_value(t, f.host.counter, 3)
	testing.expect_value(t, len(f.host.policy), 2)
	expect_calls(t, &f, 2)
}

// ---------------------------------------------------------------------------
// A client on its own thread writes the request in pieces with pauses, so the
// server really sees several short reads: inside the method, inside the
// "\r\n\r\n" terminator and inside the body.
// ---------------------------------------------------------------------------

Split_Client :: struct {
	port:   int,
	pieces: []string,
	reply:  [4096]byte,
	n:      int,
	ok:     bool,
}

split_client_run :: proc(data: rawptr) {
	c := cast(^Split_Client)data
	sock, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = c.port})
	if err != nil {return}
	defer net.close(sock)
	for p in c.pieces {
		if _, serr := net.send_tcp(sock, transmute([]byte)p); serr != nil {return}
		time.sleep(25 * time.Millisecond)
	}
	for c.n < len(c.reply) {
		n, rerr := net.recv_tcp(sock, c.reply[c.n:])
		if rerr != nil || n <= 0 {break}
		c.n += n
	}
	c.ok = true
}

@(test)
transport_headers_split_across_reads :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)

	raw := post(QUERY_ITEM)
	term := strings.index(raw, "\r\n\r\n")
	testing.expect(t, term > 2)
	if term <= 2 {return}
	pieces := [?]string {
		raw[:2], // "PO"
		raw[2:term + 1], // rest of the head up to the first CR of the terminator
		raw[term + 1:term + 3], // "\n\r"
		raw[term + 3:term + 9], // "\n" and five body bytes
		raw[term + 9:],
	}
	cl := Split_Client {
		port   = r.port,
		pieces = pieces[:],
	}
	th := thread.create_and_start_with_data(&cl, split_client_run)
	status, serr := transport.serve_one(r.listener, &f.server, identify, &r.identity, gql.default_limits())
	thread.join(th)
	thread.destroy(th)

	testing.expect_value(t, serr, transport.Serve_Error.None)
	testing.expect_value(t, status, 200)
	testing.expect(t, cl.ok, "client thread did not finish")
	_, body := split_reply(t, string(cl.reply[:cl.n]))
	testing.expect_value(t, body, ITEM_7)
	expect_calls(t, &f, 1)
}

package tests

import gql ".."
import "../transport"
import "core:net"
import "core:strings"
import "core:testing"
import "core:time"

// Both requests leave bytes queued after the first 16 KiB header read.
// Require a full response followed by a graceful EOF, even on an early refusal.
@(test)
large_refusal_eof :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f) {return}
	defer host_destroy(&f.host)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)
	limits := gql.default_limits()
	limits.body_bytes = 512
	long := strings.repeat("x", transport.HEADER_BLOCK_MAX + 8192, context.temp_allocator)
	requests := [2]string{post(long), post(QUERY_ITEM, strings.concatenate({"X-Extra: ", long, "\r\n"}, context.temp_allocator))}
	for request, i in requests {
		client, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.port})
		testing.expect(t, derr == nil)
		if derr != nil {return}
		defer net.close(client)
		net.set_option(client, .Receive_Timeout, 2*time.Second)
		net.set_option(client, .Send_Timeout, 2*time.Second)
		n, send_err := net.send_tcp(client, transmute([]byte)request)
		testing.expect(t, n == len(request) && send_err == nil)
		if n != len(request) {return}
		net.shutdown(client, .Send)
		st, err := transport.serve_one(r.listener, &f.server, identify, &r.identity, limits)
		testing.expect_value(t, err, transport.Serve_Error.None)
		testing.expect_value(t, st, 413 if i == 0 else 400)
		buf: [2048]byte
		got := 0
		for got < len(buf) {
			count, recv_err := net.recv_tcp(client, buf[got:])
			testing.expectf(t, recv_err == nil, "case %d: receive error %v", i, recv_err)
			if recv_err != nil || count == 0 {break}
			got += count
		}
		testing.expect(t, got < len(buf))
		_, body := split_reply(t, string(buf[:got]))
		want := rejected("RESOURCE_LIMIT", "body_bytes") if i == 0 else rejected("BAD_REQUEST")
		testing.expect_value(t, body, want)
		expect_calls(t, &f, 0)
	}
}

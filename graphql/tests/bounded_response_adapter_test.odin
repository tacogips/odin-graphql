package tests

import gql ".."
import "../transport"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:testing"
import "core:time"

raw_adapt_io_timeout :: time.Duration(2 * time.Second)

raw_adapt_Exchange :: struct {
	test: ^testing.T,
	fixture: ^raw_adapt_Fixture,
	probe: ^Life_Probe,
	track: ^mem.Tracking_Allocator,
	client: net.TCP_Socket,
	case_data: raw_adapt_Case,
	tail: string,
	allow, single: bool,
	executor_calls: int,
	identity_attempts, executor_done_attempts: int,
}

raw_adapt_send :: proc(socket: net.TCP_Socket, bytes: string) -> bool {
	left := transmute([]byte)bytes
	for len(left) > 0 {
		n, err := net.send_tcp(socket, left)
		if err != nil || n <= 0 {return false}
		left = left[n:]
	}
	return true
}

raw_adapt_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	ex := cast(^raw_adapt_Exchange)ctx
	raw_adapt_event(&ex.fixture.host, 'I')
	ex.identity_attempts = ex.probe.attempts
	declared := fmt.tprintf("%d", len(ex.case_data.request))
	found := 0
	for h in headers {
		if h.name == "Content-Length" && h.value == declared {found += 1}
	}
	testing.expect_value(ex.test, found, 1)
	testing.expect(ex.test, arena != ex.fixture.host.allocator)

	if ex.allow {
		// The body is withheld until identity runs. Half-close on both a
		// complete and a truncated body so the server never waits for more.
		testing.expect(ex.test, raw_adapt_send(ex.client, ex.tail))
		testing.expect(ex.test, net.shutdown(ex.client, .Send) == nil)
	}
	return &principal_token, ex.allow
}

raw_adapt_execute :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	ex := cast(^raw_adapt_Exchange)ctx
	f := ex.fixture
	t := ex.test
	raw_adapt_event(&f.host, 'E')
	ex.executor_calls += 1
	testing.expect(t, principal == &principal_token)
	testing.expect_value(t, string(body), ex.case_data.request)
	testing.expect(t, limits == f.limits && allocator == f.host.allocator)
	_, body_live := ex.track.allocation_map[raw_data(body)]
	testing.expect(t, body_live)
	before := len(ex.track.allocation_map)
	response, err := raw_adapt_exec(f, false, ex.single, principal, body, limits, allocator)
	ex.executor_done_attempts = ex.probe.attempts
	if err == .None {
		raw_adapt_expect_response(t, response, ex.case_data)
		raw_adapt_expect_owned(t, ex.track, ex.probe, response, before)
	} else {
		testing.expect_value(t, err, gql.Exec_Error.Out_Of_Memory)
		raw_adapt_expect_oom_response(t, response)
		testing.expect_value(t, len(ex.track.allocation_map), before)
	}
	// serve_one_with_executor owns and destroys the response from here.
	return response, err
}

raw_adapt_read_reply :: proc(t: ^testing.T, client: net.TCP_Socket, storage: []byte) -> (string, bool) {
	// The Darwin core:net timeout path packs fractional durations into a
	// timeval, and setting the remaining receive timeout can fail. Use a
	// nonblocking socket and keep the deadline in monotonic time.
	if err := net.set_blocking(client, false); !testing.expectf(t, err == nil, "could not set nonblocking reply reads: %v", err) {
		return "", false
	}
	start := time.tick_now()
	filled := 0
	for filled < len(storage) {
		remaining := raw_adapt_io_timeout - time.tick_since(start)
		if !testing.expect(t, remaining > 0, "reply did not reach EOF before the deadline") {return "", false}
		n, err := net.recv_tcp(client, storage[filled:])
		if err == .Would_Block {
			time.sleep(min(time.Millisecond, remaining))
			continue
		}
		if !testing.expectf(t, err == nil, "expected a graceful EOF, received %v", err) {return "", false}
		if n == 0 {return string(storage[:filled]), true}
		filled += n
	}
	testing.expect(t, false, "reply must fit in the buffer and end with EOF")
	return "", false
}

raw_adapt_http_run :: proc(
	t: ^testing.T,
	f: ^raw_adapt_Fixture,
	track: ^mem.Tracking_Allocator,
	c: raw_adapt_Case,
	standard, single, allow, truncated: bool,
	left: int,
) -> Life_Probe {
	probe := life_probe(mem.tracking_allocator(track), left)
	r: Rig
	if !rig_open(t, &r) {return probe}
	defer rig_close(&r)
	client, dial_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.port})
	if !testing.expect(t, dial_err == nil) {return probe}
	defer net.close(client)
	if !testing.expect(t, net.set_option(client, .Send_Timeout, raw_adapt_io_timeout) == nil) {return probe}

	full := post(c.request)
	head := full[:len(full) - len(c.request)]
	if !testing.expect(t, raw_adapt_send(client, head)) {return probe}
	// An extra request proves the executor sees exactly the declared bytes
	// and that the transport closes instead of dispatching a second request.
	tail := c.request[:len(c.request) - 1] if truncated else
		strings.concatenate({c.request, full}, context.temp_allocator)
	allocator := life_allocator(&probe)
	f.host = {valid = true, wide = c.wide, allocator = allocator}
	defer f.host.allocator = {}
	ex := raw_adapt_Exchange{
		test = t, fixture = f, probe = &probe, track = track, client = client,
		case_data = c, tail = tail, allow = allow, single = single,
	}
	status: int
	serve_err: transport.Serve_Error
	if standard {
		status, serve_err = transport.serve_one(r.listener, &f.mounted.server, raw_adapt_identify, &ex, f.limits, allocator)
	} else {
		status, serve_err = transport.serve_one_with_executor(r.listener, raw_adapt_execute, &ex, raw_adapt_identify, &ex, f.limits, allocator)
	}
	testing.expect(t, f.host.valid)
	if ex.executor_calls > 0 {
		testing.expect_value(t, probe.attempts, ex.executor_done_attempts)
	}
	life_clean(t, track, left)

	storage: [1024]byte
	reply, read_ok := raw_adapt_read_reply(t, client, storage[:])
	if !read_ok {return probe}
	reply_head, body := split_reply(t, reply)
	testing.expect(t, strings.contains(reply_head, fmt.tprintf("\r\nContent-Length: %d\r\n", len(body))))
	expect_status_line(t, reply_head, status)

	want_status, want_body := 200, c.response
	want_events := "I"
	if allow && !truncated {
		want_events = strings.concatenate({"I" if standard else "IE", c.events}, context.temp_allocator)
	} else if !allow {
		want_status, want_body = 401, rejected("UNAUTHENTICATED")
	} else {
		want_status, want_body = 400, rejected("BAD_REQUEST")
	}
	events := string(f.host.events[:f.host.event_count])
	if probe.fa.failed {
		testing.expect_value(t, serve_err, transport.Serve_Error.Out_Of_Memory)
		testing.expect_value(t, status, 500)
		testing.expect_value(t, body, rejected("INTERNAL"))
		testing.expectf(t, strings.has_prefix(want_events, events), "HTTP ordinal %d: events %q", left, events)
		testing.expect(t, ex.executor_calls <= 1)
	} else {
		testing.expect_value(t, serve_err, transport.Serve_Error.None)
		testing.expect_value(t, status, want_status)
		testing.expect_value(t, body, want_body)
		testing.expect_value(t, events, want_events)
		testing.expect_value(t, ex.executor_calls, 1 if allow && !truncated && !standard else 0)
		if !allow {
			testing.expect_value(t, probe.attempts, ex.identity_attempts)
		} else if truncated {
			// The only request after identity is the declared body buffer.
			testing.expect_value(t, probe.attempts, ex.identity_attempts + 1)
		}
	}
	return probe
}

@(test)
raw_adapt_mounted_http_routes_and_admission :: proc(t: ^testing.T) {
	f: raw_adapt_Fixture
	raw_adapt_init(&f)
	mounted, err := raw_adapt_mount(&f, context.allocator)
	if !testing.expect_value(t, err, gql.Config_Error.None) {return}
	f.mounted = mounted
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)

	cases := [?]struct {
		standard, single: bool,
		depth: int,
		c: raw_adapt_Case,
	}{
		{true, false, 13, raw_adapt_success(raw_adapt_true_body)},
		{true, false, 12, raw_adapt_depth_failure(raw_adapt_true_body, true)},
		{true, false, 12, raw_adapt_depth_failure(raw_adapt_false_body, false)},
		{false, false, 12, raw_adapt_success(raw_adapt_true_body)},
		{false, true, 12, raw_adapt_success(raw_adapt_true_body)},
		{false, false, 12, raw_adapt_depth_failure(raw_adapt_false_body, false)},
		{false, true, 12, raw_adapt_depth_failure(raw_adapt_false_body, false)},
		{false, false, 12, raw_adapt_success(raw_adapt_alias_body, alias = true)},
		{false, true, 12, {raw_adapt_alias_body, rejected("VALIDATION"), "A", true, .Rejected, .Validation, .None}},
	}
	for row in cases {
		// The exact same independent wire oracle applies to direct execution
		// and HTTP, with a new invocation and event log for each.
		f.limits.depth = row.depth
		f.host = {valid = true, wide = row.c.wide, allocator = context.allocator}
		resp, exec_err := raw_adapt_exec(&f, row.standard, row.single, &principal_token,
			transmute([]byte)row.c.request, f.limits, context.allocator)
		testing.expect_value(t, exec_err, gql.Exec_Error.None)
		raw_adapt_expect_response(t, resp, row.c)
		testing.expect_value(t, string(f.host.events[:f.host.event_count]), row.c.events)
		testing.expect(t, f.host.valid)
		gql.destroy_response(&resp, context.allocator)

		probe := raw_adapt_http_run(t, &f, &track, row.c, row.standard, row.single, true, false, max(int))
		testing.expect(t, !probe.fa.failed)
		if testing.failed(t) {return}
	}
	c := raw_adapt_success(raw_adapt_true_body)
	routes := [?]struct {standard, single: bool}{{true, false}, {false, false}, {false, true}}
	for route in routes {
		raw_adapt_http_run(t, &f, &track, c, route.standard, route.single, false, false, max(int))
		if testing.failed(t) {return}
		raw_adapt_http_run(t, &f, &track, c, route.standard, route.single, true, true, max(int))
		if testing.failed(t) {return}
	}
}

@(test)
raw_adapt_mounted_http_allocation_ordinals :: proc(t: ^testing.T) {
	f: raw_adapt_Fixture
	raw_adapt_init(&f)
	mounted, err := raw_adapt_mount(&f, context.allocator)
	if !testing.expect_value(t, err, gql.Config_Error.None) {return}
	f.mounted = mounted
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)

	cases := [?]raw_adapt_Case{raw_adapt_success(raw_adapt_true_body), raw_adapt_depth_failure(raw_adapt_false_body, false)}
	policies := [?]bool{false, true}
	for single in policies {
		for c in cases {
			base := raw_adapt_http_run(t, &f, &track, c, false, single, true, false, max(int))
			testing.expect(t, !base.fa.failed && base.attempts > 0 && base.resize_at >= 0)
			if testing.failed(t) {return}
			for k in 0 ..= base.attempts {
				probe := raw_adapt_http_run(t, &f, &track, c, false, single, true, false, k)
				testing.expectf(t, probe.fa.failed == (k < base.attempts), "HTTP single=%v ordinal %d of %d", single, k, base.attempts)
				if testing.failed(t) {return}
			}
		}
	}
}

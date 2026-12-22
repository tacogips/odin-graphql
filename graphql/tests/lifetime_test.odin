// Request scratch lifetime: releasing scratch must not allocate or resize
// through the caller. A release-time request would show up as a refused
// ordinal on an otherwise successful call.
package tests

import gql ".."
import "../transport"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:testing"

// Mirrors the request arena block size, to locate block rollover.
LIFE_BLOCK_SIZE :: 16 * 1024
// Enough that the rows' in-block strings alone (80 cycles of 240 aligned bytes)
// overflow one block; Values are large enough to go out-of-band.
LIFE_ROWS :: 800
LIFE_BIG :: 20000
// Lengths around the 64-byte out-of-band threshold.
LIFE_LENGTHS := [?]int{1, 7, 13, 31, 47, 48, 63, 64, 65, 129}

// Fail_Alloc with ordinals of the interesting allocation and resize requests.
Life_Probe :: struct {
	fa:          Fail_Alloc,
	attempts:    int,
	blocks:      int,
	rollover_at: int,
	resize_at:   int,
	last:        rawptr, // result of the latest granted request
}

life_probe :: proc(backing: mem.Allocator, left := max(int)) -> Life_Probe {
	return {fa = {backing = backing, left = left}, rollover_at = -1, resize_at = -1}
}

life_alloc_proc :: proc(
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
	p := cast(^Life_Probe)data
	request := false
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		request = true
		if size == LIFE_BLOCK_SIZE {
			p.blocks += 1
			if p.blocks == 2 {p.rollover_at = p.attempts}
		}
	case .Resize, .Resize_Non_Zeroed:
		request = true
		if p.resize_at < 0 {p.resize_at = p.attempts}
	}
	if request {p.attempts += 1}
	b, err := fail_alloc_proc(&p.fa, mode, size, align, old, old_size, loc)
	if request && err == nil {p.last = raw_data(b)}
	return b, err
}

life_allocator :: proc(p: ^Life_Probe) -> mem.Allocator {
	return {procedure = life_alloc_proc, data = p}
}

// Callbacks record into fixed storage and allocate only checked scratch.
Life_Host :: struct {
	events:   [16]u8,
	n:        int,
	probe:    ^Life_Probe,
	large_at: int, // ordinal of the resolver's large allocation
}

life_event :: proc(h: ^Life_Host, what: u8, field: string) {
	if h.n + 2 <= len(h.events) {
		h.events[h.n] = what
		h.events[h.n + 1] = field[0]
		h.n += 2
	}
}

life_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	life_event(cast(^Life_Host)host, 'a', field)
	return .Allow
}

life_text :: proc(n: int, arena: mem.Allocator) -> (string, bool) {
	b, err := make([]u8, n, arena)
	if err != nil {return "", false}
	for &c in b {c = 'x'}
	return string(b), true
}

life_resolve :: proc(
	host, principal: rawptr,
	kind: gql.Op_Kind,
	field: string,
	args: gql.Value,
	arena: mem.Allocator,
) -> (
	gql.Value,
	gql.Resolver_Error,
) {
	h := cast(^Life_Host)host
	life_event(h, 'r', field)
	switch field {
	case "one":
		s, ok := life_text(65, arena)
		if !ok {return {}, .Failed}
		return gql.v_str(s), .None
	case "rows":
		rows, err := make([]gql.Value, LIFE_ROWS, arena)
		if err != nil {return {}, .Failed}
		for &row, i in rows {
			fields, ferr := make([]gql.Field_Value, 1, arena)
			if ferr != nil {return {}, .Failed}
			s, ok := life_text(LIFE_LENGTHS[i % len(LIFE_LENGTHS)], arena)
			if !ok {return {}, .Failed}
			fields[0] = {"s", gql.v_str(s)}
			row = gql.v_obj(fields)
		}
		return gql.v_list(rows), .None
	case "big":
		if h.probe != nil {h.large_at = h.probe.attempts}
		s, ok := life_text(LIFE_BIG, arena)
		if !ok {return {}, .Failed}
		return gql.v_str(s), .None
	}
	return {}, .Failed
}

life_quoted :: proc(sb: ^strings.Builder, n: int) {
	strings.write_byte(sb, '"')
	for _ in 0 ..< n {strings.write_byte(sb, 'x')}
	strings.write_byte(sb, '"')
}

life_rows :: proc(sb: ^strings.Builder) {
	strings.write_string(sb, `"rows":[`)
	for i in 0 ..< LIFE_ROWS {
		if i > 0 {strings.write_byte(sb, ',')}
		strings.write_string(sb, `{"s":`)
		life_quoted(sb, LIFE_LENGTHS[i % len(LIFE_LENGTHS)])
		strings.write_byte(sb, '}')
	}
	strings.write_byte(sb, ']')
}

Life_Case :: struct {
	body, want, events: string,
	single:             bool,
}

life_cases :: proc() -> [3]Life_Case {
	one := strings.builder_make(context.temp_allocator)
	strings.write_string(&one, `{"data":{"one":`)
	life_quoted(&one, 65)
	strings.write_string(&one, `}}`)

	nested := strings.builder_make(context.temp_allocator)
	strings.write_string(&nested, `{"data":{`)
	life_rows(&nested)
	strings.write_string(&nested, `}}`)

	wide := strings.builder_make(context.temp_allocator)
	strings.write_string(&wide, `{"data":{"one":`)
	life_quoted(&wide, 65)
	strings.write_byte(&wide, ',')
	life_rows(&wide)
	strings.write_string(&wide, `,"big":`)
	life_quoted(&wide, LIFE_BIG)
	strings.write_string(&wide, `}}`)

	return {
		{`{"query":"{ one }"}`, strings.to_string(one), "aoro", true},
		{`{"query":"{ rows { s } }"}`, strings.to_string(nested), "arrr", true},
		{`{"query":"{ one rows { s } big }"}`, strings.to_string(wide), "aoarabrorrrb", false},
	}
}

// Ordinals to deny: all of them for a short run, otherwise the start, spread
// points, recorded rollover, growth and resolver requests, and the end. `n` is
// the first ordinal that refuses nothing.
life_targets :: proc(p: Life_Probe, large_at: int) -> []int {
	n := p.attempts
	out := make([dynamic]int, context.temp_allocator)
	if n <= 64 {
		for k in 0 ..= n {append(&out, k)}
		return out[:]
	}
	for k in 0 ..< 8 {append(&out, k)}
	points := [?]int{n / 4, n / 2, 3 * n / 4, p.rollover_at, p.resize_at, large_at, large_at + 1, n - 2, n - 1, n}
	for k in points {
		if k >= 0 && k <= n {append(&out, k)}
	}
	return out[:]
}

life_execute :: proc(server: ^gql.Server, c: Life_Case, a: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	if c.single {
		return gql.execute_single_json(server, &principal_token, transmute([]byte)c.body, gql.DEFAULT_LIMITS, a)
	}
	return gql.execute_json(server, &principal_token, transmute([]byte)c.body, gql.DEFAULT_LIMITS, a)
}

life_clean :: proc(t: ^testing.T, track: ^mem.Tracking_Allocator, k: int) {
	testing.expectf(t, len(track.allocation_map) == 0, "ordinal %d: %d leaked allocations", k, len(track.allocation_map))
	testing.expectf(t, len(track.bad_free_array) == 0, "ordinal %d: %d bad frees", k, len(track.bad_free_array))
}

// One execute_json or execute_single_json run that denies from ordinal `left`.
life_json_run :: proc(t: ^testing.T, server: ^gql.Server, h: ^Life_Host, track: ^mem.Tracking_Allocator, c: Life_Case, left: int) -> Life_Probe {
	p := life_probe(mem.tracking_allocator(track), left)
	h.n = 0
	h.probe = &p
	a := life_allocator(&p)
	resp, err := life_execute(server, c, a)
	h.probe = nil
	testing.expectf(t, p.fa.failed == (err != .None), "ordinal %d: refused %v but err %v", left, p.fa.failed, err)
	events := string(h.events[:h.n])
	if err == .None {
		testing.expectf(t, string(resp.body) == c.want, "ordinal %d: wrong body", left)
		testing.expect_value(t, resp.outcome, gql.Outcome.Data)
		testing.expect_value(t, resp.code, gql.Error_Code.None)
		testing.expect_value(t, resp.limit, gql.Limit_Kind.None)
		testing.expect_value(t, events, c.events)
		// The returned copy is the final request and the only live allocation.
		testing.expectf(t, raw_data(resp.body) == p.last, "ordinal %d: a request followed the response copy", left)
		testing.expect_value(t, len(track.allocation_map), 1)
		_, live := track.allocation_map[raw_data(resp.body)]
		testing.expect(t, live)
		gql.destroy_response(&resp, a)
	} else {
		testing.expect_value(t, err, gql.Exec_Error.Out_Of_Memory)
		testing.expect(t, resp.body == nil)
		testing.expectf(t, strings.has_prefix(c.events, events), "ordinal %d: callback order %q", left, events)
	}
	life_clean(t, track, left)
	return p
}

// The status on the wire, not only the value serve_one returned.
expect_status_line :: proc(t: ^testing.T, head: string, status: int) {
	testing.expectf(t, strings.has_prefix(head, fmt.tprintf("HTTP/1.1 %d ", status)), "wrong status line: %q", head)
}

// One loopback request that denies from ordinal `left`.
life_http_run :: proc(
	t: ^testing.T,
	r: ^Rig,
	server: ^gql.Server,
	track: ^mem.Tracking_Allocator,
	request, want: string,
	want_status, left: int,
) -> Life_Probe {
	p := life_probe(mem.tracking_allocator(track), left)
	client, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.port})
	testing.expect(t, derr == nil)
	if derr != nil {return p}
	defer net.close(client)
	net.send_tcp(client, transmute([]byte)request)
	status, serr := transport.serve_one(r.listener, server, identify, &r.identity, gql.DEFAULT_LIMITS, life_allocator(&p))
	reply := make([dynamic]byte, context.temp_allocator)
	chunk: [4096]byte
	for {
		got, rerr := net.recv_tcp(client, chunk[:])
		if rerr != nil || got <= 0 {break}
		append(&reply, ..chunk[:got])
	}
	head, body := split_reply(t, string(reply[:]))
	expect_status_line(t, head, status)
	testing.expectf(t, p.fa.failed == (serr != .None), "ordinal %d: refused %v but err %v", left, p.fa.failed, serr)
	if serr == .None {
		testing.expect_value(t, status, want_status)
		testing.expectf(t, body == want, "ordinal %d: wrong reply body", left)
	} else {
		testing.expect_value(t, serr, transport.Serve_Error.Out_Of_Memory)
		testing.expect_value(t, status, 500)
		testing.expect_value(t, body, rejected("INTERNAL"))
	}
	life_clean(t, track, left)
	return p
}

@(test)
scratch_release_never_requests_memory :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)

	wide: [512]gql.Value
	for &v in wide {v = gql.v_int(3)}
	types := [?]gql.Type_Def {
		{name = "Row", kind = .Object, fields = {{"s", gql.ty("String")}}},
		{name = "Opts", kind = .Input_Object, inputs = {{name = "tag", type = gql.ty("String"), default = gql.v_str("t"), has_default = true}}},
	}
	queries := [?]gql.Root {
		{
			name = "one",
			args = {{name = "o", type = gql.ty("Opts")}, {name = "w", type = gql.ty_list("Int"), default = gql.v_list(wide[:]), has_default = true}},
			result = gql.ty("String"),
			resolve = life_resolve,
		},
		{name = "rows", result = gql.ty_list("Row"), resolve = life_resolve},
		{name = "big", result = gql.ty("String"), resolve = life_resolve},
	}
	schema := gql.Schema{types = types[:], queries = queries[:]}
	h: Life_Host

	// Mount: the unrestricted run fixes the ordinals, then each one is denied.
	server: gql.Server
	mount_attempts := max(int)
	saved := context.allocator
	for k := -1; k <= mount_attempts; k += 1 {
		p := life_probe(mem.tracking_allocator(&track), k < 0 ? max(int) : k)
		context.allocator = life_allocator(&p)
		mounted, err := gql.mount(schema, life_authorize, &h, gql.DEFAULT_LIMITS)
		context.allocator = saved
		testing.expectf(t, p.fa.failed == (err != .None), "mount ordinal %d: refused %v but err %v", k, p.fa.failed, err)
		if err == .None {
			server = mounted
		} else {
			testing.expect_value(t, err, gql.Config_Error.Out_Of_Memory)
			testing.expect(t, mounted.authorize == nil)
		}
		life_clean(t, &track, k)
		if k < 0 {
			mount_attempts = p.attempts
			testing.expect(t, mount_attempts > 0)
		}
	}
	if server.authorize == nil {return}

	// Both JSON policies, on the server whose validation scratch is gone.
	cases := life_cases()
	for c, i in cases {
		base := life_json_run(t, &server, &h, &track, c, max(int))
		large_at := -1
		if i == 2 {
			large_at = h.large_at
			testing.expect(t, base.rollover_at >= 0, "no block rollover")
			testing.expect(t, base.resize_at >= 0, "no metadata growth")
		}
		for k in life_targets(base, large_at) {
			p := life_json_run(t, &server, &h, &track, c, k)
			testing.expectf(t, p.fa.failed == (k < base.attempts), "ordinal %d of %d", k, base.attempts)
		}
	}

	// Loopback HTTP: full dispatch, and a rejection that requests nothing after
	// header parsing, which isolates transport scratch.
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)
	Http_Case :: struct {
		request, want, events: string,
		status:                int,
	}
	http := [?]Http_Case {
		{post(cases[0].body), cases[0].want, cases[0].events, 200},
		{post(cases[2].body), cases[2].want, cases[2].events, 200},
		{post(cases[0].body, path = "/nope"), rejected("BAD_REQUEST"), "", 404},
	}
	for c in http {
		h.n = 0
		base := life_http_run(t, &r, &server, &track, c.request, c.want, c.status, max(int))
		testing.expect(t, base.attempts > 0)
		testing.expect_value(t, string(h.events[:h.n]), c.events)
		for k in life_targets(base, -1) {
			h.n = 0
			p := life_http_run(t, &r, &server, &track, c.request, c.want, c.status, k)
			testing.expectf(t, p.fa.failed == (k < base.attempts), "http ordinal %d of %d", k, base.attempts)
			events := string(h.events[:h.n])
			if p.fa.failed {
				testing.expectf(t, strings.has_prefix(c.events, events), "http ordinal %d: callback order %q", k, events)
			} else {
				testing.expect_value(t, events, c.events)
			}
		}
	}
}

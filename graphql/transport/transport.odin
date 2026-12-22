// Package transport serves the graphql package over loopback HTTP/1.1.
// It binds 127.0.0.1 only, handles exactly one request per accepted
// connection and never pipelines.
package transport

import gql ".."
import "../internal"
import "core:mem"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:time"

HEADER_BLOCK_MAX :: 16 * 1024
IO_TIMEOUT :: 5 * time.Second

Header :: struct {
	name, value: string,
}

// Host identity callback. Returning ok = false refuses the request with 401
// before the body is read. `headers` and `arena` are borrowed for the call.
Identify_Proc :: #type proc(ctx: rawptr, headers: []Header, arena: mem.Allocator) -> (principal: rawptr, ok: bool)

// The callback borrows its arguments for the synchronous call. Any returned body
// transfers ownership to the transport using allocator, including on error.
Execute_Proc :: #type proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error)

Serve_Error :: enum u8 {
	None,
	Invalid_Limits,
	Invalid_Config, // nil server or identify callback
	Accept_Failed,
	Out_Of_Memory,
	Io,
}

// Binds 127.0.0.1:port (0 selects an ephemeral port) and returns the bound port.
listen :: proc(port: int) -> (listener: net.TCP_Socket, bound: int, err: net.Network_Error) {
	listener, err = net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = port}, 16)
	if err != nil {
		return
	}
	ep, eerr := net.bound_endpoint(listener)
	if eerr != nil {
		net.close(listener)
		return {}, 0, eerr
	}
	return listener, ep.port, nil
}

close_listener :: proc(listener: net.TCP_Socket) {
	net.close(listener)
}

@(private)
Head :: struct {
	method:         string,
	target:         string,
	content_type:   string,
	has_ctype:      bool,
	content_length: u64,
	headers:        []Header,
}

@(private)
Reject :: struct {
	status: int,
	code:   gql.Error_Code,
	limit:  gql.Limit_Kind,
	allow:  bool,
	oom:    bool, // scratch allocation failed; reported as Serve_Error.Out_Of_Memory
}

@(private)
is_tchar :: proc(b: u8) -> bool {
	switch b {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~': return true
	}
	return false
}

@(private)
is_token :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for i in 0 ..< len(s) {
		if !is_tchar(s[i]) {
			return false
		}
	}
	return true
}

@(private)
bad_request :: proc() -> Reject {
	return Reject{status = 400, code = .Bad_Request}
}

@(private)
eq_fold :: proc(a, b: string) -> bool {
	return strings.equal_fold(a, b)
}

// Validates the media type: application/json with optional charset=utf-8.
@(private)
content_type_ok :: proc(v: string) -> bool {
	semi := strings.index_byte(v, ';')
	media := v if semi < 0 else v[:semi]
	if !eq_fold(strings.trim_space(media), "application/json") {
		return false
	}
	if semi < 0 {
		return true
	}
	p := strings.trim_space(v[semi + 1:])
	if strings.index_byte(p, ';') >= 0 {
		return false
	}
	eq := strings.index_byte(p, '=')
	if eq < 0 || !eq_fold(strings.trim_space(p[:eq]), "charset") {
		return false
	}
	val := strings.trim_space(p[eq + 1:])
	if len(val) >= 2 && val[0] == '"' && val[len(val) - 1] == '"' {
		val = val[1:len(val) - 1]
	}
	return eq_fold(val, "utf-8")
}

// Parses a complete header block (without the final blank line).
@(private)
parse_head :: proc(block: string, allocator: mem.Allocator) -> (h: Head, rej: Reject, ok: bool) {
	// Only CRLF line endings.
	for i in 0 ..< len(block) {
		ch := block[i]
		if ch == '\r' {
			if i + 1 >= len(block) || block[i + 1] != '\n' {
				return {}, bad_request(), false
			}
		} else if ch == '\n' {
			if i == 0 || block[i - 1] != '\r' {
				return {}, bad_request(), false
			}
		} else if (ch < 0x20 && ch != '\t') || ch == 0x7f {
			return {}, bad_request(), false
		}
	}
	// No allocation until the header slice: lines are scanned in place.
	request_line := block
	rest := ""
	more := false
	if eol := strings.index(block, "\r\n"); eol >= 0 {
		request_line = block[:eol]
		rest = block[eol + 2:]
		more = true
	}
	sp1 := strings.index_byte(request_line, ' ')
	if sp1 < 0 {
		return {}, bad_request(), false
	}
	sp2 := strings.index_byte(request_line[sp1 + 1:], ' ')
	if sp2 < 0 {
		return {}, bad_request(), false
	}
	method := request_line[:sp1]
	target := request_line[sp1 + 1:][:sp2]
	version := request_line[sp1 + 1:][sp2 + 1:]
	if !is_token(method) || version != "HTTP/1.1" || len(target) == 0 || target[0] != '/' {
		return {}, bad_request(), false
	}
	h.method = method
	h.target = target
	hs, merr := make([dynamic]Header, 0, strings.count(block, "\r\n") + 1, allocator)
	if merr != nil {
		return {}, Reject{status = 500, code = .Internal, oom = true}, false
	}
	have_host, have_cl := false, false
	for more {
		line := rest
		if eol := strings.index(rest, "\r\n"); eol >= 0 {
			line = rest[:eol]
			rest = rest[eol + 2:]
		} else {
			more = false
		}
		if len(line) == 0 || line[0] == ' ' || line[0] == '\t' {
			return {}, bad_request(), false
		}
		colon := strings.index_byte(line, ':')
		if colon <= 0 {
			return {}, bad_request(), false
		}
		name := line[:colon]
		if !is_token(name) {
			return {}, bad_request(), false
		}
		value := strings.trim(line[colon + 1:], " \t")
		if _, aerr := append(&hs, Header{name, value}); aerr != nil {
			return {}, Reject{status = 500, code = .Internal, oom = true}, false
		}
		switch {
		case eq_fold(name, "host"):
			if have_host {
				return {}, bad_request(), false
			}
			have_host = true
		case eq_fold(name, "transfer-encoding"), eq_fold(name, "content-encoding"), eq_fold(name, "expect"):
			return {}, bad_request(), false
		case eq_fold(name, "content-length"):
			if have_cl || len(value) == 0 || len(value) > 19 {
				return {}, bad_request(), false
			}
			for ch in transmute([]u8)value {
				if ch < '0' || ch > '9' {
					return {}, bad_request(), false
				}
			}
			n, nok := strconv.parse_u64_of_base(value, 10)
			if !nok {
				return {}, bad_request(), false
			}
			h.content_length = n
			have_cl = true
		case eq_fold(name, "content-type"):
			if h.has_ctype {
				return {}, bad_request(), false
			}
			h.has_ctype = true
			h.content_type = value
		}
	}
	if !have_host || !have_cl {
		return {}, bad_request(), false
	}
	h.headers = hs[:]
	return h, {}, true
}

@(private)
status_text :: proc(status: int) -> string {
	switch status {
	case 200: return "OK"
	case 400: return "Bad Request"
	case 401: return "Unauthorized"
	case 404: return "Not Found"
	case 405: return "Method Not Allowed"
	case 413: return "Payload Too Large"
	case 415: return "Unsupported Media Type"
	case 500: return "Internal Server Error"
	}
	return "Error"
}

@(private)
send_all :: proc(sock: net.TCP_Socket, data: []byte) -> bool {
	rest := data
	for len(rest) > 0 {
		n, err := net.send_tcp(sock, rest)
		if err != nil || n <= 0 {
			return false
		}
		rest = rest[n:]
	}
	return true
}

@(private)
write_response :: proc(sock: net.TCP_Socket, status: int, body: []byte, allow: bool) -> bool {
	header: [256]byte
	sb := strings.builder_from_bytes(header[:])
	strings.write_string(&sb, "HTTP/1.1 ")
	strings.write_int(&sb, status)
	strings.write_byte(&sb, ' ')
	strings.write_string(&sb, status_text(status))
	strings.write_string(&sb, "\r\nContent-Type: application/json\r\nContent-Length: ")
	strings.write_int(&sb, len(body))
	strings.write_string(&sb, "\r\nConnection: close\r\n")
	if allow {
		strings.write_string(&sb, "Allow: POST\r\n")
	}
	strings.write_string(&sb, "\r\n")
	return send_all(sock, transmute([]byte)strings.to_string(sb)) && send_all(sock, body)
}

@(private)
reject_response :: proc(sock: net.TCP_Socket, rej: Reject) {
	// Fixed bodies are built in a stack buffer, never on the (possibly
	// exhausted) request allocator, so an out-of-memory reply is still valid
	// JSON. The envelope is at most MIN_RESPONSE_BYTES; the rest is growth slack.
	storage: [4096]byte
	stack: mem.Arena
	mem.arena_init(&stack, storage[:])
	resp := gql.error_response(rej.code, rej.limit, mem.arena_allocator(&stack))
	write_response(sock, rej.status, resp.body, rej.allow)
}

// A close with queued request bytes can reset the connection and truncate a
// response already sent. Finish the reply, then discard only data immediately
// available. Bound the work even for a continuously writing peer.
@(private)
finish_connection :: proc(client: net.TCP_Socket) {
	defer net.close(client)
	if net.shutdown(client, .Send) != nil || net.set_blocking(client, false) != nil {
		return
	}
	buf: [8192]byte
	for _ in 0 ..< 32 {
		n, err := net.recv_tcp(client, buf[:])
		if err != nil || n <= 0 {return}
	}
}

// Private adapter running the standard gql.execute_json; the mounted server
// travels as the executor context.
@(private)
execute_standard :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	return gql.execute_json(cast(^gql.Server)ctx, principal, body, limits, allocator)
}

// Accepts one connection, serves at most one request and closes it. Returns
// the HTTP status written (0 when nothing was written). Transport and request
// scratch are released by freeing only: once release starts, nothing is
// allocated or resized through `allocator`.
serve_one :: proc(
	listener: net.TCP_Socket,
	server: ^gql.Server,
	identify: Identify_Proc,
	identify_ctx: rawptr,
	limits: gql.Limits,
	allocator := context.allocator,
) -> (
	status: int,
	err: Serve_Error,
) {
	if server == nil {
		return 0, .Invalid_Config
	}
	return serve_accepted(listener, execute_standard, server, identify, identify_ctx, limits, allocator)
}

// Serves one request using a borrowed, synchronous executor and context.
// Transport scratch is released by freeing only, as for serve_one. The
// executor is responsible for its own allocations.
serve_one_with_executor :: proc(
	listener: net.TCP_Socket,
	execute: Execute_Proc,
	execute_ctx: rawptr,
	identify: Identify_Proc,
	identify_ctx: rawptr,
	limits: gql.Limits,
	allocator := context.allocator,
) -> (
	status: int,
	err: Serve_Error,
) {
	return serve_accepted(listener, execute, execute_ctx, identify, identify_ctx, limits, allocator)
}

// Common path for both entry points: validate configuration and limits, accept,
// set timeouts and finish the connection on every exit.
@(private)
serve_accepted :: proc(
	listener: net.TCP_Socket,
	execute: Execute_Proc,
	execute_ctx: rawptr,
	identify: Identify_Proc,
	identify_ctx: rawptr,
	limits: gql.Limits,
	allocator: mem.Allocator,
) -> (
	status: int,
	err: Serve_Error,
) {
	if execute == nil || identify == nil {
		return 0, .Invalid_Config
	}
	if gql.validate_limits(limits) != .None {
		return 0, .Invalid_Limits
	}
	client, _, aerr := net.accept_tcp(listener)
	if aerr != nil {
		return 0, .Accept_Failed
	}
	defer finish_connection(client)
	net.set_option(client, .Receive_Timeout, IO_TIMEOUT)
	net.set_option(client, .Send_Timeout, IO_TIMEOUT)
	return serve_connection(client, execute, execute_ctx, identify, identify_ctx, limits, allocator)
}

@(private)
serve_connection :: proc(
	client: net.TCP_Socket,
	execute: Execute_Proc,
	execute_ctx: rawptr,
	identify: Identify_Proc,
	identify_ctx: rawptr,
	limits: gql.Limits,
	allocator: mem.Allocator,
) -> (
	status: int,
	err: Serve_Error,
) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, block_allocator = allocator, array_allocator = allocator)
	defer internal.release_dynamic_arena(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)

	reply :: proc(client: net.TCP_Socket, rej: Reject) -> (int, Serve_Error) {
		reject_response(client, rej)
		if rej.oom {
			return rej.status, Serve_Error.Out_Of_Memory
		}
		return rej.status, Serve_Error.None
	}

	// 1. Header block.
	buf: [HEADER_BLOCK_MAX]byte
	filled := 0
	end := -1
	for end < 0 {
		if filled == len(buf) {
			return reply(client, bad_request())
		}
		when RECV_OBSERVER_ENABLED {
			if filled > 0 && recv_observer != nil {
				recv_observer(.Header, filled, len(buf))
			}
		}
		n, rerr := net.recv_tcp(client, buf[filled:])
		if rerr != nil || n <= 0 {
			if filled > 0 {
				return reply(client, bad_request())
			}
			return 0, .Io
		}
		start := max(filled - 3, 0)
		filled += n
		idx := strings.index(string(buf[start:filled]), "\r\n\r\n")
		if idx >= 0 {
			end = start + idx
		}
	}
	block := string(buf[:end])
	head, rej, ok := parse_head(block, scratch)
	if !ok {
		return reply(client, rej)
	}
	leftover := buf[end + 4:filled]

	// 2-4. Target, method, media type.
	if head.target != "/graphql" {
		return reply(client, Reject{status = 404, code = .Bad_Request})
	}
	if head.method != "POST" {
		return reply(client, Reject{status = 405, code = .Bad_Request, allow = true})
	}
	if !head.has_ctype || !content_type_ok(head.content_type) {
		return reply(client, Reject{status = 415, code = .Bad_Request})
	}
	// 5. Body size before allocation.
	if !gql.budget_can_charge(u64(limits.body_bytes), 0, head.content_length) {
		return reply(client, Reject{status = 413, code = .Resource_Limit, limit = .Body_Bytes})
	}
	// 6. Identity before the body is read.
	principal, iok := identify(identify_ctx, head.headers, scratch)
	if !iok {
		return reply(client, Reject{status = 401, code = .Unauthenticated})
	}
	// 7. Exact Content-Length bytes; surplus (pipelined) bytes are ignored.
	want := int(head.content_length)
	// An empty body is never a valid request. Both entry points answer 400
	// BAD_REQUEST (the reply execute_json gives) without calling the executor.
	if want == 0 {
		return reply(client, bad_request())
	}
	body, merr := make([]byte, want, allocator)
	if merr != nil {
		reject_response(client, Reject{status = 500, code = .Internal})
		return 500, .Out_Of_Memory
	}
	defer delete(body, allocator)
	got := min(len(leftover), want)
	copy(body, leftover[:got])
	for got < want {
		when RECV_OBSERVER_ENABLED {
			if recv_observer != nil {
				recv_observer(.Body, got, want)
			}
		}
		n, rerr := net.recv_tcp(client, body[got:])
		if rerr != nil || n <= 0 {
			return reply(client, bad_request())
		}
		got += n
	}
	// 8. Execute and map the outcome.
	resp, xerr := execute(execute_ctx, principal, body, limits, allocator)
	defer gql.destroy_response(&resp, allocator)
	if xerr != .None {
		reject_response(client, Reject{status = 500, code = .Internal})
		if xerr == .Out_Of_Memory {
			return 500, Serve_Error.Out_Of_Memory
		}
		return 500, Serve_Error.Invalid_Limits
	}
	if len(resp.body) > limits.response_bytes {
		reject_response(client, Reject{status = 500, code = .Internal})
		return 500, .None
	}
	st := 200
	switch {
	case resp.code == .Bad_Request && resp.outcome == .Rejected: st = 400
	case resp.code == .Resource_Limit && resp.limit == .Body_Bytes: st = 413
	case resp.code == .Internal && resp.outcome != .Partial: st = 500
	}
	if !write_response(client, st, resp.body, false) {
		return st, .Io
	}
	return st, .None
}

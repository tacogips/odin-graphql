// Package transport serves the graphql package over loopback HTTP/1.1.
// It binds 127.0.0.1 only, handles exactly one request per accepted
// connection and never pipelines.
package transport

import gql ".."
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

Serve_Error :: enum u8 {
	None,
	Invalid_Limits,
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
	parts, _ := strings.split(v, ";", context.temp_allocator)
	if len(parts) == 0 || !eq_fold(strings.trim_space(parts[0]), "application/json") {
		return false
	}
	if len(parts) == 1 {
		return true
	}
	if len(parts) != 2 {
		return false
	}
	p := strings.trim_space(parts[1])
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
	lines, _ := strings.split(block, "\r\n", context.temp_allocator)
	if len(lines) < 1 {
		return {}, bad_request(), false
	}
	rl, _ := strings.split(lines[0], " ", context.temp_allocator)
	if len(rl) != 3 || !is_token(rl[0]) || rl[2] != "HTTP/1.1" || len(rl[1]) == 0 || rl[1][0] != '/' {
		return {}, bad_request(), false
	}
	h.method = rl[0]
	h.target = rl[1]
	hs := make([dynamic]Header, 0, len(lines), allocator)
	have_host, have_cl := false, false
	for line in lines[1:] {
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
		append(&hs, Header{name, value})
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
reject_response :: proc(sock: net.TCP_Socket, rej: Reject, allocator: mem.Allocator) {
	resp := gql.error_response(rej.code, rej.limit, allocator)
	defer gql.destroy_response(&resp, allocator)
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

// Accepts one connection, serves at most one request and closes it. Returns
// the HTTP status written (0 when nothing was written).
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
	return serve_connection(client, server, identify, identify_ctx, limits, allocator)
}

@(private)
serve_connection :: proc(
	client: net.TCP_Socket,
	server: ^gql.Server,
	identify: Identify_Proc,
	identify_ctx: rawptr,
	limits: gql.Limits,
	allocator: mem.Allocator,
) -> (
	status: int,
	err: Serve_Error,
) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)

	reply :: proc(client: net.TCP_Socket, rej: Reject, allocator: mem.Allocator) -> (int, Serve_Error) {
		reject_response(client, rej, allocator)
		return rej.status, .None
	}

	// 1. Header block.
	buf: [HEADER_BLOCK_MAX]byte
	filled := 0
	end := -1
	for end < 0 {
		if filled == len(buf) {
			return reply(client, bad_request(), allocator)
		}
		n, rerr := net.recv_tcp(client, buf[filled:])
		if rerr != nil || n <= 0 {
			if filled > 0 {
				return reply(client, bad_request(), allocator)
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
		return reply(client, rej, allocator)
	}
	leftover := buf[end + 4:filled]

	// 2-4. Target, method, media type.
	if head.target != "/graphql" {
		return reply(client, Reject{status = 404, code = .Bad_Request}, allocator)
	}
	if head.method != "POST" {
		return reply(client, Reject{status = 405, code = .Bad_Request, allow = true}, allocator)
	}
	if !head.has_ctype || !content_type_ok(head.content_type) {
		return reply(client, Reject{status = 415, code = .Bad_Request}, allocator)
	}
	// 5. Body size before allocation.
	if head.content_length > u64(limits.body_bytes) {
		return reply(client, Reject{status = 413, code = .Resource_Limit, limit = .Body_Bytes}, allocator)
	}
	// 6. Identity before the body is read.
	principal, iok := identify(identify_ctx, head.headers, scratch)
	if !iok {
		return reply(client, Reject{status = 401, code = .Unauthenticated}, allocator)
	}
	// 7. Exact Content-Length bytes; surplus (pipelined) bytes are ignored.
	want := int(head.content_length)
	body, merr := make([]byte, want, allocator)
	if merr != nil {
		reject_response(client, Reject{status = 500, code = .Internal}, allocator)
		return 500, .Out_Of_Memory
	}
	defer delete(body, allocator)
	got := min(len(leftover), want)
	copy(body, leftover[:got])
	for got < want {
		n, rerr := net.recv_tcp(client, body[got:])
		if rerr != nil || n <= 0 {
			return reply(client, bad_request(), allocator)
		}
		got += n
	}
	// 8. Execute and map the outcome.
	resp, xerr := gql.execute_json(server, principal, body, limits, allocator)
	if xerr != .None {
		reject_response(client, Reject{status = 500, code = .Internal}, allocator)
		if xerr == .Out_Of_Memory {
			return 500, Serve_Error.Out_Of_Memory
		}
		return 500, Serve_Error.Invalid_Limits
	}
	defer gql.destroy_response(&resp, allocator)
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

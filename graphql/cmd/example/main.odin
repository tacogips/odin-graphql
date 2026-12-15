// Command example mounts a small host-owned schema and serves one real
// loopback HTTP POST /graphql request, printing the exchange. It uses the same
// graphql and graphql/transport packages as the tests.
package main

import gql "../.."
import "../../transport"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:strings"

Host :: struct {
	counter: i64,
}

Principal :: struct {
	name: string,
}

// Identity is host policy: here every loopback caller maps to one principal.
identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	return ctx, true
}

authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	if principal == nil {
		return .Deny
	}
	return .Allow
}

resolve :: proc(
	host, principal: rawptr,
	kind: gql.Op_Kind,
	field: string,
	args: gql.Value,
	arena: mem.Allocator,
) -> (
	gql.Value,
	gql.Resolver_Error,
) {
	h := cast(^Host)host
	switch field {
	case "greeting":
		name, _ := gql.value_get(args, "name")
		text := strings.concatenate({"hello ", name.s}, arena)
		return gql.v_str(text), .None
	case "bump":
		by, _ := gql.value_get(args, "by")
		h.counter += by.i
		return gql.v_int(h.counter), .None
	}
	return {}, .Failed
}

main :: proc() {
	host := Host{}
	principal := Principal{"demo"}
	schema := gql.Schema {
		queries = []gql.Root {
			{
				name = "greeting",
				args = []gql.Input_Field{{name = "name", type = gql.ty("String"), default = gql.v_str("world"), has_default = true}},
				result = gql.ty_nn("String"),
				resolve = resolve,
			},
		},
		mutations = []gql.Root {
			{
				name = "bump",
				args = []gql.Input_Field{{name = "by", type = gql.ty("Int"), default = gql.v_int(1), has_default = true}},
				result = gql.ty_nn("Int"),
				resolve = resolve,
			},
		},
	}
	limits := gql.default_limits()
	server, merr := gql.mount(schema, authorize, &host, limits)
	if merr != .None {
		fmt.eprintln("mount failed:", merr)
		os.exit(1)
	}
	listener, port, lerr := transport.listen(0)
	if lerr != nil {
		fmt.eprintln("listen failed:", lerr)
		os.exit(1)
	}
	defer transport.close_listener(listener)

	// A real TCP client. The kernel completes the connection before accept, so
	// one thread can send, serve and read.
	client, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
	if derr != nil {
		fmt.eprintln("dial failed:", derr)
		os.exit(1)
	}
	defer net.close(client)
	payload := `{"query":"mutation { a: bump(by: 2) b: bump }","operationName":null}`
	req := fmt.aprintf(
		"POST /graphql HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s",
		len(payload),
		payload,
	)
	defer delete(req)
	net.send_tcp(client, transmute([]byte)req)

	status, serr := transport.serve_one(listener, &server, identify, &principal, limits)
	if serr != .None {
		fmt.eprintln("serve failed:", serr)
		os.exit(1)
	}
	reply := make([dynamic]byte)
	defer delete(reply)
	chunk: [1024]byte
	for {
		n, rerr := net.recv_tcp(client, chunk[:])
		if rerr != nil || n <= 0 {
			break
		}
		append(&reply, ..chunk[:n])
	}
	fmt.printf("status %d\n%s\n", status, string(reply[:]))
	if status != 200 || host.counter != 3 {
		os.exit(1)
	}
}

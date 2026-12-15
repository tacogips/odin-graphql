// External consumer tests for graphql and graphql/transport. Schemas, policy
// logs, resolver logs and expected bytes are handwritten here and do not
// depend on the parser, planner or encoder under test.
package tests

import gql ".."
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

Host :: struct {
	policy:     [dynamic]string,
	calls:      [dynamic]string,
	read_grant: bool,
	run_grant:  bool,
	counter:    i64,
}

host_make :: proc() -> Host {
	// Policy and resolver calls are recorded beyond the request arena lifetime.
	return Host{
		policy = make([dynamic]string, 0, 8),
		calls = make([dynamic]string, 0, 8),
		read_grant = true,
		run_grant = true,
	}
}

host_destroy :: proc(h: ^Host) {
	for s in h.policy {delete(s)}
	for s in h.calls {delete(s)}
	delete(h.policy)
	delete(h.calls)
}

host_reset :: proc(h: ^Host) {
	for s in h.policy {delete(s)}
	for s in h.calls {delete(s)}
	clear(&h.policy)
	clear(&h.calls)
	h.counter = 0
}

authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	h := cast(^Host)host
	append(&h.policy, fmt.aprintf("%v:%s", kind, field, allocator = h.policy.allocator))
	if principal == nil {
		return .Deny
	}
	switch field {
	case "plugin":
		if !h.read_grant {return .Deny}
	case "runPluginAction":
		if !h.run_grant {return .Deny}
	}
	if id, ok := gql.value_get(args, "id"); ok && id.kind == .String && id.s != "fixture" {
		return .Deny
	}
	return .Allow
}

obj :: proc(fields: ..gql.Field_Value) -> gql.Value {
	f := make([]gql.Field_Value, len(fields), context.temp_allocator)
	copy(f, fields)
	return gql.v_obj(f)
}

fv :: proc(name: string, v: gql.Value) -> gql.Field_Value {
	return gql.Field_Value{name, v}
}

list :: proc(items: ..gql.Value) -> gql.Value {
	f := make([]gql.Value, len(items), context.temp_allocator)
	copy(f, items)
	return gql.v_list(f)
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
	append(&h.calls, fmt.aprintf("%v:%s", kind, field, allocator = h.calls.allocator))
	switch field {
	case "plugin":
		id, _ := gql.value_get(args, "id")
		return obj(fv("id", id), fv("secret", gql.v_str("hidden"))), .None
	case "runPluginAction":
		return obj(fv("accepted", gql.v_bool(true)), fv("secret", gql.v_str("hidden"))), .None
	case "item":
		return obj(fv("id", gql.v_str("7")), fv("label", gql.v_str("L"))), .None
	case "next":
		if kind == .Mutation {
			by, _ := gql.value_get(args, "by")
			h.counter += by.i
			return gql.v_int(h.counter), .None
		}
		return gql.v_int(-1), .None
	case "exportWorkflowDefinition":
		input, _ := gql.value_get(args, "input")
		w, _ := gql.value_get(input, "writeToSource")
		files := list(obj(fv("path", gql.v_str("a")), fv("content", gql.v_str("x")), fv("mode", gql.v_int(7))))
		return obj(fv("files", files), fv("wroteToSource", w), fv("meta", gql.v_str("extra"))), .None
	case "workflowDefinitionHistory":
		limit, _ := gql.value_get(args, "limit")
		all := [3]gql.Value {
			obj(fv("actor", gql.v_str("u1")), fv("reason", gql.v_str("r1")), fv("operation", gql.v_str("save")), fv("retained", gql.v_bool(true))),
			obj(fv("actor", gql.v_str("u2")), fv("reason", gql.v_null()), fv("operation", gql.v_str("edit")), fv("retained", gql.v_bool(false))),
			obj(fv("actor", gql.v_str("u3")), fv("reason", gql.v_str("r3")), fv("operation", gql.v_str("del")), fv("retained", gql.v_bool(true))),
		}
		n := min(int(limit.i), 3)
		out := make([]gql.Value, n, context.temp_allocator)
		copy(out, all[:n])
		return gql.v_list(out), .None
	case "rows":
		return list(obj(fv("n", gql.v_int(1))), obj()), .None
	case "echo":
		v, _ := gql.value_get(args, "v")
		return v, .None
	case "boom", "boomNN":
		return {}, .Failed
	case "badNN":
		return gql.v_str("not an int"), .None // wrong shape for a non-null Int
	case "bad":
		return gql.v_int(5), .None // wrong shape for a list result
	case "pair":
		return obj(fv("a", gql.v_int(1)), fv("b", gql.v_null())), .None
	case "big":
		n := make([]gql.Value, 50, context.temp_allocator)
		for i in 0 ..< 50 {n[i] = gql.v_int(i64(i))}
		return gql.v_list(n), .None
	case "text":
		return gql.v_str("\"\\\n\t\x01é"), .None
	case "color":
		return gql.v_int(1), .None
	}
	return {}, .Failed
}

// The shared fixture schema covering cases A through D.
schema_types := [?]gql.Type_Def {
	{name = "Plugin", kind = .Object, fields = {{"id", gql.ty("String")}}},
	{name = "RunResult", kind = .Object, fields = {{"accepted", gql.ty("Boolean")}}},
	{name = "Item", kind = .Object, fields = {{"id", gql.ty("ID")}, {"label", gql.ty("String")}}},
	{name = "File", kind = .Object, fields = {{"path", gql.ty("String")}, {"content", gql.ty("String")}}},
	{name = "Export", kind = .Object, fields = {{"files", gql.ty_nn_list_nn_items("File")}, {"wroteToSource", gql.ty("Boolean")}}},
	{
		name = "History",
		kind = .Object,
		fields = {{"actor", gql.ty("String")}, {"reason", gql.ty("String")}, {"operation", gql.ty("String")}, {"retained", gql.ty("Boolean")}},
	},
	{name = "Row", kind = .Object, fields = {{"n", gql.ty_nn("Int")}}},
	{name = "Pair", kind = .Object, fields = {{"a", gql.ty("Int")}, {"b", gql.ty("Int")}}},
	{
		name = "ExportInput",
		kind = .Input_Object,
		inputs = {
			{name = "workflowName", type = gql.ty("String")},
			{name = "writeToSource", type = gql.ty("Boolean"), default = {kind = .Bool, b = false}, has_default = true},
		},
	},
	{name = "Color", kind = .Enum, values = {"RED", "GREEN"}},
}

schema_queries := [?]gql.Root {
	{name = "plugin", args = {{name = "id", type = gql.ty("String")}}, result = gql.ty("Plugin"), resolve = resolve},
	{name = "item", result = gql.ty("Item"), resolve = resolve},
	{name = "next", result = gql.ty("Int"), resolve = resolve},
	{
		name = "workflowDefinitionHistory",
		args = {{name = "workflowName", type = gql.ty("String")}, {name = "limit", type = gql.ty("Int")}},
		result = gql.ty_list("History"),
		resolve = resolve,
	},
	{name = "rows", result = gql.ty_list_nn_items("Row"), resolve = resolve},
	{name = "echo", args = {{name = "v", type = gql.ty("JSON")}}, result = gql.ty("JSON"), resolve = resolve},
	{name = "boom", result = gql.ty("Int"), resolve = resolve},
	{name = "boomNN", result = gql.ty_nn("Int"), resolve = resolve},
	{name = "badNN", result = gql.ty_nn("Int"), resolve = resolve},
	{name = "bad", result = gql.ty_list("Int"), resolve = resolve},
	{name = "big", result = gql.ty_list("Int"), resolve = resolve},
	{name = "pair", result = gql.ty("Pair"), resolve = resolve},
	{name = "text", result = gql.ty("String"), resolve = resolve},
	{
		name = "color",
		args = {{name = "c", type = gql.ty("Color")}, {name = "i", type = gql.ty("Int")}, {name = "l", type = gql.ty_list("String")}},
		result = gql.ty("Int"),
		resolve = resolve,
	},
}

schema_mutations := [?]gql.Root {
	{
		name = "runPluginAction",
		args = {{name = "id", type = gql.ty("String")}, {name = "action", type = gql.ty("String")}, {name = "workflow", type = gql.ty("String")}},
		result = gql.ty("RunResult"),
		resolve = resolve,
	},
	{name = "exportWorkflowDefinition", args = {{name = "input", type = gql.ty("ExportInput")}}, result = gql.ty("Export"), resolve = resolve},
	{name = "next", args = {{name = "by", type = gql.ty("Int"), default = {kind = .Int, i = 1}, has_default = true}}, result = gql.ty("Int"), resolve = resolve},
}

make_schema :: proc(with_mutations := true) -> gql.Schema {
	s := gql.Schema {
		types   = schema_types[:],
		queries = schema_queries[:],
	}
	if with_mutations {
		s.mutations = schema_mutations[:]
	}
	return s
}

Fixture :: struct {
	host:   Host,
	server: gql.Server,
}

// Builds the fixture for one test. The host must not move after mount.
fixture_init :: proc(t: ^testing.T, f: ^Fixture, with_mutations := true, limits := gql.DEFAULT_LIMITS) -> bool {
	f.host = host_make()
	err: gql.Config_Error
	f.server, err = gql.mount(make_schema(with_mutations), authorize, &f.host, limits)
	testing.expect_value(t, err, gql.Config_Error.None)
	return err == .None
}

principal_token: int

// Runs one request through execute_json and returns the body (a temp string).
run :: proc(t: ^testing.T, f: ^Fixture, body: string, limits := gql.DEFAULT_LIMITS) -> (string, gql.Response) {
	resp, err := gql.execute_json(&f.server, &principal_token, transmute([]byte)body, limits)
	testing.expect_value(t, err, gql.Exec_Error.None)
	text := strings.clone(string(resp.body), context.temp_allocator)
	meta := resp
	meta.body = nil
	gql.destroy_response(&resp, context.allocator)
	return text, meta
}

expect_body :: proc(t: ^testing.T, f: ^Fixture, body, want: string, limits := gql.DEFAULT_LIMITS, loc := #caller_location) -> gql.Response {
	got, resp := run(t, f, body, limits)
	testing.expectf(t, got == want, "body mismatch\n got:  %s\n want: %s", got, want, loc = loc)
	return resp
}

rejected :: proc(code: string, limit := "") -> string {
	if limit != "" {
		return fmt.tprintf("%s%s%s%s%s%s%s", `{"errors":[{"message":"`, message_for(code), `","extensions":{"code":"`, code, `","limit":"`, limit, `"}}]}`)
	}
	return fmt.tprintf("%s%s%s%s%s", `{"errors":[{"message":"`, message_for(code), `","extensions":{"code":"`, code, `"}}]}`)
}

message_for :: proc(code: string) -> string {
	switch code {
	case "BAD_REQUEST": return "Malformed request"
	case "UNAUTHENTICATED": return "Authentication required"
	case "SYNTAX": return "Syntax error"
	case "UNSUPPORTED": return "Unsupported GraphQL feature"
	case "OPERATION_SELECTION": return "Operation selection failed"
	case "UNKNOWN_FIELD": return "Unknown field"
	case "VALIDATION": return "Validation failed"
	case "COERCION": return "Value coercion failed"
	case "FORBIDDEN": return "Forbidden"
	case "RESOURCE_LIMIT": return "Resource limit exceeded"
	case "RESOLVER": return "Resolver failed"
	case "INTERNAL": return "Internal error"
	}
	return "?"
}

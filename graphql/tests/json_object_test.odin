// External consumer tests for opt-in object scalars. Schemas, the policy and
// resolver log and all expected bytes are handwritten.
package tests

import gql ".."
import "../transport"
import "core:math"
import "core:mem"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:testing"

// Fixed storage keeps the log outside every allocator under test. Writes past
// the end are dropped.
Obj_Host :: struct {
	log:      [4096]byte,
	used:     int,
	calls:    int,
	deny:     string,
	override: bool,
	result:   gql.Value,
	failure:  gql.Resolver_Error, // returned with the override
}

obj_log :: proc(h: ^Obj_Host, parts: ..string) {
	for p in parts {
		h.used += copy(h.log[h.used:], p)
	}
}

obj_render :: proc(h: ^Obj_Host, v: gql.Value) {
	buf: [32]byte
	switch v.kind {
	case .Absent: obj_log(h, "absent")
	case .Null: obj_log(h, "null")
	case .Bool: obj_log(h, v.b ? "true" : "false")
	case .Int: obj_log(h, strconv.write_int(buf[:], v.i, 10))
	case .Float: obj_log(h, "float")
	case .String: obj_log(h, `"`, v.s, `"`)
	case .Enum: obj_log(h, "enum:", v.s)
	case .List:
		obj_log(h, "[")
		for it, i in v.items {
			if i > 0 {obj_log(h, ",")}
			obj_render(h, it)
		}
		obj_log(h, "]")
	case .Object:
		obj_log(h, "{")
		for f, i in v.fields {
			if i > 0 {obj_log(h, ",")}
			obj_log(h, f.name, ":")
			obj_render(h, f.value)
		}
		obj_log(h, "}")
	}
}

obj_reset :: proc(h: ^Obj_Host) {
	h.used = 0
	h.calls = 0
}

obj_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	h := cast(^Obj_Host)host
	obj_log(h, "?", field, ";")
	return field == h.deny ? .Deny : .Allow
}

// Echoes the argument `v`, answers registry mutations with their definition, or
// returns the override.
obj_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	h := cast(^Obj_Host)host
	h.calls += 1
	obj_log(h, "!", field)
	obj_render(h, args)
	obj_log(h, ";")
	if h.override {
		return h.result, h.failure
	}
	switch field {
	case "registerMutableWorkflow", "updateMutableWorkflow":
		input, _ := gql.value_get(args, "input")
		definition, _ := gql.value_get(input, "definition")
		workflow := obj(fv("originId", gql.v_str("origin")), fv("definitionRevision", gql.v_str("rev")), fv("definition", definition))
		return obj(fv("accepted", gql.v_bool(true)), fv("workflow", workflow)), .None
	}
	v, _ := gql.value_get(args, "v")
	return v, .None
}

obj_types := [?]gql.Type_Def {
	{name = "JSONObject", kind = .JSON_Object},
	{name = "MetadataObject", kind = .JSON_Object},
	{name = "Scope", kind = .Enum, values = {"USER"}},
	{
		name = "Target",
		kind = .Input_Object,
		inputs = {{name = "workflowId", type = gql.ty_nn("String")}, {name = "scope", type = gql.ty("Scope")}, {name = "originId", type = gql.ty("String")}},
	},
	{name = "RegisterInput", kind = .Input_Object, inputs = {{name = "definition", type = gql.ty_nn("JSONObject")}, {name = "overwrite", type = gql.ty("Boolean")}}},
	{
		name = "UpdateInput",
		kind = .Input_Object,
		inputs = {{name = "target", type = gql.ty_nn("Target")}, {name = "definition", type = gql.ty_nn("JSONObject")}, {name = "expectedDefinitionRevision", type = gql.ty("String")}},
	},
	{
		name = "Options",
		kind = .Input_Object,
		inputs = {
			{name = "d", type = gql.ty("JSONObject"), default = {kind = .Object, fields = {{"from", {kind = .String, s = "field"}}}}, has_default = true},
			{name = "m", type = gql.ty("MetadataObject")},
		},
	},
	{name = "Issue", kind = .Object, fields = {{"code", gql.ty("String")}}},
	{name = "Workflow", kind = .Object, fields = {{"originId", gql.ty("String")}, {"definitionRevision", gql.ty("String")}, {"definition", gql.ty("JSONObject")}}},
	{name = "Accepted", kind = .Object, fields = {{"accepted", gql.ty_nn("Boolean")}, {"workflow", gql.ty("Workflow")}, {"errors", gql.ty_list_nn_items("Issue")}}},
}

obj_queries := [?]gql.Root {
	{name = "one", args = {{name = "v", type = gql.ty("JSONObject")}}, result = gql.ty("JSONObject"), resolve = obj_resolve},
	{name = "meta", args = {{name = "v", type = gql.ty("MetadataObject")}}, result = gql.ty("MetadataObject"), resolve = obj_resolve},
	{name = "must", args = {{name = "v", type = gql.ty_nn("JSONObject")}}, result = gql.ty_nn("JSONObject"), resolve = obj_resolve},
	// [[JSONObject!]!]
	{name = "grid", args = {{name = "v", type = {"JSONObject", {.List, .Non_Null, .List, .Non_Null}}}}, result = {"JSONObject", {.List, .Non_Null, .List, .Non_Null}}, resolve = obj_resolve},
	{name = "items", args = {{name = "v", type = gql.ty_list("JSONObject")}}, result = gql.ty_list("JSONObject"), resolve = obj_resolve},
	{
		name = "defaulted",
		args = {{name = "v", type = gql.ty("JSONObject"), default = {kind = .Object, fields = {{"from", {kind = .String, s = "arg"}}}}, has_default = true}},
		result = gql.ty("JSONObject"),
		resolve = obj_resolve,
	},
	{name = "options", args = {{name = "v", type = gql.ty("Options")}}, result = gql.ty("JSON"), resolve = obj_resolve},
	{name = "json", args = {{name = "v", type = gql.ty("JSON")}}, result = gql.ty("JSON"), resolve = obj_resolve},
	{name = "target", args = {{name = "v", type = gql.ty("Target")}}, result = gql.ty("JSON"), resolve = obj_resolve},
}

obj_mutations := [?]gql.Root {
	{name = "registerMutableWorkflow", args = {{name = "input", type = gql.ty_nn("RegisterInput")}}, result = gql.ty("Accepted"), resolve = obj_resolve},
	{name = "updateMutableWorkflow", args = {{name = "input", type = gql.ty_nn("UpdateInput")}}, result = gql.ty("Accepted"), resolve = obj_resolve},
}

obj_schema :: proc() -> gql.Schema {
	return {types = obj_types[:], queries = obj_queries[:], mutations = obj_mutations[:]}
}

// The host and fixture must not move after mount.
obj_mount :: proc(t: ^testing.T, h: ^Obj_Host, f: ^Fixture) -> bool {
	err: gql.Config_Error
	f.server, err = gql.mount(obj_schema(), obj_authorize, h, gql.default_limits())
	testing.expect_value(t, err, gql.Config_Error.None)
	return err == .None
}

Obj_Case :: struct {
	name, body, want: string,
	calls:            int,
}

obj_check :: proc(t: ^testing.T, h: ^Obj_Host, f: ^Fixture, c: Obj_Case, limits := gql.DEFAULT_LIMITS) {
	obj_reset(h)
	got, _ := run(t, f, c.body, limits)
	testing.expectf(t, got == c.want, "%s: body %s", c.name, got)
	testing.expectf(t, h.calls == c.calls, "%s: resolver calls %d", c.name, h.calls)
}

obj_internal :: proc(path: string) -> string {
	return strings.concatenate({`{"message":"Internal error","path":[`, path, `],"extensions":{"code":"INTERNAL"}}`}, context.temp_allocator)
}

obj_exhausted :: proc(limit: string) -> string {
	return strings.concatenate({`{"data":null,"errors":[{"message":"Resource limit exceeded","extensions":{"code":"RESOURCE_LIMIT","limit":"`, limit, `"}}]}`}, context.temp_allocator)
}

// ---------------------------------------------------------------------------
// Mount
// ---------------------------------------------------------------------------

obj_mount_error :: proc(types: []gql.Type_Def, roots: []gql.Root, limits := gql.DEFAULT_LIMITS) -> gql.Config_Error {
	h: Obj_Host
	_, err := gql.mount({types = types, queries = roots}, obj_authorize, &h, limits)
	return err
}

@(test)
object_scalar_declarations :: proc(t: ^testing.T) {
	roots := [?]gql.Root{{name = "one", result = gql.ty("JSONObject"), resolve = obj_resolve}}
	Declaration :: struct {
		name:  string,
		types: []gql.Type_Def,
		want:  gql.Config_Error,
	}
	cases := [?]Declaration {
		{"plain", {{name = "JSONObject", kind = .JSON_Object}}, .None},
		{"with fields", {{name = "JSONObject", kind = .JSON_Object, fields = {{"a", gql.ty("Int")}}}}, .Bad_Type_Ref},
		{"with inputs", {{name = "JSONObject", kind = .JSON_Object, inputs = {{name = "a", type = gql.ty("Int")}}}}, .Bad_Type_Ref},
		{"with values", {{name = "JSONObject", kind = .JSON_Object, values = {"A"}}}, .Bad_Type_Ref},
		{"builtin name", {{name = "JSON", kind = .JSON_Object}}, .Reserved_Name},
		{"reserved prefix", {{name = "__Object", kind = .JSON_Object}}, .Reserved_Name},
		{"duplicate", {{name = "JSONObject", kind = .JSON_Object}, {name = "JSONObject", kind = .JSON_Object}}, .Duplicate},
		{"unregistered", {}, .Bad_Type_Ref},
		{"other case", {{name = "JsonObject", kind = .JSON_Object}}, .Bad_Type_Ref},
	}
	for c in cases {
		got := obj_mount_error(c.types, roots[:])
		testing.expectf(t, got == c.want, "%s: %v want %v", c.name, got, c.want)
	}
}

@(test)
object_scalar_host_defaults :: proc(t: ^testing.T) {
	invalid := [1]byte{0xff}
	bad := string(invalid[:])
	one := gql.v_int(1)
	Default :: struct {
		name:  string,
		value: gql.Value,
		want:  gql.Config_Error,
	}
	cases := [?]Default {
		{"empty object", obj(), .None},
		{"null", gql.v_null(), .None},
		{"string", gql.v_str("{}"), .Bad_Default},
		{"list", list(), .Bad_Default},
		{"number", one, .Bad_Default},
		{"enum", gql.v_enum("A"), .Bad_Default},
		{"duplicate key", obj(fv("a", one), fv("a", one)), .Bad_Default},
		{"nested duplicate key", obj(fv("a", list(obj(fv("b", one), fv("b", one))))), .Bad_Default},
		{"key encoding", obj(fv(bad, one)), .Bad_Default},
		{"string encoding", obj(fv("a", gql.v_str(bad))), .Bad_Default},
		{"enum encoding", obj(fv("a", list(gql.v_enum(bad)))), .Bad_Default},
		{"nan", obj(fv("a", gql.v_float(math.nan_f64()))), .Bad_Default},
		{"infinity", obj(fv("a", list(gql.v_float(math.inf_f64(1))))), .Bad_Default},
	}
	types := [?]gql.Type_Def{{name = "JSONObject", kind = .JSON_Object}}
	for c in cases {
		argument := [?]gql.Root {
			{name = "one", args = {{name = "v", type = gql.ty("JSONObject"), default = c.value, has_default = true}}, result = gql.ty("Int"), resolve = obj_resolve},
		}
		got := obj_mount_error(types[:], argument[:])
		testing.expectf(t, got == c.want, "argument %s: %v want %v", c.name, got, c.want)
		member := [?]gql.Type_Def {
			{name = "JSONObject", kind = .JSON_Object},
			{name = "In", kind = .Input_Object, inputs = {{name = "d", type = gql.ty("JSONObject"), default = c.value, has_default = true}}},
		}
		roots := [?]gql.Root{{name = "one", args = {{name = "v", type = gql.ty("In")}}, result = gql.ty("Int"), resolve = obj_resolve}}
		got = obj_mount_error(member[:], roots[:])
		testing.expectf(t, got == c.want, "input field %s: %v want %v", c.name, got, c.want)
	}
	wide := [?]gql.Root {
		{name = "one", args = {{name = "v", type = gql.ty("JSONObject"), default = obj(fv("a", one), fv("b", one)), has_default = true}}, result = gql.ty("Int"), resolve = obj_resolve},
	}
	limits := gql.default_limits()
	limits.container_entries = 2
	testing.expect_value(t, obj_mount_error(types[:], wide[:], limits), gql.Config_Error.None)
	limits.container_entries = 1
	testing.expect_value(t, obj_mount_error(types[:], wide[:], limits), gql.Config_Error.Bad_Default)
}

// The same names keep their conventional meaning in schemas that do not opt in.
@(test)
object_scalar_names_stay_conventional :: proc(t: ^testing.T) {
	types := [?]gql.Type_Def {
		{name = "JSONObject", kind = .Input_Object, inputs = {{name = "a", type = gql.ty("Int")}}},
		{name = "MetadataObject", kind = .Object, fields = {{"a", gql.ty("Int")}}},
	}
	roots := [?]gql.Root{{name = "c", args = {{name = "v", type = gql.ty("JSONObject")}}, result = gql.ty("MetadataObject"), resolve = obj_resolve}}
	h: Obj_Host
	f: Fixture
	err: gql.Config_Error
	f.server, err = gql.mount({types = types[:], queries = roots[:]}, obj_authorize, &h, gql.default_limits())
	testing.expect_value(t, err, gql.Config_Error.None)
	if err != .None {return}
	cases := [?]Obj_Case {
		{"typed input and object", `{"query":"query($v: JSONObject) { c(v: $v) { a } }","variables":{"v":{"a":1}}}`, `{"data":{"c":{"a":1}}}`, 1},
		{"unknown input member", `{"query":"{ c(v: {b: 1}) { a } }"}`, rejected("VALIDATION"), 0},
		{"object still needs a selection", `{"query":"{ c(v: {a: 1}) }"}`, rejected("VALIDATION"), 0},
	}
	for c in cases {
		obj_check(t, &h, &f, c)
	}
	enums := [?]gql.Type_Def{{name = "JSONObject", kind = .Enum, values = {"A"}}}
	enum_roots := [?]gql.Root{{name = "c", args = {{name = "v", type = gql.ty("JSONObject")}}, result = gql.ty("JSONObject"), resolve = obj_resolve}}
	f.server, err = gql.mount({types = enums[:], queries = enum_roots[:]}, obj_authorize, &h, gql.default_limits())
	testing.expect_value(t, err, gql.Config_Error.None)
	if err != .None {return}
	obj_check(t, &h, &f, {"enum", `{"query":"{ c(v: A) }"}`, `{"data":{"c":"A"}}`, 1})
	obj_check(t, &h, &f, {"enum refuses object", `{"query":"{ c(v: {}) }"}`, rejected("COERCION"), 0})

	swapped := [?]gql.Type_Def {
		{name = "JSONObject", kind = .Object, fields = {{"a", gql.ty("Int")}}},
		{name = "MetadataObject", kind = .Input_Object, inputs = {{name = "a", type = gql.ty("Int")}}},
	}
	swapped_roots := [?]gql.Root{{name = "c", args = {{name = "v", type = gql.ty("MetadataObject")}}, result = gql.ty("JSONObject"), resolve = obj_resolve}}
	f.server, err = gql.mount({types = swapped[:], queries = swapped_roots[:]}, obj_authorize, &h, gql.default_limits())
	testing.expect_value(t, err, gql.Config_Error.None)
	if err != .None {return}
	obj_check(t, &h, &f, {"swapped names", `{"query":"{ c(v: {a: 1}) { a } }"}`, `{"data":{"c":{"a":1}}}`, 1})

	omitted := [?]gql.Root{{name = "c", args = {{name = "v", type = gql.ty("JSON")}}, result = gql.ty("JSON"), resolve = obj_resolve}}
	f.server, err = gql.mount({queries = omitted[:]}, obj_authorize, &h, gql.default_limits())
	testing.expect_value(t, err, gql.Config_Error.None)
	if err != .None {return}
	obj_check(t, &h, &f, {"omitted name", `{"query":"query($v: JSONObject) { c(v: $v) }"}`, rejected("VALIDATION"), 0})
}

// ---------------------------------------------------------------------------
// Historical client documents
// ---------------------------------------------------------------------------

OBJ_REGISTRY :: `{"query":"mutation Registry($definition: JSONObject!) { registerMutableWorkflow(input: {definition: $definition, overwrite: true}) { accepted } }","variables":{"definition":{"nodes":[{"id":"node","prompt":{"$rielaRetain":"opaque-fixture"}}]}}}`
OBJ_REGISTRY_REPLY :: `{"data":{"registerMutableWorkflow":{"accepted":true}}}`
OBJ_REGISTRY_REFUSED :: `{"query":"mutation Registry($definition: JSONObject!) { registerMutableWorkflow(input: {definition: $definition, overwrite: true}) { accepted } }","variables":{"definition":"{}"}}`

@(test)
object_scalar_registry_documents :: proc(t: ^testing.T) {
	h: Obj_Host
	f: Fixture
	if !obj_mount(t, &h, &f) {return}

	obj_check(t, &h, &f, {"registry", OBJ_REGISTRY, OBJ_REGISTRY_REPLY, 1})
	testing.expect_value(
		t,
		string(h.log[:h.used]),
		`?registerMutableWorkflow;!registerMutableWorkflow{input:{definition:{nodes:[{id:"node",prompt:{$rielaRetain:"opaque-fixture"}}]},overwrite:true}};`,
	)
	obj_reset(&h)
	resp, err := gql.execute_single_json(&f.server, &principal_token, transmute([]byte)string(OBJ_REGISTRY), gql.default_limits())
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect_value(t, string(resp.body), OBJ_REGISTRY_REPLY)
	testing.expect_value(t, h.calls, 1)
	gql.destroy_response(&resp, context.allocator)
	obj_check(t, &h, &f, {"string definition", OBJ_REGISTRY_REFUSED, rejected("COERCION"), 0})
	testing.expect_value(t, h.used, 0)

	obj_check(t, &h, &f, {
		"register returning the definition",
		`{"query":"mutation($d:JSONObject!){registerMutableWorkflow(input:{definition:$d}){accepted workflow{originId definitionRevision definition} errors{code}}}","variables":{"d":{"id":"sample","nodes":[]}}}`,
		`{"data":{"registerMutableWorkflow":{"accepted":true,"workflow":{"originId":"origin","definitionRevision":"rev","definition":{"id":"sample","nodes":[]}},"errors":null}}}`,
		1,
	})
	obj_check(t, &h, &f, {
		"update",
		`{"query":"mutation($origin:String!,$revision:String!,$d:JSONObject!){updateMutableWorkflow(input:{target:{workflowId:\"sample\",scope:USER,originId:$origin},definition:$d,expectedDefinitionRevision:$revision}){accepted workflow{definitionRevision definition} errors{code}}}","variables":{"origin":"o","revision":"r","d":{"description":"updated"}}}`,
		`{"data":{"updateMutableWorkflow":{"accepted":true,"workflow":{"definitionRevision":"rev","definition":{"description":"updated"}},"errors":null}}}`,
		1,
	})
	testing.expect_value(
		t,
		string(h.log[:h.used]),
		`?updateMutableWorkflow;!updateMutableWorkflow{input:{target:{workflowId:"sample",scope:enum:USER,originId:"o"},definition:{description:"updated"},expectedDefinitionRevision:"r"}};`,
	)
}

@(test)
object_scalar_loopback :: proc(t: ^testing.T) {
	h: Obj_Host
	f: Fixture
	if !obj_mount(t, &h, &f) {return}
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)
	strict := Strict_Executor_Context{server = &f.server}
	Exchange :: struct {
		body, want, status: string,
		calls:              int,
	}
	cases := [?]Exchange {
		{OBJ_REGISTRY, OBJ_REGISTRY_REPLY, "HTTP/1.1 200 OK\r\n", 1},
		{OBJ_REGISTRY_REFUSED, rejected("COERCION"), "HTTP/1.1 200 OK\r\n", 0},
		{`{"query":"{ one(v: {}) }","variables":{"a":{"k":1,"\u006b":2}}}`, rejected("BAD_REQUEST"), "HTTP/1.1 400 ", 0},
	}
	for use_strict in ([2]bool{false, true}) {
		for c in cases {
			obj_reset(&h)
			client, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.port})
			testing.expect(t, derr == nil)
			if derr != nil {return}
			net.send_tcp(client, transmute([]byte)post(c.body))
			serr: transport.Serve_Error
			if use_strict {
				_, serr = transport.serve_one_with_executor(r.listener, strict_transport_executor, &strict, identify, &r.identity, gql.default_limits())
			} else {
				_, serr = transport.serve_one(r.listener, &f.server, identify, &r.identity, gql.default_limits())
			}
			testing.expect_value(t, serr, transport.Serve_Error.None)
			reply := make([dynamic]byte, context.temp_allocator)
			chunk: [2048]byte
			for {
				n, recv_err := net.recv_tcp(client, chunk[:])
				if recv_err != nil || n <= 0 {break}
				append(&reply, ..chunk[:n])
			}
			net.close(client)
			head, body := split_reply(t, string(reply[:]))
			testing.expectf(t, strings.has_prefix(head, c.status), "strict=%v: head %q", use_strict, head)
			testing.expect_value(t, body, c.want)
			testing.expect_value(t, h.calls, c.calls)
		}
	}
}

// ---------------------------------------------------------------------------
// Input positions
// ---------------------------------------------------------------------------

@(test)
object_scalar_inputs :: proc(t: ^testing.T) {
	h: Obj_Host
	f: Fixture
	if !obj_mount(t, &h, &f) {return}
	cases := [?]Obj_Case {
		{"literal", `{"query":"{ one(v: {b: RED, a: [1, null, {}, []], c: \"é\"}) }"}`, `{"data":{"one":{"b":"RED","a":[1,null,{},[]],"c":"é"}}}`, 1},
		{"empty literal", `{"query":"{ one(v: {}) }"}`, `{"data":{"one":{}}}`, 1},
		{"direct variable", `{"query":"query($v: JSONObject) { one(v: $v) }","variables":{"v":{"x y":"\u00e9","n":null}}}`, `{"data":{"one":{"x y":"é","n":null}}}`, 1},
		{"second registration", `{"query":"query($v: MetadataObject) { meta(v: $v) }","variables":{"v":{"k":true}}}`, `{"data":{"meta":{"k":true}}}`, 1},
		{"JSON inside a literal", `{"query":"query($v: JSON) { one(v: {a: $v}) }","variables":{"v":[1]}}`, `{"data":{"one":{"a":[1]}}}`, 1},
		{"absent", `{"query":"query($v: JSONObject) { one(v: $v) }"}`, `{"data":{"one":null}}`, 1},
		{"explicit null", `{"query":"query($v: JSONObject) { one(v: $v) }","variables":{"v":null}}`, `{"data":{"one":null}}`, 1},
		{"argument default", `{"query":"{ defaulted }"}`, `{"data":{"defaulted":{"from":"arg"}}}`, 1},
		{"omitted variable uses argument default", `{"query":"query($v: JSONObject) { defaulted(v: $v) }"}`, `{"data":{"defaulted":{"from":"arg"}}}`, 1},
		{"variable default", `{"query":"query($v: JSONObject = {from: \"var\"}) { defaulted(v: $v) }"}`, `{"data":{"defaulted":{"from":"var"}}}`, 1},
		{"override", `{"query":"query($v: JSONObject = {from: \"var\"}) { defaulted(v: $v) }","variables":{"v":{}}}`, `{"data":{"defaulted":{}}}`, 1},
		{"null suppresses defaults", `{"query":"query($v: JSONObject = {from: \"var\"}) { defaulted(v: $v) }","variables":{"v":null}}`, `{"data":{"defaulted":null}}`, 1},
		{"invalid overridden default", `{"query":"query($v: JSONObject = 1) { one(v: $v) }","variables":{"v":{}}}`, rejected("COERCION"), 0},
		{"input field default", `{"query":"{ options(v: {}) }"}`, `{"data":{"options":{"d":{"from":"field"}}}}`, 1},
		{"input field null", `{"query":"{ options(v: {d: null}) }"}`, `{"data":{"options":{"d":null}}}`, 1},
		{"whole input variable", `{"query":"query($i: Options) { options(v: $i) }","variables":{"i":{"m":{"k":1}}}}`, `{"data":{"options":{"d":{"from":"field"},"m":{"k":1}}}}`, 1},
		{"whole input invalid member", `{"query":"query($i: Options) { options(v: $i) }","variables":{"i":{"m":[]}}}`, rejected("COERCION"), 0},
		{"nested variable default", `{"query":"query($d: JSONObject = {from: \"var\"}) { options(v: {d: $d}) }"}`, `{"data":{"options":{"d":{"from":"var"}}}}`, 1},
		{"absent nested variable", `{"query":"query($d: JSONObject) { options(v: {d: $d}) }"}`, `{"data":{"options":{"d":{"from":"field"}}}}`, 1},
		{"omitted required", `{"query":"{ must }"}`, rejected("COERCION"), 0},
		{"null required", `{"query":"{ must(v: null) }"}`, rejected("COERCION"), 0},
		{"omitted required variable", `{"query":"query($v: JSONObject!) { must(v: $v) }"}`, rejected("COERCION"), 0},
		{"null required variable", `{"query":"query($v: JSONObject!) { must(v: $v) }","variables":{"v":null}}`, rejected("COERCION"), 0},
		{"null through a defaulted variable", `{"query":"query($v: JSONObject = {}) { must(v: $v) }","variables":{"v":null}}`, rejected("COERCION"), 0},
		{"nullable variable", `{"query":"query($v: JSONObject) { must(v: $v) }"}`, rejected("VALIDATION"), 0},
		{"singleton grid", `{"query":"{ grid(v: {a: 1}) }"}`, `{"data":{"grid":[[{"a":1}]]}}`, 1},
		{"mixed grid", `{"query":"{ grid(v: [{}, [{b: 2}]]) }"}`, `{"data":{"grid":[[{}],[{"b":2}]]}}`, 1},
		{"grid variable", `{"query":"query($v: [[JSONObject!]!]) { grid(v: $v) }","variables":{"v":[{"a":1}]}}`, `{"data":{"grid":[[{"a":1}]]}}`, 1},
		{"embedded variable", `{"query":"query($o: JSONObject!) { grid(v: [[$o]]) }","variables":{"o":{"a":1}}}`, `{"data":{"grid":[[{"a":1}]]}}`, 1},
		{"grid null item", `{"query":"{ grid(v: [[null]]) }"}`, rejected("COERCION"), 0},
		{"nullable items", `{"query":"{ items(v: [{}, null]) }"}`, `{"data":{"items":[{},null]}}`, 1},
		{"invalid item", `{"query":"{ items(v: [{}, 1]) }"}`, rejected("COERCION"), 0},
		{"literal string", `{"query":"{ one(v: \"{}\") }"}`, rejected("COERCION"), 0},
		{"literal list", `{"query":"{ one(v: []) }"}`, rejected("COERCION"), 0},
		{"literal int", `{"query":"{ one(v: 1) }"}`, rejected("COERCION"), 0},
		{"literal float", `{"query":"{ one(v: 1.5) }"}`, rejected("COERCION"), 0},
		{"literal bool", `{"query":"{ one(v: true) }"}`, rejected("COERCION"), 0},
		{"literal enum", `{"query":"{ one(v: RED) }"}`, rejected("COERCION"), 0},
		{"wire string", `{"query":"query($v: JSONObject) { one(v: $v) }","variables":{"v":"{}"}}`, rejected("COERCION"), 0},
		{"wire list", `{"query":"query($v: JSONObject) { one(v: $v) }","variables":{"v":[{}]}}`, rejected("COERCION"), 0},
		{"wire number", `{"query":"query($v: JSONObject) { one(v: $v) }","variables":{"v":7}}`, rejected("COERCION"), 0},
		{"wire bool", `{"query":"query($v: JSONObject) { one(v: $v) }","variables":{"v":false}}`, rejected("COERCION"), 0},
	}
	for c in cases {
		obj_check(t, &h, &f, c)
	}
}

// Nothing is authorized or resolved when any part of the document is invalid.
@(test)
object_scalar_static_rejections :: proc(t: ^testing.T) {
	h: Obj_Host
	f: Fixture
	if !obj_mount(t, &h, &f) {return}
	validation := [?]string {
		`{"query":"query($v: MetadataObject) { one(v: $v) }"}`,
		`{"query":"query($v: JSONObject) { meta(v: $v) }"}`,
		`{"query":"query($v: JSON) { one(v: $v) }"}`,
		`{"query":"query($v: JSONObject) { json(v: $v) }"}`,
		`{"query":"query($v: Target) { one(v: $v) }"}`,
		`{"query":"query($v: JSONObject) { target(v: $v) }"}`,
		`{"query":"query($v: JSONObject) { grid(v: $v) }"}`,
		`{"query":"query($v: [JSONObject]) { one(v: $v) }"}`,
		`{"query":"query($v: JSONObject) { one(v: {a: $v}) }"}`,
		`{"query":"query($v: WorkflowJsonObject) { one(v: $v) }"}`,
		`{"query":"query($v: JsonObject) { one(v: $v) }"}`,
		`{"query":"{ one { a } }"}`,
		`{"query":"{ ...F } fragment F on JSONObject { a }"}`,
		`{"query":"{ ... on JSONObject { a } }"}`,
		`{"query":"{ one(v: {a: 1, a: 2}) }"}`,
		`{"query":"{ one(v: {a: [{b: 1, b: 2}]}) }"}`,
		`{"query":"{ one(v: {a: 1}) one(v: {a: 2}) }"}`,
	}
	for body in validation {
		obj_check(t, &h, &f, {body, body, rejected("VALIDATION"), 0})
		testing.expectf(t, h.used == 0, "%s: callbacks ran", body)
	}
	later := [?]Obj_Case {
		{"later root", `{"query":"{ one(v: {}) meta(v: 1) }"}`, rejected("COERCION"), 0},
		{"skipped root", `{"query":"{ one(v: {}) meta(v: 1) @skip(if: true) }"}`, rejected("COERCION"), 0},
		{"unselected operation", `{"query":"query A { one(v: {}) } query B { meta(v: []) }","operationName":"A"}`, rejected("COERCION"), 0},
		{"later mutation", `{"query":"query A { one(v: {}) } mutation B { registerMutableWorkflow(input: {definition: 1}) { accepted } }","operationName":"A"}`, rejected("COERCION"), 0},
		{"duplicate decoded key", `{"query":"query($v: JSONObject) { one(v: $v) }","variables":{"v":{"a":1,"\u0061":2}}}`, rejected("BAD_REQUEST"), 0},
		{"nested duplicate key", `{"query":"query($v: JSONObject) { one(v: $v) }","variables":{"v":{"a":[{"b":1,"b":2}]}}}`, rejected("BAD_REQUEST"), 0},
		{"lone surrogate", `{"query":"query($v: JSONObject) { one(v: $v) }","variables":{"v":{"a":"\ud800"}}}`, rejected("BAD_REQUEST"), 0},
		{"non-finite number", `{"query":"query($v: JSONObject) { one(v: $v) }","variables":{"v":{"a":1e999}}}`, rejected("BAD_REQUEST"), 0},
	}
	for c in later {
		obj_check(t, &h, &f, c)
		testing.expectf(t, h.used == 0, "%s: callbacks ran", c.name)
	}
	invalid := [1]byte{0xff}
	for parts in ([2][2]string{{`{"query":"{ one(v: {a: 1}) }","variables":{"`, `":1}}`}, {`{"query":"{ one(v: {a: \"`, `\"}) }"}`}}) {
		body := strings.concatenate({parts[0], string(invalid[:]), parts[1]}, context.temp_allocator)
		obj_check(t, &h, &f, {"encoding", body, rejected("BAD_REQUEST"), 0})
	}
}

@(test)
object_scalar_merging_and_policy :: proc(t: ^testing.T) {
	h: Obj_Host
	f: Fixture
	if !obj_mount(t, &h, &f) {return}
	Policy :: struct {
		using c: Obj_Case,
		log:     string,
	}
	cases := [?]Policy {
		{{"equal merge", `{"query":"{ one(v: {a: 1, b: 2}) ...F } fragment F on Query { one(v: {b: 2, a: 1}) }"}`, `{"data":{"one":{"a":1,"b":2}}}`, 1}, `?one;!one{v:{a:1,b:2}};`},
		{{"skipped first", `{"query":"{ one(v: {}) @skip(if: true) meta(v: {}) }"}`, `{"data":{"meta":{}}}`, 1}, `?meta;?one;!meta{v:{}};`},
		{{"aliases", `{"query":"{ a: one(v: {}) b: meta(v: {m: 1}) }"}`, `{"data":{"a":{},"b":{"m":1}}}`, 2}, `?one;?meta;!one{v:{}};!meta{v:{m:1}};`},
	}
	for c in cases {
		obj_check(t, &h, &f, c.c)
		testing.expectf(t, string(h.log[:h.used]) == c.log, "%s: log %s", c.name, string(h.log[:h.used]))
	}
	h.deny = "meta"
	obj_check(t, &h, &f, {"denied later root", `{"query":"{ one(v: {}) meta(v: {}) }"}`, rejected("FORBIDDEN"), 0})
	h.deny = ""
	strict := [?]string {
		`{"query":"{ one(v: {}) one(v: {}) }"}`,
		`{"query":"{ a: one(v: {}) }"}`,
		`{"query":"{ one(v: {}) meta(v: {}) @skip(if: true) }"}`,
		`{"query":"{ one(v: {}) ...F @skip(if: true) } fragment F on Query { x: one(v: {}) }"}`,
	}
	for body in strict {
		obj_reset(&h)
		resp, err := gql.execute_single_json(&f.server, &principal_token, transmute([]byte)body, gql.default_limits())
		testing.expect_value(t, err, gql.Exec_Error.None)
		testing.expect_value(t, string(resp.body), rejected("VALIDATION"))
		testing.expectf(t, h.calls == 0, "%s: resolver calls %d", body, h.calls)
		gql.destroy_response(&resp, context.allocator)
	}
}

// ---------------------------------------------------------------------------
// Result positions
// ---------------------------------------------------------------------------

@(test)
object_scalar_outputs :: proc(t: ^testing.T) {
	h: Obj_Host
	f: Fixture
	if !obj_mount(t, &h, &f) {return}
	h.override = true
	invalid := [1]byte{0xff}
	bad := string(invalid[:])
	one := gql.v_int(1)
	refused := [?]gql.Value {
		gql.v_str("{}"),
		list(),
		one,
		gql.v_enum("A"),
		obj(fv("a", one), fv("a", one)),
		obj(fv("a", list(obj(fv("b", one), fv("b", one))))),
		obj(fv(bad, one)),
		obj(fv("a", gql.v_str(bad))),
		obj(fv("a", gql.v_float(math.nan_f64()))),
		obj(fv("a", list(gql.v_float(math.inf_f64(-1))))),
	}
	nulled := strings.concatenate({`{"data":{"one":null},"errors":[`, obj_internal(`"one"`), `]}`}, context.temp_allocator)
	for value, i in refused {
		h.result = value
		obj_reset(&h)
		got, resp := run(t, &f, `{"query":"{ one }"}`)
		testing.expectf(t, got == nulled, "value %d: body %s", i, got)
		testing.expect_value(t, resp.outcome, gql.Outcome.Partial)
		testing.expect_value(t, resp.code, gql.Error_Code.Internal)
		testing.expect_value(t, h.calls, 1)
	}

	h.result = obj(fv("a b", gql.v_enum("RED")), fv("l", list()))
	obj_check(t, &h, &f, {"opaque members", `{"query":"{ one }"}`, `{"data":{"one":{"a b":"RED","l":[]}}}`, 1})

	h.result = gql.v_str("x")
	siblings := strings.concatenate({`{"data":{"one":null,"meta":null},"errors":[`, obj_internal(`"one"`), `,`, obj_internal(`"meta"`), `]}`}, context.temp_allocator)
	obj_check(t, &h, &f, {"siblings continue", `{"query":"{ one meta }"}`, siblings, 2})
	terminal := strings.concatenate({`{"data":null,"errors":[`, obj_internal(`"x"`), `]}`}, context.temp_allocator)
	obj_check(t, &h, &f, {"non-null root stops dispatch", `{"query":"{ x: must(v: {}) one }"}`, terminal, 1})

	h.result = list(obj(), gql.v_str("s"), obj())
	indexed := strings.concatenate({`{"data":{"items":[{},null,{}]},"errors":[`, obj_internal(`"items",1`), `]}`}, context.temp_allocator)
	obj_check(t, &h, &f, {"list index", `{"query":"{ items }"}`, indexed, 1})

	h.result = list(list(obj()), list(one))
	bubbled := strings.concatenate({`{"data":{"grid":null},"errors":[`, obj_internal(`"grid",1,0`), `]}`}, context.temp_allocator)
	obj_check(t, &h, &f, {"bubble through lists", `{"query":"{ grid }"}`, bubbled, 1})

	h.result = obj(fv("accepted", gql.v_bool(true)), fv("workflow", obj(fv("definition", list()))))
	nested := strings.concatenate(
		{`{"data":{"registerMutableWorkflow":{"accepted":true,"workflow":{"definition":null}}},"errors":[`, obj_internal(`"registerMutableWorkflow","workflow","definition"`), `]}`},
		context.temp_allocator,
	)
	obj_check(t, &h, &f, {"object member", `{"query":"mutation { registerMutableWorkflow(input: {definition: {}}) { accepted workflow { definition } } }"}`, nested, 1})

	// A callback error keeps its own code and the value is not inspected.
	h.result = gql.v_str("ignored")
	h.failure = .Failed
	failed := `{"data":{"one":null},"errors":[{"message":"Resolver failed","path":["one"],"extensions":{"code":"RESOLVER"}}]}`
	obj_check(t, &h, &f, {"resolver error", `{"query":"{ one }"}`, failed, 1})
}

// ---------------------------------------------------------------------------
// Budgets and allocation failure
// ---------------------------------------------------------------------------

@(test)
object_scalar_budgets :: proc(t: ^testing.T) {
	h: Obj_Host
	f: Fixture
	if !obj_mount(t, &h, &f) {return}
	flat :: `{"query":"query($v: JSONObject) { one(v: $v) }","variables":{"v":{"a":1,"b":2}}}`
	flat_reply :: `{"data":{"one":{"a":1,"b":2}}}`
	deep :: `{"query":"query($v: JSONObject) { one(v: $v) }","variables":{"v":{"a":{"b":1}}}}`
	deep_reply :: `{"data":{"one":{"a":{"b":1}}}}`

	limits := gql.default_limits()
	limits.input_value_nodes = 3
	obj_check(t, &h, &f, {"input nodes", flat, flat_reply, 1}, limits)
	limits.input_value_nodes = 2
	obj_check(t, &h, &f, {"input nodes over", flat, rejected("RESOURCE_LIMIT", "input_value_nodes"), 0}, limits)

	limits = gql.default_limits()
	limits.depth = 3
	obj_check(t, &h, &f, {"depth", deep, deep_reply, 1}, limits)
	limits.depth = 2
	obj_check(t, &h, &f, {"depth over", deep, rejected("RESOURCE_LIMIT", "depth"), 0}, limits)

	limits = gql.default_limits()
	limits.container_entries = 2
	obj_check(t, &h, &f, {"width", flat, flat_reply, 1}, limits)
	limits.container_entries = 1
	obj_check(t, &h, &f, {"width over", flat, rejected("RESOURCE_LIMIT", "container_entries"), 0}, limits)

	limits = gql.default_limits()
	limits.result_nodes = 3
	obj_check(t, &h, &f, {"result nodes", flat, flat_reply, 1}, limits)
	limits.result_nodes = 2
	obj_check(t, &h, &f, {"result nodes over", flat, obj_exhausted("result_nodes"), 1}, limits)

	limits = gql.default_limits()
	limits.projected_nodes = 3
	obj_check(t, &h, &f, {"projected nodes", flat, flat_reply, 1}, limits)
	limits.projected_nodes = 2
	obj_check(t, &h, &f, {"projected nodes over", flat, obj_exhausted("projected_nodes"), 1}, limits)

	// Wire object and member, two literal lists, then the embedded copy of both.
	embedded :: `{"query":"query($o: JSONObject!) { grid(v: [[$o]]) }","variables":{"o":{"a":1}}}`
	// Literal object and member, then one implicit wrapper per list level.
	wrapped :: `{"query":"{ grid(v: {a: 1}) }"}`
	grid_reply :: `{"data":{"grid":[[{"a":1}]]}}`
	limits = gql.default_limits()
	limits.input_value_nodes = 6
	obj_check(t, &h, &f, {"embedded copy", embedded, grid_reply, 1}, limits)
	limits.input_value_nodes = 5
	obj_check(t, &h, &f, {"embedded copy over", embedded, rejected("RESOURCE_LIMIT", "input_value_nodes"), 0}, limits)
	limits.input_value_nodes = 4
	obj_check(t, &h, &f, {"implicit wrappers", wrapped, grid_reply, 1}, limits)
	limits.input_value_nodes = 3
	obj_check(t, &h, &f, {"implicit wrappers over", wrapped, rejected("RESOURCE_LIMIT", "input_value_nodes"), 0}, limits)

	// The applied default is an object and one member.
	limits.input_value_nodes = 2
	obj_check(t, &h, &f, {"applied default", `{"query":"{ defaulted }"}`, `{"data":{"defaulted":{"from":"arg"}}}`, 1}, limits)
	limits.input_value_nodes = 1
	obj_check(t, &h, &f, {"applied default over", `{"query":"{ defaulted }"}`, rejected("RESOURCE_LIMIT", "input_value_nodes"), 0}, limits)

	// `{"data":{"one":{"s":""}}}` is 25 bytes, so 487 more fill 512 exactly.
	h.override = true
	limits = gql.default_limits()
	limits.response_bytes = gql.MIN_RESPONSE_BYTES
	text := strings.repeat("s", gql.MIN_RESPONSE_BYTES - 25, context.temp_allocator)
	h.result = obj(fv("s", gql.v_str(text)))
	full := strings.concatenate({`{"data":{"one":{"s":"`, text, `"}}}`}, context.temp_allocator)
	obj_check(t, &h, &f, {"response bytes", `{"query":"{ one }"}`, full, 1}, limits)
	h.result = obj(fv("s", gql.v_str(strings.concatenate({text, "s"}, context.temp_allocator))))
	obj_check(t, &h, &f, {"response bytes over", `{"query":"{ one x: meta }"}`, obj_exhausted("response_bytes"), 1}, limits)
}

@(test)
object_scalar_allocation_failures :: proc(t: ^testing.T) {
	h: Obj_Host
	f: Fixture
	if !obj_mount(t, &h, &f) {return}
	sweep_oom(t, &f, OBJ_REGISTRY)
	sweep_oom(t, &f, `{"query":"query($o: JSONObject = {a: [1]}) { grid(v: [[$o]]) options(v: {}) defaulted }"}`)
	h.override = true
	h.result = obj(fv("a", gql.v_int(1)), fv("a", gql.v_int(2)))
	sweep_oom(t, &f, `{"query":"{ one }"}`)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)
	completed := false
	for n in 0 ..< 5000 {
		fa := Fail_Alloc{backing = mem.tracking_allocator(&track), left = n}
		server: gql.Server
		err: gql.Config_Error
		{
			context.allocator = {procedure = fail_alloc_proc, data = &fa}
			server, err = gql.mount(obj_schema(), obj_authorize, &h, gql.default_limits())
		}
		testing.expect_value(t, fa.failed, err != .None)
		if err != .None {
			testing.expect_value(t, err, gql.Config_Error.Out_Of_Memory)
			testing.expect(t, server.authorize == nil)
		} else {
			testing.expect(t, server.authorize != nil)
		}
		testing.expectf(t, len(track.allocation_map) == 0, "mount n=%d: %d leaked allocations", n, len(track.allocation_map))
		testing.expect_value(t, len(track.bad_free_array), 0)
		if !fa.failed {
			completed = true
			break
		}
	}
	testing.expect(t, completed, "mount sweep did not reach a failure-free run")
}

@(test)
object_scalar_loopback_allocation_failures :: proc(t: ^testing.T) {
	h: Obj_Host
	f: Fixture
	if !obj_mount(t, &h, &f) {return}
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)
	request := post(OBJ_REGISTRY)
	completed := false
	for n in 0 ..< 5000 {
		fa := Fail_Alloc{backing = mem.tracking_allocator(&track), left = n}
		client, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.port})
		testing.expect(t, derr == nil)
		if derr != nil {return}
		net.send_tcp(client, transmute([]byte)request)
		status, serr := transport.serve_one(r.listener, &f.server, identify, &r.identity, gql.default_limits(), {procedure = fail_alloc_proc, data = &fa})
		testing.expectf(t, len(track.allocation_map) == 0, "n=%d: %d leaked allocations", n, len(track.allocation_map))
		testing.expect_value(t, len(track.bad_free_array), 0)
		reply := make([dynamic]byte, context.temp_allocator)
		chunk: [2048]byte
		for {
			got, recv_err := net.recv_tcp(client, chunk[:])
			if recv_err != nil || got <= 0 {break}
			append(&reply, ..chunk[:got])
		}
		head, body := split_reply(t, string(reply[:]))
		expect_status_line(t, head, status)
		testing.expect_value(t, fa.failed, serr != .None)
		if fa.failed {
			testing.expect_value(t, status, 500)
			testing.expect_value(t, serr, transport.Serve_Error.Out_Of_Memory)
			testing.expect_value(t, body, rejected("INTERNAL"))
		} else {
			testing.expect_value(t, status, 200)
			testing.expect_value(t, body, OBJ_REGISTRY_REPLY)
			completed = true
		}
		net.close(client)
		if completed {break}
	}
	testing.expect(t, completed, "transport sweep did not reach a failure-free run")
}

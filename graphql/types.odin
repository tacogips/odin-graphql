package graphql

import "core:mem"

// ---------------------------------------------------------------------------
// Values
// ---------------------------------------------------------------------------

Op_Kind :: enum u8 {
	Query,
	Mutation,
}

Value_Kind :: enum u8 {
	Absent,
	Null,
	Bool,
	Int,
	Float,
	String,
	Enum,
	List,
	Object,
}

// One tagged value. Objects are ordered; no map iteration is ever observable.
Value :: struct {
	kind:   Value_Kind,
	b:      bool,
	// Engine metadata for input lists. True only for a wrapper made by
	// singleton coercion. Ignored by equality, serialization and output.
	implicit_list: bool,
	i:      i64,
	f:      f64,
	s:      string, // String and Enum payload
	items:  []Value, // List payload
	fields: []Field_Value, // Object payload
}

Field_Value :: struct {
	name:  string,
	value: Value,
}

v_null :: proc() -> Value {return Value{kind = .Null}}
v_bool :: proc(b: bool) -> Value {return Value{kind = .Bool, b = b}}
v_int :: proc(i: i64) -> Value {return Value{kind = .Int, i = i}}
v_float :: proc(f: f64) -> Value {return Value{kind = .Float, f = f}}
v_str :: proc(s: string) -> Value {return Value{kind = .String, s = s}}
v_enum :: proc(s: string) -> Value {return Value{kind = .Enum, s = s}}
v_list :: proc(items: []Value) -> Value {return Value{kind = .List, items = items}}
v_obj :: proc(fields: []Field_Value) -> Value {return Value{kind = .Object, fields = fields}}

// Reports whether `v` is an input list wrapper created by automatic singleton
// coercion. Explicit lists, empty lists and non-lists report false.
list_was_implicit :: proc(v: Value) -> bool {
	return v.kind == .List && v.implicit_list
}

// Looks up an object member by name.
value_get :: proc(v: Value, name: string) -> (Value, bool) {
	if v.kind != .Object {
		return {}, false
	}
	for f in v.fields {
		if f.name == name {
			return f.value, true
		}
	}
	return {}, false
}

// ---------------------------------------------------------------------------
// Schema
// ---------------------------------------------------------------------------

// Type wrappers, outermost first. `[Int!]!` is name "Int" with
// wrap {.Non_Null, .List, .Non_Null}.
Wrapper :: enum u8 {
	Non_Null,
	List,
}

Type_Ref :: struct {
	name: string,
	wrap: []Wrapper,
}

@(private)
WRAP_NN := [1]Wrapper{.Non_Null}
@(private)
WRAP_L := [1]Wrapper{.List}
@(private)
WRAP_NN_L := [2]Wrapper{.Non_Null, .List}
@(private)
WRAP_L_NN := [2]Wrapper{.List, .Non_Null}
@(private)
WRAP_NN_L_NN := [3]Wrapper{.Non_Null, .List, .Non_Null}

ty :: proc "contextless" (name: string) -> Type_Ref {return Type_Ref{name, nil}}
ty_nn :: proc "contextless" (name: string) -> Type_Ref {return Type_Ref{name, WRAP_NN[:]}}
ty_list :: proc "contextless" (name: string) -> Type_Ref {return Type_Ref{name, WRAP_L[:]}} // [T]
ty_list_nn_items :: proc "contextless" (name: string) -> Type_Ref {return Type_Ref{name, WRAP_L_NN[:]}} // [T!]
ty_nn_list :: proc "contextless" (name: string) -> Type_Ref {return Type_Ref{name, WRAP_NN_L[:]}} // [T]!
ty_nn_list_nn_items :: proc "contextless" (name: string) -> Type_Ref {return Type_Ref{name, WRAP_NN_L_NN[:]}} // [T!]!

Type_Kind :: enum u8 {
	Object,
	Input_Object,
	Enum,
	// Opt-in scalar whose non-null value is an opaque JSON object. The Type_Def
	// supplies the name and carries no fields, inputs or values.
	JSON_Object,
}

// Output member of an Object type. Object members take no arguments.
Field_Def :: struct {
	name: string,
	type: Type_Ref,
}

// Argument or input-object member with an optional constant default.
Input_Field :: struct {
	name:        string,
	type:        Type_Ref,
	default:     Value,
	has_default: bool,
}

Type_Def :: struct {
	name:   string,
	kind:   Type_Kind,
	fields: []Field_Def, // Object
	inputs: []Input_Field, // Input_Object
	values: []string, // Enum
}

Authorize_Proc :: #type proc(host, principal: rawptr, kind: Op_Kind, field: string, args: Value) -> Decision
Resolve_Proc :: #type proc(
	host, principal: rawptr,
	kind: Op_Kind,
	field: string,
	args: Value,
	arena: mem.Allocator,
) -> (
	Value,
	Resolver_Error,
)

Root :: struct {
	name:    string,
	args:    []Input_Field,
	result:  Type_Ref,
	resolve: Resolve_Proc,
}

Schema :: struct {
	types:     []Type_Def,
	queries:   []Root,
	mutations: []Root,
}

Decision :: enum u8 {
	Deny,
	Allow,
	Error,
}

Resolver_Error :: enum u8 {
	None,
	Failed,
}

// ---------------------------------------------------------------------------
// Limits, errors and responses
// ---------------------------------------------------------------------------

Limit_Kind :: enum u8 {
	None,
	Body_Bytes,
	Document_Bytes,
	Tokens,
	Depth,
	Container_Entries,
	Input_Value_Nodes,
	Selections,
	Aliases,
	Root_Fields,
	Fragment_Expansions,
	Result_Nodes,
	Projected_Nodes,
	Response_Bytes,
}

limit_name :: proc(k: Limit_Kind) -> string {
	switch k {
	case .None: return ""
	case .Body_Bytes: return "body_bytes"
	case .Document_Bytes: return "document_bytes"
	case .Tokens: return "tokens"
	case .Depth: return "depth"
	case .Container_Entries: return "container_entries"
	case .Input_Value_Nodes: return "input_value_nodes"
	case .Selections: return "selections"
	case .Aliases: return "aliases"
	case .Root_Fields: return "root_fields"
	case .Fragment_Expansions: return "fragment_expansions"
	case .Result_Nodes: return "result_nodes"
	case .Projected_Nodes: return "projected_nodes"
	case .Response_Bytes: return "response_bytes"
	}
	return ""
}

Limits :: struct {
	body_bytes:          int,
	document_bytes:      int,
	tokens:              int,
	depth:               int,
	container_entries:   int,
	input_value_nodes:   int,
	selections:          int,
	aliases:             int,
	root_fields:         int,
	fragment_expansions: int,
	result_nodes:        int,
	projected_nodes:     int,
	response_bytes:      int,
}

// Smallest response_bytes that can hold every fixed failure envelope.
MIN_RESPONSE_BYTES :: 512
MAX_LIMIT :: 1 << 30
MAX_DEPTH_LIMIT :: 256

default_limits :: proc() -> Limits {return DEFAULT_LIMITS}

DEFAULT_LIMITS :: Limits {
	body_bytes = 2097152,
	document_bytes = 262144,
	tokens = 20000,
	depth = 32,
	container_entries = 1000,
	input_value_nodes = 10000,
	selections = 1000,
	aliases = 256,
	root_fields = 64,
	fragment_expansions = 1000,
	result_nodes = 10000,
	projected_nodes = 10000,
	response_bytes = 2097152,
}

Config_Error :: enum u8 {
	None,
	Invalid_Limits,
	No_Authorize,
	No_Query_Roots,
	Missing_Resolver,
	Bad_Name,
	Reserved_Name,
	Duplicate,
	Empty_Type,
	Bad_Enum_Value,
	Bad_Type_Ref,
	Position_Mismatch,
	Bad_Default,
	Input_Cycle,
	Out_Of_Memory,
}

Exec_Error :: enum u8 {
	None,
	Invalid_Limits,
	Out_Of_Memory,
}

// Typed public error codes (extensions.code).
Error_Code :: enum u8 {
	None,
	Bad_Request,
	Unauthenticated,
	Syntax,
	Unsupported,
	Operation_Selection,
	Unknown_Field,
	Validation,
	Coercion,
	Forbidden,
	Resource_Limit,
	Resolver,
	Internal,
}

error_code_name :: proc(c: Error_Code) -> string {
	switch c {
	case .None: return ""
	case .Bad_Request: return "BAD_REQUEST"
	case .Unauthenticated: return "UNAUTHENTICATED"
	case .Syntax: return "SYNTAX"
	case .Unsupported: return "UNSUPPORTED"
	case .Operation_Selection: return "OPERATION_SELECTION"
	case .Unknown_Field: return "UNKNOWN_FIELD"
	case .Validation: return "VALIDATION"
	case .Coercion: return "COERCION"
	case .Forbidden: return "FORBIDDEN"
	case .Resource_Limit: return "RESOURCE_LIMIT"
	case .Resolver: return "RESOLVER"
	case .Internal: return "INTERNAL"
	}
	return ""
}

Outcome :: enum u8 {
	Data, // data only, no errors
	Partial, // data plus errors
	Rejected, // errors only; no data member
	Failed, // terminal failure after execution started ("data":null)
}

// Owns `body`; release with destroy_response exactly once.
Response :: struct {
	body:    []byte,
	outcome: Outcome,
	code:    Error_Code, // first error's code
	limit:   Limit_Kind, // set when code == .Resource_Limit
}

destroy_response :: proc(r: ^Response, allocator: mem.Allocator) {
	delete(r.body, allocator)
	r^ = {}
}

// Fixed public messages. Never echo request-controlled text.
error_message :: proc(c: Error_Code) -> string {
	switch c {
	case .None: return ""
	case .Bad_Request: return "Malformed request"
	case .Unauthenticated: return "Authentication required"
	case .Syntax: return "Syntax error"
	case .Unsupported: return "Unsupported GraphQL feature"
	case .Operation_Selection: return "Operation selection failed"
	case .Unknown_Field: return "Unknown field"
	case .Validation: return "Validation failed"
	case .Coercion: return "Value coercion failed"
	case .Forbidden: return "Forbidden"
	case .Resource_Limit: return "Resource limit exceeded"
	case .Resolver: return "Resolver failed"
	case .Internal: return "Internal error"
	}
	return ""
}

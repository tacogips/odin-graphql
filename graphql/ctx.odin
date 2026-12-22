package graphql

import "core:mem"
import "internal"

// Arena block size, and the size from which an allocation is made out-of-band
// (a separate caller allocation). Neither is an alignment.
@(private)
REQUEST_BLOCK_SIZE :: 16 * 1024
@(private)
REQUEST_OUT_BAND_SIZE :: 64

// Request arena: a dynamic arena over the caller's allocator that records
// allocation failure in a sticky flag so deep helpers can bail out without
// threading error returns through every append.
@(private)
Req_Arena :: struct {
	arena:   mem.Dynamic_Arena,
	backing: mem.Allocator, // the caller's allocator; host callbacks run under it
	oom:     bool,
}

@(private)
req_arena_proc :: proc(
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
	r := cast(^Req_Arena)data
	if r.oom {
		return nil, .Out_Of_Memory
	}
	b, err := mem.dynamic_arena_allocator_proc(&r.arena, mode, size, align, old, old_size, loc)
	if err == .Out_Of_Memory {
		r.oom = true
	}
	return b, err
}

@(private)
req_arena_init :: proc(r: ^Req_Arena, backing: mem.Allocator) {
	r^ = {}
	r.backing = backing
	mem.dynamic_arena_init(
		&r.arena,
		block_allocator = backing,
		array_allocator = backing,
		block_size = REQUEST_BLOCK_SIZE,
		out_band_size = REQUEST_OUT_BAND_SIZE,
	)
}

@(private)
req_arena_destroy :: proc(r: ^Req_Arena) {
	internal.release_dynamic_arena(&r.arena)
}

@(private)
req_arena_allocator :: proc(r: ^Req_Arena) -> mem.Allocator {
	return mem.Allocator{procedure = req_arena_proc, data = r}
}

// Host callbacks must not inherit the request arena as context.allocator:
// whatever a host retains (logs, caches) would otherwise live in memory that is
// released when the request ends. They run under the caller's allocator; the
// arena is handed to resolvers explicitly.
@(private)
call_authorize :: proc(c: ^Ctx, srv: ^Server, principal: rawptr, kind: Op_Kind, field: string, args: Value) -> Decision {
	context.allocator = c.arena.backing
	return srv.authorize(srv.host, principal, kind, field, args)
}

@(private)
call_resolve :: proc(c: ^Ctx, srv: ^Server, principal: rawptr, root: ^Root, kind: Op_Kind, field: string, args: Value) -> (Value, Resolver_Error) {
	arena := req_arena_allocator(c.arena)
	context.allocator = c.arena.backing
	return root.resolve(srv.host, principal, kind, field, args, arena)
}

// Cumulative counters. Each one maps to a canonical extensions.limit name.
@(private)
Ctr :: enum u8 {
	Input_Nodes,
	Tokens,
	Sel_Src,
	Sel_Exp,
	Alias_Src,
	Alias_Exp,
	Roots,
	Fragments,
	Result_Nodes,
	Projected,
}

@(private)
ctr_kind :: proc(c: Ctr) -> Limit_Kind {
	switch c {
	case .Input_Nodes: return .Input_Value_Nodes
	case .Tokens: return .Tokens
	case .Sel_Src, .Sel_Exp: return .Selections
	case .Alias_Src, .Alias_Exp: return .Aliases
	case .Roots: return .Root_Fields
	case .Fragments: return .Fragment_Expansions
	case .Result_Nodes: return .Result_Nodes
	case .Projected: return .Projected_Nodes
	}
	return .None
}

@(private)
Ctx :: struct {
	limits: Limits,
	arena:  ^Req_Arena,
	code:   Error_Code, // first failure
	limit:  Limit_Kind,
	cnt:    [Ctr]Counter,
}

@(private)
ctx_init :: proc(c: ^Ctx, limits: Limits, arena: ^Req_Arena) {
	c^ = {}
	c.limits = limits
	c.arena = arena
	c.cnt[.Input_Nodes].limit = u64(limits.input_value_nodes)
	c.cnt[.Tokens].limit = u64(limits.tokens)
	c.cnt[.Sel_Src].limit = u64(limits.selections)
	c.cnt[.Sel_Exp].limit = u64(limits.selections)
	c.cnt[.Alias_Src].limit = u64(limits.aliases)
	c.cnt[.Alias_Exp].limit = u64(limits.aliases)
	c.cnt[.Roots].limit = u64(limits.root_fields)
	c.cnt[.Fragments].limit = u64(limits.fragment_expansions)
	c.cnt[.Result_Nodes].limit = u64(limits.result_nodes)
	c.cnt[.Projected].limit = u64(limits.projected_nodes)
}

// Records the first failure and returns false for `return fail(...)` chains.
@(private)
fail :: proc(c: ^Ctx, code: Error_Code, limit := Limit_Kind.None) -> bool {
	if c.code == .None {
		c.code = code
		c.limit = limit
	}
	return false
}

@(private)
failed :: proc(c: ^Ctx) -> bool {
	return c.code != .None || c.arena.oom
}

@(private)
charge :: proc(c: ^Ctx, which: Ctr, n: int) -> bool {
	if n < 0 || !counter_charge(&c.cnt[which], u64(n)) {
		return fail(c, .Resource_Limit, ctr_kind(which))
	}
	return true
}

// Per-value maximum (depth, container width): inclusive.
@(private)
within :: proc(c: ^Ctx, kind: Limit_Kind, value, limit: int) -> bool {
	if value < 0 || !budget_can_charge(u64(limit), 0, u64(value)) {
		return fail(c, .Resource_Limit, kind)
	}
	return true
}

# Bounded raw output for a registered JSON query

Design for review against `b479c6cd0b411a964063f274badb62cc3084c4ad`. No implementation or verification is claimed.

## Decision and motivating boundary

Keep the ordinary depth everywhere except the inclusive depth comparison inside
`execute.odin:inspect_raw` for one qualifying result at a time. The host may
register a fixed extension for a specific Query field whose declared Boolean
argument resolves to true. The client can request that declared behavior only
after ordinary validation and authorization. It cannot supply a ceiling.

The D55 evidence describes an earlier pin. The same coupling is visible here.
A shallow query can return an ordered tree with a root at 1, children list at 2,
child wrapper at 3 and digest members at 5. Each further edge adds a list and
a wrapper. The supplied shape needs 11 levels at four edges, 13 at five and
131 at 64. The reduced log records a depth error starting at five. The longer
fixture failed its wire assertion without recording the error body. Neither
log establishes a pass or proves that depth is the only obstacle.

For that consumer alone, register the public read `sessionProgress` with
`includeChildren` (Boolean! default false) and the host-derived bound
`2 * ROLLUP_MAX_DEPTH + 3` (131). This assumes the current digest shape and
unmonitored descendants. Recheck on shape changes. Edge 65 remains a host
cut at 64. The library knows no domain names, traversal rules or cut flags.
Keep input and selection depth 12, width 128, 2048 raw nodes, 4096 projected
nodes, 65536 response bytes and all other profile quotas. The 32768-byte
request bound is independent. Do not change profile maxima, require another
grant or relax the schema to obtain the result.

## Additive API in graphql

Keep all existing signatures, enum values, defaults and public layouts,
including positional literals for Root, Schema, Server and Limits. The
library default depth remains 32. Add only these public concepts in the
existing package (signatures shown schematically).

```odin
Root_Result_Depth :: struct {
    field: string,
    argument: string,
    depth: int,
}
Result_Depth_Server :: struct {
    server: Server,
    rules: []Root_Result_Depth,
}
mount_with_result_depths(schema, authorize, host, limits, rules) -> (Result_Depth_Server, Config_Error)
execute_json_with_result_depths(server, principal, body, limits, allocator) -> (Response, Exec_Error)
execute_single_json_with_result_depths(server, principal, body, limits, allocator) -> (Response, Exec_Error)
```

Use the ordinary parameter types and allocator default, with the new mount
taking `[]Root_Result_Depth` last and the new executors taking
`^Result_Depth_Server`. Treat the returned pair as one frozen mount.
Only mount constructs a supported instance. No public setter, global table,
request override, policy callback or extra transport API. A separate value
keeps old Server literals valid and lets one schema support independent
mounts. Existing executors always use empty rules, even on the inner Server.

1. Call ordinary `mount` once. Propagate its failure unchanged with a zero
   wrapper. Keep limits, authorization configuration, schema references,
   required and expanding-default cycle checks, default validation and sticky
   allocation failure precedence. Nil or empty rules give ordinary behavior.
2. Validate entries in slice order after successful mount. Require
   `1 <= depth <= MAX_DEPTH_LIMIT` (256) or return `.Invalid_Limits`. Reject a
   repeated field even with a different argument or identical rule as
   `.Duplicate`. Look up the exact canonical name with `find_root` in
   `.Query` only. Require an existing argument by exact name on that root.
   Use `.Bad_Name` for missing names and `.Bad_Type_Ref` for wrong shape.
   Require built-in JSON or JSON! and Boolean or Boolean! respectively
   (strip one outer non-null, require no remaining wrappers). Exclude lists,
   typed objects, named JSON_Object scalars, nested arguments and mutation-only
   fields. A same-named mutation remains independent. No wildcard or fallback.
   Reject the entire mount on any error, returning zero. No partial rules.
3. Borrow the immutable slice, strings, schema including backing arrays and
   defaults, callbacks and host for the full mounted lifetime through the last
   synchronous use of any copy. The host owns them and keeps referenced
   storage stable. Validation can scan earlier entries and schema slices
   without allocating. No validation scratch, self-pointer, stack-local
   descriptor or request storage escapes. No destructor or cache. The host
   builds the slice alongside the final granted query registrations and
   preserves that association across registry copies and remounts.

## Local execution contract

Thread a read-only rules slice through private `execute_json_policy`,
`run_pipeline` and `execute_plan` to `exec_root` (a private Exec field suffices
for the last hop). Keep both single flags as today. Validate the execution
Limits first. No change to Ctx, server limits, lifecycle or plan. Do not
temporarily replace a limit, even with deferred restoration.

At the existing successful `inspect_raw(e, v, 1)` call site only, start a local
ceiling at **execution** `e.c.limits.depth`. For Query, look for the unique
rule matching the resolved root's canonical name (`node.field`, never
`node.key`). Read `value_get(node.rargs, rule.argument)` from the same
immutable coerced resolver view. Only found, kind `.Bool`, bit true permits
the larger of the ordinary depth and the registered depth. Guard the signed
range 1 through 256 again before using the rule, so an invalid value can
never widen inspection. Otherwise use ordinary depth. A smaller registration
does not narrow a larger execution depth. A smaller execution depth still
governs all input and ordinary output, while the opted-in extension remains
explicitly available through the new API. Never take a default from the
mount in place of execution limits.

Omission follows existing variable then location defaults. A materialized
true default qualifies. False, absence without a default and nullable null
do not. Explicit null suppresses defaults and still fails at required
locations. Never infer truth from syntax, variable names, directives, an
alias, other operations, host result shape or a non-Boolean value. No
recoercion, second charge, extra resolver call or response rewrite.

* Preserve envelope and unused variable depth, parser and type bounds,
  literal and default coercion, opaque validation, whole fragment graph
  checks, expansion and all-operation planning. Preserve the current
  occurrence charges before merging and authorization on planned children
  across operations (including skipped fields), with `node.args`. Keep
  conflict checking, included list origins, single-policy checks after
  authorization, seal and first-included order. Dispatch once per included
  merged key of the selected operation with the same principal and host.
* Keep lookup, `call_resolve`, immediate sticky OOM check, non-null resolver
  failure, provisional output, separator, key, path and nullable failure
  handling in their current order. Neither error branch inspects the returned
  value or uses a rule. A successful return means `rerr == .None`, even for
  null. Ordinary completion still determines validity and bubbling.
* Pass the ceiling by value through both recursive branches of `inspect_raw`.
  Root is 1. Each list item or object value adds one, including scalars,
  absent, null and empty containers. Keys and wire wrappers add nothing.
  Keep depth via `within` before the unit Result_Nodes charge before width
  before ordered descent, including hidden values. The deepest rejected
  call is at most 257. Only a fully inspected, stable finite tree reaches
  `complete` and the existing recursive JSON writer. Keep the same stack
  bound as ordinary execution at 256. Review both walks at that boundary.
* Keep shared counters across roots, unit Projected charge at completion
  and each opaque child, escaping, UTF-8 and finite-number checks, ordering,
  path errors, provisional rollback, wrapper and error reservations and
  closing-brace check before the next call. No refund, reset or truncation.
  Preserve lifecycle check cost 1 and dispatch cost 0, including the
  failing call in the terminal prefix on output exhaustion. Keep first
  failure. Admission limits give errors only. Post-dispatch limit failure
  gives `.Failed`, null data and the existing pathless RESOURCE_LIMIT with
  the first limit name. Nullable ordinary errors may continue. Preserve
  non-null bubbling and prior mutation effects.

Callbacks retain caller allocator context. Borrow principal and body for the
call, arguments read-only for callbacks, and keep resolver values valid through
encoding using explicit request scratch or stable host storage. Copy retained
host data independently. Preserve free-only scratch disposal, zero response
on OOM and caller-owned final copy even for GraphQL errors, destroyed once
with the same allocator. No allocation for rule selection.

## Adapter boundary

Use `transport.serve_one_with_executor` with a host-owned synchronous
Execute_Proc forwarding its stable mounted context, principal, complete
body, limits and allocator to the matching executor. Preserve identity,
framing, size checks, status mapping, response destruction and socket close.
`serve_one` keeps its standard adapter. A host mounting per call must use
the same registrations for validation and execution. Leave unrelated
single-root runtime mounts ordinary. No mount selection from request text.

Downstream integration requires separate review and pin approval. Preserve
live grants, publication, canonical ID checks, one bound slot per included
read, confirmation, ancestry, graph validation, ordering, duplicate skips,
capacity and truncation, aligned ownership and release. Keep query execution
once and the existing mutation sizing path. Never preflight a read, flatten
or stringify results, bypass the encoder or change the wire oracle.

## Regression obligations before adoption

Add external public tests in `graphql/tests` alongside boundary, single,
executor_transport and lifetime tests. Use independent ordered fixtures,
hand-derived counts and exact body, outcome, code, limit, callback order,
arguments and allocator assertions. Keep all existing cases and gates.

| Area | Required observations |
| --- | --- |
| Compatibility | Compile old positional literals and procedure assignments. Compare ordinary mount and both old executors with empty and unmatched new mounts, both policies. Vary mount and execution depths independently, including a lower rule. Invalid execution limits still precede callbacks. |
| Registration | Exercise 1, 256, zero, negative, 257 and large signed values, duplicates, missing and reserved names, wrong field and argument types, lists, JSON_Object, mutation-only and same-name mutation. Combine malformed rules with invalid schema, cyclic defaults and allocation refusal to check precedence and empty failure. |
| Depth | At ordinary 12 accept 12 and reject 13. Reproduce four and five edges with and without opt-in. Accept 131 and reject 132 at 131, accept 256 and reject 257 at 256. Use lists, objects, mixed branches, empty containers and null leaves. Check a late deep branch after shallow siblings. |
| Input isolation | On opted mounts pair exact 12 and over 13 for supplied and unused JSON values, literals, defaults, nested selections and expanded fragments. Include skipped and unselected invalid paths, cycles, undefined and unused fragments, repeated expansion and source quotas. Expect unchanged first admission error and zero resolver calls on refusal. |
| Arguments | Cross literals and variables, omitted variable with true or false variable and argument defaults, absent nullable, explicit null with defaults, required missing/null, string and numeric impostors, incompatible declarations, duplicate and unknown args. Use the same depth-13 result to distinguish normal refusal from admission failure and true success. |
| Isolation | Alias the registered field away and another field to its name. Mix true and false aliases, differently registered roots and ordinary deep siblings in both orders. Check equivalent merges once, conflicts rejected, skipped-first ordering, all skipped, denied late or unselected root, fragments, same-name mutation and consecutive requests on shared schema with different mounts. Single mode retains duplicate, skipped alias and multi-root rejection. |
| Accounting | Exact and one over for raw list and object width, raw and projected totals independently, hidden typed members, aliases, escaped bytes including keys and final brace, prior errors and near-full provisional output. A chain of 130 singleton lists plus scalar costs 131 raw and 131 projected. Two aliases need 262 each cumulatively. At 261 isolate each counter with the other sufficient. Force simultaneous depth/node and node/width failures to check precedence. Assert no later call after terminal failure. |
| Failure | Return an overdeep value alongside resolver error for nullable and required roots. Verify unchanged resolver error paths, sibling continuation or bubble, null success, invalid UTF-8 and nonfinite deep output, byte exhaustion before inspection and sticky OOM before any result access. Preserve serial mutation effects. |
| Mounted adapters | Compare direct and loopback bytes through standard and custom adapters, general and single policies, admitted success and HTTP 200 depth failure, rejected identity, truncated body, exact content length, one executor call only after admission and close. Track caller allocations through mount, execution, final copy and transport. Deny each allocation/resize ordinal through a refusal-free run, check OOM mapping including HTTP 500, no growth during disposal, only response live before destroy and no leaks or bad frees after cleanup. |

Downstream retain the real 64/65-edge prefix, direct refusals, restart and
recovery, grant and stale-publication negatives, 256/257 capacity, typed
2/3 and pure 1000/1001 traversal cases. Measure actual escaped wire bytes.
The supplied unmonitored chain costs 21 + 64 × 22 = 1429 nodes per result.
Two such aliases must still exhaust 2048 raw nodes even when depth fits.
Keep independent width, byte and projection failures visible.

## Review and evidence

Review the invariant that only the current successful matching Query's raw
comparison can differ, with a positive ceiling at most 256 and unchanged
admission, charges and ordered call prefix up to any failure. This is a local
choice of operand for the existing inclusive check. It introduces no state
transition or new exact arithmetic algorithm. Preserve the five existing
Quint safety checks, witness refutations and replays, including exact
exhaustion, ordered multi-call and output abort. Keep Lean Budget and its
differential oracle, HttpDispatch, JsonObject and ListOrigin for their
existing scopes. They do not establish native rule binding, stack safety or
ownership. If scope grows to a new machine or exact algorithm, require a
reviewed invariant or theorem respectively before coding it.

Retain all nine altered-trace controls in `verify.py` with original replay,
step and diagnostic checks for admission state/key/decision, single and
JSON object calls, origin bit and merge, and denied/success HTTP dispatch.
Native negative cases must distinguish global widening, alias matching,
false/default leakage, skipped inspection and reset counters. Leave tools,
scheduling, pins and expectations intact. The coordinator owns formal,
native, adversarial, safety, release and aggregate gates. Record revision,
mode, final exit status and complete log path for each run. Incomplete logs
and no-verdict results provide no passing evidence.

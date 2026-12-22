# Request scratch lifetime

Design for 294a7a3. Independent approval of this contract is required before
implementation. Noko's typed launch and rerun hosts must be able to treat a
caller allocation refusal as a failed request before owner entry.

## Contract and rationale

Once scratch disposal begins, issue **zero allocation or resize requests**
through the caller, even on success, rejection, early return and OOM. Release
every owned allocation exactly once. Cleanup cannot change an outcome or
conceal a request failure. Keep public signatures, limits and wire bytes.

The pinned handoff explains a plausible last failing ordinal. Both
`req_arena_destroy` and `serve_connection` use core destroy, which calls
free-all, then reset. Reset can grow `unused_blocks` just before discarding
it. A failed append frees the block immediately, so an empty leak report
can coincide with a refusal after response copy or HTTP write. This explains
the symptom without establishing a leak or proving which call Noko observed.

## One terminal release

Keep core allocation and resize behavior. Share one terminal operation on
`^mem.Dynamic_Arena` between the two existing deferred cleanup sites.
Odin package-private declarations in `graphql` cannot be called by
`graphql/transport`. Use a small implementation package under
`graphql/internal` importing only `core:mem`, exposing just the release
operation to its importers. Keep both public packages' interfaces unchanged.
The directory convention alone does not enforce privacy. Retain transport's
import of graphql and keep networking out of graphql.

Initialize in place, once per invocation. Name both `block_allocator` and
`array_allocator` as the caller's allocator. In `ctx.odin` use private
`REQUEST_BLOCK_SIZE` (16 KiB) and `REQUEST_OUT_BAND_SIZE` (64 bytes) for
`block_size` and `out_band_size`. Preserve this allocation policy. The
sixth argument, `minimum_alignment`, keeps its default. Transport keeps
all three defaults. No reservations, fixed bookkeeping capacity, secondary
heap, retained stack addresses or replacement allocator.

At every return from core allocation, the following ownership sets are
disjoint. Drain live entries only, while their allocator records still exist.

| Owned storage | Terminal action |
| --- | --- |
| Non-nil `current_block`, each `used_blocks` and `unused_blocks` entry | Free each base via `block_allocator`. Never free `current_pos`, padding or subslices. |
| Each `out_band_allocations` entry | Free via `out_band_allocations.allocator`. |
| Three dynamic array buffers, including empty arrays with capacity | Delete each via its stored allocator after draining contents. Zero the arena last. |

No reset, free-all, core destroy, append or new bookkeeping during disposal.
This depends on the layout and rollback rules in
`ODIN-HANDOFF-pinned-arena.md`. Recheck them on a pin change.

* Empty or partially initialized storage contributes only existing owners.
  Rotation first records the old block. Failed append leaves it current.
  Failed fresh allocation pops that record, leaving it current exactly once.
  Reuse pops a pooled block before making it current.
* Requests at or above the threshold or too large after alignment go
  out of band. Failed registration already frees the new object. Never
  retry that free. Resize may remain in place or leave older storage
  arena-owned. The records, rather than logical values, determine release.

## API boundaries and order

Document the cleanup guarantee at mount, both JSON entry points and both
serve entry points. Preserve these cases.

* Mount checks limits and authorization configuration first. Validation
  borrows the context allocator. Sticky OOM precedes schema errors and
  returns an empty server. Success borrows schema, host and callbacks
  through final use and retains no validation scratch.
* Execution checks limits first. Borrow body and principal. Authorize and
  resolve run with caller context, with scratch passed explicitly to
  resolve. Host-retained data stays host-owned. Do not retain scratch,
  arguments or allocator pointers past their lifetimes. Check sticky OOM
  immediately after `call_resolve` and return `.Terminal` before handling
  resolver errors, writing keys or inspecting values. Existing later path
  checks already guard inspection. Keep them for subsequent failures.
  Stop further dispatch without undoing prior mutation effects.
* Pipeline OOM or failed final copy returns `.Out_Of_Memory` and zero
  response. Otherwise copy even GraphQL error bodies to caller storage.
  Only the caller releases that copy with `destroy_response` and the same
  allocator after use.
* HTTP keeps header scratch through synchronous dispatch. Identity borrows
  headers and scratch for the callback. Preserve framing, route, media,
  size, identity and body checks in order. Keep the exact-length body
  separately owned and destroy any executor response even on error.
  Finish the accepted connection on every exit. Preserve fixed stack-backed
  rejection replies, status mapping, I/O errors and size checks. Header,
  body or executor OOM yields 500 INTERNAL and `.Out_Of_Memory` on a working
  connection. Identity refusal remains 401. Remove the unused allocator
  from local `reply` and all calls.

For touched checks use typed i32 bounds in coercion and output, existing
math predicates for NaN and infinity, and private named DFS states with
zero meaning unseen. Preserve required-cycle before expanding-default
checks, then default coercion. Keep traversal order and depth limits.

## Acceptance after approval

1. Add a public integration test in `graphql/tests` using real mount,
   both JSON policies and loopback HTTP. Use deterministic callbacks with
   fixed observations, allocation-free identity and authorization, and
   checked explicit scratch allocations for resolver results. Exercise
   irregular lengths around 64, aligned small allocations spanning several
   blocks, and large nested data within existing limits. Include successful
   single-field data, wide defaults, early HTTP rejection after header
   allocation and full dispatch. Check exact bytes, metadata and callback
   order. Use the mounted server after validation scratch has gone.
2. Record real caller allocation and resize ordinals on an unrestricted
   run of each identical workload. With zero-based ordinals and N attempts,
   target N−1 and N explicitly. On old small data requests the last attempt
   can fail with success during pooling. After repair the final execution
   attempt must own the returned copy, and denying it must fail execution.
   Check for no further growth after copy, and isolate HTTP scratch with
   a rejection that needs no allocation after header parsing. Include
   rollover, metadata growth, out-of-band registration and resolver failure
   ordinals. No synthetic error returns or allocation padding.
3. Tighten every existing `Fail_Alloc` sweep in boundary, transport, round2,
   single and json_object tests. Keep workloads, failure counts and negative
   controls. Reset fixture state per run. Deny from each ordinal starting
   at zero through a mandatory complete refusal-free run. A loop bound
   alone cannot pass. For valid fixtures require `fa.failed` iff the API
   reports OOM. Require nil execution body, empty failed mount, or exact
   500 INTERNAL reply with checked serve error. Read every loopback reply
   to completion and verify wire status and length. On no refusal require
   the exact expected success or semantic rejection, including zero calls
   for rejected single mutations. Keep the separate zero-response contract
   of `error_response`. Never infer failures ignored inside arbitrary host
   callbacks from their return values.
4. Enable `mem.tracking_allocator_bad_free_callback_add_to_array` on every
   tracker. Before caller destruction check the returned body is live,
   readable and the only remaining request allocation for these fixtures.
   After cleanup require empty `allocation_map` and `bad_free_array` at
   every ordinal. Review free-only control flow too. A sweep alone cannot
   exclude a successful unnecessary allocation.

## Proof scope and review gates

Reuse Quint admission, single policy, HTTP dispatch, JSON object and list
origin checks. Preserve sealed admission, ordered call prefixes, terminal
states and bounded charges. Retain Lean Budget, HttpDispatch, JsonObject
and ListOrigin results for their existing arithmetic and semantic claims.
Neither checks native pointer ownership or allocator traffic. Leave proof
inputs unchanged.

Independent design review must confirm the ownership partition, rollback
cases, callback assumptions and a regression that fails on the old path.
After implementation independently review both cleanup sites, unchanged
error precedence and negative controls. Verification owns the supplied
diff and scope checks, pin checks and full `mise run --jobs 1 test` gate.
Require complete logs with paths and zero final exit statuses. Partial runs
provide no passing evidence.

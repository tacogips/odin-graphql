# Input list origin

Reviewed design, now implemented. Code lives in `types.odin` (bit and
`list_was_implicit`), `coerce.odin` (three wiring points), `plan.odin`
(`Pnode.rargs`, `merge_origin`) and `execute.odin` (`call_resolve` reads
`rargs`). Tests are in `tests/list_origin_test.odin`. Gates are
`proofs/ListOrigin.lean`, `specs/list_origin.qnt` and `replay/list_origin` through
`mise run verify:formal`, with altered-trace controls in `mise run verify:graphql`.

## Contract

Add `list_was_implicit :: proc(v: Value) -> bool` in `graphql/types.odin`.
Return `v.kind == .List && v.implicit_list`. Put the zero-default bool
`implicit_list` beside `Value.b`. Treat it as engine metadata. Check positional
initializers and layout before release. Keep constructor signatures unchanged.

For each input occurrence and list path, the bit is true exactly when
singleton coercion created that wrapper. Literal brackets, JSON arrays and
`v_list` create explicit wrappers at every length. Copying or revalidating a
list preserves its bit. Children have independent bits. Non-lists return
false, so check presence and kind separately.

| Input for `[[Int]]` | Outer | Inner in order |
| --- | --- | --- |
| `7` | implicit | implicit |
| `[7, [8], []]` | explicit | implicit, explicit, explicit |
| `[[7]]` | explicit | explicit |
| `[]` | explicit | none |
| `[null]` | explicit | no list at index zero |

## Wiring

* In `coerce.odin`, set the bit only on the successful singleton return of
  `coerce_value`. Keep its node charge. In both existing-list branches
  (`coerce_value` and `coerce_json_any`), replace the items on a value copy.
  Preserve recursively rebuilt fields and elements. JSON scalar traversal
  introduces no wrappers.
* In `plan.odin`, `plan_op` binds supplied JSON or a variable default.
  `ast_to_value` constructs explicit literal lists and substitutes whole
  bound values. `coerce_args` borrows a direct variable. A variable inside
  an object or list literal goes through coercion again. Preserve origin
  through both routes and repeated uses. Keep static compatibility checks.
* Omission selects a variable default first, then an argument or input
  field default if still absent. An absent variable in an object drops
  that member. Derive origin from the applied value at each level, including
  scalar defaults that need wrapping and explicit `v_list` defaults.
  Explicit null suppresses defaults. Keep mount validation and borrowed
  schema values untouched.

## Equal selections

`walk_sels` currently keeps the first arguments even if skipped.
Keep `value_equal`, conflict checks including skipped fields, payload order,
authorization scheduling, child selection and dispatch unchanged. A single
resolver call cannot expose separate histories with one bit.

Proposed review decision. At each corresponding list path report **any
implicit among included occurrences** of that operation and response key.
An explicit first selection must never mask a later implicit one. For
equal `[7]` and a list variable supplied as `7`, either order gives one call
with true. Skipping the implicit occurrence gives false. All skipped means
no resolver. Keep the original first arguments for preflight authorization,
including skipped and unselected roots. This resolver rule is not an
all-occurrence authorization check.

Keep a separate resolver view on the root plan node. Seed its bits from
the first included occurrence, then OR subsequent included bits by field
name and item index after equality succeeds. Preserve the original payload
even for differently ordered JSON objects. Share unchanged subtrees and
copy changed paths in request memory before writing. Never mutate borrowed
variables, sibling aliases or defaults. Fail through existing allocation
handling. Keep logical charges unchanged. Pass this view to `call_resolve`
in `execute.odin`. Keep metadata out of serialization and output validation.

## Noko handoff

In the approved catalog resolver before side effects, apply this guard for
each of `"params"` and `"dependencies"` on its containing input object
(`args` for direct arguments), with `gql` importing `graphql`.

```odin
v, present := gql.value_get(args, name)
if present && gql.list_was_implicit(v) {
    // Return the host's existing invalid-input error here.
}
```

Keep existing missing, null and type checks. Inspect each selected wrapper
before converting to host slices. No reparsing, length heuristic, new
import in the engine or global strict mode. Callback inputs remain borrowed.

## Acceptance before release

1. In debug and speed, unit-check constructors, non-lists, copies, nested
   paths and repeated coercion. Check exact input-node limits and one over,
   allocation failure, invalid elements, non-null errors, incompatible
   scalar variable declarations and unchanged output list rejection.
2. From `graphql/tests` mount a synthetic schema. Drive `execute_json`
   with literals, direct JSON list and whole-object variables, a list
   variable inside a nested object literal and inside a list, and reused
   variables across aliases. Assert callback bits and decoded values against
   handwritten expectations including escaped multibyte text. Pair scalar
   and bracketed defaults at all three sites with omission, overrides and
   explicit null. Exercise the table and opaque JSON copies.
3. Merge literal, variable and default equivalents in both orders, including
   fragments, opposite implicit siblings, skipped first and last, all skipped,
   independent aliases and unequal conflicts. Assert authorization and
   resolver counts, order, payload and exact response bytes. Check normal
   acceptance and opt-in rejection on each protected name alone.
4. Drive `execute_single_json` directly and real local HTTP via
   `transport.serve_one` and `serve_one_with_executor` with the strict
   callback. Compare singleton and explicit controls through the resolver,
   including nested substitution. Run both native modes offline.
5. Run the formal checks through `mise run verify:formal`. Prove wrapper creation, preservation
   under repeated copies and included-path OR in a focused Lean file with
   warnings fatal and no proof gaps. Model fresh, wrap, copy and included
   or skipped equal merges in Quint against independent occurrence history.
   Require pinned typecheck, seeded witnesses and exhaustive Veil checking.
   Replay strict ITF inputs through mounted public execution and compare
   observations at init and every step. Flip an expected revalidated bit
   and separately change a merge input on trace copies. Require nonzero
   failure at the intended step and clean replay afterward. Lean covers
   decisions, Veil finite histories and native checks actual wiring.
6. Preserve all existing gates. Verify stage alone runs
   `git diff --check HEAD` and `mise run --jobs 1 test` with isolated temp
   storage per AGENTS.md and generated evidence in Raven’s output directory. Record
   final exits and complete log paths. Incomplete evidence cannot pass.

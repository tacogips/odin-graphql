# Schema-local JSON object scalar

Reviewed design against `631cb93`, now implemented. Code lives in `types.odin`,
`mount.odin`, `coerce.odin` (`opaque_strict`), `plan.odin` and `execute.odin`
(`write_json_object`). Tests are in `tests/json_object_test.odin`. Gates are
`proofs/JsonObject.lean`, `specs/json_object.qnt` and `replay/json_object` through
`mise run verify:formal`, with altered-trace controls in `mise run verify:graphql`.
This extends [design.md](design.md) and preserves [list-origin.md](list-origin.md).
The historical wire name is `JSONObject`. The Rust wrapper name
`WorkflowJsonObject` supplies no alias.

## Invariant

Append `.JSON_Object` to public `Type_Kind` without renumbering existing cases.
A caller opts in per schema with
`gql.Type_Def{name = "JSONObject", kind = .JSON_Object}`.
Only an exact, case-sensitive lookup of that kind enables this rule. Keep the
built-in set fixed. Apply existing name, uniqueness, reserved-name and wrapper
checks. Reject any nonempty `fields`, `inputs` or `values` on this kind at
mount (`.Bad_Type_Ref`), and invalid defaults with `.Bad_Default`. Keep all
previously legal definitions, including conventional types using this spelling.
No global registration, fallback names, callbacks, rewriting or new imports.

At each present, non-null named leaf, acceptance is exactly **object shape
and successful ordinary opaque JSON processing**. Empty objects qualify.
A string containing JSON, enum, number, Boolean or array fails here. Inside
the object allow arbitrary ordered JSON members, including arrays, nulls,
empty containers and keys outside GraphQL name syntax on the JSON wire.
Preserve existing enum-to-string conversion. No recursive object-only rule.

* Classify the kind as a scalar in both positions. Replace the planner's
  enum-or-object assumption with explicit classification. Retain the exact
  type name through planning and completion. Reject subselections and object
  fragment conditions on this leaf. Keep object selection requirements.
* Keep `types_compatible` through every wrapper at direct arguments, input
  fields and list items. Two registrations are distinct even on identical
  bytes. Neither substitutes for `JSON` or a typed input object in either
  direction. Inside opaque literal members keep existing `JSON` locations.
  Unknown declarations, incompatible uses, duplicate literal keys and invalid
  selections fail validation. Malformed wire JSON including duplicate decoded
  keys fails with `BAD_REQUEST`. Preserve first-failure order.
* Bind and check constant variable defaults even when overridden. On omission
  apply variable then location defaults, dropping absent object members.
  Explicit null suppresses defaults. Keep existing non-null/default exceptions
  for compatibility and reject actual null at required sites. Apply existing
  list coercion first, including singleton wrapping and origin tracking.
  In `coerce_value` guard the leaf then call `coerce_json_any` at unchanged
  depth. Bad input shape yields `COERCION`. Direct variables may borrow only
  after declaration coercion and static compatibility. Recheck embedded copies.
* After raw inspection and normal output wrappers, guard the leaf before
  `write_json_any`. Never wrap output singletons. Wrong shape or invalid
  opaque output bubbles through `complete` as `INTERNAL` at the scalar path
  (including aliases and list indices). Roll back partial bytes to the nearest
  nullable boundary. Continue independent siblings there. A non-null root
  failure nulls data and stops dispatch. Keep callback errors as `RESOLVER`.

## State, bounds and ownership

Plan every operation before authorization. Invalid input anywhere, including
skipped or unselected branches and later mutations, permits zero resolver calls.
Keep merged-key equality, included-origin OR, all-root authorization and serial
first-included dispatch. After authorization `execute_single_json` still requires
one root occurrence, one included root and no aliases in the selected operation,
including skipped, nested, self-aliased and reachable fragment selections.

Preserve strict UTF-8, finite numbers and unique keys at every object depth
for the new scalar. Cover host defaults and returned objects explicitly.
Wire decoding and literal validation alone cannot protect host-built trees.
Reject duplicate or malformed host members as bad defaults or invalid output.
Keep any additional checks local to this kind and bounded before descent or
allocation. Share opaque traversal where possible. Leave ordinary JSON unchanged.

Keep inclusive depth, per-container width and cumulative node and byte limits.
Count variable depth from one, charge decoded and literal nodes, applied defaults,
embedded composite copies and implicit wrappers as today. No extra charge for
the shape guard or direct borrowing. Inspect all raw nodes including hidden
members, charge projected descendants per occurrence and reserve escaped bytes,
paths and errors. Preserve checked arithmetic and named `RESOURCE_LIMIT` failures.
Output exhaustion discards staging, nulls data and stops further calls.

Mount borrows frozen schema, defaults and host through last use and frees
scratch on every exit. Body and principal live through execution. Callback
arguments are read-only call borrows. Copy retained data with host storage.
Keep callback context on the backing allocator and resolver trees valid through
encoding via the explicit request arena or stable host storage. Release arena
on every exit. Allocation refusal stops work with `.Out_Of_Memory` and zero
server or response. Destroy each owned response once with its original allocator.

## Acceptance after approval

1. Add minimized synthetic fixtures in `graphql/tests` importing the public
   package. Mount `JSONObject` and `MetadataObject` together with distinct
   typed arguments and results. In separate schemas reuse the same names as
   ordinary objects and input objects, and omit them entirely. Check mount
   errors, stale names, case changes, both cross-name directions, JSON, enum
   and typed controls, wrapper mismatches and illegal selections.
2. Drive real planning via `execute_json` and strict execution. Include
   `mutation Registry($definition: JSONObject!) { registerMutableWorkflow(input: {definition: $definition, overwrite: true}) { accepted } }`
   with `{"definition":{"nodes":[{"id":"node","prompt":{"$rielaRetain":"opaque-fixture"}}]}}`
   as variables. Expect exactly `{"data":{"registerMutableWorkflow":{"accepted":true}}}`.
   Also use `$d:JSONObject!` in register/update operations returning nested
   `workflow { definition }`. Check actual argument trees, policy and call
   order, side-effect count, outcome, code, path and handwritten bytes.
   Repeat success and refusal over ephemeral loopback through `serve_one`
   and `serve_one_with_executor` with strict execution. Check status and framing.
3. Pair direct, inline and whole-input variables with all three default sites,
   omitted/null/required values, nested lists, invalid items and non-object
   shapes. Exercise equal and conflicting merges, fragments, skips, aliases,
   denied roots and invalid later roots. Assert zero dispatch on rejection.
   Test escaped duplicate keys, malformed nested UTF-8 keys and values,
   non-finite numbers, nullable recovery and terminal bubbling. Check exact
   and one-over budgets independently, allocator refusal sweeps and leak-free
   cleanup across mount, execution and transport at both native optimizations.
4. In `proofs/JsonObject.lean` model recursive wrapper compatibility and
   leaf admission separately from a declarative specification. Prove by
   induction that successful compatible substitution preserves the registered
   base name through arbitrary list/non-null layers and default exceptions.
   For a bound non-null leaf prove admission iff exact registration, object
   shape and opaque success, with cross-name and non-object exclusion.
   Map premises to lookup, `types_compatible`, coercion and the borrowed
   argument path. Test those decisions through the public matrix above.
   Treat opaque processing as a premise. Lean does not verify Odin memory or IO.
5. Use the formal gate and replay controls described in the list-origin design. Require warning-fatal
   gap-free Lean, pinned Quint typecheck, deterministic examples, seeded ITF
   witnesses and exhaustive Veil checking. Model init and requests recording
   registration, declared and target names, shape and result case. Witness
   success, mismatch and bad input with zero calls, and bad output after a
   call. Strict external Raven replay must derive actual outcomes, codes and
   call counts from mounted production execution using only decoded inputs.
   Compare all observations at init and each step. Flip only the expected
   call count on a mismatch trace copy. Require nonzero failure at that step
   naming the observation and clean original replay. Minimize real divergences
   into test fixtures. Keep generated traces and binaries private in Raven’s output directory.
6. Preserve existing proofs, checks, parameter budgets and memory gates.
   Review exhaustive consumers, private helpers, named constants and shared
   branches. Coordinator alone runs the prescribed diff and pin checks and
   `mise run --jobs 1 test` in the isolated AGENTS environment. Final review
   checks scope, all public consumers, complete log paths and terminal statuses.
   Missing or incomplete evidence cannot pass.

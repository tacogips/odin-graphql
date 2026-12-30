# GraphQL test record

## Verification

The Raven migration passed all 54 parts of `mise run --jobs 2 verify:formal`
on macOS arm64 with Odin dev-2026-12. Veil checked all reachable states in
the five models, including 23,794 admission states. Odin replayed seeded
and deterministic traces for each model.

The focused `verify:graphql` driver rejected all nine altered traces at the
expected steps, replayed the originals successfully, and matched the Lean
budget exports against Odin and a 128-bit oracle in 740 cases. The three
lifecycle tests passed with bad-memory failures enabled. The independent
gate owns the aggregate `mise run test` run. The optimized runtime tests
require `ODIN_CHECK_RELEASE=1`.

## Files

| File | Contents |
| --- | --- |
| `tests/harness.odin` | Fixture schema, host with policy and resolver logs, `run`, `expect_body`, `rejected`. Handwritten expectations only. |
| `tests/cases_test.odin` | Design cases A-D (preflight, definition fixtures, directives/merging/serial mutations, negative matrix, mount rejections). |
| `tests/transport_test.odin` | TCP success, split writes, rejection matrix, body limit, identity, pipelining, truncation, allocator-failure sweep. |
| `tests/boundary_test.odin` | New: exact/one-over table, post-dispatch limits, escaped output size, fragment bomb, ordering, callback allocator contract, wider allocator sweeps. |
| `tests/protocol_test.odin` | New: identity header and principal, inclusive body limit, framing edges, serial mutations over TCP, header split across real reads on a client thread. |

## Defect found and fixed in the engine

**Host callbacks ran under the request arena.** `execute_json` sets
`context.allocator` to the request arena for the whole pipeline, so `authorize`
(which has no allocator parameter) and `resolve` inherited it. Anything a host
retained across requests (a policy log, a cache, a lazily-allocated
`[dynamic]`) lived in arena blocks that are freed when the request ends: a
use-after-free on the next read and a double free on cleanup. The original
harness hit exactly this (zero-initialised `[dynamic]string` logs appended from
inside `authorize`). A concurrent edit made the harness preallocate its logs,
which hides the problem for that host but not for a real one.

Fix (`ctx.odin`, `execute.odin`): `Req_Arena` records the caller's allocator
(`backing`); `call_authorize` and `call_resolve` run the host callback with
`context.allocator = backing`, and the resolver still receives the arena
through its explicit `arena` argument. Regression test:
`callbacks_do_not_inherit_request_arena` uses a host whose log arrays start at
their zero value, then reads and frees the log after the request.

## Hand-derived arithmetic behind the new tests

Counting rules were read from the source, not assumed:

- `tokens`: every non-ignorable lexeme and every comment; EOF is not counted.
- `input_value_nodes`: one per literal node in the document (`Int`, `Float`,
  `String`, enum/`true`/`false`/`null` names, `[`, `{`), directive literals
  included, variables not counted. One per decoded JSON node of `variables`. One
  per singleton-to-list wrap. `count_nodes(default)` per applied schema default,
  per root occurrence. Cumulative.
- `container_entries`: per container maximum (argument list, list literal,
  object literal, variable declarations, JSON `variables` map, JSON list/object,
  and a resolver's returned list/object). Inclusive.
- `selections`: parsed selections and expanded selections are separate counters
  with the same limit; the larger one decides.
- `fragment_expansions`: one per spread or inline fragment entered, repeats and
  skipped branches included.
- `root_fields`: one per root field occurrence before merging.
- `result_nodes`: one per raw node returned by a resolver, hidden members
  included. `projected_nodes`: one per projected value, repeated aliases each.

| Test row | Derivation |
| --- | --- |
| diamond (`...A ...B`, both `...C`) | expansions 4; expanded selections 2 spreads + 2 inner spreads + 2x(item,id) = 8; parsed selections 6; item reached twice so 2 root occurrences, 1 call. |
| input object default | `{workflowName: "demo"}` = object + string = 2, plus the `writeToSource` default = 1, total 3. |
| three roots, `result_nodes` | each `item` returns object + 2 members = 3 raw nodes. Limit 2 stops root 1 (1 call), 3 stops root 2 at its first node (2 calls), 5 stops root 2 at its third (2 calls), 8 stops root 3 at its third (3 calls), 9 passes. |
| escaped output | `{"data":{"echo":"` is 17 bytes, `"}}` is 3, each `\u0001` is 6: 80 -> 500 bytes (fits 512), 85 -> 530 (over). |
| fragment bomb | `n` levels of two spreads each give `2^(n+1)-1` expansions: n=8 is 511 (accepted), n=9 is 1023 (over the default 1000). Selection and root budgets are raised so only expansions can trip. |

## Behaviours I reviewed and did not change

- Authorization runs per merged root key in plan order (included roots first),
  not strict source order; documented in `implementation.md`. The ordering tests
  assert response order, not authorization order, for that reason.
- Variables of unselected operations are coerced too (design says
  all-operation validation); a required variable declared only by an unselected
  operation therefore rejects the request. Not tested; flagged for the design
  owner because it differs from the GraphQL spec.
- Production dispatch passes cost 0, so the dispatch-budget branch of the
  lifecycle is only reachable through replay traces.

## Early refusal and close

A loopback regression sends a 24 KiB request body and a separate oversized
header. Before the fix, both responses could terminate after the headers with
a reset. The test checks the complete JSON body, 413 or 400 status, graceful
EOF, and zero resolver calls. After sending its response the server shuts down
the write side and discards queued bytes without waiting, up to 32 reads of
8 KiB. Response delivery to peers that continue sending beyond that bound
is not guaranteed.

## Round 2 regression tests (`tests/round2_test.odin`)

The initial 50-test run exposed three malformed requests and two incorrect
expectations about arena cleanup. The corrected tests concatenate JSON fragments
literally. Both sweeps continue until a failure-free run and check for leaks
at every allocation point. Failed cache allocations during arena destruction
allow a successful result when the arena frees the block directly.

The tests cover these boundaries.

- Reused variable: 900 `Value`s are about 86 KiB, so 39 extra copies would
  add over 3 MiB of peak allocation; the test allows 512 KiB.
- Embedded variable: one `[$v]` costs 901 decoded + 901 copied nodes (fits
  10000); twenty cost about 18000 (refused as `input_value_nodes`).
- Wrapper: `response_bytes` 512 leaves 503 for data. `{"<500 a>":1` is 505.
- Non-null failure: `{"<496 a>":-1` is 502, plus `}` is 503 (fits); 497 does
  not. The `boomNN` error object is 80 bytes.
- Error accounting: the `boom` error object is 78 bytes, its section wrapper
  12, so data may hold 512 - 9 - 12 - 78 = 413. `{"<L>":-1,"boom":null}` is
  L + 19: L = 394 gives a response of exactly 512 bytes, L = 395 stops before
  the third root.

| Test | Finding |
| --- | --- |
| `duplicate_literal_keys_are_rejected` | F3 |
| `reused_variable_does_not_amplify_arena`, `variable_inside_literal_is_charged_per_copy` | F4 |
| `wrapper_bytes_are_reserved_before_later_roots`, `nonnull_root_failure_is_not_replaced_by_buffer_pressure`, `error_bytes_are_charged_before_later_roots` | F6 |
| `mount_default_cycle_and_depth`, `mount_allocation_failure_sweep` | F1, F5 |
| `transport_requires_server_and_identify` | F7 |
| `transport_allocation_failure_sweep` | F2 |
| `nonnull_root_failure_halts_dispatch`, `omitted_variable_in_literal_uses_default_and_null_suppresses_it`, `unselected_operation_variables_are_coerced`, `authorize_error_fails_closed`, `transport_internal_failure_maps_to_500`, `transport_cases_a_b_c_over_tcp` | F9 |

The mount tests also cover input objects in output position, excessive wrapper
depth and a 512-element default. Resolvers allocating from their arena parameter
are still outside these sweeps.

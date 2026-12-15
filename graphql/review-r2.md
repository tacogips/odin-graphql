# Independent GraphQL Implementation Review — Round 2

- **Reviewer:** Neon (`review`)
- **Scope audited:** All Round 2 changes across `graphql/` (`mount.odin`, `plan.odin`, `execute.odin`, `json.odin`, `ctx.odin`, `coerce.odin`, `transport/transport.odin`, `tests/round2_test.odin`, `tests/close_test.odin`, `tests/harness.odin`, `implementation.md`, `tests.md`), package boundaries via `deps.py`, and full Lean/Quint/replay verification via `mise run verify:graphql`.
- **Verdict:** **CHANGES REQUESTED**

All Round 2 production edits in `graphql/` and `graphql/transport/` compile cleanly under `-vet`, pass package boundary checks (`deps.py`), pass the full Lean/Quint/replay suite (`27/27`), and pass the loopback example. Independent code audit confirms that the production fixes for **F1–F8** are sound. However, the native consumer test suite fails **5 of 50 tests** in both `-o:none` and `-o:speed` (all 5 failures are in `graphql/tests/round2_test.odin`), leaving the **F6** `response_bytes` fixes unverified at runtime and breaking the `mise run test` gate. All 5 failures stem from two test bugs in `round2_test.odin` and are straightforward to fix.

---

## 1. Independent Verification Evidence

All commands were executed in the foreground from the repository root with scratch directories isolated via `scripts/odin_paths.py` and cleaned on exit. Complete logs are retained under `.raven/review-r2-logs/` and `.raven/graphql/logs/`.

| Check | Command | Exit | Expected | Result | Complete Log Path |
| --- | --- | ---: | ---: | --- | --- |
| Vet check (`graphql`) | `mise exec -- odin check graphql -no-entry-point -vet` | `0` | `0` | PASS | `.raven/review-r2-logs/01-odin-check-graphql.log` |
| Vet check (`graphql/transport`) | `mise exec -- odin check graphql/transport -no-entry-point -vet` | `0` | `0` | PASS | `.raven/review-r2-logs/02-odin-check-transport.log` |
| External tests (`-o:none`, memory tracking) | `mise exec -- odin test graphql/tests -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$scratch/tests-none"` | `1` | `0` | **FAIL (45/50 passed, 5 failed; 0 leaks/bad frees)** | `.raven/review-r2-logs/03-odin-test-none.log` |
| External tests (`-o:speed`, memory tracking) | `mise exec -- odin test graphql/tests -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$scratch/tests-speed"` | `1` | `0` | **FAIL (45/50 passed, 5 failed; 0 leaks/bad frees)** | `.raven/review-r2-logs/04-odin-test-speed.log` |
| Example build (`-vet`) | `mise exec -- odin build graphql/cmd/example -vet -out:"$scratch/example"` | `0` | `0` | PASS | `.raven/review-r2-logs/05-example-build.log` |
| Example loopback run | `"$scratch/example"` | `0` | `0` | PASS (`HTTP/1.1 200 OK`, `{"data":{"a":2,"b":3}}`) | `.raven/review-r2-logs/06-example-run.log` |
| Package boundary (`graphql`) | `mise exec -- python3 -B .agents/skills/odin-package-design/scripts/deps.py graphql --forbid graphql/transport --forbid graphql/cmd/example --forbid graphql/tests --forbid graphql/replay --forbid graphql/verify_lean --forbid vendor/raven` | `0` | `0` | PASS (`graphql` only) | `.raven/review-r2-logs/07-deps-graphql.log` |
| Package boundary (`graphql/transport`) | `mise exec -- python3 -B .agents/skills/odin-package-design/scripts/deps.py graphql/transport --require graphql --forbid graphql/cmd/example --forbid graphql/tests --forbid graphql/replay --forbid graphql/verify_lean --forbid vendor/raven` | `0` | `0` | PASS (`graphql`, `graphql/transport`) | `.raven/review-r2-logs/08-deps-transport.log` |
| Package boundary (`graphql/cmd/example`) | `mise exec -- python3 -B .agents/skills/odin-package-design/scripts/deps.py graphql/cmd/example --require graphql --require graphql/transport --forbid vendor/raven` | `0` | `0` | PASS (`graphql`, `graphql/cmd/example`, `graphql/transport`) | `.raven/review-r2-logs/09-deps-example.log` |
| Full proof/model/replay suite | `mise run verify:graphql` | `0` | `0` | PASS (`27/27` checks) | `.raven/review-r2-logs/10-verify-graphql.log` |

Failing tests (identical in both `-o:none` and `-o:speed`):
1. `tests.wrapper_bytes_are_reserved_before_later_roots` — got `BAD_REQUEST` instead of `RESOURCE_LIMIT` (`response_bytes`)
2. `tests.nonnull_root_failure_is_not_replaced_by_buffer_pressure` — got `BAD_REQUEST` instead of `RESOLVER` / `RESOURCE_LIMIT`
3. `tests.error_bytes_are_charged_before_later_roots` — got `BAD_REQUEST` instead of `Partial` (512 B) / `RESOURCE_LIMIT`
4. `tests.mount_allocation_failure_sweep` — `n=1: got None, want Out_Of_Memory`
5. `tests.transport_allocation_failure_sweep` — `n=18: status 200 err None` and `n=19: status 200 err None`

All 34 pre-existing tests (including `close_test.odin::large_refusal_eof`) and the other 11 new tests in `round2_test.odin` (`duplicate_literal_keys_are_rejected`, `reused_variable_does_not_amplify_arena`, `variable_inside_literal_is_charged_per_copy`, `nonnull_root_failure_halts_dispatch`, `omitted_variable_in_literal_uses_default_and_null_suppresses_it`, `unselected_operation_variables_are_coerced`, `authorize_error_fails_closed`, `mount_default_cycle_and_depth`, `transport_requires_server_and_identify`, `transport_internal_failure_maps_to_500`, `transport_cases_a_b_c_over_tcp`) **PASSED** with zero leaks or bad frees.

---

## 2. Round 1 Findings Disposition (F1–F9)

| ID | Production Code Status | Test Verification Status | Notes |
| --- | --- | --- | --- |
| **F1** | **Resolved** (`mount.odin:24, 128-151, 296-330`) | **Blocked by test bug** (`R2-2`) | `ra` threaded into `validate_schema`/`check_defaults`; `color` allocation checked; `input_cycle` runs before `check_defaults`. `mount_allocation_failure_sweep` fails at `n=1` due to `if fa.failed` assertion bug and only exercises a single 16 KiB block. |
| **F2** | **Resolved** (`transport.odin:103-234, 265-292, 356-437`) | **Blocked by test bug** (`R2-2`) | Zero `context.temp_allocator` usage; `parse_head` scans in place and checks slice/append errors (`Reject.oom` -> `500` + `.Out_Of_Memory`); `write_response` uses `[256]byte` stack buffer; `reject_response` uses `[4096]byte` stack `mem.Arena`. All 18 real OOM injection points (`n=0..17`) passed with valid `500` JSON and 0 leaks; `n=18, 19` failed only because of `if fa.failed`. |
| **F3** | **Resolved** (`plan.odin:113-121`) | **PASS** (`duplicate_literal_keys_are_rejected`) | Duplicate keys rejected across all object literals (input objects, `JSON`, nested lists, variable defaults, merge-conflict probes). Minor redundant loop remains at `plan.odin:135-139`. |
| **F4** | **Resolved** (`plan.odin:158-172, 256-286`) | **PASS** (`reused_variable_does_not_amplify_arena`, `variable_inside_literal_is_charged_per_copy`) | Direct variable arguments borrow `vars[i].value` without re-copying (checking `.Null` for non-null locations and `.Absent` for defaults); variables embedded in literals charge `count_nodes(v)` per composite copy. |
| **F5** | **Resolved** (`mount.odin:155-200, 336-361`) | **PASS** (`mount_default_cycle_and_depth`) | `default_instantiates` allows non-expanding recursive defaults like `children: [Node!] = []` while rejecting `[{}]`; both `count_nodes_within` and `default_instantiates` are depth-bounded by `limits.depth`. |
| **F6** | **Resolved in code** (`execute.odin:109-112, 423-445, 698-706, 735, 752-778`, `json.odin:473, 486`, `ctx.odin:154`, `transport.odin:404`) | **Unverified at runtime** (`R2-1`) | Wrapper (`9` B) and error section (`12` B + per-error JSON) are charged into `e.o.limit` before later roots run; closing `}` checked before dispatching next root; failing non-null root with `rerr != .None` writes nothing to `e.o`; `}` skipped when `data_null`; all budget guards use `budget_can_charge`. All 3 tests failed with `BAD_REQUEST` due to `fmt.tprintf` `{` bug. |
| **F7** | **Resolved** (`transport.odin:27, 298-308, 323-325`) | **PASS** (`transport_requires_server_and_identify`, `large_refusal_eof`) | `server == nil || identify == nil` returns `.Invalid_Config` before `accept_tcp`; `finish_connection` shuts down `.Send` and drains bounded queued bytes before `net.close`. |
| **F8** | **Resolved** (`execute.odin:202-229, 757-765`, `verify.py:180-183`) | **PASS** (`verify:graphql` 27/27) | Every `lifecycle_*` bool return is checked and fails closed with `.Internal`. `verify.py` runs TLC with `cwd=RAVEN` (stale repo-root `_apalache-out/` from Round 1 still exists; see `R2-4`). Dispatch `cost = 0` remains disclosed in `implementation.md`. |
| **F9** | **Mostly resolved** (`round2_test.odin`) | **Partial** (`R2-3`) | Added 6 of the targeted F9 regression tests (all 6 PASS). Two minor schema-validation tests (`Input_Object` in output position, excess wrapper depth), resolver-arena OOM in `sweep_oom`, and refreshing `implementation.md`/`tests.md` remain. |

---

## 3. Actionable Round 2 Findings

### R2-1 (High — Test Bug / F6 Unverified at Runtime): Unescaped `{` / `}` in `fmt.tprintf` breaks all three F6 `response_bytes` tests
- **Locations:** `graphql/tests/round2_test.odin:142`, `162`, `172`, `189`, `200`
- **What is wrong:**
  - All five query builders pass raw JSON/GraphQL braces directly inside `fmt.tprintf`'s format string, e.g.:
    ```odin
    query := fmt.tprintf(`{"query":"mutation { %s: next b: next }"}`, alias)
    ```
  - In Odin's `core:fmt` (`core/fmt/fmt.odin:727`), `{` and `}` are format-specifier delimiters alongside `%`. Unescaped `{...}` inside a format string mangles the output, so `decode_envelope` rejects every request with `{"errors":[{"message":"Malformed request","extensions":{"code":"BAD_REQUEST"}}]}` (`80` bytes, `0` resolver calls) and none of the F6 `response_bytes` paths in `execute.odin` were actually executed.
- **Manual audit of F6 arithmetic:** Independent byte-by-byte verification of `execute.odin` confirms the test comments' hand-derived counts are exact:
  - `DATA_WRAPPER_BYTES = 9` (`{"data":` + `}`), `ERRORS_WRAPPER_BYTES = 12` (`,"errors":[` + `]`).
  - `wrapper_bytes_are_reserved_before_later_roots`: `{"` (2) + `500` + `":1` (3) = `505 > 503` (`512 - 9`), halting after root 1 (`counter == 1`, `calls == 1`).
  - `nonnull_root_failure_is_not_replaced_by_buffer_pressure`: `{"` (2) + `496` + `":-1` (4) = `502`, plus `}` = `503 <= 503` (root 2 `boomNN` runs, writes nothing, sets `data_null`, total `105 <= 512`); at `497`, `503 + 1 > 503` halts after root 1 (`calls == 1`).
  - `error_bytes_are_charged_before_later_roots`: `boom` error JSON is `78` B (`29 + 16 + 33`), leaving `512 - 9 - 12 - 78 = 413` B for data; `{"<L>":-1,"boom":null}` is `L + 19` B, so `L = 394` yields exactly `512` B (`Partial`) and `L = 395` trips line `752` (`budget_can_charge(413, 413, 1) == false`) before root 3 starts (`calls == 2`).
- **Actionable fix:**
  - Build those five JSON strings with `strings.concatenate({...}, context.temp_allocator)` or `fmt.tprintf("%s%s%s", ...)` (matching `boundary_test.odin:36, 203` and `harness.odin:256`), then re-run `odin test` in both `-o:none` and `-o:speed` to confirm F6 passes at runtime.

### R2-2 (High — Test Bug & Shallow Coverage): OOM sweeps misclassify benign `Dynamic_Arena` teardown allocations and `mount` sweep only hits block 0
- **Locations:** `graphql/tests/round2_test.odin:341-382`, `graphql/tests/round2_test.odin:404-460`
- **What is wrong:**
  1. Both `mount_allocation_failure_sweep` (line `368`) and `transport_allocation_failure_sweep` (line `442`) assert failure whenever `fa.failed` is true (`if fa.failed { expect Out_Of_Memory }`).
  2. In Odin `dev-2026-12` (`core/mem/allocators.odin:2040-2046`), `mem.dynamic_arena_destroy` calls `dynamic_arena_free_all` -> `dynamic_arena_reset`, which calls `append(&a.unused_blocks, a.current_block)` and **gracefully falls back to `free(a.current_block, a.block_allocator)` if that append fails**.
  3. Consequently, after all live request allocations succeed, teardown triggers one harmless OOM in `Req_Arena` (`n=1` in `mount_allocation_failure_sweep`, `n=18` in `transport_allocation_failure_sweep`) and one in `serve_connection`'s `scratch` arena (`n=19` in `transport_allocation_failure_sweep`). The operation legitimately succeeded with exact output and `0` leaks, yet `fa.failed` is `true`, causing false test failures. (Compare `transport_test.odin:302` and `boundary_test.odin:393`, which correctly branch on `if err == .None` and verify exact baseline output + `0` leaks.)
  4. Additionally, `mount_allocation_failure_sweep` uses a tiny 2-type schema whose entire validation fits in `Req_Arena`'s single 16 KiB block, so only `n=0` (allocating the first `color` slice) ever injects OOM; OOM inside `mode == 1` or `check_defaults` is never exercised.
- **Actionable fix:**
  - In `mount_allocation_failure_sweep`, branch on `if err == .None` vs `else` (asserting `err == .Out_Of_Memory`, counting `failures += 1`, and still terminating the loop when `!fa.failed`), and include a schema/default large enough to span >16 KiB (e.g. a wide default list/object) so OOM hits inside `check_defaults` as well.
  - In `transport_allocation_failure_sweep`, branch on `if serr == .None` (asserting `status == 200` and exact `{"data":{"item":{"id":"7"}}}` body) vs `else` (asserting `status == 500`, `serr == .Out_Of_Memory`, and `body == rejected("INTERNAL")`), while keeping `len(track.allocation_map) == 0` and `failures > 0` on every iteration. Note that all 18 real OOM points (`n=0..17`) already passed.

### R2-3 (Low — Remaining F9 Gaps & Minor Hygiene)
- **Locations:** `graphql/plan.odin:135-139, 181-194`, `graphql/tests/round2_test.odin`, `graphql/tests/harness.odin`, `graphql/implementation.md:63`, `graphql/tests.md:95`
- **What is wrong:**
  1. `graphql/implementation.md:63` and `graphql/tests.md:95` still state Round 2 edits were not compiled or run; they should be updated once `mise run test` passes cleanly.
  2. Two small F9 schema-validation cases (`Input_Object` in output position -> `.Position_Mismatch`; excessive `Type_Ref.wrap` depth -> `.Bad_Type_Ref`) and resolver-side `arena` allocations in `tests/harness.odin` (`obj`/`list`/`big`) remain untested (already transparently noted in `tests.md:119-120`).
  3. Minor hygiene in `graphql/plan.odin`:
     - Lines `135-139` duplicate the object-literal duplicate-key check already performed at lines `115-121` (harmless, can be removed).
     - `ast_to_value` (lines `181-194`) continues looping over remaining elements/fields after `charge` fails on an embedded variable; bounded by `container_entries`/`input_value_nodes` and safe because `fail` keeps the first error, but checking `if failed(w.c) { return {} }` avoids wasted work.
  4. Minor F6 nuance (non-blocking): `exec_root` (`execute.odin:698-712`) protects non-null roots with `rerr != .None` from buffer-pressure overwrite, whereas a non-null root returning `rerr == .None` with a malformed/null value (like `badNN`) writes `,"key":` before `complete()` runs and can hit `response_bytes` on the key write if the previous root left fewer than `len(key) + 4` bytes. Acceptable because the resolver returned `.None`, but worth keeping in mind.

### R2-4 (Info — Repo Hygiene): Stale `_apalache-out/` directory at repository root
- **Location:** `_apalache-out/` (repo root, timestamps `13:22`–`13:31`, predating coordinator's `verify.py` fix at `13:34`)
- **Observation:** Confirmed `graphql/verify.py:180-183` now runs `quint verify --backend=tlc` with `cwd=RAVEN` (`.raven/graphql`) and did **not** write to repo-root `_apalache-out/` during our `mise run verify:graphql` run. Coordinator should remove the stale `_apalache-out/` directory from the repo root.

---

## 4. What Passed Independent Audit

- **Production F1–F8 implementation:** Every Round 1 High and Medium production defect (`mount.odin` OOM/cycle/depth ordering, `transport.odin` zero-`temp_allocator` parsing + stack-arena OOM replies + `Invalid_Config` + half-close drain, `plan.odin` universal duplicate-key rejection and direct-variable borrowing / nested-copy charging, `execute.odin`/`json.odin` wrapper + error byte accounting and universal `budget_can_charge` usage, and fail-closed `lifecycle_*` return checks) is cleanly implemented and compiles under `-vet` with zero warnings.
- **Stdlib purity & package boundaries:** `graphql` imports only `core:{math,mem,slice,strconv,strings,unicode/utf8}`; `graphql/transport` imports only `graphql` and `core:{mem,net,strconv,strings,time}`. All three `deps.py` boundary gates pass.
- **Formal verification & replay:** `mise run verify:graphql` passes all `27/27` checks (Lean proof with zero `sorry` and standard axioms only, zero binding drift, 740-case FFI differential oracle, Quint TLC exhaustive BFS over 23,794 distinct states, 105 ITF trace replays with zero leaks/bad frees, and all 3 tamper checks failing at the exact mutated steps).
- **Zero memory leaks or bad frees:** Across all 50 native tests in both `-o:none` and `-o:speed` (including all 18 real OOM injection points in `transport_allocation_failure_sweep`), Odin's tracking allocator reported zero leaks and zero bad frees.

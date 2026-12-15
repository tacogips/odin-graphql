# Independent GraphQL Implementation Review — Round 3

- **Reviewer:** Neon (`review`)
- **Commit audited:** `c6c2ccc` (*Bound GraphQL coercion and result growth and exercise allocation failures*) — verified bit-for-bit identical to the current `graphql/` worktree (`git diff c6c2ccc -- graphql/` empty).
- **Scope audited:** Resolution of `R2-1`, `R2-2`, and `R2-3` in `graphql/tests/round2_test.odin`, `graphql/tests.md`, `graphql/implementation.md`, and cross-checks against `graphql/mount.odin`, `graphql/ctx.odin`, `graphql/plan.odin`, `graphql/execute.odin`, `graphql/transport/transport.odin`, and `graphql/tests/harness.odin`; independent execution of `mise run test:graphql` and `mise run verify:packages`.
- **Verdict:** **APPROVED**

All Round 1 High/Medium defects (**F1–F8**) and both Round 2 High blockers (**R2-1**, **R2-2**) are resolved and verified at runtime. `mise run test:graphql` passes **50/50** external consumer tests under `-vet` and `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` in both `-o:none` and `-o:speed` with zero memory leaks or bad frees, and builds and passes the loopback HTTP example. Package boundaries (`mise run verify:packages`) remain clean, and the production `.odin` files are unchanged from the verified Round 2 state that passed all **27/27** Lean/Quint/replay formal checks. Only non-blocking **Low** and **Info** items remain.

---

## 1. Independent Verification Evidence

All commands were executed in the foreground from the repository root with `TMPDIR`/`TMP`/`TEMP` isolated via `scripts/odin_paths.py` and cleaned on exit. Complete logs are retained under `.raven/review-r3-logs/`. Per Round 3 scope, another full formal verification run was intentionally not overlapped; the unchanged production code's `27/27` verification log from Round 2 is cited for traceability.

| Check | Command | Exit | Expected | Result | Complete Log Path |
| --- | --- | ---: | ---: | --- | --- |
| GraphQL test suite & loopback example | `mise run test:graphql` (`-o:none`, `-o:speed`, `-vet`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, `cmd/example`) | `0` | `0` | PASS (`50/50` in `-o:none`, `50/50` in `-o:speed`, `0` leaks/bad frees; loopback example `HTTP/1.1 200 OK`, `{"data":{"a":2,"b":3}}`) | `.raven/review-r3-logs/01-test-graphql.log` |
| Package boundaries | `mise run verify:packages` | `0` | `0` | PASS (`graphql`, `graphql/transport`, `graphql/cmd/example` dependency constraints satisfied) | `.raven/review-r3-logs/02-verify-packages.log` |
| Formal verification (carried over, production code unchanged) | `mise run verify:graphql` (Round 2 run) | `0` | `0` | PASS (`27/27` checks: Lean proof/axioms/FFI, Quint TLC, 105 replays, 3 tamper checks) | `.raven/review-r2-logs/10-verify-graphql.log` |

---

## 2. Round 2 Findings Disposition (`R2-1` – `R2-4`)

| ID | Severity | Status | Verification Details |
| --- | --- | --- | --- |
| **R2-1** | High | **Resolved** | `graphql/tests/round2_test.odin:142, 162, 172, 189, 200` replace unescaped `{`/`}` `fmt.tprintf` strings with literal `strings.concatenate(..., context.temp_allocator)`. Audit of all `printf(` calls across `graphql/tests/` confirms no remaining unescaped brace format bugs. All three F6 `response_bytes` tests (`wrapper_bytes_are_reserved_before_later_roots`, `nonnull_root_failure_is_not_replaced_by_buffer_pressure`, `error_bytes_are_charged_before_later_roots`) now execute the real `execute.odin` paths and pass with exact byte boundaries (`505 > 503`, `502 + 1 == 503` vs `503 + 1 > 503`, `394 + 19 + 9 + 12 + 78 == 512` exact `Partial` and `395` halting before root 3). |
| **R2-2** | High | **Resolved** | Both OOM sweeps now distinguish true failure (`err != .None` / `serr != .None`, asserting `fa.failed`, exact `.Out_Of_Memory`, exact `500` + `rejected("INTERNAL")` in transport) from benign `Dynamic_Arena` teardown fallback (`err == .None` / `serr == .None`, asserting exact baseline `200` `{"data":{"item":{"id":"7"}}}` body in transport), check `len(track.allocation_map) == 0` at every `n`, and loop until `!fa.failed` (`completed == true`). `mount_allocation_failure_sweep` (`round2_test.odin:348-393`) now includes a 512-element `[Int]` default (`512 * 72 = 36,864` B > 16 KiB initial `Req_Arena` block) and asserts `failures > 1`, proving OOM is exercised both in `validate_schema` (`color` slice) and inside `check_defaults` (`coerce_value`). Sticky `ra.oom` (`ctx.odin:28-34`, `mount.odin:24-27`) guarantees `mount` cannot silently return `.None` after any live arena allocation failure. |
| **R2-3** | Low | **Mostly resolved** | Added bad output type (`Input_Object` `"Node"` in output position -> `Config_Error.Position_Mismatch`, `round2_test.odin:324-326`) and excessive wrapper depth (`Type_Ref{name = "Int", wrap = {.List, .List}}` with `depth = 1` -> `Config_Error.Bad_Type_Ref`, `round2_test.odin:327-330`). Updated `implementation.md:63-65` and `tests.md:95-127` to reflect executed runs. Minor non-blocking items carried forward as `R3-1`–`R3-3`. |
| **R2-4** | Info | **Open (non-blocking)** | Stale gitignored `_apalache-out/` directory from Round 1 (timestamp `Dec 15 13:22`) still exists at the repository root. `graphql/verify.py:180-183` already directs TLC output to `.raven/graphql/_apalache-out/`. |

---

## 3. Remaining Non-Blocking Issues

### R3-1 (Low — Test Coverage): Resolver-side `arena` OOM not exercised by sweeps
- **Location:** `graphql/tests/harness.odin:63-77`
- **Detail:** Test helper constructors `obj` and `list` still allocate returned slices on `context.temp_allocator` rather than the resolver's `arena` argument. Consequently, `sweep_oom` and `transport_allocation_failure_sweep` do not inject OOM inside a resolver's request-arena allocations (already transparently documented in `graphql/tests.md:126-127`).
- **Impact:** Low. Engine-side `Req_Arena` OOM paths (mount, decode, parse, plan, coerce, execute, output, transport) are thoroughly swept with zero leaks.

### R3-2 (Low — Code Hygiene): Minor redundant check and loop continuation in `graphql/plan.odin`
- **Locations:** `graphql/plan.odin:135-139`, `graphql/plan.odin:181-194`
- **Detail:** Production code was intentionally preserved unchanged after passing `27/27` verification checks, leaving two harmless nits:
  1. `plan.odin:135-139` repeats the object-literal duplicate-key loop already performed unconditionally at `plan.odin:115-121`.
  2. `ast_to_value` (`plan.odin:181-194`) continues iterating remaining elements/fields after `charge` fails on an embedded variable; bounded by container/node budgets and safe because `fail` retains the first error, so it is purely a minor early-exit cleanup.

### R3-3 (Info — Documentation & Repo Hygiene): Minor stale lines in `tests.md` and leftover `_apalache-out/`
- **Locations:** `graphql/tests.md:5-6`, `graphql/tests.md:78`, `_apalache-out/`
- **Detail:**
  1. `graphql/tests.md:5-6` (the top Round 1 `## Verification` summary) still mentions "34 tests" while line `95` documents the current 50-test suite; `tests.md:78` still states unselected-operation variable coercion is "Not tested" even though `round2_test.odin:254` (`unselected_operation_variables_are_coerced`) now tests it.
  2. The gitignored Round 1 `_apalache-out/` directory at the repository root can be removed during coordinator cleanup.
  3. As noted in Round 2 (`R2-3`), a non-null root whose resolver returns `.None` with a malformed/null value (`badNN`) near `response_bytes` writes its key before `complete()` runs and can hit `response_bytes` before emitting `INTERNAL`; acceptable since the resolver returned `.None`.

---

## 4. Sign-Off Summary

- **Correctness & budgets:** All F1–F8 production fixes and their Round 2/3 regression tests are verified at runtime across both optimization levels (`-o:none` and `-o:speed`).
- **Memory safety:** `50/50` tests (including `mount`, `execute_json`, and loopback TCP `transport.serve_one` OOM sweeps) pass with `0` leaks and `0` bad frees under `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`.
- **Architecture & verification:** Package boundaries pass `mise run verify:packages`; loopback `cmd/example` exercises the same public APIs and passes; formal Lean/Quint/replay verification (`27/27`) remains valid for the unchanged production code.

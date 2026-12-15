# Independent GraphQL Implementation Review

- **Reviewer:** Neon (`review`)
- **Scope audited:** `graphql/` (`*.odin`, `transport/`, `cmd/example/`, `tests/`, `proofs/`, `specs/`, `replay/`, `verify_lean/`, `verify.py`, `design.md`, `design-review.md`, `implementation.md`, `tests.md`), package boundaries via `deps.py`, and reference Rust sources under `.raven/crates/`.
- **Verdict:** **CHANGES REQUESTED**

The architecture, package isolation, Lean budget proof, Quint TLC verification, replay/tamper checks, and external consumer test suite are solid and all currently green on `odin dev-2026-12`. However, independent code audit uncovered **4 High** and **4 Medium** actionable defects in `mount()` OOM safety, `transport` allocator/OOM ownership, `JSON` literal duplicate-key validation, variable-reuse arena amplification, recursive default cycle detection, and `response_bytes` accounting that should be fixed before sign-off.

---

## 1. Independent Verification Evidence

All commands were executed in the foreground from the repository root with scratch directories isolated via `scripts/odin_paths.py` and cleaned on exit. Complete logs are retained under `.raven/review-logs/` and `.raven/graphql/logs/`.

| Check | Command | Exit | Expected | Result | Complete Log Path |
| --- | --- | ---: | ---: | --- | --- |
| External tests (`-o:none`, memory tracking) | `odin test graphql/tests -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$scratch/tests-none"` | `0` | `0` | PASS (33/33) | `.raven/review-logs/01-odin-test-none.log` |
| External tests (`-o:speed`, memory tracking) | `odin test graphql/tests -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$scratch/tests-speed"` | `0` | `0` | PASS (33/33) | `.raven/review-logs/02-odin-test-speed.log` |
| Example build (`-vet`) | `odin build graphql/cmd/example -vet -out:"$scratch/example"` | `0` | `0` | PASS | `.raven/review-logs/03-example-build.log` |
| Example loopback run | `"$scratch/example"` | `0` | `0` | PASS (`HTTP/1.1 200 OK`, `{"data":{"a":2,"b":3}}`) | `.raven/review-logs/04-example-run.log` |
| Vet check (`graphql`) | `odin check graphql -no-entry-point -vet` | `0` | `0` | PASS | `.raven/review-logs/05-odin-check-graphql.log` |
| Vet check (`graphql/transport`) | `odin check graphql/transport -no-entry-point -vet` | `0` | `0` | PASS | `.raven/review-logs/06-odin-check-transport.log` |
| Package boundary (`graphql`) | `mise exec -- python3 .agents/skills/odin-package-design/scripts/deps.py graphql --forbid graphql/transport --forbid graphql/cmd/example --forbid graphql/tests --forbid graphql/replay --forbid graphql/verify_lean --forbid vendor/raven` | `0` | `0` | PASS (`graphql` only) | `.raven/review-logs/07-deps-graphql.log` |
| Package boundary (`graphql/transport`) | `mise exec -- python3 .agents/skills/odin-package-design/scripts/deps.py graphql/transport --require graphql --forbid graphql/cmd/example --forbid graphql/tests --forbid graphql/replay --forbid graphql/verify_lean --forbid vendor/raven` | `0` | `0` | PASS (`graphql`, `graphql/transport`) | `.raven/review-logs/08-deps-transport.log` |
| Full proof/model/replay suite | `python3 -Bu graphql/verify.py` | `0` | `0` | PASS (27/27 checks) | `.raven/review-logs/09-verify-py.log` |
| Vet check (`graphql/verify_lean` & `graphql/replay`) & import audit | `grep -n '^import ' ...` + `odin check graphql/replay -vet` + `odin check graphql/verify_lean -vet` | `0` (verify_lean), `1` (vendor/raven in replay) | — | INFO (`verify_lean` clean; `replay` clean, 4 `-vet` diagnostics are inside read-only `vendor/raven/quint-odin`) | `.raven/review-logs/10-imports-and-vet.log` |

Breakdown of key `verify.py` sub-checks (all logs under `.raven/graphql/logs/`):
- **Lean proof & axioms:** `lean -DwarningAsError=true graphql/proofs/Budget.lean` (`01-lean-proof.log`, exit `0`); `audit_axioms.py axioms` (`02-lean-axiom-audit.log`, exit `0`: 35 declarations, 22 theorems, standard axioms only: `propext`, `Classical.choice`, `Quot.sound`).
- **Lean bindings & FFI differential check:** `bindings.py` matches checked-in `graphql/verify_lean/budget_lean.gen.odin` with zero drift (`05-lean-bindings.log`, exit `0`); `verify_lean` ran 740 boundary cases agreeing across Lean, production Odin, and a 128-bit oracle (`08-verify-lean-run.log`, exit `0`).
- **Quint exhaustive model checking:** `quint typecheck` (`09-quint-typecheck.log`, exit `0`), 2000 random samples (`10-quint-random-invariant.log`, exit `0`), TLC exhaustive BFS (`11-quint-verify-tlc.log`, exit `0`: 65,755 states generated, 23,794 distinct states, depth 10, 0 violations).
- **Witness trace generation (expected exit `1`):** all 5 scenarios (`empty_plan`, `last_denial`, `exact_exhaustion`, `ordered_multi`, `output_abort`) exited `1` as expected (`12`–`16-*.log`) and wrote ITF traces; 100 random traces generated (`17-trace-random.log`, exit `0`).
- **Lifecycle unit tests & replay:** 3/3 unit tests passed (`19-lifecycle-unit-tests.log`, exit `0`); 105 original traces replayed with `leaks=0 bad_frees=0` (`20-replay-original.log`, exit `0`).
- **Tamper checks (expected exit `1` + `STATE_MISMATCH`):**
  - `initial-used`: exit `1` at `step 0` (`21-tamper-initial-used-fails.log`).
  - `calls-key`: exit `1` at `step 5` (`22-tamper-calls-key-fails.log`).
  - `decision-input`: exit `1` at `step 2` (`23-tamper-decision-input-fails.log`).

---

## 2. Actionable Findings

### F1 (High — Resource Ownership / Crash): `mount()` panics on OOM and passes a disconnected `Req_Arena` to `check_defaults`
- **Locations:** `graphql/mount.odin:136-145`, `graphql/mount.odin:244-273`
- **What is wrong:**
  1. At `mount.odin:262-264`, `color := make([]u8, n)` is not checked for allocation failure (`len(color) != n`). When `n > 0` and `mount`'s arena hits OOM, `color` is `nil` and `color[i]` panics with an out-of-bounds crash instead of returning `Config_Error.Out_Of_Memory`.
  2. At `mount.odin:137-138`, `check_defaults` initializes a stack-local zeroed `ra := Req_Arena{}` instead of passing `mount`'s `ra` pointer. Inside `coerce_value`, `failed(&c)` inspects `c.arena.oom` on that dummy zero struct (always `false`) rather than `mount`'s active arena.
  3. `validate_schema` runs `check_defaults` (lines `244-258`) *before* `input_cycle` (lines `260-273`), so an expanding default cycle recurses up to `limits.depth` allocating temporary objects before cycle detection ever executes.
- **Actionable fix:**
  - Thread `mount`'s `^Req_Arena` into `validate_schema` and `check_defaults`.
  - Check `len(color) != n` (or `ra.oom`) after `make([]u8, n)` in `validate_schema` and return `.Out_Of_Memory`.
  - Run `input_cycle` before `check_defaults`, and add an OOM sweep test for `mount()` in `graphql/tests/`.

### F2 (High — Resource Ownership / Memory Leak): `transport` leaks `context.temp_allocator`, silently drops headers on OOM, and sends invalid empty-body `500` on OOM
- **Locations:** `graphql/transport/transport.odin:102`, `142`, `146`, `152`, `167`, `236`, `356-359`, `373-379`
- **What is wrong:**
  1. `serve_connection` creates a per-connection `scratch` `Dynamic_Arena` backed by `allocator` (`transport.odin:296-299`), yet `content_type_ok` (line `102`), `parse_head` (lines `142, 146`), and `write_response` (line `236`) bypass `scratch` and allocate directly on `context.temp_allocator` without ever freeing or resetting it. Any host calling `serve_one` in a loop without resetting `context.temp_allocator` per request leaks memory on every connection, and OOM/tracking allocators passed to `serve_one` do not observe these allocations.
  2. `parse_head` ignores allocation errors on `make([dynamic]Header, ..., allocator)` and `append(&hs, ...)` (lines `152, 167`). If `scratch` runs out of memory, `head.headers` can be silently truncated or empty when passed to `identify`.
  3. On OOM at line `357` (`make([]byte, want, allocator)`) or line `373` (`execute_json` returning `.Out_Of_Memory`), `reject_response` calls `gql.error_response(..., allocator)` using the *already-exhausted* `allocator`. That allocation fails and produces an empty `resp.body`, so `write_response` sends `HTTP/1.1 500 Internal Server Error` with `Content-Type: application/json`, `Content-Length: 0`, and an invalid empty body.
- **Actionable fix:**
  - Route all `parse_head`, `content_type_ok`, and `write_response` allocations through `scratch` (or stack buffers / zero-allocation scanning without `strings.split`), checking allocation errors and returning `500, .Out_Of_Memory` on failure.
  - Format fixed transport error responses (especially `500 INTERNAL` on OOM) using a stack buffer or constant JSON literal so OOM never requires heap allocation to reply cleanly.
  - Add an OOM injection test for `transport.serve_one` using `Fail_Alloc` + `Tracking_Allocator`.

### F3 (High — Conformance / Validation): Duplicate keys in `JSON` scalar object literals are not rejected and break field-merge conflict checks
- **Locations:** `graphql/plan.odin:136-142`, `graphql/parser.odin:739-764`, `graphql/coerce.odin:93-103`
- **What is wrong:**
  - `check_var_refs` checks for duplicate keys in object literals only when the target type is a schema `Input_Object` (`plan.odin:127-131`). When the target type is `JSON` (`plan.odin:136-142`), duplicate literal keys are never rejected (neither there nor in `parser.odin:739-764`).
  - Consequently, `{ echo(v: { a: 1, a: 2 }) }` succeeds and emits invalid duplicate-key JSON `{"data":{"echo":{"a":1,"a":2}}}`, violating `design.md` ("Reject ... duplicate/unknown literal input-object keys").
  - Worse, `value_equal` (`coerce.odin:93-103`) compares objects by checking `len(a.fields) == len(b.fields)` and looking up each key of `a` via `value_get(b, f.name)` (which always returns the *first* match). With duplicate keys permitted in `JSON` literals, `{ x: 1, x: 1 }` wrongly compares equal to `{ x: 1, x: 2 }`, defeating field-merge argument conflict detection.
- **Actionable fix:**
  - Reject duplicate field names in every GraphQL object literal either in `parser.odin:739-764` or in both branches of `plan.odin:113-142` (`VALIDATION`).
  - Add tests covering duplicate literal keys for both `Input_Object` and `JSON` arguments.

### F4 (High — Resource Budget / Arena Amplification): Reused variables are deep-copied on every argument use without charging `input_value_nodes`
- **Locations:** `graphql/plan.odin:242`, `259`, `graphql/coerce.odin:141-172`, `225-269`, `284-321`
- **What is wrong:**
  - `plan_op` coerces each variable once from `variables` into `vars[i].value` (`plan.odin:533`).
  - Later, `coerce_args` resolves `$v` via `ast_to_value` (`plan.odin:242`) and unconditionally invokes `coerce_value` *again* (`plan.odin:259`). For `List`, `Input_Object`, and `JSON` values, `coerce_value` / `coerce_json_any` allocates fresh arena slices and copies the entire subtree on *every* argument occurrence without charging `input_value_nodes`.
  - This contradicts `design.md` ("Charge materialized defaults and newly created wrapper/object copies against `input_value_nodes`; borrow unmodified coerced variable subtrees without double-charging") and allows up to ~64x arena memory amplification (e.g., one 5,000-element `$big: [String]` variable referenced in 64 root fields allocates 320,000 `Value` structs while charging only 5,001 `input_value_nodes`).
- **Actionable fix:**
  - In `coerce_args` (and inside composite literal coercion when an element/field is a direct `.Var` whose type matches the target type modulo outer `Non_Null`), borrow `vars[i].value` directly without re-coercing or copying. Only allocate/charge when constructing a new wrapper/object copy (e.g., singleton wrapping or literal containers).

### F5 (Medium — Schema Validation): `mount()` falsely rejects valid non-expanding recursive defaults and lacks a depth guard in `count_nodes`
- **Locations:** `graphql/mount.odin:139`, `graphql/mount.odin:286`
- **What is wrong:**
  1. `input_cycle` mode 1 (`mount.odin:286`) sets `follow = f.has_default && f.default.kind != .Null`. For a valid non-expanding recursive input object such as `input Node { children: [Node!] = [] }`, `f.default.kind` is `.List` (`!= .Null`), so `mount()` falsely rejects it as an expanding default cycle (`.Bad_Default`).
  2. `check_defaults` (`mount.odin:139`) calls recursive `count_nodes(f.default)` before `coerce_value` enforces `limits.depth`, so a hostile or buggy deeply nested host default can recurse unboundedly before the depth limit triggers.
- **Actionable fix:**
  - In `input_cycle` mode 1, only follow an edge to input type `T` when the default value actually instantiates at least one `T` object (e.g. a non-empty list containing an object, or an object value; not `null` or `[]`).
  - Bound `count_nodes` with `limits.depth` (or check depth while counting).

### F6 (Medium — Budget Placement & Proof Correspondence): `response_bytes` wrapper slack, `data_null` overwrite, and unguarded `Out` arithmetic
- **Locations:** `graphql/execute.odin:662-667`, `690`, `714-717`, `graphql/json.odin:473`, `486`
- **What is wrong:**
  1. `execute_plan` initializes `e.o` with `limit = c.limits.response_bytes` (`execute.odin:690`) without accounting for the 9-byte `{"data":}` wrapper added at lines `723, 741`. If root 1 writes `response_bytes - 4` bytes into `e.o`, root 1 succeeds and **root 2 (including a mutation) runs**, only for the final wrapper assembly at line `742` to fail with `RESOURCE_LIMIT` (`response_bytes`). That violates Invariant 4 ("Charges precede work. After terminal failure no further resolver starts").
  2. In `exec_root` (`execute.odin:661-667`), `ex_byte(e, ',')` and `ex_string(e, node.key)` write to `e.o` *before* checking `rerr != .None`. Similarly, `execute_plan` line `714` executes `ex_byte(&e, '}')` even when `data_null == true` (when `e.o` is about to be discarded). If a non-null root fails near `response_bytes`, `e.o` can overflow and replace the true `RESOLVER`/`INTERNAL` `"data":null` failure with a spurious `RESOURCE_LIMIT` (`response_bytes`).
  3. `json.odin:473, 486` (`out_put` / `out_byte`) uses raw `len(s) > o.limit - len(o.data)` instead of the Lean-verified `budget_can_charge(u64(o.limit), u64(len(o.data)), u64(len(s)))`.
- **Actionable fix:**
  - Reserve the 9 wrapper bytes in `e.o.limit` (safe because `MIN_RESPONSE_BYTES == 512`).
  - Handle `rerr != .None` for non-null roots before appending to `e.o`, and skip `ex_byte(&e, '}')` when `data_null` is already `true`.
  - Guard `out_put` and `out_byte` (and `body_bytes` / `document_bytes` checks) with `budget_can_charge` so every budget check uses the Lean-verified predicate.

### F7 (Medium — Transport Robustness): Early rejection without half-close/drain can RST replies; `nil` `server`/`identify` unchecked
- **Locations:** `graphql/transport/transport.odin:260-282`, `301-353`
- **What is wrong:**
  1. On early rejections (`400` oversized header, `404`, `405`, `415`, `413`, `401`), `serve_one` writes the error response and immediately calls `net.close(client)` without shutting down the write half and draining unread client bytes. As noted in `tests.md`, when a client has sent unread bytes beyond the initial 16 KiB header read buffer, closing immediately can emit TCP RST and drop the HTTP error reply before the client reads it.
  2. `serve_one` does not validate `server == nil` or `identify == nil`, leading to a nil-pointer dereference if called improperly.
- **Actionable fix:**
  - Guard `server == nil || identify == nil` at the start of `serve_one` (returning a typed `Serve_Error`).
  - On early rejection after `write_response`, call `net.shutdown(client, .Send)` and drain a bounded byte count under a short receive timeout before `net.close(client)`.

### F8 (Medium — Proof / Model Correspondence & Verification Hygiene): Partial `Lifecycle` wiring in `execute.odin` and `_apalache-out/` written to repo root
- **Locations:** `graphql/execute.odin:188-215`, `695-707`, `graphql/verify.py:179`
- **What is wrong:**
  1. While `graphql/specs/admission.qnt`, `graphql/lifecycle.odin`, and `graphql/replay` correspond tightly (verified across 23,794 TLC states, 105 replays, and 3 tamper checks), `execute.odin` only exercises a subset of `Lifecycle`:
     - `lifecycle_check` is always called with `valid = true` (validation happens earlier in `plan_op`) and `cost = 1` per merged root (which can never exceed `limits.root_fields` because `walk_sels` already charged unmerged roots).
     - `lifecycle_dispatch` is always called with `cost = 0` (`execute.odin:704`), so the dispatch `Resource_Limit` branch is reachable only in Quint replay, not production execution (disclosed in `implementation.md:36-42`).
     - `execute.odin` ignores the `bool` return values of `lifecycle_begin`, `lifecycle_check`, `lifecycle_seal`, `lifecycle_dispatch`, and `lifecycle_finish` (lines `194, 199, 210, 704, 707`).
  2. `verify.py:179` runs `quint verify --backend=tlc` with `cwd=ROOT`, causing Apalache to create `_apalache-out/` directly in the repository root rather than under `.raven/` or the scratch directory.
- **Actionable fix:**
  - Check return values of `lifecycle_*` in `execute.odin` (failing closed with `.Internal` if a transition ever returns `false`). If keeping `cost = 0` on dispatch, document clearly in `review`/docs which branches are covered by `Lifecycle` replay vs `Ctx` counters.
  - Run `quint verify --backend=tlc` with `cwd=scratch` (passing `os.path.join(ROOT, SPEC)`) so `_apalache-out/` stays inside the isolated scratch directory and is cleaned up on exit.

### F9 (Low — Documented Deviations, Confirmed Design Behavior & Test Gaps)
- **Documented deviations from `design.md` (already recorded in `implementation.md`):**
  - *Authorization order (`execute.odin:195-208` vs `design.md:54`):* authorizes once per merged root key in plan order (included roots first, then skipped-only roots) rather than per textual occurrence in strict source order. Because merged occurrences have identical schema field and structurally equal coerced arguments and `authorize` is side-effect free, allow/deny security equivalence holds, though policy-log order differs when a skipped root precedes an included root.
  - *Depth-bounded recursion (`parser.odin`, `plan.odin`, `coerce.odin`, `execute.odin` vs `design.md:50, 93`):* uses recursion capped by `MAX_DEPTH_LIMIT = 256` instead of explicit iterative stacks (fragment cycle/reachability checks in `execute.odin` are iterative). Safe against stack overflow at depth 256, but deviates from the design's iterative-stack wording.
- **Confirmed intentional behavior (flagged in `tests.md`):**
  - *Unselected-operation variable coercion (`plan.odin:513-543`):* binding and coercing variables for *every* operation (including unselected ones) matches both `design.md:48-54` and `.raven/crates/services/noko-graphql/src/preflight.rs:255-280, 336-350` (required so all-operation root authorization receives coerced arguments). Not a bug, but should have an explicit regression test.
- **Remaining test & doc gaps:**
  - No test of a **non-null root** failing with `.Resolver` or `.Internal` and halting subsequent root dispatch with `"data":null`.
  - No test of an **omitted variable inside an input-object literal** (triggering field default) vs an **explicit `null`** (suppressing default).
  - No test of `Decision.Error` failing closed to `FORBIDDEN`, nor HTTP `500` transport status mapping.
  - No test of `mount()` OOM, `serve_one()` OOM, `Input_Object` in output position, or excessive type wrapper depth.
  - Cases A, B, and C's `C_DOC` are exercised via `execute_json` only, not over real loopback TCP via `serve_one` (`design.md:113`).
  - `tests/harness.odin` resolvers allocate return slices on `context.temp_allocator` rather than their `arena` parameter, so `sweep_oom` does not exercise resolver-side request-arena OOM.
  - `graphql/implementation.md` and `graphql/tests.md` still claim no code has been compiled or executed and should be refreshed after fixes land.

---

## 3. What Passed Independent Audit

- **Core invariants & security boundaries:** Admission runs strictly before any resolver; zero resolver calls on any envelope, syntax, unsupported-feature, selection, fragment, validation, coercion, budget, or policy failure. Hidden vs absent fields (including mutations on a query-only schema) return byte-for-byte identical `UNKNOWN_FIELD` errors without echoing untrusted names. Callback allocator isolation (`ctx.odin:60-70`) properly restores the caller's allocator around `authorize` and `resolve`, verified by `callbacks_do_not_inherit_request_arena`.
- **Package boundaries & stdlib purity:** `graphql` imports only `core:{math,mem,slice,strconv,strings,unicode/utf8}` (zero network, filesystem, process, or `vendor/raven` dependencies). `graphql/transport` imports only `graphql` and `core:{mem,net,strconv,strings,time}`. Both pass `deps.py` and `odin check -vet`.
- **Executable example & external consumer coverage:** `graphql/cmd/example` and `graphql/tests` both exercise the same public `graphql` and `graphql/transport` APIs over real IPv4 loopback TCP, including a threaded client splitting reads across the `\r\n\r\n` header boundary.
- **Formal verification:** `Budget.lean` proves the exact `UInt64` guard `u <= L && c <= L - u` with zero `sorry` and zero extra axioms, matching `budget.odin` across 740 boundary differential cases. `admission.qnt` passes exhaustive TLC checking with zero invariant violations, and `graphql/replay` replays all 105 ITF traces with zero leaks/bad frees while rejecting all 3 tamper mutations at the exact mutated steps.

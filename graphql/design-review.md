# GraphQL Server Design Review

- **Target reviewed:** `graphql/design.md`
- **Reviewer:** Neon (`design-review`)
- **Final Verdict:** **APPROVED WITH IN-PLACE REPAIRS** — all blocking and high-severity gaps identified during review have been repaired in place in `graphql/design.md`. The design is ready for implementation and verification.

## 1. Reference Sources Audited

- Repository policy & skills:
  - `AGENTS.md`
  - `.agents/skills/odin-package-design/SKILL.md` and `.agents/skills/odin-package-design/scripts/deps.py`
  - `.codex/skills/odin-coding/SKILL.md`, `.codex/skills/raven-lean/SKILL.md`, `.codex/skills/raven-quint/SKILL.md`
  - `mise.toml`, `scripts/odin_paths.py`, `README.md`
- Rust SDK reference (`.raven/crates/sdk/noko-tool-kit/`):
  - `src/graphql/{mod,ast,lexer,parser,validator,coerce,runtime,projection}.rs`
  - `tests/graphql_{boundaries,budget_proptest,validation,tier_isolation,tier_proptest}.rs`
- Rust Service reference (`.raven/crates/services/noko-graphql/src/`):
  - `lib.rs`, `principal.rs`, `authorization.rs`, `schema/execution.rs`
  - `preflight.rs`, `preflight/{fragments,limits,routine}.rs`
  - `definition/{mod,source_tests}.rs`
- Vendored Raven toolchain (`vendor/raven/`):
  - `cli/{main,lean,quint,util}.odin`
  - `lean-odin/{audit_axioms.py,bindings.py}`
  - `quint-odin/{codegen.py,driver.odin,replay.odin}`
  - `examples/{kv_lease,counter_declarative,rate_limiter}/` and `specs/{kv_lease,counter}.qnt`

## 2. Findings and In-Place Repairs

### F1 (High / Blocking): Vendored `vendor/raven` path assumptions & Quint action schema contradiction
- **Original issue:** `graphql/design.md` instructed running `raven-quint` codegen (`kv_lease` manifest pattern) and checking drift, while also requiring `op = "init"` in the post-state.
  1. `vendor/raven/quint-odin/codegen.py:105` hardcodes `q_import = os.path.relpath("quint-odin", out_dir)`, which emits `import q "../../quint-odin"` from repo root — a broken path because Raven is vendored at `vendor/raven/quint-odin` and cannot be modified. Likewise, `vendor/raven/cli/{quint,lean}.odin` hardcode `quint-odin/...` and `lean-odin/...` relative to CWD.
  2. `vendor/raven/specs/kv_lease.qnt` uses a sum-typed `var last: Action` (`Init`), whereas `op = "init"` is the flat-variable pattern (`specs/counter.qnt`, `examples/counter_declarative`, `raven-quint/SKILL.md`).
- **Repair applied:** Documented direct repo-root invocation of `lean`, `quint`, `vendor/raven/lean-odin/{audit_axioms.py,bindings.py,runtime.c}`, and direct `q.Driver` + strict `itf.odin` decoders in `graphql/replay` importing `../../vendor/raven/quint-odin`. Standardized `graphql/specs/admission.qnt` on `op = "init"` + flat action/input variables.

### F2 (High): Missing Lean/Quint package layout, scalar FFI signatures, and `max(u64) + 1` boundary clarity
- **Original issue:** The package table omitted directories for `.lean`, `.qnt`, and the Lean verification binary, risking `libleanshared` leaking into `graphql/replay`. `bindings.py:13-15` accepts only scalar functions (`UInt8/16/32/64`, `Int8/16/32/64`, `Bool`, `USize`) with `^raven_[a-z0-9_]+$` names and >=1 parameter; the design did not specify the two scalar exports or how `max + 1` is exercised across `UInt64` FFI.
- **Repair applied:** Added explicit package boundaries (`graphql/specs`, `graphql/replay`, `graphql/proofs`, `graphql/verify_lean`, `graphql/tests`), concrete `deps.py` `--forbid`/`--require` rules, exact Lean exports (`raven_budget_can_charge` and `raven_budget_next_used`), and explicit boundary cases including `(u = max(u64), c = 1)`, `(u = 1, c = max(u64))`, and invalid prior state `u > L`.

### F3 (High): Incomplete error-code mapping, missing `UNAUTHENTICATED`, and hidden-mutation oracle risk
- **Original issue:**
  1. HTTP `401` identity refusal had no error code in the 11-code enum.
  2. Boundaries between `BAD_REQUEST`, `SYNTAX`, `UNSUPPORTED`, `UNKNOWN_FIELD`, `VALIDATION`, `COERCION`, `RESOLVER`, and `INTERNAL` were implicit.
  3. Behavior for a `mutation` operation on a query-only schema (empty mutation roots) was unspecified; returning `VALIDATION` on empty mutation roots while returning `UNKNOWN_FIELD` on a hidden mutation would leak schema existence (violating Invariant 2 and `graphql_tier_isolation.rs:117`).
- **Repair applied:** Added `UNAUTHENTICATED` for HTTP `401`, defined the complete 12-code mapping and pipeline stage order, fixed `UNKNOWN_FIELD` to cover both absent/hidden fields and mutations against a query-only schema with a fixed public message (never echoing field names), and separated `RESOLVER` (callback error) from `INTERNAL` (invalid resolver return shape/type/non-null violation).

### F4 (High): Unvalidated `Limits` contract in `mount` / `execute_json`
- **Original issue:** The budget section required rejecting `Limits` configurations too small for the largest fixed failure envelope, but `mount` did not accept `Limits` and `execute_json` only returned `(Response, Alloc_Error)` with no way to signal invalid limits.
- **Repair applied:** Added `validate_limits(limits) -> Config_Error` (checking positive values, safe upper bounds, and `response_bytes >= MIN_RESPONSE_BYTES`), passed `default_limits` into `mount`, and changed `execute_json` to return `(Response, Exec_Error)` distinguishing `.Invalid_Limits` and `.Out_Of_Memory`.

### F5 (Medium-High): JSON envelope vs variable depth off-by-two mismatch & missing canonical `extensions.limit` names
- **Original issue:**
  1. Counting JSON nesting depth from the outer envelope `{ "query": ..., "variables": { "v": ... } }` adds 2 levels before reaching a variable value, which would reject a depth-32 variable value at depth 30 (contradicting `graphql_boundaries.rs` / `validator.rs:34` where each variable value starts at depth 1).
  2. Canonical `extensions.limit` string identifiers were not enumerated.
  3. Document-wide vs per-operation accounting for `root_fields` and `fragment_expansions` was ambiguous.
- **Repair applied:** Specified that the top-level envelope object and `variables` map are fixed structural levels while each variable value starts at depth 1 against `limits.depth`; enumerated all 13 canonical `extensions.limit` names (`body_bytes`, `document_bytes`, `tokens`, `depth`, `container_entries`, `input_value_nodes`, `selections`, `aliases`, `root_fields`, `fragment_expansions`, `result_nodes`, `projected_nodes`, `response_bytes`); and clarified document-wide accounting across operations for `selections`, `aliases`, `root_fields`, and `fragment_expansions`.

### F6 (Medium-High): Underspecified schema, validation, merging, and output rules
- **Original issue:**
  1. Built-in scalar names (`Int`, `Float`, `String`, `Boolean`, `ID`, `JSON`) and root type names (`Query`, `Mutation`) were not explicitly reserved against user type collisions at `mount()`.
  2. Variables inside variable defaults, arguments on nested object fields, `NonNull(NonNull(...))`, and `true`/`false`/`null` enum values were not explicitly rejected.
  3. Field merge equality did not specify AST vs coerced/materialized arguments; empty filtered plans (`{"data":{}}`) were implied only in Quint; output singleton-to-list non-coercion and terminal resource-limit behavior during result/projection checks needed explicit statement.
- **Repair applied:** Added complete `mount()` validation rules, explicit rejection of variables in variable defaults and nested object arguments, coerced/materialized structural equality for compatible field merges, explicit `{"data":{}}` for all-skipped plans, explicit output scalar/list rules (no singleton coercion on output), and explicit terminal `RESOURCE_LIMIT` behavior (`"data":null`, stop dispatch) for raw result, projection, and response byte exhaustion.

### F7 (Medium): Loopback `serve_one` missing Odin context/allocator parameters & HTTP status precedence
- **Original issue:** `serve_one(listener, server, identify, limits)` lacked `identify_ctx: rawptr` (Odin procs have no closures) and `allocator`, and did not specify exact precedence among `400`, `404`, `405`, `415`, `413`, `401`, and `200`/`500`.
- **Repair applied:** Updated `serve_one` signature to include `identify_ctx: rawptr` and `allocator`, added `obs-fold`/`Expect`/bare CR-LF/signed `Content-Length` rejections, and specified the exact 8-step framing/status precedence and `execute_json` outcome-to-HTTP-status table.

### F8 (Medium): Quint `check` key deduplication and `dispatch`/`finish` terminal error transition
- **Original issue:** `check` did not explicitly deduplicate repeated compatible response keys when appending to `planned_keys`, which could violate the "no duplicate dispatch" invariant when matching `execute_json`'s merged root execution. The transition from `dispatch` on output exhaustion or non-null root error to `finish` needed an explicit guard preventing further dispatches.
- **Repair applied:** Specified deduplicated append on `planned_keys` in `check`, explicit `failure == "none"` guard on `dispatch`, `calls` appended before outcome check (modeling post-mutation output exhaustion), `finish` enabled on exhaustion or `failure != "none"`, and Odin unit tests for illegal transition no-op preservation.

## 3. Intentional Divergences from Rust References

The following differences from `.raven/crates/` are deliberate and accepted:
1. **Multi-operation & fragment support over SDK grammar:** Extends `sdk/noko-tool-kit` single-operation parser with multi-operation selection and fragments to support real `services/noko-graphql` documents (e.g., `preflight.rs`).
2. **Extra supplied variables ignored after budget accounting:** Differs from `sdk/noko-tool-kit/src/graphql/validator.rs:381` (`UNKNOWN_VARIABLE`) because multi-operation documents (`preflight.rs:336-350`) legitimately supply variables used by another operation.
3. **Serial multi-root mutations & serial queries:** Differs from SDK `validator.rs:363` (`MULTIPLE_MUTATIONS`) and `runtime.rs:184` (async concurrent query semaphore). Serial execution keeps Odin stdlib runtime deterministic, zero-thread, and aligned with Fixture C's sequential mutation counter test.
4. **Uniform `RESOURCE_LIMIT` error code across all budgets:** Differs from SDK `lexer.rs`/`parser.rs` (which returned `SYNTAX`) and `runtime.rs:372` (which returned `RESOLVER_SHAPE` for hidden result overflow). Uniform `RESOURCE_LIMIT` + canonical `extensions.limit` gives consistent typed budget reporting.
5. **No `reportAttempt`-specific body size exemption:** Differs from `services/noko-graphql/src/preflight.rs:22` (`GRAPHQL_MAX_REPORT_BODY_BYTES`), keeping the embedded library free of Noko-specific operations.
6. **No introspection on any surface:** Rejects all `__*` fields with `UNSUPPORTED` (matching `sdk/noko-tool-kit/src/graphql/parser.rs:132` and `services/noko-graphql/src/preflight.rs:221`), rather than allowing Read-scope introspection as in `services/noko-graphql/src/authorization.rs:40`.

## 4. Reviewed Invariants

Implementation, external consumer tests (`graphql/tests`), Lean proof (`graphql/proofs/Budget.lean`), and Quint model/replay (`graphql/specs/admission.qnt`, `graphql/replay`) must preserve all of the following:

1. **Admission precedes effects:** Zero resolver calls occur unless envelope decoding, sizing, lexing, parsing, unsupported-feature rejection, operation selection, fragment validation (including unreachable cycles), all-operation validation/coercion, input budget accounting, and all-root authorization (including skipped roots in unselected operations) all succeed.
2. **Identity and authority stability:** Only host-supplied identity establishes a principal; `identify` refusal returns HTTP `401` (`UNAUTHENTICATED`) before body allocation or core authorization; policy receives real `(op_kind, schema_field, coerced_args)` and fails closed; hidden and absent fields/types (including mutations on a query-only schema) produce byte-for-byte identical public errors without echoing field names or private resolver messages.
3. **Deterministic single-selection execution:** Only included roots of the selected operation execute, once per merged response key, serially in first-included occurrence order; empty filtered plans return `{"data":{}}` with zero calls; projection emits only requested keys in merged first-included order and preserves list order; errors follow traversal order; no map iteration order is ever observable.
4. **Monotonic fail-closed budget accounting:** Every counter is guarded by the Lean-verified `u <= L && c <= L - u` predicate; every counter remains `<= L`; failed charges leave `u` unchanged and halt the stage with `RESOURCE_LIMIT` and canonical `extensions.limit`; skipped branches, repeated spreads, unused variables, and unselected raw result fields are all accounted; after terminal failure (`RESOURCE_LIMIT` or null `data` root) no subsequent resolver starts.
5. **Bounded lifetimes and transport isolation:** Request arena owns all per-request allocations and releases via `defer` on every exit (including allocation failure); `Response` is destroyed once via `destroy_response`; loopback listener binds only `127.0.0.1`; each accepted socket has finite deadlines, processes at most one request (no pipelined second request), checks `Content-Length <= limits.body_bytes` before allocation, and closes once on every path.
6. **Package and verification isolation:** `graphql` has zero project/network/proof imports; `graphql/transport` imports only `graphql` + stdlib; `graphql/replay` replays real production transitions through `vendor/raven/quint-odin` (`q.Driver`) with passing original traces and failing tamper mutations; `graphql/verify_lean` audits zero extra axioms and differentially checks Lean `raven_` exports against production Odin budget arithmetic at all boundary values.

## 5. Verification Performed in This Step

- Performed full static cross-check of `graphql/design.md` against all reference Rust sources, `vendor/raven` CLI/Lean/Quint codegen scripts, `odin-package-design`, and `AGENTS.md`.
- No implementation code, Lean/Quint execution, or `mise run test` gate was run in this step (per `design-review` step scope: review and repair design only, do not implement).

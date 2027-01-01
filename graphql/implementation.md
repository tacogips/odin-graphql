# GraphQL implementation status

See [tests.md](tests.md) for executed checks and limitations. The implementation
uses the server contract in [design.md](design.md) and [design-review.md](design-review.md).

## Design findings

No new design findings were opened. The reviewed contract was implemented as
written, with the interpretation choices listed under "Decisions and deviations".

## Layout

| Path | Contents |
| --- | --- |
| `budget.odin` | `budget_can_charge`, `budget_next_used` (the guard proved in Lean), private `Counter`. |
| `lifecycle.odin` | Production admission/dispatch state machine (`Lifecycle`, `lifecycle_*`). |
| `types.odin` | Public schema, value, limit, error and response types. |
| `ctx.odin` | Request arena with sticky OOM flag, cumulative counters, `fail`/`charge`/`within`. |
| `json.odin` | Strict envelope/variable JSON decoder and bounded JSON output encoder. |
| `parser.odin` | Lexer, parser and private AST. |
| `coerce.odin` | `Server`, schema lookups, input coercion, variable type compatibility. |
| `plan.odin` | Static validation of every operation, directives, merging into the plan tree. |
| `mount.odin` | Server mounting, schema validation and result-depth rule validation. |
| `execute.odin` | Limits validation, JSON execution policies, fragment graph, authorization, dispatch, projection and output. |
| `transport/` | Loopback HTTP/1.1 (`listen`, `serve_one`). Imports `graphql` and `core:net` only. |
| `cmd/example/` | Runnable example: real TCP client and server in one process. |
| `tests/` | External consumer tests (Cases A to D, TCP framing, allocator-failure sweep). |
| `proofs/Budget.lean`, `specs/admission.qnt`, `replay/`, `verify_lean/`, `verify.py` | Proof, model, replay, Lean differential check and driver script (written by a helper; see below). |

## Mounted result-depth rules

Use `mount_with_result_depths(schema, authorize, host, limits, rules)` to
register a slice of `Root_Result_Depth` values. Each entry names a canonical
Query field returning built-in `JSON` or `JSON!`, an argument on that field
declared as `Boolean` or `Boolean!`, and a depth from 1 through
`MAX_DEPTH_LIMIT` (256). Ordinary mount validation runs first. The rule
checks run in slice order and return `Invalid_Limits` for an out-of-range
depth, `Duplicate` for a repeated field, `Bad_Name` for a missing Query field
or argument, and `Bad_Type_Ref` for an incompatible declared type. A failed
mount returns an empty wrapper. An empty rule slice gives ordinary execution.

Keep the returned `Result_Depth_Server` immutable. The host owns the rule
slice, schema, backing arrays, strings, defaults, callbacks and host context.
Keep them valid and their referenced storage stable through the last
synchronous use of any copy of the mount. Separate mounts can borrow the
same schema with different rules.

Pass the mount to `execute_json_with_result_depths` or
`execute_single_json_with_result_depths` for the corresponding execution
policy. A successful matching Query resolver gets a raw result depth ceiling
equal to the greater of its registered depth and the supplied execution
`limits.depth` when its coerced argument is Boolean true. A true default
can opt in. False, absence and nullable null use the ordinary ceiling.
Aliases use the canonical field name for matching. Mutations and both
ordinary executors use the execution depth, including when an ordinary
executor receives the wrapper's inner `Server`.

Depth starts at 1 for the raw result. Each list item and each object member
value adds one level. Execution limits still govern request admission and
all other budgets, including cumulative raw nodes, projected nodes, and
response bytes. A result depth failure after dispatch returns `Failed` with
null data and a pathless `RESOURCE_LIMIT` error for `depth`.

To use either rules-aware executor over HTTP, pass a synchronous
`Execute_Proc` to `transport.serve_one_with_executor` with a pointer to the
stable mount as the executor context. Forward the principal, complete body,
execution limits and allocator to the matching executor. For direct calls,
release the returned response once with `destroy_response` and the same
allocator. The transport releases it for HTTP calls.

## Decisions and deviations

- **Lifecycle wiring.** `execute_json` drives `Lifecycle` for the all-root
  authorization and dispatch phases. `check` is called once per merged root
  node (key = index in the plan-ordered root list) with `cost = 1` against
  `root_fields`; `dispatch` is called with `cost = 0` and
  `terminal_err = (result stage ended in a null root or RESOURCE_LIMIT)`.
  So the model's dispatch budget path (`resource_limit` on dispatch) is never
  taken by production; it is exercised only by replay traces.
- **Authorization order.** Authorization iterates merged roots per operation in
  plan order: roots with an included occurrence first (first included
  occurrence order), then roots reachable only through skipped branches.
  Design text says "source order"; the two differ only when a skipped
  occurrence of a key precedes the first included occurrence of another key.
  Authorization is once per merged root key, not once per textual occurrence.
- **Recursion.** Parser and planner recursion use `limits.depth`. Raw result
  inspection permits at most 256 levels, and its deepest possible call is
  the rejection at depth 257. The raw walk bounds the value passed to
  completion and the recursive JSON writer. The fragment cycle check and
  reachability are iterative. The design asked for iterative stacks for
  expansion; the depth cap makes the recursion bounded but it is not iterative.
- **Depth accounting.** Selection depth increments for fields and for each
  spread or inline fragment descent.
- **Input node accounting.** Parse charges every literal node; JSON variable
  nodes are charged at decode. Coercion charges only materialized defaults and
  singleton-list wrappers, not object copies that add nothing.
- **Extra types.** `error_response` is a public helper used by transport for
  fixed HTTP-level error bodies. `Outcome.Failed` marks `"data":null` results.
- **Transport.** Single-threaded; deadlines are a fixed 5 s (`IO_TIMEOUT`),
  not a parameter.
- **HTTP status.** `INTERNAL` maps to 500 only for rejected or null-data
  outcomes; partial data containing an `INTERNAL` error stays 200.

## Round 2 (review.md F1 to F9)

The production changes passed the 27 verification checks and loopback example.
[Review round 2](review-r2.md) identified five failing tests. The coordinator corrected
the request fixtures and allocator expectations and expanded the mount sweep.

| Finding | Change |
| --- | --- |
| F1 | `validate_schema` and `check_defaults` take mount's `^Req_Arena`; the colour array is checked and `Out_Of_Memory` returned; input-type cycles are checked before any default is coerced. |
| F2 | `transport` no longer touches `context.temp_allocator`: request line and headers are scanned in place, header allocations are checked (`Reject.oom` gives 500 and `Serve_Error.Out_Of_Memory`), fixed error bodies are built in a 4 KiB stack arena so an exhausted request allocator cannot yield an empty body. |
| F3 | `check_var_refs` rejects duplicate keys in every object literal (JSON targets included). |
| F4 | `coerce_args` borrows a variable used directly as an argument (null still fails a non-null location). A variable embedded in a list or object literal is copied, so its composite nodes are charged to `input_value_nodes` per copy. |
| F5 | `input_cycle` follows a default only when it builds an input object (`default_instantiates`); `count_nodes_within` and `default_instantiates` are bounded by `limits.depth`. |
| F6 | `{"data":` and `}` (9 bytes) are reserved in `Exec.o`. Each error's final size is charged when recorded, so the data allowance shrinks and a root that no longer fits (including the closing brace) stops dispatch. A failing non-null root writes nothing, and `}` is skipped when data is null. `out_put`, `out_byte`, body, document and Content-Length checks use `budget_can_charge`. |
| F7 | `serve_one` returns `Invalid_Config` for a nil server or identify callback. Drain after early refusal was done by the coordinator. |
| F8 | `execute.odin` checks every `lifecycle_*` result and fails closed with `INTERNAL`. Formal verification integration was assigned to the coordinator. |
| F9 | Regression tests in `tests/round2_test.odin`; harness gains `boomNN` and `badNN` roots. |

### Decisions

- **Errors are budgeted before later roots run.** The error section (12 bytes
  plus each error object and separators) is subtracted from the data allowance
  as soon as an error is recorded. The check on the finished root includes the
  closing `}`. A request whose partial output can no longer fit stops with
  `RESOURCE_LIMIT` (`response_bytes`) and `"data":null` rather than running
  more roots first.
- **Variables inside literals are charged, not borrowed.** A nested variable is
  copied by coercion, so each composite copy costs its node count. A scalar
  variable inside a literal is free as before.
- **Not changed.** The dispatch `cost = 0` and the authorization order
  deviations (see above) stand; they are disclosed, not defects.

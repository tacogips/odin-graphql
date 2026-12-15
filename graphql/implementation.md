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
| `mount.odin` | `mount` and schema validation. |
| `execute.odin` | `validate_limits`, `execute_json`, fragment graph, authorization, dispatch, projection, output. |
| `transport/` | Loopback HTTP/1.1 (`listen`, `serve_one`). Imports `graphql` and `core:net` only. |
| `cmd/example/` | Runnable example: real TCP client and server in one process. |
| `tests/` | External consumer tests (Cases A to D, TCP framing, allocator-failure sweep). |
| `proofs/Budget.lean`, `specs/admission.qnt`, `replay/`, `verify_lean/`, `verify.py` | Proof, model, replay, Lean differential check and driver script (written by a helper; see below). |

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
- **Recursion.** Walks (parser, planner, completion) recurse, bounded by
  `limits.depth <= 256` (`MAX_DEPTH_LIMIT`). The fragment cycle check and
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

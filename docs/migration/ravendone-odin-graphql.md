# Formal checks through raven alone, without the `.raven` link

Status: implemented, with the aggregate gate pending. The design was tried in a scratch clone. Base commit `a4cb76c`, which pins Raven `a3db4be`.
The tried change is `trial.patch` in the shared notes. It covers steps 1 to 6 of section 9, except the two comments of step 5, and applies cleanly to the base.
Tried without links: `verify:formal` (54 of 54, before `steps` was added), all models and replays again with `steps`, `verify:graphql`, `verify:packages`,
`builds:prepare`, `builds:migrate`, and `test:graphql` without its `speed` mode. Not tried: the aggregate `mise run test`, and the `speed` mode.

## 1. Verified gap

| Where | Today |
| --- | --- |
| `mise.toml:70-74` | `builds:prepare` and `builds:migrate` start `vendor/raven/cli/build_paths.py`, which the pinned Raven no longer has. `mise run test` ends at once: `can't open file .../build_paths.py`, exit 1. **No check of the project runs at the base commit.** |
| `mise.toml:30-36,45` | the first binary is built to `.raven/raven`, which needs the link that the broken task creates |
| `graphql/verify.py:129,132,139,174` | calls the deleted `audit_axioms.py` and `bindings.py`, and compiles `runtime.c` by hand |
| `graphql/verify.py:24-28` | writes logs, traces, runners and Lean output to fixed names below `.raven/graphql`; two runs at once share them |
| `graphql/verify.py` (`--backend=tlc`) | three models start Java. `http_dispatch` and `single_policy` were only simulated |
| `.agents/skills/odin-package-design/scripts/deps.py:42-110` | looks for `build_paths.py` and requires the link |
| `graphql/verify_lean/budget_lean.gen.odin:11-12` | stale: the pinned generator adds `private` to the two foreign declarations. Names, types and link names are the same |
| `graphql/replay/http_dispatch/main.odin` (`main`) | accepts exactly one trace, while `raven verify` passes all traces of a model in one call |
| `graphql/replay/single/main.odin` (`resolve`) | returns an integer for `item`, whose type is an object. See section 6 |

Without configuration `raven verify --list .` finds 16 parts and leaves the replays `http_dispatch` and `single` unresolved.

Raven's migration lists do not name this project, so the uses above come from a new `git grep` at the base commit.
What does not apply:

- Copies of Raven's tests, demo project or setup script: there are none.
- Extractions, `raven.model.json`, checked-in traces: there are none.
- Gekko, windows, threads: none in this slice.
- New Lean or Quint contracts: none. No product rule changes; the models only get names for inputs and scenarios.

## 2. User journey

```text
git submodule update --init --recursive
mise trust && mise install
mise run build:raven            # writes the ignored bin/raven
bin/raven veil install --check  # Requires a ready installation from the operator
mise run test
mise run verify:formal          # only models, proofs, bindings and replays
bin/raven verify graphql/specs/admission.qnt   # only one model and its replay
```

A checkout with old links runs `bin/raven builds unlink` once. One with a real `.raven` directory runs `mise run builds:migrate`
before any other Raven command: Raven refuses to merge two directories that both have content (tried).

## 3. Invariants

1. Every check of the base exists afterwards at the same or a larger scope (section 5).
2. No task needs, creates or reads `.raven`. The output directory comes only from `raven home --create`, `RAVEN_OUTPUT_DIR` or `RAVEN_RUN_DIR`.
3. Tasks that run at the same time share no output name: `raven verify` uses `verify.*`, each `raven builds run` its own `run.*`.
4. The transitions and invariants of the five models are unchanged. The state counts prove it: they equal those of TLC.
5. Production packages `graphql` and `graphql/transport` are not touched, and still do not import Raven.
6. No task name disappears. `build:raven` stays because another repository calls it.

## 4. Verdicts

Old engine: TLC or the simulator. New: Veil, every reachable state, no step bound.

| Model, `safe` | Old | New | Design cold / warm | Implementation |
| --- | --- | --- | --- | --- |
| `admission` | TLC, 23,794 states, holds | Veil, 23,794 states, holds | 177 to 251 s / 9 s | 16.9 s |
| `list_origin` | TLC, 2,017 states, holds | Veil, 2,017 states, holds | 119 to 163 s / 7 s | 5.4 s |
| `json_object` | TLC, 145 states, holds | Veil, 145 states, holds | 75 to 122 s / 10 s | 7.1 s |
| `http_dispatch` | simulator only, 2,000 samples of 6 steps | Veil, 20 states, holds | 63 to 80 s / 6 s | 11.4 s |
| `single_policy` | simulator only, 2,000 samples of 5 steps | Veil, 21 states, holds | 203 s / 6 s | 5.5 s |

- All 29 witnesses are violated as expected, 28 of them by the simulator. `w_ordered_multi` is too rare for 20,000 samples: Veil finds it, 186 s cold, 20 to 40 s warm. The implementation run took 36.1 s.
- The times were taken on a machine with other heavy work. Cold time is mostly the compilation of the checker. `admission` and `single_policy` each went past the three-minute guideline once and still gave a verdict.
- Remaining Java: none. `java` leaves `[tools]`. Checks without a verdict: none. No `engine` entry is needed.
- Runs saved: three TLC runs per execution. The number of Quint starts stays about the same (46 before), because each witness is still its own check. The larger saving is the rule in AGENTS.md to reuse results.

## 5. What replaces each old check

| Old check in `verify.py` | Line of `raven verify --list`, or where it stays |
| --- | --- |
| `*-proof`, `lean-axiom-audit`, `*-proof-no-gaps` | `proof graphql/proofs/*.lean`; the axiom audit now covers all four files, the text scan only two |
| `lean-exports`, `lean-c`, `lean-bindings`, `lean-bindings-drift` | `bindings graphql/verify_lean/budget_lean.gen.odin` |
| `*-typecheck`, `*-tests`, `*-invariant`, `trace-random` | `model graphql/specs/*.qnt` |
| `*-tlc`, `quint-verify-tlc` | `check graphql/specs/*.qnt (safe: veil)` |
| `trace-*`, `*-witness-*` | `refute graphql/specs/*.qnt (w_...)` |
| `*-replay-build` | `build graphql/replay...` |
| `replay-original`, `*-replay-<witness>` | `replay graphql/replay...`: 100 random traces and one trace per `run` |
| `lean-shared-lib`, `verify-lean-*` (740 cases) | stays in `verify.py`, through `raven lean run` |
| nine altered traces | stay in `verify.py` |
| `lifecycle-unit-tests` | moves to `test:graphql`, now with `-vet` and the bad-memory check |

**Witness traces.** `raven quint refute` writes no trace, but the old script replayed each witness natively. So every witness needs a `run` that reaches it.
Eighteen are already reached by an existing `run`; eleven new ones cover the rest (5 `admission`, 2 `list_origin`, 4 `json_object`). Several runs may reach the same witness.
This matters for `admission`: only about three random traces in a hundred reach a dispatch.

**Bounds.** `steps` in `raven.json` keeps the old trace lengths 12, 8, 3, 7 and 5. It limits only the random traces; Veil has no bound.
With the default 60 the `list_origin` part took 51 s instead of 9 s.

## 6. Finding: a wrong replay fixture

`raven verify` also replays traces of `single_policy` in ordinary mode. The case `skipped_fragment_alias` then failed: the model expects `Data`, the engine answered `Partial` with code `Internal`.
The engine is right. The fixture's resolver returns `v_int(1)` for `item: Item`. In single mode the request is denied before that resolver runs, so the four old traces never showed it.
Repair the fixture, not the model: return the object `{id: 1}`. After that all 100 random traces and the four runs pass.

## 7. Packages, API, ownership and failure

No public API of `graphql` changes. Verification programs only:

- `graphql/replay/http_dispatch`: `replay_trace :: proc(path: string) -> bool` serves one live request and replays one trace. `main` loops over all arguments.
  Exit codes follow the other runners: 0 all passed, 1 a trace failed, 2 usage, 3 memory error. `record_trace` owns the strings that `record_actions` borrows; `replay_trace` releases both on every path. One tracking allocator now also covers the live request.
- `graphql/replay/single`: `item_fields` is static data, borrowed by the response writer for one request.
- `graphql/verify.py`: refuses to start without `RAVEN_RUN_DIR`, writes only there, and exits 1 if any check fails. A missing scenario is a failure, never a skip. Raven keeps the directory after a failure.
- A stale binding, an unresolved file, or a missing Veil fails `verify:formal`; the message names the command that repairs it.

## 8. Acceptance

Expectations come from the old TLC counts, the Lean theorems, the 128-bit oracle in `verify_lean`, and the hand-written scenarios, not from the new output.

| Check | Expected |
| --- | --- |
| `mise run verify:formal` | 54 passed, 0 failed, blocked, unresolved or skipped |
| the `check` logs | exactly the state counts of section 4 |
| `mise run verify:graphql` | `all controls passed`; `verify_lean` reports 740 cases |
| `mise run test:graphql` | 3 lifecycle tests, 85 tests per mode, the example answers `HTTP/1.1 200 OK` |
| `mise run test` in a checkout without links | exit 0, and neither `.raven` nor `_apalache-out` appears |

Mutation controls. The nine altered traces run every time in `verify:graphql`. Run these four once by hand in a scratch copy and record the output:

| | Change | Must fail | Tried |
| --- | --- | --- | --- |
| M1 | `http_dispatch.qnt`: `dispatch` adds 2 to `calls` | `raven quint refute COPY safe` exits 0: `violated safe: simulator, 5 states` | yes |
| M2 | `lifecycle.odin:125`: `.Execution_Error` becomes `.None` | `replay graphql/replay`: `field failure: expected execution_error actual none` | yes |
| M3 | restore the integer resolver of section 6 | `replay graphql/replay/single` | yes |
| M4 | restore the old generated bindings | `bindings ...: stale` | yes |

### Implementation checks

The implementation run of `mise run --jobs 2 verify:formal` exited 0 in 185.59 s
with 54 passes and no failures, blocked parts, unresolved parts or skips.
The five exhaustive checks returned the counts in section 4. The lifecycle
package passed all three tests with the bad-memory check enabled.
The focused runtime comparison matched all 740 budget cases and detected all
nine trace alterations at the expected steps.

The scratch checks detected the double dispatch after five simulator states
(M1, exit 0), the lost execution error at step 5 (M2, replay exit 1), the
ordinary-mode fixture mismatch at step 3 (M3, replay exit 1), and stale
bindings (M4, verification exit 1). The aggregate suite and optimized
runtime tests remain open.

### The task

```toml
[tasks."verify:formal"]
depends = ["build:raven"]
description = "Check the models, proofs, bindings and replays"
run = "bin/raven verify --jobs 2"
```

## 9. Implementation instructions

Order: 1 to 6 make the checks run, 7 to 9 are text, 10 and 11 prove the result. After each Odin edit run the workflow's type check.

1. **`mise.toml`.** Add `[env]` with `_.path = ["./bin"]`. Remove `java`. Tasks:
   - `build:raven`: `mkdir -p bin`, then `odin build vendor/raven/cli -o:none -out:bin/raven`. No `depends`, no `self-link`.
   - `verify:formal`: section 8.
   - `verify:graphql`: depends `build:raven`; `bin/raven builds run -- python -Bu graphql/verify.py`.
   - `test:graphql`: depends `build:raven`; shell `bin/raven builds run -- sh -e -c`; drop `mkdir -p .raven`; first run `odin test graphql/replay -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$d/lifecycle-tests"`. Run `none` by default and retain `speed` behind `ODIN_CHECK_RELEASE=1`, per the owner’s build rule.
   - `verify:packages`: depends `build:raven`; commands unchanged.
   - `builds:prepare`: depends `build:raven`; `bin/raven home --create`.
   - `builds:migrate`: depends `build:raven`; `bin/raven builds migrate`, then `bin/raven builds unlink`.
   - `test`: depends on `verify:packages`, `verify:formal`, `verify:graphql`, `test:graphql`.
2. **`.gitignore`.** Replace `/.raven` and `/_apalache-out` by `/bin/`.
3. **`raven.json`.** For each model `steps` (section 5), `"verify": ["safe"]` and its `w_*` names under `refute`. Under `replays`: `graphql/replay/http_dispatch` with its model and the flag `-define:GRAPHQL_TRANSPORT_RECV_OBSERVER=true`; `graphql/replay/single` with its model.
4. **Models.** No condition or assignment may change.
   - `admission.qnt`: move the bodies of `begin`, `check` and `dispatch` to `begin_with(rc, lim)`, `check_with(key, valid, authorized, included, cost)` and `dispatch_with(cost, terminal)`. The old actions keep their `nondet` lines and call them.
   - Add the eleven runs, each ending in `.expect(not(w_NAME))`.
   - `http_dispatch.qnt`: add the nine `w_*` values that `verify.py` inserted into a temporary copy, with the same conditions.
5. **Odin.** The two replay programs as in sections 6 and 7. Renew the bindings with `bin/raven lean bindings --all`; never edit that file. Correct the comments that name `bindings.py` in `graphql/verify_lean/main.odin` and `graphql/proofs/Budget.lean`.
6. **Scripts.** Replace `graphql/verify.py` by the controls and the Lean comparison: per model one `raven quint simulate` with seed 42, one runner build with `-o:none`, then for each control original passes, altered copy exits 1 with the diagnostic **and** the step, original passes again. Read the trace directory from the line `ITF directory PATH (seed N)`; the path may contain spaces.
   Use 1,000 traces for `admission`, 100 for the others. The three `admission` controls take the first trace with a dispatch instead of the rare `ordered_multi`; mutation, step and diagnostic are the same. At most two models at once.
   Use `deps.py` from `vendor/raven/.agents/skills/odin-package-design/scripts/` and remove its legacy linked-binary fallback. Keep its pinned `bin/raven` lookup and installed Raven fallback.
7. **Mechanical text changes.** Find them with
   `git grep -nE '\.raven|_apalache-out|build_paths|audit_axioms|bindings\.py|raven-(lean|quint|ir) |mise run (prove|model|replay|run|build|build:cli|test:itf|test:quint)\b' -- ':!vendor' ':!graphql/*review*.md' ':!docs/migration'`

   | Found | Becomes |
   | --- | --- |
   | `raven-lean X`, `raven-quint X`, `raven-ir X` as a command | `raven lean X`, `raven quint X`, `raven ir X` (skill names stay) |
   | `mise run build:cli` | `mise run build:raven` |
   | `mise run prove`, `model`, `replay`, `test:itf`, `test:quint` | `raven verify PATH` for one part, `mise run verify:formal` for all |
   | `mise run run`, `mise run build`, `.raven/app` (starter project) | `mise run verify:graphql`, or the package being released; this repository has no starter app |
   | `.raven` as a place for output | `$RAVEN_RUN_DIR` below `raven builds run`, or the directory printed by `raven home --create` |
   | `.raven/crates/` (Rust sources, in prompts and `design.md`) | `crates/` of the read-only Rust checkout |
   | `quint verify ... --max-steps N`, TLC, Apalache as the normal engine | `raven quint verify MODEL --invariant NAME`; witnesses and mutants with `raven quint refute` |

   Take the changed paragraphs of the skills `odin-package-design`, `raven-ir` and `raven-quint` from Raven's own copies. Leave `Generated by raven-lean bindings` in the generated file.
   Files named `*review*.md` below `graphql/` are records of past runs and stay unchanged.
8. **AGENTS.md.** Replace the two sentences that name `.raven`: output goes to the directory of `raven home`, disposable files to `RAVEN_RUN_DIR`; an old link is removed with `raven builds unlink`. Add:

   ```text
   ## Fewer runs

   - While coding: `odin check` and the tests of the changed package.
   - Part finished: only its models and proofs, with `raven verify PATH`.
   - Review: read the logs. Repeat only what is missing, failed or outdated.
   - Same inputs, options and Raven commit already passed: reuse the result.
   - Complete test suite: once, before the merge.
   - What must hold: `raven quint verify`. What must be violated: `raven quint refute`.
     Exit 3 is no verdict and never a pass. At most two heavy searches at once.
   ```

   Put the same rules, in one sentence, into the `implement`, `test` and `review` prompts of `.riela/workflows/graphql-server`.
9. **README and package notes.** README: the commands of section 2, and "Veil model check" instead of "TLC model check". In `graphql/design.md` rewrite only "Verification contract"; in `list-origin.md` and `json-object.md` the names of the gates; in `tests.md` the verification paragraph, with the results of your own run.
10. **Drop the links here.** Run `bin/raven builds unlink`. It removes only the two managed links and keeps their content. Without it they show up as untracked files.
11. **Prove it.** Run the focused implementation checks and M1 to M4 in a scratch copy. The independent gate runs the aggregate suite. Check that the search of step 7 finds only the `builds unlink` line and the generated header. Confirm that no tracked file contains a machine path or user name. Add your own times and any difference to section 4. A different verdict or state count is a finding: report it and stop.

## 10. What consumers change

Read from the neighbouring checkouts; nothing was edited there.

- **noko** (`vendor/odin-graphql`) imports only `graphql` and `graphql/transport` and names their directories in its dependency rules. Both keep their files, so nothing must change. It calls no script or task of this repository, and its own `.raven` is not touched. An old link inside its submodule checkout becomes an untracked file: run `raven builds unlink` there once, with noko's Raven.
- **emaki** runs the task `build:raven` here and then starts `.raven/raven builds run` (`scripts/riela_codex_followup.py`, the profile `odin-graphql` and the two `launch` lines). With the new pin it must start `bin/raven` for this project.

## 11. Left open

- The tracked link `lean-odin` has no user any more. It stays because this workflow refuses deleted files; the operator can remove it.
- `quint-odin` is still imported from `vendor/raven`. Raven allows that while the submodule exists.
- Defects of Raven found: none that block. `raven builds unlink --help` prints an error that lists the subcommands instead of help.
- Linux was not tried.

## Gekko gaps

None. No code is duplicated between Emaki and Bukko here.

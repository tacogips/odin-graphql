// Admission/dispatch lifecycle of one GraphQL request (see graphql/design.md, Quint).
// Independent of the Odin implementation in graphql/lifecycle.odin, which graphql/replay
// replays against traces of this model. Keys are merged root response-key ordinals 0..2.
// The post-state records the operation (`op = "init"` initially) and every flat input
// so that the Odin driver can decode an action and the expected state from one row.
module admission {
  var phase: str
  var root_count: int
  var cursor: int
  var limit: int
  var used: int
  var planned_keys: List[int]
  var calls: List[int]
  var failure: str
  // operation and flat inputs
  var op: str
  var a_key: int
  var a_valid: bool
  var a_authorized: bool
  var a_included: bool
  var a_cost: int
  var a_terminal: bool
  var a_root_count: int
  var a_limit: int

  pure def has(l: List[int], k: int): bool = l.foldl(false, (acc, x) => acc or x == k)

  action setIn(k: int, v: bool, au: bool, inc: bool, c: int, t: bool, rc: int, lim: int): bool = all {
    a_key' = k,
    a_valid' = v,
    a_authorized' = au,
    a_included' = inc,
    a_cost' = c,
    a_terminal' = t,
    a_root_count' = rc,
    a_limit' = lim,
  }

  action init: bool = all {
    phase' = "initial",
    root_count' = 0,
    cursor' = 0,
    limit' = 0,
    used' = 0,
    planned_keys' = List(),
    calls' = List(),
    failure' = "none",
    op' = "init",
    // Keep initialization separate from the primed step action for TLC.
    a_key' = 0,
    a_valid' = true,
    a_authorized' = true,
    a_included' = true,
    a_cost' = 0,
    a_terminal' = false,
    a_root_count' = 0,
    a_limit' = 0,
  }

  // The *_with actions carry the transition. begin, check and dispatch choose their inputs.
  action begin_with(rc: int, lim: int): bool = {
    all {
      phase == "initial",
      phase' = "checking",
      root_count' = rc,
      cursor' = 0,
      limit' = lim,
      used' = 0,
      planned_keys' = List(),
      calls' = List(),
      failure' = "none",
      op' = "begin",
      setIn(0, true, true, true, 0, false, rc, lim),
    }
  }

  action begin: bool = {
    nondet rc = 1.to(3).oneOf()
    nondet lim = 0.to(3).oneOf()
    begin_with(rc, lim)
  }

  action check_with(key: int, valid: bool, authorized: bool, included: bool, cost: int): bool = {
    all {
      phase == "checking",
      cursor < root_count,
      root_count' = root_count,
      limit' = limit,
      calls' = calls,
      op' = "check",
      setIn(key, valid, authorized, included, cost, false, 0, 0),
      if (not(valid)) all {
        phase' = "rejected",
        failure' = "validation",
        cursor' = cursor,
        used' = used,
        planned_keys' = planned_keys,
      } else if (not(authorized)) all {
        phase' = "rejected",
        failure' = "forbidden",
        cursor' = cursor,
        used' = used,
        planned_keys' = planned_keys,
      } else if (used + cost > limit) all {
        phase' = "rejected",
        failure' = "resource_limit",
        cursor' = cursor,
        used' = used,
        planned_keys' = planned_keys,
      } else all {
        phase' = "checking",
        failure' = failure,
        cursor' = cursor + 1,
        used' = used + cost,
        planned_keys' = if (included and not(has(planned_keys, key))) planned_keys.append(key) else planned_keys,
      },
    }
  }

  action check: bool = {
    nondet key = 0.to(2).oneOf()
    nondet valid = Set(true, false).oneOf()
    nondet authorized = Set(true, false).oneOf()
    nondet included = Set(true, false).oneOf()
    nondet cost = 0.to(3).oneOf()
    check_with(key, valid, authorized, included, cost)
  }

  action seal: bool = all {
    phase == "checking",
    cursor == root_count,
    phase' = "ready",
    root_count' = root_count,
    cursor' = cursor,
    limit' = limit,
    used' = used,
    planned_keys' = planned_keys,
    calls' = calls,
    failure' = failure,
    op' = "seal",
    setIn(0, true, true, true, 0, false, 0, 0),
  }

  action dispatch_with(cost: int, terminal: bool): bool = {
    all {
      phase == "ready" or phase == "running",
      failure == "none",
      length(calls) < length(planned_keys),
      root_count' = root_count,
      cursor' = cursor,
      limit' = limit,
      planned_keys' = planned_keys,
      calls' = calls.append(planned_keys.nth(length(calls))),
      phase' = "running",
      op' = "dispatch",
      setIn(0, true, true, true, cost, terminal, 0, 0),
      if (used + cost > limit) all {
        used' = used,
        failure' = "resource_limit",
      } else all {
        used' = used + cost,
        failure' = if (terminal) "execution_error" else "none",
      },
    }
  }

  action dispatch: bool = {
    nondet cost = 0.to(3).oneOf()
    nondet terminal = Set(true, false).oneOf()
    dispatch_with(cost, terminal)
  }

  action finish: bool = all {
    phase == "ready" or phase == "running",
    length(calls) == length(planned_keys) or failure != "none",
    phase' = "finished",
    root_count' = root_count,
    cursor' = cursor,
    limit' = limit,
    used' = used,
    planned_keys' = planned_keys,
    calls' = calls,
    failure' = failure,
    op' = "finish",
    setIn(0, true, true, true, 0, false, 0, 0),
  }

  action step: bool = any {
    begin,
    check,
    seal,
    dispatch,
    finish,
  }

  // ---- safety invariants (rejected and finished are absorbing: no action is enabled there) ----
  val budget_ok = used >= 0 and used <= limit
  val cursor_ok = cursor >= 0 and cursor <= root_count
  val calls_empty_unless_running = length(calls) > 0 implies (phase == "running" or phase == "finished")
  val no_dispatch_before_seal = length(calls) > 0 implies cursor == root_count
  val planned_unique = planned_keys.indices().forall(i =>
    planned_keys.indices().forall(j => i == j or planned_keys.nth(i) != planned_keys.nth(j)))
  val calls_unique = calls.indices().forall(i =>
    calls.indices().forall(j => i == j or calls.nth(i) != calls.nth(j)))
  val calls_prefix = length(calls) <= length(planned_keys) and
    calls.indices().forall(i => calls.nth(i) == planned_keys.nth(i))
  val rejected_clean = phase == "rejected" implies (
    length(calls) == 0 and (failure == "validation" or failure == "forbidden" or failure == "resource_limit"))
  val safe = and {
    budget_ok,
    cursor_ok,
    calls_empty_unless_running,
    no_dispatch_before_seal,
    planned_unique,
    calls_unique,
    calls_prefix,
    rejected_clean,
  }

  // ---- witnesses: each is violated by a trace of the named scenario (used for trace generation) ----
  val w_empty_plan = not(phase == "finished" and length(planned_keys) == 0 and failure == "none")
  val w_last_denial = not(phase == "rejected" and failure == "forbidden" and root_count >= 2 and cursor + 1 == root_count)
  val w_exact_exhaustion = not(phase == "finished" and failure == "none" and limit > 0 and used == limit and length(calls) > 0)
  val w_ordered_multi = not(phase == "finished" and failure == "none" and length(planned_keys) >= 2 and calls == planned_keys)
  val w_output_abort = not(phase == "finished" and failure == "execution_error" and length(calls) == 1 and length(planned_keys) >= 2)

  // ---- one run per witness: raven verify replays each trace against the native lifecycle ----
  run emptyPlanTest = init.then(begin_with(1, 0)).then(check_with(0, true, true, false, 0)).then(seal).then(finish).expect(not(w_empty_plan))
  run lastDenialTest = init.then(begin_with(2, 3)).then(check_with(0, true, true, true, 1)).then(check_with(1, true, false, true, 1)).expect(not(w_last_denial))
  run exactExhaustionTest = init.then(begin_with(1, 2)).then(check_with(0, true, true, true, 1)).then(seal).then(dispatch_with(1, false)).then(finish).expect(not(w_exact_exhaustion))
  run orderedMultiTest = init.then(begin_with(3, 3)).then(check_with(2, true, true, true, 1)).then(check_with(0, true, true, true, 1)).then(check_with(2, true, true, true, 0)).then(seal).then(dispatch_with(0, false)).then(dispatch_with(1, false)).then(finish).expect(not(w_ordered_multi) and calls == List(2, 0))
  run outputAbortTest = init.then(begin_with(2, 3)).then(check_with(0, true, true, true, 1)).then(check_with(1, true, true, true, 0)).then(seal).then(dispatch_with(0, true)).then(finish).expect(not(w_output_abort))
}

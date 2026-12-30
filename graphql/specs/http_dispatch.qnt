module http_dispatch {
  var phase: str
  var status: int
  var calls: int
  var auth_calls: int
  var order: List[str]
  var op: str
  var input: str

  action init = all {
    phase' = "preflight", status' = 0, calls' = 0, auth_calls' = 0,
    order' = List(), op' = "init", input' = "none",
  }
  action preflight(result: str): bool = all {
    phase == "preflight", input' = result, op' = "preflight",
    calls' = calls, auth_calls' = auth_calls, order' = order,
    phase' = if (result == "ok") "identity" else "terminal",
    status' = if (result == "bad") 400 else if (result == "large") 413 else 0,
  }
  action identity(allowed: bool): bool = all {
    phase == "identity", input' = if (allowed) "allow" else "deny", op' = "identity",
    auth_calls' = auth_calls + 1, order' = order.append("identity"), calls' = calls,
    phase' = if (allowed) "body" else "terminal", status' = if (allowed) 0 else 401,
  }
  action body(result: str): bool = all {
    phase == "body", input' = result, op' = "body", calls' = calls,
    auth_calls' = auth_calls, order' = order,
    phase' = if (result == "complete") "admitted" else "terminal",
    status' = if (result == "complete") 0 else 400,
  }
  action dispatch = all {
    phase == "admitted", phase' = "executing", calls' = calls + 1,
    auth_calls' = auth_calls, order' = order.append("execute"), status' = 0,
    op' = "dispatch", input' = "none",
  }
  action finish(result: str): bool = all {
    phase == "executing", phase' = "terminal", calls' = calls,
    auth_calls' = auth_calls, order' = order, op' = "finish", input' = result,
    status' = if (result == "success") 200 else if (result == "rejection") 400 else 500,
  }
  action stutter = all {
    phase == "terminal", phase' = phase, calls' = calls, auth_calls' = auth_calls,
    order' = order, status' = status, op' = "stutter", input' = "none",
  }
  action step = any { preflight("ok"), preflight("bad"), preflight("large"), identity(true), identity(false), body("complete"), body("missing"), body("truncated"), dispatch, finish("success"), finish("rejection"), finish("error"), stutter }
  val safe = and {
    calls >= 0 and calls <= 1,
    (phase == "preflight" or phase == "identity" or phase == "body" or phase == "admitted") implies calls == 0,
    calls == 1 implies (auth_calls == 1 and order == List("identity", "execute")),
  }
  // Seeded witnesses: each is violated by a trace of the named scenario.
  val w_pending_preflight = not(phase == "preflight")
  val w_denial = not(op == "identity" and input == "deny")
  val w_missing_body = not(op == "body" and input == "missing")
  val w_truncated_body = not(op == "body" and input == "truncated")
  val w_preflight_rejection = not(op == "preflight" and input == "bad")
  val w_admission = not(phase == "admitted")
  val w_callback_rejection = not(op == "finish" and input == "rejection")
  val w_error = not(op == "finish" and input == "error")
  val w_success = not(op == "finish" and input == "success")

  run preflightTest = init.expect(phase == "preflight" and calls == 0)
  run denialTest = init.then(preflight("ok")).then(identity(false)).then(stutter).expect(status == 401 and calls == 0)
  run missing_bodyTest = init.then(preflight("ok")).then(identity(true)).then(body("missing")).expect(status == 400 and calls == 0)
  run truncated_bodyTest = init.then(preflight("ok")).then(identity(true)).then(body("truncated")).expect(status == 400 and calls == 0)
  run rejectionTest = init.then(preflight("bad")).expect(status == 400 and auth_calls == 0 and calls == 0)
  run admissionTest = init.then(preflight("ok")).then(identity(true)).then(body("complete")).then(dispatch).expect(calls == 1 and phase == "executing")
  run dispatch_rejectionTest = init.then(preflight("ok")).then(identity(true)).then(body("complete")).then(dispatch).then(finish("rejection")).then(stutter).expect(status == 400 and calls == 1)
  run errorTest = init.then(preflight("ok")).then(identity(true)).then(body("complete")).then(dispatch).then(finish("error")).then(stutter).expect(status == 500 and calls == 1)
  run successTest = init.then(preflight("ok")).then(identity(true)).then(body("complete")).then(dispatch).then(finish("success")).then(stutter).expect(status == 200 and calls == 1)
}

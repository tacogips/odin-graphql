// One request against a schema with two object scalars. Registration, declared
// and target type names, wire shape and resolver result are replay inputs.
// Outcome, error code and resolver call count are derived.
module json_object {
  var phase: str
  var op: str
  var reg: str // "scalar" registers both object scalars, "omitted" neither
  var declared: str // "JSONObject", "MetadataObject" or "JSON"
  var target: str // "JSONObject" or "MetadataObject"
  var shape: str // "object", "string", "list" or "number"
  var reply: str // resolver result: "object", "string" or "duplicate"
  var outcome: str
  var code: str
  var calls: int

  pure def mounted(r: str): bool = r == "scalar"
  // Variables are coerced to their declaration before selections are checked.
  pure def bad_input(d: str, s: str): bool = d != "JSON" and s != "object"
  pure def code_of(r: str, d: str, t: str, s: str, res: str): str =
    if (not(mounted(r))) "BAD_TYPE_REF"
    else if (bad_input(d, s)) "COERCION"
    else if (d != t) "VALIDATION"
    else if (res != "object") "INTERNAL"
    else "NONE"
  pure def outcome_of(c: str): str =
    if (c == "BAD_TYPE_REF") "unmounted"
    else if (c == "COERCION" or c == "VALIDATION") "rejected"
    else if (c == "INTERNAL") "failed"
    else "data"
  pure def calls_of(c: str): int = if (c == "NONE" or c == "INTERNAL") 1 else 0

  action init: bool = all {
    phase' = "start", op' = "init",
    reg' = "scalar", declared' = "JSONObject", target' = "JSONObject",
    shape' = "object", reply' = "object",
    outcome' = "pending", code' = "NONE", calls' = 0,
  }
  action submit(r: str, d: str, t: str, s: str, res: str): bool = all {
    phase == "start",
    reg' = r, declared' = d, target' = t, shape' = s, reply' = res,
    code' = code_of(r, d, t, s, res),
    outcome' = outcome_of(code_of(r, d, t, s, res)),
    calls' = calls_of(code_of(r, d, t, s, res)),
    phase' = "done", op' = "submit",
  }
  action submit_any: bool = {
    nondet r = Set("scalar", "omitted").oneOf()
    nondet d = Set("JSONObject", "MetadataObject", "JSON").oneOf()
    nondet t = Set("JSONObject", "MetadataObject").oneOf()
    nondet s = Set("object", "string", "list", "number").oneOf()
    nondet res = Set("object", "string", "duplicate").oneOf()
    submit(r, d, t, s, res)
  }
  action stay: bool = all {
    phase == "done",
    phase' = phase, op' = op, reg' = reg, declared' = declared, target' = target,
    shape' = shape, reply' = reply, outcome' = outcome, code' = code, calls' = calls,
  }
  action step: bool = any {
    submit_any, stay,
  }

  val safe = and {
    calls >= 0 and calls <= 1,
    (calls == 1) implies (mounted(reg) and declared == target and shape == "object"),
    (phase == "done" and mounted(reg) and declared == target and shape == "object") implies (calls == 1),
    (code == "INTERNAL") implies (calls == 1 and reply != "object"),
    (code == "COERCION" or code == "VALIDATION" or code == "BAD_TYPE_REF") implies (calls == 0),
  }
  // Seeded witnesses.
  val w_success = not(phase == "done" and code == "NONE" and target == "MetadataObject")
  val w_mismatch = not(phase == "done" and code == "VALIDATION" and declared == "MetadataObject" and target == "JSONObject")
  val w_bad_input = not(phase == "done" and code == "COERCION" and declared == target and shape == "string")
  val w_bad_output = not(phase == "done" and code == "INTERNAL" and reply == "duplicate")
  val w_unmounted = not(phase == "done" and code == "BAD_TYPE_REF")

  run successTest = init.then(submit("scalar", "JSONObject", "JSONObject", "object", "object")).expect(code == "NONE" and calls == 1)
  run mismatchTest = init.then(submit("scalar", "JSON", "JSONObject", "object", "object")).expect(code == "VALIDATION" and calls == 0)
  run badInputTest = init.then(submit("scalar", "MetadataObject", "MetadataObject", "list", "object")).expect(code == "COERCION" and calls == 0)
  run badOutputTest = init.then(submit("scalar", "JSONObject", "JSONObject", "object", "string")).expect(code == "INTERNAL" and calls == 1)
  run unmountedTest = init.then(submit("omitted", "JSONObject", "JSONObject", "object", "object")).expect(code == "BAD_TYPE_REF" and calls == 0)
  // One run per seeded witness that no run above reaches.
  run metadataSuccessTest = init.then(submit("scalar", "MetadataObject", "MetadataObject", "object", "object")).expect(not(w_success))
  run metadataMismatchTest = init.then(submit("scalar", "MetadataObject", "JSONObject", "object", "object")).expect(not(w_mismatch))
  run stringInputTest = init.then(submit("scalar", "JSONObject", "JSONObject", "string", "object")).expect(not(w_bad_input))
  run duplicateOutputTest = init.then(submit("scalar", "JSONObject", "JSONObject", "object", "duplicate")).expect(not(w_bad_output))
}

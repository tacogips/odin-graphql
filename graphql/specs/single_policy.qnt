// Independent bounded admission controls. Case and mode are replay inputs;
// counts and outcome are observations of the modeled request.
module single_policy {
  var case_input: str
  var single_mode: bool
  var phase: str
  var occurrences: int
  var merged_keys: int
  var included: int
  var alias: bool
  var ordinary_valid: bool
  var calls: int
  var writes: int
  var outcome: str
  var op: str

  pure def roots(c: str): int = if (c == "duplicate" or c == "late_invalid") 2 else 1
  pure def case_keys(c: str): int = if (c == "late_invalid") 2 else 1
  pure def included_roots(c: str): int = roots(c)
  pure def has_alias(c: str): bool = c == "skipped_fragment_alias"
  pure def valid(c: str): bool = c != "late_invalid"
  pure def allowed(c: str, strict: bool): bool = valid(c) and
    (not(strict) or (roots(c) == 1 and included_roots(c) == 1 and not(has_alias(c))))

  action init: bool = all {
    case_input' = "none", single_mode' = false, phase' = "initial",
    occurrences' = 0, merged_keys' = 0, included' = 0, alias' = false,
    ordinary_valid' = false, calls' = 0, writes' = 0, outcome' = "pending", op' = "init",
  }
  action choose_case(c: str, strict: bool): bool = all {
    phase == "initial",
    case_input' = c, single_mode' = strict, phase' = "checking",
    occurrences' = roots(c), merged_keys' = case_keys(c), included' = included_roots(c),
    alias' = has_alias(c), ordinary_valid' = valid(c),
    calls' = 0, writes' = 0, outcome' = "pending", op' = "select",
  }
  action decide: bool = all {
    phase == "checking",
    case_input' = case_input, single_mode' = single_mode,
    occurrences' = occurrences, merged_keys' = merged_keys, included' = included,
    alias' = alias, ordinary_valid' = ordinary_valid, calls' = calls, writes' = writes,
    phase' = if (allowed(case_input, single_mode)) "accepted" else "denied",
    outcome' = if (not(ordinary_valid)) "validation" else if (allowed(case_input, single_mode)) "pending" else "policy",
    op' = "decide",
  }
  action dispatch: bool = all {
    phase == "accepted",
    case_input' = case_input, single_mode' = single_mode,
    occurrences' = occurrences, merged_keys' = merged_keys, included' = included,
    alias' = alias, ordinary_valid' = ordinary_valid,
    calls' = merged_keys, writes' = merged_keys, phase' = "finished", outcome' = "success", op' = "dispatch",
  }
  action step: bool = any {
    choose_case("positive", true), choose_case("duplicate", true),
    choose_case("skipped_fragment_alias", true), choose_case("late_invalid", true),
    choose_case("positive", false), choose_case("duplicate", false),
    choose_case("skipped_fragment_alias", false), choose_case("late_invalid", false),
    decide, dispatch,
  }
  val safe = and {
    (phase == "initial" or phase == "checking" or phase == "denied") implies (calls == 0 and writes == 0),
    single_mode implies (calls <= 1 and writes <= 1),
    writes <= calls,
    phase == "finished" implies outcome == "success",
  }
  val w_positive = not(phase == "finished" and case_input == "positive" and single_mode and calls == 1 and writes == 1)
  val w_duplicate = not(phase == "denied" and case_input == "duplicate" and single_mode and occurrences == 2 and merged_keys == 1)
  val w_skipped_alias = not(phase == "denied" and case_input == "skipped_fragment_alias" and single_mode and alias)
  val w_late_invalid = not(phase == "denied" and case_input == "late_invalid" and outcome == "validation")

  run positiveTest = init.then(choose_case("positive", true)).then(decide).then(dispatch).expect(calls == 1 and writes == 1 and outcome == "success")
  run merged_duplicateTest = init.then(choose_case("duplicate", true)).then(decide).expect(phase == "denied" and occurrences == 2 and merged_keys == 1 and calls == 0)
  run skipped_fragment_aliasTest = init.then(choose_case("skipped_fragment_alias", true)).then(decide).expect(phase == "denied" and alias and writes == 0)
  run late_invalidityTest = init.then(choose_case("late_invalid", true)).then(decide).expect(phase == "denied" and outcome == "validation" and calls == 0)
}

#!/usr/bin/env python3
"""Mutation controls of the native replays, and the native Lean comparison.

raven verify checks the models, proofs, bindings and replays (mise task
verify:formal). This script covers what it does not run: a replay must refuse
an altered trace and name the step, and the compiled Lean budget must agree
with graphql/budget.odin.

Run through mise run verify:graphql. raven builds run supplies RAVEN_RUN_DIR,
the only directory written here, and removes it on success.
Exit status is 0 only if every check passed.
"""
import json
import os
import re
import shlex
import signal
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RAVEN = os.path.join(ROOT, "bin", "raven")
RUN = os.environ.get("RAVEN_RUN_DIR") or sys.exit("run this through: mise run verify:graphql")
SEED = "42"
failed = []


def report(name, ok, detail=""):
    print("%s %s%s" % ("PASS" if ok else "FAIL", name, "" if ok else "\n" + detail), flush=True)
    if not ok:
        failed.append(name)
    return ok


def run(cmd, **env):
    print("$ " + shlex.join(cmd), flush=True)
    with subprocess.Popen(cmd, cwd=ROOT, env=dict(os.environ, **env), text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, process_group=0) as process:
        try:
            output, _ = process.communicate(timeout=1800)
            code = process.returncode
        except subprocess.TimeoutExpired:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            output, _ = process.communicate()
            code = 124
            print("Timed out after 1800 seconds", flush=True)
    print("%s[exit %d] %s" % (output, code, shlex.join(cmd)), flush=True)
    return code, output


# ITF writes an integer either plainly or as {"#bigint": "N"}.
def get_int(v):
    return int(v["#bigint"]) if isinstance(v, dict) else v


def put_int(old, n):
    return {"#bigint": str(n)} if isinstance(old, dict) else n


def first(states, test):
    return next((i for i, s in enumerate(states) if test(s)), None)


# A selector returns True for a trace of the wanted scenario. A mutation changes
# the states in place and returns the step at which the replay must stop.
def dispatched(states):
    return any(s["calls"] for s in states)


def initial_used(states):
    states[0]["used"] = put_int(states[0]["used"], get_int(states[0]["used"]) + 1)
    return 0


def calls_key(states):
    i = first(states, lambda s: s["calls"])
    states[i]["calls"][0] = put_int(states[i]["calls"][0], (get_int(states[i]["calls"][0]) + 1) % 3)
    return i


def decision_input(states):
    i = first(states, lambda s: s["op"] == "check" and s["a_valid"] and s["a_authorized"] and s["phase"] == "checking")
    states[i]["a_authorized"] = False
    return i


def add_call(phases):
    def mutate(states):
        i = first(states, lambda s: s["phase"] in phases)
        states[i]["calls"] = put_int(states[i]["calls"], get_int(states[i]["calls"]) + 1)
        return i
    return mutate


def resolved(states):
    return next((s for s in states if s["phase"] == "resolved"), None)


def revalidated(states):
    s = resolved(states)
    return s and get_int(s["copies"]) == 2 and s["a_kind"] == "single" and s["a_inc"] and s["observed"]


def flip_observed(states):
    i = first(states, lambda s: s["phase"] == "resolved")
    for s in states[i:]:
        s["observed"] = not s["observed"]
    return i


def explicit_first(states):
    s = resolved(states)
    return s and s["a_kind"] == "list" and s["a_inc"] and s["b_present"] and s["b_inc"] and s["b_kind"] == "single"


def skip_second(states):
    i = first(states, lambda s: s["phase"] != "start")
    for s in states[i:]:
        s["b_inc"] = False
    return i


def ends(**want):
    return lambda states: any(all(s[k] == v for k, v in want.items()) for s in states)


# model, replay package, build flags, traces, steps, [(control, scenario, mutation, diagnostic)]
MODELS = (
    ("admission", "graphql/replay", [], 1000, 12, [  # three traces in a hundred reach a dispatch
        ("initial-used", dispatched, initial_used, "STATE_MISMATCH"),
        ("calls-key", dispatched, calls_key, "STATE_MISMATCH"),
        ("decision-input", dispatched, decision_input, "STATE_MISMATCH"),
    ]),
    ("single_policy", "graphql/replay/single", [], 100, 5, [
        ("calls", ends(phase="finished", case_input="positive", single_mode=True), add_call(("finished",)), "CALL_COUNT_MISMATCH"),
    ]),
    ("list_origin", "graphql/replay/list_origin", [], 100, 7, [
        ("flipped-bit", revalidated, flip_observed, "ORIGIN_MISMATCH"),
        ("changed-merge", explicit_first, skip_second, "ORIGIN_MISMATCH"),
    ]),
    ("json_object", "graphql/replay/json_object", [], 100, 3, [
        ("calls", ends(phase="done", code="VALIDATION"), add_call(("done",)), "CALL_COUNT_MISMATCH"),
    ]),
    ("http_dispatch", "graphql/replay/http_dispatch", ["-define:GRAPHQL_TRANSPORT_RECV_OBSERVER=true"], 100, 8, [
        ("denied-calls", ends(op="identity", input="deny"), add_call(("terminal",)), "DISPATCH_COUNT_MISMATCH"),
        ("success-calls", ends(op="finish", input="success"), add_call(("terminal",)), "DISPATCH_COUNT_MISMATCH"),
    ]),
)


def controls(model, package, flags, count, steps, cases):
    code, text = run([RAVEN, "quint", "simulate", "graphql/specs/%s.qnt" % model, "safe", str(count), str(steps), SEED])
    place = re.search(r"^ITF directory (.+) \(seed \S+\)$", text, re.M)
    if not report(model + " traces", code == 0 and place is not None, text):
        return
    source = os.path.join(ROOT, place.group(1))  # an absolute path stays as it is
    exe = os.path.join(RUN, model + "_replay")
    code, text = run(["odin", "build", package, "-o:none", "-out:" + exe, *flags])
    if not report(model + " replay build", code == 0, text):
        return
    traces = [os.path.join(source, name) for name in sorted(os.listdir(source)) if name.endswith(".itf.json")]
    for name, wanted, mutate, diagnostic in cases:
        label = "%s control %s" % (model, name)
        found = None
        for path in traces:
            with open(path) as f:
                doc = json.load(f)
            if wanted(doc["states"]):
                found = path
                break
        if not report(label + " source", found is not None, "no trace of the scenario among %d" % len(traces)):
            continue
        step = mutate(doc["states"])
        altered = os.path.join(RUN, "%s-%s.itf.json" % (model, name))
        with open(altered, "w") as f:
            json.dump(doc, f)
        code, text = run([exe, found])
        report(label + " original passes", code == 0, text)
        code, text = run([exe, altered])
        report("%s refused at step %d" % (label, step), code == 1 and diagnostic in text and "step %d " % step in text, text)
        code, text = run([exe, found])
        report(label + " original passes again", code == 0, text)


def lean_budget():
    """Compiled Lean, production Odin and a 128-bit oracle agree at the boundaries."""
    code, text = run([RAVEN, "lean", "run", "graphql/proofs/Budget.lean", "graphql/verify_lean"],
                     RAVEN_LEAN_LIB="raven_budget", RAVEN_LEAN_PACKAGE="main",
                     RAVEN_LEAN_BINDINGS="graphql/verify_lean/budget_lean.gen.odin",
                     RAVEN_LEAN_OUT=os.path.join(RUN, "lean"))
    report("lean budget comparison", code == 0 and "740 cases agree" in text, text)


# Two at a time: each entry has its own trace directory, runner and altered files.
with ThreadPoolExecutor(2) as pool:
    jobs = [pool.submit(controls, *entry) for entry in MODELS] + [pool.submit(lean_budget)]
for job in jobs:
    job.result()  # raises what the job raised
print("%d checks failed" % len(failed) if failed else "all controls passed")
sys.exit(1 if failed else 0)

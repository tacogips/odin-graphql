#!/usr/bin/env python3
"""Proof/model verification driver for graphql/ (Lean, Quint, replay, tamper, FFI).

Build Raven with mise run build:raven first, then run:
    python3 graphql/verify.py [--update-bindings] [--skip NAME ...]

Every check runs in the foreground, writes its complete output to
.raven/graphql/logs/<NN>-<name>.log and prints command, exit status and log
path. Scratch directories come from scripts/odin_paths.py and are removed on
exit. Expected tamper failures are asserted separately from ordinary failures.
Exit status is 0 only if every check passed.
"""
import glob
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
os.chdir(ROOT)  # vendored Raven scripts use CWD-relative .raven paths

RAVEN = os.path.join(ROOT, ".raven", "graphql")
LOGS = os.path.join(RAVEN, "logs")
TRACES = os.path.join(RAVEN, "traces")
TAMPER = os.path.join(TRACES, "tamper")
LEANDIR = os.path.join(RAVEN, "lean")
BIN = os.path.join(RAVEN, "bin")
CLI = os.path.join(ROOT, ".raven", "raven")
SPEC = "graphql/specs/admission.qnt"
LEAN_FILE = "graphql/proofs/Budget.lean"
BINDINGS = "graphql/verify_lean/budget_lean.gen.odin"
LIB = "raven_budget"
WITNESSES = [
    ("empty_plan", "w_empty_plan"),
    ("last_denial", "w_last_denial"),
    ("exact_exhaustion", "w_exact_exhaustion"),
    ("ordered_multi", "w_ordered_multi"),
    ("output_abort", "w_output_abort"),
]
SINGLE_SPEC = "graphql/specs/single_policy.qnt"
# (case name, Quint witness invariant) for the single-policy spec.
SINGLE_WITNESSES = (
    ("positive", "w_positive"),
    ("duplicate", "w_duplicate"),
    ("skipped_fragment_alias", "w_skipped_alias"),
    ("late_invalid", "w_late_invalid"),
)
HTTP_SPEC = "graphql/specs/http_dispatch.qnt"
# Quint sample and step bounds shared by several runs.
SMOKE_SAMPLES = 2000
WITNESS_SAMPLES = 50000
RANDOM_SAMPLES = 100
RANDOM_TRACES = 100
ADMISSION_STEPS = 12
SINGLE_STEPS = 5
DISPATCH_STEPS = 8
DISPATCH_INVARIANT_STEPS = 6
SEED = "0x6b0e1"

results = []  # (name, ok, command, exit, log)
counter = [0]
args = sys.argv[1:]
UPDATE = "--update-bindings" in args
SKIP = set()
if "--skip" in args:
    SKIP = set(args[args.index("--skip") + 1 :])

for d in (LOGS, TRACES, TAMPER, LEANDIR, BIN):
    os.makedirs(d, exist_ok=True)

scratch_root = subprocess.run(
    [sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True, text=True, check=True
).stdout.strip()
scratch = tempfile.mkdtemp(prefix="run.", dir=scratch_root)
trace_scratch = tempfile.mkdtemp(prefix="run.", dir=TRACES)
ENV = dict(os.environ, TMPDIR=scratch, TMP=scratch, TEMP=scratch)
# Child processes, including Raven's Python helpers, must use the same Lean
# release as the compiler. A system elan shim can precede mise on PATH.
if shutil.which("mise"):
    paths = [os.path.dirname(subprocess.check_output(
        ["mise", "which", name], text=True).strip()) for name in ("lean", "odin", "quint")]
    ENV["PATH"] = os.pathsep.join(paths + [ENV["PATH"]])


def run(name, cmd, expect=(0,), env=None, cwd=None):
    """Run cmd in the foreground, log everything, return (exit, text)."""
    counter[0] += 1
    log = os.path.join(LOGS, "%02d-%s.log" % (counter[0], name))
    shown = shlex.join(cmd)
    with open(log, "w") as f:
        f.write("$ %s\n" % shown)
        f.flush()
        start = time.monotonic()
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=env or ENV, cwd=cwd or ROOT)
        f.write(p.stdout)
        f.write("\n[elapsed %.3fs]" % (time.monotonic() - start))
        f.write("\n[exit %d]\n" % p.returncode)
    ok = p.returncode in expect
    print("%s %-28s exit=%d expected=%s\n    cmd: %s\n    log: %s" % ("PASS" if ok else "FAIL", name, p.returncode, "/".join(map(str, expect)), shown, log))
    return ok, p.returncode, p.stdout, log, shown


def record(name, ok, cmd, code, log):
    results.append((name, ok, cmd, code, log))
    return ok


def check(name, cmd, expect=(0,), **kw):
    if name in SKIP:
        print("SKIP %s" % name)
        return False, "", ""
    ok, code, out, log, shown = run(name, cmd, expect, **kw)
    record(name, ok, shown, code, log)
    return ok, out, log


def tool(name):
    p = shutil.which(name, path=ENV["PATH"])
    return p or name


def lean_prefix():
    return subprocess.run([tool("lean"), "--print-prefix"], capture_output=True, text=True).stdout.strip()


# ---------------------------------------------------------------- Lean
def lean_checks():
    ok, _, _ = check("lean-proof", [tool("lean"), "-DwarningAsError=true", LEAN_FILE])
    if not ok:
        return
    check("lean-axiom-audit", [CLI, "lean", "audit-file", "axioms", LEAN_FILE])
    exports = os.path.join(LEANDIR, "raven_budget.exports.json")
    c_file = os.path.join(LEANDIR, "budget.c")
    ok, _, _ = check("lean-exports", [CLI, "lean", "audit-file", "exports", LEAN_FILE, exports])
    if not ok:
        return
    ok, _, _ = check("lean-c", [tool("lean"), "-DwarningAsError=true", "-c", c_file, LEAN_FILE])
    if not ok:
        return
    fresh = os.path.join(LEANDIR, "budget_lean.gen.odin")
    cmd = [CLI, "lean", "bindings-file", c_file, exports, "main", LIB]
    counter[0] += 1
    log = os.path.join(LOGS, "%02d-lean-bindings.log" % counter[0])
    with open(fresh, "w") as out, open(log, "w") as err:
        err.write("$ %s\n" % shlex.join(cmd))
        err.flush()
        start = time.monotonic()
        p = subprocess.run(cmd, stdout=out, stderr=err, env=ENV, cwd=ROOT)
        err.write("\n[stdout: %s]\n[elapsed %.3fs]\n[exit %d]\n" %
                  (fresh, time.monotonic() - start, p.returncode))
    ok = p.returncode == 0
    print("%s %-28s exit=%d\n    cmd: %s\n    log: %s" % ("PASS" if ok else "FAIL", "lean-bindings", p.returncode, shlex.join(cmd), log))
    record("lean-bindings", ok, shlex.join(cmd), p.returncode, log)
    if not ok:
        return
    new = open(fresh).read()
    old = open(BINDINGS).read() if os.path.exists(BINDINGS) else None
    if UPDATE and old != new:
        shutil.copyfile(fresh, BINDINGS)
        old = new
        print("updated %s" % BINDINGS)
    same = old == new
    print("%s %-28s (checked-in %s)" % ("PASS" if same else "FAIL", "lean-bindings-drift", BINDINGS))
    record("lean-bindings-drift", same, "diff %s %s" % (BINDINGS, fresh), 0 if same else 1, log)
    if not same:
        print("    stale or missing; review the ABI and rerun with --update-bindings")
        return
    init = None
    for line in open(c_file):
        m = re.match(r"LEAN_EXPORT lean_object\* (initialize_[A-Za-z0-9_]+)\(uint8_t", line)
        if m:
            init = m.group(1)
    if init is None:
        record("lean-shared-lib", False, "find initializer", 1, log)
        return
    prefix = lean_prefix()
    libdir = os.path.join(prefix, "lib", "lean")
    ext = "dylib" if sys.platform == "darwin" else "so"
    cc = [
        "cc", "-I" + os.path.join(prefix, "include"), "-shared", "-fPIC",
        "-DRAVEN_MODULE=" + init, "-DRAVEN_LIB=" + LIB, c_file, "vendor/raven/lean-odin/runtime.c",
        "-L" + libdir, "-lleanshared", "-Wl,-rpath," + libdir,
        "-o", os.path.join(LEANDIR, "lib%s.%s" % (LIB, ext)),
    ]
    if sys.platform != "darwin":
        cc.append("-Wl,-Bsymbolic")
    ok, _, _ = check("lean-shared-lib", cc)
    if not ok:
        return
    linker = '-extra-linker-flags:-L"%s" -Wl,-rpath,"%s"' % (LEANDIR, LEANDIR)
    exe = os.path.join(BIN, "verify_lean")
    ok, _, _ = check("verify-lean-build", [tool("odin"), "build", "graphql/verify_lean", "-out:" + exe, linker])
    if ok:
        check("verify-lean-run", [exe])


# ---------------------------------------------------------------- Quint
def verify_safety(prefix, spec, module):
    ok, _, _ = check(prefix + "-veil", [
        CLI, "quint", "verify", spec, "--main", module, "--invariant", "safe",
    ])
    return ok


def refute_witnesses(prefix, spec, module, witnesses):
    for witness, invariant in witnesses:
        ok, _, _ = check(prefix + "-refute-" + witness, [
            CLI, "quint", "refute", spec, invariant, "--main", module,
        ])
        if not ok:
            return False
    return True


def quint_checks():
    q = tool("quint")
    ok, _, _ = check("quint-typecheck", [q, "typecheck", SPEC])
    if not ok:
        return False
    check("quint-random-invariant", [q, "run", SPEC, "--backend=rust", "--main=admission", "--invariant=safe", "--max-samples=%d" % SMOKE_SAMPLES, "--max-steps=%d" % ADMISSION_STEPS, "--seed=" + SEED])
    if not verify_safety("admission", SPEC, "admission"):
        return False
    if not refute_witnesses("admission", SPEC, "admission", WITNESSES):
        return False
    # Witness invariants are violated by traces of each scenario: exit 1 is expected.
    for scenario, inv in WITNESSES:
        out = os.path.join(TRACES, scenario + ".itf.json")
        if os.path.exists(out):
            os.remove(out)
        ok, _, log = check(
            "trace-" + scenario,
            [q, "run", SPEC, "--backend=rust", "--main=admission", "--invariant=" + inv, "--max-samples=%d" % WITNESS_SAMPLES, "--max-steps=%d" % ADMISSION_STEPS, "--seed=" + SEED, "--out-itf=" + out],
            expect=(1,),
        )
        if ok and not os.path.exists(out):
            record("trace-%s-written" % scenario, False, out, 1, log)
            print("FAIL trace-%s-written: no ITF file" % scenario)
    rand = os.path.join(TRACES, "random_{seq}.itf.json")
    for old in glob.glob(os.path.join(TRACES, "random_*.itf.json")):
        os.remove(old)
    check("trace-random", [q, "run", SPEC, "--backend=rust", "--main=admission", "--max-samples=%d" % RANDOM_SAMPLES, "--n-traces=%d" % RANDOM_TRACES, "--max-steps=%d" % ADMISSION_STEPS, "--seed=" + SEED, "--out-itf=" + rand])
    return True


# ---------------------------------------------------------------- single policy
def single_policy_checks():
    q = tool("quint")
    ok, _, _ = check("single-typecheck", [q, "typecheck", SINGLE_SPEC])
    if not ok:
        return
    check("single-tests", [q, "test", SINGLE_SPEC, "--main=single_policy"])
    check("single-invariant", [q, "run", SINGLE_SPEC, "--backend=rust", "--main=single_policy", "--invariant=safe", "--max-samples=%d" % SMOKE_SAMPLES, "--max-steps=%d" % SINGLE_STEPS, "--seed=" + SEED])
    if not verify_safety("single-policy", SINGLE_SPEC, "single_policy"):
        return
    if not refute_witnesses("single-policy", SINGLE_SPEC, "single_policy", SINGLE_WITNESSES):
        return
    paths = []
    # Isolated from the admission traces replayed by replay_checks.
    single_traces = tempfile.mkdtemp(prefix="single-", dir=trace_scratch)
    for witness, invariant in SINGLE_WITNESSES:
        path = os.path.join(single_traces, witness + ".itf.json")
        ok, _, log = check("single-trace-" + witness, [q, "run", SINGLE_SPEC, "--backend=rust", "--main=single_policy", "--invariant=" + invariant, "--max-samples=%d" % WITNESS_SAMPLES, "--max-steps=%d" % SINGLE_STEPS, "--seed=" + SEED, "--out-itf=" + path], expect=(1,))
        exists = ok and os.path.isfile(path)
        record("single-witness-" + witness, exists, path, 0 if exists else 1, log)
        paths.append(path)
    exe = os.path.join(BIN, "single_replay")
    built, _, _ = check("single-replay-build", [tool("odin"), "build", "graphql/replay/single", "-out:" + exe])
    if not built or not all(os.path.isfile(p) for p in paths):
        record("single-replay-prerequisites", False, exe, 1, "")
        return
    ok, out, log = check("single-replay-original", [exe] + paths)
    # Require explicit per-case evidence, not merely an executable's exit status.
    for witness, _ in SINGLE_WITNESSES:
        seen = ok and ("PASS " + witness) in out
        record("single-replay-" + witness, seen, exe, 0 if seen else 1, log)
    doc = load(paths[0])
    state = doc["states"][-1]
    state["calls"] = put_int(state["calls"], get_int(state["calls"]) + 1)
    altered = os.path.join(TAMPER, "single-expected-calls.itf.json")
    save(altered, doc)
    ok, out, log = check("single-tamper-calls", [exe, altered], expect=(1,))
    diagnostic = ok and "CALL_COUNT_MISMATCH" in out
    record("single-tamper-diagnostic", diagnostic, exe, 0 if diagnostic else 1, log)
    ok, out, log = check("single-replay-restored", [exe, paths[0]])
    restored = ok and "PASS positive" in out
    record("single-restored-evidence", restored, exe, 0 if restored else 1, log)


# ---------------------------------------------------------------- list origin
LIST_SPEC = "graphql/specs/list_origin.qnt"
LIST_LEAN = "graphql/proofs/ListOrigin.lean"
LIST_STEPS = 7
LIST_WITNESSES = (
    ("explicit_first", "w_explicit_masks_nothing"),
    ("implicit_wins", "w_implicit_wins"),
    ("skipped_implicit", "w_skipped_implicit"),
    ("revalidated", "w_revalidated"),
    ("all_skipped", "w_all_skipped"),
    ("nested_scalar", "w_nested_scalar"),
)


def witnessed_replay_checks(prefix, lean, spec, module, steps, witnesses, evidence):
    """Gap-free proof, model checks, seeded witnesses and their strict replay.

    Returns (replay executable, {witness: trace path}), or None when the replay
    cannot run. Every accepted witness must print `evidence`.
    """
    ok, _, log = check(prefix + "-proof", [tool("lean"), "-DwarningAsError=true", lean])
    with open(lean) as f:
        text = f.read()
    gaps = re.findall(r"\b(sorry|admit|axiom|native_decide)\b", re.sub(r"--[^\n]*", "", text))
    record(prefix + "-proof-no-gaps", not gaps, "scan " + lean, 0 if not gaps else 1, log)
    q = tool("quint")
    ok, _, _ = check(prefix + "-typecheck", [q, "typecheck", spec])
    if not ok:
        return None
    main_flag = "--main=" + module
    check(prefix + "-tests", [q, "test", spec, main_flag])
    check(prefix + "-invariant", [q, "run", spec, "--backend=rust", main_flag, "--invariant=safe", "--max-samples=%d" % SMOKE_SAMPLES, "--max-steps=%d" % steps, "--seed=" + SEED])
    if not verify_safety(prefix, spec, module):
        return None
    if not refute_witnesses(prefix, spec, module, witnesses):
        return None
    traces_dir = tempfile.mkdtemp(prefix=prefix + "-", dir=trace_scratch)
    paths = {}
    for witness, invariant in witnesses:
        path = os.path.join(traces_dir, witness + ".itf.json")
        ok, _, log = check(prefix + "-trace-" + witness, [q, "run", spec, "--backend=rust", main_flag, "--invariant=" + invariant, "--max-samples=%d" % WITNESS_SAMPLES, "--max-steps=%d" % steps, "--seed=" + SEED, "--out-itf=" + path], expect=(1,))
        present = ok and os.path.isfile(path)
        record(prefix + "-witness-" + witness, present, path, 0 if present else 1, log)
        if present:
            paths[witness] = path
    exe = os.path.join(BIN, module + "_replay")
    built, _, _ = check(prefix + "-replay-build", [tool("odin"), "build", "graphql/replay/" + module, "-out:" + exe])
    if not built or len(paths) != len(witnesses):
        record(prefix + "-replay-prerequisites", False, exe, 1, "")
        return None
    for witness, path in paths.items():
        ok, out, log = check(prefix + "-replay-" + witness, [exe, path])
        seen = ok and evidence in out
        record(prefix + "-replay-evidence-" + witness, seen, exe, 0 if seen else 1, log)
    return exe, paths


def list_origin_checks():
    replayed = witnessed_replay_checks("list-origin", LIST_LEAN, LIST_SPEC, "list_origin", LIST_STEPS, LIST_WITNESSES, "PASS resolved")
    if replayed is None:
        return
    exe, paths = replayed

    def first_resolved(doc):
        for i, s in enumerate(doc["states"]):
            if s["phase"] == "resolved":
                return i
        return -1

    # Control one flips the modeled bit after revalidation.
    doc = load(paths["revalidated"])
    idx = first_resolved(doc)
    if idx < 0 or doc["states"][idx]["a_kind"] != "single":
        record("list-origin-control-bit-source", False, paths["revalidated"], 1, "")
    else:
        for s in doc["states"][idx:]:
            s["observed"] = not s["observed"]
        altered = os.path.join(TAMPER, "list-origin-flipped-bit.itf.json")
        save(altered, doc)
        failed, out, log = check("list-origin-control-bit", [exe, altered], expect=(1,))
        good = failed and "ORIGIN_MISMATCH" in out and ("step %d " % idx) in out
        record("list-origin-control-bit-diagnostic", good, exe, 0 if good else 1, log)
        ok, out, log = check("list-origin-control-bit-restored", [exe, paths["revalidated"]])
        record("list-origin-control-bit-pristine", ok and "PASS resolved" in out, exe, 0 if ok else 1, log)
    # Control two changes a merge input while the history stays stale.
    doc = load(paths["explicit_first"])
    idx = first_resolved(doc)
    if idx < 0 or not doc["states"][idx]["b_present"] or not doc["states"][idx]["b_inc"] or doc["states"][idx]["b_kind"] != "single":
        record("list-origin-control-merge-source", False, paths["explicit_first"], 1, "")
    else:
        first = next(i for i, s in enumerate(doc["states"]) if s["phase"] != "start")
        for s in doc["states"][first:]:
            s["b_inc"] = False
        altered = os.path.join(TAMPER, "list-origin-changed-merge.itf.json")
        save(altered, doc)
        failed, out, log = check("list-origin-control-merge", [exe, altered], expect=(1,))
        good = failed and "ORIGIN_MISMATCH" in out and ("step %d " % first) in out
        record("list-origin-control-merge-diagnostic", good, exe, 0 if good else 1, log)
        ok, out, log = check("list-origin-control-merge-restored", [exe, paths["explicit_first"]])
        record("list-origin-control-merge-pristine", ok and "PASS resolved" in out, exe, 0 if ok else 1, log)


# ---------------------------------------------------------------- object scalar
OBJECT_SPEC = "graphql/specs/json_object.qnt"
OBJECT_LEAN = "graphql/proofs/JsonObject.lean"
OBJECT_STEPS = 3
OBJECT_WITNESSES = (
    ("success", "w_success"),
    ("mismatch", "w_mismatch"),
    ("bad_input", "w_bad_input"),
    ("bad_output", "w_bad_output"),
    ("unmounted", "w_unmounted"),
)


def json_object_checks():
    replayed = witnessed_replay_checks("json-object", OBJECT_LEAN, OBJECT_SPEC, "json_object", OBJECT_STEPS, OBJECT_WITNESSES, "PASS submitted")
    if replayed is None:
        return
    exe, paths = replayed
    # Flip only the expected resolver call count of a rejected request.
    doc = load(paths["mismatch"])
    idx = next((i for i, s in enumerate(doc["states"]) if s["phase"] == "done"), -1)
    if idx < 0 or get_int(doc["states"][idx]["calls"]) != 0:
        record("json-object-control-calls-source", False, paths["mismatch"], 1, "")
        return
    state = doc["states"][idx]
    state["calls"] = put_int(state["calls"], 1)
    altered = os.path.join(TAMPER, "json-object-calls.itf.json")
    save(altered, doc)
    failed, out, log = check("json-object-control-calls", [exe, altered], expect=(1,))
    good = failed and "CALL_COUNT_MISMATCH" in out and ("step %d " % idx) in out
    record("json-object-control-calls-diagnostic", good, exe, 0 if good else 1, log)
    ok, out, log = check("json-object-control-calls-restored", [exe, paths["mismatch"]])
    restored = ok and "PASS submitted" in out
    record("json-object-control-calls-pristine", restored, exe, 0 if restored else 1, log)


# ---------------------------------------------------------------- HTTP dispatch replay
HTTP_WITNESSES = {
    "pending_preflight": 'phase == "preflight"',
    "denial": 'op == "identity" and input == "deny"',
    "missing_body": 'op == "body" and input == "missing"',
    "truncated_body": 'op == "body" and input == "truncated"',
    "preflight_rejection": 'op == "preflight" and input == "bad"',
    "admission": 'phase == "admitted"',
    "callback_rejection": 'op == "finish" and input == "rejection"',
    "error": 'op == "finish" and input == "error"',
    "success": 'op == "finish" and input == "success"',
}


def http_dispatch_replay_checks():
    # A fresh directory prevents stale output from turning a failed Quint run
    # into an apparent witness. Quint owns its generated ITF files here.
    dispatch_dir = tempfile.mkdtemp(prefix="http-dispatch-", dir=trace_scratch)
    spec = os.path.join(dispatch_dir, "http_dispatch.qnt")
    with open(HTTP_SPEC) as f:
        source = f.read()
    end = source.rfind("}")
    if end < 0:
        record("http-dispatch-witness-spec", False, HTTP_SPEC, 1, "")
        return
    invariants = "".join("  val w_%s = not (%s)\n" % item for item in HTTP_WITNESSES.items())
    with open(spec, "w") as f:
        f.write(source[:end] + invariants + source[end:])
    if not refute_witnesses("http-dispatch", spec, "http_dispatch",
                            ((name, "w_" + name) for name in HTTP_WITNESSES)):
        return
    paths = {}
    for witness in HTTP_WITNESSES:
        path = os.path.join(dispatch_dir, witness + ".itf.json")
        ok, _, log = check("http-dispatch-witness-" + witness, [
            tool("quint"), "run", spec, "--backend=rust", "--main=http_dispatch",
            "--invariant=w_" + witness, "--max-samples=%d" % WITNESS_SAMPLES, "--max-steps=%d" % DISPATCH_STEPS,
            "--seed=" + SEED, "--out-itf=" + path,
        ], expect=(1,), cwd=dispatch_dir)
        present = ok and os.path.isfile(path)
        record("http-dispatch-witness-written-" + witness, present, path, 0 if present else 1, log)
        if present:
            paths[witness] = path
    exe = os.path.join(BIN, "http_dispatch_replay")
    built, _, _ = check("http-dispatch-replay-build", [tool("odin"), "build", "graphql/replay/http_dispatch", "-define:GRAPHQL_TRANSPORT_RECV_OBSERVER=true", "-out:" + exe])
    if not built or len(paths) != len(HTTP_WITNESSES):
        record("http-dispatch-replay-prerequisites", False, exe, 1, "")
        return
    # Run each independently so every witness must be accepted by the consumer.
    for witness, path in paths.items():
        check("http-dispatch-replay-" + witness, [exe, path])
    for witness, count in (("denial", 0), ("success", 1)):
        path = paths[witness]
        prior, _, _ = check("http-dispatch-control-%d-prior" % count, [exe, path])
        doc = load(path)
        state = doc["states"][-1]
        actual = get_int(state["calls"])
        if actual != count:
            record("http-dispatch-control-%d-source-count" % count, False, path, 1, "")
            continue
        state["calls"] = put_int(state["calls"], count + 1)
        altered = os.path.join(dispatch_dir, "dispatch-count-%d-to-%d.itf.json" % (count, count + 1))
        save(altered, doc)
        failed, out, log = check("http-dispatch-control-%d-altered" % count, [exe, altered], expect=(1,))
        diagnostic = prior and failed and "DISPATCH_COUNT_MISMATCH" in out
        record("http-dispatch-control-%d-diagnostic" % count, diagnostic, exe, 0 if diagnostic else 1, log)
        restored, _, log = check("http-dispatch-control-%d-restored" % count, [exe, path])
        record("http-dispatch-control-%d-pristine" % count, prior and restored, exe, 0 if prior and restored else 1, log)


# ---------------------------------------------------------------- replay
def as_int(v):
    return {"#bigint": str(v)} if isinstance(v, dict) else v


def get_int(v):
    return int(v["#bigint"]) if isinstance(v, dict) else v


def put_int(old, n):
    return {"#bigint": str(n)} if isinstance(old, dict) else n


def load(path):
    with open(path) as f:
        return json.load(f)


def save(path, doc):
    with open(path, "w") as f:
        json.dump(doc, f)


def tamper_initial_used(src, dst):
    doc = load(src)
    s = doc["states"][0]
    s["used"] = put_int(s["used"], get_int(s["used"]) + 1)
    save(dst, doc)
    return 0


def tamper_calls_key(src, dst):
    doc = load(src)
    for i, s in enumerate(doc["states"]):
        if len(s["calls"]) > 0:
            k = get_int(s["calls"][0])
            s["calls"][0] = put_int(s["calls"][0], (k + 1) % 3)
            save(dst, doc)
            return i
    raise RuntimeError("no state with calls in " + src)


def tamper_decision(src, dst):
    doc = load(src)
    for i, s in enumerate(doc["states"]):
        if s["op"] == "check" and s["a_valid"] is True and s["a_authorized"] is True and s["phase"] == "checking":
            s["a_authorized"] = False
            save(dst, doc)
            return i
    raise RuntimeError("no accepted check step in " + src)


def replay_checks():
    exe = os.path.join(BIN, "replay")
    ok, _, _ = check("replay-build", [tool("odin"), "build", "graphql/replay", "-out:" + exe])
    check("lifecycle-unit-tests", [tool("odin"), "test", "graphql/replay", "-out:" + os.path.join(BIN, "lifecycle_test")])
    if not ok:
        return
    # Admission traces are the only ITF files directly in TRACES.
    traces = sorted(glob.glob(os.path.join(TRACES, "*.itf.json")))
    if len(traces) != len(WITNESSES) + 100:
        record("replay-traces", False, "unexpected trace count in " + TRACES, 1, "")
        print("FAIL replay: unexpected trace count", len(traces))
        return
    check("replay-original", [exe] + traces)
    src = os.path.join(TRACES, "ordered_multi.itf.json")
    if not os.path.exists(src):
        record("tamper", False, "missing " + src, 1, "")
        return
    cases = [
        ("initial-used", tamper_initial_used, 0),
        ("calls-key", tamper_calls_key, None),
        ("decision-input", tamper_decision, None),
    ]
    for name, fn, _ in cases:
        dst = os.path.join(TAMPER, "%s.itf.json" % name)
        try:
            step = fn(src, dst)
        except Exception as e:  # noqa: BLE001
            record("tamper-" + name, False, str(e), 1, "")
            print("FAIL tamper-%s: %s" % (name, e))
            continue
        ok, out, log = check("tamper-" + name + "-fails", [exe, dst], expect=(1,))
        want = "step %d " % step
        good = ok and want in out and "STATE_MISMATCH" in out
        print("%s tamper-%s expected failure at %s (diagnostic %s)" % ("PASS" if good else "FAIL", name, want.strip(), "found" if good else "MISSING"))
        record("tamper-%s-diagnostic" % name, good, "grep '%s' %s" % (want.strip(), log), 0 if good else 1, log)


def main():
    try:
        ready, out, _ = check("veil-ready", [CLI, "veil", "install", "--check"])
        if not ready:
            return 1
        # The pinned installation already contains the evaluator needed by the
        # seeded Quint commands that write the existing replay fixtures.
        ENV["QUINT_HOME"] = next(line.removeprefix("ready ") for line in out.splitlines()
                                 if line.startswith("ready "))
        check("http-dispatch-proof", [tool("lean"), "-DwarningAsError=true", "graphql/proofs/HttpDispatch.lean"])
        check("http-dispatch-tests", [tool("quint"), "test", HTTP_SPEC, "--main=http_dispatch"])
        # Six transitions reach dispatch, callback completion, and terminal stuttering.
        check("http-dispatch-invariant", [tool("quint"), "run", HTTP_SPEC, "--backend=rust", "--main=http_dispatch", "--invariant=safe", "--max-samples=%d" % SMOKE_SAMPLES, "--max-steps=%d" % DISPATCH_INVARIANT_STEPS, "--seed=" + SEED])
        if verify_safety("http-dispatch", HTTP_SPEC, "http_dispatch"):
            http_dispatch_replay_checks()
        lean_checks()
        if quint_checks():
            replay_checks()
        single_policy_checks()
        list_origin_checks()
        json_object_checks()
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
        shutil.rmtree(trace_scratch, ignore_errors=True)
    print("\n== summary ==")
    bad = 0
    for name, ok, cmd, code, log in results:
        print("%s %-34s exit=%s %s" % ("PASS" if ok else "FAIL", name, code, log))
        bad += 0 if ok else 1
    print("%d checks, %d failed" % (len(results), bad))
    return 1 if bad or not results else 0


if __name__ == "__main__":
    sys.exit(main())

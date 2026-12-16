#!/usr/bin/env python3
"""reprobuild-optimizer: the exact solvers of the layout search, out of process.

spec/Build-Layout-Analysis-And-Search.md, "The optimizer package (D3)":
a separate executable and package carrying the solvers. The engine never
links them. `repro graph --view=partition-candidates` starts this program
when it is installed and speaks JSON over stdin and stdout; when it is
absent, the search answers with its built-in greedy-fm heuristic and says so.
Installing it changes answer quality, never a build.

Problems (one request per process; the request on stdin, the answer on
stdout, diagnostics on stderr):

  test-groups  Balanced hypergraph partitioning under the connectivity
               (km1) metric, exactly as research Theorem 1 states the cost:
               assign every item (a test source) to one of k groups of at
               most `capacity` items, minimising the summed weight of the
               modules each used group reaches. The CP-SAT model is the
               research's (cpsat.py): x[i,g] assignment, y[m,g] presence,
               x[i,g] -> y[m,g] for every module m of item i, symmetry
               broken on the first k items, hinted with the caller's
               grouping.

Request:
  {"schema": 1, "problem": "test-groups", "k": K, "capacity": G,
   "weights": [bytes per module], "items": [[module, ...], ...],
   "hint": [group per item], "time_limit_s": 60, "workers": 8}

Answer:
  {"schema": 1, "backend": "cp-sat", "solver_version": "...",
   "status": "OPTIMAL" | "FEASIBLE" | "INFEASIBLE" | "UNKNOWN",
   "assignment": [group per item], "objective": int, "bound": float,
   "wall_s": float}

`reprobuild-optimizer --version` prints the backends it carries.
Mt-KaHyPar and Leiden (large instances, link units) follow in BLO-M5.
"""

import json
import sys
import time

SCHEMA = 1


def solve_test_groups(req):
    from ortools.sat.python import cp_model
    import ortools

    k = int(req["k"])
    cap = int(req["capacity"])
    weights = [int(w) for w in req["weights"]]
    items = [sorted(set(int(m) for m in it)) for it in req["items"]]
    hint = req.get("hint") or []
    n = len(items)
    if n == 0 or k <= 0:
        return {"status": "INFEASIBLE", "assignment": [], "objective": 0,
                "bound": 0.0, "wall_s": 0.0}
    # Modules reached by exactly the same items are present in exactly the
    # same groups in every assignment, so one presence variable per such
    # class (weighted by the class's summed bytes) is the same model with
    # fewer variables (the research's cpsat.py kept one per module).
    holders = {}
    for i, it in enumerate(items):
        for mo in it:
            holders.setdefault(mo, []).append(i)
    classes = {}
    for mo, hs in holders.items():
        key = tuple(hs)
        classes[key] = classes.get(key, 0) + weights[mo]
    m = cp_model.CpModel()
    x = {(i, g): m.NewBoolVar(f"x{i}_{g}") for i in range(n) for g in range(k)}
    cls = sorted(classes.items())
    y = {(c, g): m.NewBoolVar(f"y{c}_{g}") for c in range(len(cls))
         for g in range(k)}
    for i in range(n):
        m.AddExactlyOne(x[i, g] for g in range(k))
    for g in range(k):
        m.Add(sum(x[i, g] for i in range(n)) <= cap)
    for c, (hs, _) in enumerate(cls):
        for i in hs:
            for g in range(k):
                m.AddImplication(x[i, g], y[c, g])
    # Symmetry breaking: item p may only use groups 0..p (groups are
    # interchangeable), as in the research model.
    for p in range(min(k, n)):
        for g in range(p + 1, k):
            m.Add(x[p, g] == 0)
    m.Minimize(sum(w * y[c, g] for c, (_, w) in enumerate(cls)
                   for g in range(k)))
    if len(hint) == n:
        # Relabel the hint so that it satisfies the symmetry breaking.
        relabel = {}
        for i in range(n):
            if hint[i] not in relabel:
                relabel[hint[i]] = len(relabel)
        if len(relabel) <= k:
            for i in range(n):
                g = relabel[hint[i]]
                for gg in range(k):
                    m.AddHint(x[i, gg], 1 if gg == g else 0)
    s = cp_model.CpSolver()
    s.parameters.max_time_in_seconds = float(req.get("time_limit_s", 60))
    s.parameters.num_workers = int(req.get("workers", 8))
    s.parameters.random_seed = 0
    t = time.time()
    st = s.Solve(m)
    wall = time.time() - t
    status = s.StatusName(st)
    out = {"status": status, "wall_s": round(wall, 3),
           "solver_version": getattr(ortools, "__version__", "unknown")}
    if st in (cp_model.OPTIMAL, cp_model.FEASIBLE):
        assignment = []
        for i in range(n):
            assignment.append(next(g for g in range(k) if s.Value(x[i, g])))
        out["assignment"] = assignment
        out["objective"] = int(round(s.ObjectiveValue()))
        out["bound"] = float(s.BestObjectiveBound())
    else:
        out["assignment"] = []
    return out


PROBLEMS = {"test-groups": solve_test_groups}


def main(argv):
    if len(argv) > 1 and argv[1] in ("--version", "-V"):
        try:
            import ortools
            v = getattr(ortools, "__version__", "unknown")
        except ImportError:
            v = "missing"
        print(json.dumps({"schema": SCHEMA, "backends": {"cp-sat": v},
                          "problems": sorted(PROBLEMS)}))
        return 0
    try:
        req = json.load(sys.stdin)
    except ValueError as e:
        print(f"reprobuild-optimizer: the request is not JSON: {e}",
              file=sys.stderr)
        return 2
    problem = req.get("problem")
    if req.get("schema") != SCHEMA or problem not in PROBLEMS:
        print(f"reprobuild-optimizer: unsupported request (schema "
              f"{req.get('schema')}, problem {problem})", file=sys.stderr)
        return 2
    ans = PROBLEMS[problem](req)
    ans["schema"] = SCHEMA
    ans["backend"] = "cp-sat"
    json.dump(ans, sys.stdout)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))

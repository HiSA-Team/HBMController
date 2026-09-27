#!/usr/bin/env python3
"""Turn a Questa simulate.log from nmp_head_engine_tb into one CSV row.

Usage:
    parse_sim_log.py results.csv log [log ...]

Appends one row per log, creating the file with a header if it does not exist.
Re-parsing the same log replaces its row, so the sweep can be re-run safely.
Everything comes from the [TB STAT] / [TB SUMMARY] lines; nothing is inferred.
"""
import csv, os, re, sys

FIELDS = ["run", "d", "S", "mode", "skew", "dist", "seed", "debug",
          "cyc_pass_k", "cyc_softmax", "cyc_pass_v", "cyc_total", "cyc_tail",
          "cyc_per_token", "bytes_moved", "b_per_cycle", "pct_peak",
          "beats", "dropped", "credit_stalls", "lane_not_ready", "starved",
          "alias_events", "alias_worst", "max_rel_err", "result"]

# doc/nmp/logs/sim_d128_S512_modoB_skew1_normal_seed1[_nodebug].log
NAME = re.compile(
    r"sim_(?:d(?P<d>\d+)_)?S(?P<S>\d+)_modo(?P<mode>[AB])"
    r"(?:_skew(?P<skew>\d))?_(?P<dist>normal|wide|extreme)_seed(?P<seed>\d+)"
    r"(?P<nodebug>_nodebug)?")

def num(pat, text, cast=float, default=""):
    m = re.search(pat, text)
    return cast(m.group(1)) if m else default

def parse(path):
    t = open(path, errors="replace").read()
    r = {k: "" for k in FIELDS}
    r["run"] = os.path.basename(path)

    m = NAME.search(r["run"])
    if m:
        g = m.groupdict()
        r.update(d=g["d"] or "128", S=g["S"], mode=g["mode"],
                 skew=g["skew"] if g["skew"] is not None else "0",
                 dist=g["dist"], seed=g["seed"],
                 debug="0" if g["nodebug"] else "1")

    # [TB STAT] cycles: pass K 12341, softmax 2053, pass V 12458, total 26985
    c = re.search(r"cycles: pass K (\d+), softmax (\d+), pass V (\d+), total (\d+)", t)
    if c:
        k, s, v, tot = map(int, c.groups())
        r.update(cyc_pass_k=k, cyc_softmax=s, cyc_pass_v=v, cyc_total=tot,
                 cyc_tail=tot - (k + s + v))
    if not r["S"]:
        r["S"] = num(r"\[TB STAT\] S=(\d+)", t, int)

    # [TB STAT] PAPER: 1048576 B moved, 38.86 B/cycle of 64 peak -> 60.7 % ... 13.18 cycles/token
    p = re.search(r"PAPER: (\d+) B moved, ([\d.]+) B/cycle of \d+ peak "
                  r"-> ([\d.]+) % of channel peak; ([\d.]+) cycles/token", t)
    if p:
        r.update(bytes_moved=int(p.group(1)), b_per_cycle=float(p.group(2)),
                 pct_peak=float(p.group(3)), cyc_per_token=float(p.group(4)))

    b = re.search(r"beats consumed (\d+), dropped (\d+), credit stalls (\d+), "
                  r"cycles with a lane not ready (\d+), starved pass cycles (\d+)", t)
    if b:
        r.update(beats=int(b.group(1)), dropped=int(b.group(2)),
                 credit_stalls=int(b.group(3)), lane_not_ready=int(b.group(4)),
                 starved=int(b.group(5)))

    a = re.search(r"entry aliasing: (\d+) events, worst token distance (\d+)", t)
    if a:
        r.update(alias_events=int(a.group(1)), alias_worst=int(a.group(2)))

    r["max_rel_err"] = num(r"max rel err ([\d.e+-]+)", t, str)
    r["result"] = num(r"RESULT: (\w+)", t, str, "NO-SUMMARY")
    return r

def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    out, logs = sys.argv[1], sys.argv[2:]
    rows = {}
    if os.path.exists(out):
        with open(out) as f:
            for row in csv.DictReader(f):
                rows[row["run"]] = row
    for p in logs:
        if not os.path.exists(p):
            print(f"  missing: {p}"); continue
        r = parse(p)
        rows[r["run"]] = r
        flag = "" if r["result"] == "PASS" else f"   <-- {r['result']}"
        print(f"  {r['run'][:52]:54s} {r['pct_peak'] or '?':>6} % peak{flag}")
    with open(out, "w", newline="") as f:
        w = csv.DictWriter(f, FIELDS)
        w.writeheader()
        for k in sorted(rows, key=lambda n: (rows[n].get("d", ""),
                                             int(rows[n].get("S") or 0),
                                             rows[n].get("mode", ""))):
            w.writerow(rows[k])
    print(f"\n{len(rows)} runs in {out}")

if __name__ == "__main__":
    main()

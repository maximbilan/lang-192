#!/usr/bin/env python3
"""Benchmark runner for the 192-core box.

For every entry and thread count: pin the process to cores 0..n-1 with taskset,
run `./run.sh <input> <n>`, measure wall time and peak memory, and check the
output against the expected answer byte for byte. Order is shuffled within each
repetition. Results are appended to a CSV, so a run can be stopped and resumed.

usage: bench.py --entries /opt/entries --input /mnt/ram/enwiki.xml \
                --expected expected.txt --out results.csv \
                [--langs c,go] [--threads 1,2,4,...] [--reps 3] [--max-seconds 7200]
"""
import argparse
import csv
import hashlib
import os
import random
import subprocess
import sys
import time
from pathlib import Path

THREADS = [1, 2, 4, 8, 16, 32, 64, 96, 128, 192]   # pass --threads for smaller boxes
FIELDS = ["lang", "threads", "rep", "wall_s", "user_s", "sys_s", "mem_peak_mb",
          "maxrss_mb", "ok", "exit", "started_utc", "input_bytes"]


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


ENV = {"PATH": "/opt/lang192/bin:/usr/bin:/bin", "HOME": "/home/bench", "LANG": "C.UTF-8"}  # same for everyone
CG = Path("/sys/fs/cgroup/lang192")   # cgroup v2: memory.peak = the whole run's memory, all processes


def run_one(entry, inp, n, max_s, out_path, tag, as_user=None):
    """Returns wall seconds, exit status, rusage (run.sh plus reaped children), cgroup peak bytes."""
    cg = CG / tag
    cg.mkdir()
    def enter():
        (cg / "cgroup.procs").write_text(str(os.getpid()))
    cmd = ["taskset", "-c", f"0-{n - 1}", "./run.sh", str(inp), str(n)]
    if as_user:   # drop root (needed only for the cgroup) before the program starts
        cmd = ["setpriv", f"--reuid={as_user}", f"--regid={as_user}", "--init-groups"] + cmd
    with open(out_path, "wb") as out:
        t0 = time.perf_counter()
        p = subprocess.Popen(cmd, cwd=entry, stdout=out, stderr=subprocess.DEVNULL, env=ENV,
                             start_new_session=True, preexec_fn=enter)
        deadline = time.monotonic() + max_s
        while True:
            pid, status, ru = os.wait4(p.pid, os.WNOHANG)
            if pid:
                break
            if time.monotonic() > deadline:
                os.killpg(p.pid, 9)
                _, status, ru = os.wait4(p.pid, 0)
                status = -9
                break
            time.sleep(0.002)
        wall = time.perf_counter() - t0
    # leftovers (daemonized workers) die with the cgroup
    (cg / "cgroup.kill").write_text("1")
    peak = int((cg / "memory.peak").read_text())
    for _ in range(100):
        try:
            cg.rmdir()
            break
        except OSError:
            time.sleep(0.05)
    return wall, status, ru, peak


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--entries", required=True)
    ap.add_argument("--input", required=True)
    ap.add_argument("--expected", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--langs", default="")
    ap.add_argument("--threads", default=",".join(map(str, THREADS)))
    ap.add_argument("--reps", type=int, default=1)
    ap.add_argument("--max-seconds", type=float, default=7200)
    ap.add_argument("--seed", type=int, default=192)
    ap.add_argument("--as-user", default="bench")
    args = ap.parse_args()

    entries = Path(args.entries)
    langs = args.langs.split(",") if args.langs else sorted(p.name for p in entries.iterdir() if p.is_dir())
    threads = [int(t) for t in args.threads.split(",")]
    want = sha256(args.expected)
    size = os.path.getsize(args.input)
    out_csv = Path(args.out)
    done = set()
    if out_csv.exists():
        with open(out_csv) as f:
            done = {(r["lang"], int(r["threads"]), int(r["rep"])) for r in csv.DictReader(f)}
    new = not out_csv.exists()
    rng = random.Random(args.seed)
    tmp = Path("/tmp/bench-out")
    tmp.mkdir(exist_ok=True)
    CG.mkdir(exist_ok=True)
    (CG / "cgroup.subtree_control").write_text("+memory")

    with open(out_csv, "a", newline="") as f:
        w = csv.DictWriter(f, fieldnames=FIELDS)
        if new:
            w.writeheader()
        for rep in range(1, args.reps + 1):
            jobs = [(l, n) for l in langs for n in threads if (l, n, rep) not in done]
            rng.shuffle(jobs)
            for lang, n in jobs:
                started = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
                outp = tmp / f"{lang}-{n}-{rep}.txt"
                wall, status, ru, peak = run_one(entries / lang, args.input, n, args.max_seconds, outp,
                                                 f"{lang}-{n}-{rep}-{os.getpid()}", args.as_user)
                ok = status == 0 and sha256(outp) == want
                row = {
                    "lang": lang, "threads": n, "rep": rep, "wall_s": f"{wall:.3f}",
                    "user_s": f"{ru.ru_utime:.2f}", "sys_s": f"{ru.ru_stime:.2f}",
                    "mem_peak_mb": f"{peak / 2**20:.0f}",
                    "maxrss_mb": f"{ru.ru_maxrss / 1024:.0f}",   # largest single process; counts mmapped input pages
                    "ok": int(ok), "exit": status, "started_utc": started, "input_bytes": size,
                }
                w.writerow(row)
                f.flush()
                print(f"{started} {lang:10} n={n:<4} rep={rep} {wall:9.2f}s {peak / 2**30:6.1f} GB {'ok' if ok else 'WRONG'}", flush=True)
                if ok:
                    outp.unlink()


if __name__ == "__main__":
    sys.exit(main())

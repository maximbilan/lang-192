#!/usr/bin/env python3
"""Film runs: run each entry once at full width while recording every core's
activity from /proc/stat every 50 ms. Kept separate from the timed runs in
bench.py, so the sampler never touches the measurements.

usage: film.py --entries /opt/entries --input /mnt/ram/enwiki.xml \
               --expected expected.txt --threads 32 --out film/
Writes film/<lang>.json: {"lang", "threads", "wall_s", "ok", "dt", "cores",
"samples": [[t, [busy per core 0..1], [system share per core 0..1]], ...]}
"""
import argparse
import hashlib
import json
import os
import threading
import time
from pathlib import Path

import bench


def read_stat():
    cores = {}
    with open("/proc/stat") as f:
        for line in f:
            if line.startswith("cpu") and line[3].isdigit():
                p = line.split()
                v = list(map(int, p[1:9]))  # user nice system idle iowait irq softirq steal
                cores[int(p[0][3:])] = (sum(v), v[3] + v[4], v[2] + v[5] + v[6])
    return [cores[i] for i in sorted(cores)]


class Sampler(threading.Thread):
    def __init__(self, dt):
        super().__init__(daemon=True)
        self.dt, self.samples, self.stop = dt, [], threading.Event()

    def run(self):
        t0 = time.perf_counter()
        prev = read_stat()
        while not self.stop.is_set():
            time.sleep(self.dt)
            cur = read_stat()
            busy, sys_ = [], []
            for (tot0, idle0, s0), (tot1, idle1, s1) in zip(prev, cur):
                d = max(tot1 - tot0, 1)
                busy.append(round(1 - (idle1 - idle0) / d, 3))
                sys_.append(round((s1 - s0) / d, 3))
            self.samples.append([round(time.perf_counter() - t0, 3), busy, sys_])
            prev = cur


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--entries", required=True)
    ap.add_argument("--input", required=True)
    ap.add_argument("--expected", required=True)
    ap.add_argument("--threads", type=int, required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--langs", default="")
    ap.add_argument("--dt", type=float, default=0.05)
    ap.add_argument("--as-user", default="bench")
    args = ap.parse_args()

    entries = Path(args.entries)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    langs = args.langs.split(",") if args.langs else sorted(p.name for p in entries.iterdir() if p.is_dir())
    want = hashlib.sha256(Path(args.expected).read_bytes()).hexdigest()
    bench.CG.mkdir(exist_ok=True)
    (bench.CG / "cgroup.subtree_control").write_text("+memory")
    for lang in langs:
        res = Path(f"/tmp/film-{lang}.txt")
        s = Sampler(args.dt)
        s.start()
        time.sleep(0.5)  # half a second of idle cores before the start
        wall, status, _, peak = bench.run_one(entries / lang, args.input, args.threads, 7200, res,
                                              f"film-{lang}-{os.getpid()}", args.as_user)
        time.sleep(0.5)
        s.stop.set()
        s.join()
        ok = status == 0 and bench.sha256(res) == want
        (out / f"{lang}.json").write_text(json.dumps({
            "lang": lang, "threads": args.threads, "wall_s": round(wall, 3), "ok": ok,
            "start_offset_s": 0.5, "dt": args.dt, "cores": len(s.samples[0][1]) if s.samples else 0,
            "mem_peak_mb": round(peak / 2**20), "samples": s.samples}))
        print(f"{lang:10} {wall:8.2f}s {'ok' if ok else 'WRONG'} {len(s.samples)} samples", flush=True)


if __name__ == "__main__":
    main()

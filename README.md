# lang-192: counting every word in Wikipedia in 9 languages, on 1 to 192 cores

Nine fresh Claude Code agents (Claude Opus 5.5),
one per language, got the same spec and prompt. Each one wrote a program that counts every word
in the English Wikipedia XML dump (119 GB) and prints the total, the unique count and the top 1000
words. Each program was then benchmarked from 1 to 192 cores on a c8g.48xlarge (192 Graviton4
cores, 2 NUMA nodes).

Languages: C, Rust, Zig, Go, Swift, Java (JDK 25), JavaScript (Node 26), Python 3.15 (GIL),
Python 3.15t (free-threaded).

No human edited the code. The agents had 45 minutes each, the standard library only (no third-party
code), and no way to compile or run anything locally: every build and test ran on a Linux dev box
through a `./remote` command. What each agent got is in [`task/`](task/); what it wrote is in
[`results/agents/<lang>/src/`](results/agents/), with its `NOTES.md`.

## Results (192 cores, median of 3 runs; 1 core, one run)

| | 192 cores | 1 core | speedup |
|---|---|---|---|
| Zig | 1.63 s | 2:09 | 79× |
| Rust | 1.65 s | 2:14 | 81× |
| C | 1.81 s | 3:23 | 112× |
| Swift | 2.14 s (2.141) | 3:19 | 93× |
| Go | 2.14 s (2.142) | 2:59 | 83× |
| Java | 7.39 s (best 4.07 s at 96) | 3:41 | 30× |
| JavaScript | 10.93 s | 10:13 | 56× |
| Python | 19.96 s | 40:00 | 120× |
| Python, no GIL | 28.66 s | 48:25 | 101× |

- Every output was byte-identical to two independent references: 15,747,966,971 words and
  54,965,682 unique words (sha256 b875cbcb…). The top words are the 399.7M, then quot, gt and lt,
  which are XML escapes.
- On the 32-core box (r8g.8xlarge) Rust won: 4.5 s vs Zig 7.5 s.
- Java got slower after 96 cores. Its user CPU went from 347 s at 96 cores to 1,171 s at 192,
  with Epsilon GC, so it isn't the garbage collector. Not profiled yet.
- All 9 agents finished on their own in 10–24 minutes and passed 45/45 checks on the pristine
  tests. The API-equivalent cost was ~$28.5; the agents actually ran on a subscription.
  AWS cost was about $20 (on credits), worked out from CloudTrail launch/stop times and spot prices:
  the 192-core spot box $15.40 (5.3 h, us-east-1d), the dev box $2.80, the 32-core box $0.90,
  disks and IPs ~$0.65, S3 ~$0.56/month.

## What the fastest three wrote

Zig, Rust and C ended within 11% of each other, and the three agents, which never saw each other's
work, converged on nearly the same design:
- NEON turns each 64-byte block into a 64-bit "is letter" mask; word starts and ends come from
  shifts and count-trailing-zeros, with no per-byte branching.
- A hand-written open-addressing hash table per thread (linear probing, slot index from the top
  hash bits), not the standard library's map. Short words are stored inline in the slot.
- Slots are prefetched in batches (64 words for Zig and Rust, 128 for C), so cache misses overlap.
- The merge splits the hash space into partitions (4096 or 16384), which are contiguous slot ranges
  in every thread's table, so all threads merge in parallel.
- Big allocations are freed in parallel before exit (huge pages for C and Rust).

Each agent's own summary is its `NOTES.md`: [Zig](results/agents/zig/src/NOTES.md),
[Rust](results/agents/rust/src/NOTES.md), [C](results/agents/c/src/NOTES.md).

## Layout

| Path | What |
|---|---|
| `task/` | What each agent got: `SPEC.md`, `BRIEF.md` (template), `check.sh`, `toolchains/<lang>.md`, `tests/` |
| `ref/` | Reference counter (`wordfreq.py`) and an independent cross-check |
| `tools/arena-remote.sh` | Agent runner used: Claude Code on the Mac is edit-only (`sandbox-remote.sb`); `./remote` (`remote.tmpl`) runs every build and test on the dev box as that language's Linux user. `all-batches.sh` and `rest.sh` are the batches that ran |
| `tools/arena.sh`, `tools/env-mac.sh`, `tools/sandbox.sb`, `infra/arena.sh` | Earlier variants (agents fully local, or agents on the box), not used for the results |
| `tools/make_tests.py` | Generates `task/tests` from a Wikipedia sample (seeded) |
| `infra/` | AWS plumbing: `aws.sh` (launch/ip/ssh/terminate, spot, safety timer), `setup.sh` (pinned toolchains), `prep-data.sh` (dump → S3 + reference), `bench-box.sh`, `overnight.sh` (unattended film + sweep + repeats), `agent-user.sh`, `sshcfg.sh` |
| `bench/bench.py` | Timed runs: `taskset 0..n-1`, unprivileged user, cgroup `memory.peak`, byte-exact check, CSV resume |
| `bench/film.py` | Separate untimed runs that sample every core's `/proc/stat` every 50 ms (for the video) |
| `results/agents/<lang>/` | Each agent's code + NOTES.md (`src/`), its stream-json log, `verify.txt`, `arena.txt` |
| `results/c8g192/` | 192-core box: `sweep.csv` (251 runs), `film/*.json` (192 threads), logs |
| `results/r8g32/` | 32-core box: `sweep32.csv`, `quick32.csv`, `film/*.json` (32 threads). The `ok=0` rows in `quick32.csv` ran before the reference existed; all 9 outputs matched it later (b875cbcb…) |
| `charts/charts.py` | Charts → `out/charts/*-{light,dark}.png` (`uv run --with matplotlib charts/charts.py`) |
| `video/render.py` | The "lit cores" video → `out/video/lit-cores.mp4` (numpy, Pillow, ffmpeg, Inter TTFs in `out/fonts`) |

## Data that isn't here

- The input: Wikimedia's `enwiki-20261201-pages-articles.xml.bz2` (sha1 `70674cf2…`), decompressed
  to 118,955,333,313 bytes. `results/expected.txt` is the reference output for it.
- The four big test inputs (`binary`, `long-word`, `many-unique`, `wiki-64m`) are not committed.
  `tools/make_tests.py <enwiki-sample.xml>` regenerates them from a Wikipedia sample (seeded), and
  their hashes are in `task/tests/INPUTS.sha256`. Their `.expected` files are here.
- The video and charts are rendered into `out/`, which is ignored.

## About the logs

`results/agents/*/*.jsonl` are Claude Code's stream-json output for each agent. Removed before
publishing: the session's init, hook and rate-limit events (they describe my machine and account,
not the run). Replaced: my home directory with `/Users/me` and the dev box's IP with `BOX_IP`.
Nothing else was edited. The sandbox profiles in `tools/*.sb` use the same `/Users/me` paths;
change them to yours.

## Running it yourself

The AWS scripts in `infra/` expect an AWS profile (`AWS_PROFILE`, default `default`) in us-east-1
and create their own key pair, security group and bucket. Spot prices and quotas for 192-core
Graviton boxes vary by account and zone. To benchmark one program locally:
`results/agents/<lang>/src/build.sh`, then `run.sh <file> <threads>`; `task/check.sh` runs the tests.

## License

MIT, see [LICENSE](LICENSE). Wikipedia text and derived counts: CC BY-SA 4.0, Wikimedia Foundation.

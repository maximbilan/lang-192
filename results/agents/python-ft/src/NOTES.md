# wordfreq — free-threaded CPython 3.15t

Approach (all hot loops run in C built-ins; Python only orchestrates):

- **Count phase.** `<threads>` OS threads (no GIL) pull 1 MiB chunk indices
  from a lock-protected counter. Each chunk is read with `os.pread`, mapped with
  one `bytes.translate` (A–Z→a–z, a–z kept, every other byte → space), split
  with `bytes.split()`, and counted into a per-thread dict with
  `collections._count_elements` (the C fast path behind `Counter`).
  A word belongs to the chunk holding its first byte: a chunk drops its leading
  partial word, and extends its last word by reading past its end until a
  non-letter (works for words of any length).
- **Partition + merge.** Each thread splits its own dict into `P = threads`
  hash partitions (key list + count list), then waits at a barrier. Thread `p`
  then merges partition `p` from every thread with C-level
  `dict.update(zip(keys, map(add, counts, map(m.get, keys, repeat(0)))))`.
  `unique` = sum of partition sizes. Each partition keeps only the items with
  count ≥ its own 1000th-largest count. The final top 1000 is picked from those
  candidates (sorted by `(-count, word)`).
- **Tuning.** `MIMALLOC_PURGE_DELAY=-1` keeps freed memory mapped, which
  removes most per-chunk page faults (sys time 3.5 s → 0.7 s at 32 threads).
  1 MiB chunks gave the best scaling. GC is disabled, `-S` skips `site`, and
  `os._exit` skips tearing down the huge dicts.
- Measured on the shared dev box: ~30 s/GB single-threaded (~190 ns/word,
  dominated by `split` and the dict count), 1 GB in ~1.3–1.8 s at 32 threads.
  Choices that measured slower: str keys, a fresh dict per chunk, chunks
  smaller than 1 MiB.

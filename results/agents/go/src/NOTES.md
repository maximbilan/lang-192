# wordfreq in Go — approach

- Input is read with `pread` into a per-worker 256 KB buffer (stays in cache,
  avoids mmap page-fault contention and the page-table teardown of a 100 GB
  mapping at exit). Chunks are claimed dynamically through an atomic counter
  by exactly `<threads>` goroutines (GOMAXPROCS = threads). Each chunk reads
  one byte before and a little after its range and moves both edges to word
  boundaries (reading more if a word runs past the buffer), so a word belongs
  to the chunk where it starts. (`WF_MMAP=1` switches to an mmap path.)
- Tokenizing is SWAR: 8 bytes at a time give a 64-bit "is letter" mask per
  64-byte block; word starts/ends come from `L &^ (L<<1|carry)` and trailing
  zero counts. Words ≤16 bytes are built without branches from two unaligned
  8-byte loads, OR 0x20 (lowercase), masked to length. Longer words take a slow
  path (stored in full, compared by bytes).
- Per-thread open-addressing hash tables (no locks): a 16-byte-entry table for
  words of ≤8 letters and a 32-byte-entry table for the rest. Words are hashed
  in batches; each batch first touches all its table slots so cache misses
  overlap, then probes and updates. Tables are allocated with anonymous mmap +
  MADV_HUGEPAGE (fewer TLB misses and page faults; ~25% faster at 32 threads).
- Merge: each worker splits its tables into `threads` hash partitions; then each
  worker merges one partition from all workers (batched with the same
  touch-then-probe trick), counts its distinct words and
  keeps a top-1000 heap. The main thread merges the per-partition top lists
  and sorts them (count desc, word asc).
- GC disabled; output written with one buffered writer.
- Dev box, 32 shared cores: 4 GB (64× wiki-64m): 1 thread 6.9 s, 32 threads
  0.28 s. 1.7 GB of 26 letter-rotated copies (5.4M distinct words): 1 thread
  4.0 s, 32 threads 0.23 s. Tried: PGO (no gain), load factor 0.75 (slower),
  mmap input (same speed, more kernel time).

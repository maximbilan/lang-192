# wordfreq — Rust approach

- **Input**: the file is split into 256 KB chunks handed out through an atomic counter.
  Each worker `pread`s a chunk, plus one byte before it, into its own buffer that stays in cache.
  A word belongs to the chunk it starts in. A word that runs past the chunk end is finished
  by reading on from the file (slow path, so words of any length work).
- **Scanning**: NEON builds a 64-bit "is letter" mask per 64-byte block. Word start and
  end events are `mask ^ (mask << 1 | carry)`, walked in pairs with `trailing_zeros`.
- **Keys**: words of up to 16 letters are kept inline as two little-endian u64s: an
  unaligned load, OR 0x20 to lowercase, then a mask to the word length. Longer words go into
  a per-thread arena with a stored 64-bit hash. Hash = 128-bit multiply-fold.
- **Counting**: each thread has its own open-addressing (linear probing) table with
  32-byte slots, indexed by the hash's top bits. Lookups are batched: each word's slot is
  prefetched as it is found, and the batch is inserted every ~64 words. Tables live in
  2 MB-aligned `mmap` memory with `MADV_HUGEPAGE`, which was a big win (fewer TLB misses,
  cheap teardown).
- **Merge**: since slots are ordered by the hash's top bits, partition `p` (4096 of them,
  from the top 12 bits) is a contiguous slot range in every thread table, plus the probe
  spill-over. Threads claim partitions dynamically and merge them into small tables in
  parallel. Each partition returns only words whose count is at least a running lower
  bound on the global 1000th-largest count. The final sort runs on a few thousand candidates.
- Worker tables are freed in parallel before exit. `WF_TIME=1` prints phase timings to stderr.

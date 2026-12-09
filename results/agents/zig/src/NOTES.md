# wordfreq in Zig — approach

- `mmap` the input read-only. Workers (exactly `<threads>`, the main thread is
  worker 0, the others spawned as a binary tree) take chunks of up to 4 MB from
  an atomic counter. Each chunk gets `MADV_POPULATE_READ` before the scan and
  `MADV_DONTNEED` after it, so the 100 GB of page-table teardown happens in
  parallel and not in one thread at exit. A word belongs to the chunk where it
  starts: a worker skips a partial word at its chunk start and reads past its
  chunk end to finish its last word.
- Scanning: NEON (`@Vector`) builds a 64-bit "is letter" mask per 64-byte block.
  Word starts and ends come from ctz on that mask, with an "open word" carried
  across blocks.
- Words of 16 bytes or less are lowercased into two u64 keys (`load | 0x20..`
  and a length mask), and hashed with one 64x64->128 multiply fold. Longer
  words are copied lowercased into a per-thread arena; the entry holds a
  pointer to the copy.
- Each thread has its own open-addressing table (32-byte entries, linear
  probing, u64 counts). The table is pre-sized from bytes per thread, and the
  slot index comes from the top hash bits. Words go through a 64-entry ring:
  each new word is hashed and its slot prefetched, and the word from 64 steps
  earlier is inserted. This keeps a fixed prefetch distance, so cache misses
  overlap.
- Merge: the top 14 hash bits pick one of 16384 partitions. Because the slot
  index also uses the top bits, a partition is a contiguous slot range (plus
  linear-probe spill) in every thread table. Workers take partitions from an
  atomic counter and merge each into one reusable, L2-sized table per worker.
  They count total and unique words and keep a per-worker top-1000 min-heap,
  with keys stored by value. After a second barrier, each worker frees its
  table with `MADV_DONTNEED`. The main thread merges the heaps, sorts them,
  prints with one `write`, and calls `exit_group`.
- Checked with `./check.sh` and with `fuzz/fuzz.sh`, which compares against a
  `tr | sort | uniq` reference on random inputs at 1/2/5/16/64 threads.

# wordfreq in C: approach

- **Input**: each of the T worker threads takes 1 MB chunks from a shared atomic
  counter and reads them with `pread` into its own buffer, which is padded so
  word loads can safely run past the end. A word belongs to the chunk it starts
  in. A chunk skips a word that started before it, and a word that runs past
  the chunk end is finished by reading on from the file (so words of any length
  work).
- **Scan**: NEON turns each 64-byte block into a 64-bit letter mask
  (`(b|0x20)-'a' < 26`). Word starts and ends come from `m & ~(m<<1|carry)` and
  `~m & (m<<1|carry)`, and are paired using `ctz`, so there is no per-byte
  branching. Lowercasing is `|0x20`, done 8 bytes at a time during hashing and
  comparison.
- **Counting**: each thread has its own open-addressing hash table (linear
  probing, table index taken from the top hash bits, entries 64-byte aligned on
  THP-backed mmap). Each entry stores a hash/length tag, the first 8 lowercased
  bytes inline, a 64-bit count, and a pointer to the key only for words longer
  than 8 bytes. Words are handled in batches of 128: hash and prefetch every
  slot, then look them all up. This hides cache-miss latency.
- **Merge**: the tables are indexed by the top hash bits, so each of the 4096
  hash partitions is a contiguous slot range in every thread's table (plus any
  probe spill past the end of the range). In phase 2 the same T threads claim
  partitions, merge that range from all tables into a small local table, count
  the distinct words and keep a top-1000 heap. The main thread then sorts the
  T*1000 candidates and prints.
- Counts are 64-bit. Output is built in one buffer and written with a single
  `fwrite`.
- **Memory**: tables and key arenas come from 2 MB-aligned `mmap` with
  `MADV_HUGEPAGE`, which cuts TLB misses and page faults. When a table grows,
  the old one is unmapped. Each table starts at a size estimated from
  bytes per thread. After the output is written, every thread unmaps its own
  table and arenas in parallel before `_exit`. Without this the kernel frees
  many GB serially at process exit. At 30 threads on a 1.7 GB many-unique test
  this took wall time from 0.41 s to 0.23 s.
- `WF_TIME=1` prints per-phase timings to stderr.

# wordfreq in Java — notes

Single file `src/WordFreq.java`, JDK 25, standard library only. `run.sh` uses Epsilon GC (no GC
work at all), a large `-Xmx`, and transparent huge pages.

**Counting phase.** The file is split into 16 MB segments that `<threads>` workers claim through an
atomic counter. A segment owns the words that *start* inside it, so a word that crosses a segment
boundary is counted exactly once. Each worker reads 128 KB blocks with positional
`FileChannel.read` and cuts each block at its last non-letter, so every word in a block is complete.
Scanning uses SWAR: one 8-byte load and a few ALU ops give a letter mask, and a multiply gathers
eight of those into one 64-bit bitmask per 64 bytes. Word starts and ends come from
`m & ~(m<<1)` and `~m & (m<<1)`. Their positions go into int arrays, and a second loop hashes the
words. Running the two loops separately avoids a serial load→ctz→load dependency chain.

**Per-thread hash table.** Open addressing with linear probing and 32-byte slots
`[k0, k1, count, hash]`. Words of ≤16 letters are stored inline, lowercased by `| 0x20` and
zero-padded, in `k0`/`k1`. Longer words go into a per-thread byte arena; for those, `k0` holds a
pointer whose low byte is 0, which can never happen for an inline word. The slot index comes from the
top bits of a 64-bit mixed hash.

**Merge phase (parallel).** The top 12 hash bits define 4096 partitions. Because the slot index uses
the top hash bits, partition *p* occupies a contiguous slot range in every thread's table, plus the
probe overflow until the next empty slot. The same workers claim partitions through an atomic counter
and merge that slot range from all tables into a reusable partition table. The partition's size is
added to `unique`, and every entry goes through a per-worker top-1000 min-heap (count desc, then
bytes asc). The main thread sorts the ≤ T×1000 candidates and prints the result.

Exactly `<threads>` worker threads do all the work. The main thread only waits and prints.

**Measured on the shared dev box** (2 GB = wiki-64m ×32): 1 thread ≈ 4.9 s, 4 threads ≈ 1.4 s,
32 threads ≈ 0.7 s. JVM start is about 40 ms. Tried and dropped: C1-only, lower JIT thresholds
(better warm-up, worse steady state), look-ahead loads for prefetching, and a separate 16-byte-slot
table for words of ≤8 letters. None of these helped. Debug switches: `-Dtiming=true` prints phase
times to stderr; `-Dnohash` / `-Dnoscan` skip work for profiling.

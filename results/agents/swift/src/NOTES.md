# wordfreq in Swift — notes

- **Split:** the file is cut into `<threads>` byte ranges. Each boundary is moved forward
  until the byte before it is not a letter (found with a small `pread`), so no word
  straddles two ranges.
- **Reading:** each worker `pread`s its range in 256 KB pieces into a private buffer.
  A partial word at the end of a piece is carried into the next piece. There is no
  mmap, so there are no page faults or page-table teardown for a 100 GB tmpfs file.
- **Scanning:** SWAR over 64-byte blocks. Each 8-byte group is classified as letter or
  not with add/mask tricks, then packed into a 64-bit mask with a multiply. Word starts
  and ends come from `m & ~(m<<1|carry)` and `~m & (m<<1|carry)` and are paired in order.
- **Counting:** each worker has its own open-addressing table (linear probing, load
  factor ≤ 0.5, 32-byte entries: hash32+length, first 8 lowercased bytes, count, and a
  pointer to the full word in a per-worker arena for words longer than 8 bytes).
  Lowercasing is `| 0x20` on whole 8-byte loads. Words are hashed in batches of 64, and
  each target slot is touched first so the cache misses overlap (about 25% faster when
  the table is larger than the cache). Tables and arena chunks use `MADV_HUGEPAGE`.
- **Merge:** the home slot is the top bits of the hash, so the top 10 bits pick one of
  1024 partitions, and a partition is a contiguous slot range in every worker's table
  (plus the linear-probe overflow past its end). The same threads merge partitions
  `t, t+T, ...` into a scratch table, count unique words, and keep a running top 1000.
  A final sort of at most `T*1000` candidates gives the output (count desc, then bytes
  asc). With 1 thread the merge is skipped and the single table is read directly.
- Counts are `UInt64`. Built with `swiftc -Ounchecked -wmo` (plus `-static-stdlib` when
  available). No Foundation; raw pthreads.
- Tried and dropped: 64-byte entries holding 32 bytes of the word inline (slower:
  bigger footprint) and load factor 0.7 (slower: more probes).

# wordfreq in Python: approach

- Per chunk: `os.pread` about 4 MB, then `bytes.translate` with a 256-byte table
  (A-Z goes to a-z, letters stay, every other byte becomes a space), then
  `bytes.split()` and `collections._count_elements` into a plain dict. The hot
  loop stays in C (about 130 ns per word). Chunk boundaries: a chunk owns the
  words that *start* in it. It drops a leading word that began in the previous
  chunk and extends its last word past its end with small preads, so words of
  any length work.
- `threads == 1`: everything runs in one process with no fork.
- `threads == N > 1`: N forked workers, one fork round. The parent writes all
  chunk indices up front as 4-byte tokens into a pipe (enlarged with
  F_SETPIPE_SZ). Workers pull tokens for dynamic load balancing.
- Shuffle: each worker splits its dict into N parts by `hash(word) % N`. Forked
  children share the hash seed. It then marshals them into one file in
  /dev/shm (one offset table per worker) and signals a "done" pipe. The parent
  collects the per-worker totals and offsets into one meta file, then releases
  all workers through a "go" pipe (a barrier).
- Phase 2: worker p merges partition p from every worker's file. It reports
  `len()` (its exact unique count) and every word whose count is at least its
  1000th-largest count, so ties at the cutoff are kept. The parent sums the
  unique counts, sorts the candidates by (-count, word) and prints the top 1000.
- Standard library only, no multiprocessing import (to save startup time).
  Python ints handle counts above 2^32.

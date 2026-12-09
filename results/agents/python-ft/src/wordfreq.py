import gc
import os
import sys
import threading
from collections import _count_elements
from heapq import nlargest
from itertools import compress, repeat
from operator import add, ge, itemgetter

gc.disable()

CHUNK = int(os.environ.get("WF_CHUNK", 1 << 20))
DEBUG = os.environ.get("WF_DEBUG")
import time

# Translation table: A-Z -> a-z, a-z -> a-z, every other byte -> space.
_tbl = bytearray(b" " * 256)
for _c in range(26):
    _tbl[65 + _c] = 97 + _c
    _tbl[97 + _c] = 97 + _c
T = bytes(_tbl)
SPACE = 32


def is_letter(b):
    return T[b] != SPACE


def main():
    path = sys.argv[1]
    nthreads = int(sys.argv[2]) if len(sys.argv) > 2 else 1
    if nthreads < 1:
        nthreads = 1
    fd = os.open(path, os.O_RDONLY)
    size = os.fstat(fd).st_size
    pread = os.pread

    nchunks = (size + CHUNK - 1) // CHUNK
    if nthreads > nchunks:
        nthreads = max(1, nchunks)

    lock = threading.Lock()
    next_chunk = [0]

    def tail_after(pos):
        # Letters (translated) starting at pos, up to the first non-letter.
        out = []
        while pos < size:
            blk = pread(fd, 1 << 16, pos)
            if not blk:
                break
            blk = blk.translate(T)
            j = blk.find(b" ")
            if j >= 0:
                out.append(blk[:j])
                break
            out.append(blk)
            pos += len(blk)
        return b"".join(out)

    def process(ci, d):
        s = ci * CHUNK
        e = s + CHUNK
        if e > size:
            e = size
        tr = pread(fd, e - s, s).translate(T)
        skip_first = False
        if s > 0 and tr[0] != SPACE:
            if pread(fd, 1, s - 1).translate(T)[0] != SPACE:
                skip_first = True
        words = tr.split()
        if not words:
            return 0
        if skip_first:
            if tr.find(b" ") < 0:
                # Whole chunk is the middle of a word owned by an earlier chunk.
                return 0
            del words[0]
            if not words:
                return 0
        if e < size and tr[-1] != SPACE:
            t = tail_after(e)
            if t:
                words[-1] = words[-1] + t
        _count_elements(d, words)
        return len(words)

    P = nthreads
    totals = [0] * nthreads
    parts = [None] * nthreads
    merged = [None] * nthreads
    barrier = threading.Barrier(nthreads)

    def local_cands(m):
        # Items that could be in the global top 1000: count >= this
        # partition's 1000th largest count.
        if len(m) > 1000:
            thr = nlargest(1000, m.values())[-1]
            return list(compress(m.items(), map(ge, m.values(), repeat(thr))))
        return list(m.items())

    def worker(tid):
        # Phase 1: count words of dynamically assigned chunks.
        d = {}
        total = 0
        while True:
            with lock:
                ci = next_chunk[0]
                next_chunk[0] = ci + 1
            if ci >= nchunks:
                break
            total += process(ci, d)
        totals[tid] = total
        if P == 1:
            merged[0] = (len(d), local_cands(d))
            return
        # Phase 2: split own dict into P hash partitions (key list, count list).
        ks = [[] for _ in range(P)]
        vs = [[] for _ in range(P)]
        for k, v in d.items():
            i = hash(k) % P
            ks[i].append(k)
            vs[i].append(v)
        del d
        parts[tid] = (ks, vs)
        barrier.wait()
        if DEBUG and tid == 0:
            print("partition %.3f" % (time.perf_counter() - T0), file=sys.stderr)
        # Phase 3: merge partition `tid` from every thread.
        p = tid
        m = {}
        for t in range(nthreads):
            pk = parts[t][0][p]
            if not pk:
                continue
            pv = parts[t][1][p]
            if not m:
                m = dict(zip(pk, pv))
                continue
            vals = list(map(add, pv, map(m.get, pk, repeat(0))))
            m.update(zip(pk, vals))
        merged[p] = (len(m), local_cands(m))

    if nthreads == 1:
        worker(0)
    else:
        ths = [threading.Thread(target=worker, args=(i,)) for i in range(nthreads)]
        for t in ths:
            t.start()
        for t in ths:
            t.join()
    total = sum(totals)

    unique = sum(n for n, _ in merged)
    if DEBUG:
        print("merge %.3f unique %d" % (time.perf_counter() - T0, unique), file=sys.stderr)
    cands = []
    for _, c in merged:
        cands.extend(c)
    if len(cands) > 1000:
        thr = nlargest(1000, map(itemgetter(1), cands))[-1]
        cands = list(compress(cands, map(ge, map(itemgetter(1), cands), repeat(thr))))
    cands.sort(key=lambda kv: (-kv[1], kv[0]))
    del cands[1000:]

    out = [b"total %d\nunique %d\n" % (total, unique)]
    out.extend(b"%d %s\n" % (c, w) for w, c in cands)
    sys.stdout.buffer.write(b"".join(out))
    sys.stdout.buffer.flush()
    os._exit(0)


T0 = time.perf_counter()
main()

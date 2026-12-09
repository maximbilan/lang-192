import os
import sys
import heapq
import marshal
from collections import _count_elements

TABLE = bytes(
    (c | 0x20) if (65 <= c <= 90 or 97 <= c <= 122) else 32 for c in range(256)
)
SPACE = 32
TOPN = 1000


def extend_word(fd, pos, size):
    """Return the letters (lowercased) starting at pos up to the first separator."""
    out = []
    step = 256
    while pos < size:
        blk = os.pread(fd, step, pos)
        if not blk:
            break
        t = blk.translate(TABLE)
        j = t.find(b' ')
        if j >= 0:
            out.append(t[:j])
            break
        out.append(t)
        pos += len(blk)
        if step < (1 << 22):
            step <<= 1
    return b''.join(out)


def count_chunk(fd, s, e, size, d):
    """Count words whose first byte lies in [s, e). Returns number of words."""
    raw = os.pread(fd, e - s, s)
    if not raw:
        return 0
    t = raw.translate(TABLE)
    del raw
    words = t.split()
    if not words:
        return 0
    if s > 0 and t[0] != SPACE and os.pread(fd, 1, s - 1).translate(TABLE) != b' ':
        # first word started in an earlier chunk
        if len(words) == 1:
            return 0
        del words[0]
    if t[-1] != SPACE and e < size:
        ext = extend_word(fd, e, size)
        if ext:
            words[-1] = words[-1] + ext
    _count_elements(d, words)
    return len(words)


def top_items(d):
    """Items that could be in the global top-N: all with count >= N-th largest."""
    if len(d) <= TOPN:
        return list(d.items())
    thr = heapq.nlargest(TOPN, d.values())[-1]
    return [kv for kv in d.items() if kv[1] >= thr]


def chunk_bounds(size, nworkers, maxchunks=1 << 30):
    if size == 0:
        return []
    target = 4 << 20
    if size < target * nworkers * 4:
        target = max(1 << 16, size // (nworkers * 4) + 1)
    if size // target + 1 > maxchunks:
        target = size // maxchunks + 1
    bounds = []
    s = 0
    while s < size:
        e = min(size, s + target)
        bounds.append((s, e))
        s = e
    return bounds


def emit(total, unique, items):
    items.sort(key=lambda kv: (-kv[1], kv[0]))
    out = ['total %d\nunique %d\n' % (total, unique)]
    for w, c in items[:TOPN]:
        out.append('%d %s\n' % (c, w.decode('latin-1')))
    sys.stdout.write(''.join(out))
    sys.stdout.flush()


def single(path):
    fd = os.open(path, os.O_RDONLY)
    size = os.fstat(fd).st_size
    d = {}
    total = 0
    for s, e in chunk_bounds(size, 1):
        total += count_chunk(fd, s, e, size, d)
    emit(total, len(d), top_items(d))


def cleanup(tmp):
    try:
        for name in os.listdir(tmp):
            try:
                os.unlink(os.path.join(tmp, name))
            except OSError:
                pass
        os.rmdir(tmp)
    except OSError:
        pass


def parallel(path, P):
    fd = os.open(path, os.O_RDONLY)
    size = os.fstat(fd).st_size

    # Work queue: chunk indices as 4-byte tokens in a pipe, written up front.
    tok_r, tok_w = os.pipe()
    cap = 65536
    try:
        import fcntl
        fcntl.fcntl(tok_w, fcntl.F_SETPIPE_SZ, 1 << 20)
        cap = fcntl.fcntl(tok_w, fcntl.F_GETPIPE_SZ)
    except Exception:
        pass
    bounds = chunk_bounds(size, P, cap // 4 - 16)
    buf = b''.join(k.to_bytes(4, 'little') for k in range(len(bounds)))
    mv = memoryview(buf)
    while mv:
        n = os.write(tok_w, mv)
        mv = mv[n:]
    os.close(tok_w)

    done_r, done_w = os.pipe()
    go_r, go_w = os.pipe()

    base = '/dev/shm' if os.path.isdir('/dev/shm') and os.access('/dev/shm', os.W_OK) else '/tmp'
    k = 0
    while True:
        tmp = os.path.join(base, 'wf-%d-%d' % (os.getpid(), k))
        try:
            os.mkdir(tmp)
            break
        except FileExistsError:
            k += 1
        except OSError:
            if base == '/tmp':
                raise
            base = '/tmp'

    def child(i):
        # Phase 1: count chunks pulled from the queue.
        d = {}
        total = 0
        read = os.read
        while True:
            b = read(tok_r, 4)
            if len(b) < 4:
                break
            s, e = bounds[int.from_bytes(b, 'little')]
            total += count_chunk(fd, s, e, size, d)
        # Shuffle: split by hash into P partitions, one file per worker.
        parts = [{} for _ in range(P)]
        sets = [p.__setitem__ for p in parts]
        for w, c in d.items():
            sets[hash(w) % P](w, c)
        del d
        offs = []
        with open(os.path.join(tmp, 'p%d' % i), 'wb') as f:
            pos = 0
            for p in parts:
                b = marshal.dumps(p)
                f.write(b)
                offs.append((pos, len(b)))
                pos += len(b)
        del parts
        with open(os.path.join(tmp, 'm%d' % i), 'wb') as f:
            marshal.dump((total, offs), f)
        os.write(done_w, b'o')
        # Barrier: wait for the parent to release phase 2.
        if os.read(go_r, 1) != b'g':
            os._exit(1)
        with open(os.path.join(tmp, 'meta'), 'rb') as f:
            meta = marshal.load(f)
        # Phase 2: merge partition i from every worker.
        acc = None
        for j in range(P):
            off, ln = meta[j][i]
            with open(os.path.join(tmp, 'p%d' % j), 'rb') as f:
                f.seek(off)
                sub = marshal.loads(f.read(ln))
            if acc is None:
                acc = sub
            elif len(sub) > len(acc):
                get = sub.get
                for w, c in acc.items():
                    sub[w] = get(w, 0) + c
                acc = sub
            else:
                get = acc.get
                for w, c in sub.items():
                    acc[w] = get(w, 0) + c
        with open(os.path.join(tmp, 'r%d' % i), 'wb') as f:
            marshal.dump((len(acc), top_items(acc)), f)

    pids = []
    for i in range(P):
        pid = os.fork()
        if pid == 0:
            code = 0
            try:
                child(i)
            except BaseException:
                import traceback
                traceback.print_exc()
                code = 1
                try:
                    os.write(done_w, b'E')
                except Exception:
                    pass
            finally:
                os._exit(code)
        pids.append(pid)
    os.close(done_w)
    os.close(tok_r)

    def fail():
        import signal
        for pid in pids:
            try:
                os.kill(pid, signal.SIGKILL)
            except Exception:
                pass
        for pid in pids:
            try:
                os.waitpid(pid, 0)
            except Exception:
                pass
        cleanup(tmp)
        sys.stderr.write('worker failed\n')
        sys.exit(1)

    got = 0
    while got < P:
        b = os.read(done_r, P - got)
        if not b or b'E' in b:
            fail()
        got += len(b)

    grand_total = 0
    meta = []
    for i in range(P):
        with open(os.path.join(tmp, 'm%d' % i), 'rb') as f:
            total, offs = marshal.load(f)
        grand_total += total
        meta.append(offs)
    with open(os.path.join(tmp, 'meta.tmp'), 'wb') as f:
        marshal.dump(meta, f)
    os.rename(os.path.join(tmp, 'meta.tmp'), os.path.join(tmp, 'meta'))
    os.write(go_w, b'g' * P)

    ok = True
    for pid in pids:
        _, status = os.waitpid(pid, 0)
        if status != 0:
            ok = False
    if not ok:
        fail()

    unique = 0
    items = []
    for p in range(P):
        with open(os.path.join(tmp, 'r%d' % p), 'rb') as f:
            u, it = marshal.load(f)
        unique += u
        items.extend(it)
    emit(grand_total, unique, items)
    cleanup(tmp)


def main():
    import gc
    gc.disable()
    path = sys.argv[1]
    threads = int(sys.argv[2]) if len(sys.argv) > 2 else 1
    if threads <= 1:
        single(path)
    else:
        parallel(path, threads)


if __name__ == '__main__':
    main()

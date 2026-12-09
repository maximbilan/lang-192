import java.io.*;
import java.lang.invoke.*;
import java.nio.*;
import java.nio.channels.*;
import java.nio.file.*;
import java.util.*;
import java.util.concurrent.*;
import java.util.concurrent.atomic.*;

public class WordFreq {
    static final VarHandle LH = MethodHandles.byteArrayViewVarHandle(long[].class, ByteOrder.LITTLE_ENDIAN);
    static final long[] MASK = new long[9];
    static final long[] MASK0 = new long[17];
    static final long[] MASK1 = new long[17];
    static {
        for (int k = 0; k < 8; k++) MASK[k] = (1L << (8 * k)) - 1;
        MASK[8] = -1L;
        for (int l = 0; l <= 16; l++) {
            MASK0[l] = MASK[Math.min(l, 8)];
            MASK1[l] = MASK[Math.max(0, l - 8)];
        }
    }
    static final long LC = 0x2020202020202020L;
    static final long H = 0x8080808080808080L;
    static final long C1 = 0x9E3779B97F4A7C15L;
    static final long C2 = 0xD6E8FEB86659FD93L;
    static final int PBITS = 12;
    static final int NP = 1 << PBITS;
    static final int K = 1000;
    static final int BLK = 1 << Integer.getInteger("blk", 17);
    static final boolean TIMING = Boolean.getBoolean("timing");
    static final long T0 = System.nanoTime();
    static volatile long tPhase1;
    static final int PAD = 128;
    static final int CHUNK = 1 << 26;
    static final boolean NOHASH = Boolean.getBoolean("nohash");
    static final boolean NOSCAN = Boolean.getBoolean("noscan");
    static final int PF = Integer.getInteger("pf", 12);

    static FileChannel ch;
    static long fsize;
    static long seg;
    static Worker[] workers;
    static final AtomicLong nextSeg = new AtomicLong();
    static final AtomicInteger nextPart = new AtomicInteger();
    static CyclicBarrier barrier;
    static int initLog;

    static boolean letter(int b) {
        return (char) ((b | 0x20) - 'a') < 26;
    }

    static long mix(long h) {
        h = (h ^ (h >>> 31)) * C2;
        return h ^ (h >>> 29);
    }

    public static void main(String[] args) throws Exception {
        Path path = Path.of(args[0]);
        int T = Integer.parseInt(args[1]);
        if (T < 1) T = 1;
        ch = FileChannel.open(path, StandardOpenOption.READ);
        fsize = ch.size();
        long s = fsize / (T * 32L);
        if (s < (1 << 20)) s = 1 << 20;
        if (s > (16L << 20)) s = 16L << 20;
        seg = s;
        long per = fsize / T / 128;
        int lg = 16;
        while (lg < 21 && (1L << lg) < per) lg++;
        initLog = Integer.getInteger("lg", lg);
        barrier = new CyclicBarrier(T);
        workers = new Worker[T];
        for (int i = 0; i < T; i++) workers[i] = new Worker(i);
        for (int i = 0; i < T; i++) workers[i].start();
        for (int i = 0; i < T; i++) workers[i].join();
        long tMerge = System.nanoTime();
        for (int i = 0; i < T; i++) if (workers[i].err != null) throw new RuntimeException(workers[i].err);

        long total = 0, unique = 0;
        ArrayList<Cand> all = new ArrayList<>();
        for (Worker w : workers) {
            total += w.total;
            unique += w.unique;
            for (int i = 0; i < w.hn; i++) all.add(new Cand(w.hc[i], w.hw[i]));
        }
        all.sort((x, y) -> {
            if (x.c != y.c) return x.c > y.c ? -1 : 1;
            return Arrays.compareUnsigned(x.w, y.w);
        });
        ByteArrayOutputStream bos = new ByteArrayOutputStream(1 << 16);
        bos.write(("total " + total + "\nunique " + unique + "\n").getBytes());
        int n = Math.min(K, all.size());
        for (int i = 0; i < n; i++) {
            Cand c = all.get(i);
            bos.write(Long.toString(c.c).getBytes());
            bos.write(' ');
            bos.write(c.w);
            bos.write('\n');
        }
        System.out.write(bos.toByteArray());
        System.out.flush();
        if (TIMING) {
            long tEnd = System.nanoTime();
            System.err.printf("jvm->main %.3f  count %.3f  merge %.3f  output %.3f  (vmstart->main %d ms)%n",
                    0.0, (tPhase1 - T0) / 1e9, (tMerge - tPhase1) / 1e9, (tEnd - tMerge) / 1e9,
                    System.currentTimeMillis() - java.lang.management.ManagementFactory.getRuntimeMXBean().getStartTime());
        }
        System.exit(0);
    }

    record Cand(long c, byte[] w) {}

    static final class Worker extends Thread {
        final int id;
        byte[] buf = new byte[BLK + PAD];
        final ByteBuffer one = ByteBuffer.allocate(1);
        long[] tab;
        int mask, shift, size, logCap;
        final ArrayList<byte[]> chunks = new ArrayList<>();
        byte[] cur;
        int curOff, curIdx;
        long total;
        long unique;
        Throwable err;
        // merge
        long[] mt;
        int mmask, mshift, msize, mlog;
        int[] occ;
        // heap
        final long[] hc = new long[K];
        final byte[][] hw = new byte[K][];
        int hn;

        Worker(int id) {
            this.id = id;
        }

        public void run() {
            try {
                logCap = initLog;
                tab = new long[4 << logCap];
                mask = (1 << logCap) - 1;
                shift = 64 - logCap;
                while (true) {
                    long s = nextSeg.getAndAdd(seg);
                    if (s >= fsize) break;
                    long e = Math.min(s + seg, fsize);
                    processSegment(s, e);
                }
                if (barrier.await() == 0) tPhase1 = System.nanoTime();
                mlog = 16;
                mt = new long[4 << mlog];
                mmask = (1 << mlog) - 1;
                mshift = 64 - mlog;
                occ = new int[1 << mlog];
                while (true) {
                    int p = nextPart.getAndIncrement();
                    if (p >= NP) break;
                    mergePartition(p);
                }
            } catch (Throwable t) {
                err = t;
                try { barrier.reset(); } catch (Throwable ignored) {}
            }
        }

        int byteAt(long pos) throws IOException {
            one.clear();
            while (one.hasRemaining()) {
                if (ch.read(one, pos) < 0) return 0;
            }
            return one.get(0);
        }

        void readFully(long pos, int len) throws IOException {
            ByteBuffer bb = ByteBuffer.wrap(buf, 0, len);
            while (bb.hasRemaining()) {
                int r = ch.read(bb, pos + bb.position());
                if (r < 0) throw new EOFException();
            }
        }

        long skipLetters(long pos) throws IOException {
            while (pos < fsize) {
                int len = (int) Math.min(65536, fsize - pos);
                readFully(pos, len);
                for (int i = 0; i < len; i++) {
                    if (!letter(buf[i])) return pos + i;
                }
                pos += len;
            }
            return fsize;
        }

        void processSegment(long s, long e) throws IOException {
            long start = s, end = e;
            if (s > 0 && letter(byteAt(s - 1))) start = skipLetters(s);
            if (e < fsize && letter(byteAt(e - 1))) end = skipLetters(e);
            long pos = start;
            while (pos < end) {
                int cap = buf.length - PAD;
                int want = (int) Math.min(cap, end - pos);
                readFully(pos, want);
                int n = want;
                if (pos + want < end) {
                    int k = want - 1;
                    while (k >= 0 && letter(buf[k])) k--;
                    if (k < 0) {
                        buf = new byte[cap * 2 + PAD];
                        continue;
                    }
                    n = k + 1;
                }
                Arrays.fill(buf, n, n + 64, (byte) 0);
                if (!NOSCAN) process(buf, n);
                pos += n;
            }
        }

        static long letterMask(long x) {
            long y = x | LC;
            long t = y & 0x7F7F7F7F7F7F7F7FL;
            long ge = t + 0x1F1F1F1F1F1F1F1FL;
            long gt = t + 0x0505050505050505L;
            return ge & ~gt & ~y & H;
        }

        int[] starts = new int[BLK / 2 + 64];
        int[] ends = new int[BLK / 2 + 64];

        static long gather(long L) {
            return ((L >>> 7) * 0x0102040810204080L) >>> 56;
        }

        // b[n .. n+64) must be zero; words must be complete within [0, n)
        void process(byte[] b, int n) {
            if (starts.length < n / 2 + 64) {
                starts = new int[n / 2 + 64];
                ends = new int[n / 2 + 64];
            }
            int[] S = starts, E = ends;
            int ns = 0, ne = 0;
            long prev = 0;
            int base = 0;
            for (; base < n; base += 64) {
                long m = gather(letterMask((long) LH.get(b, base)))
                        | gather(letterMask((long) LH.get(b, base + 8))) << 8
                        | gather(letterMask((long) LH.get(b, base + 16))) << 16
                        | gather(letterMask((long) LH.get(b, base + 24))) << 24
                        | gather(letterMask((long) LH.get(b, base + 32))) << 32
                        | gather(letterMask((long) LH.get(b, base + 40))) << 40
                        | gather(letterMask((long) LH.get(b, base + 48))) << 48
                        | gather(letterMask((long) LH.get(b, base + 56))) << 56;
                long sh = (m << 1) | prev;
                long st = m & ~sh;
                long en = ~m & sh;
                prev = m >>> 63;
                while (st != 0) {
                    S[ns++] = base + Long.numberOfTrailingZeros(st);
                    st &= st - 1;
                }
                while (en != 0) {
                    E[ne++] = base + Long.numberOfTrailingZeros(en);
                    en &= en - 1;
                }
            }
            if (prev != 0) E[ne++] = base;
            total += ns;
            if (NOHASH) return;
            final long[] M0 = MASK0, M1 = MASK1;
            if (A0.length < ns) {
                A0 = new long[S.length];
                A1 = new long[S.length];
                AH = new long[S.length];
            }
            final long[] a0 = A0, a1 = A1, ah = AH;
            int nw = 0;
            for (int k = 0; k < ns; k++) {
                int s = S[k];
                int len = E[k] - s;
                if (len <= 16) {
                    long w0 = ((long) LH.get(b, s) | LC) & M0[len];
                    long w1 = ((long) LH.get(b, s + 8) | LC) & M1[len];
                    a0[nw] = w0;
                    a1[nw] = w1;
                    ah[nw] = mix(w0 * C1 + w1);
                    nw++;
                } else {
                    addLong(b, s, len);
                }
            }
            for (int k = 0; k < nw; k++) addShortH(a0[k], a1[k], ah[k]);
        }

        long[] A0 = new long[0], A1 = new long[0], AH = new long[0];
        long sink;

        void addShortH(long w0, long w1, long h) {
            int idx = (int) (h >>> shift);
            long[] t = tab;
            while (true) {
                int bb = idx << 2;
                long c = t[bb + 2];
                if (c == 0) {
                    t[bb] = w0;
                    t[bb + 1] = w1;
                    t[bb + 2] = 1;
                    t[bb + 3] = h;
                    if (++size > (mask >>> 1)) grow();
                    return;
                }
                if (t[bb] == w0 && t[bb + 1] == w1) {
                    t[bb + 2] = c + 1;
                    return;
                }
                idx = (idx + 1) & mask;
            }
        }

        static long hashLong(byte[] b, int st, int len) {
            long h = len;
            int i = 0;
            for (; i + 8 <= len; i += 8) {
                long w = (long) LH.get(b, st + i) | LC;
                h = (h + w) * C1;
                h ^= h >>> 32;
            }
            if (i < len) {
                long w = ((long) LH.get(b, st + i) | LC) & MASK[len - i];
                h = (h + w) * C1;
                h ^= h >>> 32;
            }
            return mix(h * C1);
        }

        void addLong(byte[] b, int st, int len) {
            long h = hashLong(b, st, len);
            int idx = (int) (h >>> shift);
            long[] t = tab;
            while (true) {
                int bb = idx << 2;
                long c = t[bb + 2];
                if (c == 0) {
                    long ptr = store(b, st, len);
                    t[bb] = ptr << 8;
                    t[bb + 1] = len;
                    t[bb + 2] = 1;
                    t[bb + 3] = h;
                    if (++size > (mask >>> 1)) grow();
                    return;
                }
                if (t[bb + 3] == h && (t[bb] & 0xff) == 0 && t[bb + 1] == len && eqRaw(t[bb] >>> 8, b, st, len)) {
                    t[bb + 2] = c + 1;
                    return;
                }
                idx = (idx + 1) & mask;
            }
        }

        boolean eqRaw(long ptr, byte[] b, int st, int len) {
            byte[] a = workers[(int) (ptr >>> 48)].chunks.get((int) (ptr >>> 32) & 0xFFFF);
            int off = (int) ptr;
            for (int i = 0; i < len; i++) {
                if (a[off + i] != (byte) (b[st + i] | 0x20)) return false;
            }
            return true;
        }

        long store(byte[] b, int st, int len) {
            byte[] dst;
            int off, ci;
            if (len > CHUNK / 4) {
                dst = new byte[len];
                chunks.add(dst);
                ci = chunks.size() - 1;
                off = 0;
            } else {
                if (cur == null || curOff + len > cur.length) {
                    cur = new byte[CHUNK];
                    chunks.add(cur);
                    curIdx = chunks.size() - 1;
                    curOff = 0;
                }
                ci = curIdx;
                dst = cur;
                off = curOff;
                curOff += len;
            }
            for (int i = 0; i < len; i++) dst[off + i] = (byte) (b[st + i] | 0x20);
            return ((long) id << 48) | ((long) ci << 32) | (off & 0xFFFFFFFFL);
        }

        void grow() {
            int nl = logCap + 1;
            if (nl > 28) throw new RuntimeException("table too big");
            long[] nt = new long[4 << nl];
            int nmask = (1 << nl) - 1;
            int nshift = 64 - nl;
            long[] t = tab;
            for (int bb = 0; bb < t.length; bb += 4) {
                if (t[bb + 2] != 0) {
                    int idx = (int) (t[bb + 3] >>> nshift);
                    while (nt[(idx << 2) + 2] != 0) idx = (idx + 1) & nmask;
                    int d = idx << 2;
                    nt[d] = t[bb];
                    nt[d + 1] = t[bb + 1];
                    nt[d + 2] = t[bb + 2];
                    nt[d + 3] = t[bb + 3];
                }
            }
            tab = nt;
            logCap = nl;
            mask = nmask;
            shift = nshift;
        }

        // ---------------- merge phase ----------------
        void mergePartition(int p) {
            for (Worker w : workers) {
                long[] t = w.tab;
                int L = w.logCap;
                int m = w.mask;
                int lo = p << (L - PBITS);
                int hi = (p + 1) << (L - PBITS);
                for (int s = lo; ; s++) {
                    int bb = (s & m) << 2;
                    long c = t[bb + 2];
                    if (c == 0) {
                        if (s >= hi) break;
                        continue;
                    }
                    long h = t[bb + 3];
                    if ((int) (h >>> (64 - PBITS)) == p) mInsert(t[bb], t[bb + 1], c, h);
                }
            }
            unique += msize;
            long[] t = mt;
            for (int i = 0; i < msize; i++) {
                int bb = occ[i] << 2;
                consider(t[bb + 2], t[bb], t[bb + 1]);
                t[bb] = 0;
                t[bb + 1] = 0;
                t[bb + 2] = 0;
                t[bb + 3] = 0;
            }
            msize = 0;
        }

        void mInsert(long k0, long k1, long c, long h) {
            int idx = (int) ((h << PBITS) >>> mshift);
            long[] t = mt;
            boolean shortW = (k0 & 0xff) != 0;
            while (true) {
                int bb = idx << 2;
                long cc = t[bb + 2];
                if (cc == 0) {
                    t[bb] = k0;
                    t[bb + 1] = k1;
                    t[bb + 2] = c;
                    t[bb + 3] = h;
                    occ[msize++] = idx;
                    if (msize > (mmask >>> 1)) mGrow();
                    return;
                }
                if (shortW) {
                    if (t[bb] == k0 && t[bb + 1] == k1) {
                        t[bb + 2] = cc + c;
                        return;
                    }
                } else if (t[bb + 3] == h && (t[bb] & 0xff) == 0 && t[bb + 1] == k1 && eqArena(t[bb] >>> 8, k0 >>> 8, (int) k1)) {
                    t[bb + 2] = cc + c;
                    return;
                }
                idx = (idx + 1) & mmask;
            }
        }

        static boolean eqArena(long p1, long p2, int len) {
            if (p1 == p2) return true;
            byte[] a = workers[(int) (p1 >>> 48)].chunks.get((int) (p1 >>> 32) & 0xFFFF);
            byte[] b = workers[(int) (p2 >>> 48)].chunks.get((int) (p2 >>> 32) & 0xFFFF);
            int oa = (int) p1, ob = (int) p2;
            return Arrays.equals(a, oa, oa + len, b, ob, ob + len);
        }

        void mGrow() {
            int nl = mlog + 1;
            long[] nt = new long[4 << nl];
            int nmask = (1 << nl) - 1;
            int nshift = 64 - nl;
            int[] nocc = new int[1 << nl];
            long[] t = mt;
            for (int i = 0; i < msize; i++) {
                int bb = occ[i] << 2;
                int idx = (int) ((t[bb + 3] << PBITS) >>> nshift);
                while (nt[(idx << 2) + 2] != 0) idx = (idx + 1) & nmask;
                int d = idx << 2;
                nt[d] = t[bb];
                nt[d + 1] = t[bb + 1];
                nt[d + 2] = t[bb + 2];
                nt[d + 3] = t[bb + 3];
                nocc[i] = idx;
            }
            mt = nt;
            occ = nocc;
            mlog = nl;
            mmask = nmask;
            mshift = nshift;
        }

        static byte[] materialize(long k0, long k1) {
            if ((k0 & 0xff) == 0) {
                long p = k0 >>> 8;
                byte[] a = workers[(int) (p >>> 48)].chunks.get((int) (p >>> 32) & 0xFFFF);
                int o = (int) p;
                return Arrays.copyOfRange(a, o, o + (int) k1);
            }
            int n0 = (64 - Long.numberOfLeadingZeros(k0) + 7) >>> 3;
            int n1 = k1 == 0 ? 0 : (64 - Long.numberOfLeadingZeros(k1) + 7) >>> 3;
            if (n1 > 0) n0 = 8;
            byte[] r = new byte[n0 + n1];
            for (int i = 0; i < n0; i++) r[i] = (byte) (k0 >>> (8 * i));
            for (int i = 0; i < n1; i++) r[8 + i] = (byte) (k1 >>> (8 * i));
            return r;
        }

        boolean worse(int i, int j) {
            if (hc[i] != hc[j]) return hc[i] < hc[j];
            return Arrays.compareUnsigned(hw[i], hw[j]) > 0;
        }

        void swap(int i, int j) {
            long c = hc[i]; hc[i] = hc[j]; hc[j] = c;
            byte[] w = hw[i]; hw[i] = hw[j]; hw[j] = w;
        }

        void consider(long c, long k0, long k1) {
            if (hn < K) {
                int i = hn++;
                hc[i] = c;
                hw[i] = materialize(k0, k1);
                while (i > 0) {
                    int par = (i - 1) >>> 1;
                    if (worse(i, par)) { swap(i, par); i = par; } else break;
                }
                return;
            }
            if (c < hc[0]) return;
            byte[] w = materialize(k0, k1);
            if (c == hc[0] && Arrays.compareUnsigned(w, hw[0]) >= 0) return;
            hc[0] = c;
            hw[0] = w;
            int i = 0;
            while (true) {
                int l = 2 * i + 1, r = l + 1, m = i;
                if (l < hn && worse(l, m)) m = l;
                if (r < hn && worse(r, m)) m = r;
                if (m == i) break;
                swap(i, m);
                i = m;
            }
        }
    }
}

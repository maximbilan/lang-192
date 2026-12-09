const std = @import("std");
const linux = std.os.linux;

const K = 1000;
const PBITS = 14;
const NPART = 1 << PBITS;
const LONG_FLAG: u64 = 1 << 63;
const LC: u64 = 0x2020202020202020;
const C1: u64 = 0x243f6a8885a308d3;
const C2: u64 = 0x13198a2e03707344;
const C3: u64 = 0xa4093822299f31d0;

const Entry = extern struct {
    k0: u64,
    k1: u64,
    hh: u32,
    len: u32,
    count: u64,
};

fn die(msg: []const u8) noreturn {
    _ = linux.write(2, msg.ptr, msg.len);
    linux.exit_group(1);
}

fn isErr(r: usize) bool {
    return r > std.math.maxInt(usize) - 4096;
}

fn sysAlloc(n: usize) [*]u8 {
    const r = linux.mmap(null, n, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
    if (isErr(r)) die("mmap failed\n");
    const p: [*]u8 = @ptrFromInt(r);
    if (n >= (4 << 20)) _ = linux.madvise(p, n, linux.MADV.HUGEPAGE);
    return p;
}

fn sysFree(p: [*]u8, n: usize) void {
    _ = linux.munmap(p, n);
}

inline fn load64(p: [*]const u8) u64 {
    return @as(*align(1) const u64, @ptrCast(p)).*;
}

inline fn fold(a: u64, b: u64) u64 {
    const m: u128 = @as(u128, a) * @as(u128, b);
    return @as(u64, @truncate(m)) ^ @as(u64, @truncate(m >> 64));
}

inline fn isLetter(c: u8) bool {
    return (c | 0x20) -% 'a' < 26;
}

const Arena = struct {
    cur: [*]u8 = undefined,
    left: usize = 0,
    fn alloc(self: *Arena, n: usize) [*]u8 {
        if (n > self.left) {
            const sz = @max(n, 1 << 20);
            self.cur = sysAlloc(sz);
            self.left = sz;
        }
        const p = self.cur;
        self.cur += n;
        self.left -= n;
        return p;
    }
};

// compare stored lowercase word a with raw (maybe mixed case) word b
fn eqFold(a: [*]const u8, b: [*]const u8, len: usize) bool {
    var i: usize = 0;
    while (i + 8 <= len) : (i += 8) {
        if (load64(a + i) != (load64(b + i) | LC)) return false;
    }
    while (i < len) : (i += 1) {
        if (a[i] != (b[i] | 0x20)) return false;
    }
    return true;
}

fn hashLong(p: [*]const u8, len: usize) u64 {
    var h: u64 = C3 ^ len;
    var i: usize = 0;
    while (i + 16 <= len) : (i += 16) {
        h = fold(h ^ (load64(p + i) | LC) ^ C1, (load64(p + i + 8) | LC) ^ C2);
    }
    var t0: u64 = 0;
    var t1: u64 = 0;
    var j: usize = 0;
    while (i + j < len) : (j += 1) {
        const c: u64 = p[i + j] | 0x20;
        if (j < 8) t0 |= c << @intCast(j * 8) else t1 |= c << @intCast((j - 8) * 8);
    }
    h = fold(h ^ t0 ^ C1, t1 ^ C2);
    return h;
}

const Table = struct {
    entries: [*]Entry,
    bits: u6,
    sh: u5,
    size: usize,
    limit: usize,
    arena: Arena,

    fn init(self: *Table, bits: u6) void {
        self.bits = bits;
        self.sh = @intCast(32 - @as(u32, bits));
        self.entries = @ptrCast(@alignCast(sysAlloc(@as(usize, @sizeOf(Entry)) << bits)));
        self.size = 0;
        self.limit = (@as(usize, 1) << bits) / 2;
        self.arena = .{};
    }

    fn grow(self: *Table) void {
        const old = self.entries;
        const oldcap = @as(usize, 1) << self.bits;
        const nb: u6 = self.bits + 1;
        self.bits = nb;
        self.sh = @intCast(32 - @as(u32, nb));
        self.entries = @ptrCast(@alignCast(sysAlloc(@as(usize, @sizeOf(Entry)) << nb)));
        self.limit = (@as(usize, 1) << nb) / 2;
        const mask = (@as(usize, 1) << nb) - 1;
        var i: usize = 0;
        while (i < oldcap) : (i += 1) {
            const e = &old[i];
            if (e.len == 0) continue;
            var j: usize = e.hh >> self.sh;
            while (self.entries[j].len != 0) j = (j + 1) & mask;
            self.entries[j] = e.*;
        }
        sysFree(@ptrCast(old), oldcap * @sizeOf(Entry));
    }

    inline fn addShort(self: *Table, hh: u32, k0: u64, k1: u64, len: u32, cnt: u64) void {
        const mask = (@as(usize, 1) << self.bits) - 1;
        var i: usize = hh >> self.sh;
        while (true) : (i = (i + 1) & mask) {
            const e = &self.entries[i];
            if (e.k0 == k0 and e.k1 == k1) {
                e.count += cnt;
                return;
            }
            if (e.len == 0) {
                e.* = .{ .k0 = k0, .k1 = k1, .hh = hh, .len = len, .count = cnt };
                self.size += 1;
                if (self.size > self.limit) self.grow();
                return;
            }
        }
    }

    // raw word (from input, mixed case) or lowered word; k1v != 0 means already-stored pointer
    fn addLong(self: *Table, hh: u32, k0: u64, word: [*]const u8, len: u32, cnt: u64, k1v: u64) void {
        const mask = (@as(usize, 1) << self.bits) - 1;
        var i: usize = hh >> self.sh;
        while (true) : (i = (i + 1) & mask) {
            const e = &self.entries[i];
            if (e.len == 0) {
                var k1 = k1v;
                if (k1 == 0) {
                    const p = self.arena.alloc(len);
                    var j: usize = 0;
                    while (j < len) : (j += 1) p[j] = word[j] | 0x20;
                    k1 = LONG_FLAG | @intFromPtr(p);
                }
                e.* = .{ .k0 = k0, .k1 = k1, .hh = hh, .len = len, .count = cnt };
                self.size += 1;
                if (self.size > self.limit) self.grow();
                return;
            }
            if (e.hh == hh and e.len == len and e.k0 == k0 and (e.k1 & LONG_FLAG) != 0) {
                const sp: [*]const u8 = @ptrFromInt(e.k1 & ~LONG_FLAG);
                if (eqFold(sp, word, len)) {
                    e.count += cnt;
                    return;
                }
            }
        }
    }

    fn addEntry(self: *Table, e: *const Entry) void {
        if (e.k1 & LONG_FLAG == 0) {
            self.addShort(e.hh, e.k0, e.k1, e.len, e.count);
        } else {
            self.addLong(e.hh, e.k0, @ptrFromInt(e.k1 & ~LONG_FLAG), e.len, e.count, e.k1);
        }
    }
};

inline fn emit(t: *Table, bat: *Batch, data: [*]const u8, ws: usize, L: usize, safe_end: usize) void {
    const p = data + ws;
    if (L <= 16) {
        var k0: u64 = undefined;
        var k1: u64 = undefined;
        if (ws + 16 <= safe_end) {
            const l8: usize = @min(L, 8);
            const m0 = ~@as(u64, 0) >> @intCast(64 - l8 * 8);
            const l1: usize = L - l8;
            const m1: u64 = if (l1 == 0) 0 else (~@as(u64, 0) >> @intCast(64 - l1 * 8));
            k0 = (load64(p) | LC) & m0;
            k1 = (load64(p + 8) | LC) & m1;
        } else {
            k0 = 0;
            k1 = 0;
            var j: usize = 0;
            while (j < L) : (j += 1) {
                const c: u64 = p[j] | 0x20;
                if (j < 8) k0 |= c << @intCast(j * 8) else k1 |= c << @intCast((j - 8) * 8);
            }
        }
        const h = fold(k0 ^ C1, k1 ^ C2);
        pushB(t, bat, data, .{ .k0 = k0, .k1 = k1, .hh = @truncate(h >> 32), .len = @intCast(L), .ws = ws });
    } else {
        const h = hashLong(p, L);
        const k0 = load64(p) | LC;
        pushB(t, bat, data, .{ .k0 = k0, .k1 = 0, .hh = @truncate(h >> 32), .len = @intCast(L), .ws = ws });
    }
}

const BATCH = 64;
const Pend = struct { k0: u64, k1: u64, hh: u32, len: u32, ws: usize };
const Batch = struct {
    items: [BATCH]Pend = undefined,
    n: usize = 0,
};

inline fn insertP(t: *Table, data: [*]const u8, it: *const Pend) void {
    if (it.len <= 16) {
        t.addShort(it.hh, it.k0, it.k1, it.len, 1);
    } else {
        t.addLong(it.hh, it.k0, data + it.ws, it.len, 1, 0);
    }
}

inline fn pushB(t: *Table, bat: *Batch, data: [*]const u8, it: Pend) void {
    @prefetch(&t.entries[it.hh >> t.sh], .{ .rw = .write, .locality = 3, .cache = .data });
    const slot = &bat.items[bat.n & (BATCH - 1)];
    if (bat.n >= BATCH) insertP(t, data, slot);
    slot.* = it;
    bat.n += 1;
}

fn flushB(t: *Table, bat: *Batch, data: [*]const u8) void {
    var i: usize = if (bat.n > BATCH) bat.n - BATCH else 0;
    while (i < bat.n) : (i += 1) insertP(t, data, &bat.items[i & (BATCH - 1)]);
    bat.n = 0;
}
const V16 = @Vector(16, u8);

inline fn paddq(a: V16, b: V16) V16 {
    const ev = @shuffle(u8, a, b, @Vector(16, i32){ 0, 2, 4, 6, 8, 10, 12, 14, -1, -3, -5, -7, -9, -11, -13, -15 });
    const od = @shuffle(u8, a, b, @Vector(16, i32){ 1, 3, 5, 7, 9, 11, 13, 15, -2, -4, -6, -8, -10, -12, -14, -16 });
    return ev +% od;
}

inline fn letterMask(p: [*]const u8) u64 {
    const bm: V16 = .{ 1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128 };
    var t: [4]V16 = undefined;
    inline for (0..4) |i| {
        const v: V16 = p[i * 16 ..][0..16].*;
        const lo = v | @as(V16, @splat(0x20));
        const d = lo -% @as(V16, @splat('a'));
        const isl = d < @as(V16, @splat(26));
        t[i] = @select(u8, isl, bm, @as(V16, @splat(0)));
    }
    const s0 = paddq(t[0], t[1]);
    const s1 = paddq(t[2], t[3]);
    const s2 = paddq(s0, s1);
    const s3 = paddq(s2, s2);
    return @as(@Vector(2, u64), @bitCast(s3))[0];
}

fn scanInner(t: *Table, bat: *Batch, data: [*]const u8, n: usize, safe_end: usize, s: usize, e: usize) void {
    var pos = s;
    if (s > 0 and isLetter(data[s - 1])) {
        while (pos < n and isLetter(data[pos])) pos += 1;
    }
    if (pos >= e) return;
    var b = pos & ~@as(usize, 63);
    var m = letterMask(data + b) & (~@as(u64, 0) << @intCast(pos - b));
    var wstart: usize = 0;
    var open = false;
    outer: while (true) {
        if (open) {
            const nl0 = ~m;
            if (nl0 == 0) {
                b += 64;
                if (b >= n) {
                    emit(t, bat, data, wstart, n - wstart, safe_end);
                    return;
                }
                m = letterMask(data + b);
                continue :outer;
            }
            const en0: u6 = @intCast(@ctz(nl0));
            emit(t, bat, data, wstart, b + en0 - wstart, safe_end);
            open = false;
            m &= ~@as(u64, 0) << en0;
        }
        while (m != 0) {
            const st: u6 = @intCast(@ctz(m));
            const ws = b + st;
            if (ws >= e) return;
            const nl = ~m & (~@as(u64, 0) << st);
            if (nl == 0) {
                open = true;
                wstart = ws;
                break;
            }
            const en: u6 = @intCast(@ctz(nl));
            emit(t, bat, data, ws, @as(usize, en) - st, safe_end);
            m &= ~@as(u64, 0) << en;
        }
        b += 64;
        if (b >= n) {
            if (open) emit(t, bat, data, wstart, n - wstart, safe_end);
            return;
        }
        if (!open and b >= e) return;
        m = letterMask(data + b);
    }
}

const Cand = struct {
    count: u64,
    k0: u64,
    k1: u64,
    len: usize,
    ptr: [*]const u8,
};

inline fn cbytes(c: *const Cand) [*]const u8 {
    return if (c.len <= 16) @ptrCast(&c.k0) else c.ptr;
}

fn better(a: *const Cand, b: *const Cand) bool {
    if (a.count != b.count) return a.count > b.count;
    const ap = cbytes(a);
    const bp = cbytes(b);
    const l = @min(a.len, b.len);
    var i: usize = 0;
    while (i < l) : (i += 1) {
        if (ap[i] != bp[i]) return ap[i] < bp[i];
    }
    return a.len < b.len;
}

const Heap = struct {
    items: [K]Cand = undefined,
    size: usize = 0,

    fn siftDown(self: *Heap, start: usize) void {
        var i = start;
        while (true) {
            const l = 2 * i + 1;
            if (l >= self.size) break;
            var w = l;
            const r = l + 1;
            if (r < self.size and better(&self.items[l], &self.items[r])) w = r;
            // w = worst child
            if (better(&self.items[w], &self.items[i])) break;
            const tmp = self.items[i];
            self.items[i] = self.items[w];
            self.items[w] = tmp;
            i = w;
        }
    }

    fn consider(self: *Heap, c: Cand) void {
        if (self.size < K) {
            var i = self.size;
            self.items[i] = c;
            self.size += 1;
            while (i > 0) {
                const par = (i - 1) / 2;
                if (better(&self.items[i], &self.items[par])) break;
                const tmp = self.items[i];
                self.items[i] = self.items[par];
                self.items[par] = tmp;
                i = par;
            }
            return;
        }
        if (c.count < self.items[0].count) return;
        if (!better(&c, &self.items[0])) return;
        self.items[0] = c;
        self.siftDown(0);
    }

    inline fn considerEntry(self: *Heap, e: *const Entry) void {
        if (self.size == K and e.count < self.items[0].count) return;
        const ptr: [*]const u8 = if (e.k1 & LONG_FLAG == 0) @ptrCast(&e.k0) else @ptrFromInt(e.k1 & ~LONG_FLAG);
        self.consider(.{ .count = e.count, .k0 = e.k0, .k1 = e.k1, .ptr = ptr, .len = e.len });
    }
};

const Shared = struct {
    data: [*]const u8,
    n: usize,
    safe_end: usize,
    chunk: usize,
    init_bits: u6,
    nchunks: usize,
    T: usize,
    next_chunk: usize = 0,
    arrived: usize = 0,
    arrived2: usize = 0,
    next_part: usize = 0,
    tables: []Table,
    heaps: []Heap,
    uniques: []u64,
    totals: []u64,
    threads: []std.Thread,
};

fn worker(sh: *Shared, id: usize) void {
    const c1 = 2 * id + 1;
    const c2 = 2 * id + 2;
    if (c1 < sh.T) sh.threads[c1] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, worker, .{ sh, c1 }) catch die("spawn failed\n");
    if (c2 < sh.T) sh.threads[c2] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, worker, .{ sh, c2 }) catch die("spawn failed\n");
    defer {
        if (c1 < sh.T) sh.threads[c1].join();
        if (c2 < sh.T) sh.threads[c2].join();
    }
    const t = &sh.tables[id];
    t.init(sh.init_bits);
    while (true) {
        const c = @atomicRmw(usize, &sh.next_chunk, .Add, 1, .monotonic);
        if (c >= sh.nchunks) break;
        const s = c * sh.chunk;
        const e = @min(s + sh.chunk, sh.n);
        const ps = s & ~@as(usize, 4095);
        const pe = @min((e + 4095) & ~@as(usize, 4095), sh.safe_end);
        _ = linux.madvise(@constCast(sh.data + ps), pe - ps, 22);
        scanChunk(t, sh.data, sh.n, sh.safe_end, s, e);
        _ = linux.madvise(@constCast(sh.data + ps), pe - ps, 4);
    }
    var total: u64 = 0;

    _ = @atomicRmw(usize, &sh.arrived, .Add, 1, .acq_rel);
    var spins: usize = 0;
    while (@atomicLoad(usize, &sh.arrived, .acquire) < sh.T) {
        spins += 1;
        if (spins > 1000) {
            _ = linux.sched_yield();
        } else std.atomic.spinLoopHint();
    }

    const heap = &sh.heaps[id];
    heap.* = .{};
    var uniq: u64 = 0;
    if (sh.T == 1) {
        if (id == 0) {
            const cap = @as(usize, 1) << t.bits;
            var i: usize = 0;
            while (i < cap) : (i += 1) {
                const en = &t.entries[i];
                if (en.len != 0) {
                    heap.considerEntry(en);
                    total += en.count;
                }
            }
            uniq = t.size;
        }
    } else {
        var mt: Table = undefined;
        var mt_ready = false;
        while (true) {
            const p = @atomicRmw(usize, &sh.next_part, .Add, 1, .monotonic);
            if (p >= NPART) break;
            if (!mt_ready) {
                var est: usize = 0;
                for (sh.tables) |*tt| est += (tt.size >> PBITS) + 1;
                var bits: u6 = 8;
                est = est / 4 + 64;
                while ((@as(usize, 1) << bits) < est * 2) bits += 1;
                mt.init(bits);
                mt_ready = true;
            }
            for (sh.tables) |*tt| {
                const cap = @as(usize, 1) << tt.bits;
                const mask = cap - 1;
                const lo = p << (tt.bits - PBITS);
                const hi = (p + 1) << (tt.bits - PBITS);
                var i = lo;
                while (i < hi) : (i += 1) {
                    const en = &tt.entries[i];
                    if (en.len != 0 and (en.hh >> (32 - PBITS)) == p) mt.addEntry(en);
                }
                var j = hi & mask;
                while (tt.entries[j].len != 0) : (j = (j + 1) & mask) {
                    const en = &tt.entries[j];
                    if ((en.hh >> (32 - PBITS)) == p) mt.addEntry(en);
                }
            }
            const cap = @as(usize, 1) << mt.bits;
            var i: usize = 0;
            while (i < cap) : (i += 1) {
                const en = &mt.entries[i];
                if (en.len != 0) {
                    heap.considerEntry(en);
                    total += en.count;
                    en.* = .{ .k0 = 0, .k1 = 0, .hh = 0, .len = 0, .count = 0 };
                }
            }
            uniq += mt.size;
            mt.size = 0;
        }
    }
    sh.uniques[id] = uniq;
    sh.totals[id] = total;
    _ = @atomicRmw(usize, &sh.arrived2, .Add, 1, .acq_rel);
    var spins2: usize = 0;
    while (@atomicLoad(usize, &sh.arrived2, .acquire) < sh.T) {
        spins2 += 1;
        if (spins2 > 1000) {
            _ = linux.sched_yield();
        } else std.atomic.spinLoopHint();
    }
    _ = linux.madvise(@ptrCast(t.entries), @as(usize, @sizeOf(Entry)) << t.bits, 4);
}

fn writeAll(buf: []const u8) void {
    var off: usize = 0;
    while (off < buf.len) {
        const r = linux.write(1, buf.ptr + off, buf.len - off);
        if (isErr(r)) die("write failed\n");
        off += r;
    }
}

fn putNum(buf: [*]u8, pos: *usize, v: u64) void {
    var tmp: [24]u8 = undefined;
    var i: usize = 24;
    var x = v;
    while (true) {
        i -= 1;
        tmp[i] = @intCast('0' + x % 10);
        x /= 10;
        if (x == 0) break;
    }
    @memcpy(buf[pos.* .. pos.* + (24 - i)], tmp[i..24]);
    pos.* += 24 - i;
}

fn putStr(buf: [*]u8, pos: *usize, s: []const u8) void {
    @memcpy(buf[pos.* .. pos.* + s.len], s);
    pos.* += s.len;
}

pub fn main(init: std.process.Init.Minimal) void {
    const argv = init.args.vector;
    if (argv.len < 3) die("usage: wordfreq <file> <threads>\n");
    const path: [*:0]const u8 = argv[1];
    const tstr = std.mem.sliceTo(argv[2], 0);
    var T: usize = 0;
    for (tstr) |ch| {
        if (ch < '0' or ch > '9') die("bad thread count\n");
        T = T * 10 + (ch - '0');
    }
    if (T < 1) T = 1;
    if (T > 1024) T = 1024;

    const fdr = linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (isErr(fdr)) die("cannot open input\n");
    const fd: i32 = @intCast(fdr);
    const n: usize = @intCast(linux.lseek(fd, 0, linux.SEEK.END));

    if (n == 0) {
        writeAll("total 0\nunique 0\n");
        linux.exit_group(0);
    }
    const mr = linux.mmap(null, n, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    if (isErr(mr)) die("mmap input failed\n");
    const data: [*]const u8 = @ptrFromInt(mr);
    const safe_end = (n + 4095) & ~@as(usize, 4095);

    var chunk: usize = n / (T * 8);
    if (chunk > (4 << 20)) chunk = 4 << 20;
    if (chunk < (64 << 10)) chunk = 64 << 10;
    chunk = (chunk + 4095) & ~@as(usize, 4095);
    const nchunks = (n + chunk - 1) / chunk;
    var init_bits: u6 = 16;
    while (init_bits < 22 and (@as(usize, 1) << init_bits) < (n / T) / 128) init_bits += 1;

    const alloc = std.heap.page_allocator;
    const tables = alloc.alloc(Table, T) catch die("oom\n");
    const heaps = alloc.alloc(Heap, T) catch die("oom\n");
    const uniques = alloc.alloc(u64, T) catch die("oom\n");
    const totals = alloc.alloc(u64, T) catch die("oom\n");

    var sh: Shared = .{
        .data = data,
        .n = n,
        .safe_end = safe_end,
        .chunk = chunk,
        .init_bits = init_bits,
        .nchunks = nchunks,
        .T = T,
        .tables = tables,
        .heaps = heaps,
        .uniques = uniques,
        .totals = totals,
        .threads = alloc.alloc(std.Thread, T) catch die("oom\n"),
    };

    worker(&sh, 0);

    var total: u64 = 0;
    var uniq: u64 = 0;
    for (totals) |v| total += v;
    for (uniques) |v| uniq += v;

    var final: Heap = .{};
    for (heaps) |*h| {
        for (h.items[0..h.size]) |c| final.consider(c);
    }
    // extract sorted (worst first via pop)
    const cnt = final.size;
    var sorted: [K]Cand = undefined;
    var k: usize = cnt;
    while (k > 0) {
        k -= 1;
        sorted[k] = final.items[0];
        final.size -= 1;
        final.items[0] = final.items[final.size];
        final.siftDown(0);
    }
    var outlen: usize = 64;
    for (sorted[0..cnt]) |c| outlen += c.len + 24;
    const out = sysAlloc(outlen);
    var pos: usize = 0;
    putStr(out, &pos, "total ");
    putNum(out, &pos, total);
    putStr(out, &pos, "\nunique ");
    putNum(out, &pos, uniq);
    putStr(out, &pos, "\n");
    for (sorted[0..cnt]) |*c| {
        putNum(out, &pos, c.count);
        putStr(out, &pos, " ");
        putStr(out, &pos, cbytes(c)[0..c.len]);
        putStr(out, &pos, "\n");
    }
    writeAll(out[0..pos]);
    linux.exit_group(0);
}

fn scanChunk(t: *Table, data: [*]const u8, n: usize, safe_end: usize, s: usize, e: usize) void {
    var bat: Batch = .{};
    scanInner(t, &bat, data, n, safe_end, s, e);
    flushB(t, &bat, data);
}

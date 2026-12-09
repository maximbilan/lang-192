#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------
let LC: UInt64 = 0x2020_2020_2020_2020
let K1: UInt64 = 0x9E37_79B9_7F4A_7C15
let K2: UInt64 = 0xBF58_476D_1CE4_E5B9
let LOGP: Int = 10
let NPART: Int = 1 << LOGP
let INIT_LOGCAP: Int = 14

struct Entry {
    var hl: UInt64   // hash32 << 32 | len   (0 = empty)
    var w0: UInt64   // first 8 lowercase bytes, zero padded
    var cnt: UInt64
    var ptr: UInt64  // pointer to full padded lowercase word (len > 8)
}

func allocEntries(_ n: Int) -> UnsafeMutablePointer<Entry> {
    let bytes = n * MemoryLayout<Entry>.stride
    if bytes < (1 << 21) {
        return UnsafeMutablePointer<Entry>(OpaquePointer(calloc(n, MemoryLayout<Entry>.stride)!))
    }
    let p = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0)
    if p == MAP_FAILED || p == nil { fputs("mmap failed\n", stderr); exit(1) }
    _ = madvise(p, bytes, Int32(MADV_HUGEPAGE))
    return p!.bindMemory(to: Entry.self, capacity: n)
}

func freeEntries(_ p: UnsafeMutablePointer<Entry>, _ n: Int) {
    let bytes = n * MemoryLayout<Entry>.stride
    if bytes < (1 << 21) { free(p) } else { munmap(p, bytes) }
}

@inline(__always) func tailMask(_ m: Int) -> UInt64 {
    return m >= 8 ? ~UInt64(0) : ((UInt64(1) << UInt64(m * 8)) &- 1)
}

@inline(__always) func load8(_ p: UnsafePointer<UInt8>) -> UInt64 {
    return UnsafeRawPointer(p).loadUnaligned(as: UInt64.self)
}

@inline(__always) func rotl(_ x: UInt64, _ r: UInt64) -> UInt64 {
    return (x << r) | (x >> (64 - r))
}

// ---------------------------------------------------------------------------
// Arena: stable chunks
// ---------------------------------------------------------------------------
final class Arena {
    var cur: UnsafeMutablePointer<UInt64>
    var left: Int
    static let CHUNK = 1 << 19  // UInt64 words = 4 MB
    static func newChunk() -> UnsafeMutablePointer<UInt64> {
        let bytes = CHUNK * 8
        let p = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0)
        if p == MAP_FAILED || p == nil { fputs("mmap failed\n", stderr); exit(1) }
        _ = madvise(p, bytes, Int32(MADV_HUGEPAGE))
        return p!.bindMemory(to: UInt64.self, capacity: CHUNK)
    }
    init() {
        cur = Arena.newChunk()
        left = Arena.CHUNK
    }
    @inline(__always) func alloc(_ words: Int) -> UnsafeMutablePointer<UInt64> {
        if words > left {
            if words > (1 << 15) {
                return UnsafeMutablePointer<UInt64>.allocate(capacity: words)
            }
            cur = Arena.newChunk()
            left = Arena.CHUNK
        }
        let r = cur
        cur += words
        left -= words
        return r
    }
}

// ---------------------------------------------------------------------------
// Hash table (counting phase); slot = top bits of hash32
// ---------------------------------------------------------------------------
final class Table {
    var tab: UnsafeMutablePointer<Entry>
    var logCap: Int
    var mask: Int
    var count: Int = 0
    var limit: Int

    init(logCap: Int) {
        self.logCap = logCap
        let cap = 1 << logCap
        tab = allocEntries(cap)
        mask = cap - 1
        limit = cap / 2
    }

    func grow() {
        let oldCap = mask + 1
        let old = tab
        logCap += 1
        let cap = 1 << logCap
        tab = allocEntries(cap)
        mask = cap - 1
        limit = cap / 2
        let shift = UInt64(64 - logCap)
        for i in 0..<oldCap {
            let e = old[i]
            if e.hl != 0 {
                var j = Int(e.hl >> shift)
                while tab[j].hl != 0 { j = (j + 1) & mask }
                tab[j] = e
            }
        }
        freeEntries(old, oldCap)
    }
}

// compare a file word (n > 8) against stored padded lowercase words
@inline(__always) func eqTail(_ stored: UnsafePointer<UInt64>, _ ws: UnsafePointer<UInt8>, _ n: Int) -> Bool {
    var k = 8
    var idx = 1
    while k + 8 <= n {
        if (load8(ws + k) | LC) != stored[idx] { return false }
        k += 8
        idx += 1
    }
    if k < n {
        if ((load8(ws + k) | LC) & tailMask(n - k)) != stored[idx] { return false }
    }
    return true
}

final class Worker {
    let table = Table(logCap: INIT_LOGCAP)
    let arena = Arena()
    var total: UInt64 = 0
    var dummy: UInt64 = 0
    let bStart = UnsafeMutablePointer<Int>.allocate(capacity: 64)
    let bLen = UnsafeMutablePointer<Int>.allocate(capacity: 64)
    let bW0 = UnsafeMutablePointer<UInt64>.allocate(capacity: 64)
    let bH = UnsafeMutablePointer<UInt64>.allocate(capacity: 64)

    func run(_ fd: Int32, _ s: Int, _ e: Int) {
        let PIECE = 1 << 18
        var cap = PIECE * 2 + 256
        var buf = UnsafeMutablePointer<UInt8>.allocate(capacity: cap)
        var carry = 0
        var pos = s
        var tot: UInt64 = 0
        var dum: UInt64 = 0
        while pos < e {
            let want = min(PIECE, e - pos)
            if carry + want + 256 > cap {
                let ncap = (carry + want) * 2 + 256
                let nb = UnsafeMutablePointer<UInt8>.allocate(capacity: ncap)
                nb.update(from: buf, count: carry)
                buf.deallocate()
                buf = nb
                cap = ncap
            }
            var got = 0
            while got < want {
                let r = pread(fd, buf + carry + got, want - got, off_t(pos + got))
                if r <= 0 { fputs("read error\n", stderr); exit(1) }
                got += r
            }
            pos += want
            let len = carry + want
            if pos >= e {
                memset(buf + len, 0, 128)
                count(UnsafePointer(buf), 0, len)
                tot &+= total; dum &+= dummy
                carry = 0
            } else {
                var L = len - 1
                while L >= 0 && isLetter(buf[L]) { L -= 1 }
                if L < 0 { carry = len; continue }
                count(UnsafePointer(buf), 0, L + 1)
                tot &+= total; dum &+= dummy
                let rest = len - (L + 1)
                if rest > 0 { memmove(buf, buf + L + 1, rest) }
                carry = rest
            }
        }
        buf.deallocate()
        total = tot
        dummy = dum
    }

    func count(_ base: UnsafePointer<UInt8>, _ s: Int, _ e: Int) {
        var H = Hot(table, arena, base, bStart, bLen, bW0, bH)

        let HI: UInt64 = 0x8080_8080_8080_8080
        let C7F: UInt64 = 0x7F7F_7F7F_7F7F_7F7F
        let C1F: UInt64 = 0x1F1F_1F1F_1F1F_1F1F
        let C05: UInt64 = 0x0505_0505_0505_0505
        let GATHER: UInt64 = 0x0102_0408_1020_4080

        @inline(__always) func m8(_ v: UInt64) -> UInt64 {
            let x = v | LC
            let y = x & C7F
            let r = (y &+ C1F) & ~(y &+ C05) & ~x & HI
            return ((r >> 7) &* GATHER) >> 56
        }

        var prev: UInt64 = 0
        var wordStart = s
        var b = s
        while b < e {
            let p = base + b
            var m = m8(load8(p)) | (m8(load8(p + 8)) << 8) | (m8(load8(p + 16)) << 16) | (m8(load8(p + 24)) << 24)
                | (m8(load8(p + 32)) << 32) | (m8(load8(p + 40)) << 40) | (m8(load8(p + 48)) << 48) | (m8(load8(p + 56)) << 56)
            let rem = e - b
            if rem < 64 { m &= (UInt64(1) << UInt64(rem)) &- 1 }
            let sh = (m << 1) | prev
            var starts = m & ~sh
            var ends = ~m & sh
            if prev != 0 && ends != 0 {
                let pe = ends.trailingZeroBitCount
                ends &= ends &- 1
                H.handle(wordStart, b + pe - wordStart)
            }
            prev = m >> 63
            while starts != 0 {
                let ps = starts.trailingZeroBitCount
                starts &= starts &- 1
                if ends == 0 { wordStart = b + ps; break }
                let pe = ends.trailingZeroBitCount
                ends &= ends &- 1
                H.handle(b + ps, pe - ps)
            }
            b += 64
        }
        if prev != 0 {
            H.handle(wordStart, e - wordStart)
        }
        H.flush()
        table.count = H.used
        self.total = H.total
        self.dummy = H.dummy
    }
}

struct Hot {
    var tab: UnsafeMutablePointer<Entry>
    var mask: Int
    var shift: UInt64
    var used: Int
    var limit: Int
    var total: UInt64
    var bn: Int
    var dummy: UInt64
    let base: UnsafePointer<UInt8>
    let bStart: UnsafeMutablePointer<Int>
    let bLen: UnsafeMutablePointer<Int>
    let bW0: UnsafeMutablePointer<UInt64>
    let bH: UnsafeMutablePointer<UInt64>
    unowned(unsafe) let table: Table
    unowned(unsafe) let arena: Arena

    init(_ table: Table, _ arena: Arena, _ base: UnsafePointer<UInt8>,
         _ bStart: UnsafeMutablePointer<Int>, _ bLen: UnsafeMutablePointer<Int>,
         _ bW0: UnsafeMutablePointer<UInt64>, _ bH: UnsafeMutablePointer<UInt64>) {
        self.table = table
        self.arena = arena
        self.base = base
        self.bStart = bStart
        self.bLen = bLen
        self.bW0 = bW0
        self.bH = bH
        tab = table.tab
        mask = table.mask
        shift = UInt64(64 - table.logCap)
        used = table.count
        limit = table.limit
        total = 0
        bn = 0
        dummy = 0
    }

    @inline(__always) mutating func handle(_ off: Int, _ n: Int) {
        bStart[bn] = off
        bLen[bn] = n
        bn += 1
        if bn == 64 { flush() }
    }

    @inline(__always) mutating func flush() {
        let k = bn
        total &+= UInt64(k)
        var d: UInt64 = 0
        let tab = self.tab
        let shift = self.shift
        for j in 0..<k {
            let ws = base + bStart[j]
            let n = bLen[j]
            let raw = load8(ws) | LC
            let w0 = n >= 8 ? raw : (raw & tailMask(n))
            var h = w0 &* K1
            if n > 8 {
                var kk = 8
                while kk + 8 <= n {
                    h = (rotl(h, 29) ^ (load8(ws + kk) | LC)) &* K1
                    kk += 8
                }
                if kk < n {
                    h = (rotl(h, 29) ^ ((load8(ws + kk) | LC) & tailMask(n - kk))) &* K1
                }
                h ^= UInt64(truncatingIfNeeded: n)
            }
            h = (h ^ (h >> 31)) &* K2
            bW0[j] = w0
            bH[j] = h
            d &+= tab[Int(h >> shift)].hl
        }
        dummy &+= d
        for j in 0..<k {
            probe(base + bStart[j], bLen[j], bW0[j], bH[j])
        }
        bn = 0
    }

    @inline(__always) mutating func probe(_ ws: UnsafePointer<UInt8>, _ n: Int, _ w0: UInt64, _ h: UInt64) {
        let hl = (h & 0xFFFF_FFFF_0000_0000) | UInt64(truncatingIfNeeded: n)
        var i = Int(h >> shift)
        while true {
            let ep = tab + i
            let ehl = ep.pointee.hl
            if ehl == hl && ep.pointee.w0 == w0 {
                if n <= 8 || eqTail(UnsafePointer<UInt64>(bitPattern: UInt(ep.pointee.ptr))!, ws, n) {
                    ep.pointee.cnt &+= 1
                    return
                }
            } else if ehl == 0 {
                insertNew(ep, ws, n, w0, hl)
                return
            }
            i = (i + 1) & mask
        }
    }

    @inline(never) mutating func insertNew(_ ep: UnsafeMutablePointer<Entry>, _ ws: UnsafePointer<UInt8>, _ n: Int, _ w0: UInt64, _ hl: UInt64) {
        var ptr: UInt64 = 0
        if n > 8 {
            let words = (n + 7) >> 3
            let st = arena.alloc(words)
            st[0] = w0
            var k = 8
            var idx = 1
            while k + 8 <= n {
                st[idx] = load8(ws + k) | LC
                k += 8
                idx += 1
            }
            if k < n { st[idx] = (load8(ws + k) | LC) & tailMask(n - k) }
            ptr = UInt64(UInt(bitPattern: st))
        }
        ep.pointee = Entry(hl: hl, w0: w0, cnt: 1, ptr: ptr)
        used += 1
        if used > limit {
            table.count = used
            table.grow()
            tab = table.tab
            mask = table.mask
            shift = UInt64(64 - table.logCap)
            limit = table.limit
        }
    }
}

// ---------------------------------------------------------------------------
// Merge phase
// ---------------------------------------------------------------------------
struct Cand {
    var cnt: UInt64
    var key: UInt64  // w0.byteSwapped
    var len: Int
    var ptr: UInt64
}

@inline(__always) func candLess(_ a: Cand, _ b: Cand) -> Bool {
    // true if a ranks before b
    if a.cnt != b.cnt { return a.cnt > b.cnt }
    if a.key != b.key { return a.key < b.key }
    let la = a.len, lb = b.len
    if la <= 8 || lb <= 8 { return la < lb }
    let pa = UnsafePointer<UInt8>(bitPattern: UInt(a.ptr))!
    let pb = UnsafePointer<UInt8>(bitPattern: UInt(b.ptr))!
    let m = min(la, lb)
    let c = memcmp(pa + 8, pb + 8, m - 8)
    if c != 0 { return c < 0 }
    return la < lb
}

final class Merger {
    var tab: UnsafeMutablePointer<Entry>
    var logCap: Int = 12
    var mask: Int
    var used = 0
    var unique: UInt64 = 0
    var cands: [Cand] = []
    var threshold: UInt64 = 0

    init() {
        tab = allocEntries(1 << 12)
        mask = (1 << 12) - 1
    }

    @inline(__always) func slotOf(_ e: Entry) -> Int {
        let h = ((e.hl ^ (e.w0 &* K1)) &* K2)
        return Int(h >> UInt64(64 - logCap))
    }

    func grow() {
        let oldCap = mask + 1
        let old = tab
        logCap += 1
        tab = allocEntries(1 << logCap)
        mask = (1 << logCap) - 1
        for i in 0..<oldCap {
            let e = old[i]
            if e.hl != 0 {
                var j = slotOf(e)
                while tab[j].hl != 0 { j = (j + 1) & mask }
                tab[j] = e
            }
        }
        freeEntries(old, oldCap)
    }

    @inline(__always) func add(_ e: Entry) {
        var i = slotOf(e)
        while true {
            let ep = tab + i
            let ehl = ep.pointee.hl
            if ehl == 0 {
                ep.pointee = e
                used += 1
                if used * 2 > mask + 1 { grow() }
                return
            }
            if ehl == e.hl && ep.pointee.w0 == e.w0 {
                let n = Int(e.hl & 0xFFFF_FFFF)
                if n <= 8 || memcmp(UnsafeRawPointer(bitPattern: UInt(ep.pointee.ptr))!,
                                    UnsafeRawPointer(bitPattern: UInt(e.ptr))!, ((n + 7) >> 3) * 8) == 0 {
                    ep.pointee.cnt &+= e.cnt
                    return
                }
            }
            i = (i + 1) & mask
        }
    }

    func trim() {
        cands.sort(by: candLess)
        if cands.count > 1000 { cands.removeLast(cands.count - 1000) }
        if cands.count == 1000 { threshold = cands[999].cnt }
    }

    func finishPartition() {
        let cap = mask + 1
        unique &+= UInt64(used)
        for i in 0..<cap {
            let e = tab[i]
            if e.hl != 0 && e.cnt >= threshold {
                cands.append(Cand(cnt: e.cnt, key: e.w0.byteSwapped, len: Int(e.hl & 0xFFFF_FFFF), ptr: e.ptr))
                if cands.count >= 8000 { trim() }
            }
        }
        memset(tab, 0, cap * MemoryLayout<Entry>.stride)
        used = 0
    }

    // Single-thread path: the worker's table already holds the final counts.
    func collect(_ t: Table) {
        let cap = t.mask + 1
        let tb = t.tab
        unique &+= UInt64(t.count)
        for i in 0..<cap {
            let e = tb[i]
            if e.hl != 0 && e.cnt >= threshold {
                cands.append(Cand(cnt: e.cnt, key: e.w0.byteSwapped, len: Int(e.hl & 0xFFFF_FFFF), ptr: e.ptr))
                if cands.count >= 8000 { trim() }
            }
        }
        trim()
    }

    func mergePartition(_ p: Int, _ workers: [Worker]) {
        let pshift = UInt64(64 - LOGP)
        for w in workers {
            let t = w.table
            let lc = t.logCap
            let tb = t.tab
            let tmask = t.mask
            let s0 = p << (lc - LOGP)
            let s1 = (p + 1) << (lc - LOGP)
            var i = s0
            while i < s1 {
                let e = tb[i]
                if e.hl != 0 && Int(e.hl >> pshift) == p { add(e) }
                i += 1
            }
            var j = s1 & tmask
            while tb[j].hl != 0 {
                let e = tb[j]
                if Int(e.hl >> pshift) == p { add(e) }
                j = (j + 1) & tmask
            }
        }
        finishPartition()
    }
}

// ---------------------------------------------------------------------------
// Threads
// ---------------------------------------------------------------------------
final class Box {
    let f: () -> Void
    init(_ f: @escaping () -> Void) { self.f = f }
}

func runThreads(_ n: Int, _ body: @escaping (Int) -> Void) {
    if n == 1 { body(0); return }
    var tids: [pthread_t] = []
    for t in 0..<n {
        let box = Box({ body(t) })
        let ctx = Unmanaged.passRetained(box).toOpaque()
        var tid = pthread_t()
        let rc = pthread_create(&tid, nil, { arg in
            let b = Unmanaged<Box>.fromOpaque(arg!).takeRetainedValue()
            b.f()
            return nil
        }, ctx)
        if rc != 0 { fatalError("pthread_create failed") }
        tids.append(tid)
    }
    for tid in tids { pthread_join(tid, nil) }
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------
func writeOut(_ bytes: [UInt8]) {
    bytes.withUnsafeBufferPointer { bp in
        var off = 0
        while off < bp.count {
            let r = write(1, bp.baseAddress! + off, bp.count - off)
            if r <= 0 { break }
            off += r
        }
    }
}

func appendNum(_ out: inout [UInt8], _ v: UInt64) {
    if v == 0 { out.append(48); return }
    var tmp: [UInt8] = []
    var x = v
    while x > 0 { tmp.append(UInt8(48 + x % 10)); x /= 10 }
    out.append(contentsOf: tmp.reversed())
}

let args = CommandLine.arguments
if args.count < 3 {
    fputs("usage: wordfreq <file> <threads>\n", stderr)
    exit(2)
}
let path = args[1]
var nthreads = Int(args[2]) ?? 1
if nthreads < 1 { nthreads = 1 }

let fd = open(path, O_RDONLY)
if fd < 0 { fputs("cannot open\n", stderr); exit(1) }
var st = stat()
fstat(fd, &st)
let size = Int(st.st_size)

if size == 0 {
    writeOut(Array("total 0\nunique 0\n".utf8))
    exit(0)
}

@inline(__always) func isLetter(_ c: UInt8) -> Bool {
    let x = c | 0x20
    return x >= 0x61 && x <= 0x7A
}

func boundary(_ n: Int) -> Int {
    if n <= 0 { return 0 }
    if n >= size { return size }
    var tmp = [UInt8](repeating: 0, count: 4096)
    var off = n - 1
    while true {
        let r = tmp.withUnsafeMutableBytes { pread(fd, $0.baseAddress!, 4096, off_t(off)) }
        if r <= 0 { return size }
        for k in 0..<r {
            if !isLetter(tmp[k]) { return off + k + 1 }
        }
        off += r
    }
}

var bounds: [Int] = []
for i in 0...nthreads {
    bounds.append(boundary(Int((Int64(size) * Int64(i)) / Int64(nthreads))))
}

var workers: [Worker] = []
for _ in 0..<nthreads { workers.append(Worker()) }
let workersRef = workers
let boundsRef = bounds

runThreads(nthreads) { t in
    let s = boundsRef[t], e = boundsRef[t + 1]
    if s < e { workersRef[t].run(fd, s, e) }
}

var total: UInt64 = 0
for w in workers { total &+= w.total }

var mergers: [Merger] = []
for _ in 0..<nthreads { mergers.append(Merger()) }
let mergersRef = mergers

if nthreads == 1 {
    mergersRef[0].collect(workersRef[0].table)
} else {
    runThreads(nthreads) { t in
        let m = mergersRef[t]
        var p = t
        while p < NPART {
            m.mergePartition(p, workersRef)
            p += nthreads
        }
        m.trim()
    }
}

var unique: UInt64 = 0
var all: [Cand] = []
for m in mergers {
    unique &+= m.unique
    all.append(contentsOf: m.cands)
}
all.sort(by: candLess)

var out: [UInt8] = []
out.reserveCapacity(1 << 16)
out.append(contentsOf: Array("total ".utf8)); appendNum(&out, total); out.append(10)
out.append(contentsOf: Array("unique ".utf8)); appendNum(&out, unique); out.append(10)
let topN = min(1000, all.count)
for i in 0..<topN {
    let c = all[i]
    appendNum(&out, c.cnt)
    out.append(32)
    if c.len <= 8 {
        var w = c.key.byteSwapped
        for _ in 0..<c.len { out.append(UInt8(truncatingIfNeeded: w)); w >>= 8 }
    } else {
        let p = UnsafePointer<UInt8>(bitPattern: UInt(c.ptr))!
        out.append(contentsOf: UnsafeBufferPointer(start: p, count: c.len))
    }
    out.append(10)
}
writeOut(out)
exit(0)

use std::alloc::{alloc_zeroed, dealloc, Layout};
use std::fs::File;
use std::io::Write;
use std::os::unix::fs::FileExt;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Barrier, Mutex, RwLock};

const CHUNK: usize = 256 * 1024;
const PAD: usize = 192;
const LOGP: u32 = 12;
const NPART: usize = 1 << LOGP;
const INIT_BITS: u32 = 16;
const TOPN: usize = 1000;

#[derive(Clone, Copy)]
#[repr(C)]
struct Slot {
    k0: u64,
    k1: u64,
    cnt: u64,
    ext: u64,
}

#[inline(always)]
fn mum(a: u64, b: u64) -> u64 {
    let p = (a as u128) * (b as u128);
    (p as u64) ^ ((p >> 64) as u64)
}

#[inline(always)]
fn hash_short(k0: u64, k1: u64) -> u64 {
    mum(k0 ^ 0x243F_6A88_85A3_08D3, k1 ^ 0x1319_8A2E_0370_7344)
}

fn hash_long(w: &[u8]) -> u64 {
    let mut h: u64 = 0xA409_3822_299F_31D0 ^ (w.len() as u64);
    let mut i = 0;
    while i + 8 <= w.len() {
        let v = u64::from_le_bytes(w[i..i + 8].try_into().unwrap());
        h = mum(h ^ v, 0x082E_FA98_EC4E_6C89);
        i += 8;
    }
    let mut b = [0u8; 8];
    b[..w.len() - i].copy_from_slice(&w[i..]);
    h = mum(h ^ u64::from_le_bytes(b), 0x4528_21E6_38D0_1377);
    mum(h, 0xBE54_66CF_34E9_0C6C)
}

struct Table {
    slots: *mut Slot,
    bits: u32,
    shift: u32,
    len: usize,
    arena: Vec<u8>,
}

unsafe impl Send for Table {}
unsafe impl Sync for Table {}

extern "C" {
    fn mmap(addr: *mut u8, len: usize, prot: i32, flags: i32, fd: i32, off: i64) -> *mut u8;
    fn munmap(addr: *mut u8, len: usize) -> i32;
    fn madvise(addr: *mut u8, len: usize, advice: i32) -> i32;
}

const HUGE: usize = 2 * 1024 * 1024;

fn alloc_slots(n: usize) -> *mut Slot {
    let bytes = n * std::mem::size_of::<Slot>();
    if bytes < HUGE {
        unsafe {
            let layout = Layout::array::<Slot>(n).unwrap();
            let p = alloc_zeroed(layout) as *mut Slot;
            assert!(!p.is_null());
            return p;
        }
    }
    unsafe {
        // bytes is a power of two >= 2MB; over-allocate to align to 2MB.
        let total = bytes + HUGE;
        let p = mmap(std::ptr::null_mut(), total, 3, 0x02 | 0x20, -1, 0);
        assert!(p as isize != -1 && !p.is_null());
        let addr = p as usize;
        let aligned = (addr + HUGE - 1) & !(HUGE - 1);
        let head = aligned - addr;
        if head > 0 {
            munmap(p, head);
        }
        let tail = total - head - bytes;
        if tail > 0 {
            munmap((aligned + bytes) as *mut u8, tail);
        }
        madvise(aligned as *mut u8, bytes, 14);
        aligned as *mut Slot
    }
}

fn free_slots(p: *mut Slot, n: usize) {
    let bytes = n * std::mem::size_of::<Slot>();
    unsafe {
        if bytes < HUGE {
            dealloc(p as *mut u8, Layout::array::<Slot>(n).unwrap());
        } else {
            munmap(p as *mut u8, bytes);
        }
    }
}

impl Drop for Table {
    fn drop(&mut self) {
        free_slots(self.slots, 1usize << self.bits);
    }
}

impl Table {
    fn new(bits: u32, shift: u32) -> Table {
        Table { slots: alloc_slots(1usize << bits), bits, shift, len: 0, arena: Vec::new() }
    }

    #[inline(always)]
    fn cap(&self) -> usize {
        1usize << self.bits
    }

    #[inline(always)]
    fn home(&self, h: u64) -> usize {
        ((h << self.shift) >> (64 - self.bits)) as usize
    }

    #[inline(always)]
    fn slot(&self, i: usize) -> &Slot {
        unsafe { &*self.slots.add(i) }
    }

    #[inline(always)]
    fn slot_hash(s: &Slot) -> u64 {
        if s.k0 == 0 { s.k1 } else { hash_short(s.k0, s.k1) }
    }

    fn long_word(&self, s: &Slot) -> &[u8] {
        let off = s.ext as usize;
        let len = u64::from_le_bytes(self.arena[off..off + 8].try_into().unwrap()) as usize;
        &self.arena[off + 8..off + 8 + len]
    }

    #[inline(always)]
    fn add_short(&mut self, k0: u64, k1: u64, h: u64, c: u64) {
        let mask = self.cap() - 1;
        let mut i = self.home(h);
        loop {
            let s = unsafe { &mut *self.slots.add(i) };
            if s.k0 == k0 && s.k1 == k1 {
                s.cnt += c;
                return;
            }
            if s.cnt == 0 {
                s.k0 = k0;
                s.k1 = k1;
                s.cnt = c;
                self.len += 1;
                if self.len * 2 > self.cap() {
                    self.grow();
                }
                return;
            }
            i = (i + 1) & mask;
        }
    }

    fn add_long(&mut self, w: &[u8], h: u64, c: u64) {
        let mask = self.cap() - 1;
        let mut i = self.home(h);
        loop {
            let s = unsafe { &mut *self.slots.add(i) };
            if s.cnt == 0 {
                let off = self.arena.len();
                self.arena.extend_from_slice(&(w.len() as u64).to_le_bytes());
                self.arena.extend_from_slice(w);
                s.k0 = 0;
                s.k1 = h;
                s.ext = off as u64;
                s.cnt = c;
                self.len += 1;
                if self.len * 2 > self.cap() {
                    self.grow();
                }
                return;
            }
            if s.k0 == 0 && s.k1 == h {
                let s2 = *s;
                if self.long_word(&s2) == w {
                    unsafe { (*self.slots.add(i)).cnt += c };
                    return;
                }
            }
            i = (i + 1) & mask;
        }
    }

    /// w must be lowercase letters only
    fn add_bytes(&mut self, w: &[u8], c: u64) {
        if w.len() <= 16 {
            let mut b = [0u8; 16];
            b[..w.len()].copy_from_slice(w);
            let k0 = u64::from_le_bytes(b[0..8].try_into().unwrap());
            let k1 = u64::from_le_bytes(b[8..16].try_into().unwrap());
            self.add_short(k0, k1, hash_short(k0, k1), c);
        } else {
            self.add_long(w, hash_long(w), c);
        }
    }

    #[cold]
    fn grow(&mut self) {
        let old = self.slots;
        let old_cap = self.cap();
        let old_bits = self.bits;
        self.bits += 1;
        self.slots = alloc_slots(self.cap());
        let mask = self.cap() - 1;
        for j in 0..old_cap {
            let s = unsafe { *old.add(j) };
            if s.cnt == 0 {
                continue;
            }
            let h = Self::slot_hash(&s);
            let mut i = self.home(h);
            loop {
                let d = unsafe { &mut *self.slots.add(i) };
                if d.cnt == 0 {
                    *d = s;
                    break;
                }
                i = (i + 1) & mask;
            }
        }
        free_slots(old, 1usize << old_bits);
    }

    fn word_of(&self, s: &Slot) -> Vec<u8> {
        if s.k0 == 0 {
            self.long_word(s).to_vec()
        } else {
            let mut v = Vec::with_capacity(16);
            v.extend_from_slice(&s.k0.to_le_bytes());
            v.extend_from_slice(&s.k1.to_le_bytes());
            while v.last() == Some(&0) {
                v.pop();
            }
            v
        }
    }
}

#[cfg(target_arch = "aarch64")]
#[inline(always)]
unsafe fn letter_mask64(p: *const u8) -> u64 {
    use std::arch::aarch64::*;
    let x20 = vdupq_n_u8(0x20);
    let a = vdupq_n_u8(b'a');
    let n26 = vdupq_n_u8(26);
    const W: [u8; 16] = [1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128];
    let wv = vld1q_u8(W.as_ptr());
    let v0 = vld1q_u8(p);
    let v1 = vld1q_u8(p.add(16));
    let v2 = vld1q_u8(p.add(32));
    let v3 = vld1q_u8(p.add(48));
    let m0 = vandq_u8(vcltq_u8(vsubq_u8(vorrq_u8(v0, x20), a), n26), wv);
    let m1 = vandq_u8(vcltq_u8(vsubq_u8(vorrq_u8(v1, x20), a), n26), wv);
    let m2 = vandq_u8(vcltq_u8(vsubq_u8(vorrq_u8(v2, x20), a), n26), wv);
    let m3 = vandq_u8(vcltq_u8(vsubq_u8(vorrq_u8(v3, x20), a), n26), wv);
    let s0 = vpaddq_u8(m0, m1);
    let s1 = vpaddq_u8(m2, m3);
    let s2 = vpaddq_u8(s0, s1);
    let s3 = vpaddq_u8(s2, s2);
    vgetq_lane_u64::<0>(vreinterpretq_u64_u8(s3))
}

#[cfg(not(target_arch = "aarch64"))]
#[inline(always)]
unsafe fn letter_mask64(p: *const u8) -> u64 {
    let mut m = 0u64;
    for i in 0..64 {
        let b = *p.add(i) | 0x20;
        if b.wrapping_sub(b'a') < 26 {
            m |= 1u64 << i;
        }
    }
    m
}

#[inline(always)]
unsafe fn load64(p: *const u8) -> u64 {
    u64::from_le((p as *const u64).read_unaligned())
}

const LOWER: u64 = 0x2020_2020_2020_2020;

struct Worker<'a> {
    file: &'a File,
    flen: usize,
    table: Table,
    total: u64,
    scratch: Vec<u8>,
}

impl<'a> Worker<'a> {
    #[cold]
    fn emit_long(&mut self, w: &[u8]) {
        let mut sc = std::mem::take(&mut self.scratch);
        sc.clear();
        sc.extend(w.iter().map(|b| b | 0x20));
        self.table.add_bytes(&sc, 1);
        self.scratch = sc;
    }

    /// Word starting in buffer at `start` reaches buffer end; continue reading file from `fpos`.
    #[cold]
    fn emit_cut(&mut self, buf: &[u8], start: usize, end: usize, mut fpos: usize) {
        let mut sc = std::mem::take(&mut self.scratch);
        sc.clear();
        sc.extend(buf[start..end].iter().map(|b| b | 0x20));
        let mut tmp = vec![0u8; 65536];
        'outer: while fpos < self.flen {
            let n = (self.flen - fpos).min(tmp.len());
            self.file.read_exact_at(&mut tmp[..n], fpos as u64).unwrap();
            for &b in &tmp[..n] {
                let l = b | 0x20;
                if l.wrapping_sub(b'a') < 26 {
                    sc.push(l);
                } else {
                    break 'outer;
                }
            }
            fpos += n;
        }
        self.total += 1;
        self.table.add_bytes(&sc, 1);
        self.scratch = sc;
    }

    /// buf[..blen] valid, followed by >= PAD zero bytes.
    #[inline(never)]
    #[allow(unused_assignments)]
    fn scan(&mut self, buf: &[u8], blen: usize, skip_first: bool, cut: bool, fend: usize) {
        let this = self;
        let nblocks = blen / 64 + 1;
        let mut carry = 0u64;
        let mut in_word = false;
        let mut cur = 0usize;
        let p = buf.as_ptr();
        let mut total = 0u64;
        let mut nb = 0usize;
        let mut batch = [(0u64, 0u64, 0u64); 128];
        let mut tslots = this.table.slots;
        let mut tsh = this.table.shift;
        let mut tdown = 64 - this.table.bits;
        macro_rules! refresh {
            () => {
                tslots = this.table.slots;
                tsh = this.table.shift;
                tdown = 64 - this.table.bits;
            };
        }
        macro_rules! flush {
            () => {{
                for j in 0..nb {
                    let (k0, k1, h) = unsafe { *batch.get_unchecked(j) };
                    this.table.add_short(k0, k1, h, 1);
                }
                nb = 0;
                refresh!();
            }};
        }
        macro_rules! word {
            ($s:expr, $e:expr) => {{
                let s: usize = $s;
                let e: usize = $e;
                let mut normal = true;
                if s == 0 || e == blen {
                    if s == 0 && skip_first {
                        normal = false;
                    } else if e == blen && cut {
                        this.emit_cut(buf, s, e, fend);
                        refresh!();
                        normal = false;
                    }
                }
                if normal {
                    let len = e - s;
                    total += 1;
                    if len <= 16 {
                        unsafe {
                            let q = p.add(s);
                            let l0 = len.min(8);
                            let k0 = (load64(q) | LOWER) & (u64::MAX >> (64 - 8 * l0));
                            let m1 = if len > 8 { u64::MAX >> ((128 - 8 * len) & 63) } else { 0 };
                            let k1 = (load64(q.add(8)) | LOWER) & m1;
                            let h = hash_short(k0, k1);
                            prefetch(tslots.add(((h << tsh) >> tdown) as usize) as *const u8);
                            *batch.get_unchecked_mut(nb) = (k0, k1, h);
                            nb += 1;
                        }
                    } else {
                        this.emit_long(&buf[s..e]);
                        refresh!();
                    }
                }
            }};
        }
        for b in 0..nblocks {
            let m = unsafe { letter_mask64(p.add(b * 64)) };
            let sh = (m << 1) | carry;
            carry = m >> 63;
            let mut ev = m ^ sh;
            let base = b * 64;
            if in_word {
                if ev == 0 {
                    continue;
                }
                let e = base + ev.trailing_zeros() as usize;
                ev &= ev - 1;
                word!(cur, e);
                in_word = false;
            }
            while ev != 0 {
                let s = base + ev.trailing_zeros() as usize;
                ev &= ev - 1;
                if ev == 0 {
                    cur = s;
                    in_word = true;
                    break;
                }
                let e = base + ev.trailing_zeros() as usize;
                ev &= ev - 1;
                word!(s, e);
            }
            if nb >= 96 {
                flush!();
            }
        }
        flush!();
        let _ = (tslots, tsh, tdown);
        this.total += total;
    }
}

#[inline(always)]
fn prefetch(p: *const u8) {
    #[cfg(target_arch = "aarch64")]
    unsafe {
        std::arch::asm!("prfm pldl1keep, [{0}]", in(reg) p, options(nostack, readonly, preserves_flags));
    }
    #[cfg(not(target_arch = "aarch64"))]
    let _ = p;
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let path = &args[1];
    let nt: usize = args.get(2).and_then(|s| s.parse().ok()).unwrap_or(1).max(1);
    let file = File::open(path).expect("open");
    let flen = file.metadata().expect("meta").len() as usize;
    let nchunks = (flen + CHUNK - 1) / CHUNK;

    let next_chunk = AtomicUsize::new(0);
    let next_part = AtomicUsize::new(0);
    let lower = AtomicU64::new(0);
    let tables: Vec<RwLock<Option<Table>>> = (0..nt).map(|_| RwLock::new(None)).collect();
    let barrier = Barrier::new(nt);
    let total_all = AtomicU64::new(0);
    let unique_all = AtomicU64::new(0);
    let cands: Mutex<Vec<(u64, Vec<u8>)>> = Mutex::new(Vec::new());
    let sum_len = AtomicUsize::new(0);

    let timing = std::env::var("WF_TIME").is_ok();
    let t0 = std::time::Instant::now();
    let t0 = &t0;
    std::thread::scope(|sc| {
        for id in 0..nt {
            let file = &file;
            let next_chunk = &next_chunk;
            let next_part = &next_part;
            let lower = &lower;
            let tables = &tables;
            let barrier = &barrier;
            let total_all = &total_all;
            let unique_all = &unique_all;
            let cands = &cands;
            let sum_len = &sum_len;
            sc.spawn(move || {
                // ---- phase 1: scan ----
                let mut w = Worker { file, flen, table: Table::new(INIT_BITS, 0), total: 0, scratch: Vec::new() };
                let mut buf = vec![0u8; CHUNK + 1 + PAD];
                loop {
                    let c = next_chunk.fetch_add(1, Ordering::Relaxed);
                    if c >= nchunks {
                        break;
                    }
                    let s = c * CHUNK;
                    let e = (s + CHUNK).min(flen);
                    let bs = if s > 0 { s - 1 } else { 0 };
                    let blen = e - bs;
                    file.read_exact_at(&mut buf[..blen], bs as u64).expect("read");
                    for x in &mut buf[blen..blen + PAD] {
                        *x = 0;
                    }
                    w.scan(&buf, blen, s > 0, e < flen, e);
                }
                drop(buf);
                total_all.fetch_add(w.total, Ordering::Relaxed);
                sum_len.fetch_max(w.table.len, Ordering::Relaxed);
                *tables[id].write().unwrap() = Some(w.table);
                barrier.wait(); if id == 0 && timing { eprintln!("scan done {:?}", t0.elapsed()); }

                // ---- phase 2: partitioned merge ----
                {
                    let guards: Vec<_> = tables.iter().map(|l| l.read().unwrap()).collect();
                    let refs: Vec<&Table> = guards.iter().map(|g| g.as_ref().unwrap()).collect();
                    let est = sum_len.load(Ordering::Relaxed) * 2 / NPART;
                    let mut init_bits = 10u32;
                    while (1usize << init_bits) < est {
                        init_bits += 1;
                    }
                    let mut my_cands: Vec<(u64, Vec<u8>)> = Vec::new();
                    let mut my_unique = 0u64;
                    let mut counts: Vec<u64> = Vec::new();
                    loop {
                        let pidx = next_part.fetch_add(1, Ordering::Relaxed);
                        if pidx >= NPART {
                            break;
                        }
                        let mut pt = Table::new(init_bits, LOGP);
                        for t in refs.iter() {
                            let cap = t.cap();
                            let mask = cap - 1;
                            let per = cap >> LOGP;
                            let start = pidx * per;
                            let end = start + per;
                            let mut i = start;
                            let mut k = 0usize;
                            loop {
                                let s = t.slot(i & mask);
                                if s.cnt == 0 {
                                    if i >= end {
                                        break;
                                    }
                                } else {
                                    let h = Table::slot_hash(s);
                                    if (h >> (64 - LOGP)) as usize == pidx {
                                        if s.k0 != 0 {
                                            pt.add_short(s.k0, s.k1, h, s.cnt);
                                        } else {
                                            pt.add_long(t.long_word(s), h, s.cnt);
                                        }
                                    }
                                }
                                i += 1;
                                k += 1;
                                if k > cap {
                                    break;
                                }
                            }
                        }
                        my_unique += pt.len as u64;
                        // top candidates
                        counts.clear();
                        for j in 0..pt.cap() {
                            let s = pt.slot(j);
                            if s.cnt != 0 {
                                counts.push(s.cnt);
                            }
                        }
                        let cp = if counts.len() > TOPN {
                            let (_, nth, _) = counts.select_nth_unstable_by(TOPN - 1, |a, b| b.cmp(a));
                            *nth
                        } else {
                            0
                        };
                        lower.fetch_max(cp, Ordering::Relaxed);
                        let thr = lower.load(Ordering::Relaxed).max(cp);
                        for j in 0..pt.cap() {
                            let s = pt.slot(j);
                            if s.cnt != 0 && s.cnt >= thr {
                                my_cands.push((s.cnt, pt.word_of(s)));
                            }
                        }
                    }
                    unique_all.fetch_add(my_unique, Ordering::Relaxed);
                    cands.lock().unwrap().extend(my_cands);
                }
                barrier.wait(); if id == 0 && timing { eprintln!("merge done {:?}", t0.elapsed()); }
                // ---- phase 3: free in parallel ----
                let t = tables[id].write().unwrap().take();
                drop(t);
            });
        }
    });

    if timing { eprintln!("threads joined {:?}", t0.elapsed()); }
    let mut cands = cands.into_inner().unwrap();
    if cands.len() > TOPN {
        let mut cs: Vec<u64> = cands.iter().map(|c| c.0).collect();
        let (_, nth, _) = cs.select_nth_unstable_by(TOPN - 1, |a, b| b.cmp(a));
        let g = *nth;
        cands.retain(|c| c.0 >= g);
    }
    cands.sort_unstable_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
    cands.truncate(TOPN);

    let mut out: Vec<u8> = Vec::with_capacity(64 * 1024);
    writeln!(out, "total {}", total_all.load(Ordering::Relaxed)).unwrap();
    writeln!(out, "unique {}", unique_all.load(Ordering::Relaxed)).unwrap();
    for (c, w) in &cands {
        write!(out, "{} ", c).unwrap();
        out.extend_from_slice(w);
        out.push(b'\n');
    }
    let so = std::io::stdout();
    let mut lock = so.lock();
    lock.write_all(&out).unwrap();
    lock.flush().unwrap();
}

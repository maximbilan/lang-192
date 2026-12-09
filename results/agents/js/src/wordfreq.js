'use strict';
const fs = require('fs');
const { Worker, isMainThread, parentPort, workerData } = require('worker_threads');

const K = 1000;
const TWO32 = 4294967296;
const LUT = new Uint8Array(256);
for (let c = 65; c <= 90; c++) LUT[c] = c + 32;
for (let c = 97; c <= 122; c++) LUT[c] = c;

// Move pos forward to a word boundary: words belong to the range they start in.
function adjust(fd, pos, size) {
  if (pos <= 0) return 0;
  if (pos >= size) return size;
  const b = Buffer.allocUnsafe(65536);
  fs.readSync(fd, b, 0, 1, pos - 1);
  if (LUT[b[0]] === 0) return pos;
  while (pos < size) {
    const n = fs.readSync(fd, b, 0, 65536, pos);
    if (n <= 0) return size;
    for (let i = 0; i < n; i++) if (LUT[b[i]] === 0) return pos + i;
    pos += n;
  }
  return size;
}

// Open addressing table, interleaved slots of 4 int32: [hash, len (0 = empty), arenaOff, countLo]
// plus countHi[slot] for counts >= 2^32.
class Table {
  constructor(capPow) {
    this.cap = 1 << capPow;
    this.mask4 = this.cap * 4 - 1;
    this.slots = new Int32Array(this.cap * 4);
    this.hi = new Int32Array(this.cap);
    this.n = 0;
    this.arena = new Uint8Array(1 << 20);
    this.aused = 0;
  }
  grow() {
    const ncap = this.cap * 2, nmask4 = ncap * 4 - 1;
    const ns = new Int32Array(ncap * 4), nh = new Int32Array(ncap);
    const os = this.slots, oh = this.hi, olen = this.cap * 4;
    for (let b = 0; b < olen; b += 4) {
      if (os[b + 1] === 0) continue;
      const h = os[b];
      let x = (h << 2) & nmask4;
      while (ns[x + 1] !== 0) x = (x + 4) & nmask4;
      ns[x] = h; ns[x + 1] = os[b + 1]; ns[x + 2] = os[b + 2]; ns[x + 3] = os[b + 3];
      nh[x >> 2] = oh[b >> 2];
    }
    this.slots = ns;
    this.hi = nh;
    this.cap = ncap;
    this.mask4 = nmask4;
  }
  reserveArena(len) {
    if (this.aused + len > this.arena.length) {
      let nl = this.arena.length * 2;
      while (nl < this.aused + len) nl *= 2;
      const na = new Uint8Array(nl);
      na.set(this.arena.subarray(0, this.aused));
      this.arena = na;
    }
    const o = this.aused;
    this.aused += len;
    return o;
  }
  // new entry at empty slot b; bytes from src (lowercased if requested)
  addNew(b, h, src, s, len, cnt, lowercase) {
    const o = this.reserveArena(len);
    const arena = this.arena;
    if (lowercase) {
      for (let k = 0; k < len; k++) arena[o + k] = LUT[src[s + k]];
    } else if (len < 32) {
      for (let k = 0; k < len; k++) arena[o + k] = src[s + k];
    } else {
      arena.set(src.subarray(s, s + len), o);
    }
    const S = this.slots;
    const lo = cnt % TWO32;
    S[b] = h; S[b + 1] = len; S[b + 2] = o; S[b + 3] = lo;
    this.hi[b >> 2] = (cnt - lo) / TWO32;
    this.n++;
    if (this.n * 2 >= this.cap) this.grow();
  }
}

// Scan buf[0, lim): buf[lim-1] is guaranteed to be a non-letter.
function scanChunk(t, buf, lim) {
  let slots = t.slots, mask4 = t.mask4, hi = t.hi, arena = t.arena;
  let total = 0;
  let i = 0;
  for (;;) {
    let c = buf[i] | 32;
    while ((c - 97) >>> 0 >= 26) { if (++i >= lim) return total; c = buf[i] | 32; }
    const s = i;
    let h = -2128831035;
    do { h = Math.imul(h ^ c, 16777619); c = buf[++i] | 32; } while ((c - 97) >>> 0 < 26);
    const len = i - s;
    h ^= h >>> 16; h = Math.imul(h, 0x7feb352d); h ^= h >>> 15; h = Math.imul(h, 0x846ca68b); h ^= h >>> 16;
    total++;
    let b = (h << 2) & mask4;
    for (;;) {
      const L = slots[b + 1];
      if (L === 0) {
        t.addNew(b, h, buf, s, len, 1, true);
        slots = t.slots; mask4 = t.mask4; hi = t.hi; arena = t.arena;
        break;
      }
      if (L === len && slots[b] === h) {
        const o = slots[b + 2];
        let k = 0;
        while (k < len && arena[o + k] === (buf[s + k] | 32)) k++;
        if (k === len) {
          const v = (slots[b + 3] + 1) | 0;
          slots[b + 3] = v;
          if (v === 0) hi[b >> 2]++;
          break;
        }
      }
      b = (b + 4) & mask4;
    }
  }
}


function countRange(fd, start, end, t) {
  let bufSize = 1 << 20;
  let buf = Buffer.allocUnsafe(bufSize + 8);
  let have = 0;
  let pos = start;
  let total = 0;
  let slots = t.slots, mask4 = t.mask4, hi = t.hi, arena = t.arena;
  const lut = LUT;
  for (;;) {
    let toRead = Math.min(bufSize - have, end - pos);
    while (toRead > 0) {
      const r = fs.readSync(fd, buf, have, toRead, pos);
      if (r <= 0) { pos = end; break; }
      pos += r; have += r; toRead -= r;
    }
    const eof = pos >= end;
    let lim;
    if (eof) {
      buf[have] = 0;
      lim = have + 1;
    } else {
      lim = have;
      while (lim > 0 && lut[buf[lim - 1]] !== 0) lim--;
      if (lim === 0) {
        // a single word fills the buffer: grow it
        const nb = Buffer.allocUnsafe(bufSize * 2 + 8);
        buf.copy(nb, 0, 0, have);
        buf = nb;
        bufSize *= 2;
        continue;
      }
    }
    total += scanChunk(t, buf, lim);
    if (eof) break;
    buf.copyWithin(0, lim, have);
    have -= lim;
  }
  return total;
}

// Serialize entries grouped by partition into a SharedArrayBuffer.
// Layout (int32 words): header[T+1] offsets, then entries [hash, cntLo, cntHi, len, bytes...]
function serialize(t, T) {
  const S = t.slots, hi = t.hi, arena = t.arena, slen = t.cap * 4;
  const psize = new Float64Array(T);
  for (let b = 0; b < slen; b += 4) {
    const len = S[b + 1];
    if (len === 0) continue;
    psize[((S[b] >>> 16) * T) >>> 16] += 4 + ((len + 3) >>> 2);
  }
  const cur = new Float64Array(T);
  let w = T + 1;
  for (let p = 0; p < T; p++) { cur[p] = w; w += psize[p]; }
  const sab = new SharedArrayBuffer(w * 4);
  const I32 = new Int32Array(sab), U8 = new Uint8Array(sab);
  for (let p = 0; p < T; p++) I32[p] = cur[p];
  I32[T] = w;
  for (let b = 0; b < slen; b += 4) {
    const len = S[b + 1];
    if (len === 0) continue;
    const h = S[b];
    const p = ((h >>> 16) * T) >>> 16;
    const x = cur[p];
    I32[x] = h;
    I32[x + 1] = S[b + 3];
    I32[x + 2] = hi[b >> 2];
    I32[x + 3] = len;
    const bo = (x + 4) * 4, o = S[b + 2];
    if (len < 32) {
      for (let k = 0; k < len; k++) U8[bo + k] = arena[o + k];
    } else {
      U8.set(arena.subarray(o, o + len), bo);
    }
    cur[p] = x + 4 + ((len + 3) >>> 2);
  }
  return sab;
}

function mergeInto(t, sab, j) {
  const I32 = new Int32Array(sab), U8 = new Uint8Array(sab);
  let x = I32[j];
  const to = I32[j + 1];
  let slots = t.slots, mask4 = t.mask4, hi = t.hi, arena = t.arena;
  while (x < to) {
    const h = I32[x];
    const c = (I32[x + 1] >>> 0) + (I32[x + 2] >>> 0) * TWO32;
    const len = I32[x + 3];
    const bo = (x + 4) * 4;
    x += 4 + ((len + 3) >>> 2);
    let b = (h << 2) & mask4;
    for (;;) {
      const L = slots[b + 1];
      if (L === 0) {
        t.addNew(b, h, U8, bo, len, c, false);
        slots = t.slots; mask4 = t.mask4; hi = t.hi; arena = t.arena;
        break;
      }
      if (L === len && slots[b] === h) {
        const o = slots[b + 2];
        let k = 0;
        while (k < len && arena[o + k] === U8[bo + k]) k++;
        if (k === len) {
          const cur = (slots[b + 3] >>> 0) + (hi[b >> 2] >>> 0) * TWO32 + c;
          const lo = cur % TWO32;
          slots[b + 3] = lo;
          hi[b >> 2] = (cur - lo) / TWO32;
          break;
        }
      }
      b = (b + 4) & mask4;
    }
  }
}

function cntOf(t, b) {
  return (t.slots[b + 3] >>> 0) + (t.hi[b >> 2] >>> 0) * TWO32;
}

function cmpBytes(t, a, b) {
  const arena = t.arena, S = t.slots;
  const oa = S[a + 2], ob = S[b + 2], la = S[a + 1], lb = S[b + 1];
  const m = la < lb ? la : lb;
  for (let k = 0; k < m; k++) {
    const d = arena[oa + k] - arena[ob + k];
    if (d !== 0) return d;
  }
  return la - lb;
}

// true if slot a ranks after slot b
function worse(t, a, b) {
  const ca = cntOf(t, a), cb = cntOf(t, b);
  if (ca !== cb) return ca < cb;
  return cmpBytes(t, a, b) > 0;
}

function topK(t) {
  const heap = [];
  const S = t.slots, slen = t.cap * 4;
  let minC = 0;
  for (let i = 0; i < slen; i += 4) {
    if (S[i + 1] === 0) continue;
    if (heap.length < K) {
      heap.push(i);
      let c = heap.length - 1;
      while (c > 0) {
        const p = (c - 1) >> 1;
        if (worse(t, heap[c], heap[p])) { const tmp = heap[c]; heap[c] = heap[p]; heap[p] = tmp; c = p; } else break;
      }
      if (heap.length === K) minC = cntOf(t, heap[0]);
    } else {
      const ci = cntOf(t, i);
      if (ci < minC) continue;
      if (!worse(t, heap[0], i)) continue;
      heap[0] = i;
      let c = 0;
      const L = heap.length;
      for (;;) {
        const l = 2 * c + 1, r = l + 1;
        let m = c;
        if (l < L && worse(t, heap[l], heap[m])) m = l;
        if (r < L && worse(t, heap[r], heap[m])) m = r;
        if (m === c) break;
        const tmp = heap[c]; heap[c] = heap[m]; heap[m] = tmp; c = m;
      }
      minC = cntOf(t, heap[0]);
    }
  }
  const arena = t.arena;
  const out = [];
  for (const i of heap) {
    const o = S[i + 2], len = S[i + 1];
    out.push([cntOf(t, i), Buffer.from(arena.buffer, arena.byteOffset + o, len).toString('latin1')]);
  }
  return out;
}

function printResult(total, unique, cands) {
  cands.sort((a, b) => (b[0] - a[0]) || (a[1] < b[1] ? -1 : a[1] > b[1] ? 1 : 0));
  const m = Math.min(K, cands.length);
  const parts = ['total ' + total + '\nunique ' + unique + '\n'];
  for (let i = 0; i < m; i++) parts.push(cands[i][0] + ' ' + cands[i][1] + '\n');
  const out = Buffer.from(parts.join(''), 'latin1');
  let off = 0;
  while (off < out.length) off += fs.writeSync(1, out, off, out.length - off);
}

const T0 = Date.now();
if (isMainThread) {
  const file = process.argv[2];
  const T = Math.max(1, parseInt(process.argv[3], 10) || 1);
  const fd = fs.openSync(file, 'r');
  const size = fs.fstatSync(fd).size;
  if (T === 1) {
    const t = new Table(16);
    const total = countRange(fd, 0, size, t);
    printResult(total, t.n, topK(t));
    process.exit(0);
  }
  const workers = [];
  const sabs = new Array(T);
  let total = 0, unique = 0, p1 = 0, p2 = 0;
  const cands = [];
  for (let j = 0; j < T; j++) {
    if (j === 0 && process.env.WF_TIME) console.error("spawn start", Date.now() - T0);
    const w = new Worker(__filename, { workerData: { file, T, j, size } });
    workers.push(w);
    w.on('message', (msg) => {
      if (msg.type === 1) {
        sabs[j] = msg.sab;
        total += msg.total;
        if (++p1 === T) { if (process.env.WF_TIME) console.error("p1 done", Date.now() - T0); for (const ww of workers) ww.postMessage(sabs); }
      } else {
        unique += msg.unique;
        for (const c of msg.top) cands.push(c);
        if (++p2 === T) {
          if (process.env.WF_TIME) console.error("p2 done", Date.now() - T0); printResult(total, unique, cands);
          process.exit(0);
        }
      }
    });
    w.on('error', (e) => { console.error(e); process.exit(1); });
  }
  if (process.env.WF_TIME) console.error("spawn end", Date.now() - T0);
} else {
  const { file, T, j, size } = workerData;
  const fd = fs.openSync(file, 'r');
  const s = adjust(fd, Math.floor(size * j / T), size);
  const e = adjust(fd, Math.floor(size * (j + 1) / T), size);
  let t = new Table(16);
  const total = s < e ? countRange(fd, s, e, t) : 0;
  const sab = serialize(t, T);
  t = null;
  parentPort.once('message', (all) => {
    const m = new Table(16);
    for (let w = 0; w < T; w++) mergeInto(m, all[w], j);
    parentPort.postMessage({ type: 2, unique: m.n, top: topK(m) });
  });
  parentPort.postMessage({ type: 1, sab, total });
}

package main

import (
	"bufio"
	"bytes"
	"math/bits"
	"os"
	"runtime"
	"runtime/debug"
	"runtime/pprof"
	"sort"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
	"syscall"
	"unsafe"
)

const (
	lo7 = 0x7F7F7F7F7F7F7F7F
	hiB = 0x8080808080808080
	sp  = 0x2020202020202020
	c1  = 0x9E3779B97F4A7C15
	c2  = 0xC2B2AE3D27D4EB4F
	c3  = 0x165667B19E3779F9

	chunkSize = 8 << 20
	topN      = 1000
)

var lenMask = [9]uint64{
	0, 0xFF, 0xFFFF, 0xFFFFFF, 0xFFFFFFFF, 0xFFFFFFFFFF, 0xFFFFFFFFFFFF, 0xFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF,
}

type entry struct {
	k0, k1 uint64
	cnt    uint64
	long   uint64 // 0: short word (len<=16), else index+1 into table.longs
}

type table struct {
	ents  []entry
	mask  uint64
	n     int
	longs [][]byte
	total uint64
	sink  uint64
	sents []sentry // words of 1..8 letters (worker tables only)
	smask uint64
	sn    int
	scratch []byte
	b     batchBuf
}

type sentry struct {
	k0, cnt uint64
}

func newTable(capPow2 int) *table {
	return &table{ents: allocEntries(capPow2), mask: uint64(capPow2 - 1),
		sents: allocSentries(16), smask: 15}
}

func (t *table) sgrow() {
	old := t.sents
	t.sents = allocSentries(len(old) * 2)
	t.smask = uint64(len(t.sents) - 1)
	for i := range old {
		e := &old[i]
		if e.k0 == 0 {
			continue
		}
		j := hash16(e.k0, 0) & t.smask
		for t.sents[j].k0 != 0 {
			j = (j + 1) & t.smask
		}
		t.sents[j] = *e
	}
}

func hash16(k0, k1 uint64) uint64 {
	h := k0*c1 ^ k1*c2
	return h ^ h>>31
}

func load64(b []byte, i int) uint64 {
	return *(*uint64)(unsafe.Add(unsafe.Pointer(unsafe.SliceData(b)), i))
}

// keys of a lowercased word (any length): first 16 bytes zero padded
func keysOf(w []byte) (uint64, uint64) {
	var buf [16]byte
	copy(buf[:], w)
	return load64(buf[:], 0), load64(buf[:], 8)
}

func hashLong(w []byte) uint64 {
	k0, k1 := keysOf(w)
	h := uint64(len(w)) * c3
	i := 16
	for ; i+8 <= len(w); i += 8 {
		h = (h ^ load64(w, i)) * c1
		h ^= h >> 29
	}
	if i < len(w) {
		var buf [8]byte
		copy(buf[:], w[i:])
		h = (h ^ load64(buf[:], 0)) * c1
		h ^= h >> 29
	}
	return hash16(k0^h, k1)
}

func (t *table) hashOf(e *entry) uint64 {
	if e.long != 0 {
		return hashLong(t.longs[e.long-1])
	}
	return hash16(e.k0, e.k1)
}

func (t *table) grow() {
	old := t.ents
	t.ents = allocEntries(len(old) * 2)
	t.mask = uint64(len(t.ents) - 1)
	for i := range old {
		e := &old[i]
		if e.k0 == 0 {
			continue
		}
		j := t.hashOf(e) & t.mask
		for t.ents[j].k0 != 0 {
			j = (j + 1) & t.mask
		}
		t.ents[j] = *e
	}
}

// insert a long word (already lowercased in w; w may be retained)
func (t *table) addLong(w []byte, h uint64, cnt uint64, own bool) {
	k0, k1 := keysOf(w)
	i := h & t.mask
	for {
		e := &t.ents[i]
		if e.k0 == 0 {
			if !own {
				w = append([]byte(nil), w...)
			}
			t.longs = append(t.longs, w)
			*e = entry{k0, k1, cnt, uint64(len(t.longs))}
			t.n++
			if t.n*2 > len(t.ents) {
				t.grow()
			}
			return
		}
		if e.k0 == k0 && e.k1 == k1 && e.long != 0 && bytes.Equal(t.longs[e.long-1], w) {
			e.cnt += cnt
			return
		}
		i = (i + 1) & t.mask
	}
}

func (t *table) addShort(k0, k1, h, cnt uint64) {
	i := h & t.mask
	for {
		e := &t.ents[i]
		if e.k0 == k0 && e.k1 == k1 && e.long == 0 {
			e.cnt += cnt
			return
		}
		if e.k0 == 0 {
			*e = entry{k0, k1, cnt, 0}
			t.n++
			if t.n*2 > len(t.ents) {
				t.grow()
			}
			return
		}
		i = (i + 1) & t.mask
	}
}

//go:noinline
func (t *table) slowWord(data []byte, s, e int) {
	w := t.scratch[:0]
	for i := s; i < e; i++ {
		w = append(w, data[i]|0x20)
	}
	t.scratch = w
	if len(w) <= 16 {
		k0, k1 := keysOf(w)
		t.addShort(k0, k1, hash16(k0, k1), 1)
		return
	}
	t.addLong(w, hashLong(w), 1, false)
}

func letters8(x uint64) uint64 {
	y := (x | sp) & lo7
	a := y + 0x1F1F1F1F1F1F1F1F
	b := y + 0x0505050505050505
	m := (a &^ b) &^ x & hiB
	return (m >> 7) * 0x0102040810204080 >> 56
}

func blockMask(p unsafe.Pointer) uint64 {
	return letters8(*(*uint64)(p)) |
		letters8(*(*uint64)(unsafe.Add(p, 8)))<<8 |
		letters8(*(*uint64)(unsafe.Add(p, 16)))<<16 |
		letters8(*(*uint64)(unsafe.Add(p, 24)))<<24 |
		letters8(*(*uint64)(unsafe.Add(p, 32)))<<32 |
		letters8(*(*uint64)(unsafe.Add(p, 40)))<<40 |
		letters8(*(*uint64)(unsafe.Add(p, 48)))<<48 |
		letters8(*(*uint64)(unsafe.Add(p, 56)))<<56
}

// process data[s:e], where s and e are word boundaries
func (t *table) process(data []byte, s, e int) {
	n := len(data)
	dp := unsafe.Pointer(unsafe.SliceData(data))
	inWord := false
	wordStart := 0
	var prev uint64
	var total uint64
	var tail [64]byte

	b := &t.b
	bn := 0
	sn := 0

	base := s
	for {
		var L uint64
		if base+64 <= e {
			L = blockMask(unsafe.Add(dp, base))
		} else if base < e {
			tail = [64]byte{}
			copy(tail[:], data[base:e])
			L = blockMask(unsafe.Pointer(&tail[0]))
		} else {
			break
		}
		shifted := L<<1 | prev
		starts := L &^ shifted
		ends := ^L & shifted
		prev = L >> 63
		for ends != 0 {
			var ws int
			if inWord {
				ws = wordStart
				inWord = false
			} else {
				ws = base + bits.TrailingZeros64(starts)
				starts &= starts - 1
			}
			we := base + bits.TrailingZeros64(ends)
			ends &= ends - 1
			total++
			l := we - ws
			if l <= 16 && ws+16 <= n {
				p := unsafe.Add(dp, ws)
				k0 := (*(*uint64)(p) | sp) & m0tab[l&31]
				k1 := (*(*uint64)(unsafe.Add(p, 8)) | sp) & m1tab[l&31]
				h := hash16(k0, k1)
				j := bn & (bmax - 1)
				js := sn & (bmax - 1)
				b.k0[j] = k0
				b.k1[j] = k1
				b.h[j] = h
				b.sk[js] = k0
				b.sh[js] = h
				short := int((k1 - 1) >> 63) // k1 never has bit 63 set
				sn += short
				bn += 1 - short
			} else {
				t.slowWord(data, ws, we)
			}
		}
		if starts != 0 {
			inWord = true
			wordStart = base + bits.TrailingZeros64(starts)
		}
		if bn >= bmax-40 || sn >= bmax-40 {
			t.flush(bn, sn)
			sn = 0
			bn = 0
		}
		base += 64
	}
	t.flush(bn, sn)
	if inWord {
		total++
		t.slowWord(data, wordStart, e)
	}
	t.total += total
}

const bmax = 128

type batchBuf struct {
	k0, k1, h, sk, sh [bmax]uint64
}

var m0tab, m1tab [32]uint64

func init() {
	for l := 0; l <= 16; l++ {
		a, b := l, l-8
		if a > 8 {
			a = 8
		}
		if b < 0 {
			b = 0
		}
		m0tab[l] = lenMask[a]
		m1tab[l] = lenMask[b]
	}
}

func (t *table) flush(cnt, scnt int) {
	b := &t.b
	ents := t.ents
	mask := t.mask
	sents := t.sents
	smask := t.smask
	var sink uint64
	for i := 0; i < scnt && i < bmax; i++ {
		sink += sents[b.sh[i]&smask].k0
	}
	for i := 0; i < cnt && i < bmax; i++ {
		sink += ents[b.h[i]&mask].k0
	}
	t.sink += sink
	for i := 0; i < scnt && i < bmax; i++ {
		k0 := b.sk[i]
		j := b.sh[i] & smask
		for {
			en := &sents[j]
			if en.k0 == k0 {
				en.cnt++
				break
			}
			if en.k0 == 0 {
				*en = sentry{k0, 1}
				t.sn++
				if t.sn*2 > len(sents) {
					t.sgrow()
					sents = t.sents
					smask = t.smask
				}
				break
			}
			j = (j + 1) & smask
		}
	}
	for i := 0; i < cnt && i < bmax; i++ {
		k0, k1 := b.k0[i], b.k1[i]
		j := b.h[i] & mask
		for {
			en := &ents[j]
			if en.k0 == k0 && en.k1 == k1 && en.long == 0 {
				en.cnt++
				break
			}
			if en.k0 == 0 {
				*en = entry{k0, k1, 1, 0}
				t.n++
				if t.n*2 > len(ents) {
					t.grow()
					ents = t.ents
					mask = t.mask
				}
				break
			}
			j = (j + 1) & mask
		}
	}
}

func isLetter(c byte) bool {
	c |= 0x20
	return c >= 'a' && c <= 'z'
}

func adjust(data []byte, p int) int {
	n := len(data)
	if p >= n {
		return n
	}
	for p > 0 && p < n && isLetter(data[p-1]) && isLetter(data[p]) {
		p++
	}
	return p
}

type cand struct {
	cnt  uint64
	word []byte
}

func wordOf(e *entry, longs [][]byte) []byte {
	if e.long != 0 {
		return longs[e.long-1]
	}
	var buf [16]byte
	*(*uint64)(unsafe.Pointer(&buf[0])) = e.k0
	*(*uint64)(unsafe.Pointer(&buf[8])) = e.k1
	l := 16
	for l > 0 && buf[l-1] == 0 {
		l--
	}
	return append([]byte(nil), buf[:l]...)
}

// a ranks before b
func better(ac uint64, aw []byte, bc uint64, bw []byte) bool {
	if ac != bc {
		return ac > bc
	}
	return bytes.Compare(aw, bw) < 0
}

func main() {
	debug.SetGCPercent(-1)
	t0 := time.Now()
	dbg := os.Getenv("WF_DBG") != ""
	if len(os.Args) < 3 {
		os.Stderr.WriteString("usage: wordfreq <file> <threads>\n")
		os.Exit(2)
	}
	T, err := strconv.Atoi(os.Args[2])
	if err != nil || T < 1 {
		T = 1
	}
	runtime.GOMAXPROCS(T)
	if pf := os.Getenv("WF_PROF"); pf != "" {
		pfile, _ := os.Create(pf)
		pprof.StartCPUProfile(pfile)
		defer pprof.StopCPUProfile()
	}

	f, err := os.Open(os.Args[1])
	if err != nil {
		os.Stderr.WriteString(err.Error() + "\n")
		os.Exit(1)
	}
	st, err := f.Stat()
	if err != nil {
		os.Stderr.WriteString(err.Error() + "\n")
		os.Exit(1)
	}
	size := int(st.Size())
	out := bufio.NewWriterSize(os.Stdout, 1<<16)
	defer out.Flush()
	if size == 0 {
		out.WriteString("total 0\nunique 0\n")
		return
	}
	useMmap := os.Getenv("WF_MMAP") != ""
	var data []byte
	if useMmap {
		data, err = syscall.Mmap(int(f.Fd()), 0, size, syscall.PROT_READ, syscall.MAP_SHARED)
		if err != nil {
			os.Stderr.WriteString(err.Error() + "\n")
			os.Exit(1)
		}
	}
	csize := chunkSize
	if !useMmap {
		csize = readChunk
	}

	nChunks := (size + csize - 1) / csize
	var next int64
	tables := make([]*table, T)
	var wg sync.WaitGroup

	// phase 1: count
	parts := make([][][]entry, T) // parts[w][p]
	for w := 0; w < T; w++ {
		wg.Add(1)
		go func(w int) {
			defer wg.Done()
			t := newTable(1 << 16)
			t.sents = allocSentries(1 << 16)
			t.smask = 1<<16 - 1
			if useMmap {
				for {
					c := int(atomic.AddInt64(&next, 1) - 1)
					if c >= nChunks {
						break
					}
					s := adjust(data, c*csize)
					e := adjust(data, (c+1)*csize)
					if s < e {
						t.process(data, s, e)
					}
				}
			} else {
				buf := make([]byte, csize+4096)
				for {
					c := int(atomic.AddInt64(&next, 1) - 1)
					if c >= nChunks {
						break
					}
					off := c * csize
					rd := off
					if c > 0 {
						rd = off - 1
					}
					want := off + csize + 64 - rd
					if rd+want > size {
						want = size - rd
					}
					b := buf[:want]
					readFull(f, b, rd)
					e := off + csize - rd
					if e > len(b) {
						e = len(b)
					}
					for {
						for e > 0 && e < len(b) && isLetter(b[e-1]) && isLetter(b[e]) {
							e++
						}
						if e == len(b) && rd+len(b) < size && isLetter(b[e-1]) {
							more := 1 << 16
							if rd+len(b)+more > size {
								more = size - rd - len(b)
							}
							if cap(b) < len(b)+more {
								nb := make([]byte, len(b), 2*(len(b)+more))
								copy(nb, b)
								b = nb
								buf = nb[:cap(nb)]
							}
							old := len(b)
							b = b[:old+more]
							readFull(f, b[old:], rd+old)
							continue
						}
						break
					}
					s := off - rd
					for s > 0 && s < len(b) && isLetter(b[s-1]) && isLetter(b[s]) {
						s++
					}
					if s < e {
						t.process(b, s, e)
					}
				}
			}
			tables[w] = t
			if dbg { os.Stderr.WriteString("w done " + time.Since(t0).String() + " n=" + strconv.Itoa(t.n) + "\n") }
			// partition entries
			pw := make([][]entry, T)
			est := (t.n+t.sn)/T + (t.n+t.sn)/(4*T) + 16
			region := allocEntries(est * T)
			for p := range pw {
				pw[p] = region[p*est : p*est : (p+1)*est]
			}
			for i := range t.sents {
				en := &t.sents[i]
				if en.k0 == 0 {
					continue
				}
				h := hash16(en.k0, 0)
				p := int(((h >> 32) * uint64(T)) >> 32)
				pw[p] = append(pw[p], entry{en.k0, 0, en.cnt, 0})
			}
			for i := range t.ents {
				en := &t.ents[i]
				if en.k0 == 0 {
					continue
				}
				h := t.hashOf(en)
				p := int(((h >> 32) * uint64(T)) >> 32)
				pw[p] = append(pw[p], *en)
			}
			parts[w] = pw
			if dbg { os.Stderr.WriteString("part done " + time.Since(t0).String() + "\n") }
		}(w)
	}
	wg.Wait()
	if dbg { os.Stderr.WriteString("phase1 " + time.Since(t0).String() + "\n") }

	var total uint64
	for _, t := range tables {
		total += t.total
	}

	// phase 2: merge partitions, top-N per partition
	uniq := make([]int, T)
	tops := make([][]cand, T)
	topOf := func(t *table) []cand {
		h := make([]cand, 0, topN)
		// min-heap on "better": root is worst
		worse := func(i, j int) bool { return better(h[j].cnt, h[j].word, h[i].cnt, h[i].word) }
		down := func(i int) {
			n := len(h)
			for {
				l := 2*i + 1
				if l >= n {
					return
				}
				m := l
				if r := l + 1; r < n && worse(r, l) {
					m = r
				}
				if !worse(m, i) {
					return
				}
				h[i], h[m] = h[m], h[i]
				i = m
			}
		}
		up := func(i int) {
			for i > 0 {
				p := (i - 1) / 2
				if !worse(i, p) {
					return
				}
				h[i], h[p] = h[p], h[i]
				i = p
			}
		}
		for i := range t.ents {
			en := &t.ents[i]
			if en.k0 == 0 {
				continue
			}
			if len(h) < topN {
				h = append(h, cand{en.cnt, wordOf(en, t.longs)})
				up(len(h) - 1)
				continue
			}
			if en.cnt < h[0].cnt {
				continue
			}
			w := wordOf(en, t.longs)
			if better(en.cnt, w, h[0].cnt, h[0].word) {
				h[0] = cand{en.cnt, w}
				down(0)
			}
		}
		return h
	}
	if false {
		uniq[0] = tables[0].n
		tops[0] = topOf(tables[0])
	} else {
		for p := 0; p < T; p++ {
			wg.Add(1)
			go func(p int) {
				defer wg.Done()
				sum, mx := 0, 0
				for w := 0; w < T; w++ {
					l := len(parts[w][p])
					sum += l
					if l > mx {
						mx = l
					}
				}
				want := sum / 2
				if mx*3 > want {
					want = mx * 3
				}
				c := 1 << 10
				for c < want {
					c <<= 1
				}
				mt := newTable(c)
				var hb [32]uint64
				for w := 0; w < T; w++ {
					src := tables[w]
					bucket := parts[w][p]
					for len(bucket) > 0 {
						k := len(bucket)
						if k > 32 {
							k = 32
						}
						grp := bucket[:k]
						bucket = bucket[k:]
						ents := mt.ents
						mask := mt.mask
						var sink uint64
						for i := range grp {
							en := &grp[i]
							var h uint64
							if en.long != 0 {
								h = hashLong(src.longs[en.long-1])
							} else {
								h = hash16(en.k0, en.k1)
							}
							hb[i&31] = h
							sink += ents[h&mask].k0
						}
						mt.sink += sink
						for i := range grp {
							en := &grp[i]
							if en.long != 0 {
								mt.addLong(src.longs[en.long-1], hb[i&31], en.cnt, true)
							} else {
								mt.addShort(en.k0, en.k1, hb[i&31], en.cnt)
							}
						}
					}
				}
				uniq[p] = mt.n
				if dbg { os.Stderr.WriteString("merge done " + time.Since(t0).String() + "\n") }
				tops[p] = topOf(mt)
			}(p)
		}
		wg.Wait()
	}

	if dbg { os.Stderr.WriteString("phase2 " + time.Since(t0).String() + "\n") }
	unique := 0
	var all []cand
	for p := 0; p < T; p++ {
		unique += uniq[p]
		all = append(all, tops[p]...)
	}
	sort.Slice(all, func(i, j int) bool {
		return better(all[i].cnt, all[i].word, all[j].cnt, all[j].word)
	})
	if len(all) > topN {
		all = all[:topN]
	}
	buf := make([]byte, 0, 1<<16)
	buf = append(buf, "total "...)
	buf = strconv.AppendUint(buf, total, 10)
	buf = append(buf, "\nunique "...)
	buf = strconv.AppendInt(buf, int64(unique), 10)
	buf = append(buf, '\n')
	out.Write(buf)
	for _, c := range all {
		buf = buf[:0]
		buf = strconv.AppendUint(buf, c.cnt, 10)
		buf = append(buf, ' ')
		buf = append(buf, c.word...)
		buf = append(buf, '\n')
		out.Write(buf)
	}
}

var readChunk = envInt("WF_CHUNK", 1<<18)

func envInt(k string, d int) int {
	if v, err := strconv.Atoi(os.Getenv(k)); err == nil && v > 0 {
		return v
	}
	return d
}

func readFull(f *os.File, b []byte, off int) {
	if _, err := f.ReadAt(b, int64(off)); err != nil {
		os.Stderr.WriteString("read error: " + err.Error() + "\n")
		os.Exit(1)
	}
}

func allocBytes(n int) unsafe.Pointer {
	if n < 1<<21 {
		b := make([]byte, n)
		return unsafe.Pointer(&b[0])
	}
	n = (n + (1<<21 - 1)) &^ (1<<21 - 1)
	b, err := syscall.Mmap(-1, 0, n, syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_PRIVATE|syscall.MAP_ANON)
	if err != nil {
		b2 := make([]byte, n)
		return unsafe.Pointer(&b2[0])
	}
	if os.Getenv("WF_NOHUGE") == "" {
		syscall.Madvise(b, 14) // MADV_HUGEPAGE
	}
	return unsafe.Pointer(&b[0])
}

func allocEntries(n int) []entry {
	return unsafe.Slice((*entry)(allocBytes(n*int(unsafe.Sizeof(entry{})))), n)
}

func allocSentries(n int) []sentry {
	return unsafe.Slice((*sentry)(allocBytes(n*int(unsafe.Sizeof(sentry{})))), n)
}

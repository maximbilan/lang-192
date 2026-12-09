#define _GNU_SOURCE
#include <arm_neon.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#ifndef CH
#define CH (1u << 20) /* phase-1 chunk size */
#endif
#define PB 12         /* partition bits */
#define NPART (1u << PB)
#define TOPK 1000
#define BATCH 128
#ifndef PFW
#define PFW 0
#endif
#define LOW 0x2020202020202020ULL
#define K1 0x9E3779B97F4A7C15ULL
#define K2 0xBF58476D1CE4E5B9ULL
#define HMASK 0xFFFFFFFF00000000ULL

/* hl = (top 32 bits of hash) | (low 32 bits of len)
   w0 = first 8 lowercased bytes, zero padded
   key = NULL for len <= 8, else -> [uint64 len][bytes lowercased, zero padded to 8] */
typedef struct {
  uint64_t hl;
  uint64_t w0;
  uint64_t cnt;
  const uint8_t *key;
} Ent;

typedef struct {
  Ent *e;
  uint64_t cap, limit, n;
  int lg;
} Tab;

typedef struct {
  uint8_t *cur, *end, *chunks;
} Arena;

typedef struct {
  Ent *e;
  int n;
} Heap;

typedef struct {
  int id;
  Tab tab;
  Arena ar;
  uint64_t total;
  uint8_t *buf;
  int np;
  const uint8_t *ps[BATCH + 64];
  uint64_t pl[BATCH + 64];
  /* phase 2 */
  Ent *me;
  uint64_t mcap, mn;
  int mlg;
  uint64_t uniq;
  Heap heap;
  char pad[64];
} W;

static int g_fd;
static uint64_t g_fsize;
static int g_T;
static W *g_w;
static atomic_uint_fast64_t g_next;
static atomic_uint_fast64_t g_npart;

static inline uint64_t ld64(const uint8_t *p) {
  uint64_t v;
  memcpy(&v, p, 8);
  return v;
}

static void *xmalloc(size_t n) {
  void *p = malloc(n);
  if (!p) {
    fprintf(stderr, "oom\n");
    exit(1);
  }
  return p;
}
static void *xcalloc(size_t n, size_t s) {
  void *p = calloc(n, s);
  if (!p) {
    fprintf(stderr, "oom\n");
    exit(1);
  }
  return p;
}

#define HUGE_SZ (2ULL << 20)
static void *zalloc(size_t n) {
  size_t tot = n + 2 * HUGE_SZ;
  uint8_t *p = mmap(NULL, tot, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (p == MAP_FAILED) {
    fprintf(stderr, "oom\n");
    exit(1);
  }
  uint8_t *a = (uint8_t *)(((uintptr_t)p + 16 + HUGE_SZ - 1) & ~(uintptr_t)(HUGE_SZ - 1));
  ((uint64_t *)a)[-2] = (uint64_t)(uintptr_t)p;
  ((uint64_t *)a)[-1] = tot;
  if (n >= HUGE_SZ) madvise(a, n, MADV_HUGEPAGE);
  return a;
}
static void zfree(void *a, size_t n) {
  (void)n;
  munmap((void *)(uintptr_t)((uint64_t *)a)[-2], ((uint64_t *)a)[-1]);
}

static uint8_t *arena_alloc(Arena *a, uint64_t n) {
  if ((uint64_t)(a->end - a->cur) < n) {
    if (n > (1u << 18)) return xmalloc(n);
    uint64_t sz = 1u << 22;
    uint8_t *c = zalloc(sz);
    memcpy(c, &a->chunks, sizeof(uint8_t *));
    a->chunks = c;
    a->cur = c + 8;
    a->end = c + sz;
  }
  uint8_t *r = a->cur;
  a->cur += n;
  return r;
}

static inline uint64_t elen(const Ent *e) {
  return e->key ? ld64(e->key) : (e->hl & 0xFFFFFFFFULL);
}
static inline const uint8_t *ebytes(const Ent *e) {
  return e->key ? e->key + 8 : (const uint8_t *)&e->w0;
}

static inline int eq_lower(const uint8_t *key, const uint8_t *s, uint64_t len) {
  uint64_t i = 0;
  for (; i + 8 <= len; i += 8)
    if (ld64(key + i) != (ld64(s + i) | LOW)) return 0;
  if (i < len) {
    uint64_t m = ~0ULL >> (64 - 8 * (len - i));
    if (ld64(key + i) != ((ld64(s + i) | LOW) & m)) return 0;
  }
  return 1;
}

static void tab_init(Tab *t, int lg) {
  t->lg = lg;
  t->cap = 1ULL << lg;
  t->limit = t->cap + t->cap / 4 + 1024;
  t->n = 0;
  t->e = zalloc(t->limit * sizeof(Ent));
}

static void tab_grow(Tab *t) {
  Tab nt;
  for (int extra = 1;; extra++) {
    tab_init(&nt, t->lg + extra);
    int ok = 1;
    for (uint64_t i = 0; i < t->limit && ok; i++) {
      Ent *e = &t->e[i];
      if (!e->cnt) continue;
      uint64_t j = e->hl >> (64 - nt.lg);
      while (nt.e[j].cnt) {
        j++;
        if (j >= nt.limit) {
          ok = 0;
          break;
        }
      }
      if (ok) nt.e[j] = *e;
    }
    if (ok) break;
    zfree(nt.e, nt.limit * sizeof(Ent));
  }
  nt.n = t->n;
  zfree(t->e, t->limit * sizeof(Ent));
  *t = nt;
}

static __attribute__((noinline)) void insert_new(W *w, Ent *e, uint64_t hl, uint64_t w0,
                                                 const uint8_t *s, uint64_t len) {
  e->hl = hl;
  e->w0 = w0;
  e->cnt = 1;
  if (len <= 8) {
    e->key = NULL;
  } else {
    uint64_t nw = (len + 7) >> 3;
    uint8_t *k = arena_alloc(&w->ar, nw * 8 + 8);
    memcpy(k, &len, 8);
    memset(k + 8 + (nw - 1) * 8, 0, 8);
    for (uint64_t j = 0; j < len; j++) k[8 + j] = s[j] | 0x20;
    e->key = k;
  }
  w->tab.n++;
}

static __attribute__((noinline)) uint64_t hash_long(const uint8_t *s, uint64_t len) {
  uint64_t h = len * K1;
  uint64_t i = 0;
  for (; i + 8 <= len; i += 8) {
    h = (h ^ (ld64(s + i) | LOW)) * K1;
    h ^= h >> 29;
  }
  if (i < len) {
    uint64_t m = ~0ULL >> (64 - 8 * (len - i));
    h = (h ^ ((ld64(s + i) | LOW) & m)) * K1;
  }
  h ^= h >> 31;
  h *= K2;
  h ^= h >> 29;
  return h;
}

static inline void prep(const uint8_t *s, uint64_t len, uint64_t *pw0, uint64_t *ph) {
  uint64_t w0, h;
  if (__builtin_expect(len <= 8, 1)) {
    w0 = (ld64(s) | LOW) & (~0ULL >> (64 - 8 * len));
    h = (w0 ^ (len << 59)) * K1;
    h ^= h >> 32;
    h *= K2;
  } else {
    w0 = ld64(s) | LOW;
    h = hash_long(s, len);
  }
  *pw0 = w0;
  *ph = h;
}

static inline void lookup(W *w, const uint8_t *s, uint64_t len, uint64_t w0, uint64_t h) {
  uint64_t hl = (h & HMASK) | (len & 0xFFFFFFFFULL);
  Tab *t = &w->tab;
  for (;;) {
    uint64_t i = h >> (64 - t->lg);
    for (;;) {
      Ent *e = &t->e[i];
      if (e->hl == hl && e->w0 == w0 &&
          (len <= 8 || (ld64(e->key) == len && eq_lower(e->key + 16, s + 8, len - 8)))) {
        e->cnt++;
        return;
      }
      if (!e->cnt) {
        if ((t->n + 1) * 2 > t->cap || i + 1 >= t->limit) break;
        insert_new(w, e, hl, w0, s, len);
        return;
      }
      i++;
    }
    tab_grow(t);
  }
}

static inline void emit(W *w, const uint8_t *s, uint64_t len) {
  uint64_t w0, h;
  prep(s, len, &w0, &h);
  w->total++;
  lookup(w, s, len, w0, h);
}

static inline void push(W *w, const uint8_t *s, uint64_t len) {
  w->ps[w->np] = s;
  w->pl[w->np] = len;
  w->np++;
}

/* Hash a batch of words and prefetch their slots, then do the lookups:
   overlaps the cache misses of rare words. */
static void flush(W *w) {
  uint64_t hh[BATCH + 64], ww[BATCH + 64];
  int np = w->np;
  Tab *t = &w->tab;
  for (int j = 0; j < np; j++) {
    prep(w->ps[j], w->pl[j], &ww[j], &hh[j]);
    __builtin_prefetch(&t->e[hh[j] >> (64 - t->lg)], PFW);
  }
  for (int j = 0; j < np; j++) lookup(w, w->ps[j], w->pl[j], ww[j], hh[j]);
  w->total += np;
  w->np = 0;
}

static inline uint64_t mask64(const uint8_t *p) {
  static const uint8_t bits[16] = {1, 2, 4, 8, 16, 32, 64, 128,
                                   1, 2, 4, 8, 16, 32, 64, 128};
  const uint8x16_t lo = vdupq_n_u8(0x20), a = vdupq_n_u8('a'),
                   z = vdupq_n_u8(26), bm = vld1q_u8(bits);
  uint8x16_t m0 = vcltq_u8(vsubq_u8(vorrq_u8(vld1q_u8(p), lo), a), z);
  uint8x16_t m1 = vcltq_u8(vsubq_u8(vorrq_u8(vld1q_u8(p + 16), lo), a), z);
  uint8x16_t m2 = vcltq_u8(vsubq_u8(vorrq_u8(vld1q_u8(p + 32), lo), a), z);
  uint8x16_t m3 = vcltq_u8(vsubq_u8(vorrq_u8(vld1q_u8(p + 48), lo), a), z);
  uint8x16_t s0 = vpaddq_u8(vandq_u8(m0, bm), vandq_u8(m1, bm));
  uint8x16_t s1 = vpaddq_u8(vandq_u8(m2, bm), vandq_u8(m3, bm));
  s0 = vpaddq_u8(s0, s1);
  s0 = vpaddq_u8(s0, s0);
  return vgetq_lane_u64(vreinterpretq_u64_u8(s0), 0);
}

static inline int isletter(uint8_t c) { return (uint8_t)((c | 0x20) - 'a') < 26; }

static uint64_t read_at(uint8_t *dst, uint64_t n, uint64_t off) {
  uint64_t got = 0;
  while (got < n) {
    ssize_t r = pread(g_fd, dst + got, n - got, off + got);
    if (r < 0) {
      perror("pread");
      exit(1);
    }
    if (r == 0) break;
    got += r;
  }
  return got;
}

static void long_tail(W *w, const uint8_t *s, uint64_t len0, uint64_t pos) {
  uint64_t cap = len0 + (1u << 16);
  uint8_t *tmp = xmalloc(cap + 64);
  memcpy(tmp, s, len0);
  uint64_t len = len0;
  for (;;) {
    if (cap - len < (1u << 16)) {
      cap *= 2;
      tmp = realloc(tmp, cap + 64);
      if (!tmp) exit(1);
    }
    uint64_t got = read_at(tmp + len, 1u << 16, pos);
    if (got == 0) break;
    uint64_t k = 0;
    while (k < got && isletter(tmp[len + k])) k++;
    len += k;
    if (k < got) break;
    pos += got;
  }
  memset(tmp + len, 0, 16);
  emit(w, tmp, len);
  free(tmp);
}

static void process_chunk(W *w, uint64_t s, uint64_t e) {
  uint64_t n = e - s;
  uint8_t *buf = w->buf;
  uint8_t *data = buf + 1;
  if (s > 0) {
    read_at(buf, n + 1, s - 1);
  } else {
    buf[0] = 0;
    read_at(data, n, 0);
  }
  memset(data + n, 0, 72);
  uint64_t carry = isletter(buf[0]);
  int skip = (int)carry;
  int in = (int)carry;
  uint64_t ws = 0;
  for (uint64_t b = 0; b < n; b += 64) {
    uint64_t m = mask64(data + b);
    uint64_t pm = (m << 1) | carry;
    carry = m >> 63;
    uint64_t starts = m & ~pm, ends = ~m & pm;
    if (n - b < 64) {
      uint64_t lim = (1ULL << (n - b)) - 1;
      starts &= lim;
      ends &= lim;
    }
    if (in && ends) {
      uint64_t en = __builtin_ctzll(ends);
      ends &= ends - 1;
      if (!skip) push(w, data + ws, b + en - ws);
      skip = 0;
      in = 0;
    }
    const uint8_t *base = data + b;
    while (ends) {
      uint64_t s0 = __builtin_ctzll(starts), en = __builtin_ctzll(ends);
      starts &= starts - 1;
      ends &= ends - 1;
      push(w, base + s0, en - s0);
    }
    if (starts) {
      ws = b + __builtin_ctzll(starts);
      in = 1;
    }
    if (w->np >= BATCH) flush(w);
  }
  flush(w);
  if (in && !skip) {
    if (e >= g_fsize)
      emit(w, data + ws, n - ws);
    else
      long_tail(w, data + ws, n - ws, e);
  }
}

static void *phase1(void *arg) {
  W *w = arg;
  int lg = 16;
  uint64_t per = g_fsize / (uint64_t)g_T;
  while (lg < 22 && (1ULL << (lg + 1)) <= per / 512) lg++;
  tab_init(&w->tab, lg);
  w->buf = xmalloc(CH + 256);
  for (;;) {
    uint64_t c = atomic_fetch_add(&g_next, 1);
    uint64_t s = c * CH;
    if (s >= g_fsize) break;
    uint64_t e = s + CH;
    if (e > g_fsize) e = g_fsize;
    process_chunk(w, s, e);
  }
  return NULL;
}

/* ---- phase 2 ---- */

static inline int cmp_rank(const Ent *a, const Ent *b) {
  /* <0 if a ranks before b */
  if (a->cnt != b->cnt) return a->cnt > b->cnt ? -1 : 1;
  uint64_t la = elen(a), lb = elen(b);
  uint64_t l = la < lb ? la : lb;
  int c = memcmp(ebytes(a), ebytes(b), l);
  if (c) return c;
  return la < lb ? -1 : (la > lb);
}

static void heap_push(Heap *hp, const Ent *x) {
  /* min-heap on rank: root is the worst */
  Ent *e = hp->e;
  if (hp->n < TOPK) {
    int i = hp->n++;
    while (i > 0) {
      int p = (i - 1) / 2;
      if (cmp_rank(&e[p], x) > 0) break; /* parent worse: stop */
      e[i] = e[p];
      i = p;
    }
    e[i] = *x;
    return;
  }
  if (cmp_rank(x, &e[0]) >= 0) return;
  int i = 0, n = hp->n;
  for (;;) {
    int l = 2 * i + 1, r = l + 1, m = i;
    const Ent *cur = x;
    if (l < n && cmp_rank(&e[l], cur) > 0) {
      m = l;
      cur = &e[l];
    }
    if (r < n && cmp_rank(&e[r], cur) > 0) {
      m = r;
      cur = &e[r];
    }
    if (m == i) break;
    e[i] = e[m];
    i = m;
  }
  e[i] = *x;
}

static inline uint64_t midx(const Ent *x, int lg) {
  return ((x->hl ^ x->w0) * K1) >> (64 - lg);
}

static void mt_init(W *w, int lg) {
  w->mlg = lg;
  w->mcap = 1ULL << lg;
  w->mn = 0;
  w->me = xcalloc(w->mcap, sizeof(Ent));
}

static void mt_grow(W *w) {
  int lg = w->mlg + 1;
  uint64_t cap = 1ULL << lg;
  Ent *ne = xcalloc(cap, sizeof(Ent));
  for (uint64_t i = 0; i < w->mcap; i++)
    if (w->me[i].cnt) {
      uint64_t j = midx(&w->me[i], lg);
      while (ne[j].cnt) j = (j + 1) & (cap - 1);
      ne[j] = w->me[i];
    }
  free(w->me);
  w->me = ne;
  w->mcap = cap;
  w->mlg = lg;
}

static inline void mt_add(W *w, const Ent *x) {
  uint64_t mask = w->mcap - 1;
  uint64_t i = midx(x, w->mlg);
  for (;;) {
    Ent *e = &w->me[i];
    if (!e->cnt) {
      *e = *x;
      if (++w->mn * 2 > w->mcap) mt_grow(w);
      return;
    }
    if (e->hl == x->hl && e->w0 == x->w0 &&
        (!x->key || (ld64(e->key) == ld64(x->key) &&
                     memcmp(e->key + 8, x->key + 8, ld64(x->key)) == 0))) {
      e->cnt += x->cnt;
      return;
    }
    i = (i + 1) & mask;
  }
}

static void *phase2(void *arg) {
  W *w = arg;
  mt_init(w, 12);
  w->heap.e = xmalloc(sizeof(Ent) * TOPK);
  w->heap.n = 0;
  w->uniq = 0;
  for (;;) {
    uint64_t p = atomic_fetch_add(&g_npart, 1);
    if (p >= NPART) break;
    for (int t = 0; t < g_T; t++) {
      Tab *tb = &g_w[t].tab;
      uint64_t span = tb->cap >> PB;
      uint64_t lo = p * span, hi = lo + span;
      for (uint64_t i = lo; i < tb->limit; i++) {
        const Ent *e = &tb->e[i];
        if (!e->cnt) {
          if (i >= hi) break;
          continue;
        }
        if ((e->hl >> (64 - PB)) == p) mt_add(w, e);
      }
    }
    if (w->mn) {
      for (uint64_t i = 0; i < w->mcap; i++)
        if (w->me[i].cnt) heap_push(&w->heap, &w->me[i]);
      w->uniq += w->mn;
      memset(w->me, 0, w->mcap * sizeof(Ent));
      w->mn = 0;
    }
  }
  return NULL;
}

static void *phase3(void *arg) {
  W *w = arg;
  zfree(w->tab.e, 0);
  uint8_t *c = w->ar.chunks;
  while (c) {
    uint8_t *nx;
    memcpy(&nx, c, sizeof(uint8_t *));
    zfree(c, 0);
    c = nx;
  }
  return NULL;
}

static int cmp_q(const void *a, const void *b) { return cmp_rank(a, b); }

static double now(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec + ts.tv_nsec * 1e-9;
}

int main(int argc, char **argv) {
  if (argc < 3) {
    fprintf(stderr, "usage: %s file threads\n", argv[0]);
    return 2;
  }
  int T = atoi(argv[2]);
  if (T < 1) T = 1;
  int tm = getenv("WF_TIME") != NULL;
  double t0 = now();
  g_T = T;
  g_fd = open(argv[1], O_RDONLY);
  if (g_fd < 0) {
    perror("open");
    return 1;
  }
  struct stat st;
  fstat(g_fd, &st);
  g_fsize = st.st_size;
  g_w = xcalloc(T, sizeof(W));
  pthread_t *th = xmalloc(sizeof(pthread_t) * T);
  for (int i = 0; i < T; i++) {
    g_w[i].id = i;
    pthread_create(&th[i], NULL, phase1, &g_w[i]);
  }
  for (int i = 0; i < T; i++) pthread_join(th[i], NULL);
  double t1 = now();
  for (int i = 0; i < T; i++) pthread_create(&th[i], NULL, phase2, &g_w[i]);
  for (int i = 0; i < T; i++) pthread_join(th[i], NULL);
  double t2 = now();

  uint64_t total = 0, uniq = 0, nc = 0;
  for (int i = 0; i < T; i++) {
    total += g_w[i].total;
    uniq += g_w[i].uniq;
    nc += g_w[i].heap.n;
  }
  Ent *all = xmalloc(sizeof(Ent) * (nc + 1));
  uint64_t k = 0;
  for (int i = 0; i < T; i++) {
    memcpy(all + k, g_w[i].heap.e, sizeof(Ent) * g_w[i].heap.n);
    k += g_w[i].heap.n;
  }
  qsort(all, nc, sizeof(Ent), cmp_q);
  uint64_t outn = nc < TOPK ? nc : TOPK;
  uint64_t bsz = 64;
  for (uint64_t i = 0; i < outn; i++) bsz += elen(&all[i]) + 24;
  char *ob = xmalloc(bsz);
  size_t o = 0;
  o += sprintf(ob + o, "total %llu\nunique %llu\n", (unsigned long long)total,
               (unsigned long long)uniq);
  for (uint64_t i = 0; i < outn; i++) {
    o += sprintf(ob + o, "%llu ", (unsigned long long)all[i].cnt);
    uint64_t l = elen(&all[i]);
    memcpy(ob + o, ebytes(&all[i]), l);
    o += l;
    ob[o++] = '\n';
  }
  fwrite(ob, 1, o, stdout);
  fflush(stdout);
  if (tm) {
    uint64_t tn = 0;
    for (int i = 0; i < T; i++) tn += g_w[i].tab.n;
    fprintf(stderr, "phase1 %.3f phase2 %.3f final %.3f  tabentries %llu\n", t1 - t0,
            t2 - t1, now() - t2, (unsigned long long)tn);
  }
  /* release the big tables in parallel; exit teardown is serial */
  for (int i = 0; i < T; i++) pthread_create(&th[i], NULL, phase3, &g_w[i]);
  for (int i = 0; i < T; i++) pthread_join(th[i], NULL);
  if (tm) fprintf(stderr, "release done %.3f\n", now() - t0);
  _exit(0);
}

#!/usr/bin/env python3
"""Independent second implementation (translate + split), to validate ref/wordfreq.py."""
import collections, sys
table = bytes((b + 32 if 65 <= b <= 90 else b) if (65 <= b <= 90 or 97 <= b <= 122) else 32 for b in range(256))
c = collections.Counter(open(sys.argv[1], "rb").read().translate(table).split())
top = sorted(c.items(), key=lambda kv: (-kv[1], kv[0]))[:1000]
sys.stdout.buffer.write(b"total %d\nunique %d\n" % (sum(c.values()), len(c)) + b"".join(b"%d %s\n" % (n, w) for w, n in top))

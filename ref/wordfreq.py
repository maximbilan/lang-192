#!/usr/bin/env python3
"""Reference implementation of task/SPEC.md. Correctness only, never benchmarked.

usage: wordfreq.py <input-file> [threads]   (threads is ignored)
"""
import collections
import re
import sys

WORD = re.compile(rb"[A-Za-z]+")
NONLETTER = re.compile(rb"[^A-Za-z]")
CHUNK = 1 << 26


def count(path):
    counts = collections.Counter()
    carry = b""
    with open(path, "rb") as f:
        while True:
            block = f.read(CHUNK)
            buf = carry + block
            if not block:
                cut = len(buf)            # end of file: everything is complete
            else:
                # hold back the trailing letters: that word may continue in the next block
                m = NONLETTER.search(buf[::-1])
                cut = len(buf) - m.start() if m else 0
            counts.update(m.group().lower() for m in WORD.finditer(buf, 0, cut))
            carry = buf[cut:]
            if not block:
                return counts


def main():
    counts = count(sys.argv[1])
    out = sys.stdout.buffer
    out.write(b"total %d\n" % sum(counts.values()))
    out.write(b"unique %d\n" % len(counts))
    top = sorted(counts.items(), key=lambda kv: (-kv[1], kv[0]))[:1000]
    out.write(b"".join(b"%d %s\n" % (n, w) for w, n in top))


if __name__ == "__main__":
    main()

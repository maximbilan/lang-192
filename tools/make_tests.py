#!/usr/bin/env python3
"""Generate task/tests/*.txt and their .expected files (from ref/wordfreq.py).

usage: make_tests.py <enwiki-sample.xml>
"""
import pathlib
import random
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
TESTS = ROOT / "task" / "tests"
REF = ROOT / "ref" / "wordfreq.py"


def words(rng, n, lo=1, hi=12):
    letters = b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
    return [bytes(rng.choice(letters) for _ in range(rng.randint(lo, hi))) for _ in range(n)]


def build(sample):
    rng = random.Random(192)
    seps = [b" ", b"\n", b"\t", b", ", b". ", b"--", b"_", b"0", b"42", b"'", b"\x00", b"\xc3\xa9", b"\xff", b"<ref>", b"]]"]
    t = {}
    t["empty"] = b""
    t["hello"] = b"Hello"
    t["case"] = b"The the THE tHe\n"
    t["separators"] = (
        "café naïve 123abc def_ghi x-y don't O'Neil e-mail Zürich ÆON"
        .encode("utf-8") + b" a\x00b\xffc\x80d\x7fe\x01f[[g]]h{{i}}j&quot;k\r\nL"
    )
    t["long-word"] = b"x" * 5_000_000 + b" y " + b"X" * 5_000_000
    ties = words(rng, 1500, 3, 9)
    ties = list(dict.fromkeys(w.lower() for w in ties))
    body = ties * 3
    rng.shuffle(body)
    t["ties"] = b" ".join(body) + b"\n"
    vocab = words(rng, 1_500_000)
    zipf = [vocab[min(int(rng.paretovariate(0.6)) - 1, len(vocab) - 1)] for _ in range(600_000)]
    mixed = vocab + zipf
    rng.shuffle(mixed)
    t["many-unique"] = b"".join(w + rng.choice(seps) for w in mixed)
    t["binary"] = rng.randbytes(4 << 20)
    with open(sample, "rb") as f:
        f.seek(100 << 20)                     # skip the XML header, cut mid-word
        t["wiki-64m"] = f.read(64 << 20)
    return t


def main():
    TESTS.mkdir(parents=True, exist_ok=True)
    for old in TESTS.iterdir():
        old.unlink()
    for name, data in build(sys.argv[1]).items():
        path = TESTS / f"{name}.txt"
        path.write_bytes(data)
        out = subprocess.run([sys.executable, str(REF), str(path)], check=True, capture_output=True).stdout
        (TESTS / f"{name}.expected").write_bytes(out)
        head = out.split(b"\n", 2)
        print(f"{name:12} {len(data):>11,} bytes  {head[0].decode()}  {head[1].decode()}")


if __name__ == "__main__":
    main()

# wordfreq

Count the words in a large text file as fast as possible.

## Interface

```
./build.sh                         # builds your program (may do nothing)
./run.sh <input-file> <threads>    # prints the result to stdout
```

Both scripts are yours to write. `run.sh` must accept any input path and any
thread count from 1 to 192.

## What counts as a word

- A word is a maximal run of ASCII letters `A`–`Z` / `a`–`z`.
- Words are lowercased (ASCII only): `The`, `THE` and `the` are the same word.
- Every other byte separates words: whitespace, digits, punctuation, `_`, `-`,
  NUL, and every byte >= 0x80. So `café` is the word `caf`, and `don't` is the
  two words `don` and `t`.
- The input is arbitrary bytes. It is not guaranteed to be valid UTF-8 and may
  not end with a newline. A word can be any length.

## Output

Exactly this, with `\n` line endings and nothing else on stdout:

```
total <number of words>
unique <number of distinct words>
<count> <word>
<count> <word>
...
```

The `<count> <word>` lines are the 1000 most frequent words, sorted by count
(highest first), ties broken by the word in ascending byte order. If there are
fewer than 1000 distinct words, list them all. An empty input prints
`total 0` and `unique 0`.

Counts on the full input exceed 2^32.

## Threads

Use exactly `<threads>` worker threads or processes for the work. `1` means
single-threaded. The benchmark pins the program to that many CPU cores, so
more workers than `<threads>` only compete for the same cores.

## The benchmark

- **Input:** the English Wikipedia dump (`enwiki-*-pages-articles.xml`, about
  100 GB, raw XML with wiki markup), stored in RAM (tmpfs).
- **Machine:** AWS c8g.48xlarge: 192 Graviton4 cores (Arm Neoverse V2, one
  thread per core), 384 GB RAM, Linux aarch64. Your program may use up to
  200 GB of memory.
- **Score:** wall-clock time of `./run.sh <input> 192`, including process start
  and printing. It is also measured at 1, 2, 4, ... 192 threads. Every run's
  output must be exactly correct.

## Rules

- **Standard library only.** No third-party packages, crates, modules or
  downloads. Use the toolchain installed in this environment (see
  `TOOLCHAINS.md`).
- Work only inside this directory.
- `./check.sh` builds your program and compares its output with the expected
  output for every file in `tests/`, at several thread counts. It must pass.
  `tests/wiki-64m.txt` is a 64 MB slice of the real input.

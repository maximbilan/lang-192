# Brief

Write the program described in `SPEC.md` in **Python (the free-threaded CPython build, without the GIL)**.

- You have 45 minutes: until 19:06 on this machine's clock. At the deadline
  this folder is copied as it is, so keep a version that passes `./check.sh` at
  all times. You decide when you are done; finishing early is fine.
- This folder is on a thin client: you edit files here, but nothing compiles or
  runs here (no compilers are installed). `./remote '<command>'` copies this
  folder to the dev box, runs the command there in the copy, and copies new or
  changed files back; build folders (`target/`, `.build/`, `zig-out/`, ...)
  stay on the dev box. Example: `./remote ./check.sh`.
- The dev box is Linux aarch64 (AWS c8g.8xlarge: 32 Graviton4 cores, 64 GB RAM),
  shared with five other jobs. The benchmark runs on the bigger machine described
  in `SPEC.md`, with the same OS and toolchains.
- Your toolchain is in `TOOLCHAINS.md`. `build.sh` and `run.sh` must use it.
- No internet, no third-party code, standard library only.
- When you are done, write `NOTES.md`: your approach in a few lines.

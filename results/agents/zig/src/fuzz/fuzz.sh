#!/usr/bin/env bash
# compare ./run.sh with a shell reference on random inputs
cd "$(dirname "$0")/.."
export LC_ALL=C
fail=0
for size in 4096 8192 65536 69632 131072 1000000 4194304; do
  for seed in 1 2; do
    f=/tmp/agentzig_fz_${size}_$seed.txt
    # random bytes biased toward letters; end with a letter
    head -c $((size*4)) /dev/urandom | tr '\000-\377' "$(for i in $(seq 16); do printf 'abcAB e.\n0\200tTxyZ'; done)" | head -c $((size-1)) > $f
    printf 'Q' >> $f
    exp=/tmp/agentzig_fz_exp.txt
    words=$(tr -c 'A-Za-z' '\n' < $f | tr 'A-Z' 'a-z' | grep -v '^$' > /tmp/agentzig_fz_words.txt; wc -l < /tmp/agentzig_fz_words.txt)
    uniq_n=$(sort -u /tmp/agentzig_fz_words.txt | wc -l)
    { echo "total $words"; echo "unique $uniq_n"; sort /tmp/agentzig_fz_words.txt | uniq -c | awk '{print $1" "$2}' | sort -k1,1nr -k2,2 | head -1000; } > $exp
    for t in 1 2 5 16 64; do
      if ! ./run.sh $f $t | cmp -s - $exp; then echo "FAIL size=$size seed=$seed t=$t"; fail=1; fi
    done
  done
done
head -4 $exp; echo "fuzz done fail=$fail"

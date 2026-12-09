#!/usr/bin/env bash
# Builds the program, then compares ./run.sh output with tests/*.expected
# at several thread counts. Exit code 0 = every case passed.
set -u
cd "$(dirname "$0")"

if ! ./build.sh; then
  echo "FAIL build.sh"
  exit 1
fi

THREADS=${CHECK_THREADS:-"1 2 3 8 13"}
fail=0 pass=0
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

for input in tests/*.txt; do
  expected="${input%.txt}.expected"
  for t in $THREADS; do
    timeout 300 ./run.sh "$input" "$t" >"$tmp" 2>/dev/null
    code=$?
    if [ "$code" -ne 0 ]; then
      echo "FAIL $input threads=$t (exit code $code)"
      fail=$((fail + 1))
      continue
    fi
    if cmp -s "$tmp" "$expected"; then
      pass=$((pass + 1))
    else
      echo "FAIL $input threads=$t (wrong output; first difference below)"
      diff <(head -c 2000000 "$expected") <(head -c 2000000 "$tmp") | head -n 6 | cut -c 1-200
      fail=$((fail + 1))
    fi
  done
done

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]

#!/usr/bin/env bash
# Unattended run on a benchmark box (run as root with absolute paths; entries already in
# /home/ubuntu/entries). Order: wait for setup → dump into RAM → build → film runs →
# sweep → repeats. A parallel loop copies results to S3 every 5 min; when everything is
# done it saves once more and powers off (the box terminates).
#   overnight.sh BUCKET TAG THREADS FILM_THREADS REPEAT_THREADS
#   e.g. overnight.sh lang192-x c8g192 1,2,4,...,192 192 16,32,...,192
set -uo pipefail
B=$1 TAG=$2 THREADS=$3 FILM=$4 REPEAT=$5
H=/home/ubuntu
L=$H/overnight.log
log() { echo "$(date -u +%H:%M:%S) $*" >> $L; }
export PATH=/usr/local/bin:$PATH

save() {
  aws s3 cp $L s3://$B/results-$TAG/overnight.log --only-show-errors
  for f in sweep.csv bench.log film.log; do [ -f $H/$f ] && aws s3 cp $H/$f s3://$B/results-$TAG/$f --only-show-errors; done
  [ -d $H/film ] && aws s3 sync $H/film s3://$B/results-$TAG/film --only-show-errors
  [ -d /tmp/bench-out ] && aws s3 sync /tmp/bench-out s3://$B/results-$TAG/wrong-outputs --only-show-errors
  for f in $H/build-*.log $H/setup.log; do [ -f $f ] && aws s3 cp $f s3://$B/results-$TAG/logs/ --only-show-errors; done
}
( while true; do sleep 300; save; done ) &
SAVER=$!

log "waiting for setup"
until grep -q 'SETUP-OK\|SETUP-FAILED' $H/setup.log 2>/dev/null; do sleep 5; done
if ! grep -q SETUP-OK $H/setup.log; then log "SETUP FAILED"; save; shutdown -h now; exit 1; fi

log "data"
sudo -u ubuntu bash $H/lang192/infra/bench-box.sh $B data >> $L 2>&1 || { log "DATA FAILED"; save; shutdown -h now; exit 1; }
log "build"
sudo -u ubuntu bash $H/lang192/infra/bench-box.sh $B build >> $L 2>&1
aws s3 cp s3://$B/results/consensus.txt $H/expected.txt --only-show-errors || { log "NO EXPECTED"; save; shutdown -h now; exit 1; }

IN=/mnt/ram/enwiki-20261201-pages-articles.xml
cd /tmp
log "film start"
python3 $H/lang192/bench/film.py --entries /opt/entries --input $IN --expected $H/expected.txt \
  --threads $FILM --out $H/film >> $H/film.log 2>&1
log "sweep start"
python3 $H/lang192/bench/bench.py --entries /opt/entries --input $IN --expected $H/expected.txt \
  --out $H/sweep.csv --threads $THREADS --reps 1 --max-seconds 10800 >> $H/bench.log 2>&1
log "repeats start"
python3 $H/lang192/bench/bench.py --entries /opt/entries --input $IN --expected $H/expected.txt \
  --out $H/sweep.csv --threads $REPEAT --reps 3 --max-seconds 10800 >> $H/bench.log 2>&1
log "ALL DONE"
kill $SAVER
save
echo "finished $(date -u +%H:%M) UTC" | aws s3 cp - s3://$B/results-$TAG/FINISHED.txt
shutdown -h now

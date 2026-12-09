#!/usr/bin/env bash
# Runs on the dev box (as ubuntu, instance role has the bucket). Downloads the pinned
# Wikipedia dump, checks it, stores it in S3, decompresses it and computes the
# reference answer with ref/wordfreq.py (single-threaded Python, ~1 h).
#   prep-data.sh BUCKET
set -euxo pipefail
BUCKET=${1:?bucket}
NAME=enwiki-20261201-pages-articles.xml
URL=https://dumps.wikimedia.your.org/enwiki/20261201/$NAME.bz2   # mirror of dumps.wikimedia.org (26x faster); sha1 below is Wikimedia's
SHA1=70674cf2f08326cfc45fc983355380cc26aa38fc
D=/data
sudo mkdir -p $D && sudo chown ubuntu:ubuntu $D && chmod 750 $D && cd $D   # agents must not read this

if ! command -v aws >/dev/null; then
  curl -fsSL https://awscli.amazonaws.com/awscli-exe-linux-aarch64.zip -o /tmp/awscli.zip
  (cd /tmp && unzip -q -o awscli.zip && sudo ./aws/install)
fi

time curl -fL --retry 10 --retry-delay 10 -C - -o $NAME.bz2 "$URL"
echo "$SHA1  $NAME.bz2" | sha1sum -c
aws s3 cp $NAME.bz2 s3://$BUCKET/$NAME.bz2 --only-show-errors

time lbzip2 -d -k -n 8 $NAME.bz2
ls -l $NAME
sha256sum $NAME | tee $NAME.sha256

time /opt/lang192/bin/python3.15 $HOME/lang192/ref/wordfreq.py $NAME > expected.txt
head -5 expected.txt
aws s3 cp expected.txt s3://$BUCKET/expected.txt --only-show-errors
aws s3 cp $NAME.sha256 s3://$BUCKET/$NAME.sha256 --only-show-errors
echo PREP-OK

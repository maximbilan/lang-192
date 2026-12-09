#!/usr/bin/env bash
# On the benchmark box (as ubuntu), after infra/setup.sh.
#   bench-box.sh BUCKET data       dump from S3 → RAM disk (interleaved across NUMA nodes), checksum
#   bench-box.sh BUCKET expected   fetch the reference answer
#   bench-box.sh BUCKET build      build every entry in ~/entries/<lang> as the unprivileged user "bench"
set -euxo pipefail
BUCKET=${1:?bucket}; STEP=${2:?step}
NAME=enwiki-20261201-pages-articles.xml
if ! command -v aws >/dev/null; then
  curl -fsSL https://awscli.amazonaws.com/awscli-exe-linux-aarch64.zip -o /tmp/awscli.zip
  (cd /tmp && unzip -q -o awscli.zip && sudo ./aws/install)
fi

case $STEP in
data)
  sudo mkdir -p /mnt/ram
  mountpoint -q /mnt/ram || sudo mount -t tmpfs -o size=160G,mpol=interleave,mode=1777 tmpfs /mnt/ram
  if [ ! -f /mnt/ram/$NAME ]; then
    time (aws s3 cp s3://$BUCKET/$NAME.bz2 - | lbzip2 -d -n "$(nproc)" > /mnt/ram/$NAME)
  fi
  aws s3 cp s3://$BUCKET/$NAME.sha256 /tmp/$NAME.sha256 --only-show-errors
  (cd /mnt/ram && sha256sum -c /tmp/$NAME.sha256)
  chmod 444 /mnt/ram/$NAME
  lscpu | grep -E "Model name|^CPU\(s\)|NUMA node"; free -g | head -2
  ;;
expected)
  aws s3 cp s3://$BUCKET/expected.txt ~/expected.txt --only-show-errors
  head -3 ~/expected.txt
  ;;
build)
  id bench >/dev/null 2>&1 || sudo useradd -m -s /bin/bash bench
  sudo rm -rf /opt/entries && sudo cp -r ~/entries /opt/entries && sudo chown -R bench:bench /opt/entries
  for d in /opt/entries/*/; do
    lang=$(basename "$d")
    if sudo -u bench -H bash -c "cd $d && PATH=/opt/lang192/bin:/usr/bin:/bin ./build.sh" > ~/build-$lang.log 2>&1; then
      echo "$lang built"
    else
      echo "$lang BUILD FAILED (see ~/build-$lang.log)"
    fi
  done
  ;;
esac

#!/usr/bin/env bash
# Start the packaged RustGrid binary inside a real Kylin V10 SP1 (10.1) x86_64
# userland, built from the official Kylin archive, and fail unless the window
# comes up. The GitHub runner has no GPU, so this exercises the same software GL
# path a Kylin desktop falls back to when its GPU has no usable Vulkan driver.
#
# Usage: kylin-smoke-test.sh /path/to/RustGrid
set -euo pipefail

BIN=$(readlink -f "${1:?usage: kylin-smoke-test.sh /path/to/RustGrid}")
WORK=${KYLIN_WORK:-/tmp/kylin-smoke-test}
IMAGE=kylin-v10-sp1-smoke:${GITHUB_RUN_ID:-local}
MIRROR=${KYLIN_MIRROR:-http://archive.kylinos.cn/kylin/KYLIN-ALL/}
SUITE=10.1
RUN_SECONDS=${KYLIN_RUN_SECONDS:-120}

mkdir -p "$WORK"
trap 'docker image rm -f "$IMAGE" >/dev/null 2>&1 || true' EXIT

echo "== Unpack a Kylin $SUITE amd64 userland from $MIRROR"
if [ -f "$WORK/rootfs.tar" ]; then
  echo "reusing $WORK/rootfs.tar"
else
docker run --rm --platform linux/amd64 \
  -e MIRROR="$MIRROR" \
  -v "$WORK:/w" \
  -v "$BIN:/RustGrid:ro" \
  ubuntu:20.04 bash -c '
    set -euo pipefail
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
      debootstrap ca-certificates
    # debootstrap ships no script for Kylin'"'"'s suite name; V10 SP1 is the focal base.
    cp /usr/share/debootstrap/scripts/focal /usr/share/debootstrap/scripts/10.1
    debootstrap --arch=amd64 --variant=minbase --no-check-gpg \
      10.1 /kylin "$MIRROR"
    mkdir -p /kylin/opt/rustgrid
    cp /RustGrid /kylin/opt/rustgrid/RustGrid
    chmod 0755 /kylin/opt/rustgrid/RustGrid
    tar -C /kylin -cf /w/rootfs.tar .
  '
fi

docker import --platform linux/amd64 "$WORK/rootfs.tar" "$IMAGE" >/dev/null

echo "== Install the desktop libraries a Kylin GUI app needs"
cat > "$WORK/smoke.sh" <<'EOF'
set -euo pipefail
echo "deb http://archive.kylinos.cn/kylin/KYLIN-ALL/ 10.1 main restricted universe multiverse" \
  > /etc/apt/sources.list
export DEBIAN_FRONTEND=noninteractive
apt-get -o Acquire::AllowInsecureRepositories=true \
        -o Acquire::Check-Valid-Until=false update -qq
# allow-unauthenticated: Kylin's archive key is not in the runner's keyring.
apt-get -o Acquire::AllowInsecureRepositories=true -y -qq \
        --no-install-recommends --allow-unauthenticated install \
  libc6 libgcc-s1 libxkbcommon0 libxkbcommon-x11-0 libxcb1 libxcb-xkb1 \
  libxcb-render0 libxcb-shape0 libxcb-xfixes0 libxcb-sync1 libxcb-shm0 \
  libx11-6 libx11-xcb1 libfontconfig1 libfreetype6 libxcursor1 \
  libvulkan1 libegl1 libgles2 libglvnd0 \
  mesa-vulkan-drivers libgl1-mesa-dri fonts-dejavu-core xvfb xauth

echo "Vulkan ICDs:"; ls /usr/share/vulkan/icd.d/ 2>/dev/null || echo none
echo "DRI drivers:"; ls /usr/lib/x86_64-linux-gnu/dri/ 2>/dev/null | head -20 || echo none

# Every shared library the binary asks for must exist in Kylin.
if ldd /opt/rustgrid/RustGrid | grep -F "not found"; then
  echo "MISSING-LIBS"
  exit 3
fi
ldd /opt/rustgrid/RustGrid

Xvfb :99 -screen 0 1600x1000x24 >/tmp/xvfb.log 2>&1 &
sleep 3
export DISPLAY=:99 RUST_LOG=info HOME=/root
set +e
timeout "$RUN_SECONDS" /opt/rustgrid/RustGrid >/tmp/app.log 2>&1
rc=$?
set -e
echo "EXIT=$rc"
echo "---- renderer ----"
grep -E "GPU adapter|Selected GPU|panicked|No GPU|ERROR" /tmp/app.log || true
echo "---- app log tail ----"
tail -c 4000 /tmp/app.log
EOF

set +e
docker run --rm --platform linux/amd64 \
  -e RUN_SECONDS="$RUN_SECONDS" \
  -v "$WORK/smoke.sh:/smoke.sh:ro" \
  "$IMAGE" bash /smoke.sh 2>&1 | tee "$WORK/smoke.log"
status=${PIPESTATUS[0]}
set -e

if [ "$status" -ne 0 ]; then
  echo "::error::the Kylin smoke test could not run; see the log above"
  exit 1
fi
if ! grep -q '^EXIT=124$' "$WORK/smoke.log"; then
  echo "::error::RustGrid exited on Kylin before the test window closed; see the log above"
  exit 1
fi
if grep -qiE 'panicked|No GPU adapter|MISSING-LIBS' "$WORK/smoke.log"; then
  echo "::error::RustGrid did not reach a renderer on Kylin; see the log above"
  exit 1
fi

echo "OK: RustGrid stayed up on Kylin V10 SP1"

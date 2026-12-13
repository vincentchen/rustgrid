#!/usr/bin/env bash
# Start the packaged RustGrid binary inside a real Kylin V10 SP1 (10.1) x86_64
# userland, built from the official Kylin archive, and fail unless the window
# comes up. The GitHub runner has no GPU, so this exercises the same software GL
# path a Kylin desktop falls back to when its GPU has no usable Vulkan driver.
#
# Usage: kylin-smoke-test.sh /path/to/RustGrid
set -euo pipefail

BIN=$(readlink -f "${1:?usage: kylin-smoke-test.sh /path/to/RustGrid}")
ROOT=${KYLIN_ROOT:-/tmp/kylin-v10-sp1-root}
MIRROR=${KYLIN_MIRROR:-http://archive.kylinos.cn/kylin/KYLIN-ALL/}
SUITE=10.1
# Seconds the app must stay up before the smoke test passes.
RUN_SECONDS=${KYLIN_RUN_SECONDS:-120}

step() { printf '\n== %s\n' "$*"; }

cleanup() {
  sudo umount -R "$ROOT/dev" 2>/dev/null || true
  sudo umount -R "$ROOT/sys" 2>/dev/null || true
  sudo umount -R "$ROOT/proc" 2>/dev/null || true
}
trap cleanup EXIT

step "Install debootstrap"
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq debootstrap

step "Unpack a Kylin $SUITE amd64 userland from $MIRROR"
sudo rm -rf "$ROOT"
# debootstrap ships no script for Kylin's suite name; V10 SP1 is the focal base.
sudo cp -f /usr/share/debootstrap/scripts/focal /usr/share/debootstrap/scripts/$SUITE
if ! sudo debootstrap --foreign --arch=amd64 --variant=minbase --no-check-gpg \
     --components=main,restricted,universe,multiverse \
     "$SUITE" "$ROOT" "$MIRROR"; then
  echo '::error::debootstrap could not download the base system'
  exit 1
fi

# Kylin ships bash's preinst as an ELF binary linked against the target glibc,
# and dpkg runs it while unpacking bash - which can come before libc6 is
# unpacked. Put libc6's loader in place first, otherwise the preinst cannot
# exec, dpkg falls back to /bin/sh and the bootstrap dies on a syntax error.
sudo dpkg-deb -x "$(ls "$ROOT"/var/cache/apt/archives/libc6_*.deb | head -n 1)" "$ROOT"

if ! sudo chroot "$ROOT" /debootstrap/debootstrap --second-stage; then
  echo '::error::debootstrap could not configure the base system; diagnostics follow'
  sudo findmnt -T "$ROOT" || true
  sudo chroot "$ROOT" /bin/true || echo "chroot /bin/true exit: $?"
  sudo file "$ROOT/bin/true" "$ROOT/bin/sh" "$ROOT/lib64/ld-linux-x86-64.so.2" || true
  sudo ls -l "$ROOT/bin/true" "$ROOT/bin/sh" || true
  sudo cat "$ROOT/debootstrap/debootstrap.log" || true
  exit 1
fi

cat <<EOF | sudo tee "$ROOT/etc/apt/sources.list" >/dev/null
deb $MIRROR $SUITE main restricted universe multiverse
EOF

step "Mount pseudo filesystems"
sudo mount -t proc proc "$ROOT/proc"
sudo mount --rbind /dev "$ROOT/dev"
sudo mount --rbind /sys "$ROOT/sys"

step "Install the desktop libraries a Kylin GUI app needs"
# allow-unauthenticated: Kylin's archive key is not in the runner's keyring.
# mesa-vulkan-drivers and libgl1-mesa-dri are what wgpu falls back to.
sudo chroot "$ROOT" bash -c '
  set -euo pipefail
  export DEBIAN_FRONTEND=noninteractive
  apt-get -o Acquire::AllowInsecureRepositories=true \
          -o Acquire::Check-Valid-Until=false update -qq
  apt-get -o Acquire::AllowInsecureRepositories=true -y -qq \
          --no-install-recommends --allow-unauthenticated install \
    libc6 libgcc-s1 libxkbcommon0 libxkbcommon-x11-0 libxcb1 libxcb-xkb1 \
    libxcb-render0 libxcb-shape0 libxcb-xfixes0 libxcb-sync1 libxcb-shm0 \
    libx11-6 libx11-xcb1 libfontconfig1 libfreetype6 libxcursor1 \
    libvulkan1 libegl1 libgles2 libglvnd0 \
    mesa-vulkan-drivers libgl1-mesa-dri fonts-dejavu-core xvfb xauth
  echo "Vulkan ICDs:"; ls /usr/share/vulkan/icd.d/ 2>/dev/null || echo none
  echo "DRI drivers:"; ls /usr/lib/x86_64-linux-gnu/dri/ 2>/dev/null | head -20 || echo none
'

step "Check that every shared library resolves inside Kylin"
sudo install -Dm0755 "$BIN" "$ROOT/opt/rustgrid/RustGrid"
if sudo chroot "$ROOT" ldd /opt/rustgrid/RustGrid | grep -F 'not found'; then
  echo '::error::RustGrid needs libraries this Kylin userland does not provide' >&2
  exit 1
fi
sudo chroot "$ROOT" ldd /opt/rustgrid/RustGrid

step "Start RustGrid under Xvfb for ${RUN_SECONDS}s"
set +e
sudo chroot "$ROOT" env -i HOME=/root DISPLAY=:99 RUST_LOG=info \
  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  bash -c "Xvfb :99 -screen 0 1600x1000x24 >/tmp/xvfb.log 2>&1 & sleep 3; timeout $RUN_SECONDS /opt/rustgrid/RustGrid >/tmp/app.log 2>&1; echo EXIT=\$?; echo '---- renderer ----'; grep -E 'GPU adapter|Selected GPU|panicked|No GPU|ERROR' /tmp/app.log || true; echo '---- app log tail ----'; tail -c 4000 /tmp/app.log" \
  | tee /tmp/kylin-app.log
status=${PIPESTATUS[0]}
set -e

if [ "$status" -ne 0 ]; then
  echo '::error::the smoke test could not run inside Kylin; see the log above' >&2
  exit 1
fi
if ! grep -q '^EXIT=124$' /tmp/kylin-app.log; then
  echo '::error::RustGrid exited on Kylin before the test window closed; see the log above' >&2
  exit 1
fi
if grep -qiE 'panicked|No GPU adapter' /tmp/kylin-app.log; then
  echo '::error::RustGrid did not reach a renderer on Kylin; see the log above' >&2
  exit 1
fi

echo 'OK: RustGrid stayed up on Kylin V10 SP1'

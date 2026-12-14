#!/usr/bin/env bash
# Start the packaged RustGrid binary inside a Kylin desktop V10 SP1 x86_64
# userland (glibc 2.31) and fail unless the window comes up and stays up.
#
# The userland is ghcr.io/distrotwin/kylin:v10sp1-base, a Kylin desktop V10 SP1
# environment bootstrapped from Kylin's public apt archive. The runner has no
# GPU, so this exercises the software GL path a Kylin desktop falls back to when
# its GPU has no usable Vulkan driver.
#
# Usage: kylin-smoke-test.sh /path/to/RustGrid
set -euo pipefail

BIN=$(readlink -f "${1:?usage: kylin-smoke-test.sh /path/to/RustGrid}")
IMAGE=${KYLIN_IMAGE:-ghcr.io/distrotwin/kylin:v10sp1-base}
RUN_SECONDS=${KYLIN_RUN_SECONDS:-120}
TYPE_TEXT=${KYLIN_TYPE_TEXT:-}
USE_IME=${KYLIN_IME:-0}
WORK=${KYLIN_WORK:-$(mktemp -d)}
mkdir -p "$WORK"

docker pull -q --platform linux/amd64 "$IMAGE"

docker run --rm --platform linux/amd64 \
  -v "$BIN:/opt/rustgrid/RustGrid:ro" \
  -v "$WORK:/out" \
  -e RUN_SECONDS="$RUN_SECONDS" \
  -e KYLIN_TYPE_TEXT="$TYPE_TEXT" \
  -e KYLIN_IME="$USE_IME" \
  "$IMAGE" bash -c '
set -uo pipefail
export DEBIAN_FRONTEND=noninteractive
# A stalled connection to the Kylin archive used to hang for minutes; give apt a
# short timeout so it retries on a fresh connection instead.
APT="apt-get -o Acquire::http::Timeout=20 -o Acquire::Retries=6 -o Acquire::Check-Valid-Until=false"
$APT update -qq
$APT install -y -qq --no-install-recommends \
  xvfb xauth fonts-dejavu-core fonts-noto-cjk fonts-noto-mono \
  libxkbcommon0 libxkbcommon-x11-0 libxcb1 libxcb-xkb1 libxcb-render0 \
  libxcb-shape0 libxcb-xfixes0 libxcb-sync1 libxcb-shm0 libx11-6 libx11-xcb1 \
  libfontconfig1 libfreetype6 libxcursor1 libvulkan1 libegl1 libgles2 libglvnd0 \
  mesa-vulkan-drivers libgl1-mesa-dri

echo "glibc: $(ldd --version | head -n 1)"
echo "Vulkan ICDs:"; ls /usr/share/vulkan/icd.d/ 2>/dev/null || echo none
echo "DRI drivers:"; ls /usr/lib/x86_64-linux-gnu/dri/ 2>/dev/null | head -n 20 || echo none

if ldd /opt/rustgrid/RustGrid | grep -F "not found"; then
  : > /out/missing-libs
  exit 0
fi
ldd /opt/rustgrid/RustGrid | tee /out/ldd.txt

Xvfb :99 -screen 0 1600x1000x24 >/tmp/xvfb.log 2>&1 &
sleep 3
export DISPLAY=:99 RUST_LOG=info HOME=/root

if [ -n "${KYLIN_TYPE_TEXT:-}" ]; then
  # Reproduction aid: type text into the app window, the way an IME commit reaches the
  # editor, and check the app survives it.
  $APT install -y -qq --no-install-recommends xdotool xclip >/dev/null
  if [ "${KYLIN_IME:-0}" = 1 ]; then
    # A real input method on the XIM path, as on a Kylin desktop: fcitx with pinyin.
    $APT install -y -qq --no-install-recommends fcitx5 fcitx5-chinese-addons fcitx5-module-xorg dbus-x11 >/dev/null
    export XMODIFIERS=@im=fcitx
    eval "$(dbus-launch --sh-syntax)"
    # The default profile only has the US keyboard layout; put pinyin first.
    mkdir -p /root/.config/fcitx5
    cat > /root/.config/fcitx5/profile <<'PROFILE'
    [Groups/0]
    Name=Default
    Default Layout=us
    DefaultIM=pinyin

    [Groups/0/Items/0]
    Name=keyboard-us
    Layout=

    [Groups/0/Items/1]
    Name=pinyin
    Layout=

    [GroupOrder]
    0=Default
    PROFILE
    fcitx5 -d --replace >/tmp/fcitx.log 2>&1 &
    sleep 10
    pgrep -a fcitx5 || true
    echo "fcitx5-remote: $(fcitx5-remote 2>&1 || true)"
    tail -n 8 /tmp/fcitx.log || true
  fi
  /opt/rustgrid/RustGrid >/tmp/app.log 2>&1 &
  app_pid=$!
  sleep 15
  wid=$(xdotool search --name RustGrid 2>/dev/null | head -n 1 || true)
  echo "typing into window ${wid:-none}: $KYLIN_TYPE_TEXT"
  if [ -n "${wid:-}" ]; then
    # Real (XTEST) events: --window would use XSendEvent, which gpui ignores.
    xdotool windowactivate --sync "$wid" 2>/dev/null || xdotool windowfocus --sync "$wid" 2>/dev/null || true
    # Make sure an editor exists: Ctrl+Q opens a new query tab.
    xdotool key --clearmodifiers ctrl+q 2>/dev/null || true
    sleep 3
    xdotool mousemove --window "$wid" 400 300 click 1 2>/dev/null || true
    sleep 1
    if [ "${KYLIN_IME:-0}" = 1 ]; then
      for key in z h o n g space; do
        xdotool key --clearmodifiers "$key" 2>/dev/null || true
        sleep 1
        if ! kill -0 "$app_pid" 2>/dev/null; then
          echo "app died on key $key"
          break
        fi
      done
    else
      xdotool type --clearmodifiers --delay 80 "$KYLIN_TYPE_TEXT" 2>/dev/null || true
    fi
  fi
  sleep 2
  # Did the text reach an editor? Select all and copy, then read the clipboard.
  if kill -0 "$app_pid" 2>/dev/null && command -v xclip >/dev/null; then
    xdotool key --clearmodifiers ctrl+a 2>/dev/null || true
    sleep 1
    xdotool key --clearmodifiers ctrl+c 2>/dev/null || true
    sleep 2
    echo "editor content: [$(timeout 5 xclip -o -selection clipboard 2>/dev/null | head -c 300)]"
  fi
  sleep 8
  if kill -0 "$app_pid" 2>/dev/null; then
    echo "app survived typing"
    kill "$app_pid" 2>/dev/null || true
    sleep 2
    kill -9 "$app_pid" 2>/dev/null || true
    echo 124 > /out/rc
  else
    wait "$app_pid"
    echo "app died typing, exit $?" > /out/rc
  fi
  grep -E "panicked|thread " /tmp/app.log | head -n 5 || true
  tail -c 4000 /tmp/app.log
  cp /tmp/app.log /out/app.log
  exit 0
fi

timeout "$RUN_SECONDS" /opt/rustgrid/RustGrid >/tmp/app.log 2>&1
echo "$?" > /out/rc
grep -E "GPU adapter|Selected GPU|panicked|No GPU|ERROR|resolves to" /tmp/app.log || true
tail -c 4000 /tmp/app.log
cp /tmp/app.log /out/app.log
exit 0
' || true

if [ -f "$WORK/missing-libs" ]; then
  echo '::error::RustGrid needs shared libraries this Kylin userland does not provide' >&2
  exit 1
fi
rc=$(cat "$WORK/rc" 2>/dev/null || echo 1)
echo "app exit code: $rc (124 = still running when the window closed)"
if [ "$rc" != 124 ]; then
  echo '::error::RustGrid exited on Kylin before the test window closed; see the log above' >&2
  exit 1
fi
if grep -qiE 'panicked|No GPU adapter' "$WORK/app.log"; then
  echo '::error::RustGrid did not reach a renderer on Kylin; see the log above' >&2
  exit 1
fi
if grep -q "failed to resolve font" "$WORK/app.log"; then
  echo '::error::RustGrid could not resolve a font on Kylin; text would be invisible, see the log above' >&2
  exit 1
fi

echo 'OK: RustGrid stayed up on Kylin desktop V10 SP1'

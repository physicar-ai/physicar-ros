#!/usr/bin/env bash
set -euo pipefail

# ═══════════════════════════════════════════════════════════════════════════════
#  Physicar SIM Installer — Ubuntu 26.04
#  Mirrors deploy/install-real.sh pattern but for simulation environment.
#  Works on any Ubuntu 26.04 host (local VM, cloud, etc.)
#
#  Usage:
#    sudo bash /opt/physicar/src/physicar-ros/deploy/install-sim.sh
# ═══════════════════════════════════════════════════════════════════════════════

echo "========== Physicar SIM Setup =========="

export DEBIAN_FRONTEND=noninteractive

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PHYSICAR_ROS_DIR="$(dirname "$SCRIPT_DIR")"
PHYSICAR_WS="$(dirname "$(dirname "$PHYSICAR_ROS_DIR")")"
DEPLOY_DIR="$SCRIPT_DIR/sim"

# ── Helper: wait for apt/dpkg lock ──
wait_for_apt() {
  local max_wait=300 waited=0
  while fuser /var/lib/dpkg/lock-frontend &>/dev/null 2>&1; do
    if [ $waited -ge $max_wait ]; then
      echo "ERROR: dpkg lock held for over ${max_wait}s, aborting."
      exit 1
    fi
    echo "  waiting for dpkg lock (${waited}s)..."
    sleep 5
    waited=$((waited + 5))
  done
}

# ┌─────────────────────────────────────────────────────────────────────────────┐
# │  1. System Packages                                                        │
# └─────────────────────────────────────────────────────────────────────────────┘

echo "[1/7] Installing system packages..."

wait_for_apt
apt-get update -y

wait_for_apt
apt-get install -y \
  curl gnupg2 lsb-release software-properties-common apt-transport-https ca-certificates locales \
  xvfb x11vnc novnc websockify xterm supervisor net-tools \
  jq python3-pip python3-venv ffmpeg gh mpv \
  python3-fastapi python3-uvicorn \
  nginx openbox tint2 feh x11-utils alsa-utils python3-dev \
  fonts-noto fonts-noto-cjk fonts-noto-cjk-extra fonts-noto-color-emoji

# Python bytecode cache -> /opt/physicar/pycache (keeps __pycache__ out of the
# student workspace; persistent so the prebuild image ships it pre-warmed)
echo 'export PYTHONPYCACHEPREFIX=/opt/physicar/pycache' > /etc/profile.d/pycache.sh


# Non-login shells skip profile.d — /etc/environment covers PAM sessions too
grep -q PYTHONPYCACHEPREFIX /etc/environment 2>/dev/null || \
  echo 'PYTHONPYCACHEPREFIX=/opt/physicar/pycache' >> /etc/environment

# noVNC symlink + auto-reconnect patch
[ -d /usr/share/novnc ] && ln -sf vnc_lite.html /usr/share/novnc/index.html
sed -i 's|status("Something went wrong, connection is closed");|status("Reconnecting..."); setTimeout(function(){location.reload();},2000); return;|' /usr/share/novnc/vnc_lite.html 2>/dev/null || true
sed -i 's|status("Disconnected");|status("Reconnecting..."); setTimeout(function(){location.reload();},2000); return;|' /usr/share/novnc/vnc_lite.html 2>/dev/null || true

# code-server — serves `/` on the sim. Installed into the image; supervisord
# starts it on boot.
# deploy/code-server-pin is the single source of truth — bake it here;
# entrypoint.sh converges already-installed sims to the same pin every boot.
CS_PIN=$(tr -d '[:space:]' < "$PHYSICAR_ROS_DIR/deploy/code-server-pin" 2>/dev/null || true)
if ! command -v code-server &>/dev/null; then
  echo "  Installing code-server ${CS_PIN:-latest}..."
  curl -fsSL https://code-server.dev/install.sh | sh -s -- ${CS_PIN:+--version="$CS_PIN"}
  rm -rf /root/.cache/code-server   # the archive it keeps (over 200 MB)
fi

# ── Webview microphone/camera patch ──
# VS Code's webview iframes don't delegate mic/cam permission, which blocks
# getUserMedia in every webview below them (extension panels, app.physicar).
# Append 'microphone; camera' to the webview iframe allow-list in the served
# workbench bundle. Idempotent; re-applied at boot too (entrypoint.sh) since
# a code-server update restores the bundle. localhost is a secure context,
# so getUserMedia works on the local-sim http://localhost access path.
patch_codeserver_webview_media() {
  local cs_bin cs_vscode
  cs_bin=$(readlink -f "$(command -v code-server)" 2>/dev/null) || return 0
  cs_vscode=$(dirname "$cs_bin")/../lib/vscode
  [ -d "$cs_vscode/out" ] || cs_vscode=/usr/lib/code-server/lib/vscode
  [ -d "$cs_vscode/out" ] || { echo "[media-patch] vscode bundle not found"; return 0; }

  # Allow-list patterns per code-server generation (each patched idempotently):
  #  A) legacy literal allow string
  #  B) workbench JS — allow list built as a JS array
  #  C) inner webview iframe (pre/index.html) — allowRules array
  # B and C name only the entries that every version has: 4.151 adds
  # local-network-access by itself, for the browsers that know it.
  local A_OLD='clipboard-read; clipboard-write'
  local A_NEW='clipboard-read; clipboard-write; microphone; camera'
  local B_OLD='"cross-origin-isolated","autoplay"'
  local B_NEW='"cross-origin-isolated","autoplay","microphone","camera"'
  local C_OLD="'cross-origin-isolated;', 'autoplay;'"
  local C_NEW="'cross-origin-isolated;', 'autoplay;', 'microphone;', 'camera;'"
  # there already, also from the pattern of an earlier release
  local B_HAS='"microphone","camera"' C_HAS="'microphone;', 'camera;'"

  local n=0 f changed
  while IFS= read -r f; do
    changed=0
    if grep -qF "$A_OLD" "$f" && ! grep -qF "$A_NEW" "$f"; then
      sed -i "s/$A_OLD/$A_NEW/g" "$f" && changed=1
    fi
    if grep -qF "$B_OLD" "$f" && ! grep -qF "$B_HAS" "$f"; then
      sed -i "s/$B_OLD/$B_NEW/g" "$f" && changed=1
    fi
    if grep -qF "$C_OLD" "$f" && ! grep -qF "$C_HAS" "$f"; then
      sed -i "s|$C_OLD|$C_NEW|g" "$f" && changed=1
    fi
    [ "$changed" = "1" ] && n=$((n+1))
  done < <(grep -rlF -e "$A_OLD" -e "$B_OLD" -e "$C_OLD" "$cs_vscode/out" 2>/dev/null)
  echo "[media-patch] patched $n file(s) under $cs_vscode/out"

  # Silent-failure guard: after patching, at least one file must carry one of
  # the patched allow-lists. If none do, a code-server update changed the
  # pattern shape (it happened at 4.12x already) — warn loudly so it shows up
  # in the boot log instead of mic/cam just silently breaking.
  if ! grep -rqF -e "$A_NEW" -e "$B_HAS" -e "$C_HAS" "$cs_vscode/out" 2>/dev/null; then
    echo "[media-patch] WARNING: no known allow-list pattern found in this code-server version — webview mic/cam will stay blocked until the patterns in this function are updated"
  fi
}
patch_codeserver_webview_media || true

# ── code-server extensions / settings / branding (local & cloud sim) ──
# Mirror the real flow (physicar.sh / install-real.sh) so the sim gets the
# same IDE out of the box.
echo "  Installing code-server extensions..."
for EXT_ID in physicar.physicar-ext ms-python.python ms-python.debugpy ms-toolsai.jupyter redhat.vscode-xml redhat.vscode-yaml formulahendry.code-runner; do
  # Four tries: once, 50 minutes after a release of physicar-ext, Open VSX answered 404 for it and right again a minute later (2026-12-24)
  for try in 1 2 3 4; do
    sudo -u physicar code-server --install-extension "$EXT_ID" && break
    echo "  [ext] WARNING: $EXT_ID install failed (attempt $try/4, open-vsx unreachable?)"
    [ $try = 4 ] || sleep 30
  done
done

# Also clone physicar-ext as a built-in — built-in extensions have no Uninstall
# button in the UI, making a baseline students cannot remove (Disable cannot be blocked by VS Code's design).
# The same-ID extension in the user directory always overrides this copy (boot --force freshness),
# so release freshness is unchanged; this layer activates only in sessions where the user copy was removed.
# entrypoint.sh refreshes the copy at every boot.
CS_VSCODE=$(find /usr/lib /usr/local/lib -path '*code-server*/lib/vscode' -maxdepth 5 -type d 2>/dev/null | head -1)
EXT_USER_DIR=$(ls -d /home/physicar/.local/share/code-server/extensions/physicar.physicar-ext-* 2>/dev/null | sort | tail -1 || true)
[ -n "$EXT_USER_DIR" ] || { echo "ERROR: physicar-ext could not be installed from Open VSX - no image without the panel"; exit 1; }
if [ -n "$CS_VSCODE" ] && [ -n "$EXT_USER_DIR" ]; then
  rm -rf "$CS_VSCODE/extensions/physicar-ext-builtin"
  cp -r "$EXT_USER_DIR" "$CS_VSCODE/extensions/physicar-ext-builtin"
  echo "  [ext] physicar-ext staged as built-in ($(basename "$EXT_USER_DIR"))"
else
  echo "  [ext] WARNING: built-in staging skipped (vscode dir or ext missing)"
fi

# Guard extension (deploy/ext-guard) as a second built-in — re-enables physicar-ext
# in-session when a student clicks Disable (built-ins cannot be uninstalled, and
# VS Code has no "cannot disable" flag). Image-only, never published. Its own id,
# so it never blocks the marketplace update of physicar-ext (entrypoint.sh, which
# also refreshes this copy on a ros tag update).
if [ -n "$CS_VSCODE" ]; then
  rm -rf "$CS_VSCODE/extensions/physicar-ext-guard"
  mkdir -p "$CS_VSCODE/extensions/physicar-ext-guard"
  cp "$SCRIPT_DIR/ext-guard/package.json" "$SCRIPT_DIR/ext-guard/extension.js" \
     "$CS_VSCODE/extensions/physicar-ext-guard/"
  echo "  [ext] physicar-ext-guard staged as built-in"
else
  echo "  [ext] WARNING: physicar-ext-guard staging skipped (vscode dir missing)"
fi

# `code <file>` in the integrated terminal. code-server ships its terminal CLI only under
# its own name (lib/vscode/bin/remote-cli/code-server, prepended to every terminal's
# PATH); VS Code itself also ships it as `code`, and the base image's /usr/local/bin/code
# is a shim that only looks for another `code` in PATH. An update of the code-server
# package leaves the link in place (seen from 4.141 to 4.151).
if [ -n "$CS_VSCODE" ] && [ -f "$CS_VSCODE/bin/remote-cli/code-server" ]; then
  ln -sf code-server "$CS_VSCODE/bin/remote-cli/code"
fi

# user settings — symlink to the repo copy (real pattern: future updates
# take effect without re-running install)
CS_USER_DIR="/home/physicar/.local/share/code-server/User"
sudo -u physicar mkdir -p "$CS_USER_DIR"
# No symlink: user settings saves must work (default updates are handled by the boot merge — entrypoint.sh)
[ -f "$CS_USER_DIR/settings.json" ] && [ ! -L "$CS_USER_DIR/settings.json" ] || {
  rm -f "$CS_USER_DIR/settings.json"
  cp "$DEPLOY_DIR/home/physicar/.local/share/code-server/User/settings.json" "$CS_USER_DIR/settings.json"
  # cp runs as root, so hand ownership to the user — if baked root-owned,
  # code-server (physicar) fails to save settings with EACCES
  chown physicar:physicar "$CS_USER_DIR/settings.json"
}

# branding — same assets/logic as install-real.sh, but the sim installs
# code-server from the deb (/usr/lib), not standalone (/usr/local/lib)
CS_RES=$(find /usr/lib /usr/local/lib -path '*code-server*/lib/vscode/resources/server' -type d 2>/dev/null | head -1)
if [ -n "$CS_RES" ]; then
  cp "$PHYSICAR_ROS_DIR/physicar_webserver/static/favicon.ico" "$CS_RES/favicon.ico"
  cp "$PHYSICAR_ROS_DIR/physicar_webserver/static/img/code-192.png" "$CS_RES/code-192.png"
  cp "$PHYSICAR_ROS_DIR/physicar_webserver/static/img/code-512.png" "$CS_RES/code-512.png"
fi
CS_MEDIA=$(find /usr/lib /usr/local/lib -path '*code-server*/src/browser/media' -type d 2>/dev/null | head -1)
if [ -n "$CS_MEDIA" ]; then
  cp "$PHYSICAR_ROS_DIR/physicar_webserver/static/favicon.ico" "$CS_MEDIA/favicon.ico"
  _B64=$(base64 -w0 "$PHYSICAR_ROS_DIR/physicar_webserver/static/img/code-192.png")
  for _svg in favicon.svg favicon-dark-support.svg; do
    printf '<svg xmlns="http://www.w3.org/2000/svg" width="192" height="192"><image width="192" height="192" href="data:image/png;base64,%s"/></svg>' "$_B64" > "$CS_MEDIA/$_svg"
  done
  for _png in pwa-icon-192.png pwa-icon-maskable-192.png; do
    [ -f "$CS_MEDIA/$_png" ] && cp "$PHYSICAR_ROS_DIR/physicar_webserver/static/img/code-192.png" "$CS_MEDIA/$_png"
  done
  for _png in pwa-icon-512.png pwa-icon-maskable-512.png; do
    [ -f "$CS_MEDIA/$_png" ] && cp "$PHYSICAR_ROS_DIR/physicar_webserver/static/img/code-512.png" "$CS_MEDIA/$_png"
  done
fi
# Workbench titlebar icon (.window-appicon) — CSS points at out/media/code-icon.svg
CS_OUT_MEDIA=$(find /usr/lib /usr/local/lib -path '*code-server*/lib/vscode/out/media' -type d 2>/dev/null | head -1)
if [ -n "$CS_OUT_MEDIA" ] && [ -f "$CS_OUT_MEDIA/code-icon.svg" ]; then
  _B64=$(base64 -w0 "$PHYSICAR_ROS_DIR/physicar_webserver/static/img/code-192.png")
  printf '<svg xmlns="http://www.w3.org/2000/svg" width="192" height="192"><image width="192" height="192" href="data:image/png;base64,%s"/></svg>' "$_B64" > "$CS_OUT_MEDIA/code-icon.svg"
fi

# ┌─────────────────────────────────────────────────────────────────────────────┐
# │  2. ROS 2 Lyrical                                                           │
# └─────────────────────────────────────────────────────────────────────────────┘

echo "[2/7] Installing ROS 2 Lyrical..."

# ROS 2 Lyrical
if [ ! -f /opt/ros/lyrical/setup.bash ]; then
  # one dated snapshot of the ROS repository, not the newest packages (the date and how to move it on: ros-snapshot.sh)
  wait_for_apt
  bash "$SCRIPT_DIR/ros-snapshot.sh"
  wait_for_apt
  apt-get install -y --no-install-recommends \
    ros-lyrical-ros-base \
    ros-lyrical-rmw-cyclonedds-cpp \
    ros-lyrical-rviz2 \
    ros-lyrical-rqt \
    ros-lyrical-rqt-common-plugins \
    ros-lyrical-image-transport \
    ros-lyrical-image-transport-plugins \
    ros-lyrical-cv-bridge \
    ros-lyrical-teleop-twist-keyboard \
    ros-lyrical-tf2-tools \
    ros-lyrical-xacro \
    python3-colcon-common-extensions \
    python3-rosdep \
    ros-lyrical-rosbridge-server \
    ros-lyrical-ros2-control \
    ros-lyrical-ros2-controllers
fi

# SLAM/Nav2
wait_for_apt
apt-get install -y --no-install-recommends \
  ros-lyrical-slam-toolbox \
  ros-lyrical-navigation2 \
  ros-lyrical-nav2-bringup \
  ros-lyrical-nav2-rviz-plugins \
  ros-lyrical-rqt-tf-tree \
  ros-lyrical-rqt-graph \
  ros-lyrical-joy \
  ros-lyrical-camera-info-manager

set +u; source /opt/ros/lyrical/setup.bash; set -u
rosdep init 2>/dev/null || true
sudo -u physicar rosdep update --rosdistro lyrical 2>/dev/null || true

# Lock package versions
apt-mark hold $(dpkg -l | grep -E '^ii  (ros-lyrical|gz-|libgz-)' | awk '{print $2}') 2>/dev/null || true

# ┌─────────────────────────────────────────────────────────────────────────────┐
# │  3. Python Packages                                                        │
# └─────────────────────────────────────────────────────────────────────────────┘

echo "[3/7] Installing Python packages..."

runuser -u physicar -- python3 -m pip config set global.break-system-packages true 2>/dev/null || true

# Pin numpy>=2 (Lyrical cv_bridge is built against numpy 2.x)
mkdir -p /etc/pip
ln -sf "$DEPLOY_DIR/etc/pip/constraints.txt" /etc/pip/constraints.txt
# /etc/pip.conf is pip's global config path; /etc/pip/ is only where the
# constraints file lives. Every pip run (the boot updater's upgrade included)
# then honours the pins, not just the PIP_CONSTRAINT environment below.
ln -sf "$DEPLOY_DIR/etc/pip/pip.conf" /etc/pip.conf
grep -q 'PIP_CONSTRAINT' /etc/environment 2>/dev/null || \
  echo 'PIP_CONSTRAINT=/etc/pip/constraints.txt' >> /etc/environment
export PIP_CONSTRAINT=/etc/pip/constraints.txt
# Exact versions for this build only (deploy/pip-versions.txt, the same file for both
# scripts). pip reads both files named in PIP_CONSTRAINT; later pip runs see only the ranges.
# The value goes through `env`: a variable written on the sudo line itself is replaced by the one sudo reads from
# /etc/environment (the line above), so pip got only the ranges (found in the image build of 2026-12-20, which was stopped for it).
PIP_VERSIONS="$SCRIPT_DIR/pip-versions.txt"

# CPU torch MUST come before ultralytics below: from the default index, ultralytics
# resolves the CUDA torch build and drags in cuda-* wheels a sim host can never use —
# and the later torch request is then already "satisfied" by the CUDA build (observed
# 2026-10-17: torch 2.14.1 + cuda-toolkit on a fresh image). Same order as install-real.sh.
# torchvision comes from the same index in the same step: ultralytics imports it, and a PyPI
# torchvision next to a CPU torch has no matching C++ ops ("operator torchvision::nms does not
# exist", 2026-10-17).
echo "  Installing CPU torch + torchvision..."
sudo -u physicar env PIP_CONSTRAINT="/etc/pip/constraints.txt $PIP_VERSIONS" python3 -m pip install --user \
  'torch~=2.11' torchvision --index-url https://download.pytorch.org/whl/cpu

sudo -u physicar env PIP_CONSTRAINT="/etc/pip/constraints.txt $PIP_VERSIONS" python3 -m pip install --user \
  'physicar~=1.0' \
  'flask~=3.1' \
  'flask-cors~=4.0' \
  'flask-sock~=0.7' \
  'requests~=2.32' \
  'ultralytics~=8.4' \
  'numpy>=2,<3' \
  'opencv-python-headless>=4.10,<5' \
  websockets aiohttp \
  'ddgs~=9.14' \
  python-multipart watchdog pydantic starlette \
  'setuptools>=70,<82'

sudo -u physicar env PIP_CONSTRAINT="/etc/pip/constraints.txt $PIP_VERSIONS" python3 -m pip install --user \
  'onnx>=1.19,<2' \
  'onnxruntime>=1.25,<2' \
  'gymnasium~=1.0' \
  'stable-baselines3~=2.7' \
  'tqdm~=4.69' \
  'rich~=13.7' \
  'shapely~=2.1' \
  'ncnn~=1.0' \
  'ipykernel~=7.3' \
  'ipywidgets~=8.1' \
  'matplotlib~=3.10'

# ── Data libraries + what ultralytics would otherwise pip-install at first use (offline it
# cannot): tracking needs lap, ONNX export onnxslim, NCNN export pnnx at the exact version
# ultralytics checks for. When a newer ultralytics moves that pin, move this one:
# grep -o 'pnnx==[0-9]*' ~/.local/lib/python3.14/site-packages/ultralytics/utils/export/ncnn.py
# pnnx stays out of constraints.txt: ultralytics' own pip run honours it. Same as install-real.sh.
echo "  Installing data libraries (scikit-learn/pandas) and YOLO extras (lap/onnxslim/pnnx)..."
sudo -u physicar env PIP_CONSTRAINT="/etc/pip/constraints.txt $PIP_VERSIONS" python3 -m pip install --user \
  'scikit-learn~=1.10' \
  'scipy~=1.18' \
  'pandas~=3.1' \
  'lap~=0.5' \
  'onnxslim~=0.1' \
  'pnnx==20260526'

# ── Jupyter kernel (PhysiCar AI) ──
# VSCode/code-server spawns Jupyter kernels without a login shell, so the
# stock python3 kernel can't see ROS (no PYTHONPATH; LD_LIBRARY_PATH is
# unfixable from inside a cell — the dynamic linker reads it at process
# start). Register a kernelspec that boots the kernel through `bash -ic`,
# inheriting the exact terminal environment (~/.bashrc).
# The name must NOT look like a default spec: VSCode's Jupyter extension
# hides any spec named /^python\d*/ as "auto-generated" (isDefaultKernelSpec).
# Notebooks auto-bind via metadata kernelspec name = 'physicar-ai'; the raw
# interpreter kernel is hidden via jupyter.kernels.excludePythonEnvironments
# in the deployed code-server settings.json.
KSPEC_DIR=/home/physicar/.local/share/jupyter/kernels/physicar-ai
sudo -u physicar mkdir -p "$KSPEC_DIR"
sudo -u physicar cp "$SCRIPT_DIR/jupyter-kernel.json" "$KSPEC_DIR/kernel.json"

# ┌─────────────────────────────────────────────────────────────────────────────┐
# │  4. Config Deployment (symlinks)                                           │
# └─────────────────────────────────────────────────────────────────────────────┘

echo "[4/7] Deploying config files..."

# Openbox / tint2
mkdir -p /etc/xdg/openbox /home/physicar/.config/tint2
ln -sf "$DEPLOY_DIR/etc/xdg/openbox/rc.xml" /etc/xdg/openbox/rc.xml
ln -sf "$DEPLOY_DIR/home/physicar/.config/tint2/tint2rc" /home/physicar/.config/tint2/tint2rc
chown -R physicar:physicar /home/physicar/.config

# Nginx
rm -f /etc/nginx/sites-enabled/default
ln -sf "$DEPLOY_DIR/etc/nginx/sites-available/physicar" /etc/nginx/sites-available/physicar
ln -sf /etc/nginx/sites-available/physicar /etc/nginx/sites-enabled/physicar
# Origin gate include (static; `include`s /tmp/pc-gate.map, which entrypoint.sh
# fills from $PHYSICAR_ORIGIN_GATE_SECRET on boot — blocks gateway-bypass access).
# Drop the pre-rename symlink first — leaving both makes nginx fail with
# "map_hash_bucket_size directive is duplicate" (upgrade-in-place images).
rm -f /etc/nginx/conf.d/pc-gate.conf
ln -sf "$DEPLOY_DIR/etc/nginx/conf.d/zz-pc-gate.conf" /etc/nginx/conf.d/zz-pc-gate.conf
# Inactive gate map so nginx can load now (entrypoint.sh recreates it on boot).
printf 'default "pass";\n' > /tmp/pc-gate.map
# Root (/) snippet so nginx can load now — entrypoint.sh rewrites it on boot
# (root-code.conf). Copied, not symlinked: fs.protected_symlinks blocks
# cross-owner symlinks in sticky /tmp.
cp -f "$DEPLOY_DIR/etc/nginx/root-code.conf" /tmp/pc-root.conf

# supervisord log directory
mkdir -p /var/log/supervisor
chown -R physicar:physicar /var/log/supervisor

# Script permissions
chmod +x "$DEPLOY_DIR/physicar.sh"

# ┌─────────────────────────────────────────────────────────────────────────────┐
# │  5. Workspace Setup                                                        │
# └─────────────────────────────────────────────────────────────────────────────┘

echo "[5/7] Workspace setup..."

# /opt/physicar/userdata .env (same path as real)
mkdir -p "$PHYSICAR_WS/userdata"
echo "SIM=true" | tee "$PHYSICAR_WS/userdata/.env" > /dev/null
# Own the whole userdata dir (not just .env) — supervisord runs the `physicar`
# program as the physicar user and writes physicar.log here; a root-owned dir
# causes EACCES and the program fails to spawn (FATAL).
chown -R physicar:physicar "$PHYSICAR_WS/userdata"

# COLCON_IGNORE for real-only packages
touch "$PHYSICAR_ROS_DIR/physicar_camera/COLCON_IGNORE" 2>/dev/null || true
touch "$PHYSICAR_ROS_DIR/physicar_lidar/COLCON_IGNORE" 2>/dev/null || true

# Symlink ~/physicar-ros for convenience
sudo -u physicar ln -sfn "$PHYSICAR_ROS_DIR" /home/physicar/physicar-ros

# git safe directories
sudo -u physicar git config --global --replace-all safe.directory "$PHYSICAR_ROS_DIR" "^$PHYSICAR_ROS_DIR\$"

# ┌─────────────────────────────────────────────────────────────────────────────┐
# │  6. Bashrc + Build                                                         │
# └─────────────────────────────────────────────────────────────────────────────┘

echo "[6/7] Bashrc + initial build..."

# Append bashrc (idempotent)
# Source the repo file directly (not a copy): env changes shipped in future
# updates take effect on the next shell without re-running install.
if ! grep -qF "deploy/sim/bashrc-append" /home/physicar/.bashrc 2>/dev/null; then
  cat >> /home/physicar/.bashrc <<'__BASHRC_HOOK__'

# physicar-ros environment
. /opt/physicar/src/physicar-ros/deploy/sim/bashrc-append
__BASHRC_HOOK__
fi

# Allow nginx (www-data) to traverse /home/physicar
chmod o+x /home/physicar

# sudoers
echo 'physicar ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/physicar
chmod 440 /etc/sudoers.d/physicar

# Initial colcon build — with the SAME build type as updater.sh (safe_build). An image built without it
# had every package recompiled by the first update (1 min 40 s measured 2026-12-02; 5 s once the cache
# already holds the build type), during which the App shows nothing.
sudo -u physicar bash -c 'set +u; source /opt/ros/lyrical/setup.bash; set -u; cd '"$PHYSICAR_WS"' && colcon build --symlink-install --cmake-args -DCMAKE_BUILD_TYPE=Release'
rm -rf "$PHYSICAR_WS/log"
# Stamp the revision this install/ was built from — physicar.sh (verify_install) compares it with the
# checkout at boot and rebuilds when it differs or is missing: without the stamp every new simulator
# ran one extra build on its first boot (as install-real.sh already does).
# (written AS physicar: the boot script rewrites this file as that user after a self-heal build)
sudo -u physicar bash -c 'git -C "$1" rev-parse HEAD > "$2/install/.physicar-head"' _ "$PHYSICAR_ROS_DIR" "$PHYSICAR_WS"

# ┌─────────────────────────────────────────────────────────────────────────────┐
# │  7. Cleanup                                                                │
# └─────────────────────────────────────────────────────────────────────────────┘

echo "[7/7] Cleanup..."

# Pre-warm the Python bytecode cache into the image so first boot doesn't pay
# the compile cost (webserver import stacks). Errors are non-fatal —
# anything skipped just compiles lazily at runtime as before.
export PYTHONPYCACHEPREFIX=/opt/physicar/pycache
python3 -m compileall -qq -j0 \
  /opt/ros/lyrical/lib/python3.14/site-packages \
  /usr/lib/python3/dist-packages \
  /usr/local/lib/python3.14/dist-packages \
  /opt/physicar/src 2>/dev/null || true
chown -R physicar:physicar /opt/physicar/pycache 2>/dev/null || true

apt-get clean
rm -rf /var/lib/apt/lists/*

echo ""
echo "=========================================="
echo "      Physicar SIM Setup Complete        "
echo "=========================================="
echo ""

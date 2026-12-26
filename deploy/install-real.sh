#!/usr/bin/env bash
set -euo pipefail

# Verify physicar user exists
if ! id -u physicar &>/dev/null; then
  echo "ERROR: 'physicar' user not found. Create it first:"
  echo "  sudo adduser physicar && sudo usermod -aG sudo physicar"
  exit 1
fi

echo "========== Physicar Host Setup =========="

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PHYSICAR_ROS_DIR="$(dirname "$SCRIPT_DIR")"
PHYSICAR_WS="$(dirname "$(dirname "$PHYSICAR_ROS_DIR")")"
DEPLOY_DIR="$SCRIPT_DIR/real"

# ── Helper: wait for apt/dpkg lock before running apt commands ──
# On a fresh card Ubuntu installs its own updates as soon as the clock is right
# and holds the lock while it does (145 packages, 12 minutes measured).
wait_for_apt() {
  local max_wait=1800 waited=0
  while fuser /var/lib/dpkg/lock-frontend &>/dev/null 2>&1; do
    if [ $waited -ge $max_wait ]; then
      echo "ERROR: dpkg lock held for over ${max_wait}s, aborting."
      exit 1
    fi
    [ $((waited % 30)) -eq 0 ] && echo "  waiting for dpkg lock (${waited}s)..."
    sleep 5
    waited=$((waited + 5))
  done
}

# ┌─────────────────────────────────────────────────────────────────────────────┐
# │  1. System Configuration                                                   │
# └─────────────────────────────────────────────────────────────────────────────┘

echo "[1/7] System configuration..."

# Limit journald log size (protect SD card lifespan)
sed -i 's/^#SystemMaxUse=.*/SystemMaxUse=50M/' /etc/systemd/journald.conf

# Kernel UDP buffers for DDS. The boot-time SEDP burst of 13+ localhost
# participants overflows the 208KB default (UdpRcvbufErrors) and endpoints
# never match — topics look alive but carry no data.
tee /etc/sysctl.d/99-physicar-dds.conf >/dev/null <<'__SYSCTL__'
net.core.rmem_max=16777216
net.core.rmem_default=4194304
net.core.wmem_max=16777216
__SYSCTL__
sysctl --system >/dev/null 2>&1 || true

# ── Deploy config files ──

ln -sf "$DEPLOY_DIR/etc/security/pwquality.conf" /etc/security/pwquality.conf

mkdir -p /etc/X11/xorg.conf.d

ln -sf "$DEPLOY_DIR/etc/X11/Xwrapper.config" /etc/X11/Xwrapper.config
ln -sf "$DEPLOY_DIR/etc/X11/xorg.conf.d/10-no-dpms.conf" /etc/X11/xorg.conf.d/10-no-dpms.conf

ln -sf "$DEPLOY_DIR/etc/udev/rules.d/99-physicar.rules" /etc/udev/rules.d/99-physicar.rules

# Keep the hotspot's virtual interface named ap0 (udev's 26.04 naming scheme
# renames it to wld0 otherwise — see the .link file). Read by systemd-udevd,
# not networkd, so it works with networkd masked.
mkdir -p /etc/systemd/network
ln -sf "$DEPLOY_DIR/etc/systemd/network/80-physicar-ap.link" /etc/systemd/network/80-physicar-ap.link

# Option of the onboard Wi-Fi driver: no channel survey after a search (it stops every name lookup for seconds, see the file)
ln -sf "$DEPLOY_DIR/etc/modprobe.d/physicar-wifi.conf" /etc/modprobe.d/physicar-wifi.conf

# Time sync on an RTC-less board with 26.04's NTS-only pools (see the file).
# chronyd's AppArmor profile cannot read a symlink into /opt, so this is a copy;
# physicar.sh refreshes it at boot when the repo copy changes.
install -D -m 644 -o root -g root "$DEPLOY_DIR/etc/chrony/conf.d/physicar.conf" /etc/chrony/conf.d/physicar.conf
systemctl try-restart chrony 2>/dev/null || true

# USB modeswitch configs
# Written inline (not shipped as a file) because the config name is "VID:PID"
# and the colon is an invalid filename character on Windows, which breaks
# extraction of the repo ZIP.
mkdir -p /etc/usb_modeswitch.d
cat > "/etc/usb_modeswitch.d/0bda:1a2b" <<'EOF'
# Realtek USB WiFi Adapter — eject mass storage mode
StandardEject=1
EOF

udevadm control --reload-rules
udevadm trigger

# Disable display overscan
if ! grep -q "disable_overscan=1" /boot/firmware/config.txt 2>/dev/null; then
  echo "disable_overscan=1" | tee -a /boot/firmware/config.txt
fi

# ── Hardware PWM for steering + speed ──
# RPi5 RP1: the stock device-tree ships with pwm@98000 disabled.
# This overlay enables it and muxes two header pins:
#   GPIO12 (board pin 32) alt0 = PWM0 ch0 → steering servo
#   GPIO13 (board pin 33) alt0 = PWM0 ch1 → ESC speed
# 26.04 boots A/B slots (piboot-try): config.txt sets os_prefix=current/ (new/
# under tryboot) and the firmware reads overlays from <slot>/overlays/, there is
# no /boot/firmware/overlays. flash-kernel rebuilds a slot from
# /etc/flash-kernel/dtbs + the kernel's device-tree dir, so the compiled overlay
# lives there and is copied into the slots that already exist.
_DTBO=/etc/flash-kernel/dtbs/overlays/pwm0-gpio13.dtbo
mkdir -p "$(dirname "$_DTBO")"
dtc -@ -I dts -O dtb -o "$_DTBO" "$DEPLOY_DIR/boot/firmware/overlays/pwm0-gpio13.dts"
for _slot in /boot/firmware/current /boot/firmware/new; do
  if [ -d "$_slot/overlays" ]; then cp "$_DTBO" "$_slot/overlays/"; fi
done
if ! grep -q "dtoverlay=pwm0-gpio13" /boot/firmware/config.txt 2>/dev/null; then
  echo -e "\n# Hardware PWM0: steering (GPIO12) + speed (GPIO13)" \
    | tee -a /boot/firmware/config.txt
  echo "dtoverlay=pwm0-gpio13" | tee -a /boot/firmware/config.txt
fi

# ── DSI touch display: load the overlay the bootloader detected, explicitly ──
# With display_auto_detect=1 the Pi 5 bootloader asks the display's MCU (I2C
# 0x45) on every boot and silently loads no overlay when it does not answer.
# The MCU keeps its state across a warm reboot and the 7.0 kernel's attiny
# shutdown hook can leave it unresponsive, so after a reboot the kiosk screen
# stayed black until a power cycle (raspberrypi/linux#6341; measured
# 2026-10-18). The kernel driver needs no probe, so pin the overlay the
# bootloader found at install time and stop asking.
_DSI_OVERLAY=$(vclog --msg 2>/dev/null | sed -n "s/.*Loaded overlay '\(vc4-kms-dsi-[^']*\)'.*/\1/p" | head -1)
if [ -n "$_DSI_OVERLAY" ]; then
  sed -i 's/^display_auto_detect=1/display_auto_detect=0/' /boot/firmware/config.txt
  if ! grep -q "^dtoverlay=$_DSI_OVERLAY" /boot/firmware/config.txt 2>/dev/null; then
    printf '\n# DSI touch display: the overlay the bootloader detected at install, loaded\n# explicitly (its I2C probe fails after a warm reboot)\ndtoverlay=%s\n' "$_DSI_OVERLAY" \
      | tee -a /boot/firmware/config.txt
  fi
else
  echo "  no DSI display detected by the bootloader at install - display_auto_detect stays on"
fi

# ┌─────────────────────────────────────────────────────────────────────────────┐
# │  2. Package Installation                                                   │
# └─────────────────────────────────────────────────────────────────────────────┘

echo "[2/7] Installing packages..."

# ── Disable automatic updates (ensure post-release stability) ──
systemctl stop unattended-upgrades 2>/dev/null || true
systemctl disable unattended-upgrades 2>/dev/null || true
systemctl disable --now apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
systemctl mask apt-daily.service apt-daily-upgrade.service 2>/dev/null || true

tee /etc/apt/apt.conf.d/10physicar-no-autoupdate >/dev/null < "$DEPLOY_DIR/etc/apt/apt.conf.d/10physicar-no-autoupdate"
[ -f /etc/apt/apt.conf.d/20auto-upgrades ] && \
  mv /etc/apt/apt.conf.d/20auto-upgrades /etc/apt/apt.conf.d/20auto-upgrades.disabled || true

# Block snap automatic refresh
snap set system refresh.hold="forever" 2>/dev/null || true
snap refresh --hold 2>/dev/null || true

# Add resolute-updates repo (prevent version mismatch with pre-installed packages)
if ! grep -q 'resolute-updates' /etc/apt/sources.list.d/ubuntu.sources 2>/dev/null; then
  cat >> /etc/apt/sources.list.d/ubuntu.sources <<'__NOBLE_UPDATES__'

Types: deb
URIs: http://ports.ubuntu.com/ubuntu-ports/
Suites: resolute-updates
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
__NOBLE_UPDATES__
fi

wait_for_apt
apt-get update -y
apt-get remove -y unattended-upgrades needrestart 2>/dev/null || true
# 26.04 ships the Rust coreutils; the -updates build carries its security fixes (the image is frozen afterwards)
apt-get install -y --only-upgrade rust-coreutils 2>/dev/null || true
# Pi 5 boots 26.04 only with a bootloader dated 2025-02-11 or later (Ubuntu release notes)
apt-get install -y rpi-eeprom && rpi-eeprom-update -a || true

# ── Kernel upgrade (do this BEFORE installing DKMS modules) ──
# Upgrade kernel+headers first so DKMS builds target the new kernel.
wait_for_apt
apt-get install -y linux-image-raspi linux-headers-raspi
NEW_KVER=$(ls /lib/modules/ | sort -V | tail -1)
echo "  Kernel target: $NEW_KVER (running: $(uname -r))"

wait_for_apt
apt-get install -y \
  openssh-server net-tools iw network-manager \
  bluez bluez-tools \
  dkms git \
  ca-certificates curl jq avahi-daemon \
  xorg xinit unclutter-xfixes feh mesa-utils \
  fonts-noto fonts-noto-cjk fonts-noto-cjk-extra fonts-noto-color-emoji \
  nginx openssl \
  xvfb x11vnc novnc openbox tint2 x11-utils xterm \
  i2c-tools libi2c-dev v4l-utils \
  alsa-utils mpv \
  ffmpeg \
  gpiod python3-libgpiod libgpiod-dev \
  python3-fastapi python3-uvicorn \
  pkg-config libcamera-dev \
  parted pigz pv exfatprogs wget

# Python bytecode cache -> /opt/physicar/pycache (keeps __pycache__ out of the
# student workspace; persistent so boots don't re-pay the compile cost)
echo 'export PYTHONPYCACHEPREFIX=/opt/physicar/pycache' > /etc/profile.d/pycache.sh


# Non-login shells skip profile.d — /etc/environment covers PAM sessions too
grep -q PYTHONPYCACHEPREFIX /etc/environment 2>/dev/null || \
  echo 'PYTHONPYCACHEPREFIX=/opt/physicar/pycache' >> /etc/environment
mkdir -p /opt/physicar/pycache && chown physicar:physicar /opt/physicar/pycache

# ── PiShrink: shrink SD card images (used by create-real-image.sh) ──
# v26.03.16, by its commit: later versions enlarge the card at the first boot in another way
# (not tried on our image).
if [ ! -x /usr/local/bin/pishrink.sh ]; then
  wget -qO /usr/local/bin/pishrink.sh \
    https://raw.githubusercontent.com/Drewsif/PiShrink/a5f9463c01607ab07402c7e75c9cfd4bb3a0e886/pishrink.sh
  chmod +x /usr/local/bin/pishrink.sh
fi

# ── VirtualGL: forward GPU rendering to noVNC (:1) ──
# Xvfb(:1) renders with llvmpipe (CPU), making 3D apps like rviz2 slow.
# VirtualGL borrows the V3D GPU on Xorg(:0) and sends pixels to :1.
# Auto-enabled via LD_PRELOAD in bashrc-append and physicar.sh — no manual vglrun needed.
VGL_VER="3.1.4"
if ! dpkg -s virtualgl &>/dev/null; then
  curl -fLo /tmp/virtualgl_${VGL_VER}_arm64.deb \
    "https://github.com/VirtualGL/virtualgl/releases/download/${VGL_VER}/virtualgl_${VGL_VER}_arm64.deb"
  dpkg -i /tmp/virtualgl_${VGL_VER}_arm64.deb
  rm -f /tmp/virtualgl_${VGL_VER}_arm64.deb
fi

# Enable Bluetooth daemon (RPi5 onboard BCM chip)
systemctl enable --now bluetooth 2>/dev/null || true

# ── xpadneo: Xbox One/Series controller BLE-HID driver ──
# Build for the newest installed kernel (NEW_KVER), which is what boots after the
# reboot. NOTE: at install time `uname -r` is still the image's stock kernel, and
# we only installed headers for NEW_KVER — so building for the running kernel
# fails. We must pass `-k "$NEW_KVER"` to the *build* step (not just install).
if ! dkms status 2>/dev/null | grep -q "^hid-xpadneo.*installed"; then
  TMPD=$(mktemp -d)
  git clone --depth 1 --branch v0.11-pre https://github.com/atar-axis/xpadneo.git "$TMPD/xpadneo"
  git config --global --add safe.directory "$TMPD/xpadneo"
  # install.sh registers the source + dkms.conf (its own build targets the running
  # kernel and may fail — that's fine, we rebuild for NEW_KVER below).
  ( cd "$TMPD/xpadneo" && ./install.sh ) || true
  XPADNEO_VER=$(dkms status hid-xpadneo 2>/dev/null | sed -n 's#^hid-xpadneo[/,] *\([^:,]*\).*#\1#p' | head -1 | tr -d ' ')
  if [ -n "$XPADNEO_VER" ]; then
    dkms build   "hid-xpadneo/$XPADNEO_VER" -k "$NEW_KVER" || true
    dkms install --force "hid-xpadneo/$XPADNEO_VER" -k "$NEW_KVER" || true
  fi
  rm -rf "$TMPD"
fi

# ── Realtek USB WiFi (rtl8852au/bu/cu) ──
# No out-of-tree driver any more: the 26.04 raspi kernel (7.0) carries the rtw89 USB drivers
# in-tree (rtw89_8852au/bu/cu, including the TP-Link TX20U Nano id 35bc:0108 this installer
# used to patch in) and their firmware ships with the image. The adapters bind by USB id on
# their own; the vendor DKMS repos used before (lwfinger rtl8852au/bu) stopped building at
# kernel 6.x and are gone.

# WiFi USB hotplug + hotspot-migrate scripts.
# On hotplug the udev rule runs the autobind script, which (the kernel having bound the
# driver itself) waits for the wlx* interface and execs migrate; migrate moves the hotspot
# onto the USB WiFi when present and back to ap0 when removed. BOTH must be executable —
# otherwise a hotplugged USB adapter comes up but the hotspot never moves off ap0.
# No installed copies: the udev rule and autobind script execute these
# straight from the repo checkout, so updater-shipped fixes reach the code
# that actually runs. Only the exec bits need to be ensured here.
chmod 755 "$DEPLOY_DIR/usr/local/bin/physicar-wifi-usb-autobind.sh" \
          "$DEPLOY_DIR/usr/local/bin/physicar-wifi-hotspot-migrate.sh"
rm -f /etc/modules-load.d/physicar-wifi.conf   # the out-of-tree module list of the 24.04 image

# noVNC symlink
[ -d /usr/share/novnc ] && ln -sf vnc_lite.html /usr/share/novnc/index.html

# Deploy openbox / tint2 config
mkdir -p /etc/xdg/openbox /home/physicar/.config/tint2

ln -sf "$DEPLOY_DIR/etc/xdg/openbox/rc.xml" /etc/xdg/openbox/rc.xml
ln -sf "$DEPLOY_DIR/home/physicar/.config/tint2/tint2rc" /home/physicar/.config/tint2/tint2rc
chown -R physicar:physicar /home/physicar/.config


# ── ROS 2 Lyrical ──
# One dated snapshot of the ROS repository, not the newest packages (the date and how to move it on: ros-snapshot.sh).
# It retries, and stops the install with a clear message when the snapshot cannot be read.
wait_for_apt
bash "$SCRIPT_DIR/ros-snapshot.sh"
wait_for_apt
apt-get install -y \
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
  python3-pip \
  python3-venv \
  python3-dev \
  ros-lyrical-joy \
  ros-lyrical-camera-info-manager \
  ros-lyrical-rosbridge-server \
  ros-lyrical-ros2-control \
  ros-lyrical-ros2-controllers \
  ros-lyrical-rcl-logging-noop

# SLAM/Nav2 packages for host-side navigation practice
wait_for_apt
apt-get install -y --no-install-recommends \
  ros-lyrical-slam-toolbox \
  ros-lyrical-navigation2 \
  ros-lyrical-nav2-bringup \
  ros-lyrical-nav2-rviz-plugins \
  ros-lyrical-rqt-tf-tree \
  ros-lyrical-rqt-graph

set +u; source /opt/ros/lyrical/setup.bash; set -u
rosdep init 2>/dev/null || true
sudo -u physicar rosdep update --rosdistro lyrical 2>/dev/null || true

# Prevent automatic package upgrades (lock installed versions)
apt-mark hold $(dpkg -l | grep -E '^ii  (ros-lyrical|gz-|libgz-)' | awk '{print $2}') 2>/dev/null || true
apt-mark hold linux-image-raspi linux-headers-raspi linux-image-generic linux-headers-generic 2>/dev/null || true

# python
runuser -u physicar -- python3 -m pip config set global.break-system-packages true 2>/dev/null || true

# Pin numpy>=2 globally (Lyrical cv_bridge is built against numpy 2.x)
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

# CPU torch (+ matching torchvision) MUST come before ultralytics below:
# from the default index, ultralytics resolves the CUDA torch build and drags
# in several GB of nvidia-* wheels a Pi can never use — and the later
# 'torch~=2.11' request is then already "satisfied" by the CUDA build, so the
# CPU wheel never lands (observed: torch 2.12.1+cu130 on a fresh install).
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
  smbus2 RPi.GPIO gpiozero adafruit-circuitpython-servokit \
  'opencv-python-headless>=4.10,<5' \
  websockets aiohttp \
  'ddgs~=9.14' \
  python-multipart watchdog pydantic starlette \
  'setuptools>=70,<82'

# ── Deep learning stack (identical to install-sim.sh — digital twin:
# student code must run unchanged on the robot). CPU-only torch wheel.
echo "  Installing deep learning stack (torch/onnx/gymnasium/sb3)..."
sudo -u physicar env PIP_CONSTRAINT="/etc/pip/constraints.txt $PIP_VERSIONS" python3 -m pip install --user \
  'torch~=2.11' --index-url https://download.pytorch.org/whl/cpu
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
# pnnx stays out of constraints.txt: ultralytics' own pip run honours it. Same as install-sim.sh.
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

# ── libcamera ──
# 26.04 ships libcamera 0.7 with the Raspberry Pi 5 pipeline (rpi/pisp + rpi/vc4
# handlers in libcamera0.7, their IPAs and tuning data in libcamera-ipa), so the
# archive package is used — libcamera-dev + pkg-config in the apt list above;
# physicar_camera finds it through pkg-config. The 24.04 installer built
# raspberrypi/libcamera from source because the archive version had no Pi 5
# support; that path is gone. The NoIR tuning file still reaches the IPA through
# LIBCAMERA_RPI_TUNING_FILE (real.launch.py).

# ── Chromium kiosk ──
fc-cache -fv 2>/dev/null || true
wait_for_apt
apt-get install -y chromium-browser
snap connect chromium:desktop :desktop 2>/dev/null || true
snap connect chromium:desktop-legacy :desktop-legacy 2>/dev/null || true

mkdir -p /etc/chromium/policies/managed /var/snap/chromium/current/policies/managed

ln -sf "$DEPLOY_DIR/etc/chromium/policies/managed/kiosk-policy.json" /etc/chromium/policies/managed/kiosk-policy.json

cp /etc/chromium/policies/managed/kiosk-policy.json /var/snap/chromium/current/policies/managed/

# ┌─────────────────────────────────────────────────────────────────────────────┐
# │  3. Network Configuration                                                  │
# └─────────────────────────────────────────────────────────────────────────────┘

echo "[3/7] Network configuration..."

# ── NetworkManager ──
# Guard: only configure if NetworkManager was installed
if ! command -v nmcli &>/dev/null; then
  echo "ERROR: NetworkManager not installed. Section 2 (Package Installation) likely failed."
  exit 1
fi

mkdir -p /etc/NetworkManager/conf.d
ln -sf "$DEPLOY_DIR/etc/NetworkManager/conf.d/10-globally-managed-devices.conf" /etc/NetworkManager/conf.d/10-globally-managed-devices.conf

mkdir -p /etc/NetworkManager/dispatcher.d

# NetworkManager refuses non-root-owned dispatcher scripts, so the repo copy
# cannot be symlinked — install it with root ownership. physicar.sh refreshes
# it at boot whenever the repo copy changes (field updates).
install -m 755 -o root -g root   "$DEPLOY_DIR/etc/NetworkManager/dispatcher.d/90-physicar-cert"   /etc/NetworkManager/dispatcher.d/90-physicar-cert

systemctl enable NetworkManager
systemctl start NetworkManager
sleep 3

# ── Migrate imager Wi-Fi credentials into NetworkManager ──
# The stock image's Wi-Fi (from Raspberry Pi Imager) lives in cloud-init's
# netplan as a networkd/wpa_supplicant config. Once networkd is retired
# below, that connection would vanish and the robot goes hotspot-only
# ("Wi-Fi stopped working after install"). Recreate each SSID/PSK found
# there as an NM profile so the same network reconnects under NM.
if [ -f /etc/netplan/50-cloud-init.yaml ]; then
python3 - <<'__MIGRATE_WIFI__'
import subprocess, yaml
cfg = yaml.safe_load(open('/etc/netplan/50-cloud-init.yaml')) or {}
aps = ((cfg.get('network', {}).get('wifis', {}) or {}).get('wlan0', {}) or {}).get('access-points', {}) or {}
have = subprocess.run(['nmcli', '-t', '-f', 'NAME', 'connection', 'show'],
                      capture_output=True, text=True).stdout.splitlines()
for ssid, opts in aps.items():
    if ssid in have:
        continue
    psk = None
    if isinstance(opts, dict):
        psk = opts.get('password') or (opts.get('auth') or {}).get('password')
    cmd = ['nmcli', 'connection', 'add', 'type', 'wifi', 'con-name', ssid,
           'ifname', 'wlan0', 'ssid', ssid, 'connection.autoconnect', 'yes']
    if psk:
        cmd += ['wifi-sec.key-mgmt', 'wpa-psk', 'wifi-sec.psk', str(psk)]
    r = subprocess.run(cmd, capture_output=True, text=True)
    print('  migrated Wi-Fi profile:', ssid, r.returncode, (r.stdout or r.stderr).strip())
__MIGRATE_WIFI__
fi

# ── Switch to netplan ──
[ -f /etc/netplan/50-cloud-init.yaml ] && cp /etc/netplan/50-cloud-init.yaml /etc/netplan/50-cloud-init.yaml.bak

# Stop cloud-init regenerating the deleted netplan on every boot. Without
# this the networkd configs come back at next boot and fight NetworkManager
# for wlan0 — two supplicants on one radio, connect/disconnect loops on the
# hotspot and STA ("unstable, keeps dropping").
mkdir -p /etc/cloud/cloud.cfg.d
echo 'network: {config: disabled}' > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg

ln -sf "$DEPLOY_DIR/etc/netplan/01-netcfg.yaml" /etc/netplan/01-netcfg.yaml

rm -f /etc/netplan/50-cloud-init.yaml 2>/dev/null || true
netplan generate 2>/dev/null || true
netplan apply 2>/dev/null || true
sleep 2

# ── Retire systemd-networkd — one manager per interface ──
# NetworkManager owns everything from here (netplan renderer above).
# Leaving networkd enabled produces the dual-manager instability.
# 26.04: disabling the service is not enough — three sockets re-trigger it
# (systemd-networkd.socket, -resolve-hook.socket, -varlink.socket) and the
# dracut initramfs leaves /run/systemd/network/zzzz-dracut-default.network, a
# match-all DHCP config, so networkd came back and ran DHCP on eth0/wlan0 next
# to NetworkManager (measured 2026-10-18). Disable the sockets and mask the
# service, but do not stop it: stopping drops every address for about a minute
# (eth0 too) and kills the SSH session running this script. (Once it is masked
# systemd no longer hears its watchdog and ends it about 3 minutes later; by
# then NetworkManager holds the addresses, nothing drops.)
systemctl stop 'netplan-wpa-*' 2>/dev/null || true
systemctl disable --now systemd-networkd.socket systemd-networkd-resolve-hook.socket \
  systemd-networkd-varlink.socket 2>/dev/null || true
systemctl disable systemd-networkd-wait-online.service 2>/dev/null || true
systemctl mask systemd-networkd.service 2>/dev/null || true
nmcli device connect wlan0 2>/dev/null || true

# ┌─────────────────────────────────────────────────────────────────────────────┐
# │  4. Nginx                                                                  │
# └─────────────────────────────────────────────────────────────────────────────┘

echo "[4/7] Nginx setup..."

rm -f /etc/nginx/sites-enabled/default
mkdir -p /etc/nginx/ssl /etc/nginx/conf.d /etc/nginx/html

# Generate self-signed SSL certificate
if [ ! -f /etc/nginx/ssl/physicar.crt ]; then
  openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
    -keyout /etc/nginx/ssl/physicar.key \
    -out /etc/nginx/ssl/physicar.crt \
    -subj "/CN=physicar.local/O=PhysiCar" \
    -addext "subjectAltName=DNS:physicar.local,DNS:localhost,IP:127.0.0.1" 2>/dev/null
fi

if [ ! -f /etc/nginx/ssl/le.crt ]; then
  cp /etc/nginx/ssl/physicar.crt /etc/nginx/ssl/le.crt
  cp /etc/nginx/ssl/physicar.key /etc/nginx/ssl/le.key
  chmod 600 /etc/nginx/ssl/le.key
fi

echo '# populated at boot' | tee /etc/nginx/conf.d/physicar_password.map >/dev/null
echo '# populated at boot' | tee /etc/nginx/conf.d/physicar_session.map >/dev/null
echo 'pre-boot' | tee /etc/nginx/html/boot_token >/dev/null

ln -sf "$DEPLOY_DIR/etc/nginx/sites-available/physicar" /etc/nginx/sites-available/physicar

ln -sf /etc/nginx/sites-available/physicar /etc/nginx/sites-enabled/physicar
systemctl enable nginx

# ┌─────────────────────────────────────────────────────────────────────────────┐
# │  5. Firewall                                                               │
# └─────────────────────────────────────────────────────────────────────────────┘

echo "[5/7] Firewall setup..."

ufw allow OpenSSH
ufw allow 80/tcp
ufw allow 443/tcp
ufw allow 5353/udp           # mDNS
ufw allow 7400:7500/udp      # ROS 2 DDS Discovery
ufw allow 7400:7500/tcp      # ROS 2 DDS Data
ufw allow in on ap0          # WiFi Hotspot
ufw route allow in on ap0 out on wlan0
ufw --force enable

# ┌─────────────────────────────────────────────────────────────────────────────┐
# │  6. Services                                                               │
# └─────────────────────────────────────────────────────────────────────────────┘

echo "[6/7] Service setup..."

systemctl enable --now avahi-daemon

# code-server — deploy/code-server-pin is the single source of truth. Only the
# initial install happens here; physicar.sh converges already-installed devices to the same pin every boot.
CS_PIN=$(tr -d '[:space:]' < "$PHYSICAR_ROS_DIR/deploy/code-server-pin" 2>/dev/null || true)
if [ ! -f /usr/local/bin/code-server ]; then
  curl -fsSL https://code-server.dev/install.sh | sh -s -- --method=standalone --prefix=/usr/local ${CS_PIN:+--version="$CS_PIN"}
  rm -rf /root/.cache/code-server   # the archive it keeps (over 200 MB)
fi
# 'code' command (so terminal users can do: code file.sh)
ln -sf /usr/local/bin/code-server /usr/local/bin/code
# nginx serves the workbench bundles straight from the installed tree
# (integrity serving in sites-available/physicar) through this
# version-independent path; physicar.sh moves it when it converges the version.
_cs_dir=$(dirname "$(dirname "$(readlink -f /usr/local/bin/code-server)")")
if [ -d "$_cs_dir/lib/vscode" ]; then ln -sfn "$_cs_dir" /usr/local/lib/code-server; fi

# ── Webview microphone/camera patch ──
# VS Code's webview iframes don't delegate mic/cam permission, which blocks
# getUserMedia in every webview below them (extension panels, app.physicar).
# Append 'microphone; camera' to the webview iframe allow-list in the served
# workbench bundle. Idempotent; re-run at every boot too (physicar.sh) since
# a code-server update restores the bundle. Requires a secure context (https
# or localhost) on the browser side — nginx already serves https.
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

  # Pattern C edits the inline bootstrap script of the webview pre/index.html,
  # whose sha256 is pinned in the same file's CSP meta tag. Recompute the hash
  # or the browser blocks the script and every webview renders blank
  # (extension panels, app.physicar viewer). Same resync as physicar.sh so the
  # robot is consistent immediately after install, not only after next boot.
  while IFS= read -r f; do
    python3 - "$f" <<'CSPFIX' || true
import sys, re, hashlib, base64
p = sys.argv[1]
t = open(p, encoding='utf-8').read()
m = re.search(r"<script(?![^>]*\bsrc=)[^>]*>(.*?)</script>", t, re.S)
if m:
    h = base64.b64encode(hashlib.sha256(m.group(1).encode()).digest()).decode()
    new, n = re.subn(r"'sha256-[A-Za-z0-9+/=]+'", "'sha256-%s'" % h, t)
    if n and new != t:
        open(p, "w", encoding="utf-8").write(new)
        print("[media-patch] CSP hash updated in " + p)
CSPFIX
  done < <(find "$cs_vscode/out" -path '*webview*/pre/index.html' 2>/dev/null)

  # Silent-failure guard: after patching, at least one file must carry one of
  # the patched allow-lists. If none do, a code-server update changed the
  # pattern shape (it happened at 4.12x already) — warn loudly so it shows up
  # in the boot log instead of mic/cam just silently breaking.
  if ! grep -rqF -e "$A_NEW" -e "$B_HAS" -e "$C_HAS" "$cs_vscode/out" 2>/dev/null; then
    echo "[media-patch] WARNING: no known allow-list pattern found in this code-server version — webview mic/cam will stay blocked until the patterns in this function are updated"
  fi
}
patch_codeserver_webview_media || true

# Guard extension (deploy/ext-guard) as a built-in — re-enables physicar-ext
# in-session when a student clicks Disable (built-ins cannot be uninstalled, and
# VS Code has no "cannot disable" flag). Image-only, never published. Same vscode
# dir lookup as physicar.sh, which refreshes this copy at boot (updater-delivered).
CS_VSCODE=$(find /usr/lib /usr/local/lib -path '*code-server*/lib/vscode' -maxdepth 5 -type d 2>/dev/null | head -1)
if [ -n "$CS_VSCODE" ]; then
  rm -rf "$CS_VSCODE/extensions/physicar-ext-guard"
  mkdir -p "$CS_VSCODE/extensions/physicar-ext-guard"
  cp "$PHYSICAR_ROS_DIR/deploy/ext-guard/package.json" "$PHYSICAR_ROS_DIR/deploy/ext-guard/extension.js" \
     "$CS_VSCODE/extensions/physicar-ext-guard/"
  echo "[ext-guard] staged as code-server built-in"
else
  echo "[ext-guard] WARNING: built-in staging skipped (vscode dir missing)"
fi

# nginx (www-data) needs to traverse /home/physicar to serve static files
# (login.html, moved.html, etc.). Ubuntu defaults home dirs to 750.
# Add www-data to physicar group so nginx can traverse without opening to all users.
usermod -aG physicar www-data

# Hardware access for the physicar user (physicar.service runs as User=physicar):
#  - gpio  : the RP1 PWM0 sysfs nodes (/sys/class/pwm/pwmchip*) — physicar.sh chgrps them
#            to 'gpio'; without the group existing AND physicar being a member,
#            the chgrp fails and the nodes stay root:root, so physicar_driver
#            cannot write duty_cycle → steering/ESC dead → wheels don't move.
#  - video : /dev/media* and /dev/video* (libcamera/V4L2) — without it the
#            physicar_camera node hits "Failed to open media device: Permission
#            denied" and crash-loops, so no camera stream.
#  - render: /dev/dri/render* (GPU, used by libcamera/VirtualGL).
#  - audio : /dev/snd/* — without it mpv playback fails ("Permission
#            denied"), so no /audio playback / intro sound.
#  - dialout: /dev/ttyUSB* serial (lidar / expansion board), in case udev
#            MODE=0666 is ever tightened.
#  - i2c   : /dev/i2c-* (servo / expansion board over I2C).
#  - input : /dev/input/event* and /dev/input/js* (Bluetooth gamepad) — without
#            it joy_node can't read the controller, so /joy never publishes and
#            the kiosk "Joystick: Enable" toggle does nothing.
groupadd -f gpio
for _grp in gpio video render audio dialout i2c plugdev input; do
  getent group "$_grp" >/dev/null && usermod -aG "$_grp" physicar
done

# code-server branding: copy icons from physicar-ros
CS_RES=$(find /usr/local/lib -path '*/code-server-*/lib/vscode/resources/server' -type d 2>/dev/null | head -1)
if [ -n "$CS_RES" ]; then
  cp "$PHYSICAR_ROS_DIR/physicar_webserver/static/favicon.ico" "$CS_RES/favicon.ico"
  cp "$PHYSICAR_ROS_DIR/physicar_webserver/static/img/code-192.png" "$CS_RES/code-192.png"
  cp "$PHYSICAR_ROS_DIR/physicar_webserver/static/img/code-512.png" "$CS_RES/code-512.png"
fi

# code-server 4.12x serves the browser tab icon from src/browser/media
# (workbench.html links favicon-dark-support.svg first, then favicon.ico) —
# the resources/server copies above never reach the tab. Replace the ico,
# both SVGs (as an SVG-wrapped PNG), and the PWA icons.
CS_MEDIA=$(find /usr/local/lib -path '*/code-server-*/src/browser/media' -type d 2>/dev/null | head -1)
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
CS_OUT_MEDIA=$(find /usr/local/lib -path '*/code-server-*/lib/vscode/out/media' -type d 2>/dev/null | head -1)
if [ -n "$CS_OUT_MEDIA" ] && [ -f "$CS_OUT_MEDIA/code-icon.svg" ]; then
  _B64=$(base64 -w0 "$PHYSICAR_ROS_DIR/physicar_webserver/static/img/code-192.png")
  printf '<svg xmlns="http://www.w3.org/2000/svg" width="192" height="192"><image width="192" height="192" href="data:image/png;base64,%s"/></svg>' "$_B64" > "$CS_OUT_MEDIA/code-icon.svg"
fi

# code-server user settings
CS_USER_DIR="/home/physicar/.local/share/code-server/User"
sudo -u physicar mkdir -p "$CS_USER_DIR"
# No symlink: user settings saves must work (default updates are handled by the boot merge — physicar.sh)
[ -f "$CS_USER_DIR/settings.json" ] && [ ! -L "$CS_USER_DIR/settings.json" ] || {
  rm -f "$CS_USER_DIR/settings.json"
  cp "$DEPLOY_DIR/home/physicar/.local/share/code-server/User/settings.json" "$CS_USER_DIR/settings.json"
}
# This section runs as root — hand the file to the user, or code-server
# (physicar) fails to save settings with EACCES and the boot merge cannot write.
chown physicar:physicar "$CS_USER_DIR/settings.json"

# Install boot script (from repo)
chmod +x "$DEPLOY_DIR/physicar.sh"

# sudoers for physicar user (full NOPASSWD access)
echo 'physicar ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/physicar
chmod 440 /etc/sudoers.d/physicar

# systemd services
ln -sf "$DEPLOY_DIR/etc/systemd/system/physicar.service" /etc/systemd/system/physicar.service
ln -sf "$DEPLOY_DIR/etc/systemd/system/physicar-code.service" /etc/systemd/system/physicar-code.service
ln -sf "$DEPLOY_DIR/etc/systemd/system/physicar-startup.service" /etc/systemd/system/physicar-startup.service
mkdir -p /etc/systemd/system/system.slice.d
ln -sf "$DEPLOY_DIR/etc/systemd/system/system.slice.d/50-physicar.conf" /etc/systemd/system/system.slice.d/50-physicar.conf

# /opt/physicar symlink (services reference this path)
if [[ "$PHYSICAR_WS" != "/opt/physicar" ]]; then
  ln -sfn "$PHYSICAR_WS" /opt/physicar
fi

chown -R physicar:physicar "$PHYSICAR_WS"

# Runtime data dir + log files (physicar-owned).
# systemd sets up StandardOutput=append:... BEFORE ExecStart runs, so the
# target dir/file must already exist and be writable by the physicar user —
# otherwise physicar.service fails with 209/STDOUT before physicar.sh ever runs.
# Pre-creating the log as physicar also lets the physicar-user ExecStartPre
# truncate it (systemd would otherwise create it root-owned on first boot).
sudo -u physicar mkdir -p /opt/physicar/userdata
sudo -u physicar touch /opt/physicar/userdata/physicar.log
# The startup script (physicar-startup.service; panel → System tab): the user's own
# boot commands. Created empty and physicar-owned so the editor can save it.
sudo -u physicar touch /opt/physicar/userdata/startup.sh

# Student workspace — code-server (physicar-code.service), nginx /code
# rewrites and bashrc all point at ~/physicar_ws, but nothing on a fresh
# install created it: code-server then opened a nonexistent folder. The
# workspace starts empty — the PhysiCar panel (physicar-ext) installs
# tutorials/ and agent/ into it on its first activation, so nothing is
# seeded here (2026-09-06, layout 2026-10-16). Boot/update flows never write
# into the student workspace either.
mkdir -p /home/physicar/physicar_ws
chown -R physicar:physicar /home/physicar/physicar_ws

# ── Seed ~/.bashrc for physicar user ──
# Source the repo file directly (not a copy): env changes shipped in future
# updates take effect on the next shell without re-running install.
grep -qF "deploy/real/bashrc-append" /home/physicar/.bashrc 2>/dev/null || \
  sudo -u physicar tee -a /home/physicar/.bashrc > /dev/null <<'__BASHRC_HOOK__'

# physicar-ros environment
. /opt/physicar/src/physicar-ros/deploy/real/bashrc-append
__BASHRC_HOOK__

# echo "DEV=true" | tee /opt/physicar/userdata/.env

systemctl daemon-reload
systemctl enable physicar.service
systemctl enable physicar-code.service
systemctl enable physicar-startup.service

# Initial ROS 2 workspace build — with the SAME build type as updater.sh (safe_build): otherwise the first
# update recompiles every package (see install-sim.sh).
sudo -u physicar bash -c 'set +u; source /opt/ros/lyrical/setup.bash; set -u; cd '"$PHYSICAR_WS"' && colcon build --symlink-install --cmake-args -DCMAKE_BUILD_TYPE=Release'
rm -rf "$PHYSICAR_WS/log"
# Stamp the revision this install/ was built from — physicar.sh (verify_install)
# compares it with the checkout at boot and rebuilds the whole workspace when
# it differs or is missing, which cost every fresh install one extra ~2.5 min
# build on first boot.
sudo -u physicar git -C "$PHYSICAR_ROS_DIR" rev-parse HEAD > "$PHYSICAR_WS/install/.physicar-head"

# ┌─────────────────────────────────────────────────────────────────────────────┐
# │  7. Cleanup (remove caches, logs, install artifacts)                       │
# └─────────────────────────────────────────────────────────────────────────────┘

echo "[7/7] Cleanup..."

# Remove old kernel packages (keep the newest and the running one). On the
# 26.04 A/B layout the newest kernel sits untested in new/ until the next boot;
# purging the running kernel here left current/ (the fallback slot) without
# its modules (measured 2026-10-18: "W: Removing the running kernel").
for pkg in $(dpkg -l | grep '^ii  linux-\(image\|headers\|modules\)-[0-9]' | awk '{print $2}' | sort -V); do
  case "$pkg" in
    *"${NEW_KVER}"*|*"$(uname -r)"*) continue ;;
    *) apt-get purge -y "$pkg" 2>/dev/null || true ;;
  esac
done

journalctl --vacuum-size=1M 2>/dev/null || true
rm -rf /var/log/apt/*
rm -f /var/log/dpkg.log*
rm -f /var/log/alternatives.log*
: > /var/log/syslog
: > /var/log/auth.log

rm -f /root/.bash_history /home/physicar/.bash_history

# Downloads nobody needs again (about 2 GB on the card)
apt-get clean
rm -rf /root/.cache/code-server /root/.cache/pip /home/physicar/.cache/pip

echo ""
echo "=========================================="
echo "      Physicar Host Setup Complete       "
echo "=========================================="
echo ""

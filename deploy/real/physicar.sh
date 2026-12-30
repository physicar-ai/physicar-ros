#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════════════════
#  Physicar Boot Script — runs as physicar user via physicar.service
#  Root-level init (via sudo) + user-level services in one file.
# ═══════════════════════════════════════════════════════════════════════════════

export HOME=/home/physicar

PHYSICAR_WS="/opt/physicar"
PHYSICAR_ROS_DIR="$PHYSICAR_WS/src/physicar-ros"
PHYSICAR_DIR="$PHYSICAR_WS/userdata"

# Load environment (.env)
ENV_FILE="$PHYSICAR_DIR/.env"
if [ -f "$ENV_FILE" ]; then
    if bash -n "$ENV_FILE" 2>/dev/null; then
        set -a; . "$ENV_FILE"; set +a
    fi
fi

# ────────────────── Rear screen ──────────────────
# The robot's name and password stand on this screen only: whatever goes wrong, it must come back by itself. The page puts
# a new number into its window's title every 5 s (kiosk.html). Until the first one, and when no new one comes, the cover lies
# over everything (bootscreen.py: the logo, later the way in) and the browser starts over. No step here waits for ever.
(
  export DISPLAY=:0
  xorg=none; browser=none; cover=none; number=; tries=0; page=https://localhost/kiosk
  since=0; answer=0; covered=-9                      # uptime of the last sign of life, of X's last answer, of the last cover
  renderer=self                                      # the page's own process
  while true; do
    read -r now _ < /proc/uptime; now=${now%.*}      # not SECONDS: it jumps with the clock
    if tree=$(timeout 3 xwininfo -root -tree 2>/dev/null); then
      answer=$now
    elif [ ! -e /proc/$xorg ]; then
      sudo Xorg :0 -noreset &>/dev/null &            # else it starts over (black, 0.5 s) when a lone client leaves
      xorg=$!; number=; answer=$now
      timeout 10 bash -c 'until xset q; do sleep 0.2; done' &>/dev/null
      timeout 5 bash -c 'xset s off; xset s noblank; xset -dpms; xset dpms force on' &>/dev/null
      # The still logo lies under everything, also when the cover cannot run
      timeout -k 1 5 feh --bg-fill --no-fehbg "$PHYSICAR_ROS_DIR/physicar_webserver/static/img/splash.png" &>/dev/null
      # XFixes-based global cursor hiding: starts hidden and stays hidden on
      # touch input (even over select dropdowns, which grab the pointer),
      # but real mouse movement shows the cursor — so a plugged-in USB
      # mouse works normally.
      unclutter-xfixes --timeout 2 --start-hidden --hide-on-touch &>/dev/null &
      continue
    elif [ $((now - answer)) -gt 30 ]; then
      sudo pkill -KILL -f 'Xorg :[0]'                # it hangs
    fi

    new=$(grep -oPm1 'PHYSICAR CONSOLE \K\d+' <<< "$tree")
    [ -n "$new" ] || [ -z "$tree" ] || number=       # another page stands in the window (nginx's, an error)
    if [ -z "$number" ] && [ -n "$tree" ] && [ ! -e /proc/$cover ] && [ $((now - covered)) -gt 5 ]; then
      python3 -I -B "$PHYSICAR_ROS_DIR/deploy/real/bootscreen.py" >/dev/null &
      cover=$!; covered=$now; disown                 # no "Killed" from the shell in the log
    fi

    if [ -n "$new" ] && [ "$new" != "$number" ]; then
      # The largest one: the browser keeps an empty one in reserve
      [ -n "$number" ] || read -r renderer < <(ps -o pid= --sort=-rss -p "$(pgrep -d, -f 'type=renderer --crash.*user-data-dir=/tmp/chromium-kios[k]')" 2>/dev/null)
      number=$new; since=$now; tries=1
      if [ $cover != none ]; then kill $cover; sleep 0.3; kill -KILL $cover; cover=none; fi 2>/dev/null
    # Without its process the browser's white "Aw, Snap!" stands in the window, under the page's last title
    elif [ $browser != none ] && { [ ! -e /proc/$browser ] || [ ! -e /proc/$renderer ] || [ $((now - since)) -gt $((30 * tries)) ]; }; then
      echo "[physicar] Rear screen: no sign of life from the page, its browser starts over (uptime $now s)"
      sudo pkill -KILL -f 'user-data-dir=/tmp/chromium-kios[k]'
      # What was open may be what broke the page: it opens on Network now
      browser=none; renderer=self; number=; page=https://localhost/kiosk?network
    elif [ $browser = none ] && [ -n "$tree" ] && [ $((now - since)) -ge $((2 * tries)) ] \
        && [ "$(curl -sk -m 3 -o /dev/null -w '%{http_code}' https://localhost/kiosk)" = 200 ]; then
      sudo rm -rf /tmp/snap-private-tmp/snap.chromium/tmp/chromium-kiosk
      # Not backgrounded: the page goes on drawing, and giving signs, while a student's own window lies over it
      sudo DISPLAY=:0 chromium-browser \
        --no-sandbox \
        --disable-gpu \
        --disable-software-rasterizer \
        --disable-dev-shm-usage \
        --disable-features=VizDisplayCompositor \
        --disable-pinch \
        --kiosk \
        --noerrdialogs \
        --disable-infobars \
        --no-first-run \
        --start-fullscreen \
        --start-maximized \
        --disable-translate \
        --disable-features=TranslateUI,Translate \
        --disable-session-crashed-bubble \
        --disable-component-update \
        --check-for-update-interval=31536000 \
        --window-position=0,0 \
        --window-size=800,480 \
        --force-device-scale-factor=1 \
        --disable-popup-blocking \
        --ignore-certificate-errors \
        --allow-insecure-localhost \
        --test-type \
        --default-background-color=000000 \
        --disable-backgrounding-occluded-windows \
        --user-data-dir=/tmp/chromium-kiosk \
        "$page" &>/dev/null &
      browser=$!; since=$now; tries=$((tries < 8 ? tries + 1 : 8)); disown
    fi
    sleep 0.3 ${number:+0.7}
  done
) &

# All that follows expects the network, as after network-online.target (this is its own command)
timeout 65 nm-online -s -q -t 60

# ────────────────── Hardware Optimization ──────────────────

# Swap Memory (4GB) - Create if not exists
if [ -z "$(swapon --show)" ]; then
  if [ ! -f /swapfile ]; then
    sudo fallocate -l 4G /swapfile
    sudo chmod 600 /swapfile
    sudo mkswap /swapfile
  fi
  sudo swapon /swapfile
  grep -q "/swapfile" /etc/fstab || echo "/swapfile none swap sw 0 0" | sudo tee -a /etc/fstab > /dev/null
fi

# Disable WiFi power save (connection stability)
sudo iw wlan0 set power_save off 2>/dev/null || true

# CPU Governor → performance (consistent performance)
for cpu in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
  echo performance | sudo tee "$cpu" > /dev/null 2>/dev/null || true
done

# PWM export + permissions (RP1 PWM0 = pwm@98000: steering ch0 + ESC ch1).
# The pwmchip number is not stable: the kernel numbers chips in probe order and
# on 26.04 the cooling-fan PWM (pwm@9c000) already owns pwmchip0 — resolve the
# chip by device path, the same lookup physicar_driver_node uses.
PWM_CHIP=""
for _chip in /sys/class/pwm/pwmchip*; do
  case "$(readlink -f "$_chip/device" 2>/dev/null)" in
    *1f00098000.pwm) PWM_CHIP="$_chip" ;;
  esac
done
if [ -n "$PWM_CHIP" ]; then
  [ ! -d "$PWM_CHIP/pwm0" ] && echo 0 | sudo tee "$PWM_CHIP/export" > /dev/null
  [ ! -d "$PWM_CHIP/pwm1" ] && echo 1 | sudo tee "$PWM_CHIP/export" > /dev/null
  sleep 0.1
  sudo chgrp gpio "$PWM_CHIP/export" "$PWM_CHIP/unexport" \
    "$PWM_CHIP"/pwm0/duty_cycle "$PWM_CHIP"/pwm0/period "$PWM_CHIP"/pwm0/enable "$PWM_CHIP"/pwm0/polarity \
    "$PWM_CHIP"/pwm1/duty_cycle "$PWM_CHIP"/pwm1/period "$PWM_CHIP"/pwm1/enable "$PWM_CHIP"/pwm1/polarity 2>/dev/null
  sudo chmod g+w "$PWM_CHIP/export" "$PWM_CHIP/unexport" \
    "$PWM_CHIP"/pwm0/duty_cycle "$PWM_CHIP"/pwm0/period "$PWM_CHIP"/pwm0/enable "$PWM_CHIP"/pwm0/polarity \
    "$PWM_CHIP"/pwm1/duty_cycle "$PWM_CHIP"/pwm1/period "$PWM_CHIP"/pwm1/enable "$PWM_CHIP"/pwm1/polarity 2>/dev/null
  echo "[physicar] RP1 PWM0 at $PWM_CHIP"
else
  echo "[physicar] RP1 PWM0 (1f00098000.pwm) not found under /sys/class/pwm - pwm0-gpio13 overlay not loaded; steering/ESC unavailable"
fi

# ────────────────── Repo-applied system artifacts ──────────────────
# Everything the OS reads from a place that cannot symlink into the repo is
# re-applied here on every boot, so an updater-shipped change reaches it
# without re-running the installer. Each write is diff-guarded (no-op when
# nothing changed).

# Chromium kiosk policy: the snap reads its own copy under /var/snap — a
# symlink into the repo does not survive snap confinement.
_POL_SRC="$PHYSICAR_ROS_DIR/deploy/real/etc/chromium/policies/managed/kiosk-policy.json"
_POL_DST="/var/snap/chromium/current/policies/managed/kiosk-policy.json"
if [ -f "$_POL_SRC" ] && ! sudo cmp -s "$_POL_SRC" "$_POL_DST" 2>/dev/null; then
  sudo mkdir -p "$(dirname "$_POL_DST")"
  sudo cp "$_POL_SRC" "$_POL_DST"
  echo "[physicar] chromium kiosk policy refreshed"
fi

# Jupyter kernel of the notebooks (the installer registers it once): a plain
# file in the user's home, copied again when the repo's differs.
_KRN_SRC="$PHYSICAR_ROS_DIR/deploy/jupyter-kernel.json"
_KRN_DST="/home/physicar/.local/share/jupyter/kernels/physicar-ai/kernel.json"
if [ -f "$_KRN_SRC" ] && ! cmp -s "$_KRN_SRC" "$_KRN_DST" 2>/dev/null; then
  sudo -u physicar mkdir -p "$(dirname "$_KRN_DST")"
  sudo -u physicar cp "$_KRN_SRC" "$_KRN_DST"
  echo "[physicar] Jupyter kernel file refreshed"
fi

# chrony drop-in (NTS on an RTC-less board): chronyd's AppArmor profile cannot
# read a symlink into /opt — reinstall on change and restart chrony.
_CHR_SRC="$PHYSICAR_ROS_DIR/deploy/real/etc/chrony/conf.d/physicar.conf"
_CHR_DST="/etc/chrony/conf.d/physicar.conf"
if [ -f "$_CHR_SRC" ] && ! sudo cmp -s "$_CHR_SRC" "$_CHR_DST" 2>/dev/null; then
  sudo install -D -m 644 -o root -g root "$_CHR_SRC" "$_CHR_DST"
  sudo systemctl try-restart chrony 2>/dev/null || true
  echo "[physicar] chrony drop-in refreshed"
fi

# Option of the onboard Wi-Fi driver (see the file). Read when the driver is loaded, so it applies on the NEXT start.
_MOD_SRC="$PHYSICAR_ROS_DIR/deploy/real/etc/modprobe.d/physicar-wifi.conf"
_MOD_DST="/etc/modprobe.d/physicar-wifi.conf"
if [ -f "$_MOD_SRC" ] && [ "$(readlink "$_MOD_DST" 2>/dev/null)" != "$_MOD_SRC" ]; then
  sudo ln -sfn "$_MOD_SRC" "$_MOD_DST"
  echo "[physicar] Wi-Fi driver option linked"
fi

# NM dispatcher hook: NetworkManager refuses dispatcher scripts that are not
# root-owned, so the repo copy cannot be symlinked — reinstall on change.
_DISP_SRC="$PHYSICAR_ROS_DIR/deploy/real/etc/NetworkManager/dispatcher.d/90-physicar-cert"
_DISP_DST="/etc/NetworkManager/dispatcher.d/90-physicar-cert"
if [ -f "$_DISP_SRC" ] && ! sudo cmp -s "$_DISP_SRC" "$_DISP_DST" 2>/dev/null; then
  sudo install -m 755 -o root -g root "$_DISP_SRC" "$_DISP_DST"
  echo "[physicar] NM dispatcher hook refreshed"
fi

# cloud-init drop-in: without it cloud-init puts the SD card's name ("physicar") back into
# /etc/hostname at every boot, and until the name was set below every robot showed up as
# "physicar" on the network. Read early in the boot, so it applies on the NEXT one.
_CI_SRC="$PHYSICAR_ROS_DIR/deploy/real/etc/cloud/cloud.cfg.d/99-physicar-hostname.cfg"
_CI_DST="/etc/cloud/cloud.cfg.d/99-physicar-hostname.cfg"
if [ -f "$_CI_SRC" ] && [ -d /etc/cloud/cloud.cfg.d ] && ! sudo cmp -s "$_CI_SRC" "$_CI_DST" 2>/dev/null; then
  sudo install -m 644 -o root -g root "$_CI_SRC" "$_CI_DST"
  echo "[physicar] cloud-init host name drop-in refreshed"
fi

# PWM overlay: /boot needs a compiled dtbo; recompile when the repo dts
# changed. The device-tree is read at boot, so this applies on the NEXT one.
# Same layout as install-real.sh: the dtbo lives in /etc/flash-kernel/dtbs
# (flash-kernel copies it into every slot it writes) and is mirrored into the
# A/B slots that already exist (/boot/firmware/{current,new}/overlays).
_DTS="$PHYSICAR_ROS_DIR/deploy/real/boot/firmware/overlays/pwm0-gpio13.dts"
_DTBO="/etc/flash-kernel/dtbs/overlays/pwm0-gpio13.dtbo"
if [ -f "$_DTS" ] && command -v dtc >/dev/null 2>&1; then
  _new_dtbo=$(mktemp)
  if dtc -@ -I dts -O dtb -o "$_new_dtbo" "$_DTS" 2>/dev/null \
     && ! sudo cmp -s "$_new_dtbo" "$_DTBO" 2>/dev/null; then
    sudo install -D -m 644 "$_new_dtbo" "$_DTBO"
    echo "[physicar] pwm overlay recompiled (applies next boot)"
  fi
  rm -f "$_new_dtbo"
  for _slot in /boot/firmware/current /boot/firmware/new; do
    if [ -d "$_slot/overlays" ] && ! sudo cmp -s "$_DTBO" "$_slot/overlays/pwm0-gpio13.dtbo" 2>/dev/null; then
      sudo cp "$_DTBO" "$_slot/overlays/"
    fi
  done
fi

# ────────────────── Environment Variables ──────────────────

sudo mkdir -p "$PHYSICAR_DIR" "$PHYSICAR_WS/src"
sudo mkdir -p /var/lib/physicar /run/physicar
sudo chown -R physicar:physicar "$PHYSICAR_DIR" /run/physicar

# ────────────────── SSH host keys ──────────────────
# An SD image made with deploy/create-real-image.sh carries none: each kit makes
# its own here (sshd cannot start without them; Ubuntu's sshd-keygen.service
# only runs on systemd's first boot). A robot that has keys skips this.
if ! ls /etc/ssh/ssh_host_*_key >/dev/null 2>&1; then
  echo "[physicar] no SSH host keys — generating this kit's own"
  sudo ssh-keygen -A
  sudo systemctl reset-failed ssh.service ssh.socket 2>/dev/null || true
  if systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
    sudo systemctl restart ssh.socket 2>/dev/null || true
  else
    sudo systemctl restart ssh.service 2>/dev/null || true
  fi
fi

# ────────────────── Hostname/Password Setup ──────────────────

SERIAL=$(tr -d '\0' </sys/firmware/devicetree/base/serial-number 2>/dev/null || echo "unknown")
SERIAL_HASH=$(echo -n "$SERIAL" | sha256sum | head -c 16)

# Kit name = host name = hotspot SSID: <prefix>-<id>. The prefix is a setting (HOSTNAME_PREFIX in
# .env) and travels with a cloned SD card; the id comes from this board, so every kit keeps its
# own name. An SSID holds 32 bytes; the id takes 9 of them.
export HOSTNAME_PREFIX="${HOSTNAME_PREFIX:-physicar}"
if ! ( LC_ALL=C; [[ "$HOSTNAME_PREFIX" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,21}[A-Za-z0-9])?$ ]] ); then
  echo "[physicar] HOSTNAME_PREFIX '$HOSTNAME_PREFIX' rejected (letters, digits, hyphens; at most 23 characters); using physicar" >&2
  HOSTNAME_PREFIX="physicar"
fi
REAL_HOSTNAME="${HOSTNAME_PREFIX}-${SERIAL_HASH:0:8}"

if [ -f "$PHYSICAR_DIR/password" ]; then
  _PW=$(tr -d '[:space:]' < "$PHYSICAR_DIR/password")
  if [ ${#_PW} -ge 8 ] && [ ${#_PW} -le 63 ] && echo "$_PW" | grep -qP '^[\x20-\x7E]+$'; then
    PASSWORD="$_PW"
  else
    echo "[physicar] $PHYSICAR_DIR/password rejected (length/charset); using default" >&2
  fi
fi
if [ -z "$PASSWORD" ]; then
  PASSWORD="${SERIAL_HASH:8:8}"
fi

# Only update password if changed. unix_chkpwd (libpam-modules-bin) checks a
# password against /etc/shadow: NUL-terminated on stdin, exit 0 on a match.
# (Python's crypt module, used before, is gone since 3.13.)
if ! printf '%s\0' "$PASSWORD" | sudo unix_chkpwd physicar nullok 2>/dev/null; then
  echo "physicar:${PASSWORD}" | sudo chpasswd
fi

# Only update hostname if changed
_CURRENT_HOSTNAME=$(hostname)
if [ "$_CURRENT_HOSTNAME" != "$REAL_HOSTNAME" ]; then
  sudo hostnamectl set-hostname "$REAL_HOSTNAME"
  sudo sed -i '/127.0.1.1/d' /etc/hosts
  echo "127.0.1.1	$REAL_HOSTNAME" | sudo tee -a /etc/hosts > /dev/null
fi

# ────────────────── WiFi Hotspot (AP+STA) ──────────────────

# ── Disable WiFi power save & USB autosuspend (prevents latency/disconnects) ──
iw dev wlan0 set power_save off 2>/dev/null || true
# sysfs is root-owned and this section runs as the physicar user — a bare
# `>` redirect fails before its own 2>/dev/null applies, spamming the boot
# log and leaving autosuspend on. Write through sudo like the root section.
for _usbpwr in /sys/bus/usb/devices/*/power/control; do
  [ -f "$_usbpwr" ] && echo "on" | sudo tee "$_usbpwr" >/dev/null 2>&1 || true
done

# Run in background — nothing below depends on hotspot being ready
(
  # ── Serialize with the USB hot-plug script ──
  # physicar-wifi-hotspot-migrate.sh (udev) rewrites the same keyfile and
  # (de)activates the same connection, so both take one lock. The marker tells
  # it this boot's setup is over; until then it waits and leaves the hotspot
  # to this block, which finds a plugged USB WiFi on its own.
  sudo touch /run/physicar/hotspot-migrate.lock
  exec 9</run/physicar/hotspot-migrate.lock && flock -w 120 9
  trap 'sudo touch /run/physicar/hotspot-boot-done' EXIT

  # ── Purge ghost netplan passthrough files (physicar-hotspot only) ──
  _ghost_files=$(find /etc/netplan -maxdepth 1 -name '90-NM-*-physicar-*.yaml' 2>/dev/null)
  if [ -n "$_ghost_files" ]; then
    _ghost_count=$(echo "$_ghost_files" | wc -l)
    echo "[physicar] Cleaning ${_ghost_count} ghost netplan hotspot files"
    echo "$_ghost_files" | xargs sudo rm -f 2>/dev/null
    sudo rm -f /run/NetworkManager/system-connections/netplan-NM-*-physicar-*.nmconnection 2>/dev/null
    sudo nmcli connection reload 2>/dev/null || true
    sleep 1
  fi

  # ── 1. Detect AP interface: USB WiFi preferred, else virtual ap0 ──
  _AP_IFACE=""
  _AP_IP="10.42.0.1"
  _AP_INDEPENDENT=0
  for _net in /sys/class/net/wlx*; do
    [ -e "$_net" ] || continue
    _candidate=$(basename "$_net")
    # Verify it's a real WiFi device (has wireless/phy80211)
    [ -d "/sys/class/net/$_candidate/wireless" ] || continue
    _AP_IFACE="$_candidate"
    _AP_INDEPENDENT=1
    break
  done

  if [ -z "$_AP_IFACE" ]; then
    _AP_IFACE="ap0"
    if ! iw dev ap0 info &>/dev/null; then
      sudo iw dev wlan0 interface add ap0 type __ap 2>/dev/null || true
    fi
    echo "[physicar] AP interface: ap0 (internal, shared phy with STA)"
  else
    echo "[physicar] AP interface: $_AP_IFACE (USB WiFi, independent phy)"
  fi

  # ── 2. STA autoconnect check ──
  # Only when a Wi-Fi is saved: the hotspot's own profile is of the same type.
  _sta_connected=0
  _sta_freq=0
  if sudo nmcli -t -f NAME,TYPE connection show 2>/dev/null | grep -v '^physicar-hotspot:' | grep -q '802-11-wireless'; then
    sudo nmcli device wifi rescan ifname wlan0 &>/dev/null || true
    sleep 2
    for _try in 1 2 3; do
      _sta_freq=$(iw dev wlan0 link 2>/dev/null | awk '/freq:/{printf "%d",$2}')
      if [ -n "$_sta_freq" ] && [ "$_sta_freq" != "0" ]; then
        _sta_connected=1
        break
      fi
      sleep 2
    done
  fi

  # ── 3. Survey scan (shared by country estimation + channel selection) ──
  # Boot-time scans race NM's own STA association: `iw scan` returns EBUSY
  # (silently swallowed) and the empty result used to degrade BOTH decisions
  # to their fallbacks — country=00 (UNII-3 lost) and channel=36 (every
  # unlucky robot converging on one channel). Retry, then fall back to the
  # kernel's cached results (`scan dump`), which NM's periodic scans keep
  # warm even while an active scan is refused.
  _survey=""
  for _try in 1 2 3; do
    _survey=$(sudo iw dev wlan0 scan 2>/dev/null)
    [ -n "$_survey" ] && break
    sleep 2
  done
  [ -n "$_survey" ] || _survey=$(sudo iw dev wlan0 scan dump 2>/dev/null)

  # ── 3b. Country estimation from nearby AP beacons ──
  _country=$(printf '%s\n' "$_survey" \
    | grep -oP 'Country: \K[A-Z]{2}' \
    | sort | uniq -c | sort -rn | awk 'NR==1{print $2}')
  : "${_country:=00}"
  echo "[physicar] Estimated country: $_country"

  # ── 3c. Regulatory domain for a USB WiFi ──
  # A USB radio obeys the kernel's regulatory domain, and with no country
  # ("00") the kernel allows no AP on 5 GHz except where a neighbour's beacon
  # was just heard. Nothing else sets a country on this image (the kernel
  # argument Raspberry Pi Imager writes lands in a cmdline.txt the A/B boot
  # layout never reads), so hand over the estimate. Set as a user hint it also
  # stays when the onboard WiFi drops its link, unlike a country learned from
  # the AP it was on. The onboard radio follows its firmware and needs none.
  _global_reg() { iw reg get 2>/dev/null | awk '/^country/{print substr($2,1,2); exit}'; }
  if [ "$_AP_INDEPENDENT" = "1" ] && [ "$_country" != "00" ]; then
    sudo iw reg set "$_country" 2>/dev/null || true
    # Usually instant, but seconds right after the survey scan above
    for _try in $(seq 50); do
      # 98 = intersected with the country of the AP the onboard WiFi is on
      case "$(_global_reg)" in "$_country"|98) break ;; esac
      sleep 0.2
    done
    echo "[physicar] Regulatory domain: $(_global_reg)"
  fi

  # ── 4. Channel selection ──
  _ap_band_kf=""
  _ap_channel_kf=""

  if [ "$_AP_INDEPENDENT" = "0" ] && [ "$_sta_connected" = "1" ]; then
    # Internal AP (ap0) + STA connected → must follow STA channel (same phy)
    echo "[physicar] STA on ${_sta_freq} MHz; hotspot follows STA channel"
  else
    # Independent USB WiFi, or internal with no STA → pick least congested channel
    # Priority: 5GHz > 2.4GHz.  Within 5GHz: non-DFS channels only.

    # Determine which phy the AP interface uses
    _ap_phy=""
    if [ "$_AP_IFACE" != "ap0" ]; then
      _ap_phy=$(cat "/sys/class/net/${_AP_IFACE}/phy80211/name" 2>/dev/null)
    fi
    : "${_ap_phy:=phy0}"

    # Query AP phy's supported non-DFS frequencies → build candidate list
    # Only include channels that are: enabled, no-radar, and in our allowed set
    # Lines like: "* 5180.0 MHz [36] (23.0 dBm)". Skip disabled, radar and no-IR
    # lines (no IR = the kernel refuses an AP there; NetworkManager would only
    # time out). One sed: processes per line took ~7 s in the busy boot.
    _supported_5g=""
    _supported_24g=""
    while read -r _freq; do
      case "$_freq" in
        5180|5200|5220|5240)               _supported_5g="$_supported_5g ${_freq}" ;;  # UNII-1
        5745|5765|5785|5805|5825)           _supported_5g="$_supported_5g ${_freq}" ;;  # UNII-3
        2412|2437|2462)                     _supported_24g="$_supported_24g ${_freq}" ;; # ch 1,6,11
      esac
    done < <(sudo iw phy "$_ap_phy" info 2>/dev/null \
             | sed -nE '/disabled|radar|no IR/d; s/.*[^0-9]([0-9]{4,5})\.0 MHz.*/\1/p')

    # Map frequencies to channels
    _freq_to_ch() {
      case "$1" in
        5180) echo 36;; 5200) echo 40;; 5220) echo 44;; 5240) echo 48;;
        5745) echo 149;; 5765) echo 153;; 5785) echo 157;; 5805) echo 161;; 5825) echo 165;;
        2412) echo 1;; 2437) echo 6;; 2462) echo 11;;
      esac
    }

    # Filter by country (UNII-3 restricted in JP/unknown)
    _cand_5g=""
    for _f in $_supported_5g; do
      _ch=$(_freq_to_ch "$_f")
      case "$_country $_survey" in   # one neighbour that says JP is enough: devices there show no hotspot above 48
        JP*|00*|*"Country: JP"*) [ "$_ch" -le 48 ] && _cand_5g="$_cand_5g $_ch" ;;  # UNII-1 only
        *)     _cand_5g="$_cand_5g $_ch" ;;
      esac
    done
    _cand_24g=""
    for _f in $_supported_24g; do
      _cand_24g="$_cand_24g $(_freq_to_ch "$_f")"
    done
    _cand_5g=$(echo $_cand_5g)    # trim
    _cand_24g=$(echo $_cand_24g)  # trim

    # Scan interference and pick least congested channel (5GHz preferred)
    # 2.4GHz gets a penalty (+0.01 ≈ -20dBm equivalent) to prefer 5GHz
    # Per-robot deterministic tie-break: nudge each candidate by a
    # ghost-beacon-sized offset derived from serial+channel, so robots booted
    # simultaneously (identical RF view) fan out across near-equal channels
    # instead of all picking the same one. A single real AP on a channel
    # (-70 dBm ≈ 1e-7) outweighs the largest nudge (≤ 1e-9 ≈ one -90 dBm
    # ghost) by 100x, so genuinely busy channels are still avoided.
    _jitter=""
    for _ch in $_cand_5g $_cand_24g; do
      _j=$(( 0x$(printf '%s' "${SERIAL_HASH}${_ch}" | sha256sum | cut -c1-4) % 100 ))
      _jitter="$_jitter ${_ch}:${_j}"
    done

    _best_channel=$(printf '%s\n' "$_survey" | awk -v cands5="$_cand_5g" -v cands24="$_cand_24g" -v jitter="$_jitter" '
      BEGIN {
        n5=split(cands5,c5); for(i=1;i<=n5;i++) energy[c5[i]]=0
        n24=split(cands24,c24); for(i=1;i<=n24;i++) energy[c24[i]]=0.01
        nj=split(jitter,jl); for(i=1;i<=nj;i++){ split(jl[i],kv,":"); energy[kv[1]] += kv[2]*1e-11 }
      }
      /freq:/ { f=int($2) }
      /signal:/ {
        s=$2
        if      (f==5180) energy[36]  += 10^(s/10)
        else if (f==5200) energy[40]  += 10^(s/10)
        else if (f==5220) energy[44]  += 10^(s/10)
        else if (f==5240) energy[48]  += 10^(s/10)
        else if (f==5745) energy[149] += 10^(s/10)
        else if (f==5765) energy[153] += 10^(s/10)
        else if (f==5785) energy[157] += 10^(s/10)
        else if (f==5805) energy[161] += 10^(s/10)
        else if (f==5825) energy[165] += 10^(s/10)
        else if (f>=2402 && f<=2422) energy[1]  += 10^(s/10)
        else if (f>=2427 && f<=2447) energy[6]  += 10^(s/10)
        else if (f>=2452 && f<=2472) energy[11] += 10^(s/10)
      }
      END {
        ntot=n5+n24
        min_e=-1; min_ch=36
        for(i=1;i<=n5;i++){c=c5[i]; if(min_e<0||energy[c]<min_e){min_e=energy[c];min_ch=c}}
        for(i=1;i<=n24;i++){c=c24[i]; if(min_e<0||energy[c]<min_e){min_e=energy[c];min_ch=c}}
        print min_ch
      }')
    : "${_best_channel:=36}"

    # Determine band from selected channel
    if [ "$_best_channel" -ge 36 ]; then
      _ap_band_kf="band=a"
      echo "[physicar] Hotspot channel: ${_best_channel} (5 GHz, country=${_country})"
    else
      _ap_band_kf="band=bg"
      echo "[physicar] Hotspot channel: ${_best_channel} (2.4 GHz, country=${_country})"
    fi
    _ap_channel_kf="channel=${_best_channel}"
  fi

  # ── 5. dnsmasq captive-portal DNS ──
  sudo mkdir -p /etc/NetworkManager/dnsmasq-shared.d
  {
    echo "address=/$REAL_HOSTNAME.local/${_AP_IP}"
    [ "$REAL_HOSTNAME" != "physicar" ] && echo "address=/physicar.local/${_AP_IP}"
    echo "address=/real.physicar.ai/${_AP_IP}"
    echo "address=/preview.physicar.ai/${_AP_IP}"
    echo ""
    echo "address=/www.msftconnecttest.com/${_AP_IP}"
    echo "address=/msftconnecttest.com/${_AP_IP}"
    # Windows NCSI also does a DNS probe: dns.msftncsi.com must resolve to the
    # exact IP 131.107.255.255, plus an http://www.msftncsi.com/ncsi.txt fetch.
    # Spoof these self-contained (not via upstream) so the hotspot still looks
    # "online" with no real internet — otherwise Windows flags "No Internet" and
    # the laptop roams to another SSID.
    echo "address=/dns.msftncsi.com/131.107.255.255"
    echo "address=/www.msftncsi.com/${_AP_IP}"
    echo "address=/msftncsi.com/${_AP_IP}"
    echo "address=/captive.apple.com/${_AP_IP}"
    echo "address=/connectivitycheck.gstatic.com/${_AP_IP}"
    echo "address=/clients3.google.com/${_AP_IP}"
    echo "address=/detectportal.firefox.com/${_AP_IP}"
    echo "address=/connectivity-check.ubuntu.com/${_AP_IP}"
    echo ""
    echo "no-resolv"
    # The robot's own resolver asks the name server of the network the robot is in, the only one that
    # answers where a school lets no other through. All are asked at once and the first answer counts:
    # one after the other, a robot in no network never gets to the end and the laptop waits 5-19 s for a page.
    echo "server=127.0.0.53"
    echo "server=1.1.1.1"
    echo "server=8.8.8.8"
    echo "server=8.8.4.4"
    echo "all-servers"
  } | sudo tee /etc/NetworkManager/dnsmasq-shared.d/physicar.conf > /dev/null

  # ── 6. Hotspot NM keyfile (bypasses netplan passthrough) ──
  _HOTSPOT_FILE="/etc/NetworkManager/system-connections/physicar-hotspot.nmconnection"
  _need_write=1
  # The keyfile is a GLib key file: '\' starts an escape there, so the password
  # is written with '\' doubled (it holds no whitespace: read with tr -d above).
  _PSK_KF="${PASSWORD//\\/\\\\}"

  if [ -f "$_HOTSPOT_FILE" ]; then
    _file_ssid=$(sudo grep -m1 '^ssid=' "$_HOTSPOT_FILE" 2>/dev/null | cut -d= -f2)
    _file_psk=$(sudo grep -m1 '^psk=' "$_HOTSPOT_FILE" 2>/dev/null | cut -d= -f2-)   # the password may hold '='
    _file_iface=$(sudo grep -m1 '^interface-name=' "$_HOTSPOT_FILE" 2>/dev/null | cut -d= -f2)
    # Channel must match this boot's survey too — without this, the channel
    # picked at FIRST boot is pinned forever and every later (better) pick
    # is silently ignored; a fleet first-booted side by side stays converged
    # on one channel for life. Empty on the shared-phy branch (follows STA).
    _file_channel=$(sudo grep -m1 '^channel=' "$_HOTSPOT_FILE" 2>/dev/null | cut -d= -f2)
    _want_channel="${_ap_channel_kf#channel=}"
    if [ "$_file_ssid" = "$REAL_HOSTNAME" ] && [ "$_file_psk" = "$_PSK_KF" ] \
       && [ "$_file_iface" = "$_AP_IFACE" ] \
       && [ "$_file_channel" = "$_want_channel" ] \
       && sudo grep -q '^wps-method=1' "$_HOTSPOT_FILE" 2>/dev/null; then
      _need_write=0
    fi
  fi

  if [ "$_need_write" = "1" ]; then
    # Verify AP interface exists
    if [ "$_AP_IFACE" = "ap0" ] && ! iw dev ap0 info &>/dev/null; then
      echo "[physicar] WARNING: Could not create AP interface" >&2
      exit 1
    fi
    sudo tee "$_HOTSPOT_FILE" > /dev/null <<HOTSPOT_KF
[connection]
id=physicar-hotspot
uuid=$(cat /proc/sys/kernel/random/uuid)
type=wifi
interface-name=${_AP_IFACE}
autoconnect=false

[wifi]
ssid=${REAL_HOSTNAME}
mode=ap
${_ap_band_kf}
${_ap_channel_kf}

[wifi-security]
key-mgmt=wpa-psk
proto=rsn
pairwise=ccmp
group=ccmp
pmf=1
# Disable WPS advertisement — Windows otherwise prompts for a router PIN
# instead of the passphrase when connecting to the hotspot.
wps-method=1
psk=${_PSK_KF}

[ipv4]
method=shared
address1=${_AP_IP}/24

[ipv6]
method=auto
addr-gen-mode=default

[proxy]
HOTSPOT_KF
    sudo chmod 600 "$_HOTSPOT_FILE"
    sudo nmcli connection reload 2>/dev/null
    sleep 1
    echo "[physicar] Hotspot keyfile written (iface=${_AP_IFACE})"
  fi

  # ── 7. Start hotspot ──
  _hotspot_on() {  # is the hotspot active on interface $1?
    sudo nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null \
      | grep -qx "physicar-hotspot:$1"
  }
  # NetworkManager refuses an activation on an interface it still lists as
  # unavailable — a USB radio it saw a moment ago, a freshly made ap0. Usually
  # 2-4 s; 17 s when its first try to reach wpa_supplicant times out.
  _nm_wait_ready() {
    local _i _st
    for _i in $(seq 30); do
      _st=$(nmcli -t -f GENERAL.STATE device show "$1" 2>/dev/null \
        | sed -n 's/^GENERAL\.STATE:\([0-9]*\).*/\1/p')
      [ "${_st:-0}" -ge 30 ] && return 0
      sleep 1
    done
    return 1
  }

  if ! _hotspot_on "$_AP_IFACE"; then
    _nm_wait_ready "$_AP_IFACE"
    sudo nmcli connection up physicar-hotspot &>/dev/null && \
      echo "[physicar] Hotspot: $REAL_HOSTNAME (${_AP_IFACE}, ${_AP_IP})" || \
      echo "[physicar] WARNING: Hotspot failed to start" >&2
  else
    echo "[physicar] Hotspot already running: $REAL_HOSTNAME"
  fi

  # USB WiFi could not start the AP → fall back to the onboard radio, as the
  # hot-plug script does, rather than leave the robot without its SSID. The
  # USB radio gets another try when it is re-plugged and at the next boot.
  if [ "$_AP_INDEPENDENT" = "1" ] && ! _hotspot_on "$_AP_IFACE"; then
    echo "[physicar] WARNING: Hotspot failed on ${_AP_IFACE} — falling back to ap0" >&2
    if ! iw dev ap0 info &>/dev/null; then
      sudo iw dev wlan0 interface add ap0 type __ap 2>/dev/null || true
    fi
    # No band/channel: ap0 shares the onboard radio and follows the STA channel
    sudo sed -i -e 's/^interface-name=.*/interface-name=ap0/' \
      -e '/^band=/d' -e '/^channel=/d' "$_HOTSPOT_FILE"
    sudo nmcli connection load "$_HOTSPOT_FILE" &>/dev/null
    _AP_IFACE="ap0"
    _ap_channel_kf=""
    _nm_wait_ready ap0
    sudo nmcli connection up physicar-hotspot &>/dev/null && \
      echo "[physicar] Hotspot: $REAL_HOSTNAME (${_AP_IFACE}, ${_AP_IP})" || \
      echo "[physicar] WARNING: Hotspot failed to start on ap0 too" >&2
  fi

  # Channel verify. On the shared-phy ap0 the firmware puts the AP on whatever
  # channel wlan0 happens to be scanning at activation time (single-channel
  # phy) and ignores the requested one — at boot the STA is mid-scan, so the
  # hotspot lands on a 2.4 GHz channel even though 5 GHz was configured.
  # Re-activating once the scan has quieted lands on the requested channel
  # and stays there (measured: scan-race -> ch3, re-up -> ch36, later STA
  # scans do not move it). Empty request = follow-STA branch, nothing to check.
  _want_channel="${_ap_channel_kf#channel=}"
  if [ -n "$_want_channel" ]; then
    for _try in 1 2 3; do
      _got_channel=$(iw dev "$_AP_IFACE" info 2>/dev/null | awk '/channel/ {print $2}')
      [ "$_got_channel" = "$_want_channel" ] && break
      sleep 4
      sudo nmcli connection down physicar-hotspot &>/dev/null
      sleep 1
      sudo nmcli connection up physicar-hotspot &>/dev/null
      sleep 3
    done
    _got_channel=$(iw dev "$_AP_IFACE" info 2>/dev/null | awk '/channel/ {print $2}')
    if [ "$_got_channel" = "$_want_channel" ]; then
      echo "[physicar] Hotspot channel verified: ${_got_channel}"
    else
      echo "[physicar] WARNING: Hotspot on channel ${_got_channel:-?} (requested ${_want_channel})" >&2
    fi
  fi

  # ── 8. Update avahi/mDNS to use correct AP interface ──
  sudo mkdir -p /etc/avahi
  if [ -f /etc/avahi/avahi-daemon.conf ]; then
    _avahi_iface=$(grep -m1 '^allow-interfaces=' /etc/avahi/avahi-daemon.conf 2>/dev/null | cut -d= -f2)
    if [ "$_avahi_iface" != "$_AP_IFACE" ]; then
      sudo sed -i \
        -e "s/^#*allow-interfaces=.*/allow-interfaces=${_AP_IFACE}/" \
        -e 's/^#*deny-interfaces=.*/deny-interfaces=wlan0,eth0/' \
        /etc/avahi/avahi-daemon.conf
      grep -q '^allow-interfaces=' /etc/avahi/avahi-daemon.conf || \
        sudo sed -i "/^\[server\]/a allow-interfaces=${_AP_IFACE}" /etc/avahi/avahi-daemon.conf
      grep -q '^deny-interfaces=' /etc/avahi/avahi-daemon.conf || \
        sudo sed -i '/^\[server\]/a deny-interfaces=wlan0,eth0' /etc/avahi/avahi-daemon.conf
      sudo systemctl restart avahi-daemon &>/dev/null || true
      echo "[physicar] Avahi updated: allow-interfaces=${_AP_IFACE}"
    fi
  fi
) &

# ── Hotspot keeper ──
# The hotspot is the way in when nothing else works. Two things left it unusable
# for minutes or until reboot; this loop (root, a look every 5 s) deals with both.
#
# 1. The hotspot goes down. It was brought up only at boot and on a USB WiFi
#    plug: after a NetworkManager restart it stayed down until reboot
#    (2026-11-25). A hotspot that had been up for 2 minutes is brought back —
#    once. On the onboard radio a hotspot start that fails takes wlan0's own
#    link down with it (measured), so one that does not hold is left alone; with
#    no WiFi link for 2 minutes there is nothing to lose and it is tried again.
#    The hot-plug script does the work (same lock as the setup above).
#
# 2. A client that vanished without signing off (lid closed, adapter pulled, out
#    of range) stays on the access point's list, and the onboard chip's firmware
#    (CYW43455 7.45.265; RPi-Distro/firmware-nonfree issue 49, open) leaves that
#    client's next sign-in unanswered: it cannot come back while the entry is
#    there, and its own tries make the entry look active to the access point's
#    5-minute inactivity check (2026-11-25: 15 failed tries in 10 minutes,
#    connected 12 s after the entry was removed). So every listed client is
#    asked directly at each look (the kernel's ARP probe: a live one answers
#    within 0.1 s, a dead one is given up on after 3 tries, 3 s); one that
#    leaves three looks in a row unanswered and sends no data either is taken
#    off the list, 15-20 s after it vanished. That is longer than a client
#    itself waits before it declares the link lost, and one taken off by
#    mistake signs in again by itself.
sudo bash -s -- "$PHYSICAR_ROS_DIR/deploy/real/usr/local/bin/physicar-wifi-hotspot-migrate.sh" <<'KEEPER' &
migrate=$1
armed=0    # 1 = the hotspot has held for 2 minutes: bring it back when it goes
up=0       # looks in a row with the hotspot up
nosta=0    # looks in a row with wlan0 not linked
declare -A addr rx asked silent   # per client: address, data counter, asked at the last look, unanswered looks in a row

drop_silent_clients() {   # $1 = the hotspot's interface
  local dev=$1 mac n a
  local -A listed=()
  while read -r mac n; do
    [ -n "$mac" ] || continue
    listed[$mac]=1
    a=$(ip -4 neigh show dev "$dev" 2>/dev/null | awk -v m="$mac" '$2 == "lladdr" && $3 == m { print $1; exit }')
    [ -n "$a" ] && addr[$mac]=$a
    if [ -z "${addr[$mac]:-}" ]; then      # never seen talking to us: the address the hotspot leased it
      addr[$mac]=$(awk -v m="$mac" '$2 == m { print $3; exit }' "/var/lib/NetworkManager/dnsmasq-$dev.leases" 2>/dev/null)
    fi
    a=${addr[$mac]:-}
    if [ "$n" != "${rx[$mac]:-}" ]; then   # data arrived since the last look (an answer to our question counts)
      rx[$mac]=$n; silent[$mac]=0
    elif [ "${asked[$mac]:-0}" = 1 ]; then
      case "$(ip -4 neigh show "$a" dev "$dev" 2>/dev/null | awk '{ print $NF; exit }')" in
        REACHABLE) silent[$mac]=0 ;;
        FAILED|INCOMPLETE) silent[$mac]=$(( ${silent[$mac]:-0} + 1 )) ;;
      esac
    fi
    asked[$mac]=0
    [ -n "$a" ] || continue                # no address known: nothing to ask
    if [ "${silent[$mac]:-0}" -ge 3 ]; then
      echo "[physicar] Hotspot client $mac does not answer any more — taking it off the list so it can sign in again"
      [ "$(wpa_cli -i "$dev" deauthenticate "$mac" 2>/dev/null </dev/null)" = "OK" ] \
        || iw dev "$dev" station del "$mac" >/dev/null 2>&1
      silent[$mac]=0
      continue
    fi
    ip neigh replace "$a" lladdr "$mac" dev "$dev" nud probe 2>/dev/null && asked[$mac]=1
  done < <(iw dev "$dev" station dump 2>/dev/null | awk '/^Station/ { if (m) print m, r; m = $2; r = "-" } /rx packets:/ { r = $3 } END { if (m) print m, r }')
  for mac in "${!rx[@]}"; do
    [ -n "${listed[$mac]:-}" ] || unset "rx[$mac]" "addr[$mac]" "asked[$mac]" "silent[$mac]"
  done
}

while sleep 5; do
  [ -e /run/physicar/hotspot-boot-done ] || continue
  # no answer (NetworkManager restarting) is not "down": look again next time
  active=$(nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null </dev/null) || continue
  if iw dev wlan0 link 2>/dev/null | grep -q 'freq:'; then nosta=0; else nosta=$(( nosta + 1 )); fi
  if printf '%s\n' "$active" | grep -q '^physicar-hotspot:'; then
    up=$(( up + 1 ))
    [ "$up" -ge 24 ] && armed=1
    dev=$(printf '%s\n' "$active" | sed -n 's/^physicar-hotspot://p' | head -n 1)
    [ -n "$dev" ] && drop_silent_clients "$dev"
    continue
  fi
  up=0
  [ "$armed" = 1 ] || [ "$nosta" -ge 24 ] || continue
  armed=0
  nosta=0
  echo "[physicar] Hotspot is down — bringing it back"
  "$migrate" restore >/dev/null 2>&1 </dev/null
  # 75 = it could not even try (NetworkManager away): ask again at the next look
  [ $? = 75 ] && armed=1
done
KEEPER

# ────────────────── Virtual Display + VNC ──────────────────

# VirtualGL: redirect OpenGL from Xvfb(:1) to GPU on Xorg(:0)
export VGL_DISPLAY=:0
export LD_PRELOAD=/usr/lib/libvglfaker.so
export XDG_RUNTIME_DIR=/tmp/runtime-$(id -u)
mkdir -p "$XDG_RUNTIME_DIR"

if ! pgrep -x Xvfb > /dev/null 2>&1; then
  Xvfb :1 -screen 0 800x600x24 &>/dev/null &
  sleep 1
fi
if ! pgrep -x openbox > /dev/null 2>&1; then
  DISPLAY=:1 openbox &>/dev/null &
fi
DISPLAY=:1 bash "$PHYSICAR_ROS_DIR/deploy/vnc/set-wallpaper.sh" &>/dev/null &
if ! pgrep -x tint2 > /dev/null 2>&1; then
  DISPLAY=:1 tint2 &>/dev/null &
fi
bash "$PHYSICAR_ROS_DIR/deploy/vnc/rviz-default.sh"

if ! pgrep -x x11vnc > /dev/null 2>&1; then
  x11vnc -display :1 -forever -shared -nopw -rfbport 5901 -bg -o /dev/null
fi
if ! pgrep -f novnc_proxy > /dev/null 2>&1; then
  /usr/share/novnc/utils/novnc_proxy --vnc localhost:5901 --listen 6080 &>/dev/null &
fi

# Bluetooth auto-pair agent
if command -v bt-agent >/dev/null 2>&1 && ! pgrep -x bt-agent >/dev/null; then
  sudo bt-agent --capability=NoInputNoOutput &>/dev/null &
fi

# ────────────────── Nginx Auth Maps ──────────────────

# Preserve BOOT_TOKEN across restarts (only regenerate on reboot)
# /run/ is tmpfs — cleared on reboot, so token file absence = fresh boot
BOOT_TOKEN_FILE="/run/physicar/boot_token"
if [ -f "$BOOT_TOKEN_FILE" ]; then
  BOOT_TOKEN=$(cat "$BOOT_TOKEN_FILE")
else
  BOOT_TOKEN=$(head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 24)
  echo "$BOOT_TOKEN" > "$BOOT_TOKEN_FILE"
fi
echo "$BOOT_TOKEN" | sudo tee /etc/nginx/html/boot_token > /dev/null
sudo chmod 644 /etc/nginx/html/boot_token

# A map key that matches exactly this string and nothing else: an anchored,
# case-sensitive regex ("~^...$"). A plain key would be matched ignoring case,
# read as a regex when it starts with "~", lose a leading "\" and collide with
# map's own words (default, hostnames, include, volatile). Every character but
# a letter or digit is escaped for PCRE ("\x" is that character), and that
# backslash once more for nginx's quoted string, where '\' '"' "'" also need one.
# With a second argument each of these characters may come as %XX as well: nginx
# takes ?password= as it was sent, and programs encode different ones of them.
nginx_exact_key() {
  local LC_ALL=C s="$1" out="" c i k
  for (( i=0; i<${#s}; i++ )); do
    c="${s:i:1}"
    case "$c" in
      [A-Za-z0-9]) out+="$c"; continue ;;
      \\|\"|\') k="\\\\\\$c" ;;
      *) k="\\\\$c" ;;
    esac
    [ -z "${2:-}" ] || printf -v k '(?:%s|%%(?i:%02x))' "$k" "'$c"
    out+="$k"
  done
  printf '"~^%s$"' "$out"
}

# JavaScript's encodeURIComponent for printable ASCII: static/login.html stores
# the password that way in the cookie (a raw ';' would end the cookie value).
uri_component() {
  local LC_ALL=C s="$1" out="" c i
  for (( i=0; i<${#s}; i++ )); do
    c="${s:i:1}"
    case "$c" in
      [A-Za-z0-9_.!~*\'\(\)-]) out+="$c" ;;
      *) printf -v c '%%%02X' "'$c"; out+="$c" ;;
    esac
  done
  printf '%s' "$out"
}

publish_nginx_map() {
  local target="$1" content="$2" tmp backup
  tmp="${target}.tmp"
  backup="${target}.bak"
  printf '%s\n' "$content" | sudo tee "$tmp" > /dev/null
  if [ -f "$target" ]; then sudo cp -p "$target" "$backup"; fi
  sudo mv "$tmp" "$target"
  if ! sudo nginx -t 2>/dev/null; then
    echo "[physicar] nginx -t failed after writing $target; restoring" >&2
    if [ -f "$backup" ]; then sudo mv "$backup" "$target"; else sudo rm -f "$target"; fi
    return 1
  fi
  sudo rm -f "$backup"
  return 0
}

publish_auth_maps() {
  publish_nginx_map /etc/nginx/conf.d/physicar_password.map "$(nginx_exact_key "$PASSWORD" encoded) 1;" || true
  publish_nginx_map /etc/nginx/conf.d/physicar_session.map \
    "$(nginx_exact_key "$(uri_component "$PASSWORD").${BOOT_TOKEN}") 1;" || true
  publish_nginx_map /etc/nginx/conf.d/physicar_boot.map     "\"${BOOT_TOKEN}\" 1;" || true
}
publish_auth_maps
sudo nginx -s reload 2>/dev/null || true

# ────────────────── LE Cert Fetcher ──────────────────

CERT_URL="https://real-cert.physicar.ai/current"
LE_CRT="/etc/nginx/ssl/le.crt"
LE_KEY="/etc/nginx/ssl/le.key"
LE_FP_FILE="/var/lib/physicar/cert-fingerprint"
LE_VALID_FLAG="/run/physicar/le-cert-valid"
SS_CRT="/etc/nginx/ssl/physicar.crt"
SS_KEY="/etc/nginx/ssl/physicar.key"
CERT_INFO_FILE="/etc/nginx/html/cert_info"
CERT_MAP_FILE="/etc/nginx/conf.d/physicar_cert.map"

# What the certificate on disk says, for the gate in front of
# https://real.physicar.ai/ (nginx site file, static/internet.html). The dates
# are not judged here: an offline robot has no clock to judge them with, the
# visiting browser does it. nginx learns the new id before the page can hand
# it out.
publish_cert_info() {
  local id="" nb="" na="" info
  if [ -f "$LE_CRT" ] && ! sudo cmp -s "$SS_CRT" "$LE_CRT" 2>/dev/null \
     && sudo openssl x509 -in "$LE_CRT" -noout -ext subjectAltName 2>/dev/null | grep -q 'real\.physicar\.ai'; then
    id=$(sudo openssl x509 -in "$LE_CRT" -noout -fingerprint -sha256 2>/dev/null \
           | sed 's/^.*=//' | tr -d ':' | tr 'A-F' 'a-f' | cut -c1-32)
    nb=$(sudo openssl x509 -in "$LE_CRT" -noout -startdate -dateopt iso_8601 2>/dev/null | sed -e 's/^.*=//' -e 's/ /T/')
    na=$(sudo openssl x509 -in "$LE_CRT" -noout -enddate -dateopt iso_8601 2>/dev/null | sed -e 's/^.*=//' -e 's/ /T/')
    case "$id" in ""|*[!0-9a-f]*) id="" ;; esac
    [ -n "$nb" ] && [ -n "$na" ] || id=""
  fi
  if [ -n "$id" ]; then
    info="{\"id\":\"$id\",\"not_before\":\"$nb\",\"not_after\":\"$na\"}"
  else
    info='{"id":""}'
  fi
  [ -f "$CERT_MAP_FILE" ] && [ "$(cat "$CERT_INFO_FILE" 2>/dev/null)" = "$info" ] && return 0
  if [ -n "$id" ]; then
    publish_nginx_map "$CERT_MAP_FILE" "\"$id\" 1;" || return 1
  else
    publish_nginx_map "$CERT_MAP_FILE" "# no certificate" || return 1
  fi
  sudo nginx -s reload 2>/dev/null || true
  printf '%s\n' "$info" | sudo tee "${CERT_INFO_FILE}.tmp" > /dev/null
  sudo chmod 644 "${CERT_INFO_FILE}.tmp"
  sudo mv "${CERT_INFO_FILE}.tmp" "$CERT_INFO_FILE"
}

le_cert_ok() {
  [ -f "$LE_CRT" ] && [ -f "$LE_KEY" ] || return 1
  sudo openssl x509 -in "$LE_CRT" -noout -checkend 0 >/dev/null 2>&1 || return 1
  sudo openssl x509 -in "$LE_CRT" -noout -ext subjectAltName 2>/dev/null \
    | grep -q 'real\.physicar\.ai' || return 1
  return 0
}

le_revert_to_self_signed() {
  sudo rm -f "$LE_VALID_FLAG" "$LE_FP_FILE"
  [ -f "$SS_CRT" ] && [ -f "$SS_KEY" ] || return 0
  if ! sudo cmp -s "$SS_CRT" "$LE_CRT" 2>/dev/null; then
    sudo cp -p "$SS_CRT" "${LE_CRT}.new" && sudo mv "${LE_CRT}.new" "$LE_CRT"
    sudo cp -p "$SS_KEY" "${LE_KEY}.new" && sudo mv "${LE_KEY}.new" "$LE_KEY"
    sudo chmod 600 "$LE_KEY" 2>/dev/null || true
    sudo nginx -t >/dev/null 2>&1 && sudo nginx -s reload >/dev/null 2>&1 || true
  fi
  publish_cert_info || true
}

le_install_new() {
  local new_crt="$1" new_key="$2" expected_fp="$3"
  local actual_fp
  actual_fp=$(sudo openssl x509 -in "$new_crt" -noout -fingerprint -sha256 2>/dev/null \
                | sed 's/^.*=//' | tr 'A-F' 'a-f')
  [ -n "$actual_fp" ] || return 1
  if [ "sha256:$actual_fp" != "$expected_fp" ]; then return 1; fi
  if ! sudo openssl x509 -in "$new_crt" -noout -checkend 0 >/dev/null 2>&1; then return 1; fi
  local k_hash c_hash
  k_hash=$(sudo openssl pkey -in "$new_key" -pubout -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1)
  c_hash=$(sudo openssl x509 -in "$new_crt" -pubkey -noout 2>/dev/null \
             | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1)
  if [ -z "$k_hash" ] || [ "$k_hash" != "$c_hash" ]; then return 1; fi
  sudo chmod 600 "$new_key"; sudo chmod 644 "$new_crt"
  sudo mv "$new_crt" "$LE_CRT"; sudo mv "$new_key" "$LE_KEY"
  printf '%s\n' "$expected_fp" | sudo tee "${LE_FP_FILE}.new" > /dev/null
  sudo mv "${LE_FP_FILE}.new" "$LE_FP_FILE"
  return 0
}

# Returns 0 when the robot holds the certificate the server currently offers,
# 1 when that could not be established (offline, clock not set yet, bad download).
fetch_cert_once() {
  local meta="/tmp/physicar-cert-meta.json"
  local new_crt="${LE_CRT}.new" new_key="${LE_KEY}.new"
  if le_cert_ok; then sudo touch "$LE_VALID_FLAG"; else le_revert_to_self_signed; fi
  curl -fsS --max-time 5 -o "$meta" "$CERT_URL/meta.json" 2>/dev/null || return 1
  local remote_fp
  remote_fp=$(jq -r '.fingerprint // empty' "$meta" 2>/dev/null)
  rm -f "$meta"
  [ -n "$remote_fp" ] || return 1
  if le_cert_ok; then
    local local_fp; local_fp=$(cat "$LE_FP_FILE" 2>/dev/null)
    [ "$local_fp" = "$remote_fp" ] && return 0
  fi
  sudo rm -f "$new_crt" "$new_key"
  sudo curl -fsS --max-time 15 -o "$new_crt" "$CERT_URL/fullchain.pem" 2>/dev/null \
    && sudo curl -fsS --max-time 15 -o "$new_key" "$CERT_URL/privkey.pem" 2>/dev/null \
    || { sudo rm -f "$new_crt" "$new_key"; return 1; }
  if ! le_install_new "$new_crt" "$new_key" "$remote_fp"; then
    sudo rm -f "$new_crt" "$new_key"; return 1
  fi
  if sudo nginx -t >/dev/null 2>&1; then
    sudo nginx -s reload >/dev/null 2>&1 || true
    sudo touch "$LE_VALID_FLAG"
  fi
  publish_cert_info || true
  return 0
}

# A certificate handed over by a browser (POST /network/cert-offer,
# physicar_webserver/cert_offer.py). A browser that visited physicar.ai while
# online carries the current certificate in cookies and offers it on the
# robot's own Wi-Fi, where neither the robot nor the laptop has internet. The
# web server only rebuilds the two files from the cookies; whether they are
# installed is decided here, on private copies, and an accepted certificate
# goes through le_install_new like a downloaded one:
#   - its chain leads to a root of the system trust store, for a server, for
#     real.physicar.ai. The dates are left out of that check (the clock of an
#     offline robot is behind); "already expired by this robot's clock" still
#     refuses, as it does for a download;
#   - it expires later than the certificate the robot has (the self-signed
#     stand-in counts as none);
#   - the key belongs to it.
# Otherwise nothing changes. The verdict (one word) goes back to the web server.
OFFER_DIR="/run/physicar/cert-offer"

offered_cert_verdict() {
  local new_crt="${LE_CRT}.new" new_key="${LE_KEY}.new" new_end cur_end fp
  sudo openssl verify -no_check_time -purpose sslserver -verify_hostname real.physicar.ai \
      -untrusted "$new_crt" "$new_crt" >/dev/null 2>&1 || { echo untrusted; return; }
  sudo openssl x509 -in "$new_crt" -noout -checkend 0 >/dev/null 2>&1 || { echo expired; return; }
  # Both dates are printed as "YYYY-MM-DD HH:MM:SSZ": comparing the text compares the time.
  new_end=$(sudo openssl x509 -in "$new_crt" -noout -enddate -dateopt iso_8601 2>/dev/null | sed 's/^.*=//')
  [ -n "$new_end" ] || { echo untrusted; return; }
  if [ -f "$LE_CRT" ] && ! sudo cmp -s "$SS_CRT" "$LE_CRT" 2>/dev/null; then
    cur_end=$(sudo openssl x509 -in "$LE_CRT" -noout -enddate -dateopt iso_8601 2>/dev/null | sed 's/^.*=//')
    if [ -n "$cur_end" ] && ! [[ "$new_end" > "$cur_end" ]]; then echo not_newer; return; fi
  fi
  fp=$(sudo openssl x509 -in "$new_crt" -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//' | tr 'A-F' 'a-f')
  # Keep the pair in use: it comes back if nginx does not take the new one.
  if ! { sudo cp -p "$LE_CRT" "${LE_CRT}.old" && sudo cp -p "$LE_KEY" "${LE_KEY}.old"; } 2>/dev/null; then
    sudo rm -f "${LE_CRT}.old" "${LE_KEY}.old"
  fi
  if ! le_install_new "$new_crt" "$new_key" "sha256:$fp"; then
    sudo rm -f "${LE_CRT}.old" "${LE_KEY}.old"; echo key_mismatch; return
  fi
  if ! sudo nginx -t >/dev/null 2>&1; then
    if sudo test -f "${LE_CRT}.old"; then
      sudo mv "${LE_CRT}.old" "$LE_CRT"; sudo mv "${LE_KEY}.old" "$LE_KEY"
    fi
    sudo rm -f "$LE_FP_FILE"
    echo nginx; return
  fi
  sudo rm -f "${LE_CRT}.old" "${LE_KEY}.old"
  sudo nginx -s reload >/dev/null 2>&1 || true
  sudo touch "$LE_VALID_FLAG"
  publish_cert_info || true
  echo installed
}

install_offered_cert() {
  local req="$OFFER_DIR/request" id verdict
  [ -f "$req" ] || return 0
  id=$(head -c 64 "$req" 2>/dev/null | tr -cd '0-9a-f')
  # Private copies first: what is checked is what gets installed.
  sudo rm -f "${LE_CRT}.new" "${LE_KEY}.new"
  if sudo cp "$OFFER_DIR/fullchain.pem" "${LE_CRT}.new" 2>/dev/null \
     && sudo cp "$OFFER_DIR/privkey.pem" "${LE_KEY}.new" 2>/dev/null \
     && sudo chmod 600 "${LE_KEY}.new"; then
    verdict=$(offered_cert_verdict | tail -n 1)
  else
    verdict="missing"
  fi
  sudo rm -f "${LE_CRT}.new" "${LE_KEY}.new"
  rm -f "$req" "$OFFER_DIR/fullchain.pem" "$OFFER_DIR/privkey.pem"
  printf '%s %s\n' "$id" "${verdict:-missing}" > "$OFFER_DIR/result.tmp" 2>/dev/null \
    && mv "$OFFER_DIR/result.tmp" "$OFFER_DIR/result"
  return 0
}

# Fetch shortly after boot and at once when the network changes (USR1 from the
# NetworkManager dispatcher, /network/cert-refresh). A failed try is repeated
# soon (5 s, doubling up to 3 min): on a robot that was off for a long time the
# first try fails only because the clock has not been set yet. Once up to date,
# look again every 6 hours. USR1 also announces a certificate offered by a
# browser (/network/cert-offer): it is looked at before the download is tried,
# and again after it in case it arrived meanwhile.
(
  SLEEP_PID=""
  CERT_WAIT=5
  trap 'CERT_WAIT=0; [ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null; SLEEP_PID=""' USR1
  echo "$BASHPID" > /run/physicar/cert-fetcher.pid
  while true; do
    sleep "$CERT_WAIT" & SLEEP_PID=$!; wait "$SLEEP_PID" 2>/dev/null; SLEEP_PID=""
    install_offered_cert
    if fetch_cert_once; then
      CERT_WAIT=21600
    elif [ "$CERT_WAIT" -lt 5 ] || [ "$CERT_WAIT" -gt 180 ]; then
      CERT_WAIT=5
    else
      CERT_WAIT=$(( CERT_WAIT * 2 )); [ "$CERT_WAIT" -gt 180 ] && CERT_WAIT=180
    fi
    install_offered_cert
  done
) &

if ! le_cert_ok; then le_revert_to_self_signed; fi
publish_cert_info || true

# ────────────────── Ownership ──────────────────

# Beside the rest of the start: 20,000 entries to read, 4-6 s. The first step that writes there (update, build) waits for it.
sudo chown -R physicar:physicar "$PHYSICAR_WS" &
OWNERSHIP_PID=$!

echo "[physicar] Root initialization complete."

# ════════════════════════════════════════════════════════════════════════════
#  User-level services (code-server, ROS, kiosk, updater, watchdog)
# ════════════════════════════════════════════════════════════════════════════

# ────────────────── code-server ──────────────────

# ~/physicar_ws is the student's — created ONCE by install-real.sh and never
# written by boot/update flows. Its shipped content (tutorials/, agent/, the
# app.physicar bookmark) is installed and kept by the PhysiCar panel.

CODE_USER_DIR="$HOME/.local/share/code-server/User"
mkdir -p "$CODE_USER_DIR"
if [ ! -f "$CODE_USER_DIR/settings.json" ]; then
cat > "$CODE_USER_DIR/settings.json" <<'CODE_SETTINGS'
{
  "chat.disableAIFeatures": true,
  "chat.sendElementsToChat.enabled": false,
  "workbench.startupEditor": "none",
  "workbench.welcomePage.walkthroughs.openOnInstall": false,
  "editor.fontSize": 14,
  "editor.tabSize": 4,
  "files.autoSave": "afterDelay",
  "python.defaultInterpreterPath": "/usr/bin/python3",
  "simpleBrowser.focusLockIndicator.enabled": false,
  "telemetry.telemetryLevel": "off"
}
CODE_SETTINGS
fi

# ── code-server settings convergence (idempotent, every boot) ──
# The seed (deploy/*/home/.../User/settings.json) is copied ONCE; a key added to the
# seed later never reaches an existing instance (install-sim.sh pointed at a "boot
# merge" that did not exist). Only one key is converged on purpose — the AI chat
# switch: without it the stock Chat view sits next to PHYSICAR AI in the secondary
# side bar. A missing key is inserted; a key the user set (true or false) is left
# alone. Text insertion after the first "{" keeps comments and formatting intact.
converge_codeserver_settings() {
  local f="$1"
  [ -f "$f" ] && [ ! -L "$f" ] || return 0
  grep -q '"chat.disableAIFeatures"' "$f" && return 0
  python3 - "$f" <<'PYSET' || echo "[settings] WARNING: could not insert chat.disableAIFeatures"
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
i = s.find("{")
if i < 0: sys.exit(1)
nl = "\n" if "\n" in s[i:i + 3] else ""
s = s[:i + 1] + nl + '  "chat.disableAIFeatures": true,' + (nl or " ") + s[i + 1:].lstrip("\n") if nl else s[:i + 1] + ' "chat.disableAIFeatures": true,' + s[i + 1:]
open(p, "w", encoding="utf-8").write(s)
print("[settings] chat.disableAIFeatures: true added to " + p)
PYSET
}
converge_codeserver_settings "$CODE_USER_DIR/settings.json"
# Second pass ~90s later (code-server is started by physicar-code.service): a settings.json
# editor restored at startup can save its pre-boot content over the file and undo the line above.
( sleep 90; converge_codeserver_settings "$CODE_USER_DIR/settings.json" ) >/dev/null 2>&1 &

# code-server is managed by physicar-code.service

# ── code-server version convergence (repo pin, idempotent) ──
# deploy/code-server-pin is the single source of truth: the version that the patches below are
# made for. Before raising it, download the new release tar and grep that the patch patterns
# (B/C·folder) and branding paths still hold.
# No start waits for it (over 200 MB): updater.sh fetches and unpacks it while the robot runs
# (fetch_editor), the next start switches over. That start runs this script from the release that
# raised the pin, so version and patches always belong together, whatever release the robot comes
# from. (Up to 2.1.11 the file was called code-server-version, and the old script put its version
# in right after an update, with the old patches.)
# Here it is only looked at (CS_NEW), the blocks below patch it, switch_codeserver makes it the
# installed one. A power cut before that: the next start does the same again.
converge_codeserver_version() {
  local dir
  CS_NEW=""
  CS_PIN=$(tr -d '[:space:]' < "$PHYSICAR_ROS_DIR/deploy/code-server-pin" 2>/dev/null || true)
  # The first --version line can be a config-file creation log line — pick only the version line
  CS_CUR=$(/usr/local/bin/code-server --version 2>/dev/null | grep -oEm1 '^[0-9]+\.[0-9]+\.[0-9]+' || true)
  # nginx serves the workbench bundles from /usr/local/lib/code-server/lib/vscode
  # (integrity serving, sites-available/physicar): keep that path on the installed release
  if [ -n "$CS_CUR" ] && [ -d "/usr/local/lib/code-server-$CS_CUR/lib/vscode" ]; then
    sudo ln -sfn "/usr/local/lib/code-server-$CS_CUR" /usr/local/lib/code-server
  fi
  [ -n "$CS_PIN" ] && [ "$CS_PIN" != "$CS_CUR" ] || return 0
  dir="/usr/local/lib/code-server-$CS_PIN"
  # one that does not run is no good: fetched again
  [ "$("$dir/bin/code-server" --version 2>/dev/null | grep -oEm1 '^[0-9]+\.[0-9]+\.[0-9]+' || true)" = "$CS_PIN" ] || sudo rm -rf "$dir"
  # without an editor that runs, this start does wait
  [ -n "$CS_CUR" ] || timeout 300 bash "$PHYSICAR_ROS_DIR/updater.sh" --editor || true
  [ -d "$dir" ] || return 0
  echo "[code-server] ${CS_CUR:-none} -> $CS_PIN"
  CS_NEW="$dir/bin/code-server"
}
converge_codeserver_version

# ── Switch to the new code-server ──
# Called when the blocks below have patched its files: a browser keeps them for a year, unpatched
# ones as well.
switch_codeserver() {
  local d
  if [ -n "$CS_NEW" ]; then
    # the panel's built-in copy comes along: when a student removed his own, it is the only one
    sudo cp -r /usr/local/lib/code-server/lib/vscode/extensions/physicar-ext-* \
      "/usr/local/lib/code-server-$CS_PIN/lib/vscode/extensions/" 2>/dev/null || true
    sync   # all of it is on the card before anything leads to it
    sudo ln -sfn "$CS_NEW" /usr/local/bin/code-server
    sudo ln -sf /usr/local/bin/code-server /usr/local/bin/code
    sudo ln -sfn "/usr/local/lib/code-server-$CS_PIN" /usr/local/lib/code-server
    sudo systemctl restart physicar-code.service 2>/dev/null || true
    CS_NEW=""; CS_CUR="$CS_PIN"
    echo "[code-server] now $CS_PIN"
  fi
  [ -n "$CS_PIN" ] && [ "$CS_PIN" = "$CS_CUR" ] || return 0
  # SD card space: the version before (one directory each) goes, and what a power cut left
  for d in /usr/local/lib/code-server-*; do
    [ "$d" = "/usr/local/lib/code-server-$CS_PIN" ] || sudo rm -rf "$d"
  done
  rm -f "$PHYSICAR_WS"/.physicar-editor-*
}

# ── Webview microphone/camera patch (idempotent, every boot) ──
# VS Code's webview iframes don't delegate mic/cam permission, blocking
# getUserMedia in every webview below them (extension panels, app.physicar).
# The install script patches once, but a code-server UPDATE restores the
# bundle — so re-apply here on every boot (no-op when already patched).
patch_codeserver_webview_media() {
  local cs_bin cs_vscode
  cs_bin=$(readlink -f "${CS_NEW:-$(command -v code-server)}" 2>/dev/null) || return 0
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
      sudo sed -i "s/$A_OLD/$A_NEW/g" "$f" && changed=1
    fi
    if grep -qF "$B_OLD" "$f" && ! grep -qF "$B_HAS" "$f"; then
      sudo sed -i "s/$B_OLD/$B_NEW/g" "$f" && changed=1
    fi
    if grep -qF "$C_OLD" "$f" && ! grep -qF "$C_HAS" "$f"; then
      sudo sed -i "s|$C_OLD|$C_NEW|g" "$f" && changed=1
    fi
    [ "$changed" = "1" ] && n=$((n+1))
  done < <(grep -rlF -e "$A_OLD" -e "$B_OLD" -e "$C_OLD" "$cs_vscode/out" 2>/dev/null)
  echo "[media-patch] patched $n file(s) under $cs_vscode/out"

  # Pattern C edits the inline bootstrap script of the webview pre/index.html,
  # whose sha256 is pinned in the same file's CSP meta tag. Recompute the hash
  # or the browser blocks the script and every webview renders blank
  # (extension panels, app.physicar viewer).
  while IFS= read -r f; do
    # sudo: the bundle is root-owned and this section runs as physicar — a
    # bare python3 write dies on PermissionError, silently eaten by `|| true`.
    sudo python3 - "$f" <<'CSPFIX' || true
import os, sys, re, hashlib, base64
p = sys.argv[1]
t = open(p, encoding='utf-8').read()
m = re.search(r"<script(?![^>]*\bsrc=)[^>]*>(.*?)</script>", t, re.S)
if m:
    h = base64.b64encode(hashlib.sha256(m.group(1).encode()).digest()).decode()
    new, n = re.subn(r"'sha256-[A-Za-z0-9+/=]+'", "'sha256-%s'" % h, t)
    if n and new != t:
        open(p + ".new", "w", encoding="utf-8").write(new)
        os.replace(p + ".new", p)   # never half a file, whenever the power goes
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

# ── Webview service-worker patch (idempotent, every boot) ──
# A web page inside the editor (the PhysiCar panel, app.physicar) gets its files
# through VS Code's webview ServiceWorker. Two things in the start of such a
# page (pre/index.html) could keep it blank:
# - It AWAITS an update() of that worker, and Chrome can hold an update job
#   back for ~60s (real devices and cloud sim alike). Not awaiting it is not
#   enough: register() of the next page waits in the same queue. The SW scope
#   embeds the build commit (/stable-<commit>/...), so a code-server update
#   lands on a fresh scope and stale resources are impossible: no check at all.
# - It waits until that worker controls the page and hands the files to "the
#   controller". On a browser's first visit a page can load just before the
#   worker takes over. It then stays with code-server's own worker (scope /),
#   which drops the files, or with none and waits for ever: a blank panel or a
#   spinner that never ends, until the window is loaded again. The files go to
#   the worker of the page's own registration instead. Do not wait for its
#   state "activated": WebKit once told a page "activating" and nothing more.
# The CSP script hash is resynced. A code-server update restores the stock
# file, so re-apply every boot (no-op when already patched).
patch_codeserver_webview_sw() {
  local cs_bin cs_vscode f
  cs_bin=$(readlink -f "${CS_NEW:-$(command -v code-server)}" 2>/dev/null) || return 0
  cs_vscode=$(dirname "$cs_bin")/../lib/vscode
  [ -d "$cs_vscode/out" ] || cs_vscode=/usr/lib/code-server/lib/vscode
  f="$cs_vscode/out/vs/workbench/contrib/webview/browser/pre/index.html"
  [ -f "$f" ] || { echo "[sw-patch] pre/index.html not found"; return 0; }
  sudo python3 - "$f" <<'PYSW' || true
import base64, hashlib, os, re, sys
p = sys.argv[1]
src = open(p, encoding="utf-8").read()
if "ownWorker" in src:
    sys.exit(0)
m = re.search(r'(<script async type="module">)(.*?)(</script>)', src, re.S)
script = m.group(2) if m else ""
# the wait for the worker: the stock lines, or what this patch made of them before
wait = re.compile(r"if \(navigator\.serviceWorker\.controller\) \{(?:(?!return resolve).)*?"
                  r"'controllerchange', r, \{ once: true \}\);\s*\}\);\s*\}\n", re.S)
ready = "const workerReady = new Promise("
send = "assertIsDefined(navigator.serviceWorker.controller).postMessage("
if (len(wait.findall(script)), script.count(ready), script.count(send)) != (1, 1, 3):
    print("[sw-patch] WARNING: known pattern not found in this code-server version — webviews may stay blank on a first visit until this patch is updated")
    sys.exit(0)
script = wait.sub(lambda _: "/* PhysiCar: this page's own worker, whoever controls the page; no update check */\n"
    "\t\t\t\t\townWorker = () => [registration.active, navigator.serviceWorker.controller].find(w => w?.scriptURL.startsWith(registration.scope));\n"
    "\t\t\t\t\twhile (!ownWorker()) { await new Promise(r => setTimeout(r, 20)); }\n", script)
script = script.replace(ready, "let ownWorker;\n\t\t" + ready).replace(send, "assertIsDefined(ownWorker()).postMessage(")
out = src[:m.start(2)] + script + src[m.end(2):]
h = base64.b64encode(hashlib.sha256(script.encode("utf-8")).digest()).decode()
out = re.sub(r"script-src 'sha256-[A-Za-z0-9+/=]+'", "script-src 'sha256-" + h + "'", out, count=1)
open(p + ".new", "w", encoding="utf-8", newline="\n").write(out)
os.replace(p + ".new", p)
print("[sw-patch] webviews hand their files to their own worker")
PYSW
}
patch_codeserver_webview_sw || true

# ── code-server default folder patch (idempotent, every boot) ──
# Open a bare / (no query) at the default workspace. The workbench reads folder
# only from the browser address bar (at an async moment), so a server-side 302
# dirties the bar and briefly rewriting it races → planting a "default folder
# when the query is absent" fallback in the bundle is the only deterministic fix (same patch as sim entrypoint.sh).
patch_codeserver_default_folder() {
  local cs_bin cs_vscode wb
  cs_bin=$(readlink -f "${CS_NEW:-$(command -v code-server)}" 2>/dev/null) || return 0
  cs_vscode=$(dirname "$cs_bin")/../lib/vscode
  [ -d "$cs_vscode/out" ] || cs_vscode=/usr/lib/code-server/lib/vscode
  wb="$cs_vscode/out/vs/code/browser/workbench/workbench.js"
  [ -f "$wb" ] || { echo "[folder-patch] workbench.js not found"; return 0; }
  grep -q 'pc-default-folder' "$wb" && return 0
  sudo python3 - "$wb" <<'PYFOLD'
import os, sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
old = 'new URL(document.location.href).searchParams.forEach'
new = ('(()=>{/*pc-default-folder*/const u=new URL(document.location.href);'
       'u.searchParams.has("folder")||u.searchParams.has("workspace")||u.searchParams.has("ew")||'
       'u.searchParams.set("folder","/home/physicar/physicar_ws");return u})().searchParams.forEach')
n = s.count(old)
if n != 1:
    print('[folder-patch] WARNING: pattern x%d (expected 1) — skipped, default folder inactive' % n)
    sys.exit(0)
open(p + '.new', 'w', encoding='utf-8').write(s.replace(old, new))
os.replace(p + '.new', p)
print('[folder-patch] default folder patched into workbench.js')
PYFOLD
}
patch_codeserver_default_folder || true

# ── Branding re-apply (idempotent, every boot) ──
# Favicon/PWA/titlebar icons live inside the install tree, so a code-server
# update reverts them — re-cover them every boot for the same reason as the media patch
# (same logic as install-real.sh's branding block; sudo needed here since we run as physicar).
brand_codeserver() {
  local static root res media om b64 _svg _png
  static="$PHYSICAR_ROS_DIR/physicar_webserver/static"
  [ -f "$static/favicon.ico" ] || return 0
  root=$(readlink -f "${CS_NEW:-$(command -v code-server)}" 2>/dev/null) || return 0
  root=${root%/bin/code-server}
  res="$root/lib/vscode/resources/server"
  if [ -d "$res" ]; then
    sudo cp "$static/favicon.ico" "$res/favicon.ico"
    sudo cp "$static/img/code-192.png" "$res/code-192.png"
    sudo cp "$static/img/code-512.png" "$res/code-512.png"
  fi
  media="$root/src/browser/media"
  if [ -d "$media" ]; then
    sudo cp "$static/favicon.ico" "$media/favicon.ico"
    b64=$(base64 -w0 "$static/img/code-192.png")
    for _svg in favicon.svg favicon-dark-support.svg; do
      printf '<svg xmlns="http://www.w3.org/2000/svg" width="192" height="192"><image width="192" height="192" href="data:image/png;base64,%s"/></svg>' "$b64" | sudo tee "$media/$_svg" >/dev/null
    done
    for _png in pwa-icon-192.png pwa-icon-maskable-192.png; do
      [ -f "$media/$_png" ] && sudo cp "$static/img/code-192.png" "$media/$_png"
    done
    for _png in pwa-icon-512.png pwa-icon-maskable-512.png; do
      [ -f "$media/$_png" ] && sudo cp "$static/img/code-512.png" "$media/$_png"
    done
  fi
  om="$root/lib/vscode/out/media"
  if [ -f "$om/code-icon.svg" ]; then
    b64=$(base64 -w0 "$static/img/code-192.png")
    printf '<svg xmlns="http://www.w3.org/2000/svg" width="192" height="192"><image width="192" height="192" href="data:image/png;base64,%s"/></svg>' "$b64" | sudo tee "$om/code-icon.svg" >/dev/null
  fi
  return 0
}
brand_codeserver || true
switch_codeserver

# ── Packed copies of the editor's files (idempotent, every boot) ──
# A browser that opens the work screen for the first time loads over 25 MB of the editor's own
# files, 20 MB of them in one script. nginx hands out <file>.gz in its place where there is one
# (gzip_static, sites-available/physicar): a quarter of that. Pages (.html) are not packed, nginx
# compresses those by itself. Called once per boot, after everything that changes these files.
# A copy has the time of the file it was made from: with another time the file was changed after
# it, and the copy goes. New copies get their names when they are whole on the card: browsers
# keep these files for a year, half a file as well.
pack_codeserver_files() {
  sudo nice -n 19 bash <<'PACK'
cd /usr/local/lib/code-server/lib/vscode 2>/dev/null || exit 0
new=()
while IFS= read -r -d '' f; do
  if [ -e "$f.gz" ]; then
    [ "$f" -nt "$f.gz" ] || [ "$f" -ot "$f.gz" ] || continue
    rm -f "$f.gz"
  fi
  new+=("$f")
done < <(find out node_modules -type f -size +20k \( -name '*.js' -o -name '*.css' \
           -o -name '*.json' -o -name '*.ttf' -o -name '*.wasm' \) -print0)
[ ${#new[@]} -gt 0 ] || exit 0
for f in "${new[@]}"; do gzip -9kf -S .gz.new "$f"; done
sync
for f in "${new[@]}"; do mv -f "$f.gz.new" "$f.gz"; done
sync
echo "[physicar] packed ${#new[@]} files of the editor for the browser"
PACK
}

# ── Notification Do-Not-Disturb default seed (idempotent) ──
# Hide the bottom-right notification popups except errors. DND is not a settings.json
# key but a toggle in the global state DB (state.vscdb), so seed it here. If the key
# already exists (the user toggled it themselves), respect their choice. Failures never block boot (best-effort).
python3 - <<'PYDND' || true
import sqlite3, os
p = os.path.expanduser('~/.local/share/code-server/User/globalStorage/state.vscdb')
os.makedirs(os.path.dirname(p), exist_ok=True)
try:
    db = sqlite3.connect(p, timeout=3)
    db.execute('CREATE TABLE IF NOT EXISTS ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB)')
    cur = db.execute("SELECT value FROM ItemTable WHERE key='notifications.doNotDisturbMode'").fetchone()
    if cur is None:
        db.execute("INSERT OR REPLACE INTO ItemTable (key, value) VALUES ('notifications.doNotDisturbMode','true')")
        db.commit()
    db.close()
except Exception:
    pass
PYDND

# ── settings.json merge seed (symlink → real-file transition) ──
# The old symlink (repo file, root-owned/read-only) made user settings saves fail,
# resurrecting an unsaved settings.json editor every session.
# → Switch to a user-owned real file and merge managed defaults each boot
#   (user-changed keys win; new default keys keep propagating).
# If settings.json is root-owned (install-time root cp legacy), code-server
# (running as physicar) cannot save settings (EACCES) and the merge below
# cannot write either — repair ownership first (heals polluted robots every
# boot; same fix as sim entrypoint.sh).
sudo chown physicar:physicar "$HOME/.local/share/code-server/User" \
  "$HOME/.local/share/code-server/User/settings.json" 2>/dev/null || true
python3 - "$PHYSICAR_ROS_DIR/deploy/real/home/physicar/.local/share/code-server/User/settings.json" <<'PYSET' || true
import json, os, sys
managed_path = sys.argv[1]
user_path = os.path.expanduser('~/.local/share/code-server/User/settings.json')
os.makedirs(os.path.dirname(user_path), exist_ok=True)
try:
    managed = json.load(open(managed_path))
except Exception:
    sys.exit(0)
user = {}
if os.path.islink(user_path):
    os.remove(user_path)   # remove the old symlink (cause of read-only save failures)
elif os.path.exists(user_path):
    text = open(user_path, encoding="utf-8", errors="replace").read().strip("\0 \t\r\n")
    try:
        user = json.loads(text or "{}")   # emptied by a power cut: the seed again
    except Exception as e:
        # JSONC (comments, trailing commas) or a broken file: do not touch it — treating it as
        # empty rewrote the user's whole file with the seed. New seed keys do not reach such a file.
        print("[settings] merge skipped — user settings.json is not plain JSON: " + str(e))
        sys.exit(0)
merged = {**managed, **user}
if not os.path.exists(user_path) or merged != user:
    json.dump(merged, open(user_path, 'w'), indent=2, ensure_ascii=False)
PYSET


# Pre-install extensions on first boot
# v2: jupyter added to the list — bumping the marker makes provisioned
# robots run the (idempotent) install pass once more on next boot.
EXT_MARKER="$HOME/.local/share/code-server/.physicar-ext-installed-v2"
if [ ! -f "$EXT_MARKER" ]; then
  (
    for i in $(seq 1 60); do
      ss -tlnp 2>/dev/null | grep -q ':8080 ' && break
      sleep 2
    done
    # Old bundled browser extension -> replaced by the Open VSX build
    /usr/local/bin/code-server --uninstall-extension undefined_publisher.physicar-browser-ext &>/dev/null || true
    for EXT_ID in physicar.physicar-ext ms-python.python ms-python.debugpy ms-toolsai.jupyter redhat.vscode-xml redhat.vscode-yaml formulahendry.code-runner; do
      /usr/local/bin/code-server --install-extension "$EXT_ID" &>/dev/null || true
    done
    # ms-python.python's pack brings ms-python.vscode-python-envs along; it needs the native
    # environment finder (pet) the "universal" Python build on arm64 lacks and warns about the
    # interpreter path at every start — the Python extension works without it (sim does the same)
    /usr/local/bin/code-server --uninstall-extension ms-python.vscode-python-envs &>/dev/null || true
    # Marker only on success — installs need internet (Open VSX), which may
    # not be up yet on first boot. No marker -> retried on the next boot.
    if /usr/local/bin/code-server --list-extensions 2>/dev/null | grep -q '^physicar.physicar-ext$'; then
      touch "$EXT_MARKER"
    fi
  ) &
fi

# ── physicar-ext freshness + built-in baseline (idempotent, every boot) ──
# In-session auto-update is disabled ("extensions.autoUpdate": "off" in managed
# settings) because a mid-session gallery update tears down the running
# extension's webviews (blank panels) and forces slow extension-host restarts
# on every reload. Instead, converge to the latest here at boot, before
# students connect. The CLI install only stages files on disk, so even if a
# session is already open it is not disturbed — the new version applies on
# the next extension-host start. Fully offline boots skip and retry next boot.
(
  # Where the built-in clone stands while the update below runs. Not in extensions/ itself:
  # there every folder counts as built in, whatever its name.
  _ext_aside=/usr/local/lib/physicar-ext-builtin.old
  ext_clone_back() {
    CS_VSCODE=$(readlink -f /usr/local/lib/code-server/lib/vscode)
    [ -n "$CS_VSCODE" ] && [ -d "$_ext_aside" ] || return 0
    [ -d "$CS_VSCODE/extensions/physicar-ext-builtin" ] || sudo mv "$_ext_aside" "$CS_VSCODE/extensions/physicar-ext-builtin"
    sudo rm -rf "$_ext_aside"
  }
  ext_clone_back   # a power cut during the last update left it there
  # Wait for code-server to be up (also lets the version-convergence step
  # above finish swapping binaries first).
  for i in $(seq 1 60); do
    ss -tlnp 2>/dev/null | grep -q ':8080 ' && break
    sleep 2
  done
  # On a true first boot the pre-install pass above is downloading the same
  # extension concurrently — wait for its success marker so two CLI installs
  # never race on the extensions dir. (Offline first boot: marker never
  # appears; give up after 6 min — the online check below fails too, so the
  # freshness step is skipped anyway.)
  if [ ! -f "$EXT_MARKER" ]; then
    for i in $(seq 1 36); do
      [ -f "$EXT_MARKER" ] && break
      sleep 10
    done
  fi
  # Wait up to 10 min for the marketplace to become reachable — covers robots
  # whose WiFi is configured minutes after power-on. Never blocks boot (background).
  _ext_online=false
  for i in $(seq 1 30); do
    if curl -sf -m 5 -o /dev/null https://open-vsx.org; then _ext_online=true; break; fi
    sleep 20
  done
  CS_VSCODE=$(readlink -f /usr/local/lib/code-server/lib/vscode)
  if $_ext_online; then
    _ext_cur=$(/usr/local/bin/code-server --list-extensions --show-versions 2>/dev/null \
               | grep '^physicar.physicar-ext@' | cut -d@ -f2)
    # The built-in baseline clone below makes code-server refuse a marketplace
    # update of the same id. That refusal used to be matched on the text
    # "Incompatible", but code-server 4.131 prints it as "Error while installing
    # extension physicar.physicar-ext: [object Object]" — nothing to match, so
    # the update silently never happened (found on the sim fleet 2026-09-17,
    # same code-server, same clone). Put the clone aside meanwhile: the update
    # is then a plain user install. Never delete it: a student may have removed
    # his own copy, and the download may fail.
    # Major line = the robot software's own major (updater.sh follows v<major>.* tags
    # the same way): a v1.x robot installs physicar-ext 1.x only.
    _ext_major=$(git -C "$PHYSICAR_ROS_DIR" describe --tags --abbrev=0 HEAD 2>/dev/null | sed -n 's/^v\([0-9]\+\)\..*/\1/p')
    _ext_major="${_ext_major:-1}"
    # Only versions of the same major line are eligible: the extension's major
    # tracks the platform generation, so a
    # newer major published for a later generation never lands here.
    _ext_want=$(timeout 15 curl -sf https://open-vsx.org/api/physicar/physicar-ext 2>/dev/null \
      | python3 -c '
import sys, json
major = int(sys.argv[1])
vs = []
for v in json.load(sys.stdin).get("allVersions", {}):
    p = v.split(".")
    if len(p) == 3 and all(x.isdigit() for x in p) and int(p[0]) == major:
        vs.append(tuple(int(x) for x in p))
print(".".join(map(str, max(vs))) if vs else "")' "$_ext_major" 2>/dev/null)
    if [ -n "$_ext_want" ]; then
      if [ -n "$CS_VSCODE" ] && [ -d "$CS_VSCODE/extensions/physicar-ext-builtin" ]; then
        sudo rm -rf "$_ext_aside"
        sudo mv "$CS_VSCODE/extensions/physicar-ext-builtin" "$_ext_aside"
      fi
      _ext_out=$(timeout 60 /usr/local/bin/code-server --install-extension "physicar.physicar-ext@$_ext_want" --force 2>&1) || true
      # everything but the noise: when it fails, the reason stands in a line of its own
      echo "$_ext_out" | grep -v '^[[:space:]]*$\|^[[:space:]]*at \|^Installing extension\|DeprecationWarning\|--trace-deprecation' | head -4 | sed 's/^/[physicar] ext: /'
    else
      echo "[physicar] ext: no physicar-ext ${_ext_major}.x on open-vsx - keeping $_ext_cur"
    fi
    _ext_new=$(/usr/local/bin/code-server --list-extensions --show-versions 2>/dev/null \
               | grep '^physicar.physicar-ext@' | cut -d@ -f2)
    # Restart only when the version actually changed AND nobody is connected
    # (an occupied session keeps running the old version until its natural
    # extension-host restart / next boot).
    if [ -n "$_ext_new" ] && [ "$_ext_new" != "$_ext_cur" ] \
       && [ -z "$(ss -tnH state established '( sport = :8080 )' 2>/dev/null)" ]; then
      echo "[physicar] physicar-ext updated $_ext_cur -> $_ext_new, restarting code-server"
      sudo systemctl restart physicar-code 2>/dev/null || true
    fi
  fi
  ext_clone_back
  # Built-in baseline clone: an Uninstall-proof copy inside code-server's own
  # extensions dir, so removing the user copy never kills the extension. A
  # code-server update replaces lib/vscode and wipes this copy — re-clone
  # whenever it is missing or stale (.src records the cloned version). Local
  # copy only, works offline.
  EXT_USER_DIR=$(ls -d "$HOME/.local/share/code-server/extensions/physicar.physicar-ext-"* 2>/dev/null | sort -V | tail -1)
  if [ -n "$CS_VSCODE" ] && [ -n "$EXT_USER_DIR" ] \
     && [ "$(basename "$EXT_USER_DIR")" != "$(cat "$CS_VSCODE/extensions/physicar-ext-builtin/.src" 2>/dev/null)" ]; then
    sudo rm -rf "$CS_VSCODE/extensions/physicar-ext-builtin" 2>/dev/null
    if sudo cp -r "$EXT_USER_DIR" "$CS_VSCODE/extensions/physicar-ext-builtin" 2>/dev/null; then
      basename "$EXT_USER_DIR" | sudo tee "$CS_VSCODE/extensions/physicar-ext-builtin/.src" >/dev/null 2>&1 || true
      echo "[physicar] physicar-ext built-in baseline refreshed ($(basename "$EXT_USER_DIR"))"
    fi
  fi
  # Guard extension built-in (deploy/ext-guard): re-enables physicar-ext
  # in-session when a student clicks Disable. Repo-direct through this refresh:
  # the updater moves the checkout, and the copy is a no-op until the files
  # differ or the folder is missing (a code-server update wipes lib/vscode).
  _guard_src="$PHYSICAR_ROS_DIR/deploy/ext-guard"
  _guard_dst="${CS_VSCODE:+$CS_VSCODE/extensions/physicar-ext-guard}"
  if [ -n "$_guard_dst" ] && [ -f "$_guard_src/package.json" ] \
     && ! { cmp -s "$_guard_src/package.json" "$_guard_dst/package.json" \
            && cmp -s "$_guard_src/extension.js" "$_guard_dst/extension.js"; } 2>/dev/null; then
    sudo rm -rf "$_guard_dst" 2>/dev/null
    if sudo mkdir -p "$_guard_dst" 2>/dev/null \
       && sudo cp "$_guard_src/package.json" "$_guard_src/extension.js" "$_guard_dst/" 2>/dev/null; then
      echo "[physicar] physicar-ext-guard built-in refreshed"
    fi
  fi
) &


# ────────────────── ROS2 Launch ──────────────────

export DISPLAY=:1
source /opt/ros/lyrical/setup.bash
export ROS_AUTOMATIC_DISCOVERY_RANGE=LOCALHOST

# CycloneDDS pinned to loopback (cyclonedds.xml): all topics are machine-
# local; binding lo with unicast-only discovery keeps hotspot/wifi/eth
# interface changes invisible to DDS. Replaces Fast DDS, whose reliable-
# channel state wedged long-running participants into announce-only mode
# (camera/driver stop delivering while the processes look alive).
export RMW_IMPLEMENTATION=rmw_cyclonedds_cpp
# Node output already lands in physicar.log through the unit; the per-node spdlog files under
# ~/.ros/log were a second copy on the SD card.
export RCL_LOGGING_IMPLEMENTATION=rcl_logging_noop
export CYCLONEDDS_URI="file://$PHYSICAR_ROS_DIR/deploy/cyclonedds.xml"
rm -f /dev/shm/fastrtps_* 2>/dev/null

# Absorb the boot-time discovery burst: 13+ DDS participants exchange SEDP
# on 127.0.0.1 at once and the 208KB kernel default drops datagrams
# (UdpRcvbufErrors), leaving endpoints unmatched.
sudo sysctl -qw net.core.rmem_max=16777216 net.core.rmem_default=4194304 net.core.wmem_max=16777216 2>/dev/null || true

BUILD_LOCK="/tmp/.physicar-build.lock"
# Marker the updater keeps while its own build is in flight (see updater.sh)
UPDATER_BUILDING="/tmp/.physicar-build-pending"

git config --global --replace-all safe.directory "$PHYSICAR_ROS_DIR" "^$PHYSICAR_ROS_DIR\$" 2>/dev/null || true   # one line, not one more at every start

clean_build() {
    echo "[physicar] Running clean build..."
    rm -rf "$PHYSICAR_WS/build" "$PHYSICAR_WS/install" "$PHYSICAR_WS/log"
    # same build type as updater.sh (safe_build): a different one makes the next update recompile everything
    cd "$PHYSICAR_WS" && colcon build --symlink-install --cmake-args -DCMAKE_BUILD_TYPE=Release 2>&1
}

do_build() {
    rm -f "$PHYSICAR_ROS_DIR/physicar_camera/COLCON_IGNORE" 2>/dev/null
    rm -f "$PHYSICAR_ROS_DIR/physicar_lidar/COLCON_IGNORE" 2>/dev/null

    echo "[physicar] Building..."
    (
        # Serialize with the updater's safe_build (same lock file): two
        # concurrent colcon builds in one workspace corrupt each other.
        flock -x 200
        cd "$PHYSICAR_WS" && colcon build --symlink-install --cmake-args -DCMAKE_BUILD_TYPE=Release 2>&1 || {
            echo "[physicar] Build failed. Retrying clean..."
            clean_build
        }
    ) 200>"$BUILD_LOCK"
    local exit_code=$?

    # Stamp WHICH revision this install was built from — verify_install
    # compares it to the source HEAD, so a checkout without a (successful)
    # rebuild self-heals at the next boot instead of crash-looping on
    # imports of not-yet-installed modules (real incident 2026-09-05).
    if [ $exit_code -eq 0 ]; then
        sync   # the build first: a stamp on disk without it would hide a truncated install
        git -C "$PHYSICAR_ROS_DIR" rev-parse HEAD > "$PHYSICAR_WS/install/.physicar-head" 2>/dev/null || true
        sync
    fi

    source "$PHYSICAR_WS/install/setup.bash"
    return $exit_code
}

# The robot's memory protection needs its parent slice too (system.slice.d/50-physicar.conf):
# kits installed before that file get the link here, once.
if [ ! -e /etc/systemd/system/system.slice.d/50-physicar.conf ] \
   && [ -f "$PHYSICAR_ROS_DIR/deploy/real/etc/systemd/system/system.slice.d/50-physicar.conf" ]; then
  sudo mkdir -p /etc/systemd/system/system.slice.d
  sudo ln -sf "$PHYSICAR_ROS_DIR/deploy/real/etc/systemd/system/system.slice.d/50-physicar.conf" \
    /etc/systemd/system/system.slice.d/50-physicar.conf
  sudo systemctl daemon-reload 2>/dev/null || true
fi

wait "$OWNERSHIP_PID"

# Boot-time update: with internet, update to the latest before first run (updater.sh --boot).
# Offline: proceed with the existing code after a short timeout.
if [ "$DEV" != "true" ] && [ -f "$PHYSICAR_ROS_DIR/updater.sh" ]; then
    _pre_head=$(git -C "$PHYSICAR_ROS_DIR" rev-parse HEAD 2>/dev/null || true)
    bash "$PHYSICAR_ROS_DIR/updater.sh" --boot
    _post_head=$(git -C "$PHYSICAR_ROS_DIR" rev-parse HEAD 2>/dev/null || true)
    # nginx (systemd, started before us) read its symlinked site config before
    # this update landed. Reload so a shipped config change counts from this
    # boot, not the next one. Every time, and started if it is not there: power
    # lost during the last update can have left that file empty or full of zeros,
    # and the updater has written it again without a new version.
    if sudo -n nginx -t >/dev/null 2>&1; then
        # With that file broken the maps above were not taken: with last start's token in them nobody can sign in
        sudo -n grep -q "$BOOT_TOKEN" /etc/nginx/conf.d/physicar_boot.map || publish_auth_maps
        sudo -n systemctl reload-or-restart nginx >/dev/null 2>&1 || true
    fi
    if [ -n "$_post_head" ] && [ "$_pre_head" != "$_post_head" ]; then
        echo "[physicar] code updated during boot (${_pre_head:0:7} -> ${_post_head:0:7})"
        # branding · settings from the NEW checkout — the blocks above ran before this update.
        # Idempotent. (A raised code-server pin counts from the next start, see its block.)
        brand_codeserver || true
        converge_codeserver_settings "$CODE_USER_DIR/settings.json" || true
        # the VNC wallpaper was painted above from the old checkout — repaint from the new one
        DISPLAY=:1 bash "$PHYSICAR_ROS_DIR/deploy/vnc/set-wallpaper.sh" &>/dev/null &
    fi
    # physicar-code.service is a symlink into the checkout as well: systemd still
    # holds the unit as it was before this update
    if [ "$(systemctl show physicar-code.service -p NeedDaemonReload --value 2>/dev/null)" = "yes" ]; then
        echo "[physicar] physicar-code.service changed — reloading it"
        sudo -n systemctl daemon-reload >/dev/null 2>&1 \
            && sudo -n systemctl restart physicar-code.service >/dev/null 2>&1 || true
    fi
fi

pack_codeserver_files &

# Build only once on first boot (or if install/ is missing)
if [ ! -d "$PHYSICAR_WS/install" ]; then
    do_build
else
    echo "[physicar] install/ exists, skipping build."
    source "$PHYSICAR_WS/install/setup.bash"
fi

# Executables real.launch.py needs. When any is missing, install/ is stale
# (typically: source pulled without a rebuild) — self-heal with a build
# instead of letting the launch fail.
REQUIRED_EXECUTABLES=(
    "physicar_bringup/lib/physicar_bringup/physicar_driver_node"
    "physicar_bringup/lib/physicar_bringup/scan_filter_node"
    "physicar_bringup/lib/physicar_bringup/topic_watchdog_node"
    "physicar_lidar/lib/physicar_lidar/rplidar_node"
    "physicar_camera/lib/physicar_camera/camera_node"
    "physicar_webserver/lib/physicar_webserver/webserver_node.py"
    "physicar_laser_odom/lib/physicar_laser_odom/laser_odom_node"
    "physicar_laser_odom/lib/physicar_laser_odom/odom_node"
    "physicar_teleop/lib/physicar_teleop/joy_teleop_node"
)

verify_install() {
    local missing=0 e
    for e in "${REQUIRED_EXECUTABLES[@]}"; do
        if [ ! -x "$PHYSICAR_WS/install/$e" ]; then
            echo "[physicar] install/$e is missing"
            missing=1
        fi
    done
    # install must have been built from the CURRENT source revision — a
    # checkout that never got its rebuild otherwise crash-loops on imports
    # of modules that are not in install yet (see the do_build stamp)
    local want have
    want=$(git -C "$PHYSICAR_ROS_DIR" rev-parse HEAD 2>/dev/null)
    have=$(cat "$PHYSICAR_WS/install/.physicar-head" 2>/dev/null)
    if [ -n "$want" ] && [ "$want" != "$have" ]; then
        echo "[physicar] install/ was built from a different revision (${have:-none})"
        missing=1
    fi
    return $missing
}

cleanup_stray_nodes() {
    # A crashed launch can leave orphaned node processes behind. Every orphan
    # is a live DDS participant that keeps the domain's ports and discovery
    # state busy; enough of them and new nodes fail with "rmw_create_node:
    # failed to create domain". Sweep them before the next launch.
    # Never sweep while the updater is mid-build: compiler/cmake children can
    # carry install/ paths on their command lines and would match the pattern.
    [ -f "$UPDATER_BUILDING" ] && return 0
    pkill -f "$PHYSICAR_WS/install" 2>/dev/null
    pkill -f "launch_params_" 2>/dev/null
    sleep 1
}


# Prune orphaned bytecode from the persistent pycache: entries whose source
# file was deleted or renamed (updates, student edits) would otherwise
# accumulate forever. Background — boot must not wait. A false delete is
# harmless (recompiles lazily); the cache stays bounded by the live sources.
# About 15,000 files: no program is started for each of them (five were, and
# kept a robot busy for 2-4 minutes after every start), and the start has the
# card to itself first.
(
  sleep 60
  CACHE="/opt/physicar/pycache"
  if [ -d "$CACHE" ]; then
    find "$CACHE" -name '*.pyc' 2>/dev/null | while IFS= read -r pyc; do
      rel="${pyc#"$CACHE"}"
      name="${rel##*/}"
      [ -f "${rel%/*}/${name%%.*}.py" ] || rm -f "$pyc"
    done
    find "$CACHE" -type d -empty -delete 2>/dev/null
  fi
) &

# ────────────────── Log housekeeping ──────────────────
# Nothing rotates these on the robot and the SD card is small: ~/.ros/log gets a
# folder per launch, nginx's access/error logs are append-only (measured 720 MB
# on a SIM machine 2026-09-15). journald is capped separately (install-real.sh).
log_housekeeping() {
    find "$HOME/.ros/log" -mindepth 1 -maxdepth 1 -mtime +7 -exec rm -rf {} + 2>/dev/null || true
    local f
    for f in /var/log/nginx/access.log /var/log/nginx/error.log; do
        [ -f "$f" ] || continue
        if [ "$(sudo -n stat -c %s "$f" 2>/dev/null || echo 0)" -gt 20971520 ]; then
            # nginx appends (O_APPEND) — truncating in place is safe, no reopen needed
            sudo -n truncate -s 0 "$f" 2>/dev/null || true
            echo "[physicar] truncated $f (was over 20 MB)"
        fi
    done
}
log_housekeeping

FAIL_STREAK=0
while true; do
    if ! verify_install; then
        echo "[physicar] install/ is stale or incomplete → rebuilding..."
        do_build
    fi

    echo "[physicar] Launching..."
    LAUNCH_T0=$SECONDS
    # Re-source per launch: a rebuild may have added packages whose prefixes
    # were not in the environment sourced at boot.
    ( source "$PHYSICAR_WS/install/setup.bash" 2>/dev/null
      rm -f /run/physicar/launch_params_*   # of the last launch (real.launch.py): a Restart ends it before it can tidy up
      # Without room on the card for its log folder the launch ends at once: then in memory
      mkdir -p ~/.ros/log && _d=$(mktemp -d ~/.ros/log/XXXXXX) && rmdir "$_d" || export ROS_LOG_DIR=/run/physicar/log
      exec ros2 launch physicar_bringup real.launch.py ) &
    LAUNCH_PID=$!
    wait $LAUNCH_PID 2>/dev/null

    cleanup_stray_nodes

    # Exponential backoff on rapid crash loops; reset after a healthy run.
    if [ $((SECONDS - LAUNCH_T0)) -ge 60 ]; then
        FAIL_STREAK=0
    fi
    DELAY=$((3 * (1 << FAIL_STREAK)))
    [ "$FAIL_STREAK" -lt 4 ] && FAIL_STREAK=$((FAIL_STREAK + 1))
    echo "[physicar] Launch exited. Restarting in ${DELAY}s..."
    sleep $DELAY
done &
ROS_LOOP_PID=$!

# ────────────────── Updater ──────────────────

if [ "$DEV" != "true" ] && [ -f "$PHYSICAR_ROS_DIR/updater.sh" ]; then
  bash "$PHYSICAR_ROS_DIR/updater.sh" &
fi

# ────────────────── Service Watchdog ──────────────────

(
  while true; do
    sleep 5
    if ! pgrep -x Xvfb > /dev/null 2>&1; then
      Xvfb :1 -screen 0 800x600x24 &>/dev/null &
      sleep 1
    fi
    if ! pgrep -x openbox > /dev/null 2>&1; then
      DISPLAY=:1 openbox &>/dev/null &
      # a fresh openbox (or a fresh Xvfb, which takes openbox down with it) starts on a bare root window
      DISPLAY=:1 bash "$PHYSICAR_ROS_DIR/deploy/vnc/set-wallpaper.sh" &>/dev/null &
    fi
    if ! pgrep -x tint2 > /dev/null 2>&1; then
      DISPLAY=:1 tint2 &>/dev/null &
    fi
    if ! pgrep -x x11vnc > /dev/null 2>&1; then
      x11vnc -display :1 -forever -shared -nopw -rfbport 5901 -bg -o /dev/null
    fi
    if ! pgrep -f "novnc_proxy" > /dev/null 2>&1; then
      /usr/share/novnc/utils/novnc_proxy --vnc localhost:5901 --listen 6080 &>/dev/null &
    fi
  done
) &

# Keep service alive
wait

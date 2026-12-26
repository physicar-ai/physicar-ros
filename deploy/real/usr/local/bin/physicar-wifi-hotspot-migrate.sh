#!/bin/sh
# Migrate physicar-hotspot to USB WiFi if available, or back to ap0 if not.
# Called by udev (autobind on plug, remove on unplug), also for an adapter
# that is already plugged at boot, and with "restore" by the hotspot keeper in
# physicar.sh when a hotspot that was up is found down.
# Safe to call multiple times — does nothing while the hotspot is up on the
# right interface.
#
# Robustness guarantees:
#   - flock serializes runs (rapid plug/unplug) with each other and with the
#     boot-time setup in physicar.sh; a run waits its turn, no event is dropped
#   - USB interface existence verified before activation
#   - Scan has 10s timeout + fallback to cached data
#   - If USB activation fails, automatic fallback to ap0
#   - Never explicitly brings down ap0 hotspot (avoids phy0/wlan0 disruption)
#   - Regulatory domain set from estimated country; channels the kernel
#     forbids an AP on ("no IR") are never picked

HOTSPOT_FILE="/etc/NetworkManager/system-connections/physicar-hotspot.nmconnection"
LOCK="/run/physicar/hotspot-migrate.lock"
BOOT_DONE="/run/physicar/hotspot-boot-done"

mkdir -p /run/physicar

log() { logger -t physicar-hotspot-migrate "$*"; }

# Is the hotspot active on interface $1?
_hotspot_on() {
  nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null \
    | grep -qx "physicar-hotspot:$1"
}

# NetworkManager refuses an activation on an interface it still lists as
# unavailable — a USB radio it saw a moment ago, a freshly made ap0. Usually
# 2-4 s; 17 s when its first try to reach wpa_supplicant times out.
_nm_wait_ready() {
  _i=0
  while [ "$_i" -lt 30 ]; do
    _st=$(nmcli -t -f GENERAL.STATE device show "$1" 2>/dev/null \
      | sed -n 's/^GENERAL\.STATE:\([0-9]*\).*/\1/p')
    [ "${_st:-0}" -ge 30 ] && return 0
    sleep 1
    _i=$((_i + 1))
  done
  return 1
}

# Alpha2 of the kernel's regulatory domain ("00" = no country)
_global_reg() {
  iw reg get 2>/dev/null | awk '/^country/{print substr($2,1,2); exit}'
}

# The boot-time setup in physicar.sh owns the hotspot until it has finished:
# it finds a plugged USB WiFi itself, and NetworkManager may not be up yet.
# Wait for its marker, then look at what is there. (A boot script that
# predates the marker is long done after 3 minutes of uptime.)
while [ ! -e "$BOOT_DONE" ] && [ "$(cut -d. -f1 /proc/uptime)" -lt 180 ]; do
  sleep 2
done

# One run at a time, physicar.sh included. Wait for the turn rather than give
# up: an adapter that re-enumerates (rtw88 moves it to USB 3 on every plug)
# fires remove+add within seconds, and an event dropped here used to leave
# the hotspot on the wrong interface.
exec 9>"$LOCK"
flock -w 180 9 || exit 0

# ── Determine target AP interface ──
_new_iface=""
for _net in /sys/class/net/wlx*; do
  [ -e "$_net" ] || continue
  _candidate=$(basename "$_net")
  [ -d "/sys/class/net/$_candidate/wireless" ] || continue
  _new_iface="$_candidate"
  break
done

if [ -z "$_new_iface" ]; then
  _new_iface="ap0"
  if ! iw dev ap0 info >/dev/null 2>&1; then
    iw dev wlan0 interface add ap0 type __ap 2>/dev/null || true
    sleep 1
  fi
fi

# ── Check if migration is needed ──
[ -f "$HOTSPOT_FILE" ] || exit 0

_current_iface=$(grep -m1 '^interface-name=' "$HOTSPOT_FILE" 2>/dev/null | cut -d= -f2)
# Nothing to do only while the hotspot is really up there. The keyfile alone
# does not say so: an adapter that vanished and came back keeps its name, but
# NetworkManager dropped the hotspot when it went.
if [ "$_current_iface" = "$_new_iface" ]; then
  _hotspot_on "$_new_iface" && exit 0
  # "restore": NetworkManager dropped the hotspot or was restarted and the radio
  # is the same one — bring it back with the settings it had (no new scan).
  if [ "$1" = "restore" ]; then
    # NetworkManager is away (restarting): 75 = could not try, ask again
    [ "$(nmcli -t -f RUNNING general 2>/dev/null)" = "running" ] || exit 75
    _nm_wait_ready "$_new_iface"
    if nmcli connection up physicar-hotspot 2>/dev/null; then
      log "Hotspot was down on $_new_iface — restored"
      iw dev "$_new_iface" set power_save off 2>/dev/null || true
      exit 0
    fi
    # ap0 shares its radio with wlan0: a start that fails there is a clash with
    # wlan0's link and takes that link down with it — no second way is tried
    if [ "$_new_iface" = "ap0" ]; then
      log "Hotspot could not be restored on ap0"
      exit 1
    fi
  fi
  log "Hotspot is down on $_new_iface — restarting it"
else
  log "Migrating hotspot: $_current_iface → $_new_iface"
fi

# ── Read existing config values ──
_ssid=$(grep -m1 '^ssid=' "$HOTSPOT_FILE" | cut -d= -f2)
_psk=$(grep -m1 '^psk=' "$HOTSPOT_FILE" | cut -d= -f2-)   # verbatim (key-file escaped; may hold '=')
_uuid=$(grep -m1 '^uuid=' "$HOTSPOT_FILE" | cut -d= -f2)
: "${_uuid:=$(cat /proc/sys/kernel/random/uuid)}"

if [ -z "$_ssid" ] || [ -z "$_psk" ]; then
  log "ERROR: missing ssid/psk in keyfile"
  exit 1
fi

# ── Channel selection ──
_band=""
_channel=""

if [ "$_new_iface" != "ap0" ]; then
  # USB WiFi — independent phy, pick best channel
  _ap_phy=$(cat "/sys/class/net/${_new_iface}/phy80211/name" 2>/dev/null)
  : "${_ap_phy:=phy0}"

  # An adapter plugged a moment ago is not ready for NetworkManager yet — wait,
  # or the activation below is refused
  _nm_wait_ready "$_new_iface"

  # Scan — try USB phy (15s timeout), fallback to cached scans. NetworkManager
  # scans the adapter itself the moment it is ready (~7 s) and ours is refused
  # meanwhile (EBUSY), which used to leave country and channel to stale data:
  # retry until it is our turn. A scan that hangs is not retried.
  _scan=""
  _try=0
  while [ "$_try" -lt 12 ]; do
    _scan=$(timeout 15 iw dev "${_new_iface}" scan 2>/dev/null)
    _rc=$?
    [ -n "$_scan" ] && break
    [ "$_rc" = 124 ] && break
    sleep 1
    _try=$((_try + 1))
  done
  [ -n "$_scan" ] || _scan=$(iw dev "${_new_iface}" scan dump 2>/dev/null)
  [ -n "$_scan" ] || _scan=$(iw dev wlan0 scan dump 2>/dev/null)

  # Country estimation + regulatory domain
  _country=$(printf '%s' "$_scan" | grep -oP 'Country: \K[A-Z]{2}' \
    | sort | uniq -c | sort -rn | awk 'NR==1{print $2}')
  : "${_country:=00}"

  # A USB radio obeys the kernel's regulatory domain, and with no country
  # ("00") the kernel allows no AP on 5 GHz except where a neighbour's beacon
  # was just heard. Nothing else sets a country on this image, so hand over
  # the estimate. Set as a user hint it also stays when the onboard WiFi
  # drops its link, unlike a country learned from the AP it was on.
  if [ "$_country" != "00" ]; then
    iw reg set "$_country" 2>/dev/null
    # Usually instant, but seconds when the onboard radio has just scanned
    _i=0
    while [ "$_i" -lt 50 ]; do
      # 98 = intersected with the country of the AP the onboard WiFi is on
      case "$(_global_reg)" in "$_country"|98) break ;; esac
      sleep 0.2
      _i=$((_i + 1))
    done
  fi

  # Candidate channels from USB phy capabilities
  _cand_5g=""
  _cand_24g=""
  while IFS= read -r _line; do
    # no IR = the kernel refuses an AP there; NetworkManager would only time out
    echo "$_line" | grep -qE 'disabled|radar|no IR' && continue
    _freq=$(echo "$_line" | grep -oP '\d{4,5}(?=\.0 MHz)')
    [ -z "$_freq" ] && continue
    case "$_freq" in
      5180) _ch=36;; 5200) _ch=40;; 5220) _ch=44;; 5240) _ch=48;;
      5745) _ch=149;; 5765) _ch=153;; 5785) _ch=157;; 5805) _ch=161;; 5825) _ch=165;;
      2412) _ch=1;; 2437) _ch=6;; 2462) _ch=11;;
      *) continue;;
    esac
    if [ "$_freq" -ge 5000 ]; then
      case "$_country $_scan" in   # as in physicar.sh
        JP*|00*|*"Country: JP"*) [ "$_ch" -le 48 ] && _cand_5g="$_cand_5g $_ch" ;;
        *) _cand_5g="$_cand_5g $_ch" ;;
      esac
    else
      _cand_24g="$_cand_24g $_ch"
    fi
  done <<EOF
$(iw phy "$_ap_phy" info 2>/dev/null | grep "MHz")
EOF
  _cand_5g=$(echo $_cand_5g)
  _cand_24g=$(echo $_cand_24g)

  _best_channel=$(printf '%s' "$_scan" | awk -v c5="$_cand_5g" -v c24="$_cand_24g" '
    BEGIN {
      n5=split(c5,a5); for(i=1;i<=n5;i++) e[a5[i]]=0
      n24=split(c24,a24); for(i=1;i<=n24;i++) e[a24[i]]=0.01
    }
    /freq:/{f=int($2)}
    /signal:/{s=$2
      if(f==5180)e[36]+=10^(s/10); else if(f==5200)e[40]+=10^(s/10)
      else if(f==5220)e[44]+=10^(s/10); else if(f==5240)e[48]+=10^(s/10)
      else if(f==5745)e[149]+=10^(s/10); else if(f==5765)e[153]+=10^(s/10)
      else if(f==5785)e[157]+=10^(s/10); else if(f==5805)e[161]+=10^(s/10)
      else if(f==5825)e[165]+=10^(s/10)
      else if(f>=2402&&f<=2422)e[1]+=10^(s/10)
      else if(f>=2427&&f<=2447)e[6]+=10^(s/10)
      else if(f>=2452&&f<=2472)e[11]+=10^(s/10)
    }
    END {
      min=-1;ch=36
      for(i=1;i<=n5;i++){c=a5[i];if(min<0||e[c]<min){min=e[c];ch=c}}
      for(i=1;i<=n24;i++){c=a24[i];if(min<0||e[c]<min){min=e[c];ch=c}}
      print ch
    }')
  : "${_best_channel:=36}"

  if [ "$_best_channel" -ge 36 ]; then
    _band="a"
  else
    _band="bg"
  fi
  _channel="$_best_channel"
  _aps=$(printf '%s\n' "$_scan" | grep -c '^BSS ')
  log "USB phy=$_ap_phy country=$_country regdom=$(_global_reg) aps=$_aps → ch $_channel"
else
  # ap0 — follow STA channel (same phy)
  _sta_freq=$(iw dev wlan0 link 2>/dev/null | awk '/freq:/{printf "%d",$2}')
  if [ -n "$_sta_freq" ] && [ "$_sta_freq" != "0" ]; then
    log "ap0 follows STA channel (${_sta_freq} MHz)"
  fi
fi

# ── Verify target interface still exists (USB could have been yanked) ──
if [ "$_new_iface" != "ap0" ] && [ ! -d "/sys/class/net/${_new_iface}" ]; then
  log "WARN: ${_new_iface} disappeared during migration, falling back to ap0"
  _new_iface="ap0"
  _band=""
  _channel=""
  if ! iw dev ap0 info >/dev/null 2>&1; then
    iw dev wlan0 interface add ap0 type __ap 2>/dev/null || true
    sleep 1
  fi
  # Re-check if already on ap0
  [ "$_current_iface" = "ap0" ] && _hotspot_on ap0 && exit 0
fi

# ── Rewrite keyfile (never explicitly bring down ap0 to protect wlan0 STA) ──
_band_line=""
_channel_line=""
[ -n "$_band" ] && _band_line="band=$_band"
[ -n "$_channel" ] && _channel_line="channel=$_channel"

cat > "$HOTSPOT_FILE" <<HOTSPOT_KF
[connection]
id=physicar-hotspot
uuid=${_uuid}
type=wifi
interface-name=${_new_iface}
autoconnect=false

[wifi]
ssid=${_ssid}
mode=ap
${_band_line}
${_channel_line}

[wifi-security]
key-mgmt=wpa-psk
proto=rsn
pairwise=ccmp
group=ccmp
pmf=1
# Disable WPS advertisement (same as the physicar.sh keyfile) — without
# this, every migrate rewrite resurrects WPS and Windows prompts for a
# router PIN instead of the passphrase until the next reboot re-heals it.
wps-method=1
psk=${_psk}

[ipv4]
method=shared
address1=10.42.0.1/24

[ipv6]
method=auto
addr-gen-mode=default

[proxy]
HOTSPOT_KF
chmod 600 "$HOTSPOT_FILE"
nmcli connection load "$HOTSPOT_FILE" 2>/dev/null
sleep 1

# ── Start hotspot on new interface ──
_nm_wait_ready "$_new_iface"
if nmcli connection up physicar-hotspot 2>/dev/null; then
  log "Hotspot started on $_new_iface"
  # Disable power save on the AP interface
  iw dev "$_new_iface" set power_save off 2>/dev/null || true
else
  log "ERROR: Hotspot failed on $_new_iface"
  if [ "$_new_iface" != "ap0" ]; then
    log "Falling back to ap0"
    # ap0 is not there yet when the adapter has been plugged in since boot
    if ! iw dev ap0 info >/dev/null 2>&1; then
      iw dev wlan0 interface add ap0 type __ap 2>/dev/null || true
    fi
    sed -i "s/^interface-name=.*/interface-name=ap0/" "$HOTSPOT_FILE"
    # Remove band/channel so ap0 follows STA
    sed -i '/^band=/d; /^channel=/d' "$HOTSPOT_FILE"
    nmcli connection load "$HOTSPOT_FILE" 2>/dev/null
    sleep 1
    _nm_wait_ready ap0
    nmcli connection up physicar-hotspot 2>/dev/null || log "ERROR: ap0 fallback also failed"
  fi
fi

# ── Update avahi ──
if [ -f /etc/avahi/avahi-daemon.conf ]; then
  _active_iface=$(grep -m1 '^interface-name=' "$HOTSPOT_FILE" | cut -d= -f2)
  _cur_avahi=$(grep -m1 '^allow-interfaces=' /etc/avahi/avahi-daemon.conf 2>/dev/null | cut -d= -f2)
  if [ "$_cur_avahi" != "$_active_iface" ]; then
    sed -i "s/^#*allow-interfaces=.*/allow-interfaces=${_active_iface}/" /etc/avahi/avahi-daemon.conf
    systemctl restart avahi-daemon 2>/dev/null || true
  fi
fi

#!/usr/bin/env bash
set -euo pipefail

# Defaults
SOURCE="/dev/mmcblk0"
USB_DISK=""
OUTPUT_NAME="physicar-$(date +%Y%m%d).img"
COMPRESS=true

log()   { echo "[INFO] $1"; }
warn()  { echo "[WARN] $1"; }
error() { echo "[ERROR] $1"; exit 1; }

# This robot's identity, network credentials and update state, removed from
# the COPY (never from this robot): a kit flashed from the image makes its own
# at its first boot — SSH host keys (physicar.sh), machine-id (systemd),
# NetworkManager's secret key (NetworkManager), the hotspot profile
# (physicar.sh). Saved Wi-Fi networks and the Imager's Wi-Fi password are this
# site's, not the kits'. Settings meant to travel with a cloned card stay
# (userdata/.env). deploy/README.md lists what is and is not removed.
#
# The copy is a raw image: a removed file's bytes would stay in its free
# blocks, so every file is overwritten in place before it goes.
wipe_rm() {
  local f n
  for f in "$@"; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    n=$(stat -c %s "$f")
    if (( n > 0 )); then
      dd if=/dev/zero of="$f" bs=4096 count=$(( (n + 4095) / 4096 )) conv=notrunc,fsync status=none
    fi
    rm -f -- "$f"
  done
}

scrub_root() {
  local root="$1"
  [[ -n "$root" && -f "$root/etc/os-release" ]] || return 1
  wipe_rm "$root"/etc/ssh/ssh_host_*_key "$root"/etc/ssh/ssh_host_*_key.pub
  # emptied, not removed: systemd writes a new id there at the next boot
  dd if=/dev/zero of="$root/etc/machine-id" bs=64 count=1 conv=notrunc,fsync status=none
  : > "$root/etc/machine-id"
  wipe_rm "$root/var/lib/dbus/machine-id"   # unless it is the usual link to /etc/machine-id
  # keeps this robot's name in /etc/hostname: without it cloud-init starts the copy as
  # "physicar"; physicar.sh then names the new board and puts the file back
  rm -f "$root/etc/cloud/cloud.cfg.d/99-physicar-hostname.cfg"
  wipe_rm "$root/var/lib/NetworkManager/secret_key"
  # Saved networks and their passwords. NetworkManager on Ubuntu keeps the
  # profiles it makes (nmcli, the rear screen, and the Imager's network that
  # install-real.sh moves into it) as netplan files 90-NM-*.yaml; keyfiles
  # (the hotspot) stay in system-connections; 50-cloud-init.yaml is the
  # Imager's. 01-netcfg.yaml (a link into the repository) stays.
  wipe_rm "$root"/etc/NetworkManager/system-connections/*.nmconnection
  wipe_rm "$root"/etc/netplan/90-NM-*.yaml
  wipe_rm "$root/etc/netplan/50-cloud-init.yaml" "$root/etc/netplan/50-cloud-init.yaml.bak"
  # cloud-init's copies of the Imager's network settings: the applied config,
  # the cached data source (rebuilt from the card at the next boot) and its log
  wipe_rm "$root"/var/lib/cloud/instances/*/network-config.json "$root"/var/lib/cloud/instances/*/obj.pkl
  wipe_rm "$root"/var/log/cloud-init.log* "$root"/var/log/cloud-init-output.log*
  # this robot's update state (a tag skipped here must not be skipped on every kit)
  wipe_rm "$root/opt/physicar/.physicar-update-pending" "$root/opt/physicar/.physicar-update-skip"
  # the menu this robot's rear screen showed last: a new kit starts with the first one
  wipe_rm "$root/opt/physicar/userdata/kiosk.json"
}

# The boot partition: Raspberry Pi Imager writes the Wi-Fi it was given, with
# its password, into network-config. cloud-init's network setup is disabled on
# PhysiCar robots (install-real.sh), so the file only has to stay valid.
scrub_boot() {
  local boot="$1" n
  [[ -n "$boot" && -d "$boot" ]] || return 1
  [[ -f "$boot/network-config" ]] || return 0
  n=$(stat -c %s "$boot/network-config")
  if (( n > 0 )); then
    dd if=/dev/zero of="$boot/network-config" bs=512 count=$(( (n + 511) / 512 )) conv=notrunc,fsync status=none
  fi
  cat > "$boot/network-config" <<'NETCFG'
# The Wi-Fi settings of the robot this image was made from were removed
# (deploy/create-real-image.sh). PhysiCar robots set up their network with
# NetworkManager; cloud-init's network configuration is disabled.
network:
  version: 2
  ethernets:
    eth0:
      dhcp4: true
      optional: true
NETCFG
}

# scrub_image <img>: the copy's root file system (label "writable") and boot
# partition (label "system-boot") — the Ubuntu Raspberry Pi layout — are
# loop-mounted and scrubbed. Both must be found.
scrub_image() {
  local img="$1" loopdev part bpart root boot rc=1
  loopdev=$(losetup -Pf --show "$img") || return 1
  udevadm settle 2>/dev/null || true   # the partitions' device nodes and labels
  part=$(blkid -o device -t LABEL=writable "$loopdev"p* 2>/dev/null | head -1)
  bpart=$(blkid -o device -t LABEL=system-boot "$loopdev"p* 2>/dev/null | head -1)
  root=$(mktemp -d); boot=$(mktemp -d)
  if [[ -n "$part" && -n "$bpart" ]] && mount "$part" "$root"; then
    if mount "$bpart" "$boot"; then
      scrub_root "$root" && scrub_boot "$boot" && rc=0
      sync
      umount "$boot"
    fi
    sync
    umount "$root"
  fi
  rmdir "$root" "$boot"
  losetup -d "$loopdev"
  return $rc
}

[[ $EUID -ne 0 ]] && error "This script must be run as root: sudo bash $0"

trap 'umount /mnt/physicar_usb 2>/dev/null || true' EXIT

log "PhysiCar SD Card Image Creator"

# Step 1: Find USB disk
disks=$(lsblk -dpno NAME,SIZE,TYPE | awk '$3=="disk" && $2!="0B" && $1!~/mmcblk|loop/' | awk '{print $1}')

if [[ -z "$disks" ]]; then
    error "No USB disk found. Please connect a USB SD card reader with a card inserted."
fi

count=$(echo "$disks" | wc -l)

if [[ $count -gt 1 ]]; then
    echo "Multiple USB disks found:"
    lsblk -dpno NAME,SIZE,MODEL | grep -F "$(echo "$disks")"
    echo ""
    read -rp "Enter the device path to use: " USB_DISK
else
    USB_DISK="$disks"
fi

[[ ! -b "$USB_DISK" ]] && error "Device $USB_DISK does not exist."

# Size check: USB peak usage = max(full source size [dd], used data x1.6 [shrunk .img + .gz]), and the
# file system needs a little room of its own: a disk of the same size as the card is too small.
src_size=$(blockdev --getsize64 "$SOURCE")
usb_size=$(blockdev --getsize64 "$USB_DISK")

used_root=$(df -B1 --output=used / | tail -1 | tr -d ' ')
used_boot=$(df -B1 --output=used /boot/firmware 2>/dev/null | tail -1 | tr -d ' ' || echo 0)
used_size=$(( used_root + used_boot ))
required_used=$(( used_size * 8 / 5 ))
required=$(( src_size > required_used ? src_size : required_used ))

if [[ $usb_size -le $required ]]; then
    error "USB disk ($USB_DISK: $((usb_size/1024/1024/1024))G) too small. Need >= $((required/1024/1024/1024 + 1))G (source $((src_size/1024/1024/1024))G, used data $((used_size/1024/1024/1024))G x1.6)."
fi

log "Source: $SOURCE ($(lsblk -dno SIZE "$SOURCE"))"
log "USB:    $USB_DISK ($(lsblk -dno SIZE "$USB_DISK")) [$(lsblk -dno MODEL "$USB_DISK")]"

warn "This will OVERWRITE all data on $USB_DISK!"
read -rp "Type 'yes' to continue: " confirm
[[ "$confirm" != "yes" ]] && error "Aborted by user."

# Step 2: Format USB as exFAT (Windows/macOS/Linux compatible)
log "Formatting $USB_DISK as exFAT..."
for part in "${USB_DISK}"*[0-9]; do
    umount "$part" 2>/dev/null || true
done
wipefs -a "$USB_DISK"
parted -s "$USB_DISK" mklabel msdos mkpart primary fat32 1MiB 100%
partprobe "$USB_DISK"
sleep 2

usb_part="${USB_DISK}1"
[[ ! -b "$usb_part" ]] && usb_part="${USB_DISK}p1"
[[ ! -b "$usb_part" ]] && error "Cannot find partition on $USB_DISK after format."

mkfs.exfat -n "PHYSICAR" "$usb_part"

mount_point="/mnt/physicar_usb"
mkdir -p "$mount_point"
mount "$usb_part" "$mount_point"

# Step 3: Disable swap and zero swapfile (saves ~8GB)
if swapon --show | grep -q '/swapfile'; then
    log "Disabling swap and zeroing swapfile..."
    swapoff /swapfile
    swap_mb=$(( $(stat -c%s /swapfile) / 1024 / 1024 ))
    dd if=/dev/zero of=/swapfile bs=1M count=$swap_mb 2>/dev/null || true
    mkswap /swapfile
fi

# Step 4: Zero free blocks for better compression
log "Zeroing free blocks (fstrim)..."
fstrim -v / 2>/dev/null || warn "fstrim on / failed (non-fatal)"
fstrim -v /boot/firmware 2>/dev/null || true

# Step 5: dd source -> .img file on USB
img_path="$mount_point/${OUTPUT_NAME}"
src_bytes=$(blockdev --getsize64 "$SOURCE")
src_size_g=$(( src_bytes / 1024 / 1024 / 1024 ))

log "Copying $SOURCE -> $img_path (${src_size_g}G)..."
pv -petras "$src_bytes" < "$SOURCE" | dd of="$img_path" bs=4M conv=fsync iflag=fullblock 2>/dev/null
sync
[[ -z "${swap_mb:-}" ]] || swapon /swapfile || warn "swap stays off until the next boot"   # off since step 3

# Step 5b: remove this robot's identity from the copy (see scrub_root)
log "Removing this robot's SSH host keys, machine-id, saved Wi-Fi networks and update state from the copy..."
if ! scrub_image "$img_path"; then
    rm -f "$img_path"
    error "Could not open the copy's root or boot partition to clean it; no image was made."
fi

# Step 6: PiShrink (shrink filesystem + partition + add first-boot auto-expand)
log "Running PiShrink (shrink + first-boot auto-expand)..."
pishrink.sh -a "$img_path" || warn "PiShrink failed (non-fatal, image is still valid)"

img_final_mb=$(( $(stat -c%s "$img_path") / 1024 / 1024 ))
log "Image size after PiShrink: ${img_final_mb}MB"

# Step 7: Compress (optional)
if [[ "$COMPRESS" == true ]]; then
    img_bytes_after=$(stat -c%s "$img_path")
    log "Compressing with pigz..."
    pv -petras "$img_bytes_after" "$img_path" | pigz -1 > "${img_path}.gz"
    sync
    rm -f "$img_path"
    final_name="${OUTPUT_NAME}.gz"
else
    final_name="${OUTPUT_NAME}"
fi

final_size=$(du -h "$mount_point/$final_name" | awk '{print $1}')
umount "$mount_point"

log "DONE!"
log "Image: $final_name ($final_size)"
log "Stored on: $USB_DISK (label: PHYSICAR)"

log "To flash this image:"
if [[ "$COMPRESS" == true ]]; then
    log "  - Raspberry Pi Imager -> Use custom -> select the .img.gz file"
    log "  - Or: zcat ${OUTPUT_NAME}.gz | sudo dd of=/dev/sdX bs=4M status=progress"
else
    log "  - Raspberry Pi Imager -> Use custom -> select the .img file"
    log "  - Or: sudo dd if=${OUTPUT_NAME} of=/dev/sdX bs=4M status=progress"
fi
log "The image will auto-expand to fill the target SD card on first boot."

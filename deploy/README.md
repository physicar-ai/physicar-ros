# PhysiCar Deploy

## SIM

Ubuntu 26.04 — ROS nodes run natively in the workspace. The simulator itself
(Gazebo, the simulation API, the 3D viewer) runs in its own container
(`simulator`, 172.30.0.3 on the docker network `physicar`). It is the robot's
virtual hardware — it provides the same ROS topics as the real robot's drivers
(sensors, `/cmd_vel` drive, compressed camera stream) — so `sim.launch.py`
equals `real.launch.py` minus the hardware drivers; DDS crosses the docker
network (`deploy/sim/cyclonedds-net.xml`); the simulation API accepts commands only from the browser (host gate), the workspace may read its status.

### Install

```bash
sudo mkdir -p /opt/physicar/src && sudo chown -R physicar:physicar /opt/physicar
git clone https://github.com/physicar-ai/physicar-ros.git /opt/physicar/src/physicar-ros
sudo bash /opt/physicar/src/physicar-ros/deploy/install-sim.sh
```

## Real (Raspberry Pi 5)

### Prerequisites

1. Flash Ubuntu 26.04 Server image to SD card with [Raspberry Pi Imager](https://www.raspberrypi.com/software/) (set username to `physicar`). Ubuntu 26.04 needs a Pi 5 bootloader dated 2025-02-11 or later; the installer runs `rpi-eeprom-update -a`, but a board with an older EEPROM must be updated once from a working OS first.
2. Connect Ethernet cable
3. Boot and SSH in: `ssh physicar@physicar.local` (Imager's first-boot cloud-init installs
   avahi-daemon for the name; if the first boot had no internet, use the IP from the router)

### Install

Run it inside `tmux` (on the image) so an SSH hiccup cannot kill the installer.

```bash
sudo apt-get update && sudo apt-get install -y git curl
# A fresh card starts with the date of its image, and git refuses GitHub's certificate until the date is right.
d=$(curl -skI https://github.com | tr -d '\r' | grep -i '^date:') && sudo date -s "${d#*: }"
sudo mkdir -p /opt/physicar/src && sudo chown -R physicar:physicar /opt/physicar
sudo -u physicar git clone https://github.com/physicar-ai/physicar-ros.git /opt/physicar/src/physicar-ros
sudo bash /opt/physicar/src/physicar-ros/deploy/install-real.sh
sudo reboot
```

### Create a distributable SD image

Clone a set-up robot to a flashable image. Run on the robot with a USB drive
plugged in (wiped to exFAT, holds the output). It must be larger than the SD card
and at least 1.6 times the space in use on it.

```bash
sudo bash /opt/physicar/src/physicar-ros/deploy/create-real-image.sh
```

Output: `physicar-YYYYMMDD.img.gz` on the USB. Flash with Raspberry Pi Imager; auto-expands on first boot.
The copy (never the source robot) is cleaned before it is written to the USB
drive; each flashed kit makes its own identity and hotspot at first boot.

Removed from the copy:
- SSH host keys (`/etc/ssh/ssh_host_*`); `/etc/machine-id` is emptied and
  `/var/lib/dbus/machine-id` removed unless it is the usual link to it.
- `/etc/cloud/cloud.cfg.d/99-physicar-hostname.cfg`, which keeps this robot's
  name over a reboot (each kit's `physicar.sh` puts it back after setting its own).
- NetworkManager's `secret_key` and every saved network with its password:
  keyfiles in `/etc/NetworkManager/system-connections/` (the hotspot's
  included) and the profiles NetworkManager keeps as `/etc/netplan/90-NM-*.yaml`
  (Wi-Fi joined from the rear screen or nmcli, and the Imager's network that
  `install-real.sh` moved into NetworkManager).
- The Imager's network settings: `/etc/netplan/50-cloud-init.yaml` and
  `50-cloud-init.yaml.bak`, cloud-init's copies (`network-config.json` and the
  cached `obj.pkl` under `/var/lib/cloud/instances/`, and its logs
  `/var/log/cloud-init*.log*`), and `network-config` on the `system-boot`
  partition, which is replaced by a plain wired-only file.
- This robot's update state: `/opt/physicar/.physicar-update-pending` and
  `.physicar-update-skip`.
- The menu its rear screen showed last: `/opt/physicar/userdata/kiosk.json`.

Not removed, so check the source robot first:
- `/opt/physicar/userdata/`: a `password` there replaces every kit's own
  default password; `.env` settings are meant to travel.
- `~/.ssh/authorized_keys`.
- The student workspace and code-server state under `/home/physicar`.
- `user-data` on `system-boot` (the Imager's user settings, and any blocks
  added with `PASSWORD_RESET.md`).

### Certificate of real.physicar.ai

A robot serves its console at `https://real.physicar.ai` on its own Wi-Fi
(the name resolves to the hotspot address 10.42.0.1). All robots share one
Let's Encrypt certificate, reissued every 7 days and published at
`https://real-cert.physicar.ai/current/` (`fullchain.pem`, `privkey.pem`,
`meta.json`; public on purpose). It reaches a robot in two ways, and both end
in the same place: `/etc/nginx/ssl/le.crt` and `le.key`,
`/var/lib/physicar/cert-fingerprint`, an nginx reload, and
`/etc/nginx/html/cert_info` for the certificate gate.

1. **Download** — whenever the robot has internet, the watcher in
   `physicar.sh` (`fetch_cert_once`) downloads the current certificate.
2. **Carried by a browser** — for a robot that stays offline. A browser that
   visited `https://physicar.ai` while online keeps the current certificate
   in cookies (`physicar_cert_bundle_0`, `_1`, …; `Domain=physicar.ai;
   Path=/network/cert-offer`, not `Secure`, kept until the certificate
   expires). On the robot's Wi-Fi the browser sends them with
   `POST /network/cert-offer`:
   - `static/internet.html` makes that call before it asks for the robot to
     be put on the internet (the page a browser reaches over plain HTTP when
     the certificate has expired), and continues to `https://real.physicar.ai/`
     if the robot took the certificate;
   - `static/js/cert-offer.js` makes it once per load of the workbench page,
     so a robot is renewed before its certificate expires. When the robot
     took the certificate, the script renews that tab's cookie for the
     certificate gate, as `/internet` would.

   `physicar_webserver/cert_offer.py` rebuilds the two PEM files from the
   cookies and hands them to the watcher (`install_offered_cert` in
   `physicar.sh`), which installs them only if all of this holds; otherwise
   nothing changes:
   - the chain leads to a root of the system trust store, for a server, for
     the name `real.physicar.ai` (`openssl verify -no_check_time`: the dates
     are left out because the clock of an offline robot is behind);
   - it is not expired by the robot's own clock, and it expires later than
     the certificate the robot has;
   - the key belongs to the certificate.

   The answer is `{"installed": bool, "reason": "..."}`; the reasons are
   listed in `cert_offer.handle`. The cookies are set by the site
   (physicar-ai-site `functions/real-cert.js`; the value format is described
   there and in `cert_offer.py`, change both together). Nothing is shown to
   the user in either direction.

Limits: only a browser that visited physicar.ai within the certificate's
lifetime carries a usable one, and an address typed with `https://` on a robot
whose certificate has expired shows the browser's own warning (no page of the
robot runs there); `real.physicar.ai` without a scheme, or with `http://`,
reaches `/internet`.

The hand-over on `/internet` depends on browsers sending a cookie that was set
over HTTPS to the same name over plain HTTP (they do: Chrome 149, Firefox 157,
WebKit 27.2). Chrome has an experiment, off by default, that binds cookies to
their scheme (`EnableSchemeBoundCookies`); with it only the workbench page's
background offer, which runs over HTTPS, still works.

### Calibration of a card written anew

A robot without `/opt/physicar/userdata/calibration.json` (the card was written
anew, nobody has calibrated since) asks `POST https://api.physicar.ai/robot-calibration`
for the values AI Castle keeps under its S/N, once it has internet, and saves
them when it has stood for 10 s (`physicar_webserver/calibration_fill.py`). Only
the S/N is sent, only the numbers come back. An existing file is never changed,
nothing is shown, and a robot AI Castle has no values for stays as it is.



## Update propagation (real robots)

`updater.sh` refreshes the repo checkout and rebuilds ROS packages; it never
re-runs the installer. The checkout and build happen at boot (`--boot`); an
update counts as done once it is built. A tag that does not build on the
machine sends it back to the revision its install was built from (rebuilt),
and that tag is skipped until a newer one appears
(`/opt/physicar/.physicar-update-skip`). The marker
`/opt/physicar/.physicar-update-pending` keeps an update that a power cut
interrupted, and the next boot finishes it (checkout again, build). For a
change to reach robots in the field it must therefore live on one of these
paths:

1. **Repo-direct (preferred)** — the running system executes/serves the repo
   copy itself: `physicar.sh`, systemd units, udev rules, nginx config,
   netplan/NM conf, webserver static+python, the wifi autobind/migrate
   scripts (udev runs them from the repo), `cyclonedds.xml`, bashrc hook.
2. **Boot-refreshed** — `physicar.sh` re-applies it every boot when the repo
   copy changed: snap chromium kiosk policy, NM dispatcher hook (root-owned
   file requirement), the cloud-init host name drop-in, the PWM overlay dtbo
   (recompiled; both apply next boot),
   code-server binary (pinned by `deploy/code-server-pin`; `updater.sh` fetches a new
   one while the robot runs, the next boot switches to it), code-server
   webview patches and settings merge, DDS sysctl values, Jupyter kernel file.
3. **Install-only — NOT updatable in the field.** Changing any of these
   requires a new SD image: apt/pip package set (except the `physicar`
   package, which the updater upgrades), ufw rules, `config.txt` lines,
   sudoers, group memberships, usb_modeswitch config, DKMS drivers, kernel.
   New installations and images take the ROS packages of one dated snapshot
   (`ros-snapshot.sh` holds the date) and the pip versions of
   `pip-versions.txt`, not the newest of the day.

`deploy/real/**` is never read by the simulator; sim-shared surfaces are
`physicar_webserver/`, `physicar_tools/`, the ROS packages, `updater.sh`,
and `deploy/sim/**` + `install-sim.sh`.

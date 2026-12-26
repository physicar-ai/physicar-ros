#!/usr/bin/env python3
"""
Network router - WiFi scan/connect, network info, internet status, AP info.

Used by kiosk page, main app, and any other client that needs network control.
Endpoints are mounted at /network/* and kiosk.py exposes /kiosk/* aliases for
backward compatibility.
"""

import asyncio
import concurrent.futures
import os
import subprocess
import socket
import re
import threading
import time
from typing import Optional
from fastapi import APIRouter, HTTPException, Query, Request
from pydantic import BaseModel

from physicar_webserver.auth import get_password
from physicar_webserver.ros_bridge import get_ros_bridge

router = APIRouter(prefix="/network", tags=["Network"])

# nmcli / iw / ip calls take seconds (a scan about 20 s, a connect up to 30 s
# per step). The endpoints below run them on this one worker, never on the
# event loop (which would freeze every stream and the drive keep-alive in the
# meantime). One worker keeps them in order, as the loop did; the camera and
# lidar streams keep the default executor's threads.
_NET_WORKER = concurrent.futures.ThreadPoolExecutor(
    max_workers=1, thread_name_prefix="network")


async def _off_loop(fn, *args):
    loop = asyncio.get_running_loop()
    return await loop.run_in_executor(_NET_WORKER, fn, *args)


# What only looks (state, networks known so far, internet check) does not wait
# behind a scan, a join or the internet check of another request.
_NET_READER = concurrent.futures.ThreadPoolExecutor(
    max_workers=4, thread_name_prefix="network-read")


async def _read(fn, *args):
    loop = asyncio.get_running_loop()
    return await loop.run_in_executor(_NET_READER, fn, *args)


# ─────────────────────────────────────────────────────────────────────────────
# Helpers
# ─────────────────────────────────────────────────────────────────────────────

def _is_sim() -> bool:
    """Check if running in SIM mode (set by sim.launch.py)."""
    try:
        bridge = get_ros_bridge()
        node = bridge._node
        return bool(node.has_parameter("use_sim_time") and
                    node.get_parameter("use_sim_time").value)
    except Exception:
        return False


# Hotspots of kits are left out of the Wi-Fi lists: physicar-*, and names built like this kit's
# own, <HOSTNAME_PREFIX>-<8-hex id> (physicar.sh checks the prefix and exports it).
_KIT_AP = re.compile(
    r'physicar-.*|%s-[0-9a-f]{8}' % re.escape(os.environ.get('HOSTNAME_PREFIX') or 'physicar'),
    re.IGNORECASE,
)


# ─────────────────────────────────────────────────────────────────────────────
# Models
# ─────────────────────────────────────────────────────────────────────────────

class WifiNetwork(BaseModel):
    ssid: str
    signal: int  # dBm
    security: str  # "open" | "wpa" | "wep" | "enterprise"
    frequency: int  # MHz


class WifiConnectRequest(BaseModel):
    ssid: str
    password: Optional[str] = None
    identity: Optional[str] = None  # 802.1X username


class NetworkInfo(BaseModel):
    wifi_ip: str
    wifi_mac: str
    wifi_ssid: str
    eth_ip: str
    eth_mac: str
    hostname: str
    mdns: str


# ─────────────────────────────────────────────────────────────────────────────
# WiFi scan helpers
# ─────────────────────────────────────────────────────────────────────────────

def _nmcli_fields(line: str) -> list[str]:
    """Fields of one line of `nmcli -t` / `-g` output. Terse mode separates
    fields with ':' and escapes ':' and '\\' inside a value with '\\'
    (`Lab\\: 5G` is the network "Lab: 5G")."""
    fields, cur, escaped = [], [], False
    for ch in line:
        if escaped:
            cur.append(ch)
            escaped = False
        elif ch == "\\":
            escaped = True
        elif ch == ":":
            fields.append("".join(cur))
            cur = []
        else:
            cur.append(ch)
    fields.append("".join(cur))
    return fields


def _nmcli_value(text: str) -> str:
    """The single value printed by `nmcli -g <field>`, unescaped."""
    return ":".join(_nmcli_fields(text.strip()))


def _decode_iw_ssid(raw: str) -> str:
    try:
        decoded = re.sub(
            r'\\x([0-9a-fA-F]{2})',
            lambda m: chr(int(m.group(1), 16)),
            raw
        )
        return decoded.encode('latin-1').decode('utf-8')
    except (UnicodeDecodeError, UnicodeEncodeError):
        return raw


_WIFI_LIST = ["nmcli", "-t", "-f", "SSID,SIGNAL,SECURITY,FREQ", "dev", "wifi", "list", "ifname", "wlan0"]


def _start_wifi_scan() -> None:
    # Best-effort rescan. If the radio is busy or we just rescanned, nmcli
    # may exit non-zero or hit timeout — that's fine, the cached list is read
    # next. Treating rescan failure as fatal is the main reason the UI used
    # to show "Scan failed" 1-in-5 times.
    try:
        subprocess.run(
            ["sudo", "nmcli", "dev", "wifi", "rescan", "ifname", "wlan0"],
            capture_output=True, text=True, timeout=10
        )
    except Exception:
        pass


def _parse_nmcli_scan() -> list[WifiNetwork]:
    _start_wifi_scan()

    try:
        result = subprocess.run(_WIFI_LIST, capture_output=True, text=True, timeout=10)
        if result.returncode != 0:
            return []
    except Exception:
        return []

    if not result.stdout.strip():
        # Cached list empty — give the radio a moment and re-query once.
        time.sleep(1.5)
        try:
            result = subprocess.run(_WIFI_LIST, capture_output=True, text=True, timeout=10)
            if result.returncode != 0 or not result.stdout.strip():
                return []
        except Exception:
            return []
    return _parse_wifi_list(result.stdout)


_wifi_scan_at = float("-inf")


def _wifi_list_now(every: float) -> list[WifiNetwork]:
    """The networks NetworkManager knows at this moment. A new scan is started
    but not waited for: what it finds is in the next answers."""
    global _wifi_scan_at
    if time.monotonic() - _wifi_scan_at >= every:
        _wifi_scan_at = time.monotonic()
        threading.Thread(target=_start_wifi_scan, daemon=True).start()
    try:
        result = subprocess.run(_WIFI_LIST + ["--rescan", "no"], capture_output=True, text=True, timeout=10)
    except Exception:
        return []
    return _parse_wifi_list(result.stdout)


def _parse_wifi_list(text: str) -> list[WifiNetwork]:
    seen = set()
    networks: list[WifiNetwork] = []
    for line in text.strip().split('\n'):
        if not line.strip():
            continue
        parts = _nmcli_fields(line)
        if len(parts) < 4:
            continue
        ssid = parts[0].strip()
        if not ssid or ssid == '--' or ssid in seen:
            continue
        if _KIT_AP.fullmatch(ssid):
            continue
        seen.add(ssid)
        try:
            sig_pct = int(parts[1])
        except ValueError:
            sig_pct = 0
        signal_dbm = -100 + sig_pct
        sec_str = parts[2].strip().upper()
        if '802.1X' in sec_str:
            security = 'enterprise'
        elif 'WPA' in sec_str or 'SAE' in sec_str:
            security = 'wpa'
        elif 'WEP' in sec_str:
            security = 'wep'
        else:
            security = 'open'
        try:
            frequency = int(parts[3].strip().split()[0])
        except (ValueError, IndexError):
            frequency = 0
        networks.append(WifiNetwork(
            ssid=ssid, signal=signal_dbm, security=security, frequency=frequency
        ))
    networks.sort(key=lambda x: x.signal, reverse=True)
    return networks


def _parse_iw_scan_fallback() -> list[WifiNetwork]:
    try:
        result = subprocess.run(
            ["sudo", "iw", "dev", "wlan0", "scan"],
            capture_output=True, text=True, timeout=15
        )
        output = result.stdout
        if 'busy' in output.lower() or not output.strip():
            return []
    except Exception:
        return []

    networks = []
    current = {}
    for line in output.split('\n'):
        line = line.strip()
        if line.startswith('BSS '):
            if current.get('ssid'):
                networks.append(current)
            mac_match = re.match(r'BSS ([0-9a-f:]+)', line)
            current = {
                'mac': mac_match.group(1) if mac_match else '',
                'ssid': '',
                'signal': -100,
                'security': 'open',
                'frequency': 0,
            }
        elif 'SSID:' in line:
            ssid = line.split('SSID:', 1)[1].strip()
            current['ssid'] = _decode_iw_ssid(ssid)
        elif 'signal:' in line:
            sig_match = re.search(r'(-?\d+)', line)
            if sig_match:
                current['signal'] = int(sig_match.group(1))
        elif 'freq:' in line:
            freq_match = re.search(r'(\d+)', line)
            if freq_match:
                current['frequency'] = int(float(freq_match.group(1)))
        elif 'Authentication suites:' in line:
            if '802.1X' in line:
                current['security'] = 'enterprise'
            elif current['security'] != 'enterprise':
                current['security'] = 'wpa'
        elif 'WPA' in line or 'RSN' in line:
            if current['security'] != 'enterprise':
                current['security'] = 'wpa'
        elif 'WEP' in line:
            if current['security'] == 'open':
                current['security'] = 'wep'
    if current.get('ssid'):
        networks.append(current)

    seen = set()
    out: list[WifiNetwork] = []
    for n in networks:
        if n['ssid'] and n['ssid'] not in seen:
            if _KIT_AP.fullmatch(n['ssid']):
                continue
            seen.add(n['ssid'])
            out.append(WifiNetwork(
                ssid=n['ssid'],
                signal=n['signal'],
                security=n['security'],
                frequency=n['frequency'],
            ))
    out.sort(key=lambda x: x.signal, reverse=True)
    return out


def _parse_iw_scan() -> list[WifiNetwork]:
    networks = _parse_nmcli_scan()
    if networks:
        return networks
    return _parse_iw_scan_fallback()


# ─────────────────────────────────────────────────────────────────────────────
# Network info helpers
# ─────────────────────────────────────────────────────────────────────────────

def _nm_device(interface: str) -> dict[str, str]:
    """What NetworkManager knows about an interface; {} if it does not manage it.
    It answers at once, whereas `ip` and `iw` stand still while the radio scans
    (up to 4 s, every time a page shows the Wi-Fi list)."""
    try:
        result = subprocess.run(
            ["nmcli", "-t", "-f", "GENERAL.STATE,GENERAL.HWADDR,GENERAL.CON-UUID,IP4.ADDRESS", "device", "show", interface],
            capture_output=True, text=True, timeout=5
        )
    except Exception:
        return {}
    fields = dict(line.split(":", 1) for line in result.stdout.splitlines() if ":" in line)
    return {} if fields.get("GENERAL.STATE", "10").startswith("10 ") else fields


def _interface_info(interface: str) -> tuple[str, str]:
    """(IPv4 address, MAC) of an interface, '' where there is none."""
    device = _nm_device(interface)
    if device:
        return (device.get("IP4.ADDRESS[1]", "").split("/")[0],
                device.get("GENERAL.HWADDR", "").lower())
    ip_addr = ""
    mac_addr = ""
    try:
        result = subprocess.run(
            ["ip", "addr", "show", interface],
            capture_output=True, text=True, timeout=5
        )
        ip_match = re.search(r'inet (\d+\.\d+\.\d+\.\d+)', result.stdout)
        if ip_match:
            ip_addr = ip_match.group(1)
        mac_match = re.search(r'link/ether ([0-9a-f:]+)', result.stdout)
        if mac_match:
            mac_addr = mac_match.group(1)
    except Exception:
        pass
    return ip_addr, mac_addr


def _wifi_ssid() -> str:
    """Name of the network wlan0 is connected to, '' if none."""
    device = _nm_device("wlan0")
    if not device.get("GENERAL.STATE", "").startswith("100 "):
        return ""
    try:
        result = subprocess.run(
            ["nmcli", "-g", "802-11-wireless.ssid", "connection", "show", "uuid", device.get("GENERAL.CON-UUID", "")],
            capture_output=True, text=True, timeout=5
        )
    except Exception:
        return ""
    return _nmcli_value(result.stdout)


def _get_network_info() -> NetworkInfo:
    wifi_ip, wifi_mac = _interface_info("wlan0")
    eth_ip, eth_mac = _interface_info("eth0")
    wifi_ssid = _wifi_ssid()

    try:
        hostname = socket.gethostname()
    except Exception:
        hostname = "physicar"

    return NetworkInfo(
        wifi_ip=wifi_ip,
        wifi_mac=wifi_mac,
        wifi_ssid=wifi_ssid,
        eth_ip=eth_ip,
        eth_mac=eth_mac,
        hostname=hostname,
        mdns=f"{hostname}.local",
    )


# ─────────────────────────────────────────────────────────────────────────────
# Endpoints
# ─────────────────────────────────────────────────────────────────────────────

@router.get("/info", response_model=NetworkInfo)
async def network_info():
    """Get current network information (IP, hostname, mDNS, connected SSID)."""
    return await _read(_network_info_blocking)


def _network_info_blocking() -> NetworkInfo:
    if _is_sim():
        try:
            hostname = socket.gethostname()
        except Exception:
            hostname = "physicar"
        eth_ip, eth_mac = "", ""
        try:
            result = subprocess.run(
                ["ip", "addr", "show", "eth0"],
                capture_output=True, text=True, timeout=5
            )
            ip_match = re.search(r'inet (\d+\.\d+\.\d+\.\d+)', result.stdout)
            if ip_match:
                eth_ip = ip_match.group(1)
            mac_match = re.search(r'link/ether ([0-9a-f:]+)', result.stdout)
            if mac_match:
                eth_mac = mac_match.group(1)
        except Exception:
            pass
        return NetworkInfo(
            wifi_ip="", wifi_mac="", wifi_ssid="",
            eth_ip=eth_ip, eth_mac=eth_mac,
            hostname=hostname, mdns=f"{hostname}.local",
        )
    return _get_network_info()


@router.get("/wifi/scan", response_model=list[WifiNetwork])
async def wifi_scan(
    wait: bool = Query(True, description="false: answer at once with the networks known so far, a new scan runs meanwhile"),
    every: float = Query(15.0, description="with wait=false: no new scan within this many seconds after the last one"),
):
    """Scan for available WiFi networks."""
    if _is_sim():
        return []
    return await (_off_loop(_parse_iw_scan) if wait else _read(_wifi_list_now, every))


@router.get("/internet")
async def internet_status():
    """Check internet connectivity via WiFi (wlan0) and Ethernet (eth0)."""
    return await _read(_internet_status_blocking)


def _internet_status_blocking() -> dict:
    if _is_sim():
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.settimeout(2)
            s.connect(("8.8.8.8", 53))
            s.close()
            internet = True
        except Exception:
            internet = False
        return {"wifi": False, "ethernet": internet}

    def _check_interface(interface: str) -> bool:
        local_ip, _ = _interface_info(interface)
        if not local_ip:
            return False
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.settimeout(2)
            s.bind((local_ip, 0))
            s.connect(("8.8.8.8", 53))
            s.close()
            return True
        except Exception:
            return False

    return {
        "wifi": _check_interface("wlan0"),
        "ethernet": _check_interface("eth0"),
    }


# ─────────────────────────────────────────────────────────────────────────────
# TLS cert refresh
# ─────────────────────────────────────────────────────────────────────────────
#
# The host-side cert watcher (physicar.sh, fetch_cert_once loop) keeps
# /etc/nginx/ssl/le.{crt,key} in sync with https://real-cert.physicar.ai.
# Whether that certificate is still valid is judged by the visiting browser
# (static/internet.html, in front of https://real.physicar.ai/), not here: an
# offline robot has no clock to judge it with.

_CERT_REFRESH_PID_FILE = "/run/physicar/cert-fetcher.pid"


@router.post("/cert-refresh")
async def cert_refresh():
    """
    Ask the host cert-watcher (physicar.sh) to fetch a new cert now instead
    of waiting for its next try.

    Implementation: send SIGUSR1 to the PID stored in
    /run/physicar/cert-fetcher.pid.  The watcher's USR1 trap kills its inner
    `sleep`, which makes the loop fall through to fetch_cert_once().

    Always returns 200 (best-effort); static/internet.html sees the result
    by polling /auth/cert.
    """
    import os
    import signal

    if _is_sim():
        return {"signalled": False, "reason": "sim"}

    try:
        with open(_CERT_REFRESH_PID_FILE, "r") as f:
            pid = int(f.read().strip())
        os.kill(pid, signal.SIGUSR1)
        return {"signalled": True, "pid": pid}
    except FileNotFoundError:
        return {"signalled": False, "reason": "watcher not running"}
    except (ValueError, ProcessLookupError, PermissionError) as e:
        return {"signalled": False, "reason": str(e)}


@router.post("/cert-offer")
async def cert_offer(request: Request):
    """
    Take the certificate this browser carries from physicar.ai.

    A browser that visited https://physicar.ai while online keeps the current
    certificate of real.physicar.ai in cookies that are sent to this address
    only. The request has no body and no parameters: the cookies are the
    offer. They are rebuilt into the two PEM files and handed to the host
    cert-watcher (physicar.sh, install_offered_cert), which installs them only
    if the chain leads to a root the system trusts, the name and the key
    match, and the certificate expires later than the one the robot has.

    Returns {"installed": bool, "reason": str} (see cert_offer.handle).
    static/internet.html calls this before it asks for the robot to be put on
    the internet, static/js/cert-offer.js once per load of the workbench page.
    """
    if _is_sim():
        return {"installed": False, "reason": "sim"}

    from physicar_webserver import cert_offer as _cert_offer
    # Waits for the watcher (up to a few seconds): keep the event loop free.
    return await asyncio.to_thread(_cert_offer.handle, dict(request.cookies))


@router.get("/ap")
async def ap_info():
    """Get AP (hotspot) information: SSID, password, URL, IP."""
    return await _read(_ap_info_blocking)


def _ap_info_blocking() -> dict:
    if _is_sim():
        return {"ssid": "", "password": "", "ip": "", "url": "", "active": False}

    try:
        # Read actual hotspot SSID from NetworkManager
        result = subprocess.run(
            ["nmcli", "-g", "802-11-wireless.ssid", "connection", "show", "physicar-hotspot"],
            capture_output=True, text=True, timeout=5
        )
        # nmcli may return multiple lines (SSID history); take the first non-empty line
        ap_ssid = next((l for l in result.stdout.splitlines() if l.strip()), '') or socket.gethostname()
    except Exception:
        ap_ssid = socket.gethostname()

    ap_password = get_password()
    ap_ip, _ = _interface_info("ap0")

    return {
        "ssid": ap_ssid,
        "password": ap_password,
        "ip": ap_ip or "10.42.0.1",
        "url": "physicar.local",
        "active": bool(ap_ip),
    }


def _saved_wifi_names(ssid: str) -> list[str]:
    """NetworkManager names of the saved client profiles for this SSID."""
    names: list[str] = []
    try:
        listing = subprocess.run(
            ["nmcli", "-t", "-f", "NAME,TYPE", "connection", "show"],
            capture_output=True, text=True, timeout=10,
        )
    except Exception:
        return names
    for line in (listing.stdout or "").splitlines():
        parts = _nmcli_fields(line)
        if len(parts) < 2 or parts[1] != "802-11-wireless" or parts[0] == "physicar-hotspot":
            continue
        try:
            det = subprocess.run(
                ["nmcli", "-t", "-g", "802-11-wireless.ssid", "connection", "show", parts[0]],
                capture_output=True, text=True, timeout=5,
            )
        except Exception:
            continue
        if det.returncode == 0 and _nmcli_value(det.stdout) == ssid:
            names.append(parts[0])
    return names


# A join is given up after 30 s. nmcli does that itself: stopped from here, only
# sudo would end and nmcli would go on with the join.
_JOIN = ["--wait", "30"]


def _nmcli_with_password(args: list[str], password: str) -> subprocess.CompletedProcess:
    """`sudo nmcli <args> <password>`. sudo writes every command line into the
    system journal, so the password goes in through stdin."""
    return subprocess.run(
        ["sudo", "sh", "-c", 'IFS= read -r password; exec nmcli "$@" "$password"', "nmcli", *args],
        input=password + "\n", capture_output=True, text=True, timeout=40)


def _wifi_error(result: subprocess.CompletedProcess, credentials: str = "Wrong password") -> HTTPException:
    """nmcli's words for a failed join → an answer a person can use."""
    message = result.stderr or result.stdout
    low = message.lower()
    if result.returncode == 3:
        return HTTPException(status_code=408, detail="Connection timeout. Try again.")
    if "no network with ssid" in low or "network could not be found" in low:
        # Not in NetworkManager's own list (any more): out of range, or the
        # list the caller picked from was older.
        return HTTPException(status_code=404, detail="Network not found. Rescan and try again.")
    if any(x in low for x in ("password", "auth", "secrets")):
        return HTTPException(status_code=401, detail=credentials)
    # "Error: Connection activation failed: <reason>", then a hint about journalctl
    reason = next((l for l in message.splitlines() if l.startswith("Error: ")), "")
    reason = reason.removeprefix("Error: ").removeprefix("Connection activation failed: ")
    return HTTPException(status_code=400, detail=reason or "Connection failed")


# How the last join ended. The browser drops a request that is under way when an
# address of the robot changes, as it does in a join: the page asks for it then.
_last_join: dict = {}


async def _join_wifi(join, request) -> dict:
    def run() -> dict:
        global _last_join
        asked = request.model_dump(include={"ssid", "name"})
        try:
            result = join(request)
            _last_join = {**asked, "status": 200, "detail": ""}
            return result
        except HTTPException as e:
            _last_join = {**asked, "status": e.status_code, "detail": e.detail}
            raise
    try:
        return await _off_loop(run)
    finally:
        _bump_network()


@router.get("/wifi/last")
async def wifi_last_join() -> dict:
    """How the last join ended: {ssid or name as asked, status, detail}. While
    one is under way the answer comes when it has ended."""
    return await _off_loop(lambda: _last_join)


@router.post("/wifi/connect")
async def wifi_connect(request: WifiConnectRequest):
    """
    Connect to a WiFi network with NetworkManager (nmcli).
    """
    return await _join_wifi(_wifi_connect_blocking, request)


def _wifi_connect_blocking(request: WifiConnectRequest) -> dict:
    if _is_sim():
        raise HTTPException(status_code=501, detail="WiFi control not available in simulation mode")

    def run_cmd(cmd: list[str], timeout: int = 30) -> subprocess.CompletedProcess:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)

    is_enterprise = bool(request.identity)

    try:
        if is_enterprise:
            con_name = f"wifi-{request.ssid[:20]}"
            run_cmd(["sudo", "nmcli", "connection", "delete", con_name], timeout=10)
            result = _nmcli_with_password([
                "connection", "add",
                "type", "wifi",
                "con-name", con_name,
                "ifname", "wlan0",
                "ssid", request.ssid,
                "--",
                "wifi-sec.key-mgmt", "wpa-eap",
                "802-1x.eap", "peap",
                "802-1x.phase2-auth", "mschapv2",
                "802-1x.identity", request.identity,
                "802-1x.password",
            ], request.password or "")
            if result.returncode == 0:
                result = run_cmd(["sudo", "nmcli", *_JOIN, "connection", "up", con_name], timeout=40)
                if result.returncode == 0:
                    return {"success": True, "message": f"Connected to {request.ssid}"}
                run_cmd(["sudo", "nmcli", "connection", "delete", con_name], timeout=10)
            raise _wifi_error(result, "Wrong username or password")
        else:
            # nmcli cannot put a new password into a profile that already
            # exists for this network ("802-11-wireless-security.key-mgmt:
            # property is missing"), so a saved profile is replaced, not updated.
            if request.password:
                for saved_name in _saved_wifi_names(request.ssid):
                    run_cmd(["sudo", "nmcli", "connection", "delete", saved_name], timeout=10)
            args = [*_JOIN, "dev", "wifi", "connect", request.ssid, "ifname", "wlan0"]
            if request.password:
                result = _nmcli_with_password([*args, "password"], request.password)
            else:
                result = run_cmd(["sudo", "nmcli", *args], timeout=40)
            if result.returncode == 0:
                return {"success": True, "message": f"Connected to {request.ssid}"}
            error = _wifi_error(result)
            if error.status_code == 401 and request.password:
                # nmcli keeps the profile it has just made: do not leave one
                # with a wrong password behind.
                for saved_name in _saved_wifi_names(request.ssid):
                    run_cmd(["sudo", "nmcli", "connection", "delete", saved_name], timeout=10)
            raise error
    except HTTPException:
        raise
    except subprocess.TimeoutExpired:
        raise HTTPException(status_code=408, detail="Connection timeout. Try again.")
    except FileNotFoundError:
        raise HTTPException(status_code=501, detail="nmcli not available")


@router.get("/password")
async def console_password():
    """Get the console password (for AP and login)."""
    return {"password": get_password()}


# ─────────────────────────────────────────────────────────────────────────────
# Saved WiFi connections (NetworkManager)
# ─────────────────────────────────────────────────────────────────────────────

class SavedConnection(BaseModel):
    name: str       # NetworkManager connection name
    ssid: str       # SSID (may differ from name)
    autoconnect: bool
    active: bool    # currently active


def _run_cmd(cmd: list[str], timeout: int = 10) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)


@router.get("/wifi/saved", response_model=list[SavedConnection])
async def wifi_saved_list():
    """List saved WiFi connections (NetworkManager)."""
    return await _read(_wifi_saved_list_blocking)


def _wifi_saved_list_blocking() -> list[SavedConnection]:
    if _is_sim():
        return []
    try:
        # Get list of all wifi connections
        result = _run_cmd(
            ["nmcli", "-t", "-f", "NAME,TYPE,AUTOCONNECT,ACTIVE", "connection", "show"],
            timeout=10,
        )
        if result.returncode != 0:
            return []
    except Exception:
        return []

    saved: list[SavedConnection] = []
    for line in result.stdout.strip().split("\n"):
        if not line.strip():
            continue
        parts = _nmcli_fields(line)
        if len(parts) < 4:
            continue
        name, ctype, autoconn, active = parts[0], parts[1], parts[2], parts[3]
        if ctype != "802-11-wireless":
            continue
        # Resolve SSID via connection details (may contain non-ASCII)
        ssid = name
        try:
            det = _run_cmd(
                ["nmcli", "-t", "-g", "802-11-wireless.ssid", "connection", "show", name],
                timeout=5,
            )
            if det.returncode == 0 and det.stdout.strip():
                ssid = _nmcli_value(det.stdout)
        except Exception:
            pass
        saved.append(SavedConnection(
            name=name,
            ssid=ssid,
            autoconnect=(autoconn.lower() == "yes"),
            active=(active.lower() == "yes"),
        ))
    return saved


@router.delete("/wifi/saved/{name:path}")
async def wifi_saved_delete(name: str):
    """Delete a saved WiFi connection by NetworkManager connection name."""
    result = await _off_loop(_wifi_saved_delete_blocking, name)
    _bump_network()   # returns only on success (every failure raises)
    return result


def _wifi_saved_delete_blocking(name: str) -> dict:
    if _is_sim():
        raise HTTPException(status_code=501, detail="WiFi control not available in simulation mode")
    try:
        result = _run_cmd(["sudo", "nmcli", "connection", "delete", name], timeout=10)
        if result.returncode != 0:
            err = (result.stderr or result.stdout).strip()
            if "unknown connection" in err.lower() or "not found" in err.lower():
                raise HTTPException(status_code=404, detail=f"Connection '{name}' not found")
            raise HTTPException(status_code=400, detail=err or "Delete failed")
        return {"success": True, "message": f"Removed {name}"}
    except subprocess.TimeoutExpired:
        raise HTTPException(status_code=408, detail="Delete timeout")
    except FileNotFoundError:
        raise HTTPException(status_code=501, detail="nmcli not available")


class WifiActivateRequest(BaseModel):
    name: str  # NetworkManager connection name


@router.post("/wifi/activate")
async def wifi_activate(request: WifiActivateRequest):
    """Activate (bring up) an existing saved WiFi connection.

    Used when the UI clicks a *saved* network: NetworkManager already has
    the credentials (PSK/EAP/identity) stored, so we just `nmcli connection
    up` it instead of re-prompting the user for a password.
    """
    return await _join_wifi(_wifi_activate_blocking, request)


def _wifi_activate_blocking(request: WifiActivateRequest) -> dict:
    if _is_sim():
        raise HTTPException(status_code=501, detail="WiFi control not available in simulation mode")
    try:
        result = _run_cmd(
            ["sudo", "nmcli", *_JOIN, "connection", "up", request.name, "ifname", "wlan0"],
            timeout=40,
        )
        if result.returncode != 0:
            err = (result.stderr or result.stdout).strip()
            low = err.lower()
            if "unknown connection" in low or "not found" in low:
                raise HTTPException(status_code=404, detail=f"Connection '{request.name}' not found")
            # 401: stored secret missing/invalid — the UI falls back to its password prompt.
            raise _wifi_error(result, "Saved credentials invalid; password required")
        return {"success": True, "message": f"Activated {request.name}"}
    except subprocess.TimeoutExpired:
        raise HTTPException(status_code=408, detail="Connection timeout. Try again.")
    except FileNotFoundError:
        raise HTTPException(status_code=501, detail="nmcli not available")


# ─────────────────────────────────────────────────────────────────────────────
# SSE broadcaster — pushes combined network snapshot to all clients.
# Each tab/page (/, /kiosk, laptop) opens one EventSource on /network/stream
# and stays in sync without polling. Mutating endpoints call _bump() to force
# an immediate re-poll instead of waiting for the next interval.
# ─────────────────────────────────────────────────────────────────────────────

import asyncio as _asyncio
import json as _json
from typing import Optional as _Optional
from fastapi import Request as _Request
from fastapi.responses import StreamingResponse as _StreamingResponse


async def _build_snapshot() -> dict:
    """Aggregate everything the network panel renders into one payload.

    The endpoint handlers below do blocking subprocess calls (nmcli,
    iw, socket.connect). Running them directly inside the event loop starves
    every other request — any calibration call concurrent with the
    5 s poll cycle hits its 2 s service timeout. So we drive each handler
    through asyncio.to_thread (and bury sync work in a worker thread).
    """
    def _dump(obj):
        if obj is None:
            return None
        if hasattr(obj, "model_dump"):
            return obj.model_dump()
        if hasattr(obj, "dict"):
            return obj.dict()
        return obj

    # The endpoint coroutines themselves are async but contain blocking IO.
    # Wrap each call in to_thread by running the coroutine in a fresh loop
    # within a worker. Simpler: extract the non-blocking shape using the
    # sync helpers where they exist, otherwise run the coroutine via
    # asyncio.run in a thread (cheap; nothing here is recursive).
    def _run_coro(coro_factory):
        return _asyncio.run(coro_factory())

    snap: dict = {}
    try:
        # the blocking bodies in their own threads, as before (not queued behind a scan)
        snap["info"] = _dump(await _asyncio.to_thread(_network_info_blocking))
    except Exception as e:
        snap["info"] = {"error": str(e)}
    try:
        snap["internet"] = await _asyncio.to_thread(_internet_status_blocking)
    except Exception as e:
        snap["internet"] = {"error": str(e)}
    try:
        snap["ap"] = await _asyncio.to_thread(_ap_info_blocking)
    except Exception as e:
        snap["ap"] = {"error": str(e)}
    try:
        saved = await _asyncio.to_thread(_wifi_saved_list_blocking)
        snap["saved"] = [_dump(s) for s in saved]
    except Exception:
        snap["saved"] = []

    # Bluetooth: adapter status + paired list (fast).  Discovery is excluded
    # because it's an 8-second blocking scan triggered only by user action.
    try:
        from physicar_webserver.routers import bluetooth as _bt
        snap["bt_status"] = _dump(await _asyncio.to_thread(_run_coro, _bt.status))
        bt_devs = await _asyncio.to_thread(_run_coro, _bt.devices)
        snap["bt_devices"] = [_dump(d) for d in bt_devs]
    except Exception:
        snap["bt_status"] = None
        snap["bt_devices"] = []
    return snap


class _NetworkBroadcaster:
    """Single shared poller for the combined network snapshot.

    Many SSE clients can subscribe; only one collection cycle per interval.
    `bump()` forces an immediate re-poll (used after WiFi connect/forget so
    other tabs see the change in <100 ms).
    """
    POLL_INTERVAL = 5.0  # seconds; bump() handles instantaneous updates

    def __init__(self):
        self._last_payload: _Optional[str] = None
        self._subscribers: set = set()
        self._task: _Optional[_asyncio.Task] = None
        self._wake = _asyncio.Event()

    def subscribe(self) -> "_asyncio.Queue":
        q: _asyncio.Queue = _asyncio.Queue(maxsize=4)
        self._subscribers.add(q)
        if self._last_payload is not None:
            try:
                q.put_nowait(self._last_payload)
            except _asyncio.QueueFull:
                pass
        self._ensure_running()
        return q

    def unsubscribe(self, q):
        self._subscribers.discard(q)

    def bump(self):
        self._last_payload = None   # from before the change: not for a page that comes now
        self._wake.set()

    def _ensure_running(self):
        if self._task is None or self._task.done():
            self._task = _asyncio.create_task(self._run())

    def _emit(self, payload: str):
        for q in list(self._subscribers):
            try:
                q.put_nowait(payload)
            except _asyncio.QueueFull:
                pass

    async def _run(self):
        try:
            while self._subscribers:
                try:
                    snap = await _build_snapshot()
                    if self._wake.is_set():
                        # changed while it was collected: this may still be the old state
                        self._wake.clear()
                        continue
                    payload = _json.dumps(snap, default=str, sort_keys=True)
                    if payload != self._last_payload:
                        self._last_payload = payload
                        self._emit(payload)
                except Exception as e:
                    self._emit(_json.dumps({"error": str(e)}))
                try:
                    await _asyncio.wait_for(self._wake.wait(), timeout=self.POLL_INTERVAL)
                except _asyncio.TimeoutError:
                    pass
                self._wake.clear()
            self._last_payload = None   # nobody looks any more: whoever comes next gets the state of then
        except _asyncio.CancelledError:
            pass


_net_broadcaster: _Optional[_NetworkBroadcaster] = None


def _get_net_broadcaster() -> _NetworkBroadcaster:
    global _net_broadcaster
    if _net_broadcaster is None:
        _net_broadcaster = _NetworkBroadcaster()
    return _net_broadcaster


def _bump_network():
    try:
        _get_net_broadcaster().bump()
    except Exception:
        pass


@router.get("/stream")
async def network_stream(request: _Request):
    """SSE stream of the combined network snapshot.

    Emits whenever the snapshot changes (poll every 5s + bump on POST/DELETE).
    Each event payload is JSON: {info, internet, ap, saved}.
    """
    bcaster = _get_net_broadcaster()

    async def gen():
        q = bcaster.subscribe()
        try:
            while True:
                if await request.is_disconnected():
                    break
                try:
                    payload = await _asyncio.wait_for(q.get(), timeout=15.0)
                    yield f"data: {payload}\n\n"
                except _asyncio.TimeoutError:
                    # heartbeat to keep proxies from closing the connection
                    yield ": ping\n\n"
        except _asyncio.CancelledError:
            pass
        finally:
            bcaster.unsubscribe(q)

    return _StreamingResponse(
        gen(),
        media_type="text/event-stream",
        headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"},
    )

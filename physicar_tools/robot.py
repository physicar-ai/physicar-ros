"""Robot API tools (bundled with the extension, read-only).

A 1:1 mirror of the physicar-ros Web API at http://localhost — the same
URLs the notebooks use: every tool is named after its endpoint and keeps
the endpoint's exact contract (angles in RADIANS, speeds in m/s), so using
these tools is an indirect tour of the same Web API the notebooks teach.
Written in the same format as the user's custom tools, so this file
doubles as a reference:

  - every top-level function is a tool, named after the function; the
    extension prepends this script's namespace, so `def camera` is exposed
    to the AI as `robot_camera`
  - names starting with "_" are helpers, never exposed
  - the docstring is the tool description the AI reads
  - parameters are documented with Annotated[type, Field(description=...)]
  - return a LIST of contents — any mix of
      {"type": "text", "text": ...}
      {"type": "image", "mime": ..., "base64": ...}

Admin-ish endpoints are intentionally left out — a chat has no business
calling them. robot_drive has no endpoint of its own: it drives whole ways
(pcdrive.py) over /speed, /steering, /states, /lidar and /camera. Stopping the
car is robot_speed(value=0).
"""
import base64
import http.client
import json
import math
import os
import re
import select
import subprocess
import sys
import threading
import time

from typing import Annotated

import requests
from pydantic import Field


def states(
    include: Annotated[str, Field(description="Comma-separated top-level keys to keep, e.g. 'odom,battery,imu'. Omit for the full snapshot.")] = None,
):
    """GET /states — full robot state snapshot as JSON: command speed/steering,
    odometry, battery, IMU, lidar, joints, camera pan/tilt. The full response
    is large (it includes the whole lidar scan) — pass include to keep only
    the keys you need. cmd is the last command sent through the Web API; a ROS
    program, Nav2 or the gamepad does not show there. The answer also names the
    user's programs that run now: one of them may drive or hold the car.
    """
    r = requests.get("http://localhost/states", timeout=10)
    r.raise_for_status()
    text = r.text or "ok"
    note = "The user's programs that run now: {}.".format(_programs() or "none")
    if include:
        # asked for whole, so that a key it does not have can be named
        keys = [k.strip() for k in include.split(",") if k.strip()]
        have = r.json()
        text = json.dumps({k: v for k, v in have.items() if k in keys}, ensure_ascii=False)
        unknown = [k for k in keys if k not in have]
        if unknown:
            note = "Not in the snapshot: {}. It has: {}. ".format(", ".join(unknown), ", ".join(have)) + note
    tool_call_output_contents = [
        {"type": "text", "text": text},
        {"type": "text", "text": note},
    ]
    return tool_call_output_contents


def _programs():
    """The programs that the user or the agent started and that can drive the car, as text ("" = none)."""
    try:
        lines = subprocess.run(["ps", "-eo", "pid=,args="], capture_output=True, text=True, timeout=5).stdout.splitlines()
    except (OSError, subprocess.SubprocessError):
        return ""
    found = []
    for line in lines:
        pid, _, args = line.strip().partition(" ")
        args = re.sub(r"^\S*python[\d.]* \S*/ros2 ", "ros2 ", args)
        if "ipykernel" in args:
            name = "a notebook (it drives only while a cell runs)"
        elif re.match(r"ros2 (launch (?!physicar_bringup )|run |topic pub )"           # SLAM and Nav2 too, not the robot's own start
                      r"|\S*python[\d.]* (-(?!c )\S+ )*([^/-]|/\S*/physicar_ws/)"  # a script of the user, not of the robot (/opt/…)
                      r"|(\S*sh )?/\S*/physicar_ws/", args):                          # a shell script or a program built there
            name = "{} (pid {})".format(args[:90], pid)
        else:
            continue
        if name not in found:
            found.append(name)
    return "; ".join(found[:6])


def odom():
    """GET /odom — odometry as JSON (pose + twist), counted from its last reset:
    robot_odom_reset, or in the simulator Reset Positions and moving the car in
    the 3D view, which reset it by themselves. So it does not say where in the
    room the robot is: "where are you" is answered with
    robot_camera(around=true) and robot_lidar.
    """
    r = requests.get("http://localhost/odom", timeout=10)
    r.raise_for_status()
    tool_call_output_contents = [
        {"type": "text", "text": r.text or "ok"},
    ]
    return tool_call_output_contents


def odom_reset():
    """POST /odom/reset — zero the odometry now (→ (0, 0, 0) in `odom`). Call it
    after the real robot was lifted and set down somewhere else (odometry does
    not notice that by itself) or to make the current spot the new origin. The
    simulator does it by itself after Reset Positions and after the car is moved
    in the 3D view. The next /odom reflects it within ~0.1 s.
    """
    ways = _ways()
    if ways:
        ways.forget()
    r = requests.post("http://localhost/odom/reset", timeout=15)
    r.raise_for_status()
    tool_call_output_contents = [
        {"type": "text", "text": r.text or "ok"},
    ]
    return tool_call_output_contents


# The robot software checkout is named after the kit's generation key — /opt/physicar/src/<key>-ros
# (physicar-ros for the key physicar); its VERSION file is the software version.
# Same rule as the extension's rosSrcDir(): the key from PHYSICAR_GENERATION (the cloud simulator
# sets it), else derived from /info's generation number; without that checkout, any *-ros there.
_SRC_DIR = "/opt/physicar/src"


def _generation_key(generation):
    key = os.environ.get("PHYSICAR_GENERATION", "").strip()
    if key:
        return key
    try:
        n = int(generation)
    except (TypeError, ValueError):
        n = 1
    return "physicar" if n <= 1 else "physicar{}".format(n)


def _software_version(key):
    """(checkout name, version): <key>-ros first, then any other *-ros dir; 'unknown' without a VERSION file."""
    names = [key + "-ros"]
    try:
        names += sorted(n for n in os.listdir(_SRC_DIR) if n.endswith("-ros") and n != names[0])
    except OSError:
        pass
    for name in names:
        try:
            with open(os.path.join(_SRC_DIR, name, "VERSION"), encoding="utf-8") as f:
                version = f.read().strip()
        except OSError:
            continue
        if version:
            return name, version
    return names[0], "unknown"


def _kv(d):
    return ", ".join("{}={}".format(k, v) for k, v in (d or {}).items()) or "-"


def info():
    """GET /info — what this machine is, as short text: mode (sim | real), the kit
    generation (number + key, e.g. 1 / physicar), the robot software version (the
    VERSION file of /opt/physicar/src/<key>-ros), the hardware, software and
    physical summary, the serial, and on the real robot its Wi-Fi and LAN MAC
    address. Answer "what generation / version / mode is this?" from it — the
    System tab shows the same values. Not /info's own `version`/`api_version`
    fields: those are static API labels.
    """
    r = requests.get("http://localhost/info", timeout=10)
    r.raise_for_status()
    d = r.json()
    generation = d.get("generation", 1)
    key = _generation_key(generation)
    repo, version = _software_version(key)
    lines = [
        "mode: {}".format(d.get("mode", "unknown")),
        "generation: {} (key {})".format(generation, key),
        "robot software: {} {}".format(repo, version),
        "hardware parts: " + (", ".join(sorted((d.get("hardware") or {}).keys())) or "-") + " (describe them by function and spec, never by brand or model)",
        "software: " + _kv(d.get("software")),
        "physical: " + _kv(d.get("physical")),
        "serial: " + (d.get("serial") or "-"),
    ]
    r = requests.get("http://localhost/kiosk/sn", timeout=10)
    if r.status_code == 200:   # the simulator has none
        d = r.json()
        lines += ["wifi mac: " + (d["wifi_mac"] or "-"), "lan mac: " + (d["lan_mac"] or "-")]
    tool_call_output_contents = [
        {"type": "text", "text": "\n".join(lines)},
    ]
    return tool_call_output_contents


def battery():
    """GET /battery — battery state as JSON."""
    r = requests.get("http://localhost/battery", timeout=10)
    r.raise_for_status()
    tool_call_output_contents = [
        {"type": "text", "text": r.text or "ok"},
    ]
    return tool_call_output_contents


def imu():
    """GET /imu — IMU reading as JSON (6-axis accelerometer + gyroscope)."""
    r = requests.get("http://localhost/imu", timeout=10)
    r.raise_for_status()
    tool_call_output_contents = [
        {"type": "text", "text": r.text or "ok"},
    ]
    return tool_call_output_contents


def lidar(
    step: Annotated[float, Field(description="Angular step in degrees, 0.5~30: 0.5 gives about 720 values, 1 gives 360, the default 5 gives 72.")] = 5.0,
):
    """GET /lidar — 360° LiDAR distance scan. Returns angle→distance(m).
    0°=front, +90°=left, -90°=right, 180°=rear. Range 0.15m~16m; null = no
    distance in that direction, on the real robot and in the simulator: nothing
    came back, or something is nearer than 0.15 m. Leave it out, and never take
    it for free space.
    Sectors: front -45..45, left 45..135, right -135..-45, rear beyond ±135
    (130 is rear-left). Straight ahead = the "0" key.
    The scan counts from the puck on the roof. A sentence after it counts from
    the car's body: how far the way straight ahead and straight behind is free,
    as wide as the car, and the nearest thing ahead, left and right.
    Seen 18 cm above the floor: lower things are not in it, only the camera
    sees them.
    """
    r = requests.get("http://localhost/lidar", params={"step": step}, timeout=10)
    r.raise_for_status()
    tool_call_output_contents = [
        {"type": "text", "text": r.text or "ok"},
    ]
    blind, rays = _rays()
    if blind:
        tool_call_output_contents.append({"type": "text", "text": "Now {}: look with robot_camera.".format(blind)})
    elif rays:
        things = _things()
        if things:
            tool_call_output_contents.append({"type": "text", "text": "What stands free around the car (a box, a post, a person, never a wall), in degrees from straight ahead, from left to right: " + _named(things)})
        tool_call_output_contents.append({"type": "text", "text": "From the car's body: " + _around(rays)})
    return tool_call_output_contents


def _rays():
    """The LiDAR's readings now, one for every degree, as {angle: metres} without the empty directions; before them what
    is wrong with the LiDAR, as text ("" = nothing)."""
    try:
        r = requests.get("http://localhost/lidar", params={"step": 1}, timeout=5)
        if r.status_code == 503:   # a real robot, whose LiDAR has been silent for 1 s
            return "the LiDAR sends nothing", {}
        rays = {float(a): v for a, v in r.json()["ranges"].items() if v is not None}
    except Exception:
        return "", {}
    return ("the LiDAR sees next to nothing around the car" if len(rays) < 20 else ""), rays


# The body around the puck, in metres: front bumper, rear bumper, each side.
_FRONT, _REAR, _SIDE = 0.17, 0.11, 0.10
_HALF = 46   # degrees from the middle of the camera's picture to its edge, on the real robot and in the simulator


def _side(a):
    """A direction as robot_drive's toward takes it. In words: a sign is read the wrong way round (gpt-luna sent "toward -18" to the red can at the left, 8 of 8 went to another thing)."""
    return "straight ahead" if abs(a) < 0.5 else "{} {:.0f}".format("left" if a > 0 else "right", abs(a))


def _things(lo=-180.0, hi=180.0):
    """What stands free between two directions (on both sides of it the scan goes on farther away), from left to right: [(metres from the body, direction, width)]."""
    try:
        got = requests.get("http://localhost/lidar", params={"step": 0.5}, timeout=5).json()["ranges"]
    except Exception:
        return []
    rays = sorted(((float(a), v) for a, v in got.items() if v is not None), reverse=True)   # from left to right
    if len(rays) < 20:
        return []

    def apart(p, q):   # q comes after p: another surface, or too many directions without a reading between them
        return (p[0] - q[0]) % 360 > 2.6 or abs(p[1] - q[1]) > 0.08 + 0.05 * min(p[1], q[1])
    first = next((i for i in range(len(rays)) if apart(rays[i - 1], rays[i])), 0)   # not in the middle of a thing
    parts = []
    for p in rays[first:] + rays[:first]:
        if parts and not apart(parts[-1][-1], p):
            parts[-1].append(p)
        else:
            parts.append([p])
    found = []
    for i, part in enumerate(parts):
        (a, r), (b, q) = part[0], part[-1]
        before, after = parts[i - 1][-1], parts[(i + 1) % len(parts)][0]
        wide = (a - b) % 360 + 0.5
        width = math.sqrt(max(0.0, r * r + q * q - 2 * r * q * math.cos(math.radians(wide))))
        farther = all((near[0] - far[0]) * way % 360 > 2.6 or far[1] > near[1] for near, far, way in ((part[0], before, -1), (part[-1], after, 1)))
        middle = 180 - (180 - (a - wide / 2 + 0.25)) % 360   # -180 < middle <= 180
        if len(part) > 1 and width < 1.0 and wide < 120 and farther and lo <= middle <= hi:
            near = min(math.hypot(max(x - _FRONT, -_REAR - x, 0), max(abs(y) - _SIDE, 0)) for x, y in ((d * math.cos(math.radians(c)), d * math.sin(math.radians(c))) for c, d in part))
            found.append((near, middle, width))
    return sorted(sorted(found)[:6], key=lambda t: -t[1])


def _named(things):
    return "; ".join("{}: {:.2f} m away, {}".format(_side(a), d, "{:.1f} m wide".format(w) if w >= 0.1 else "thin") for d, a, w in things)


def _way(rays, back):
    """Metres from the bumper to the first thing in the way straight ahead (back = True: behind). None: not known."""
    way, bumper = [], _REAR if back else _FRONT
    for a, r in rays.items():
        off = math.radians((a - (180 if back else 0) + 180) % 360 - 180)
        on, beside = r * math.cos(off) - bumper, r * abs(math.sin(off))
        # near the bumper the way is as wide as the car, farther on 5 cm more on each side: the car drifts
        if on > -bumper and beside < _SIDE + (0.01 if on < 0.3 else 0.05):
            way.append((abs(off), max(0.0, on)))
    # nothing came back from 3 degrees to each side of straight ahead: whatever stands beside it, the way is not known
    return min(on for _, on in way) if way and min(way)[0] < 0.06 else None


def _free(rays):
    return ", ".join("no reading {} (not known, look)".format(name) if way is None else "{:.2f} m {}".format(way, name)
                     for name, way in (("ahead", _way(rays, False)), ("behind", _way(rays, True))))


def _around(rays):
    """The scan in words: the free way ahead and behind, the nearest thing ahead and on each side, and the nearest of all when it is none of these."""
    near = []
    for a, r in rays.items():
        x, y = r * math.cos(math.radians(a)), r * math.sin(math.radians(a))
        near.append((math.hypot(max(x - _FRONT, -_REAR - x, 0), max(abs(y) - _SIDE, 0)), a))
    near.sort()
    text, told = "free: {}; nearest thing (a wall, a box, never the edge of a road)".format(_free(rays)), [_way(rays, False), _way(rays, True)]
    far = {a: d for d, a in near}
    for name, lo, hi in (("ahead", -30, 30), ("on the left", 45, 135), ("on the right", -135, -45)):
        seen = [n for n in near if lo <= n[1] <= hi]
        # ahead: a reading with a nearer one 5 degrees beside it is the flank of a fence that runs beside the car, not a thing ahead
        d, a = next((n for n in seen if name != "ahead" or all(far.get(n[1] + s, 9.9) > n[0] - 0.03 for s in (-5, 5))), seen[0] if seen else (None, 0))
        text += " {} no reading,".format(name) if d is None else " {} {:.2f} m (at {}),".format(name, d, _side(a))
        told.append(d)
    d, a = near[0]
    if all(m is None or d < m - 0.05 for m in told):
        text += " of all {:.2f} m ({} on the {}, at {}),".format(d, "ahead" if abs(a) < 45 else "behind", "left" if a > 0 else "right", _side(a))
    return text[:-1]


def camera(
    width: Annotated[int, Field(description="Resize width in pixels, 16..1920 (native 480; out of range → HTTP 422).")] = None,
    height: Annotated[int, Field(description="Resize height in pixels, 16..1080 (native 360; out of range → HTTP 422).")] = None,
    around: Annotated[bool, Field(description="true = look round: the head turns left, ahead and right (about 150 degrees), the three looks come side by side in one picture, and the head turns back.")] = False,
):
    """GET /camera — capture a JPEG from the front camera so you can SEE it. Aim
    first with robot_camera_pan/robot_camera_tilt if needed. With around=true
    it answers "where are you" and "what is around you" in one call, while the
    car stands. Look before you answer.
    """
    def picture():
        r = requests.get("http://localhost/camera", params={"width": width, "height": height}, timeout=10)
        r.raise_for_status()
        return r.content

    text = None
    if around not in (True, 1, "true", "True", "1"):
        jpeg = picture()
    elif abs(requests.get("http://localhost/speed", timeout=10).json()) > 0.05:
        jpeg = picture()   # a program that follows the line by the camera must not lose it
        text = "The car is driving, so the head was not turned: this is only the look ahead. For a look round stop it first."
    else:
        jpeg = _look_round(picture, _things(-30 - _HALF, 30 + _HALF))
        text = ("One picture, three looks side by side: the head turned 30 degrees LEFT, straight AHEAD and 30 degrees "
                "RIGHT. Neighbours overlap: the same thing can be in two of them, with the same direction above it.")
    if not text:
        text = _view(0)
    elif around in (True, 1, "true", "True", "1") and "three looks" in text:
        text += " " + _view(30)
    if (width or 0) > 480 or (height or 0) > 360:
        text = (text + " " if text else "") + "The camera itself sends 480 x 360: this picture is only stretched and shows no more."
    tool_call_output_contents = [
        {"type": "image", "mime": "image/jpeg", "base64": base64.b64encode(jpeg).decode()},
    ]
    if text:
        tool_call_output_contents.insert(0, {"type": "text", "text": text})
    return tool_call_output_contents


def _view(turned):
    """How far to each side a picture shows and what stands free in it, so that a thing seen in it has a direction. turned: how far the head turned to each side for it."""
    try:
        pan = 0 if turned else round(math.degrees(requests.get("http://localhost/camera/pan", timeout=5).json()))
    except Exception:
        return ""
    left, right = pan + turned + _HALF, pan - turned - _HALF
    text = "This picture reaches from {} (its left edge) to {} (its right edge), in degrees from straight ahead.".format(_side(left), _side(right))
    things = _things(right, left)
    return text + (" What stands free in it by the LiDAR, from left to right: {}. Things lower than 18 cm are not among them.".format(_named(things)) if things else "")


def _look_round(picture, things):
    """Three looks in one JPEG (a tool result in a voice session can carry only one), above each thing its direction; the head ends where it was."""
    import cv2
    import numpy as np
    pan = "http://localhost/camera/pan"
    before = requests.get(pan, timeout=10).json()
    looks = []
    try:
        for name, value in (("LEFT", 0.5236), ("AHEAD", 0.0), ("RIGHT", -0.5236)):
            requests.post(pan, json={"value": value}, timeout=10).raise_for_status()
            time.sleep(0.5)   # the head turns, then the picture has to come through
            look = cv2.imdecode(np.frombuffer(picture(), np.uint8), cv2.IMREAD_COLOR)
            half, look = look.shape[1] / 2, cv2.copyMakeBorder(look, 50 if things else 26, 0, 3, 3, cv2.BORDER_CONSTANT, value=(255, 255, 255))
            cv2.putText(look, name, (8, 20), cv2.FONT_HERSHEY_SIMPLEX, 0.7, (0, 0, 0), 2, cv2.LINE_AA)
            for _, a, _ in things:
                off = math.radians(a) - value
                if abs(off) < math.radians(_HALF - 2):
                    x, word = int(3 + half - half * math.tan(off) / math.tan(math.radians(_HALF))), _side(a)
                    wide = cv2.getTextSize(word, cv2.FONT_HERSHEY_SIMPLEX, 0.5, 1)[0][0]
                    cv2.putText(look, word, (min(max(4, x - wide // 2), look.shape[1] - wide - 4), 38), cv2.FONT_HERSHEY_SIMPLEX, 0.5, (0, 0, 200), 1, cv2.LINE_AA)
                    cv2.line(look, (x, 42), (x, 50), (0, 0, 200), 2)
            looks.append(look)
    finally:
        requests.post(pan, json={"value": before}, timeout=10)
        time.sleep(0.3)   # back before the next call takes a picture or drives
    return cv2.imencode(".jpg", cv2.hconcat(looks), [cv2.IMWRITE_JPEG_QUALITY, 85])[1].tobytes()


class _Drive:
    """A timed drive of robot_speed: what it was told, and what the car really did, added up from /odom ten times a
    second (measured by the LiDAR and the gyro, not worked out from the command)."""

    def __init__(self, value=0.0, seconds=0.0):
        self.value, self.told = value, value * seconds   # m/s and metres in all (+ = forward)
        self.end = time.monotonic() + seconds            # when it stops by itself
        self.way = self.turn = self.speed = 0.0          # metres (+ = forward), degrees (+ = left), m/s right now
        self.last = None                                 # the last reading: time, x, y, heading
        self.moved = 0.0                                 # when the car was last seen moving
        self._web = http.client.HTTPConnection("localhost", 80, timeout=1)
        self._lock = threading.Lock()                    # two calls can read for one drive: a new speed takes it over
        self.read()

    def read(self):
        with self._lock:
            try:
                self._web.request("GET", "/odom")
                o = json.loads(self._web.getresponse().read())
                x, y, yaw, speed = o["position"]["x"], o["position"]["y"], o["orientation"]["yaw"], o["velocity"]["linear"]
            except Exception:
                self._web.close()   # the next reading connects again
                return
            now = time.monotonic()
            if self.last:
                before, x0, y0, yaw0 = self.last
                turn = (yaw - yaw0 + 180) % 360 - 180
                fast = max(abs(speed), abs(self.speed)) + 0.1
                # more than a car can do between two readings: the odometry was set to 0, or the car was moved by hand
                if math.dist((x, y), (x0, y0)) < 0.03 + 2 * fast * (now - before) and abs(turn) < 300 * (now - before):
                    a = math.radians(yaw0 + turn / 2)
                    self.way += (x - x0) * math.cos(a) + (y - y0) * math.sin(a)   # along the car: rolling back counts back
                    self.turn += turn
            self.last, self.speed = (now, x, y, yaw), speed
            if abs(speed) >= 0.04:   # standing it reads up to 0.02: the LiDAR's noise
                self.moved = now

    def stands(self):
        """Wait until the car has stood for 0.4 s (after the 0 it rolls on for up to 0.3 s), at most 2 s."""
        start = time.monotonic()
        while self.last and time.monotonic() < start + 2:
            time.sleep(0.1)
            self.read()
            if self.last[0] - max(start, self.moved) >= 0.4:
                return True
        return False

    def report(self, cut=None):
        """What the model reads: does the car stand, how far did it go, and what else may drive or hold it.
        cut = the drive did not end by itself: a sentence about that, or ""."""
        stands = self.stands()
        if not self.last:
            return "Whether the car moved is not known: /odom does not answer."
        turned = " By the gyro it turned {:+.0f} deg (+ = left).".format(self.turn) if time.monotonic() - self.last[0] < 0.5 else ""
        blind, rays = _rays()   # asked every time: without the LiDAR /odom says 0 m/s after 2 s, as for a car that stands
        if blind:
            return ("How far the car went and whether it stands is not known: {}, and the odometry needs that.{} Look with "
                    "robot_camera.".format(blind, turned))
        way = self.way if self.told >= 0 else -self.way
        short = cut is None and way < abs(self.told) / 2 - 0.05
        text = "The car stands now." if stands else "The car STILL MOVES ({:.2f} m/s).".format(abs(self.speed))
        if short and abs(way) < 0.03 and stands:
            text = "The car did NOT move (odometry); it was told to go {:.2f} m.".format(abs(self.told))
        elif self.told:
            text += " This drive: {:.2f} m{}, turned {:+.0f} deg (+ = left).".format(
                abs(self.way), " backward" if self.way < -0.005 else "", self.turn)
            if short:
                text += " That is much less than the {:.2f} m it was told.".format(abs(self.told))
        if cut:
            text += " " + cut
        if short or cut or not stands:
            programs = _programs()
            if programs:
                text += " The user's programs that run now and may drive or hold it: {}.".format(programs)
            elif short:
                text += " No program of the user holds it: something may be in its way, or its wheels do not touch the floor{}.".format(
                    ", or the speed is too low (the real car starts at about 0.3 m/s)" if abs(self.value) <= 0.35 else "")
            elif not stands and not cut:
                text += " No program of the user runs: the app or the gamepad may drive it."
        if rays:
            text += " Free now: {}.".format(_free(rays))
        return text


# The newest speed command of this tool and the timed drive it started (None = it started none, or that drive is over).
# A newer command, from here or from outside (Stop, the app, a script), replaces the drive: the server then answers its
# call with "superseded".
_newest = {"call": 0, "drive": None}
_newest_lock = threading.Lock()


def _take_over(drive=None):
    with _newest_lock:
        _newest["call"] += 1
        _newest["drive"] = drive
        return _newest["call"]


def _follow(conn, drive, call):
    """Read the odometry until the server answers, which it does when the drive ends ("stopped") or when a newer
    command replaced it ("superseded"). Returns its answer as it is, and that word."""
    try:
        until = drive.end + 1
        while time.monotonic() < until and not select.select([conn.sock], [], [], 0.1)[0]:
            drive.read()
        resp = conn.getresponse()
        status, text = resp.status, resp.read().decode("utf-8", "replace")
    except (OSError, http.client.HTTPException):
        status, text = 0, ""   # the web server went away: said below
    finally:
        conn.close()
        with _newest_lock:
            if _newest["call"] == call:   # nothing newer from this tool: no drive runs any more
                _newest["drive"] = None
    try:
        d = json.loads(text)
    except ValueError:
        d = None
    if not isinstance(d, dict):   # nothing, or a page of the proxy
        raise RuntimeError("the robot's Web API did not answer (the robot software may be restarting) - try again in a little while")
    if status >= 400:
        raise RuntimeError("POST /speed answered {}: {}".format(status, text[:500]))
    if not d.get("success"):
        raise RuntimeError("the robot did not take the speed command: " + text[:500])
    return text, d.get("message")


def _follow_and_wake(conn, drive, call, wid):
    """Daemon thread of a wait=false drive. The wake fires when the drive ended by itself or something else took the car
    over, not after a Stop or a newer command of this tool."""
    report = None
    try:
        how = _follow(conn, drive, call)[1]
        if wid and how == "stopped":
            report = drive.report()
        elif wid:
            time.sleep(0.5)   # a Stop is one 0, a program sends its speed again and again
            if requests.get("http://localhost/states?include=cmd", timeout=5).json()["cmd"]["speed"] and _newest["call"] == call:
                programs = _programs()
                report = "Another speed command (the app, a program, a custom tool) took the car over after {:.2f} m and drives it now.{}".format(
                    abs(drive.way), " The user's programs that run now: {}.".format(programs) if programs else "")
    except Exception:
        pass
    if wid:
        import pcwake
        if report:
            pcwake.redeem(wid, report)
        else:
            pcwake.cancel(wid)


def _timed_drive(value, duration, wait, notify):
    """robot_speed with a duration, or without one a new speed for the timed drive that runs. POST /speed {value,
    duration} goes out on its own connection: the server keeps the drive alive and stops it at the end even when nobody
    waits for the answer (physicar_webserver routers/hw.py)."""
    drive = None
    if duration is None:   # the way that is left stays, not the time: "faster" must not drive farther than was free
        old, left = _newest["drive"], 0.0
        if old:
            left = abs(old.value) * (old.end - time.monotonic())
            if value * old.value > 0:
                drive = old   # still the same drive: way, turn and what it was told in all go on
            else:
                left = min(left, abs(old.way))   # the other way round: back at most as far as it came
        if left < 0.05:
            raise RuntimeError("no timed drive runs that could be changed - give a duration: metres free ahead / speed")
        duration = min(600.0, left / abs(value))
    dur = float(duration)
    if not 0 < dur <= 600:
        raise ValueError("duration must be more than 0 and at most 600 seconds")
    wid = None
    if notify and not wait:
        import pcwake
        wid = pcwake.reserve("The drive at {:g} m/s you started with wait=false has ended.".format(value))
    drive = drive or _Drive(value, dur)   # reads where the car starts, before the command
    conn = http.client.HTTPConnection("localhost", 80, timeout=15)
    try:
        conn.request("POST", "/speed", body=json.dumps({"value": value, "duration": dur}),
                     headers={"Content-Type": "application/json"})
        drive.value, drive.end = value, time.monotonic() + dur
        call = _take_over(drive)
        # A held drive is answered only when it ends; an answer right away is a refusal
        # (bridge not ready, a bad value) or a drive shorter than this wait.
        if not wait and not select.select([conn.sock], [], [], 0.1)[0]:
            threading.Thread(target=_follow_and_wake, args=(conn, drive, call, wid), daemon=True).start()
            return [{"type": "text", "text": json.dumps({
                "driving_mps": value, "seconds": round(dur, 1), "wake_id": wid,
                "note": "the robot keeps driving; robot_speed(value=0) stops it; robot_speed(value=..., wait=false) changes its speed"})}]
        text, how = _follow(conn, drive, call)
    except BaseException:
        conn.close()
        if wid:
            pcwake.cancel(wid)
        raise
    if wid:
        pcwake.cancel(wid)   # over already: the answer below says it
    cut = None if how == "stopped" else "A newer speed command (Stop, the app, a program or your own next call) ended it early."
    return [{"type": "text", "text": text}, {"type": "text", "text": drive.report(cut)}]


def _ways():
    """pcdrive, once robot_drive has loaded it whole: a Stop must not wait for that."""
    loaded = sys.modules.get("pcdrive")
    return loaded if hasattr(loaded, "faster") else None


def drive(
    steps: Annotated[str, Field(description="""The steps in order, with commas between them, e.g. "back 0.4, past, go".
forward 1, back 0.5: metres.
left 90, right 45: turns the car by so many degrees on a circle 1 m across, back and forth where there is little room.
uturn: faces the other way, over the side with more room.
until 0.3: straight on, stops 0.3 m before whatever stands ahead, a wall too.
toward left 24, toward right 10: turns to what stands 24 degrees to the left (10 to the right) of straight ahead now, e.g. "toward left 24, until 0.3".
past: goes round the thing ahead and stands behind it on its old line; past left, past right: on that side of it.
go: keeps going until something is in the way, along the road or line on the floor if it stands on one, else straight on. It knows no stop line, sign or traffic light.
line 1: one round on that road or line.
wall 1: one round along the wall or fence, the nearer one; wall left 1, wall right 1: the one on that side.
home: back to where this way began; as the first step: to where the last one, or the program you ran last, began.
wait 2: stands for 2 s.""")],
    speed: Annotated[float, Field(description="m/s, 0.3 to 2. Default 0.3: slow, the lowest speed that every car really drives.")] = None,
    **panel
):
    """Drive the car: ONE call for the whole way the user asked for, with all its
    steps. The car drives them one after the other, measures on the way (odometry,
    gyro, LiDAR), puts right in the next step what one step missed, and stops by
    itself before anything the LiDAR sees; that looks 18 cm above the floor: what is
    lower, and an edge (a table, stairs), it does not see. Not one call for each move.
    "turn round": "uturn"
    "up to 30 cm before the box": its direction stands with the picture of
    robot_camera, then "toward left 24, until 0.3"
    "behind the box": "past"
    "it bumped, back off and go on": "back 0.4, past, go"
    "go on", after it has stopped before a thing: "back 0.4, past, go"
    "let's go, keep going": "go"
    "a figure eight": "left 360, right 360"
    "once along the fence": "wall 1"
    "a circle and back to the start": "left 360, home"
    The answer says what the car really did, step by step. A way of more than about
    5 s goes on by itself: the call returns at once, and a message with the result
    wakes you when it has ended. While it drives: stop = robot_speed(value=0),
    faster or slower = robot_speed(value=0.5).
    """
    since = None
    if str(steps or "").strip():   # a robot that does not answer says so at once; a Stop from here on ends the way, also while pcdrive loads (seconds on a busy computer)
        try:
            r = requests.get("http://localhost/states?include=cmd", timeout=5)
            r.raise_for_status()
            since = r.json()["cmd"].get("speed_seq")
        except requests.RequestException:
            return [{"type": "text", "text": "Not driven: the robot's Web API does not answer (the robot software may be busy or restarting)."}]
    import pcdrive
    # panel: what the PhysiCar panel adds and the model does not see: hold = seconds that a voice session may wait for the end; led, ago = the way of a program, for "home"
    hold, led, ago = float(panel.pop("hold", pcdrive.HOLD)), panel.pop("led", None), float(panel.pop("ago", 0.0))
    if panel:
        raise TypeError("unknown argument: {}. The whole way stands in steps".format(", ".join(panel)))
    return [{"type": "text", "text": pcdrive.start(steps, speed, {"free": _free, "way": _way, "programs": _programs, "take_over": _take_over}, hold, since, led=led, ago=ago)}]


def speed(
    value: Annotated[float, Field(description="Speed in m/s (-2..2, +=forward). 0 stops the robot. Omit to read the current speed.")] = None,
    duration: Annotated[float, Field(description="Seconds, up to 600: a drive by time. The server publishes 0 at the end. Omit to change the speed of the drive that runs.")] = None,
    wait: Annotated[bool, Field(description="With duration: true (default) = this call returns when the drive has ended; false = it returns at once and the robot keeps driving.")] = True,
    notify: Annotated[bool, Field(description="With wait=false: wake this chat when the drive ends by itself or something else takes the car over (not after your own next command, Stop or the end of a voice session).")] = False,
):
    """The brake and the raw speed, in m/s. Stop the car, whatever drives it:
    robot_speed(value=0). "Faster", "slower" while a drive runs:
    robot_speed(value=0.5); it still ends at the same place. A drive with value and
    duration is blind, by time, with the steering as it stands, and nothing stops it
    before a wall. The call returns when that drive has ended (wait=false: at once)
    and says how far the car really went. Without a duration it only changes a drive
    that runs: a standing car stays where it is. Without value: the current speed.
    """
    ways = _ways()
    if value is None:
        if duration is not None:
            raise RuntimeError("duration requires value")
        r = requests.get("http://localhost/speed", timeout=10)
        r.raise_for_status()
        return [{"type": "text", "text": r.text or "ok"}]
    value, notify = float(value), notify in (True, 1, "true", "True", "1")
    if not math.isfinite(value):
        raise ValueError("value must be a finite number")
    value = max(-2.0, min(2.0, value))   # the driver cuts it too; the time of a faster drive is worked out from it
    if value and duration is None:
        text = ways.faster(value) if ways else None
        if text is None and _newest["drive"]:
            return _timed_drive(value, None, False, notify)
        if text is None:
            programs = _programs()
            text = "No drive is running, so there is no speed to change: {}. A drive by time needs a duration.".format(
                "the user's programs that run now may drive the car ({})".format(programs) if programs else "the car still stands")
        return [{"type": "text", "text": text}]
    way = ways.cut("taken" if value else "cut") if ways else None   # before the command, so that nothing of robot_drive follows it
    if value:
        if way:
            way.over.wait(2)
        return _timed_drive(value, duration, wait not in (False, 0, "false", "False", "0"), notify)
    drive = _newest["drive"]
    _take_over()
    r = requests.post("http://localhost/speed", json={"value": 0.0}, timeout=15)
    r.raise_for_status()
    if way:
        way.robot.seq += 1   # our own Stop: it does not end the next order
        way.over.wait(3)   # it counts how far the car rolls on
    # said is not done: another program may drive on
    return [{"type": "text", "text": r.text or "ok"}, {"type": "text", "text": way.result() if way else (drive or _Drive()).report(cut="")}]


def steering(
    value: Annotated[float, Field(description="Steering angle in RADIANS (-0.349..0.349 ≈ ±20°, +=left). Omit to read the current angle.")] = None,
):
    """Steering angle in RADIANS (the Web API contract — NOT degrees). Without
    value: GET /steering. With value: POST /steering {value}; the angle
    persists until changed. e.g. 10° left: robot_steering(value=0.175) ·
    center: robot_steering(value=0).
    """
    if value is None:
        r = requests.get("http://localhost/steering", timeout=10)
    else:
        r = requests.post("http://localhost/steering", json={"value": float(value)}, timeout=10)
    r.raise_for_status()
    tool_call_output_contents = [
        {"type": "text", "text": r.text or "ok"},
    ]
    return tool_call_output_contents


def camera_pan(
    value: Annotated[float, Field(description="Camera pan in RADIANS (-0.524..0.524 ≈ ±30°, +=left). Omit to read the current angle.")] = None,
):
    """Camera pan angle in RADIANS (the Web API contract — NOT degrees). Without
    value: GET /camera/pan. With value: POST /camera/pan {value}. Use
    robot_camera() to see the image.
    """
    if value is None:
        r = requests.get("http://localhost/camera/pan", timeout=10)
    else:
        r = requests.post("http://localhost/camera/pan", json={"value": float(value)}, timeout=10)
    r.raise_for_status()
    tool_call_output_contents = [
        {"type": "text", "text": r.text or "ok"},
    ]
    return tool_call_output_contents


def camera_tilt(
    value: Annotated[float, Field(description="Camera tilt in RADIANS (-0.524..0.524 ≈ ±30°, +=up). Omit to read the current angle.")] = None,
):
    """Camera tilt angle in RADIANS (the Web API contract — NOT degrees). Without
    value: GET /camera/tilt. With value: POST /camera/tilt {value}. Use
    robot_camera() to see the image.
    """
    if value is None:
        r = requests.get("http://localhost/camera/tilt", timeout=10)
    else:
        r = requests.post("http://localhost/camera/tilt", json={"value": float(value)}, timeout=10)
    r.raise_for_status()
    tool_call_output_contents = [
        {"type": "text", "text": r.text or "ok"},
    ]
    return tool_call_output_contents


def audio_play(
    url: Annotated[str, Field(description="Audio file URL (http/https).")] = None,
    path: Annotated[str, Field(description="Audio file path on this machine.")] = None,
    data: Annotated[str, Field(description="Base64-encoded audio file.")] = None,
    format: Annotated[str, Field(description="Container hint for data, e.g. 'mp3', 'wav', 'ogg' (default mp3; only used with data).")] = None,
    volume: Annotated[float, Field(description="Volume 0..1.")] = None,
    loop: Annotated[bool, Field(description="Loop playback.")] = False,
    replace: Annotated[bool, Field(description="Replace whatever is currently playing.")] = False,
):
    """POST /audio/play — play one of url / path / data on the robot speaker
    (browser viewer in SIM). Find music preview URLs with utils_music_search.
    Returns the playing item id.
    """
    body = {"url": url, "path": path, "data": data, "format": format,
            "volume": volume, "loop": loop or None, "replace": replace or None}
    body = {k: v for k, v in body.items() if v is not None}   # the API rejects explicit nulls
    r = requests.post("http://localhost/audio/play", json=body, timeout=10)
    r.raise_for_status()
    tool_call_output_contents = [
        {"type": "text", "text": r.text or "ok"},
    ]
    return tool_call_output_contents


def audio_stop(
    id: Annotated[str, Field(description="Playing item id (from robot_audio_play/robot_audio).")] = None,
    all: Annotated[bool, Field(description="Stop everything.")] = False,
):
    """POST /audio/stop — stop playback by id, or everything with all=true.
    """
    body = {"all": True} if all else ({"id": id} if id is not None else {})
    r = requests.post("http://localhost/audio/stop", json=body, timeout=10)
    r.raise_for_status()
    tool_call_output_contents = [
        {"type": "text", "text": r.text or "ok"},
    ]
    return tool_call_output_contents


def audio_volume(
    volume: Annotated[float, Field(description="Volume 0..1.")],
    id: Annotated[str, Field(description="Playing item id (from robot_audio_play/robot_audio); omit for the master volume, which scales every sound and is kept across reboots.")] = None,
):
    """POST /audio/volume — the volume of one playing item, or the master volume without id."""
    body = {"volume": float(volume)}
    if id:
        body["id"] = id
    r = requests.post("http://localhost/audio/volume", json=body, timeout=10)
    r.raise_for_status()
    tool_call_output_contents = [
        {"type": "text", "text": r.text or "ok"},
    ]
    return tool_call_output_contents


def audio():
    """GET /audio — list the currently playing items."""
    r = requests.get("http://localhost/audio", timeout=10)
    r.raise_for_status()
    tool_call_output_contents = [
        {"type": "text", "text": r.text or "ok"},
    ]
    return tool_call_output_contents


_RESTART_PLAN = (
    "POST /api/restart restarts the robot software — the whole ROS stack and the web server "
    "(sim: supervisorctl restart physicar; real robot: systemctl restart physicar.service). "
    "The car stops; every running program loses the robot (student scripts, tutorials, "
    "SLAM/Nav2); the Web API and the robot_* tools are away until the stack is back up "
    "(longer when a pending update rebuilds). Check afterwards with robot_info or "
    "GET http://localhost/health."
)


def restart(
    confirm: Annotated[bool, Field(description="true = restart now. false (default) = do nothing, only describe what the restart would do.")] = False,
):
    """POST /api/restart — restart the robot software (the ROS stack + the web
    server; same on both machines). It ends every running program that talks to
    the robot and takes the Web API away until the stack is back up, so it
    requires confirm=true — without it nothing happens and the plan is returned;
    ask the user first when something is running. This tool server restarts
    with the stack, so the answer may be cut off: that is the restart, not a
    failure. Not for the startup script (supervisorctl/systemctl restart it) and
    not for the simulator itself (physicar.ai).
    """
    if confirm not in (True, 1, "true", "True", "1"):
        tool_call_output_contents = [
            {"type": "text", "text": "Not restarted (confirm is not true). robot_restart(confirm=true) would: " + _RESTART_PLAN},
        ]
        return tool_call_output_contents
    r = requests.post("http://localhost/api/restart", timeout=10)
    r.raise_for_status()
    tool_call_output_contents = [
        {"type": "text", "text": "restart requested: " + (r.text or "ok") + " — " + _RESTART_PLAN},
    ]
    return tool_call_output_contents

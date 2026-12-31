#!/usr/bin/env python3
#
# SPDX-License-Identifier: LicenseRef-PhysiCar-Community-1.0
# Copyright (c) 2026 AI Castle Inc.
# Licensed under the PhysiCar Community License 1.0 (see LICENSE).

"""
A robot whose card was written anew gets its own calibration back.

AI Castle keeps the calibration of the robots it made under their S/N. A robot
that has none saved asks for it as soon as it has internet and saves it like
the Calibration tab does: in force at once, no restart, nothing to press,
nothing shown.

  - calibration.json is the end of the matter, whatever stands in it. Every
    press in the Calibration tab writes it, the way back to 0 too, so nobody's
    own values are ever touched. The file is only ever made here, never changed.
  - Only the S/N is sent, only the numbers of the Calibration tab come back. A
    value the tab would not take, or one that is missing: none is used.
  - No answer (no internet, a clock that is still wrong, a server that is
    away): asked again a minute later. An answer without values: asked again at
    the next start.
  - The car must have stood for a while: wheels and camera move a little.

The simulator has no servos and never asks (main.py).
"""

import asyncio
import json
import math
import os
import threading
import time
import urllib.error
import urllib.request

from physicar_webserver.ros_bridge import get_ros_bridge
from physicar_webserver.routers import kiosk
from physicar_webserver.routers.info import _get_serial
from physicar_webserver.state_manager import get_state_manager

URL = "https://api.physicar.ai/robot-calibration"
AGAIN = 60.0    # seconds until the next question when there was no answer
STOOD = 10      # seconds the car has to have stood

# What the driver keeps in the file, with what the Calibration tab allows. The
# last two are on no screen; most robots have none of their own.
_RANGES = {"speed_gain": (0.5, 1.3), "steering_center": (-15, 15), "pan_center": (-15, 15), "tilt_center": (-15, 15)}
_GAINS = {"pan_gain": (0.8, 1.1), "tilt_gain": (0.8, 1.1)}


def _checked(cal: dict) -> dict:
    """The values as they go into the file. ValueError when one of them is missing or not possible."""
    # The tab once went up to 2.0: such a value comes back as the 1.3 the driver would cut it to
    if type(cal.get("speed_gain")) in (int, float) and 1.3 < cal["speed_gain"] <= 2.0:
        cal = {**cal, "speed_gain": 1.3}
    ranges = {**_RANGES, **{k: r for k, r in _GAINS.items() if k in cal}}
    for key, (low, high) in ranges.items():
        if type(cal.get(key)) not in (int, float) or not low <= cal[key] <= high:
            raise ValueError(key)
    if type(cal.get("reverse_direction")) is not bool:
        raise ValueError("reverse_direction")
    return {"reverse_direction": cal["reverse_direction"], **{k: float(cal[k]) for k in ranges}}


def _ask(serial: str):
    """This robot's values, or None when there are none. Raises when there was no answer."""
    question = urllib.request.Request(URL, json.dumps({"serial": serial}).encode(),
                                      {"Content-Type": "application/json", "User-Agent": "physicar-ros"})
    try:
        with urllib.request.urlopen(question, timeout=10) as answer:
            cal = json.loads(answer.read(4096))["calibration"]
    except urllib.error.HTTPError as e:
        if e.code == 404:   # a server that does not know the question
            return None
        raise
    try:
        return cal and _checked(cal)
    except (ValueError, TypeError, AttributeError):
        return None


def _at_rest():
    """(steering, pan, tilt) in radians while the car stands, else None. From the
    driver itself: it knows of every command, whoever sent it."""
    state = get_state_manager()
    age = state.buffer_age("joints")
    if age is None or age > 1.0:
        return None
    joints = state.get_once("joints")["joints"]
    if joints["rear_left_wheel_joint"]["velocity"]:
        return None
    left, right, pan, tilt = (joints[name]["position"] for name in (
        "front_left_steering_joint", "front_right_steering_joint", "camera_pan_joint", "camera_tilt_joint"))
    # each front wheel has its own angle; the steering angle lies between them
    steering = math.atan(2 / (1 / math.tan(left) + 1 / math.tan(right))) if left and right else 0.0
    return steering, pan, tilt


def _make_file(cal: dict) -> bool:
    """calibration.json, complete on the card before it has its name (a robot is
    switched off by cutting its power). False when there is one by now: a link,
    unlike a rename, never takes the place of a file."""
    file = kiosk._CALIBRATION_FILE
    tmp = file.with_suffix(".tmp")
    with open(tmp, "w") as f:
        json.dump(cal, f, indent=2)
        f.flush()
        os.fsync(f.fileno())
    try:
        os.link(tmp, file)
        return True
    except FileExistsError:
        return False
    finally:
        tmp.unlink()


def _save(cal: dict, loop: asyncio.AbstractEventLoop) -> None:
    stood = 0
    while stood < STOOD:
        time.sleep(1)
        if kiosk._CALIBRATION_FILE.exists():
            return
        stood = stood + 1 if _at_rest() else 0
    if not _make_file(cal):
        return
    bridge = get_ros_bridge()
    while True:
        try:
            asyncio.run(bridge.set_calibration(channel="all"))   # the driver reads its file again
            break
        except Exception:   # no answer: a driver that starts anew has read it by itself
            time.sleep(1)
    # The new middles count from the next command on: say the present angles again.
    rest = _at_rest()
    if rest:
        bridge.publish_steering(rest[0])
        bridge.publish_pan(rest[1])
        bridge.publish_tilt(rest[2])
    loop.call_soon_threadsafe(kiosk._bump_calibration)
    bridge._node.get_logger().info("[Calibration] This robot's own values are back")


def _fill(loop: asyncio.AbstractEventLoop) -> None:
    serial = _get_serial()
    while serial and not kiosk._CALIBRATION_FILE.exists():
        try:
            cal = _ask(serial)
            if cal:
                _save(cal, loop)
            return
        except Exception:   # said nowhere: offline is an ordinary state of a robot
            time.sleep(AGAIN)


def start() -> None:
    """Called when the web server starts. Its own thread, which ends with the matter, and
    a daemon: a stop does not wait for an answer that a bad network holds back."""
    threading.Thread(target=_fill, args=(asyncio.get_running_loop(),), name="calibration", daemon=True).start()

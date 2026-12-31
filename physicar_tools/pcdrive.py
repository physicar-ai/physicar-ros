"""Whole ways for robot_drive: one call brings a list of steps ("back 0.4, past, go"). A thread drives them one after the
other, 20 times a second by what the robot itself measures: the odometry (LiDAR and gyro) for place and heading, the LiDAR
for what is in the way, the camera for a line on the floor. Every step starts from where the one before it was meant to
end, so what one missed the next puts right. Places are those of the rear axle in the frame of the odometry: x, y, heading.
"""
import collections
import http.client
import io
import json
import math
import os
import re
import select
import threading
import time

import numpy as np
import requests

import pcwake

TIGHT = math.tan(math.radians(20)) / 0.18   # 1/m, the tightest curve: full lock, wheelbase 0.18 m, a circle of 0.5 m radius
BEND = 1 / 0.55                             # 1/m, the curves of a planned way: a little wider, so that there is lock left to correct
NOSE, TAIL, SIDE = 0.233, 0.052, 0.105      # from the rear axle to the bumpers and to the sides (m)
PUCK, MIDDLE = 0.063, 0.09                  # the LiDAR and the middle of the car, before the rear axle (m)
LENS, HIGH, FOCUS = 0.197, 0.138, 0.466     # the camera looking down: before the rear axle, above the floor (m); its focal length in picture widths
LOOK = 0.262                                # so far down (rad): 15 degrees, but not to the last digit as the courses have it, so that one sees who has aimed the head last
KEEP, GO_KEEP = 0.10, 0.30                  # metres left before anything in the way; where "go" and "line" stop
SLOW, FAST = 0.3, 2.0                       # m/s, the lowest speed that every car really drives, and the top speed (MAX_SPEED of the driver)
SEEN = 0.09                                 # s, so old is a scan when it arrives
HOLD = 6.5                                  # s, a way that is over by then is answered with its result (half a turn is)
LONG = 600.0                                # s, no way lasts longer
LAST = "\n[If that was all, tell the user what the car did and why it stands: one or two sentences, no question, no offer.]"      # in brackets: for the model, the panel does not show it

wrap = lambda a: math.remainder(a, 2 * math.pi)


# ── the list of steps ──
STEPS = "forward 1, back 0.5, left 90, right 45, uturn, until 0.3, toward left 24, past, past left, past right, go, line 1, wall 1, wall left 1, wall right 1, home, wait 2"
NAMES = (("until", r"until|up ?to|before|approach"), ("uturn", r"u.?turn|turn a?(round|back)|half turn"), ("toward", r"towards?|face|aim"),
         ("wall", r"walls?|fence"), ("line", r"line|road|track|lane"), ("past", r"past|pass|a?round|behind"), ("home", r"home|return|come back|to .*start\w*"),
         ("wait", r"wait|pause|stand|stop"), ("forward", r"forwards?|ahead|straight"), ("back", r"back\w*|reverse"),
         ("right", r"right"), ("left", r"left|circle"), ("go", r"go|keep going|drive|continue"))


def read_steps(steps):
    """What the model wrote as [(name, side, number, its words)]; a list, objects and near words are taken too."""
    if isinstance(steps, str) and steps.strip()[:1] in ("[", "{"):
        try:
            steps = json.loads(steps)
        except ValueError:
            pass
    if isinstance(steps, dict):
        steps = [steps]
    if isinstance(steps, (list, tuple)):
        steps = ", ".join(" ".join("{} {}".format(*q) for q in s.items()) if isinstance(s, dict) else str(s) for s in steps)
    out = []
    for raw in re.split(r"[,;|\n]|->|→|\bthen\b|\band\b", str(steps or "").lower()):
        if not re.search(r"\w", raw):
            continue
        name = next((n for n, words in NAMES if re.search(r"(?<![a-z])(?:{})(?![a-z])".format(words), raw)), None)
        side = next((s for s in ("left", "right") if s in raw), None)
        m = re.findall(r"([-+]?(?:\d+(?:\.\d+)?|\.\d+))\s*(cm|mm|ms)?", raw)
        if len(m) > 1:
            raise ValueError('step {}, "{}", has {} numbers: one step takes one, and a comma stands between two steps'.format(len(out) + 1, raw.strip(), len(m)))
        n = float(m[0][0]) / {"cm": 100, "mm": 1000, "ms": 1000}.get(m[0][1], 1) if m else None
        if name == "uturn" and side and n and abs(n) != 180:
            name = side                                                             # "turn around 90 left"
        elif name == "go" and n is not None:
            name = "forward"
        elif name == "forward" and n is not None and n < 0:
            name, n = "back", -n
        if name is None or name in ("left", "right") and n is not None and abs(n) < 5:
            raise ValueError('step {}, "{}", is not known{}'.format(len(out) + 1, raw.strip(), " (left and right take degrees)" if name else ""))
        if name in ("back", "left", "right", "until"):
            n = abs({"back": 0.4, "until": 0.3}.get(name, 360.0 if "circle" in raw else 90.0) if n is None else n)
        elif name == "toward":
            if n is None and re.search(r"ahead|straight", raw):                     # "straight ahead", as robot_lidar names it
                n = 0.0
            elif n is None:
                raise ValueError('step {}, "{}", takes degrees: "toward left 24"'.format(len(out) + 1, raw.strip()))
            n = abs(n) * (1 if side == "left" else -1) if side else n
        elif name == "wait":
            n = min(60.0, abs(1.0 if n is None else n))
        elif name in ("uturn", "past", "go", "home"):
            n = None
        if name in ("forward", "back", "until") and (n or 0) > (3 if name == "until" else 9.9):
            raise ValueError('step {}, "{}", would be {:g} m. The number is metres (30 cm = 0.3), {} in one step'.format(len(out) + 1, raw.strip(), n, "3 at most" if name == "until" else "less than 10"))
        side = side if name in ("past", "wall", "uturn") else None
        said = (name, "left" if n > 0 else "right" if n else None, "{:g}".format(abs(n))) if name == "toward" else (name, side, None if n is None else "{:g}".format(n))
        out.append((name, side, n, " ".join(w for w in said if w is not None)))
    if not out:
        raise ValueError("no step was given")
    return out


# ── the room around the car ──
def free_way(pts, d, k=0.0, wide=0.02):
    """Metres the body can go, ahead (d = 1) or back (-1), on the curve k (1/m, + left) before it touches one of these points."""
    (end, rear), side, x, y = ((NOSE, TAIL) if d > 0 else (TAIL, NOSE)), SIDE + wide, d * pts[:, 0], pts[:, 1]
    if abs(k) < 0.05:
        way = (x - end)[np.abs(y) < side]
    else:
        radius, y = 1 / abs(k), y * math.copysign(1, k)
        far, at = np.hypot(x, radius - y), np.arctan2(x, radius - y)      # from the middle of the curve
        hit = (far > radius - side) & (far < math.hypot(radius + side, end))
        swing = (far > radius + side) & (far < math.hypot(radius + side, rear))      # going back the nose swings out
        way = np.concatenate([at[hit] - np.arcsin(np.minimum(1, end / far[hit])), at[swing] + np.arccos((radius + side) / far[swing])]) * radius
    way = way[way > -0.03]
    return max(0.0, float(way.min())) if len(way) else 9.9


def places(ranges):
    """A scan as places, metres ahead and left of the rear axle: where something is; and right around the car where something may be: in every gap of 5 degrees and more in which nothing came back
    (dark, glass, too far away; beside a reading under 0.25 m: nearer than 0.15 m). A single empty ray is no gap: a real LiDAR has 4 % of them."""
    a, r = np.array(sorted((float(a), r) for a, r in ranges.items() if r is not None), float).reshape(-1, 2).T
    at = lambda a, r: np.stack([PUCK + r * np.cos(np.radians(a)), r * np.sin(np.radians(a))], 1)
    gaps, wide = [np.empty((0, 2))], np.diff(np.append(a, a[:1] + 360))
    for i in np.flatnonzero(wide > 5.5):
        empty = np.arange(a[i] + 1, a[i] + wide[i])
        gaps += [at(empty, m) for m in ((0.15,) if min(r[i], r[(i + 1) % len(r)]) < 0.25 else (0.15, 0.3, 0.45))]
    return at(a, r), np.concatenate(gaps)


def draw(pose, d, *legs):
    """The path of legs (metres, curve) driven ahead (d = 1) or back (-1) from a pose: every 2 cm x, y, heading, curve."""
    (x, y, th), out = pose[:3], []
    for m, k in legs:
        s = d * np.linspace(0, m, int(m / 0.02) + 2)[1:]
        a = th + k * s
        out.append(np.stack([x + (np.sin(a) - math.sin(th)) / k, y - (np.cos(a) - math.cos(th)) / k, a, a * 0 + k] if abs(k) > 1e-6 else
                            [x + s * math.cos(th), y + s * math.sin(th), a, a * 0], 1))
        x, y, th = out[-1][-1, :3]
    return np.concatenate(out)


def aside(h, bend=BEND, most=60):
    """The legs that bring the car h metres to the left (- right), its heading as before."""
    a, r = abs(h), 1 / bend
    phi = math.acos(max(math.cos(math.radians(most)), 1 - a / (2 * r)))
    s, k = max(0.0, (a - 2 * r * (1 - math.cos(phi))) / math.sin(phi)) if phi > 0.01 else 0.0, math.copysign(bend, h)
    return [(r * phi, k), (s, 0.0), (r * phi, -k)]


def curves(a, b, d):
    """The ways from pose a to pose b of a curve, a straight and a curve, all ahead (d = 1) or all back (-1), as (metres, legs)."""
    r, full = 1 / BEND, 2 * math.pi
    ta, tb = a[2] + (math.pi if d < 0 else 0), b[2] + (math.pi if d < 0 else 0)
    for s in (1, -1):
        for e in (1, -1):
            x, y = b[0] - e * r * math.sin(tb) - a[0] + s * r * math.sin(ta), b[1] + e * r * math.cos(tb) - a[1] - s * r * math.cos(ta)
            far, cross = math.hypot(x, y), 0.0 if s == e else 2 * r
            if far >= cross:
                way = math.atan2(y, x) + (s * math.asin(cross / far) if cross else 0.0)
                first, last = (q % full if q % full < full - 0.02 else 0.0 for q in (s * (way - ta), e * (tb - way)))
                legs = [(r * first, d * s * BEND), (math.sqrt(far ** 2 - cross ** 2), 0.0), (r * last, d * e * BEND)]
                yield sum(m for m, _ in legs), legs


def clearance(path, pts):
    """For every pose of a path the room (m) between the body and the nearest of these points."""
    if not len(pts):
        return np.full(len(path), 9.9)
    dx, dy = pts[None, :, 0] - path[:, None, 0], pts[None, :, 1] - path[:, None, 1]
    c, s = np.cos(path[:, 2:3]), np.sin(path[:, 2:3])
    x, y = dx * c + dy * s, np.abs(dy * c - dx * s)
    return np.hypot(np.maximum(np.maximum(x - NOSE, -TAIL - x), 0), np.maximum(y - SIDE, 0)).min(1)


def apart(a, b):
    """For every point of a the way to the nearest one of b."""
    return np.hypot(a[:, None, 0] - b[None, :, 0], a[:, None, 1] - b[None, :, 1]).min(1)


def thing_at(first, pts):
    """The points that belong to the same thing as this one: 12 cm at most from one to the next, none farther than 0.75 m from it."""
    far, thing = np.hypot(*(pts - first).T), np.empty((0, 2))
    more = pts[far < 0.12]
    while len(more) > len(thing):
        thing = more
        more = pts[(apart(pts, thing) < 0.12) & (far < 0.75)]
    return thing


# ── the robot's Web API ──
class Robot:
    """The newest readings, as two streams, and the commands."""

    def __init__(self, seq=None):
        """seq: how many speed commands the web server has had; one that comes after them and is not of this way ends it."""
        self.http, self.new, self.over = requests.Session(), threading.Event(), False
        now = self._cmd().get("speed_seq", 0)
        self.sent, self.seq = 0, now if seq is None else min(seq, now)      # fewer now than then: the web server was started anew
        self.state = self.scan = self.held = None
        self.count, self.told, self.told_t, self.until = 0, None, 0.0, 0.0      # told: the speed that this way has asked for
        self.asked_t, self.other = 0.0, False                      # when it asked last, for the renewal of a speed too; somebody else has given a command
        self.here, self.same, self.old, self.wheels, self.read_t = None, 0, False, 0, 0.0      # the last place; for how many readings it is the same; for how many the wheels turn or point otherwise than told
        self.steers = collections.deque()                          # the last steering commands: (time, angle)
        self.word = None, 0.0                                      # the driver's last word about the wheels: its own time stamp, and when it came
        self.counted = 0                                           # speed commands that the web server has counted
        self.patience = 0.0                                        # until then a command that nobody takes is sent again
        for path, take in (("/states?stream=true&include=cmd,odom,joints", self._state), ("/lidar?stream=true", self._scan)):
            threading.Thread(target=self._listen, args=(path, take), daemon=True).start()

    def _listen(self, path, take):
        while not self.over:
            try:
                with requests.get("http://localhost" + path, stream=True, timeout=3) as r:
                    r.raise_for_status()
                    for line in r.iter_lines():
                        if self.over:
                            return
                        if line.startswith(b"data: "):
                            take(json.loads(line[6:]))
            except (requests.RequestException, ValueError, KeyError, TypeError):
                time.sleep(0.3)                                    # a sensor that is silent for a while, or a web server that starts anew, comes back here

    def _scan(self, d):
        self.count, self.scan = self.count + 1, (time.monotonic(), *places(d["ranges"]))

    def _state(self, d):
        if "odom" in d:
            self.state = d
            self.new.set()

    def read(self):
        """The next reading (every 50 ms). other = the wheels follow another command than ours; old = the car drives or is told to, and the odometry only repeats itself."""
        if not self.new.wait(0.7):
            self.drive(0.0)                                        # no news: the car stands until there are some
            if not self.new.wait(4.0):
                raise RuntimeError("the robot's Web API sends no odometry")
        self.new.clear()
        d, now = self.state, time.monotonic()
        o, cmd = d["odom"], d.get("cmd") or {}
        here = x, y, yaw, v = o["position"]["x"], o["position"]["y"], math.radians(o["orientation"]["yaw"]), o["velocity"]["linear"]
        self.here, self.same = here, self.same + 1 if here == self.here else 0
        self.old = self.same > 8 and (self.old or bool(self.told) or abs(v) > 0.02)      # until it says something new
        driver = d.get("joints") or {}
        joints, stamp = driver.get("joints") or {}, driver.get("timestamp")
        self.word = self.word if stamp == self.word[0] else (stamp, now)
        wheels, turned = joints.get("rear_left_wheel_joint", {}).get("velocity"), [q["position"] for name, q in joints.items() if "steering" in name]
        if self.told is not None and wheels is not None and now - self.word[1] < 0.2 and not self.same and now - self.told_t > 0.4:      # what the driver tells the motor and the steering: a gamepad or a ROS program shows here; a silent driver's last word only repeats itself
            strange = abs(wheels * 0.0375 - self.told) > 0.03 or bool(self.told and turned) and min(abs(sum(turned) / len(turned) - a) for _, a in self.steers) > 0.03
            self.wheels = max(0, self.wheels + (2 if strange else -1))
        while len(self.steers) > 1 and self.read_t - self.steers[1][0] > 1.0:      # what was sent in the second before the last reading may still be shown
            self.steers.popleft()
        self.read_t = now
        before, self.counted = self.counted, cmd.get("speed_seq", 0)
        if self.counted < before:
            raise RuntimeError("the robot's web server was started anew")      # it counts from 0 again: a Stop could not be told from our own commands
        other = self.counted > self.seq + self.sent                # one that is not ours: Stop, the App, a program; also while the car stands
        other = other or self.wheels > 12 or bool(self.told) and min(abs(cmd.get("steering", 0.0) - a) for _, a in self.steers) > 0.004
        if self.held and select.select([self.held.sock], [], [], 0)[0]:        # answered before its time: a newer command, from whomever
            answer = self.held.getresponse()
            text, self.held, self.until = answer.read().decode(), None, 0.0
            if answer.status >= 400:
                raise RuntimeError("the robot's Web API answers {} (the robot software may be busy or restarting)".format(answer.status))
            other = other or json.loads(text).get("message") != "stopped"
        self.other = other
        return {"t": now, "x": x, "y": y, "yaw": yaw, "v": v, "old": self.old, "scan": self.scan, "count": self.count, "other": other, "head": (cmd.get("pan", 0.0), cmd.get("tilt", 0.0))}

    def _cmd(self):
        r = self.http.get("http://localhost/states?include=cmd", timeout=5)
        r.raise_for_status()
        return r.json()["cmd"]

    def _post(self, path, value):
        """A busy robot may answer late, and a web server that starts anew not for some seconds: again, for 5 s, and longer for the last commands of a way."""
        end = max(time.monotonic() + 5, self.patience)
        while True:
            self.sent += path == "/speed"
            try:
                if self.http.post("http://localhost" + path, json={"value": value}, timeout=3).status_code < 500:
                    return
                self.sent -= path == "/speed"                      # it was not taken, so it is not counted either
            except requests.RequestException:
                pass
            if time.monotonic() > end:
                raise RuntimeError("the robot's Web API does not answer (the robot software may be busy or restarting)")
            time.sleep(0.3)

    def steer(self, angle):
        if not self.steers:
            self.steers.append((0.0, (self.state.get("cmd") or {}).get("steering", 0.0)))
        if abs(angle - self.steers[-1][1]) > 0.004:
            self.steers.append((time.monotonic(), angle))
            self._post("/steering", angle)

    def drive(self, speed):
        """The web server holds a speed for 3 s, so the car stops soon if this program dies; any newer command replaces it at once."""
        now = time.monotonic()
        if speed == self.told and (not speed or self.until - now > 1.0):
            return
        old, self.held = self.held, None
        if speed:
            self.sent += 1
            self.held = http.client.HTTPConnection("localhost", 80, timeout=5)
            self.held.request("POST", "/speed", json.dumps({"value": speed, "duration": 3.0}), {"Content-Type": "application/json"})
            self.until, self.asked_t = now + 3.0, time.monotonic()
        else:
            self._post("/speed", 0.0)
        if old:
            old.close()
        if speed != self.told:
            self.told, self.told_t, self.wheels = speed, now, 0

    def in_force(self):
        """Is our own speed the one that counts now? The renewal of a hold can reach the web server right behind somebody's Stop; the reading that tells of the Stop does not show it yet."""
        if self.held and self.other:
            time.sleep(max(0.0, self.asked_t + 0.1 - time.monotonic()))
            now = self._cmd().get("speed")
            if now != self.told or select.select([self.held.sock], [], [], 0.25)[0]:      # a hold that was replaced answers within 0.2 s
                self.held = None
        return bool(self.held)

    def head(self, pan, tilt):
        """Turns the head and says where it was."""
        cmd = self.state["cmd"]
        for q, value in (("pan", pan), ("tilt", tilt)):
            self._post("/camera/" + q, value)
        return cmd["pan"], cmd["tilt"]

    def picture(self, space):
        """160 x 120, in "RGB" or "HSV" (0 to 255 each); None = the camera has none now."""
        from PIL import Image                                       # not cv2: that can take many seconds to load, and the first "let's go" would wait for it
        try:
            r = self.http.get("http://localhost/camera", params={"width": 160, "height": 120}, timeout=2)
        except requests.RequestException:
            return None
        return np.asarray(Image.open(io.BytesIO(r.content)).convert(space)) if r.status_code == 200 else None

    def stopped(self):
        """Was it a Stop that ended the way? That is one speed of 0 from outside; a program sends its speed again and again."""
        time.sleep(0.5)
        cmd = self._cmd()
        return not cmd["speed"] and cmd.get("speed_seq", 0) > self.seq + self.sent

    def straighten(self):
        """The front wheels straight, unless somebody else steers: over the web server, or past it (a gamepad, a ROS program: the driver shows it)."""
        d, ours = self.state, self.steers[-1][1] if self.steers else 0.0
        turned = [q["position"] for name, q in ((d.get("joints") or {}).get("joints") or {}).items() if "steering" in name]
        if abs(d["cmd"]["steering"] - ours) < 0.004 and (not turned or abs(sum(turned) / len(turned) - ours) < 0.03):
            self.steer(0.0)

    def close(self):
        self.over = True


# ── one way ──
class Way:
    """steps from read_steps, driven by run(). trail: the poses since the first of the ways that belong together."""

    def __init__(self, steps, speed, robot, trail, tools):
        self.steps, self.speed, self.robot, self.trail, self.tools = steps, speed, robot, trail, tools
        self.i, self.said, self.why, self.error = 0, [], "", ""     # why it ended: "" = it drives; done, failed, stuck, blind, late, taken, error
        self.over, self.answer = threading.Event(), threading.Event()   # it has ended; the call that started it need not wait any longer
        self.quiet = False                                          # a Stop or this tool's own next command ended it: no message for the chat
        self.ticket, self.told, self.eta, self.most = None, 0.0, None, FAST     # told: when the call was answered; most: m/s, faster it would lose the line or the wall
        self.last, self.scans, self.count, self.fresh = None, collections.deque(maxlen=25), -1, False
        self.th = self.v = self.gone = self.d = 0.0
        self.fro = 0.0                                              # metres of the to and fro that puts the end of a straight way right: they are in no number of the answer
        self.poses, self.bad, self.more = collections.deque(maxlen=12), None, 0.0      # more: seconds of the step after the leg that is driven
        self.hidden, self.gap_t, self.unseen, self.dark_t = False, None, False, -9.0   # a gap in the readings is on the way; since when; the car was stopped for that; when a sensor was silent last
        self.on_road, self.lost, self.ref, self.head = False, 1, 0.0, None     # it follows a line on the floor; the side where that went out of sight; its direction; where the head was
        self.img, self.img_at, self.late = None, 0.0, False         # the last picture; how far the car had driven when it came; the camera was slow
        self.before = trail[-1] if trail else None                  # where the way before this one ended
        self.t1, self.end_t = time.monotonic(), math.inf            # when it was ordered, when it had ended

    # ── measuring and moving ──
    pose = property(lambda self: (self.x, self.y, self.th))

    def look(self):
        """One reading: where the car is, what the LiDAR sees, and whether the way may go on."""
        dark = 0.0
        while True:
            s, last = self.robot.read(), self.last
            self.last, self.t, self.v = s, s["t"], s["v"]
            turn = wrap(s["yaw"] - last["yaw"]) if last else 0.0
            step = ((s["x"] - last["x"]) * math.cos(s["yaw"]) + (s["y"] - last["y"]) * math.sin(s["yaw"])) if last else 0.0
            self.th = self.th + turn if last else s["yaw"]
            self.x, self.y = s["x"] - MIDDLE * math.cos(self.th), s["y"] - MIDDLE * math.sin(self.th)
            if not last:
                self.start, self.t0, self.mark, self.line = self.pose, self.t, (self.t, self.x, self.y, self.th), self.pose
            elif math.dist((s["x"], s["y"]), (last["x"], last["y"])) > 0.15 + 2 * max(abs(s["v"]), abs(last["v"]), self.speed * last["old"]) * (self.t - self.poses[max(-6, -len(self.poses))][0]) + (
                    2 * self.speed if self.t - self.dark_t < 1.0 else 0.0):      # without scans the odometry carries the car on for 2 s, and the next scan puts it right
                self.why, self.error, step = "error", "the odometry jumped: it was set to 0, the car was put somewhere else, or the LiDAR was covered for a while", 0.0      # readings that come late come all at once: the time of six of them counts
            self.gone += self.d * step                              # noise of the odometry cancels out
            self.poses.append((self.t, *self.pose))
            if not self.trail or math.dist(self.pose[:2], self.trail[-1][:2]) > 0.015:
                self.trail.append((*self.pose, self.d or 1))
            scan = s["scan"]
            self.fresh = scan is not None and s["count"] != self.count and len(scan[1]) >= 20
            if self.fresh:
                self.count, self.scan_t, self.scan, self.gaps = s["count"], *scan
                past = np.array(self.poses)
                x, y, th = (np.interp(scan[0] - SEEN, past[:, 0], past[:, c]) for c in (1, 2, 3))
                c, n = math.cos(th), math.sin(th)
                self.scans.append(np.stack([x + scan[1][:, 0] * c - scan[1][:, 1] * n, y + scan[1][:, 0] * n + scan[1][:, 1] * c], 1))
            if s["other"]:
                self.why = self.why or "taken"
            elif self.t - self.t0 > LONG:
                self.why = self.why or "late"
            elif self.d and math.dist(self.pose[:2], self.mark[1:3]) < 0.04 and abs(self.th - self.mark[3]) < 0.1:
                if self.robot.told and self.t - self.mark[0] > 1.6:
                    self.why = self.why or "stuck"
            else:
                self.mark = (self.t, *self.pose)
            if self.why or self.scans and self.t - self.scan_t < 0.5 and not s["old"]:
                return
            self.robot.drive(0.0)                                   # no news from a sensor, or the LiDAR sees next to nothing: stand, and go on when it is back
            self.mark = (self.t, *self.pose)
            dark, self.dark_t = dark or self.t, self.t if self.scans else self.dark_t
            if self.t - dark > 4.0:
                self.why, self.error = "blind", "the odometry sends nothing new" if s["old"] else "the LiDAR sends nothing or sees next to nothing around the car"

    def go(self, d, k, left=9.0):
        """Drive on, ahead (1) or back (-1), on the curve k (1/m, + left); left: metres to the end or to what is in the way, near it the car goes slower."""
        if (self.bad == 1 or self.hidden) and not self.robot.told:  # something may be in the way: the next scans tell before the car sets off
            return
        k = max(-TIGHT, min(TIGHT, k))
        most = min(self.most, 0.6 if abs(k) > 0.8 else FAST,         # in a tight curve the tyres slip when it is faster
                   (math.sqrt(0.16 + 1.2 * max(0.0, left)) - 0.4) / 0.6)      # from this speed any car stands within these metres: 0.4 s of it and 0.3 of its square
        if d != self.d or not self.robot.told:
            self.d, self.mark = d, (self.t, *self.pose)
        self.robot.steer(math.atan(k * 0.18))
        self.robot.drive(d * min(self.speed, max(SLOW, round(most, 1))))

    def stand(self):
        """Stop, and wait until the car stands. How far it rolls on is learned: no two cars are the same."""
        if self.why == "taken":
            return
        v, at, quiet = abs(self.v), self.gone, 0
        self.robot.drive(0.0)
        for _ in range(40):
            self.look()
            quiet = quiet + 1 if abs(self.v) < 0.03 else 0
            if quiet > 3 or self.why == "taken":
                break
        if quiet > 3 and 0.2 < v < 0.45:
            _roll[0] = max(0.05, min(0.3, 0.5 * _roll[0] + 0.5 * (self.gone - at) / v))

    def roll(self):
        """Metres the car rolls on when it is told to stop now."""
        v = abs(self.v)
        return _roll[0] * v if v < 0.45 else max(_roll[0], 0.2) * v + 0.1 * v * v + 0.15 * v * max(0.0, v - 1)      # it is learned from slow stops only: a fast one needs more, also as the first of all

    def free(self, d, k=0.0, wide=0.02):
        """Metres free on this curve by what the LiDAR sees, and hidden: no reading comes from a part of the next half metre. In a fast curve the car leans and the beam goes over a low fence: not asked then."""
        self.hidden = abs(k) * self.v ** 2 < 0.4 and free_way(self.gaps, d, k, wide) < 0.6
        return free_way(self.scan, d, k, wide)

    def shut(self, free, keep):
        """Time to stop, to keep this distance. Two scans in a row must say so: a single stray reading does not count. Or nothing has come back from there for 0.6 s (when it sets off and when it
        stops the car leans, that is over sooner): no reading is not a free way."""
        if self.fresh or self.bad is None:
            need = self.roll() + 0.22 * abs(self.v) if self.robot.told else 0.07      # a car that stands: no move is shorter than that
            self.bad = (self.bad or 0) + 1 if free - keep <= need else 0
            self.gap_t = (self.gap_t or self.t) if self.hidden else None
        self.unseen = self.bad < 2 and self.gap_t is not None and self.t - self.gap_t > 0.6
        return self.bad > 1 or self.unseen

    def dark(self, on, d=1, did=""):
        """The words for a way that ended because the LiDAR sees nothing there."""
        return ("it did not set off" if on < 0.03 else "{:.2f} m{}, then it stopped".format(on, did)) + ": the LiDAR gets no reading {}, so what is there is not known. ".format("ahead" if d > 0 else "behind") + (
            "Dark things, glass and what is too far away send nothing back: look with robot_camera. Where the picture shows a free floor, robot_speed(value=0.3, duration=3) drives 0.9 m without the LiDAR"
            if d > 0 else "Something stands closer than 4 cm behind the car, or it is dark or too far away")

    def around(self):
        """What the LiDAR saw in the last seconds, as places in the frame of the odometry; a spot counts when two scans saw it."""
        p = np.concatenate(self.scans)
        _, at, n = np.unique(np.round(p / 0.04).astype(int), axis=0, return_inverse=True, return_counts=True)
        at = at.reshape(-1)
        return np.stack([np.bincount(at, p[:, c]) / n for c in (0, 1)], 1)[n > 1]

    def follow(self, path, d, keep=KEEP, until=None, wide=0.02, gap=None):
        """Along a path to its end, or until until() is true -> True. False: something is in the way, or the way is over (why).
        gap: the end is so many metres before what stands ahead."""
        s = np.concatenate([[0.0], np.cumsum(np.hypot(*np.diff(path[:, :2], axis=0).T))])
        i, end, ends, ok, self.bad, self.gap_t = 0, s[-1], collections.deque(maxlen=5), True, None, None
        while not self.why:
            i += int(np.hypot(*(path[i:i + 60, :2] - (self.x, self.y)).T).argmin())
            x, y, th, _ = path[i]
            c, n, v = math.cos(th), math.sin(th), abs(self.v)
            on, off = s[i] + d * (c * (self.x - x) + n * (self.y - y)), c * (self.y - y) - n * (self.x - x)
            part = path[i:i + 25]
            if np.abs(part[:, 3]).max() > 0.05:                     # a bend: the body on the next half metre of the path, from where the car is
                dx, dy = part[:, 0] - x, part[:, 1] - y
                body = np.stack([dx * c + dy * n, dy * c - dx * n, part[:, 2] - th], 1)
                near = clearance(body, self.scan) < wide
                free = s[i + int(near.argmax())] - s[i] if near.any() else 9.9
                self.hidden = abs(part[0, 3]) * v ** 2 < 0.4 and clearance(body, self.gaps).min() < wide
            else:
                free = self.free(d, 0.0, wide)
            if gap is not None and self.fresh and free < 8.5:
                ends.append(on - 0.1 * v + free)
                end = sorted(ends)[len(ends) // 2] - gap
            left = end - on
            self.eta = self.more + (0.0 if until else max(0.0, min(left, free - keep)) / self.speed + 0.5)
            if until and until():
                break
            if left <= max(self.roll(), 0.0 if self.robot.told else 0.02):
                if v < 0.45:
                    break
                self.stand()                                        # fast: stop a little early, then slowly on to the very place
                continue
            if self.shut(free, keep):
                ok = False
                break
            reach = max(0.27, 0.45 * v)                             # the wheels turn a moment late: aim ahead, softer when fast
            ahead = path[min(len(path) - 1, int(np.searchsorted(s, on + 0.16 * v))), 3]
            self.go(d, ahead - off / reach ** 2 - d * 2 / reach * math.sin(self.th - th), min(left - 0.25, free - keep))      # slow well before the end: so it stops where it should
            self.look()
        self.stand()
        return ok and not self.why

    def straight(self, d, metres=None, keep=KEEP, gap=None, again=2):
        """On the planned line, so many metres or until something is in the way -> (got there, metres). The line's next start is the planned end.
        again: how often the place may be put right."""
        (x, y, th), at = self.line, self.gone
        path = draw(self.line, d, (100.0 if metres is None else metres, 0.0))
        ok = self.follow(path, d, keep, gap=gap)
        while True:
            px, py = np.array(self.poses)[-4:, 1:3].mean(0)         # it stands: the odometry can jump by 1 cm from reading to reading
            on = d * (math.cos(th) * (px - x) + math.sin(th) * (py - y))
            if self.why or not ok or metres is None or gap is not None or abs(metres - on) < 0.03 or not again:
                break
            again -= 1                                              # rolled too far, or not far enough: once more
            self.follow(path if on < metres else draw((x + d * (metres + 1) * math.cos(th), y + d * (metres + 1) * math.sin(th), th), -d, (1.0, 0.0)), d if on < metres else -d, keep)
        if self.why != "error":                                     # after a jump of the odometry the place does not tell the way
            self.fro += self.gone - at - abs(on)
        ok = ok or metres is not None and metres - on < 0.04 and not self.why      # as good as there
        far = on if metres is None or not ok else metres
        self.line = (x + d * far * math.cos(th), y + d * far * math.sin(th), th)
        return ok, on

    def turn_to(self, goal):
        """On full lock to this heading, back and forth where there is no room for one curve -> done?"""
        side, tight, on = math.copysign(1, goal - self.th), 0, 0
        d = 1 if free_way(self.scan, 1, side * TIGHT) - KEEP > 0.15 else -1
        for n in range(30):
            at, there, self.bad, self.gap_t = self.th, False, None, None
            while not self.why:
                left = (goal - self.th) * side
                self.eta = self.more + max(0.0, left) / TIGHT / self.speed + 0.5
                if left <= self.roll() * TIGHT:
                    there = True
                    break
                if self.shut(self.free(d, side * d * TIGHT), 0.05):
                    break
                self.go(d, side * d * TIGHT, left / TIGHT)
                self.look()
            self.stand()
            if self.why:
                return False
            if there and abs(goal - self.th) < math.radians(4 if n < 3 else 6):
                return True
            tight = 0 if there or abs(self.th - at) > 0.1 else tight + 1
            side, d = math.copysign(1, goal - self.th), -d
            if tight > 1:                                           # something stands close beside the car: a little straight on, past it, and once more
                self.line, tight, on = self.pose, 0, on + 1
                d = max((1, -1), key=lambda q: free_way(self.scan, q))
                if on > 2 or self.straight(d, 0.25, 0.05)[1] < 0.05:
                    return False
        return False

    def ahead(self, d=1):
        """The way that is free ahead (or behind), in words, by the measure of the answer's last line, so that one gap has one number."""
        way, on = self.tools["way"](self.rays(), d < 0), free_way(self.scan, d)
        if on < 0.6 and (way is None or way > on + 0.1):
            return "{:.2f} m (before one corner of the car, not the middle)".format(on)
        return "? m (no reading there now)" if way is None else "{:.2f} m".format(way)

    def rays(self):
        x, y = self.scan[:, 0] - PUCK, self.scan[:, 1]
        return dict(zip(np.degrees(np.arctan2(y, x)).tolist(), np.hypot(x, y).tolist()))

    # ── the steps: -> (done?, what the car did) ──
    def _forward(self, _, metres):
        if metres is None:
            return self._go(None, None, road=False)
        ok, on = self.straight(1, metres)
        return ok, self.dark(on) if self.unseen and not ok else "{:.2f} m".format(max(0.0, on)) + ("" if ok or self.why else ", then it stopped: something is {} ahead".format(self.ahead()))

    def _back(self, _, metres):
        ok, on = self.straight(-1, metres)
        return ok or on > 0.1 and self.i + 1 < len(self.steps), self.dark(on, -1, " back") if self.unseen and not ok else "{:.2f} m back".format(max(0.0, on)) + (
            "" if ok or self.why else ", then it stopped: something is {} behind".format(self.ahead(-1)))

    def _until(self, _, gap):
        gap, at = max(0.04, gap) - 0.02, self.gone - self.fro       # the nearest of the many readings ahead is about so much too short
        _, on = self.straight(1, None, 0.02, gap)
        off = 0.0 if self.unseen else self.near() - gap
        for _ in range(2):                                          # began too near, or rolled too far: put it right, but no car can move by less than about 8 cm
            if self.why or abs(off) < 0.04:
                break
            self.line, d = (*self.pose[:2], self.line[2]), math.copysign(1, off)
            on += d * self.straight(d, abs(off), 0.02 if d > 0 else KEEP, again=0)[1]
            off = self.near() - gap
        if self.why != "error":
            self.fro = self.gone - at - abs(on)
        if self.unseen and (abs(off) >= 0.06 or not off):
            return False, self.dark(abs(on), -1, " back") if off < 0 else self.dark(abs(on))
        ok = abs(off) < 0.06
        return ok, "{:.2f} m {}, it stands {} before what is ahead".format(abs(on), "back" if on < -0.02 else "driven", self.ahead()) + (
            "" if ok or self.why else ", not {:.2f}: {}".format(gap + 0.02, "something is {} behind".format(self.ahead(-1)) if off < 0 else "it could not go nearer"))

    def near(self):
        """The free way ahead of the standing car, the middle of three scans."""
        seen = []
        while len(seen) < 3 and not self.why:
            self.look()
            if self.fresh:
                seen.append(free_way(self.scan, 1))
        return sorted(seen)[len(seen) // 2] if seen else 0.0

    def _go(self, _, n, road=True):
        """Along the line on the floor the car stands on, else straight on. Right after "back" first round what it backed off from: straight on it would only meet it again."""
        first = ""
        if road and self.i and self.steps[self.i - 1][0] == "back" and free_way(self.scan, 1) < (self.steps[self.i - 1][2] or 0) + 0.35:
            ok, text = self._past(None, None, True)
            if not ok or self.why:
                return False, text
            first = text.split(", the car stands")[0] + ", then "
        if road and self.on_road:
            ok, text = self._line(None, None)
            return ok, first + text
        _, on = self.straight(1, None, GO_KEEP)
        if self.unseen:
            return False, first + self.dark(on, 1, " straight on")
        if on < 0.05:
            return False, first + "it did not go on: something is {} ahead".format(self.ahead())
        return True, first + "{:.2f} m straight on{}, it stopped {} before something ahead".format(on, " (no line on the floor in sight)" if road and self.img is not None else " (the camera sends no picture)" if road else "", self.ahead())

    def _wait(self, _, seconds):
        end = self.t + seconds
        while self.t < end and not self.why:
            self.look()
        return True, "stood"

    def turned(self, goal, h):
        self.on_road, ok = False, self.turn_to(goal)
        self.line = (self.x, self.y, goal if ok else self.th)
        return ok, "turned {}{}".format(sided(self.th - h), "" if ok or self.why else ", then " + self.dark(0) if self.unseen else ", there is no room to turn further")

    def heading(self):
        """What a turn counts from: the planned heading, unless the car stands quite differently."""
        return self.th + wrap(self.line[2] - self.th) if abs(wrap(self.line[2] - self.th)) < 0.35 else self.th

    def _left(self, _, deg, side=1):
        h = self.heading()
        ok, text = self.turned(h + side * math.radians(deg), h)
        return ok, ("drove a circle 1 m across, " if deg >= 300 and ok else "") + text

    def _right(self, _, deg):
        return self._left(_, deg, -1)

    def _uturn(self, side, _):
        room = {s: min(free_way(self.scan, 1, s * TIGHT), 1.7) for s in (1, -1)}
        s = {"left": 1, "right": -1}.get(side) or max(room, key=lambda q: (room[q], q))
        h, (x, y, _) = self.heading(), self.pose
        ok, text = self.turned(h + s * math.pi, h)
        off = (self.y - y) * math.cos(h) - (self.x - x) * math.sin(h)
        return ok, text + ("{} it stands {:.1f} m to the {} of where it was".format(
            " on a half circle, not on the spot:" if ok and abs(off) > 0.85 else ",", abs(off), "left" if off > 0 else "right") if abs(off) > 0.15 else "")

    def _toward(self, _, deg):
        """Turn until what stands in this direction now (counted from the LiDAR) is straight ahead."""
        near = [r for a, r in self.rays().items() if abs((a - deg + 180) % 360 - 180) < 3.5]
        r, a, h, self.on_road = min(near, default=3.0), self.th + math.radians(deg), self.th, False
        at = np.array([self.x + PUCK * math.cos(self.th) + r * math.cos(a), self.y + PUCK * math.sin(self.th) + r * math.sin(a)])
        for _ in range(4):
            err = wrap(math.atan2(*(at - (self.x, self.y))[::-1]) - self.th)
            if abs(err) < math.radians(4) or self.why:
                break
            side = math.copysign(1, err)
            arc = draw(self.pose, 1, (2 * math.pi / TIGHT, side * TIGHT))          # after how much of the circle is it ahead
            aim = np.array([side * wrap(math.atan2(at[1] - p[1], at[0] - p[0]) - p[2]) for p in arc])
            there = np.where((aim <= 0) & (aim > -0.5))[0]
            if not len(there):                                      # inside the circle: from farther back it works
                self.line = self.pose
                if self.straight(-1, 0.4)[1] < 0.1:
                    break
            elif not self.turn_to(arc[there[0], 2]):
                break
        self.line = (self.x, self.y, self.th + err if abs(err) < 0.2 else self.th)
        ok = abs(err) < 0.2 and not self.why
        return ok, "turned {}, {}".format(sided(self.th - h), "it is ahead now" if ok else "then " + self.dark(0) if self.unseen else "there is no room to turn further")

    def _past(self, side, _, stay=False):
        """Round what stands ahead, and behind it back onto the line: a curve out (from farther back where it is too near), along it, a curve in."""
        for _ in range(4):
            self.look()
        x0, y0, th = self.line
        c, n, gone = math.cos(th), math.sin(th), self.gone
        frame = lambda p: np.stack([(p[:, 0] - x0) * c + (p[:, 1] - y0) * n, (p[:, 1] - y0) * c - (p[:, 0] - x0) * n], 1)      # metres along the line, metres left of it
        here = lambda: frame(np.array([self.pose]))[0]
        pts = self.around()
        f, (u, v) = frame(pts), here()
        way = f[(f[:, 0] > u + NOSE - 0.05) & (np.abs(f[:, 1]) < SIDE + 0.07) & (f[:, 0] < u + 3.2)]
        if not len(way):
            return True, "nothing stands ahead within 3 m, so there was nothing to pass"
        first = way[way[:, 0].argmin()]
        thing = thing_at(first, f)
        edge = {1: thing[:, 1].max(), -1: -thing[:, 1].min()}       # from the line to the edge of the thing, left and right
        if min(edge.values()) > 0.65:
            return False, "what stands ahead is a wall, not a thing that can be passed"
        plans = []
        for s in (q for q in (1, -1) if side in (None, {1: "left", -1: "right"}[q]) and edge[q] < 0.65):
            for spare in (0.13, 0.08):
                lane = s * (edge[s] + SIDE + spare)
                for back in np.arange(0.0, 1.01, 0.05):
                    at = (self.x - back * c, self.y - back * n, th)
                    out = draw(at, 1, *aside(lane - v))
                    beside = max(0.05, first[0] + 0.5 - frame(out[-1:])[0, 0])
                    if back and back + 0.05 > free_way(self.scan, -1):
                        break
                    if clearance(np.concatenate([out, draw(out[-1], 1, (beside, 0.0))])[::2], pts).min() > spare - 0.06:
                        plans.append((abs(lane) + back + (0.13 - spare) * 4, s, back, lane))
                        break
        if not plans:
            return False, "it cannot pass{}: there is too little room beside it".format(" on the " + side if side else "")
        _, s, back, lane = min(plans)
        self.more = (first[0] - u + 1.6) / self.speed + 1
        if back:
            self.line = (*self.pose[:2], th)
            self.straight(-1, back, 0.03)
        known, u0 = [thing], thing[:, 0].min()

        def passed():
            """The thing is seen whole on the way along it; is the car beyond its end?"""
            if self.fresh:
                g = frame(self.scans[-1])
                g = g[(g[:, 1] * s < edge[s] + 0.06) & (g[:, 1] * s > -0.7) & (g[:, 0] > u0 - 0.1)]
                if len(g):
                    known.append(g[apart(g, np.concatenate(known)[-400:]) < 0.15])
            return abs(wrap(self.th - th)) < 0.2 and here()[0] + PUCK > max(q[:, 0].max() for q in known if len(q)) + 0.06
        name = "left" if s > 0 else "right"
        if self.why or not self.follow(draw((*self.pose[:2], th), 1, *aside(lane - here()[1]), (3.0, 0.0)), 1, 0.04, passed, 0.01):
            return False, self.dark(self.gone - gone, 1, " out to the {} of it".format(name)) if self.unseen else "it went out to the {} of it, then it stopped: something is {:.2f} m from the car".format(
                name, clearance(np.zeros((1, 3)), self.scan)[0])
        if self.on_road and (stay or self.steps[self.i + 1:] and self.steps[self.i + 1][0] in ("go", "line")):
            self.lost, self.ref, self.more = -s, th, 0.0            # the road may have turned: the next step looks for it from here
            return True, "passed it on its {} side".format(name)
        off = here()[1]
        world = np.concatenate([self.around(), np.concatenate(known) @ np.array([[c, n], [-n, c]]) + (x0, y0)])
        for on, most in ((0.0, 60), (0.0, 80), (0.08, 60), (0.16, 60), (0.24, 60)):         # the first curve in that has room
            path = draw((*self.pose[:2], th), 1, (on, 0.0), *aside(-off, most=most))
            if clearance(path[::2], world).min() > 0.05:
                self.more = 0.0
                self.follow(path, 1, 0.04, wide=0.01)
                break
        self.more = 0.0
        u, v = here()
        self.line = (x0 + u * c, y0 + u * n, th) if abs(v) < 0.1 else (*self.pose[:2], th)
        end = max(q[:, 0].max() for q in known if len(q))
        return True, "passed it on its {} side, ".format(name) + (
            "the car stands behind it now, {:.2f} m between them".format(max(0.0, u - TAIL - end)) if abs(v) < 0.1 else
            "the car stands beyond it now, {:.1f} m to the {} of its old line: behind it is too little room".format(abs(v), "left" if v > 0 else "right"))

    def _home(self, _, n):
        """Back to where this way began, or as the first step to where the last ones began: the shortest curve that is free, else the way it came, backwards."""
        if self.i == 0 and self.first == 0:
            return False, "where the last way began is not known: there was none, or the car was moved by something else since"
        x, y, th, _ = goal = self.trail[0 if self.i == 0 else self.first]
        off = lambda: (math.dist(self.pose[:2], (x, y)), wrap(self.th - th))
        for _ in range(4):
            self.look()
        if not self.why and off()[0] > 0.05 and clearance(np.array([self.pose]), self.around()).min() < 0.05:      # it stands against something, a program ran into it: no way begins there, so first some room
            self.line = self.pose
            self.straight(1 if free_way(self.scan, 1) > free_way(self.scan, -1) else -1, 0.3)
        came = self.trail[:]
        for tries in range(4):
            for _ in range(4):
                self.look()
            far, turn = off()
            if self.why or far < 0.05 and abs(turn) < 0.1:
                break
            long = lambda legs: sum(np.hypot(*np.diff(p[:, :2], axis=0).T).sum() + 0.3 for _, p in legs)
            ways = [w for w in (self.way_to(goal), self.track(came) if tries == 0 else None) if w]
            if not ways:
                break
            legs = min(ways, key=long)
            for j, (d, path) in enumerate(legs):
                self.more = long(legs[j + 1:]) / self.speed
                if len(path) > 1 and not self.follow(path, d, 0.04):
                    break
            self.more = 0.0
        far, turn = off()
        self.line = self.pose
        return far < 0.12, "{:.2f} m from where it began, pointing {}{}".format(
            far, "as then" if abs(turn) < 0.05 else sided(turn) + " of then", "" if far < 0.12 or self.why else "; it found no free way nearer")

    def way_to(self, goal):
        """The shortest free way of curve, straight, curve to a pose, or to a place before or behind it and from there straight -> [(d, path)]"""
        pts, plans = self.around(), []
        x, y, th = goal[:3]
        for m in (0.0, 0.4, -0.4, 0.8, -0.8, 1.2, -1.2):
            via = (x + m * math.cos(th), y + m * math.sin(th), th)
            for d in (1, -1):
                plans += [(long + 1.5 * abs(m) + (0.3 if m else 0.0), d, legs, via, m) for long, legs in curves(self.pose, via, d)]
        for cost, d, legs, via, m in sorted(plans, key=lambda q: q[0])[:20]:
            way = [(d, draw(self.pose, d, *legs))] + ([(-1 if m > 0 else 1, draw(via, -1 if m > 0 else 1, (abs(m), 0.0)))] if m else [])
            if min(clearance(p[::2], pts).min() for _, p in way) > 0.05:
                return way

    def track(self, came):
        """The way it came, the other way round and without the loops -> [(d, path)]"""
        T = np.array(came[0 if self.i == 0 else self.first:])
        if math.dist(T[-1][:2], self.pose[:2]) > 0.1:
            return None
        i, cut = len(T) - 1, [T[-1]]
        while i > 0:
            same = np.where((np.hypot(*(T[:i, :2] - T[i, :2]).T) < 0.05) & (np.abs(np.remainder(T[:i, 2] - T[i, 2] + math.pi, 2 * math.pi) - math.pi) < 0.12))[0]
            i = int(same[0]) if len(same) and same[0] < i - 1 else i - 1
            cut.append(T[i])
        legs, n = [], 0
        while n < len(cut) - 1:                                     # pieces of one direction
            m, d = n + 1, -cut[n][3]
            while m + 1 < len(cut) and cut[m][3] == cut[n][3]:
                m += 1
            p = np.array(cut[n:m + 1])
            s = np.maximum(0.005, np.hypot(*np.diff(p[:, :2], axis=0).T))
            k = d * (np.remainder(np.diff(p[:, 2]) + math.pi, 2 * math.pi) - math.pi) / s
            k = np.convolve(np.append(k, k[-1]), np.ones(5) / 5, "same") if len(k) > 5 else np.append(k, k[-1])
            legs.append((d, np.column_stack([p[:, :3], np.clip(k, -TIGHT, TIGHT)])))
            n = m
        return legs

    def closed(self, since, road=False):
        """A round is over: the car is on its own track again (the trail from this place on), its heading as then, after a whole turn. A road may cross itself: no turn, but 4 m at least."""
        T = np.array(self.trail[since:])
        T = T[:-1][np.cumsum(np.hypot(*np.diff(T[:, :2], axis=0).T)[::-1])[::-1] > (4.0 if road else 2.5)] if len(T) > 1 else T[:0]
        if not len(T):
            return False
        turn = np.abs(T[:, 2] - self.th) - 2 * math.pi
        far = np.hypot(T[:, 0] - self.x, T[:, 1] - self.y) + (np.abs(np.remainder(turn + math.pi, 2 * math.pi) - math.pi if road else turn) > 0.6)
        return 0 < far.argmin() and far.min() < 0.3                 # not before its beginning

    def _wall(self, side, rounds):
        """Along the wall on that side (none given: the nearer one), 0.35 m from it: the best of 15 curves, chosen anew for every scan."""
        rays = self.rays().items()
        at = {q: min((r for a, r in rays if abs(a - m) < 45), default=9.9) - SIDE for q, m in (("left", 90), ("right", -90))}
        side = side or min(at, key=at.get)
        if at[side] > 1.5:
            other = "right" if side == "left" else "left"
            return False, "there is no wall near on the {} ({:.1f} m to the next thing there, {:.1f} m on the {}), the car did not set off".format(side, at[side], at[other], other)
        self.most, sg, begin, since, gone, done, k, stops = 1.0, 1 if side == "left" else -1, self.pose[:2], len(self.trail), self.gone, 0, 0.0, []
        curve, S = np.linspace(-0.95 * TIGHT, 0.95 * TIGHT, 15), np.arange(0.1, 0.95, 0.12)
        H = curve[:, None] * S                                      # heading and place of the rear axle at eight points of every curve
        X, Y = S * np.sinc(H / math.pi), S * np.sin(H / 2) * np.sinc(H / 2 / math.pi)
        self.eta = self.bad = self.gap_t = None
        while not self.why:
            if self.fresh:
                px, py = self.scan.T
                room = np.minimum(*(np.hypot((X + o * np.cos(H))[..., None] - px, (Y + o * np.sin(H))[..., None] - py).min(2) for o in (0.03, 0.175)))      # two circles of the body
                dx, dy = px - (X + MIDDLE * np.cos(H))[..., None], py - (Y + MIDDLE * np.sin(H))[..., None]
                c, s = np.cos(H)[..., None], np.sin(H)[..., None]
                on, left = dx * c + dy * s, dy * c - dx * s
                wall = np.where((left * sg > 0) & (np.abs(on) < 0.3), np.abs(left), 9.0).min(2)
                cost = np.minimum(np.abs(wall[:, 3:] - 0.35 - SIDE), 0.8).mean(1) + (np.maximum(0, 0.24 - room) * 6).sum(1) + 0.03 * np.abs(curve - k) + 0.01 * np.abs(curve)
                k = float(curve[cost.argmin()])
            free = self.free(1, k)
            if self.shut(free, 0.05):
                if self.unseen:
                    self.stand()
                    return False, self.dark(self.gone - gone, 1, " along the wall")
                self.stand()                                        # a corner too narrow for one curve: back with the nose turning away from the wall, and on
                stops, at = [q for q in stops if math.dist(q, self.pose[:2]) < 0.1] + [self.pose[:2]], self.gone      # six times at one place: there is no way on
                self.bad = self.gap_t = None
                while len(stops) < 6 and self.gone - at < 0.3 and not self.why and not self.shut(self.free(-1, sg * TIGHT), 0.05):
                    self.go(-1, sg * TIGHT)
                    self.look()
                self.stand()
                if self.gone - at < 0.1:
                    return False, "{:.2f} m along the wall, then something was {} ahead".format(self.gone - gone, self.ahead())
                self.bad = self.gap_t = None
            self.go(1, k, free)
            self.look()
            if self.fresh and self.closed(since):
                done, since = done + 1, len(self.trail)
                if rounds and done >= rounds:
                    break
        self.stand()
        self.line, self.most = self.pose, FAST
        return not self.why, "{} with the wall on its {}, {:.1f} m, it ends {:.2f} m from where it began".format(
            rounds_of(done), side, self.gone - gone, math.dist(self.pose[:2], begin))

    # ── a line on the floor ──
    def sees_line(self):
        """The line on the floor as places (metres ahead and left of the rear axle), up to 0.9 m away; empty = none in sight,
        None = the camera sends nothing new. Its colour is the one that is set in the Line Following course."""
        if self.head is None:
            try:
                with open(os.path.expanduser("~/physicar_ws/tutorials/line-following/settings.json"), encoding="utf-8") as f:
                    self.set = json.load(f)
            except (OSError, ValueError):
                self.set = {}
            self.space = "RGB" if self.set.get("space") == "rgb" else "HSV"
            self.img = self.robot.picture(self.space)
            self.head = self.robot.head(0.0, -LOOK)
            turns = abs(self.head[0]) + abs(self.head[1] + LOOK) > 0.02
            for n in range(60):                                     # the head turns, then a picture of that has to come through: a busy computer shows the old one for a while
                self.look()
                if n > 12 and not (turns and self.old_picture(self.robot.picture(self.space))):
                    break
            self.img, self.late = None, n > 13
        img = self.robot.picture(self.space)
        if not self.old_picture(img):
            self.img, self.img_at = img, self.gone
        elif img is None or self.gone - self.img_at > 0.7 * self.speed:      # a car that drives never sees the same picture twice
            return None
        if self.space == "RGB":
            colour = (("red", 255, 60), ("green", 153, 60), ("blue", 0, 60))
        else:                                                       # hue is counted from 0 to 180 in the course
            img, colour = img * (180 / 255, 1, 1), (("hue", 18, 8), ("sat", 255, 90), ("val", 255, 90))
        (pan, tilt), (high, wide) = self.last["head"], img.shape[:2]      # as the head points now: somebody may turn it on the way
        c, n, low = math.cos(pan), math.sin(pan), (np.arange(high) + 0.5 - high / 2) / (FOCUS * wide)
        down = low * math.cos(tilt) - math.sin(tilt)
        first = int((down > 0.19).argmax())                         # above this row it is more than 0.9 m away
        off = np.stack([np.abs(img[first:, :, j].astype(float) - float(self.set.get(name, value))) for j, (name, value, _) in enumerate(colour)], 2)
        if colour[0][0] == "hue":
            off[:, :, 0] = np.minimum(off[:, :, 0], 180 - off[:, :, 0])      # hue is a circle
        row, col = np.nonzero((off <= [float(self.set.get(name + "_tol", tol)) for name, _, tol in colour]).all(2))
        if len(row) < 8:
            return np.empty((0, 2))
        far = HIGH / down[row + first]
        ahead, left = far * (math.cos(tilt) + low[row + first] * math.sin(tilt)), -far * (col + 0.5 - wide / 2) / (FOCUS * wide)
        return np.stack([LENS + ahead * c - left * n, ahead * n + left * c], 1)

    def old_picture(self, img):
        """Is this the picture that was there before, or none at all?"""
        return img is None or self.img is not None and np.array_equal(img, self.img)

    def on_line(self):
        """Does the car stand on a road or line that runs its way?"""
        self.ref = self.th
        for _ in range(5):
            p = self.sees_line()
            p = None if p is None else p[(np.abs(p[:, 1]) < 0.6) & (p[:, 0] < 1.0)]
            if p is not None and len(p) > 7 and np.ptp(p[:, 0]) > 0.12 and p[:, 1].std() < 1.7 * p[:, 0].std():
                return True
            if not self.late:
                break
            for _ in range(6):                                      # the camera has only just come back: its first pictures are still old ones
                self.look()
        self.late = False
        return False

    def _line(self, _, rounds):
        """Along the line, to its farthest place within half a metre; past what stands at the edge of the road a little aside."""
        since, gone, done, seen, k = len(self.trail), self.gone, 0, self.t, 0.0
        if not self.on_road:
            return False, ("the camera sends no picture" if self.img is None else "no line on the floor in sight in the colour that is set in the Line Following course") + ", the car did not set off"
        self.eta, self.bad, self.gap_t, self.most = None, None, None, 1.0
        shifts = np.array([0, 1, -1, 2, -2, 3, -3, 4, -4]) * 0.06
        while not self.why:
            p = self.sees_line()
            if p is None:                                           # stand, and go on when the camera is back
                self.robot.drive(0.0)
                self.look()
                if self.t - seen > 5.0:
                    self.why, self.error = self.why or "blind", "the camera sends nothing new"
                continue
            if len(p):
                r = np.array([math.cos(self.ref - self.th), math.sin(self.ref - self.th)])
                far = np.hypot(*p.T)
                near = p[far < 0.5] if far.min() < 0.5 else p[[far.argmin()]]
                aim = near[(near @ r).argmax()]
                aim = p[np.hypot(*(p - aim).T) < 0.05].mean(0)
                ways = []
                for shift in shifts:
                    x, y = aim + shift * np.array([-r[1], r[0]])
                    q = max(-TIGHT, min(TIGHT, 2 * y / (x * x + y * y)))
                    ways.append((min(0.65, free_way(self.scan, 1, q, 0.06)), -abs(shift), q))
                k = max(ways)[2]
                seen, self.lost, self.ref = self.t, 1 if aim[1] > 0 else -1, self.ref + 0.3 * wrap(self.th - self.ref)
            elif self.t - seen > 0.4:                                   # out of sight: full lock to the side where it was last seen
                k = TIGHT * self.lost
                if abs(self.last["head"][0]) + abs(self.last["head"][1] + LOOK) > 0.02:
                    self.robot.head(0.0, -LOOK)                     # somebody looks elsewhere with the head: the way needs it
                if self.t - seen > 2.2 * math.pi / TIGHT / self.speed + 1:
                    break
            bend = k if abs(k) > 0.3 else 0.0
            free, keep = self.free(1, bend), GO_KEEP if len(p) else KEEP
            if self.shut(free, keep):
                if self.unseen:
                    self.stand()
                    self.line = self.pose
                    return False, self.dark(self.gone - gone, 1, " along the line on the floor")
                thing = self.scans[-1][[free_way(p[None], 1, bend) < free + 0.2 for p in self.scan]]      # what is in the way: in a bend the way there is not the gap that one sees
                self.stand()
                self.line = self.pose
                return self.gone - gone > 0.05, "{:.1f} m along the line on the floor, it stopped {} before something on it{}".format(
                    self.gone - gone, "{:.2f} m".format(clearance(np.array([self.pose]), thing)[0]) if bend else self.ahead(), " (in the bend, not straight ahead)" if bend else "")
            self.go(1, k, free - keep)
            self.look()
            if self.fresh and self.closed(since, True):
                done, since = done + 1, len(self.trail)
                if rounds and done >= rounds:
                    break
        self.stand()
        self.line, self.most = self.pose, FAST
        there = bool(rounds) and done >= rounds
        return there and not self.why, "{}{:.1f} m along the line on the floor{}".format(
            rounds_of(done) + ", " if rounds else "", self.gone - gone, "" if self.why or there else ", then it was out of sight")

    # ── the whole way ──
    def run(self):
        try:
            self.robot.drive(0.0)                                   # whatever drives now has ended
            for _ in range(40):                                     # two scans, and until the car stands
                self.look()
                if self.why or len(self.scans) > 1 and abs(self.v) < 0.03:
                    break
            self.start = self.line = self.pose
            if self.before and math.dist(self.before[:2], self.pose[:2]) > 0.3:
                self.trail[:] = [(*self.pose, 1)]                   # something else drove or moved the car since the last way
            self.first = len(self.trail) - 1
            for self.i, (name, side, n, words) in enumerate(self.steps):
                if any(s[0] in ("go", "line") for s in self.steps[self.i:]) and not self.on_road and not self.why:
                    self.on_road = self.on_line()
                if self.why:
                    break
                begun = time.monotonic()
                ok, text = getattr(self, "_" + name)(side, n)
                if self.why in ("taken", "cut", "error"):
                    break
                self.said.append("{} ({:.1f} s): {}".format(words, time.monotonic() - begun, text))   # with its seconds: a lap time needs no program then
                if not ok or self.why:
                    self.why = self.why or "failed"
                    break
            else:
                self.why = "done"
        except Exception as e:
            self.why, self.error = "error", str(e) or type(e).__name__

        def wheels():
            if self.why != "taken":
                self.robot.steer(0.0)
            elif self.robot.in_force():
                self.robot.drive(0.0)                               # ends our own command, so that it does not come back when the other one is over

        def head():
            if self.head and self.last["head"][1] in (-LOOK, 0.0):  # else a course or a program has aimed it since; a web server that started anew says 0
                self.robot.head(self.last["head"][0] or self.head[0], self.head[1])

        def message():
            if self.why == "taken" and not self.quiet and self.robot.stopped():
                self.quiet = True
                self.robot.straighten()                             # after a Stop as at every other end: the next program may set a speed alone

        self.robot.patience = time.monotonic() + 30
        for last in (self.stand, wheels, head, message):            # each for itself: a sensor may be silent, the web server may have started anew
            try:
                last()
            except Exception as e:
                self.error = self.error or str(e)
        self.robot.close()
        self.end_t = time.monotonic()
        with _lock:
            self.over.set()
            self.answer.set()
            if self.ticket:
                pcwake.cancel(self.ticket) if self.quiet else pcwake.redeem(self.ticket, self.result()[:1500 - len(LAST)] + (LAST if self.why == "done" else ""))

    def seconds(self):
        """About how long it still takes, None = nobody knows."""
        total = self.eta
        for name, _, n, _ in self.steps[self.i + 1:]:
            total = None if total is None or name in ("go", "line", "wall", "until") or name == "forward" and n is None else total + (
                n / self.speed + 0.6 if name in ("forward", "back") else n if name == "wait" else 2.8 / self.speed + 1.5 if name == "past" else
                4.0 / self.speed if name == "home" else math.radians(abs(180 if n is None else n)) / TIGHT / self.speed + 0.4)
        return total

    def going(self):
        name, _, n, words = self.steps[self.i]
        left, rest = self.seconds(), ", ".join(s[3] for s in self.steps[self.i + 1:])
        return "step {} of {} ({}{}){}{}".format(self.i + 1, len(self.steps), words, ", a curve 1 m wide" if name == "uturn" else ", a circle 1 m across" if name in ("left", "right") and n >= 300 else "",
                                                 ", then " + rest if rest else "", ", about {:.0f} s to go{}".format(left, " in all" if rest else "") if left else "")

    def underway(self):
        endless = any(s[0] == "go" for s in self.steps[self.i:])    # asked for a stop at a line on the floor, it drove round after round past it
        return ("On its way, not there yet: {}. The car drives on by itself; a message with the result wakes you when it has ended. {}Say in one sentence "
                "what it does now, not that it has arrived, and end your turn. robot_speed(value=0) stops it, robot_speed(value=...) changes its speed (now {:g} m/s).".format(
                    self.going(), "\"go\" ends only before something that stands in its way: a line, a mark, a colour or a sign it passes. Is it to stop at one of these? "
                    "Then stop it now and drive with a program that looks for it in the camera's picture. Else: " if endless else "", self.speed))

    def result(self):
        """What the car did, step by step: the same words in the answer and in the message that wakes the chat."""
        n, done, why = len(self.steps), len(self.said), self.why
        programs = self.tools["programs"]() if why in ("stuck", "taken") or abs(self.v) > 0.05 else ""
        if self.gone < 0.03 and why == "stuck":
            return "The car did NOT move (odometry). " + (
                "The user's programs that run now and may drive or hold it: {}.".format(programs) if programs else
                "No program of the user holds it: something may be in its way, or its wheels do not touch the floor, or the speed is too low (the real car starts at about 0.3 m/s).")
        at = " in step {} of {} ({})".format(self.i + 1, n, self.steps[self.i][3]) if n > 1 else ""
        head = "The car stands now" if abs(self.v) < 0.05 or why == "blind" else "The car STILL MOVES ({:.2f} m/s), something else drives it{}".format(abs(self.v), ": " + programs if programs else "")
        if why == "cut":
            head += ". It was stopped{}.".format(at)
        elif why == "taken":
            head = "The way was ended{}: another command took the wheels (Stop, robot_steering, the app, the gamepad or a program).{}".format(at, " The user's programs that run now: {}.".format(programs) if programs else "")
        elif why == "error":
            head = "The car was told to stop{}: {}.".format(at, self.error)
        elif why == "blind":
            head += ". It stopped{}: {}, and without it no way can be measured. Look with robot_camera.".format(at, self.error)
        elif why == "late":
            head += ". It stopped{}: no way goes on for more than {:.0f} minutes.".format(at, LONG / 60)
        elif why == "done":
            head += ", {} done.".format("the step is" if n == 1 else "both steps are" if n == 2 else "all {} steps are".format(n))
        else:
            head += ". {} could not be done{}.".format("The step" if n == 1 else "Step {} of {}".format(done, n), ", not driven: " + ", ".join(s[3] for s in self.steps[done:]) if done < n else "")
        lines = ["{}. {}".format(i + 1, s) for i, s in enumerate(self.said)]
        if why == "stuck" and lines:
            lines[-1] += ". The wheels were told to go on but the car stands: it pushes against something the LiDAR does not see (low, dark or glass), or something holds it"
        if self.last:
            a = wrap(self.th - self.start[2])
            own = len(lines) == n == 1 and self.steps[0][0] in ("forward", "back", "until", "go", "line", "wall")      # its line says how far: a second number for the same way was told the user, too
            lines.append("{}he car points {}.{}".format(
                "T" if own else "In all {:.2f} m driven; t".format(max(0.0, self.gone - self.fro)), "as at the start" if abs(a) < 0.05 else sided(a) + " of its heading at the start",
                " Free by LiDAR now: {}.".format(self.tools["free"](self.rays())) if self.scans and why != "blind" else ""))
        return "\n".join([head] + lines)


def rounds_of(n):
    return "one round" if n == 1 else "{} rounds".format(n) if n else "a part of a round"


def sided(a):
    return "{:.0f} deg to the {}".format(abs(math.degrees(a)), "left" if a > 0 else "right")


# ── one way at a time ──
_stops = 0                                                          # how often this tool has been told to stop
_roll = [0.12]                                                      # s, so long this car rolls on (stand)
_lock = threading.RLock()
_way = None                                                         # the newest one


def running():
    return _way if _way and not _way.over.is_set() else None


def cut(how="taken"):
    """Ends the way that runs, before another command is sent ("cut": before a stop, it still counts how far the car rolls) -> that way, or None."""
    global _stops
    _stops += how == "cut"
    way = running()
    if way:
        way.why, way.quiet = how, True
    return way


def led_by(poses):
    """The way on which a program has led the car, as a trail. poses: [x, y, degrees] of /odom, from the panel, which looks 2.5 times a second while a command runs."""
    q = np.array(poses, float)
    q[:, 2] = np.unwrap(np.radians(q[:, 2]))
    q[:, :2] -= MIDDLE * np.stack([np.cos(q[:, 2]), np.sin(q[:, 2])], 1)
    trail = [(*q[0], 1)]
    for a, b in zip(q, q[1:]):
        th, n = (a[2] + b[2]) / 2, int(math.dist(a[:2], b[:2]) / 0.02) + 1
        d = 1 if (b[0] - a[0]) * math.cos(th) + (b[1] - a[1]) * math.sin(th) >= 0 else -1
        trail += [(*(a + (b - a) * i / n), d) for i in range(1, n + 1)]
    return trail


def start(steps, speed, tools, hold=HOLD, since=None, robot=Robot, led=None, ago=0.0):
    """robot_drive. tools: functions of robot.py, for the words of an answer (free, way, programs) and to say that a speed command of this tool is the newest (take_over).
    hold: s, how long the call may wait for the end of a way. since: how many speed commands the web server had had when the call came, None = as many as it has had now.
    led: the way of a program that has driven the car since the last call (led_by), ago: s since its end."""
    global _way
    stops = _stops
    if not str(steps or "").strip(" []{}"):                         # nothing to drive: how is it going (a call that waits for the way ends with that too)
        way = running()
        if not way:
            return "No drive is running." + (" The last one: " + _way.result() if _way else "")
        way.answer.set()
        return "On its way: {}.".format(way.going())
    try:
        todo, asked = read_steps(steps), abs(float(speed or SLOW))
    except ValueError as e:
        return "Not driven: {}. The steps are: {}.".format(e, STEPS)
    speed, slow = max(SLOW, min(asked, FAST)), "" if asked >= SLOW else " It drives at {:g} m/s, not slower: a real car can stand still below that.".format(SLOW)
    old = running()
    if old and not old.why and old.steps == todo and time.monotonic() - old.t1 < 5:
        return "That way is being driven already: {}.".format(old.going())         # asked for twice is one drive
    if old and not old.why and time.monotonic() - old.told < 0.6:      # another call of the same reply (nobody reads an answer that fast): one after the other, not instead of it
        old.steps += todo
        return old.underway()
    seq = since
    if old:
        cut()
        old.over.wait(8.0)
        seq = old.robot.seq + old.robot.sent                       # a Stop that came meanwhile ends the new way too
    # ways that follow each other within 10 s belong together: "home" as the first step leads to where the first of them began
    together = _way and _way.last and _way.why != "error" and (todo[0][0] == "home" or time.monotonic() - _way.end_t < 10)
    trail = led_by(led) if led and (todo[0][0] == "home" or ago < 10) else _way.trail if together else []
    link = robot(seq)
    with _lock:
        if _stops != stops:                                         # while this call waited for the end of the last way
            link.close()
            return "Not driven: it was stopped meanwhile."
        way = _way = Way(todo, speed, link, trail, tools)
    tools["take_over"]()                                            # a timed drive of robot_speed ends with it
    threading.Thread(target=way.run, daemon=True).start()
    way.answer.wait(1.0)
    left = way.seconds()
    if left is not None and left <= hold - 1:
        way.answer.wait(hold - 0.5)
    if way.why:                                                     # it has ended already: its result comes in a moment
        way.over.wait(2.0)
    with _lock:
        if way.over.is_set():
            return way.result() + slow
        way.ticket, way.told = pcwake.reserve("The drive has ended."), time.monotonic()
        return way.underway() + slow


def forget():
    """The odometry is set to 0: no way back from here on."""
    global _way
    way = cut("cut")
    if way:
        way.over.wait(2.0)
    _way = None


def faster(speed):
    """A new speed for the way that runs, not an end of it."""
    way = running()
    if way and speed < 0:
        way = cut("cut")
        way.over.wait(3.0)
        return way.result() + '\nIt was ended because of the minus: a way has no reverse. To go back: robot_drive(steps="back 0.5").'
    if way:
        way.speed = max(SLOW, min(abs(speed), FAST))
        time.sleep(0.1)
        return "The drive goes on at {:g} m/s{}: {}. It still ends at the same place.".format(
            min(way.speed, way.most), " (not faster, it would lose the way)" if way.speed > way.most else " (not slower, a real car can stand still below that)" if abs(speed) < SLOW else "", way.going())

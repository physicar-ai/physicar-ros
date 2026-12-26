#!/usr/bin/env python3
#
# SPDX-License-Identifier: LicenseRef-PhysiCar-Community-1.0
# Copyright (c) 2026 AI Castle Inc.
# Licensed under the PhysiCar Community License 1.0 (see LICENSE).

"""
State Manager - Unified ROS2 state subscription and streaming.

Provides both one-shot reads and SSE streaming for all robot state.
"""

import asyncio
import io
import json
import math
import threading
import time
from dataclasses import dataclass, field
from typing import Any, AsyncGenerator, Callable, Dict, List, Optional, Tuple

from rclpy.qos import QoSProfile, ReliabilityPolicy, HistoryPolicy

# ROS message types
from nav_msgs.msg import Odometry
from sensor_msgs.msg import BatteryState, Imu, LaserScan, CompressedImage, JointState, Joy
from std_msgs.msg import Float64


try:
    from PIL import Image, ImageEnhance
    PIL_AVAILABLE = True
except ImportError:
    PIL_AVAILABLE = False

from physicar_webserver.sim import is_sim_mode


# =============================================================================
# Data Classes
# =============================================================================

@dataclass
class TopicConfig:
    """Configuration for a ROS topic subscription."""
    topic: str
    msg_type: type
    qos: QoSProfile
    processor: Optional[Callable[[Any], dict]] = None  # msg -> dict


@dataclass
class StateBuffer:
    """Thread-safe buffer for state data with condition notification.

    Supports lazy processing: callbacks store only the raw message
    (update_raw), and dict conversion happens on first read via
    _ensure_processed().  This avoids wasting CPU on high-frequency
    topics when no client is reading.
    """
    data: Optional[dict] = None
    raw_msg: Optional[Any] = None
    seq: int = 0
    _data_seq: int = -1  # seq at which data was last computed
    last_ts: float = 0.0  # monotonic time of last update; 0 = never
    since: float = 0.0  # monotonic time of the subscription
    processor: Optional[Callable[[Any], dict]] = None
    lock: threading.Lock = field(default_factory=threading.Lock)
    condition: threading.Condition = field(default=None)
    
    def __post_init__(self):
        if self.condition is None:
            self.condition = threading.Condition(self.lock)
    
    def update(self, data: dict, raw_msg: Any = None):
        """Update buffer with pre-processed data and notify waiters."""
        with self.condition:
            self.data = data
            self.raw_msg = raw_msg
            self.seq += 1
            self._data_seq = self.seq
            self.last_ts = time.monotonic()
            self.condition.notify_all()

    def update_raw(self, raw_msg: Any):
        """Store raw message without processing. Dict computed lazily on read."""
        with self.condition:
            self.raw_msg = raw_msg
            self.seq += 1
            self.last_ts = time.monotonic()
            self.condition.notify_all()

    def _ensure_processed(self):
        """Compute data from raw_msg if stale. Must be called with lock held."""
        if self._data_seq != self.seq and self.processor and self.raw_msg is not None:
            self.data = self.processor(self.raw_msg)
            self._data_seq = self.seq

    def get(self) -> Optional[dict]:
        """Get current processed data (non-blocking, lazy)."""
        with self.lock:
            self._ensure_processed()
            return self.data

    def age(self) -> Optional[float]:
        """Seconds since the last update, or None if never updated."""
        with self.lock:
            if self.last_ts == 0.0:
                return None
            return time.monotonic() - self.last_ts
    
    def wait(self, last_seq: int, timeout: float = 0.5) -> Tuple[Optional[dict], int]:
        """Wait for new data. Returns (data, new_seq); (None, last_seq) after
        the timeout. A topic that never published (seq 0) waits too: streams
        start with last_seq = -1 and must not spin before the first message."""
        with self.condition:
            if self.seq == last_seq or self.seq == 0:
                self.condition.wait(timeout)
            if self.seq != last_seq and self.seq != 0:
                self._ensure_processed()
                return self.data, self.seq
            return None, last_seq


# =============================================================================
# QoS Profiles
# =============================================================================

QOS_SENSOR_BEST_EFFORT = QoSProfile(
    reliability=ReliabilityPolicy.BEST_EFFORT,
    history=HistoryPolicy.KEEP_LAST,
    depth=1,
)

QOS_RELIABLE = QoSProfile(
    reliability=ReliabilityPolicy.RELIABLE,
    history=HistoryPolicy.KEEP_LAST,
    depth=10,
)


# =============================================================================
# Message Processors
# =============================================================================

def process_odometry(msg: Odometry) -> dict:
    """Process Odometry message to dict."""
    pos = msg.pose.pose.position
    ori = msg.pose.pose.orientation
    lin = msg.twist.twist.linear
    ang = msg.twist.twist.angular
    
    # Convert quaternion to yaw (simplified)
    siny_cosp = 2.0 * (ori.w * ori.z + ori.x * ori.y)
    cosy_cosp = 1.0 - 2.0 * (ori.y * ori.y + ori.z * ori.z)
    yaw = math.atan2(siny_cosp, cosy_cosp)
    
    return {
        "position": {
            "x": round(pos.x, 4),
            "y": round(pos.y, 4),
            "z": round(pos.z, 4),
        },
        "orientation": {
            "yaw": round(math.degrees(yaw), 2),
            "quaternion": {
                "x": round(ori.x, 4),
                "y": round(ori.y, 4),
                "z": round(ori.z, 4),
                "w": round(ori.w, 4),
            }
        },
        "velocity": {
            "linear": round(lin.x, 4),
            "angular": round(ang.z, 4),
        },
        "frame_id": msg.header.frame_id,
    }


def process_battery(msg: BatteryState) -> dict:
    """Process BatteryState message to dict."""
    return {
        "voltage": round(msg.voltage, 2),
        "percentage": round(msg.percentage * 100, 1) if msg.percentage >= 0 else None,
        "current": round(msg.current, 3) if not math.isnan(msg.current) else None,
        "charging": msg.power_supply_status == BatteryState.POWER_SUPPLY_STATUS_CHARGING,
        "present": msg.present,
    }


def process_imu(msg: Imu) -> dict:
    """Process Imu message to dict."""
    return {
        "acceleration": {
            "x": round(msg.linear_acceleration.x, 4),
            "y": round(msg.linear_acceleration.y, 4),
            "z": round(msg.linear_acceleration.z, 4),
        },
        "gyro": {
            "x": round(msg.angular_velocity.x, 4),
            "y": round(msg.angular_velocity.y, 4),
            "z": round(msg.angular_velocity.z, 4),
        },
        "orientation": {
            "x": round(msg.orientation.x, 4),
            "y": round(msg.orientation.y, 4),
            "z": round(msg.orientation.z, 4),
            "w": round(msg.orientation.w, 4),
        },
    }


def process_joints(msg: JointState) -> dict:
    """Process JointState message to dict."""
    joints = {}
    for i, name in enumerate(msg.name):
        joints[name] = {
            "position": round(msg.position[i], 4) if i < len(msg.position) else None,
            "velocity": round(msg.velocity[i], 4) if i < len(msg.velocity) else None,
            "effort": round(msg.effort[i], 4) if i < len(msg.effort) else None,
        }
    return {
        "joints": joints,
        "timestamp": msg.header.stamp.sec + msg.header.stamp.nanosec / 1e9,
    }


def process_laser_scan(msg: LaserScan, step_deg: float = 1.0) -> dict:
    """Process LaserScan message to dict.

    One key per multiple of step_deg (degrees; "0" = straight ahead, + = left):
    the reading of the sample nearest to that angle, within max(0.25°, half
    the sample spacing) — so every multiple the scan covers has a key, "0"
    included, whatever the spacing (the simulator: 720 samples over ±180°; the
    real driver: 359° in steps of 359° / (points - 1)). -180 and 180 are one
    direction, keyed "180": a full scan gives 360 / step keys.

    For invalid readings (inf, nan, out of range), uses the minimum valid value
    from neighboring readings within ±step range. Returns null only if all
    neighbors are also invalid.
    """
    angle_increment_deg = math.degrees(msg.angle_increment)
    angle_min_deg = math.degrees(msg.angle_min)
    num_readings = len(msg.ranges)
    
    def is_valid(r: float) -> bool:
        """Check if a range reading is valid."""
        return math.isfinite(r) and r > msg.range_min and r < msg.range_max
    
    def get_min_in_range(center_idx: int, window_deg: float) -> float | None:
        """Get minimum valid value within ±window_deg around center_idx."""
        window_samples = int(window_deg / angle_increment_deg) + 1
        min_val = None
        
        for offset in range(-window_samples, window_samples + 1):
            idx = center_idx + offset
            if 0 <= idx < num_readings:
                r = msg.ranges[idx]
                if is_valid(r):
                    if min_val is None or r < min_val:
                        min_val = r
        return min_val
    
    # For each multiple k * step_deg, the nearest sample. A fixed 0.25° window
    # missed multiples that fall between two samples (the simulator's 0.50070°
    # spacing put the two samples next to 0° at ±0.2503°: no "0" key); half the
    # spacing always holds the nearer of the two. The search goes multiple by
    # multiple, so a step finer than the spacing (the App's 0.5) misses none.
    tol = max(0.25, abs(angle_increment_deg) / 2 + 1e-6)
    turn = 360.0 / step_deg
    per_turn = round(turn) if abs(turn - round(turn)) < 1e-9 else 0   # 0: 360 is no multiple of step
    nearest = {}                          # k (angle = k * step) -> (offset, sample index)
    if num_readings and angle_increment_deg and math.isfinite(angle_increment_deg) and math.isfinite(angle_min_deg):
        ends = (angle_min_deg, angle_min_deg + (num_readings - 1) * angle_increment_deg)
        for k in range(math.ceil((min(ends) - tol) / step_deg), math.floor((max(ends) + tol) / step_deg) + 1):
            angle_deg = k * step_deg
            j = round((angle_deg - angle_min_deg) / angle_increment_deg)
            best = None
            for i in (j - 1, j, j + 1):
                if 0 <= i < num_readings:
                    off = abs(angle_min_deg + i * angle_increment_deg - angle_deg)
                    if off <= tol and (best is None or off < best[0]):
                        best = (off, i)
            if best is None:
                continue
            kc = k
            if per_turn:   # one key per direction: the angle in (-180, 180] (-180 is "180")
                kc += per_turn * ((per_turn - 2 * k) // (2 * per_turn))
            if kc not in nearest or best[0] < nearest[kc][0]:
                nearest[kc] = best

    ranges_dict = {}
    for k in sorted(nearest):
        i = nearest[k][1]
        angle_key = k * step_deg
        if angle_key == int(angle_key):
            angle_str = str(int(angle_key))
        else:
            angle_str = f"{angle_key:.1f}"

        r = msg.ranges[i]
        if is_valid(r):
            ranges_dict[angle_str] = round(r, 3)
        else:
            # Invalid reading: use minimum from neighbors within ±step/2 range
            min_neighbor = get_min_in_range(i, step_deg / 2)
            if min_neighbor is not None:
                ranges_dict[angle_str] = round(min_neighbor, 3)
            else:
                ranges_dict[angle_str] = None

    return {
        "step": step_deg,
        "count": len(ranges_dict),
        "range_min": round(msg.range_min, 3),
        "range_max": round(msg.range_max, 3),
        "ranges": ranges_dict,
        "meta": {
            "units": {"angle": "deg", "range": "m"},
            "orientation": {"0": "front", "90": "left", "-90": "right", "180": "rear"},
        },
    }


def process_float64(msg: Float64) -> dict:
    """Process Float64 message to dict."""
    return {"value": round(msg.data, 4)}


def process_joy(msg: Joy) -> dict:
    """Process Joy message to dict.

    Used by the joystick mapping UI to show what the user is pressing
    in real time so they can identify axis/button indexes.  Buttons are
    rounded to int (joy_node always sends 0/1 but the field is float-ish).
    """
    return {
        "axes": [round(float(a), 4) for a in msg.axes],
        "buttons": [int(b) for b in msg.buttons],
        "timestamp": msg.header.stamp.sec + msg.header.stamp.nanosec / 1e9,
    }

# =============================================================================
# Topic Configurations
# =============================================================================

TOPIC_CONFIGS: Dict[str, TopicConfig] = {
    "odom": TopicConfig(
        topic="/odom",
        msg_type=Odometry,
        qos=QOS_SENSOR_BEST_EFFORT,
        processor=process_odometry,
    ),
    "battery": TopicConfig(
        topic="/battery_state",
        msg_type=BatteryState,
        qos=QOS_RELIABLE,
        processor=process_battery,
    ),
    "imu": TopicConfig(
        topic="/imu",
        msg_type=Imu,
        qos=QOS_SENSOR_BEST_EFFORT,
        processor=process_imu,
    ),
    "joints": TopicConfig(
        topic="/joint_states",
        msg_type=JointState,
        qos=QOS_RELIABLE,
        processor=process_joints,
    ),
    "lidar": TopicConfig(
        topic="/scan_filtered",
        msg_type=LaserScan,
        qos=QOS_SENSOR_BEST_EFFORT,
        processor=lambda msg: process_laser_scan(msg, 1.0),
    ),
    "camera_pan": TopicConfig(
        topic="/camera/pan",
        msg_type=Float64,
        qos=QOS_RELIABLE,
        processor=process_float64,
    ),
    "camera_tilt": TopicConfig(
        topic="/camera/tilt",
        msg_type=Float64,
        qos=QOS_RELIABLE,
        processor=process_float64,
    ),
    "joy": TopicConfig(
        topic="/joy",
        msg_type=Joy,
        # joy_node publishes RELIABLE; match it so messages actually arrive.
        qos=QOS_RELIABLE,
        processor=process_joy,
    ),
}


# A sensor of the real robot that has sent nothing for this long counts as
# absent: a program that asks again and again must not drive on with an old
# photo, scan or position. The driver, too, stops 1 s after the last speed.
SENSOR_TIMEOUT = 1.0
# What a value needs, besides the camera's picture. The place in /odom comes
# from the LiDAR: without scans it stands still while the robot drives.
SENSOR_NEEDS = {"lidar": ("lidar",), "imu": ("imu",), "odom": ("odom", "lidar")}
# A topic is subscribed to when it is first asked for, not at the start: every
# message costs processor time, read or not. That first question waits this
# long for the first message (the battery is sent once a second), later ones never.
FIRST_MESSAGE = 1.5


# =============================================================================
# StateManager
# =============================================================================

class StateManager:
    """
    Unified state manager for all ROS2 sensor data.
    
    Provides:
    - One-shot reads via get_once()
    - SSE streaming via stream_sse()
    - WebSocket streaming via stream_ws()
    """
    
    _instance: Optional['StateManager'] = None
    _lock = threading.Lock()
    
    def __new__(cls):
        with cls._lock:
            if cls._instance is None:
                cls._instance = super().__new__(cls)
                cls._instance._initialized = False
            return cls._instance
    
    def __init__(self):
        if self._initialized:
            return
        
        self._initialized = True
        self._node = None
        self._subscriptions: Dict[str, Any] = {}
        self._buffers: Dict[str, StateBuffer] = {}
        
        # Special buffer for camera (bytes, not dict)
        self._camera_buffer = StateBuffer()
        self._camera_subscription = None
        self._camera_param_client = None   # see _get_camera_resolution
        self._camera_param_lock = threading.Lock()
        # one subscription per topic: first reads can come from several
        # worker threads at once (GET /states one-shot runs in the pool)
        self._sub_lock = threading.Lock()

        
        # Published command state (what we sent, not subscribed)
        self._cmd_state = {
            "speed": 0.0,
            "steering": 0.0,
            "pan": 0.0,
            "tilt": 0.0,
            "speed_seq": 0,      # speed commands so far, from whomever: a program that sees more than its own has been overruled, by a Stop too
        }
        self._cmd_lock = threading.Lock()

        # MyApp (:5000) liveness — fed by the port watcher task, streamed to
        # clients as the "myapp" key so pages react to death by push, not by
        # polling the app themselves. "id" names the listener (its socket's
        # inode): a program that takes the port over from another changes it
        # without ever showing the port down.
        self._myapp_up: Optional[bool] = None
        self._myapp_id: Optional[int] = None
        self._myapp_seq = 0

    def update_myapp_state(self, listener: Optional[int]):
        up = listener is not None
        if up != self._myapp_up or listener != self._myapp_id:
            self._myapp_up, self._myapp_id = up, listener
            self._myapp_seq += 1
    
    def init(self, node) -> bool:
        """Initialize with ROS2 node."""
        if self._node is not None:
            return True
        
        self._node = node
        
        # Create buffers for all configured topics
        for key in TOPIC_CONFIGS:
            self._buffers[key] = StateBuffer()
        
        self._node.get_logger().info('[StateManager] Initialized')
        return True
    
    @staticmethod
    def _silent(buffer: Optional[StateBuffer]) -> bool:
        """Has this sensor stopped sending? Never in the simulator: a paused world
        sends nothing, and its last picture still shows how things are."""
        old = buffer is None or time.monotonic() - buffer.last_ts > SENSOR_TIMEOUT
        return old and not is_sim_mode()

    def _ensure_subscription(self, key: str) -> bool:
        """Ensure subscription exists for a topic (lazy initialization)."""
        if key in self._subscriptions:
            return True
        with self._sub_lock:
            return self._ensure_subscription_locked(key)

    def _ensure_subscription_locked(self, key: str) -> bool:
        if key in self._subscriptions:
            return True
        
        if self._node is None:
            return False
        
        config = TOPIC_CONFIGS.get(key)
        if config is None:
            return False
        
        buffer = self._buffers[key]
        buffer.processor = config.processor

        def callback(msg):
            buffer.update_raw(msg)
        
        buffer.since = time.monotonic()
        self._subscriptions[key] = self._node.create_subscription(
            config.msg_type,
            config.topic,
            callback,
            config.qos,
        )
        
        self._node.get_logger().info(f'[StateManager] Subscribed to {config.topic}')
        return True
    
    def _ensure_camera_subscription(self) -> bool:
        """Ensure camera subscription exists."""
        if self._camera_subscription is not None:
            return True
        with self._sub_lock:
            return self._ensure_camera_subscription_locked()

    def _ensure_camera_subscription_locked(self) -> bool:
        if self._camera_subscription is not None:
            return True
        
        if self._node is None:
            return False
        
        qos = QoSProfile(
            reliability=ReliabilityPolicy.BEST_EFFORT,
            history=HistoryPolicy.KEEP_LAST,
            depth=1,
        )
        
        def callback(msg: CompressedImage):
            self._camera_buffer.update({"format": msg.format}, bytes(msg.data))
        
        self._camera_buffer.since = time.monotonic()
        self._camera_subscription = self._node.create_subscription(
            CompressedImage,
            '/camera/image_raw/compressed',
            callback,
            qos,
        )
        
        self._node.get_logger().info('[StateManager] Subscribed to camera')
        return True
    
    # -------------------------------------------------------------------------
    # Command State (what we published)
    # -------------------------------------------------------------------------
    
    def update_cmd_state(self, **kwargs):
        """Update published command state."""
        with self._cmd_lock:
            for key, value in kwargs.items():
                if key in self._cmd_state:
                    self._cmd_state[key] = value
    
    def get_cmd_state(self) -> dict:
        """Get current command state."""
        with self._cmd_lock:
            return self._cmd_state.copy()
    
    # -------------------------------------------------------------------------
    # One-Shot Reads
    # -------------------------------------------------------------------------
    
    async def first_message(self, *keys: str):
        """Before get_once(): give these topics, if nobody has asked for them
        before, the time for their first message (see FIRST_MESSAGE)."""
        needed = {need for key in keys for need in SENSOR_NEEDS.get(key, (key,))}
        buffers = [self._buffers[key] for key in needed if self._ensure_subscription(key)]
        while any(b.seq == 0 and time.monotonic() - b.since < FIRST_MESSAGE for b in buffers):
            await asyncio.sleep(0.02)

    def get_once(self, key: str, **kwargs) -> Optional[dict]:
        """Get current state for a resource (non-blocking)."""
        if key == "camera":
            # Return camera info, not image
            return self._get_camera_info()
        
        if key == "speed":
            return self.get_cmd_state()["speed"]
        
        if key == "steering":
            return self.get_cmd_state()["steering"]
        
        if key == "calibration":
            # Calibration needs service call, handled separately
            return None
        
        needs = SENSOR_NEEDS.get(key, ())
        for need in needs:
            self._ensure_subscription(need)
        if any(self._silent(self._buffers.get(need)) for need in needs):
            return None

        if key == "lidar":
            # Special handling for step parameter
            step = kwargs.get("step", 1.0)
            self._ensure_subscription("lidar")
            buffer = self._buffers.get("lidar")
            if buffer and buffer.raw_msg:
                return process_laser_scan(buffer.raw_msg, step)
            return None
        
        # Standard topic subscriptions
        self._ensure_subscription(key)
        buffer = self._buffers.get(key)
        return buffer.get() if buffer else None

    def buffer_age(self, key: str) -> Optional[float]:
        """Seconds since the last message on `key`, or None if never seen.

        Used for liveness checks (e.g. is the joystick still connected:
        is /joy publishing within the last ~1s?) without keeping an SSE
        consumer alive.
        """
        self._ensure_subscription(key)
        buffer = self._buffers.get(key)
        if buffer is None:
            return None
        return buffer.age()

    def get_all_states(self) -> dict:
        """Get all states from all configured topics."""
        result = {}
        
        # 1. Command state (speed, steering, pan, tilt)
        cmd = self.get_cmd_state()
        result["cmd"] = cmd
        
        # 2. All configured topics
        for key in TOPIC_CONFIGS:
            data = self.get_once(key)
            if data is not None:
                result[key] = data
        
        # 3. Camera info (not image)
        result["camera"] = self._get_camera_info()
        
        return result
    
    def _get_camera_info(self) -> dict:
        """Get camera info."""
        self._ensure_camera_subscription()
        cmd = self.get_cmd_state()
        has_frame = self._camera_buffer.raw_msg is not None and not self._silent(self._camera_buffer)
        
        # Get resolution from ROS camera node parameters (cached)
        resolution = self._get_camera_resolution()
        
        return {
            "status": "streaming" if has_frame else "no_frame",
            "pan": cmd["pan"],
            "tilt": cmd["tilt"],
            "topic": "/camera/image_raw/compressed",
            "resolution": resolution,
        }
    
    def _get_camera_resolution(self) -> str:
        """Size of the published pictures, from the camera node's parameters."""
        if not hasattr(self, '_cached_resolution'):
            self._cached_resolution = None
        
        if self._cached_resolution:
            return self._cached_resolution
        
        try:
            # Try to get parameters from camera node. One client for the life
            # of the node (a new one per call was never destroyed). Once the
            # service was found absent (the simulator has none), later calls
            # only check whether it has appeared since, without waiting.
            from rcl_interfaces.srv import GetParameters
            with self._camera_param_lock:
                client = getattr(self, '_camera_param_client', None)
                if client is None:
                    client = self._node.create_client(
                        GetParameters, '/camera/get_parameters')
                    self._camera_param_client = client
                    ready = client.wait_for_service(timeout_sec=0.5)
                else:
                    ready = client.service_is_ready()
            if ready:
                request = GetParameters.Request()
                request.names = ['undistort.out_width', 'undistort.out_height']
                future = client.call_async(request)
                
                # Wait with timeout
                import time
                start = time.time()
                while not future.done() and time.time() - start < 0.5:
                    time.sleep(0.01)
                
                if future.done():
                    result = future.result()
                    if len(result.values) >= 2:
                        width = result.values[0].integer_value
                        height = result.values[1].integer_value
                        if width > 0 and height > 0:
                            self._cached_resolution = f"{width}x{height}"
                            return self._cached_resolution
        except Exception:
            pass
        
        # The simulator has no camera node: its pictures have the same size
        return "480x360"
    
    # -------------------------------------------------------------------------
    # Camera Image
    # -------------------------------------------------------------------------
    
    def _sim_brightness(self) -> float:
        """Sim scene brightness factor (TTL-cached; 1.0 off-sim/unavailable).

        The gz sensor render scene ignores runtime light changes, so the sim
        exposes one brightness factor and the camera frames are scaled here —
        instant, and identical to what the web viewer shows (it scales its
        lights by the same factor; shadows are off in the sim worlds, so
        pixel scaling is visually equivalent).
        """
        now = time.time()
        if now - getattr(self, "_sim_bright_ts", 0.0) > 2.0:
            self._sim_bright_ts = now
            try:
                import os
                import urllib.request
                # PHYSICAR_SIM_API: the simulator's API base (the simulator container's
                # address, set by the sim boot script; the default only applies on the
                # real robot, where the call just fails fast).
                sim_api = os.environ.get("PHYSICAR_SIM_API", "http://127.0.0.1:9003").rstrip("/")
                with urllib.request.urlopen(
                        sim_api + "/brightness", timeout=0.3) as r:
                    v = float(json.loads(r.read()).get("value", 1.0))
                self._sim_bright = min(2.0, max(0.2, v))
            except Exception:
                self._sim_bright = 1.0    # real robot / sim api down
        return getattr(self, "_sim_bright", 1.0)

    def get_camera_image(self, width: Optional[int] = None, height: Optional[int] = None) -> Optional[bytes]:
        """Get camera image (optionally resized / brightness-adjusted)."""
        self._ensure_camera_subscription()
        if self._camera_buffer.seq == 0:   # see FIRST_MESSAGE
            self.wait_camera_frame(-1, self._camera_buffer.since + FIRST_MESSAGE - time.monotonic())
        
        with self._camera_buffer.lock:
            raw = self._camera_buffer.raw_msg
        
        if raw is None or self._silent(self._camera_buffer):
            return None
        
        if width is None and height is None and abs(self._sim_brightness() - 1.0) < 0.01:
            return raw
        
        return self._resize_jpeg(raw, width, height)
    
    def wait_camera_frame(self, last_seq: int, timeout: float = 0.1) -> Tuple[Optional[bytes], int]:
        """Wait for new camera frame."""
        self._ensure_camera_subscription()
        
        with self._camera_buffer.condition:
            # seq 0 = no frame yet: wait as well (see StateBuffer.wait)
            if self._camera_buffer.seq in (last_seq, 0):
                self._camera_buffer.condition.wait(timeout)
            
            if self._camera_buffer.seq not in (last_seq, 0):
                return self._camera_buffer.raw_msg, self._camera_buffer.seq
            return None, last_seq
    
    def _resize_jpeg(self, jpeg_data: bytes, width: Optional[int], height: Optional[int]) -> bytes:
        """Resize (aspect-preserved, width priority) and/or brightness-adjust."""
        f = self._sim_brightness()
        needs_brightness = abs(f - 1.0) >= 0.01
        if not PIL_AVAILABLE or (width is None and height is None and not needs_brightness):
            return jpeg_data
        
        try:
            img = Image.open(io.BytesIO(jpeg_data))
            orig_w, orig_h = img.size
            
            if width or height:
                # width has priority, aspect ratio preserved
                if width:
                    new_w = width
                    new_h = int(orig_h * width / orig_w)
                else:
                    new_h = height
                    new_w = int(orig_w * height / orig_h)
                
                # Don't upscale — only downscale
                if new_w < orig_w and new_h < orig_h:
                    img = img.resize((new_w, new_h), Image.Resampling.BILINEAR)
                elif not needs_brightness:
                    return jpeg_data
            
            if needs_brightness:
                img = ImageEnhance.Brightness(img.convert("RGB")).enhance(f)
            output = io.BytesIO()
            img.save(output, format='JPEG', quality=80, optimize=False)
            return output.getvalue()
        except Exception:
            return jpeg_data
    
    # -------------------------------------------------------------------------
    # SSE Streaming
    # -------------------------------------------------------------------------
    
    async def stream_sse(self, key: str, **kwargs) -> AsyncGenerator[str, None]:
        """Generate SSE stream for a resource."""
        loop = asyncio.get_running_loop()
        last_seq = -1
        first_msg = True
        
        if key == "lidar":
            step = kwargs.get("step", 1.0)
            self._ensure_subscription("lidar")
            buffer = self._buffers["lidar"]
            
            while True:
                msg, new_seq = await loop.run_in_executor(
                    None, buffer.wait, last_seq, 0.5
                )
                
                if msg is None:
                    yield "event: keepalive\ndata: {}\n\n"
                    continue
                
                last_seq = new_seq
                
                # Use cached data for default step, reprocess only for custom step
                if step == 1.0:
                    data = msg
                else:
                    with buffer.lock:
                        raw_msg = buffer.raw_msg
                    if raw_msg is None:
                        continue
                    data = process_laser_scan(raw_msg, step)
                
                if first_msg:
                    first_msg = False
                yield f"data: {json.dumps(data)}\n\n"
            return
        
        # Standard topics
        self._ensure_subscription(key)
        buffer = self._buffers.get(key)
        
        if buffer is None:
            yield f"event: error\ndata: {{\"error\": \"Unknown resource: {key}\"}}\n\n"
            return
        
        while True:
            data, new_seq = await loop.run_in_executor(
                None, buffer.wait, last_seq, 0.5
            )
            
            if data is None:
                yield "event: keepalive\ndata: {}\n\n"
                continue
            
            last_seq = new_seq
            yield f"data: {json.dumps(data)}\n\n"
    
    async def stream_all_sse(self, include: Optional[List[str]] = None) -> AsyncGenerator[str, None]:
        """
        Generate SSE stream for multiple states combined.
        
        Args:
            include: List of keys to include. Default: ["cmd", "odom", "battery"]
                     Available: cmd, odom, battery, imu, joints, camera_pan, camera_tilt
                     (lidar excluded by default - too heavy)
        """
        # Default lightweight set
        if include is None:
            include = ["cmd", "odom", "battery"]
        
        # Ensure subscriptions ("cmd" and "myapp" are not ROS topics)
        for key in include:
            if key not in ("cmd", "myapp"):
                self._ensure_subscription(key)
        
        last_seqs = {key: -1 for key in include}
        
        while True:
            result = {}
            changed = False
            
            # Collect current state for each included key
            for key in include:
                if key == "cmd":
                    result["cmd"] = self.get_cmd_state()
                    changed = True  # cmd always included
                elif key == "myapp":
                    if self._myapp_seq != last_seqs[key]:
                        last_seqs[key] = self._myapp_seq
                        changed = True
                    if self._myapp_up is not None:
                        result["myapp"] = {"up": self._myapp_up, "id": self._myapp_id}
                else:
                    buffer = self._buffers.get(key)
                    if buffer:
                        with buffer.lock:
                            if buffer.seq != last_seqs[key]:
                                last_seqs[key] = buffer.seq
                                changed = True
                                buffer._ensure_processed()
                            if buffer.data is not None and not (key in SENSOR_NEEDS and self._silent(buffer)):
                                result[key] = buffer.data
            
            if changed and result:
                yield f"data: {json.dumps(result)}\n\n"
            
            # Wait a bit before next poll
            await asyncio.sleep(0.05)  # 20Hz max
    async def stream_camera_mjpeg(
        self, 
        width: Optional[int] = None, 
        height: Optional[int] = None
    ) -> AsyncGenerator[bytes, None]:
        """Generate MJPEG stream."""
        loop = asyncio.get_running_loop()
        last_seq = -1
        
        while True:
            frame, new_seq = await loop.run_in_executor(
                None, self.wait_camera_frame, last_seq, 0.1
            )
            
            if frame is None:
                continue
            
            last_seq = new_seq
            
            # also without a size: the simulator's brightness
            frame = await loop.run_in_executor(
                None, self._resize_jpeg, frame, width, height
            )
            
            if frame:
                yield b"--frame\r\n"
                yield b"Content-Type: image/jpeg\r\n"
                yield f"Content-Length: {len(frame)}\r\n\r\n".encode()
                yield frame
                yield b"\r\n"

    async def stream_cmd_state_sse(self, key: str) -> AsyncGenerator[str, None]:
        """
        Generate SSE stream for command state (pan, tilt).
        Uses polling since cmd_state doesn't have topic subscription.
        """
        last_value = None
        
        while True:
            await asyncio.sleep(0.1)  # 10Hz polling
            
            current = self.get_cmd_state().get(key)
            if current != last_value:
                last_value = current
                yield f"data: {current}\n\n"


# Singleton instance
state_manager = StateManager()


def get_state_manager() -> StateManager:
    """Get the singleton StateManager instance."""
    return state_manager

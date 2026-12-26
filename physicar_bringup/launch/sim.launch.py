#!/usr/bin/env python3
#
# SPDX-License-Identifier: LicenseRef-PhysiCar-Community-1.0
# Copyright (c) 2026 AI Castle Inc.
# Licensed under the PhysiCar Community License 1.0 (see LICENSE).

"""
PhysiCar Simulation Launch File

Gazebo simulation mode — hardware drivers are NOT launched.
The simulator is the robot's virtual hardware: it runs Gazebo in its own
container and, like the real robot's hardware, provides the sensor, drive and
compressed camera topics over ROS — this launch equals real.launch.py minus drivers.

Compared to real.launch.py, the following are EXCLUDED:
  - physicar_driver (serial/Yahboom board)
  - physicar_camera (libcamera)
  - physicar_lidar (serial LiDAR)
  - setup_audio (no audio hardware)

The following run identically to the real robot:
  - robot_state_publisher (TF from URDF)
  - scan_filter (/scan → /scan_filtered)
  - laser_odom (LiDAR-based /odom/laser — Point-to-Line ICP)
  - ekf_filter_node (/odom/laser + IMU → /odom + TF)
  - webserver_node (REST API on port 8000)

Provided by the simulator (in place of physicar_driver, the camera and the LiDAR):
  - takes /speed, /steering and /cmd_vel as the real driver does and drives
    the car in Gazebo; nothing is published on /cmd_vel
  - /joint_states, /imu and /scan
  - /battery_state (always full: 8.4V, 100%, 1Hz)
  - /camera/image_raw/compressed and /camera/camera_info

Audio in SIM: the web server sends the play commands to the browser (SSE
/audio/events), the 3D view plays them.

Topic parity — ALL topics available in both real and SIM modes:
  /speed, /steering, /camera/pan, /camera/tilt,
  /imu, /camera/image_raw/compressed, /camera/camera_info, /scan, /scan_filtered,
  /odom, /clock, /joint_states, /battery_state
"""

import os
import sys
import tempfile

from ament_index_python.packages import (
    PackageNotFoundError,
    get_package_prefix,
    get_package_share_directory,
)
from launch import LaunchDescription
from launch.actions import ExecuteProcess, TimerAction
from launch.substitutions import Command
from launch_ros.actions import Node
from launch_ros.parameter_descriptions import ParameterValue

# The launch writes a parameter file for each node, and a node that is started again needs it again. In memory: without room on
# the disk none could be written and no program of the robot would start.
tempfile.tempdir = '/dev/shm'


def _have_executable(package, executable):
    """True when `ros2 launch` will be able to resolve package/executable."""
    try:
        prefix = get_package_prefix(package)
    except PackageNotFoundError:
        return False
    return os.access(os.path.join(prefix, 'lib', package, executable), os.X_OK)


def generate_launch_description():
    # Package directories
    pkg_description = get_package_share_directory('physicar_description')

    # URDF file — use the per-generation file (<generation>.urdf.xacro) if present, else fall back to gen 1.
    # The gen-1 filename doubles as the generation key (physicar), so it matches the default path naturally.
    _gen = os.environ.get('PHYSICAR_GENERATION', 'physicar')
    urdf_file = os.path.join(pkg_description, 'urdf', f'{_gen}.urdf.xacro')
    if not os.path.exists(urdf_file):
        urdf_file = os.path.join(pkg_description, 'urdf', 'physicar.urdf.xacro')

    # ── Robot Description (same URDF as real robot) ──
    robot_description = ParameterValue(
        Command(['xacro ', urdf_file]),
        value_type=str
    )

    robot_state_publisher = Node(
        package='robot_state_publisher',
        executable='robot_state_publisher',
        output='screen',
        parameters=[
            {'robot_description': robot_description},
            {'use_sim_time': True}
        ],
        respawn=True,
        respawn_delay=2.0,
    )

    # ── Upper-layer nodes (identical to real.launch.py) ──

    # Scan filter: /scan → /scan_filtered (same as real robot)
    scan_filter = Node(
        package='physicar_bringup',
        executable='scan_filter_node',
        name='scan_filter',
        output='screen',
        parameters=[
            {'input_topic': '/scan'},
            {'output_topic': '/scan_filtered'},
            {'use_sim_time': True},
        ],
        respawn=True,
        respawn_delay=2.0,
    )

    # WebServer Node (REST API, direct access on port 8000)
    # Short stagger only — the UI is unusable until this node serves /app,
    # so it must come up as early as possible.
    webserver_node = TimerAction(
        period=1.0,
        actions=[
            Node(
                package='physicar_webserver',
                executable='webserver_node.py',
                name='webserver',
                output='screen',
                parameters=[{'use_sim_time': False, 'sim_mode': True}],
                additional_env={'PHYSICAR_SIM': '1'},
                respawn=True,
                respawn_delay=2.0,
            )
        ]
    )

    # Laser Odometry → /odom/laser (raw, no TF)
    # Point-to-Line ICP scan matching, helped by the gyro (/imu).
    laser_odom = Node(
        package='physicar_laser_odom',
        executable='laser_odom_node',
        name='laser_odom',
        output='log',
        arguments=['--ros-args', '--log-level', 'warn'],
        parameters=[
            {
                'laser_scan_topic': '/scan_filtered',
                'odom_topic': '/odom/laser',
                'publish_tf': False,
                'base_frame_id': 'base_footprint',
                'odom_frame_id': 'odom',
                'use_sim_time': True,
            },
        ],
        respawn=True,
        respawn_delay=2.0,
    )

    # /odom + TF: carries the last scan's pose on to the present moment with its speed and the gyro (/imu).
    # The node keeps the name it had when robot_localization's ekf_node did this.
    odom_node = Node(
        package='physicar_laser_odom',
        executable='odom_node',
        name='ekf_filter_node',
        output='log',
        parameters=[{'use_sim_time': True}],
        respawn=True,
        respawn_delay=2.0,
    )

    # Topic Watchdog (sim mode)
    # Monitors /odom/laser — if laser_odom gets stuck after a Gazebo world switch
    # (sim time backward jump), kills it so respawn=True restarts it fresh.
    # Started with the others: it notices the jump only when it has seen the old world's time.
    topic_watchdog = Node(
        package='physicar_bringup',
        executable='topic_watchdog_node',
        name='topic_watchdog',
        output='screen',
        parameters=[{'mode': 'sim'}],
        respawn=True,
        respawn_delay=5.0,
    )

    # A missing executable aborts the ENTIRE launch during startup (respawn
    # cannot help — the process never starts), taking the webserver and every
    # healthy node down with it. Typical cause: source updated without a
    # rebuild. Skip missing nodes loudly so the rest of the robot stays up;
    # the boot script detects the gap and rebuilds.
    actions = []
    for pkg, exe, action, label in [
        ('robot_state_publisher', 'robot_state_publisher',
         robot_state_publisher, 'robot_state_publisher'),
        ('physicar_bringup', 'scan_filter_node', scan_filter, 'scan_filter'),
        ('physicar_laser_odom', 'laser_odom_node', laser_odom, 'laser_odom'),
        ('physicar_laser_odom', 'odom_node', odom_node, 'odom'),
        ('physicar_webserver', 'webserver_node.py', webserver_node, 'webserver'),
        ('physicar_bringup', 'topic_watchdog_node',
         topic_watchdog, 'topic_watchdog'),
    ]:
        if _have_executable(pkg, exe):
            actions.append(action)
        else:
            print(f"[sim.launch] SKIPPING {label}: executable '{exe}' not found "
                  f"in package '{pkg}' — run colcon build to restore it",
                  file=sys.stderr)
    # AI chat tool-call server (FastAPI :9004) — a plain process, not a ROS
    # node. respawn makes it effectively immortal: /reload exits on purpose
    # and crashes both come back with a fresh interpreter within a second.
    tools_server_py = '/opt/physicar/src/physicar-ros/physicar_tools/tools_server.py'
    if os.path.isfile(tools_server_py):
        actions.append(ExecuteProcess(
            cmd=['/usr/bin/python3', tools_server_py],
            name='tools_server',
            output='screen',
            respawn=True,
            respawn_delay=1.0,
            additional_env={'PHYSICAR_PROFILE': 'sim'},
        ))
    return LaunchDescription(actions)

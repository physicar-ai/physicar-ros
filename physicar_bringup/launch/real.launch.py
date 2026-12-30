#!/usr/bin/env python3
#
# SPDX-License-Identifier: LicenseRef-PhysiCar-Community-1.0
# Copyright (c) 2026 AI Castle Inc.
# Licensed under the PhysiCar Community License 1.0 (see LICENSE).

"""
PhysiCar Bringup Launch File
Launches all hardware drivers for the real robot
"""

import json
import os
import sys
import tempfile

from ament_index_python.packages import (
    PackageNotFoundError,
    get_package_prefix,
    get_package_share_directory,
)
from launch import LaunchDescription
from launch.actions import (
    DeclareLaunchArgument,
    ExecuteProcess,
    GroupAction,
    OpaqueFunction,
    RegisterEventHandler,
    TimerAction,
)
from launch.conditions import IfCondition
from launch.event_handlers import OnProcessExit, OnProcessIO
from launch.substitutions import Command, LaunchConfiguration
from launch_ros.actions import Node
from launch_ros.parameter_descriptions import ParameterValue

# The launch writes a parameter file for each node, and a node that is started again needs it again. In memory: without room on
# the card none could be written and no program of the robot would start, and the system's daily cleaning of /tmp takes
# old files away (after a jump of the clock all of them look old).
if os.path.isdir('/run/physicar'):
    tempfile.tempdir = '/run/physicar'


def _have_executable(package, executable):
    """True when `ros2 launch` will be able to resolve package/executable."""
    try:
        prefix = get_package_prefix(package)
    except PackageNotFoundError:
        return False
    return os.access(os.path.join(prefix, 'lib', package, executable), os.X_OK)



def generate_launch_description():
    # Package directories
    pkg_bringup = get_package_share_directory('physicar_bringup')
    pkg_description = get_package_share_directory('physicar_description')
    pkg_teleop = get_package_share_directory('physicar_teleop')

    # Config files
    driver_config = os.path.join(pkg_bringup, 'config', 'driver_params.yaml')
    teleop_config = os.path.join(pkg_teleop, 'config', 'joy_mapping.yaml')

    # Scripts directory
    scripts_dir = os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
        'scripts'
    )

    # Sounds directory
    sounds_dir = os.path.join(pkg_bringup, 'sounds')

    # URDF file
    urdf_file = os.path.join(pkg_description, 'urdf', 'physicar.urdf.xacro')

    # Launch arguments (camera/lidar always enabled - hardware required)
    use_camera = LaunchConfiguration('use_camera', default='true')
    use_lidar = LaunchConfiguration('use_lidar', default='true')
    serial_port = LaunchConfiguration('serial_port', default='/dev/yahboom')

    # Declare launch arguments
    declare_use_camera = DeclareLaunchArgument(
        'use_camera',
        default_value='true',
        description='Enable camera driver'
    )

    declare_use_lidar = DeclareLaunchArgument(
        'use_lidar',
        default_value='true',
        description='Enable LiDAR driver'
    )

    declare_serial_port = DeclareLaunchArgument(
        'serial_port',
        default_value='/dev/yahboom',
        description='Serial port for expansion board (set by udev rules)'
    )

    # Robot description from URDF/xacro
    robot_description = ParameterValue(
        Command(['xacro ', urdf_file]),
        value_type=str
    )

    # Robot State Publisher (publishes TF from URDF)
    robot_state_publisher = Node(
        package='robot_state_publisher',
        executable='robot_state_publisher',
        output='screen',
        parameters=[
            {'robot_description': robot_description},
            {'use_sim_time': False}
        ],
        respawn=True,
        respawn_delay=2.0,
    )

    # PhysiCar Base Driver
    physicar_driver = Node(
        package='physicar_bringup',
        executable='physicar_driver_node',
        name='physicar_driver',
        output='screen',
        parameters=[
            driver_config,
            {'serial_port': serial_port}
        ],
        respawn=True,
        respawn_delay=2.0,
    )
    # A driver that is killed (kill -9, out of memory) leaves its last throttle on the PWM hardware:
    # the wheels would turn until the respawned driver is up. Take it off the moment the driver is gone.
    pulses_off = ('/opt/physicar/src/physicar-ros/deploy/real/usr/local/bin/'
                  'physicar-pulses-off.sh')
    driver_gone = RegisterEventHandler(OnProcessExit(
        target_action=physicar_driver,
        on_exit=lambda event, context: [
            ExecuteProcess(cmd=['/bin/bash', pulses_off], name='pulses_off', output='log')],
    ))

    # RPLidar C1 Driver (physicar_lidar, vendored from slamtec rplidar_ros)
    # C1 support requires SDK version > 2.1.4
    rplidar_driver = Node(
        package='physicar_lidar',
        executable='rplidar_node',
        name='rplidar_node',
        output='screen',
        parameters=[driver_config],
        condition=IfCondition(use_lidar),
        respawn=True,
        respawn_delay=2.0,
    )

    # Scan Filter (filters invalid readings for laser odom)
    # Converts inf, nan, out-of-range values to 0 for proper handling
    scan_filter = Node(
        package='physicar_bringup',
        executable='scan_filter_node',
        name='scan_filter',
        output='log',
        parameters=[{
            'input_topic': '/scan',
            'output_topic': '/scan_filtered',
            'range_margin': 0.1,
        }],
        condition=IfCondition(use_lidar),
        respawn=True,
        respawn_delay=2.0,
    )

    # Camera Driver (Raspberry Pi Camera via physicar_camera/libcamera)
    # The camera node corrects, resizes and compresses the picture itself
    #
    # Tuning file: the sensor is a NoIR OV5647 (no IR-cut filter). libcamera
    # cannot tell and would load the IR-cut tuning, whose AWB is pinned to a
    # visible-light colour-temperature curve — under sunlight the IR leak moves
    # the scene's grey point off that curve and the picture stays pink. This
    # tuning keeps the Bayesian AWB (colour-temperature prior, so a single-colour
    # scene such as a red track does not get neutralised away) but lets it leave
    # the curve in the IR direction (transverse_pos 0.5) by as much as the scene
    # evidence demands, on top of the NoIR-calibrated colour matrices. It also
    # turns off the AGC "desaturate" probe (which drops the analogue gain and
    # fills in with 2.5x digital gain for a few frames whenever highlights clip
    # — on this sensor that flashed the shadows purple every time the exposure
    # came down). All of it runs in the ISP: no CPU cost, no restart — it
    # adapts frame by frame.
    camera_tuning = os.path.join(pkg_bringup, 'config', 'ov5647_physicar.json')
    camera_driver = Node(
        package='physicar_camera',
        executable='camera_node',
        name='camera',
        output='screen',
        parameters=[driver_config],
        additional_env={'LIBCAMERA_RPI_TUNING_FILE': camera_tuning},
        remappings=[
            ('~/image_raw', '/camera/image_raw'),
            ('~/camera_info', '/camera/camera_info'),
        ],
        condition=IfCondition(use_camera),
        respawn=True,
        respawn_delay=2.0,
    )

    # Camera: physicar_camera captures 640x480 → undistort+resize → publishes 480x360 image_raw
    # physicar_camera publishes /camera/image_raw/compressed automatically (image_transport standard)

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
            },
        ],
        condition=IfCondition(use_lidar),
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
        condition=IfCondition(use_lidar),
        respawn=True,
        respawn_delay=2.0,
    )

    # Joystick driver (SDL2-based, normalises Xbox/PS/Switch controllers)
    # Reads /dev/input/jsX directly.
    # SDL_JOYSTICK_HIDAPI=0: disable SDL's HIDAPI backend so SDL falls back
    # to the kernel evdev/joystick interface.  The HIDAPI backend mis-parses
    # xpadneo's BLE Xbox controller HID reports (only battery events get
    # through, sticks/buttons silently dropped).  evdev fallback is fine
    # because xpadneo already exposes a standard js0/event device.
    joy_node = Node(
        package='joy',
        executable='joy_node',
        name='joy_node',
        output='log',
        parameters=[{
            # 20Hz autorepeat: joy_node only emits a /joy message when an axis
            # or button *changes*, so if the user holds LB perfectly still the
            # topic goes silent.  Our stale-joy guard (0.5s) would then
            # falsely release the lock.  Forcing 20Hz republish of the held
            # state keeps the lock latched as long as the button is down.
            'autorepeat_rate': 20.0,
            'deadzone': 0.05,
            'sticky_buttons': False,
        }],
        additional_env={'SDL_JOYSTICK_HIDAPI': '0'},
        respawn=True,
        respawn_delay=3.0,
    )

    # Gamepad teleop — translates /joy into /speed, /steering, /camera/{pan,tilt}
    teleop_node = Node(
        package='physicar_teleop',
        executable='joy_teleop_node',
        name='physicar_joy_teleop',
        output='screen',
        parameters=[teleop_config],
        respawn=True,
        respawn_delay=2.0,
    )

    # WebServer Node (REST API). The rear screen and the startup script take its
    # answer for "the robot is ready", so it starts when the driver says that the
    # motor controller is ready (it takes no command before) — or after 18 s,
    # should that line never come.
    webserver = Node(
        package='physicar_webserver',
        executable='webserver_node.py',
        name='webserver',
        output='screen',
        respawn=True,
        respawn_delay=2.0,
    )
    webserver_started = []

    def start_webserver(context):
        if webserver_started:
            return []
        webserver_started.append(True)
        return [webserver]

    def driver_says(event):
        if b'ESC initialization complete' in event.text:
            return [OpaqueFunction(function=start_webserver)]

    webserver_node = GroupAction(scoped=False, actions=[
        RegisterEventHandler(OnProcessIO(
            target_action=physicar_driver, on_stdout=driver_says, on_stderr=driver_says)),
        TimerAction(period=18.0, actions=[OpaqueFunction(function=start_webserver)]),
    ])

    # Topic Watchdog (restart trigger)
    # On stale sensor topic, SIGTERM the responsible node → respawn=True restarts it.
    # Starts monitoring after startup_grace=30s.
    topic_watchdog = TimerAction(
        period=20.0,
        actions=[
            Node(
                package='physicar_bringup',
                executable='topic_watchdog_node',
                name='topic_watchdog',
                output='screen',
                # Disabled: its own subscriptions can starve during the boot
                # discovery burst, so it SIGTERMs healthy nodes ("stale" topics
                # it never matched) in an endless kill loop that also leaves
                # zombie /dev/shm ports behind. respawn=True on each node
                # already covers real crashes.
                parameters=[{'enabled': False, 'startup_grace_sec': 60.0}],
                respawn=True,
                respawn_delay=5.0,
            )
        ]
    )

    # ── System processes (non-ROS) ──

    # USB Audio setup (runs once at startup)
    # Writes /etc/asound.conf (root-owned): the launch runs as the physicar
    # user, so go through sudo like every other root step in physicar.sh.
    setup_audio = ExecuteProcess(
        cmd=['sudo', 'bash', os.path.join(scripts_dir, 'setup_audio.sh')],
        output='screen',
    )

    # Play intro sound — mpv straight to ALSA (the audio system itself is a
    # webserver subsystem now; the boot jingle doesn't need to wait for it),
    # at the master volume, which audio_manager.py keeps in audio.json.
    intro_sound = os.path.join(sounds_dir, 'intro.mp3')

    def play_intro_sound(context):
        try:
            with open('/opt/physicar/userdata/audio.json') as f:
                master = max(0.0, min(1.0, float(json.load(f)['master'])))
        except Exception:   # no file or a broken one: 100 %. An error raised here would end the whole launch.
            master = 1.0
        return [ExecuteProcess(
            cmd=['mpv', '--no-video', '--really-quiet', f'--volume={int(100 * master)}', intro_sound],
            output='log',
        )]

    play_intro = TimerAction(period=20.0, actions=[OpaqueFunction(function=play_intro_sound)])

    # A missing executable aborts the ENTIRE launch during startup (respawn
    # cannot help — the process never starts), taking the webserver and every
    # healthy node down with it. Typical cause: source updated without a
    # rebuild. Skip missing nodes loudly so the rest of the robot stays up;
    # the boot script detects the gap and rebuilds.
    actions = [
        declare_use_camera,
        declare_use_lidar,
        declare_serial_port,
        # System setup (plain scripts — always present in share/)
        setup_audio,
        driver_gone,
    ]
    for pkg, exe, action, label in [
        ('robot_state_publisher', 'robot_state_publisher',
         robot_state_publisher, 'robot_state_publisher'),
        ('physicar_bringup', 'physicar_driver_node',
         physicar_driver, 'physicar_driver'),
        ('physicar_lidar', 'rplidar_node', rplidar_driver, 'rplidar'),
        ('physicar_bringup', 'scan_filter_node', scan_filter, 'scan_filter'),
        ('physicar_camera', 'camera_node', camera_driver, 'camera'),
        ('physicar_laser_odom', 'laser_odom_node', laser_odom, 'laser_odom'),
        ('physicar_laser_odom', 'odom_node', odom_node, 'odom'),
        ('joy', 'joy_node', joy_node, 'joy'),
        ('physicar_teleop', 'joy_teleop_node', teleop_node, 'teleop'),
        ('physicar_webserver', 'webserver_node.py', webserver_node, 'webserver'),
        ('physicar_bringup', 'topic_watchdog_node',
         topic_watchdog, 'topic_watchdog'),
    ]:
        if _have_executable(pkg, exe):
            actions.append(action)
        else:
            print(f"[real.launch] SKIPPING {label}: executable '{exe}' not "
                  f"found in package '{pkg}' — run colcon build to restore it",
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
            additional_env={'PHYSICAR_PROFILE': 'real'},
        ))
    actions.append(play_intro)
    return LaunchDescription(actions)

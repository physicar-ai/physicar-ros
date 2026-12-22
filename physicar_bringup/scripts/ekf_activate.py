#!/usr/bin/env python3
# SPDX-License-Identifier: LicenseRef-PhysiCar-Community-1.0
# Copyright (c) 2026 AICASTLE Inc.
# Licensed under the PhysiCar Community License 1.0 (see LICENSE).
"""Keeps the EKF node (robot_localization ekf_node, /ekf_filter_node) in its running state.

Since robot_localization 3.11 the ekf_node is a lifecycle node: it starts "unconfigured" and publishes nothing
(/odom, the odom TF) until it is configured and activated. Older versions start working by themselves and have no
lifecycle services. This small process, started by the bringup launch next to the EKF, asks the node for its state
every second and sends "configure" / "activate" when it is not active yet — also after every restart of the node
(respawn, the topic watchdog). With an older robot_localization the service never appears and nothing happens.
"""
import time

import rclpy
from lifecycle_msgs.msg import State, Transition
from lifecycle_msgs.srv import ChangeState, GetState

NODE = '/ekf_filter_node'
STEP = {State.PRIMARY_STATE_UNCONFIGURED: Transition.TRANSITION_CONFIGURE,
        State.PRIMARY_STATE_INACTIVE: Transition.TRANSITION_ACTIVATE}


def call(node, client, request, timeout=5.0):
    future = client.call_async(request)
    rclpy.spin_until_future_complete(node, future, timeout_sec=timeout)
    return future.result() if future.done() else None


def main():
    rclpy.init()
    node = rclpy.create_node('ekf_activator')
    get_state = node.create_client(GetState, NODE + '/get_state')
    change_state = node.create_client(ChangeState, NODE + '/change_state')
    try:
        while rclpy.ok():
            step = None
            if get_state.wait_for_service(timeout_sec=1.0) and change_state.service_is_ready():
                state = call(node, get_state, GetState.Request())
                step = STEP.get(state.current_state.id) if state else None
                if step is not None:        # after "configure" look again at once: "activate" follows
                    done = call(node, change_state, ChangeState.Request(transition=Transition(id=step)))
                    node.get_logger().info('%s: %s -> transition %d %s' % (
                        NODE, state.current_state.label, step, 'ok' if done and done.success else 'failed'))
                    if not (done and done.success):
                        step = None         # a refused transition is tried again after the pause, not in a tight loop
            if step is None:
                time.sleep(1.0)             # nothing to do: ask again in a second
    except KeyboardInterrupt:
        pass
    except Exception:
        if rclpy.ok():                  # a real fault. During shutdown the context is gone and rclpy calls fail: the normal end
            raise
    finally:
        node.destroy_node()
        if rclpy.ok():
            rclpy.shutdown()


if __name__ == '__main__':
    main()

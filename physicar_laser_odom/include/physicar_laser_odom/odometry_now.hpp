// SPDX-License-Identifier: LicenseRef-PhysiCar-Community-1.0
// Copyright (c) 2026 AICASTLE Inc.
// Licensed under the PhysiCar Community License 1.0 (see LICENSE).

#pragma once

#include <algorithm>
#include <cmath>

#include "physicar_laser_odom/gyro_turn.hpp"
#include "physicar_laser_odom/scan_matcher.hpp"

namespace physicar {

/// Where the car is right now. The scan matching gives a pose ten times a second, and each one is some 80 ms old when
/// it arrives. From there the car is carried on: turned as the gyro says, moved with the speed of the last scan.
/// No ROS in here, so a recording can be replayed through exactly the code that runs on the robot.
class OdometryNow {
 public:
  Pose2D pose;   ///< in the odometry frame
  Pose2D speed;  ///< in the car's frame [m/s, m/s, rad/s]

  void add_gyro(double t, double rate) { gyro_.add(t, rate); }

  /// Pose and speed from the scan matching; both stand for the moment t [s].
  void add_scan(double t, const Pose2D& scan_pose, const Pose2D& scan_speed) {
    from_ = scan_pose;
    at_ = t;
    speed = going_ = scan_speed;
  }

  void update(double now) {
    // The mean of the last 0.1 s: a single reading of the robot's gyro swings by 0.01 rad/s while the car stands
    if (gyro_.covers(now - 0.1, now)) speed.yaw = (gyro_.turned(now) - gyro_.turned(now - 0.1)) / 0.1;
    const double dt = std::max(now - at_, 0.0);
    // In a gap of the gyro's readings the car is taken to turn as at the last scan
    const double turn = gyro_.covers(at_, now) ? gyro_.turned(now) - gyro_.turned(at_) : going_.yaw * std::min(dt, 0.5);
    const double c = std::cos(0.5 * turn), s = std::sin(0.5 * turn);
    pose = from_.compose(Pose2D{(c * going_.x - s * going_.y) * dt, (s * going_.x + c * going_.y) * dt, turn});
    if (dt > GyroTurn::MEMORY - 0.1) {  // no scan for so long (nothing in reach of the LiDAR): the place stays, the
                                        // gyro still turns it
      from_ = pose;
      at_ = now;
      going_ = Pose2D{};
    }
  }

  /// The clock was set by this much [s]: every remembered moment moves along.
  void shift(double step) {
    gyro_.shift(step);
    at_ += step;
  }

 private:
  GyroTurn gyro_;
  Pose2D from_, going_;  // pose and speed of the last scan
  double at_ = 0;        // and its time
};

}  // namespace physicar

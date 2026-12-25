// SPDX-License-Identifier: LicenseRef-PhysiCar-Community-1.0
// Copyright (c) 2026 AI Castle Inc.
// Licensed under the PhysiCar Community License 1.0 (see LICENSE).

#pragma once

#include <algorithm>
#include <cmath>
#include <utility>
#include <vector>

#include "physicar_laser_odom/gyro_turn.hpp"
#include "physicar_laser_odom/scan_matcher.hpp"

namespace physicar {

/// Where the car is, from one LiDAR scan after the other. No ROS in here, so a recording can be replayed
/// through exactly the code that runs on the robot.
///
///  - A scan is matched against a reference scan that stays the same until the car has moved on. Matching each
///    scan against the one before adds up what every single match is off: on the real kit the heading turned by
///    17° a minute while the car stood still.
///  - The gyro says how far the car turned since the last scan and during this one: that is where the match
///    starts, and it puts the points of a scan taken in a curve right (see scan_to_points).
///  - A match that contradicts the gyro, that few points agree with (the car is being carried, a hand on the LiDAR,
///    the car was put somewhere else) or that no car can have driven is not believed.
class LaserOdometry {
 public:
  ScanMatcher matcher;

  double reference_distance = 0.2;             // meters  ┐ the car has moved on:
  double reference_angle = 10.0 * M_PI / 180;  // radians ┘ this scan becomes the reference
  double min_fitting = 0.3;                    // share of the points that lie on the walls of the reference
  double max_gyro_difference = 3.0 * M_PI / 180;  // radians, turn since the last scan
  double max_turn_change = 20.0 * M_PI / 180;  // radians, the same without the gyro: against the turn before
  double max_speed = 5.0;                      // m/s
  int patience = 3;                            // scans that do not fit before the odometry goes on from a new reference
  double max_gap = 2.0;                        // seconds without a scan, then the car is taken as standing

  // Result of the last add_scan()
  Pose2D pose;       ///< in the odometry frame
  Pose2D speed;      ///< in the car's frame [m/s, m/s, rad/s]
  double stamp = 0;  ///< the moment pose and speed stand for: the middle of the LiDAR's turn [s]
  int lost = 0;      ///< scans in a row that did not fit
  MatchResult match;

  /// Start again at (0, 0, 0) from the first scan taken after this moment [s].
  void reset(double now) {
    pose = speed = Pose2D{};
    lost = 0;
    has_reference_ = false;
    reset_at_ = now;
  }

  /// The clock was set by this much [s]: every remembered moment moves along.
  void shift(double step) {
    gyro_.shift(step);
    stamp += step;
    reset_at_ += step;
  }

  /// Turn rate about the car's vertical axis [rad/s] at time t [s].
  void add_gyro(double t, double rate) { gyro_.add(t, rate); }

  /// @return false when this scan gives no pose: too few points, no usable time, or the first scan after a start.
  bool add_scan(const float* ranges, int count,
                float angle_min, float angle_inc,
                float range_min, float range_max,
                double scan_start, double scan_time, const Pose2D& laser_to_base)
  {
    // A scan taken before the reset can still be on its way. It shows the place the car was taken from: as the
    // reference it would add the whole way between the two places to the odometry, for good.
    if (scan_start <= reset_at_) return false;

    // The LiDAR driver looks at the clock when it asks for a scan and when it gets it. (0: the simulator, a scan is
    // taken in one moment.) A turn that seems to have taken no time: the driver was held up and got a scan that had
    // been waiting, nobody knows for how long; the speed worked out with such a time would be tens of meters per
    // second. A turn that took far too long, or less than nothing: the clock was set in the middle of it.
    if (scan_time != 0 && !(scan_time > 0.02 && scan_time < 0.5)) return false;
    const double now = scan_start + 0.5 * scan_time;
    const double dt = now - stamp;
    const bool follows = has_reference_ && dt > 1e-6 && dt < max_gap;

    // How the car moved while the LiDAR turned: the turn is measured, the speed is that of the last scan
    Pose2D motion = follows ? speed : Pose2D{};
    if (scan_time > 0 && gyro_.covers(scan_start, scan_start + scan_time))
      motion.yaw = (gyro_.turned(scan_start + scan_time) - gyro_.turned(scan_start)) / scan_time;
    auto points = scan_to_points(ranges, count, angle_min, angle_inc, range_min, range_max,
                                 laser_to_base, scan_time, motion);
    if (points.size() < 20) return false;

    if (!has_reference_) {
      set_reference(std::move(points));
      has_reference_ = true;
      stamp = now;
      return false;
    }

    // The match starts where the car was at the last scan, turned as the gyro says. In a gap of the gyro's readings the
    // car is taken to turn as before and the match decides alone.
    const Pose2D last = pose;
    const bool goes_on = follows && lost < patience;
    const bool gyro = gyro_.covers(stamp, now);
    const double turn = gyro ? gyro_.turned(now) - gyro_.turned(stamp) : goes_on ? speed.yaw * dt : 0;
    const Pose2D expected = reference_pose_.inverse().compose(last.compose(Pose2D{0, 0, turn}));
    match = matcher.match(reference_, points, expected, gyro);
    const bool fits = match.fitting >= min_fitting &&
                      std::abs(match.delta.yaw - expected.yaw) < (gyro ? max_gyro_difference : max_turn_change) &&
                      std::hypot(match.delta.x - expected.x, match.delta.y - expected.y) < max_speed * std::max(dt, 0.1);
    if (fits) {
      lost = 0;
      pose = reference_pose_.compose(match.delta);
    } else {
      // For a moment the car goes on as it did and may find back to the reference; after that it is taken as
      // standing. The gyro still turns it.
      ++lost;
      pose = last.compose(goes_on ? Pose2D{speed.x * dt, speed.y * dt, turn} : Pose2D{0, 0, turn});
    }

    // Speed in the car's own frame, along its heading in the middle of the step
    const Pose2D step = last.inverse().compose(pose);
    const double c = std::cos(0.5 * step.yaw), s = std::sin(0.5 * step.yaw);
    speed = follows ? Pose2D{(c * step.x + s * step.y) / dt, (c * step.y - s * step.x) / dt, step.yaw / dt} : Pose2D{};
    stamp = now;

    const Pose2D moved = reference_pose_.inverse().compose(pose);
    if (fits ? std::hypot(moved.x, moved.y) > reference_distance || std::abs(moved.yaw) > reference_angle
             : lost > patience)
      set_reference(std::move(points));
    return true;
  }

 private:
  void set_reference(std::vector<Point2D> points) {
    reference_ = std::move(points);
    reference_pose_ = pose;
  }

  GyroTurn gyro_;
  std::vector<Point2D> reference_;
  Pose2D reference_pose_;
  bool has_reference_ = false;
  double reset_at_ = -1e18;
};

}  // namespace physicar

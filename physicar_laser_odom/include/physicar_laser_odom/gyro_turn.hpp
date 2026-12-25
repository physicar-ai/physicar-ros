// SPDX-License-Identifier: LicenseRef-PhysiCar-Community-1.0
// Copyright (c) 2026 AI Castle Inc.
// Licensed under the PhysiCar Community License 1.0 (see LICENSE).

#pragma once

#include <algorithm>
#include <deque>
#include <iterator>

namespace physicar {

/// How far the car has turned, added up from the gyro's readings of the last minute.
class GyroTurn {
 public:
  static constexpr double MEMORY = 60.0;  // seconds: somebody can stand in front of the LiDAR for a while
  static constexpr double GAP = 0.1;      // seconds; how far the car turned in a longer gap between two readings (there
                                          // are 50 a second) nobody knows

  /// Turn rate about the car's vertical axis [rad/s] at time t [s].
  void add(double t, double rate) {
    if (!readings_.empty() && (t <= readings_.back().t || t > readings_.back().t + GAP)) readings_.clear();
    const double turned = readings_.empty() ? 0 :
        readings_.back().turned + 0.5 * (readings_.back().rate + rate) * (t - readings_.back().t);
    readings_.push_back({t, rate, turned});
    while (readings_.front().t < t - MEMORY) readings_.pop_front();
  }

  /// Do the readings reach over all of the time between two moments? Not in a gap (the motor driver is started again)
  /// and not for a moment after it.
  bool covers(double from, double to) const {
    return !readings_.empty() && readings_.front().t <= from && from <= to && to < readings_.back().t + GAP;
  }

  /// Heading added up by time t [rad]; only the difference between two moments that the readings cover means something.
  /// After the newest reading the car is taken to turn on as it did.
  double turned(double t) const {
    if (readings_.empty()) return 0;
    auto next = std::upper_bound(readings_.begin(), readings_.end(), t,
                                 [](double v, const Reading& r) { return v < r.t; });
    if (next == readings_.begin()) return next->turned;
    const Reading& r = *std::prev(next);
    if (next == readings_.end()) return r.turned + r.rate * (t - r.t);
    return r.turned + (next->turned - r.turned) * (t - r.t) / (next->t - r.t);
  }

  /// The clock was set by this much [s].
  void shift(double step) { for (auto& r : readings_) r.t += step; }

 private:
  struct Reading { double t, rate, turned; };
  std::deque<Reading> readings_;
};

}  // namespace physicar

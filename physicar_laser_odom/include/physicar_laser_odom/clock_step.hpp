// SPDX-License-Identifier: LicenseRef-PhysiCar-Community-1.0
// Copyright (c) 2026 AI Castle Inc.
// Licensed under the PhysiCar Community License 1.0 (see LICENSE).

#pragma once

#include <chrono>
#include <cmath>

namespace physicar {

/// Notices when the clock of the robot is set while the program runs. The robot's clock stops without power: switched
/// on without internet it starts in the past, and the moment somebody connects a Wi-Fi it jumps by days or months.
/// The stamps of the messages jump with it, the car does not.
class ClockStep {
 public:
  /// @param now the clock the stamps come from [s]
  /// @return by how much it was set since the last call [s], 0: not at all
  double check(double now) {
    const double ahead =
        now - std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
    const double step = started_ ? ahead - ahead_ : 0;
    ahead_ = ahead;
    started_ = true;
    return std::abs(step) > 0.5 ? step : 0;
  }

 private:
  double ahead_ = 0;
  bool started_ = false;
};

}  // namespace physicar

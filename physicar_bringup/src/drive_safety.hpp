// SPDX-License-Identifier: LicenseRef-PhysiCar-Community-1.0
// Copyright (c) 2026 AI Castle Inc.
// Licensed under the PhysiCar Community License 1.0 (see LICENSE).
//
// Drive-safety decisions of physicar_driver_node, kept free of ROS types so they
// can be unit-tested with a plain compiler. Every function fails toward stopping:
// when an input is not usable the answer is "neutral" / "ignore", never "drive".

#ifndef PHYSICAR_BRINGUP__DRIVE_SAFETY_HPP_
#define PHYSICAR_BRINGUP__DRIVE_SAFETY_HPP_

#include <algorithm>
#include <cerrno>
#include <cmath>
#include <csignal>
#include <cstdio>

#include <fcntl.h>
#include <sys/types.h>
#include <unistd.h>

namespace drive_safety {

// ── Non-finite values ──
// NaN passes std::clamp and every `<` test, +-inf clamps to the limit: neither is a
// command. Callers check before anything is stored or cast to an integer.

inline bool all_finite(double a, double b) {
  return std::isfinite(a) && std::isfinite(b);
}

inline bool all_finite(double a, double b, double c) {
  return std::isfinite(a) && std::isfinite(b) && std::isfinite(c);
}

inline double finite_or(double v, double fallback) {
  return std::isfinite(v) ? v : fallback;
}

// A speed command. A non-finite one is a stop, and it is not `valid`: it must not
// count as a fresh command for the drive-command watchdog.
struct SpeedCommand {
  double speed;
  bool valid;
};

inline SpeedCommand sanitize_speed(double speed_mps, double max_speed) {
  if (!std::isfinite(speed_mps)) return {0.0, false};
  return {std::clamp(speed_mps, -max_speed, max_speed), true};
}

// A timeout parameter: finite and >= 0, otherwise the default (a NaN would make
// every `elapsed > timeout` test false, i.e. "never").
inline double timeout_or(double value, double fallback) {
  return (std::isfinite(value) && value >= 0.0) ? value : fallback;
}

// ── Last limit on the signal ──
// How far the signal that leaves the driver may be from the middle (90 servo degrees = 1.5 ms), after calibration,
// gains and battery compensation: what the calibration allows and a very small rest. Beyond it lie only a wrong
// number in the program, a wrong command, a calibration file written by hand.

// Servo degrees to each side, [channel]
//   2 steering      20 degrees at the wheels + the largest centre, 15: 35.9
//   3 pan, 4 tilt   30 degrees with the smallest gain, 0.8, + 15: 52.5, sent as 53
//   1 throttle      only through the board: the widest that limit_throttle_ns lets through
inline constexpr double SERVO_REACH[] = {0.0, 31.4, 36.0, 53.0, 53.0};

inline double limit_servo(int channel, double angle) {
  const double reach = (channel >= 1 && channel <= 4) ? SERVO_REACH[channel] : 0.0;
  return std::clamp(angle, 90.0 - reach, 90.0 + reach);
}

// Throttle: the signal of 2 m/s, ns at 7.4 V and speed gain 1. [Reverse Direction][signal below / above 1.5 ms]
inline constexpr double THROTTLE_2MPS_NS[2][2] = {{157.4e3, 127.5e3}, {180.0e3, 164.3e3}};

// That signal with this robot's own speed gain and a tenth more, for the correction of a weak car (2.3 m/s), but
// never more than the largest gain, 1.3, needs. An emptier battery needs more signal for the same speed: the limit
// follows it like the signal does. Without a usable reading of the 2-cell battery (none yet, board lost, absurd):
// as at 5 V, the least the driver counts with.
inline int limit_throttle_ns(int duty_ns, bool reversed, double speed_gain, double battery_v) {
  const double scale = std::min(1.306, 1.1 * speed_gain) * 7.4 / ((battery_v > 5.0 && battery_v <= 9.0) ? battery_v : 5.0);
  const double * reach = THROTTLE_2MPS_NS[reversed ? 1 : 0];
  return std::clamp(duty_ns, 1'500'000 - static_cast<int>(reach[0] * scale), 1'500'000 + static_cast<int>(reach[1] * scale));
}

// ── Stop and active brake ──
// A stop above brake_speed is an active brake: a small throttle against the motion,
// held until odometry reports the car slow enough. Odometry is the only thing that
// ends it, so the brake must also end when odometry cannot be trusted.

enum class StopAction { NEUTRAL, BRAKE };

// What a stop command does. `brake_timed_out`: the last brake ran into its time
// limit and no drive command has come since — odometry did not confirm that stop,
// so another stop must not start the same brake again.
inline StopAction stop_action(double now, double odom_time, double actual_speed,
                              bool brake_timed_out,
                              double feedback_timeout, double brake_speed) {
  const bool stale = !((now - odom_time) <= feedback_timeout);
  if (stale || brake_timed_out || !(std::abs(actual_speed) > brake_speed))
    return StopAction::NEUTRAL;
  return StopAction::BRAKE;
}

// Throttle (m/s) of the brake pulse: brake_speed against the measured motion.
inline double brake_command(double actual_speed, double brake_speed) {
  return -std::copysign(brake_speed, actual_speed);
}

enum class BrakeEnd { NONE, ODOM_STALE, TIMED_OUT };

// Checked from a timer while a brake is active: must it end now (neutral) although
// odometry has not reported the car slow?
//   ODOM_STALE — no odometry for longer than feedback_timeout: nothing is watching.
//   TIMED_OUT  — the brake has lasted longer than brake_timeout: odometry keeps
//                reporting motion (frozen estimate, car carried by hand, ...).
inline BrakeEnd brake_end(double now, double odom_time, double brake_start,
                          double feedback_timeout, double brake_timeout) {
  if (!((now - odom_time) <= feedback_timeout)) return BrakeEnd::ODOM_STALE;
  if (!((now - brake_start) <= brake_timeout)) return BrakeEnd::TIMED_OUT;
  return BrakeEnd::NONE;
}

// ── Serial receive ──

// Payload length (bytes after length and function code, checksum included) of a
// frame: at least the checksum byte. 0 used to pass and index an empty buffer.
inline bool rx_payload_len_ok(int data_len) {
  return data_len >= 1 && data_len <= 64;
}

enum class ReadResult { BYTE, RETRY, LOST };

// Result of a blocking one-byte read(): EINTR/EAGAIN are worth another try;
// end-of-file and every other error mean the device is gone (read() would fail
// again at once, forever).
inline ReadResult classify_read(ssize_t n, int err) {
  if (n == 1) return ReadResult::BYTE;
  if (n < 0 && (err == EINTR || err == EAGAIN || err == EWOULDBLOCK))
    return ReadResult::RETRY;
  return ReadResult::LOST;
}

// ── Neutral throttle on a crash ──
// The throttle is the Pi's hardware PWM: it keeps emitting its last duty after the
// process is gone, until the respawned driver writes neutral. On a fatal signal the
// handler writes neutral through a descriptor opened in advance (write() is
// async-signal-safe), then the signal takes its default course. SIGKILL cannot be
// caught; SIGINT/SIGTERM end through the node destructor.

namespace detail {
inline int crash_fd = -1;
inline char crash_text[16] = {0};
inline int crash_text_len = 0;

inline void crash_handler(int sig) {
  if (crash_fd >= 0 && crash_text_len > 0) {
    ssize_t r = ::write(crash_fd, crash_text, static_cast<size_t>(crash_text_len));
    (void)r;
  }
  // SA_RESETHAND restored the default action: die with the original signal.
  ::raise(sig);
}
}  // namespace detail

// Opens `duty_cycle_path` for writing and installs the handler. Returns false (and
// installs nothing) when the file cannot be opened.
inline bool arm_crash_neutral(const char * duty_cycle_path, int neutral_ns) {
  if (detail::crash_fd >= 0) return true;
  int fd = ::open(duty_cycle_path, O_WRONLY | O_CLOEXEC);
  if (fd < 0) return false;
  detail::crash_text_len = std::snprintf(
    detail::crash_text, sizeof(detail::crash_text), "%d", neutral_ns);
  detail::crash_fd = fd;

  struct sigaction sa = {};
  sa.sa_handler = detail::crash_handler;
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = SA_RESETHAND;
  for (int sig : {SIGSEGV, SIGABRT, SIGBUS, SIGFPE, SIGILL})
    sigaction(sig, &sa, nullptr);
  return true;
}

}  // namespace drive_safety

#endif  // PHYSICAR_BRINGUP__DRIVE_SAFETY_HPP_

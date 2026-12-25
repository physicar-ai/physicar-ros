// SPDX-License-Identifier: LicenseRef-PhysiCar-Community-1.0
// Copyright (c) 2026 AI Castle Inc.
// Licensed under the PhysiCar Community License 1.0 (see LICENSE).

#pragma once

#include <cmath>
#include <cstring>
#include <vector>
#include <algorithm>

#include <Eigen/Core>
#include <Eigen/Geometry>

namespace physicar {

/// A 2D point extracted from a laser scan.
struct Point2D {
  float x, y;
};

/// Pose increment (dx, dy, dyaw).
struct Pose2D {
  double x = 0, y = 0, yaw = 0;

  /// Compose: this ⊕ other
  Pose2D compose(const Pose2D& o) const {
    const double c = std::cos(yaw), s = std::sin(yaw);
    return {x + c * o.x - s * o.y,
            y + s * o.x + c * o.y,
            yaw + o.yaw};
  }

  /// Transform a point by this pose.
  Point2D transform(const Point2D& p) const {
    const float c = static_cast<float>(std::cos(yaw));
    const float s = static_cast<float>(std::sin(yaw));
    return {c * p.x - s * p.y + static_cast<float>(x),
            s * p.x + c * p.y + static_cast<float>(y)};
  }

  /// The same movement backwards.
  Pose2D inverse() const {
    const double c = std::cos(yaw), s = std::sin(yaw);
    return {-c * x - s * y, s * x - c * y, -yaw};
  }
};

/// Result of a scan match.
struct MatchResult {
  Pose2D delta;           ///< Estimated motion (dx, dy, dyaw)
  double fitness = 1e9;   ///< Mean point-to-line residual (lower = better)
  int iterations = 0;     ///< Iterations used
  bool converged = false; ///< Did the solver converge?
  double fitting = 0;     ///< Share of the source points that lie on a wall of the target (0..1)
};

// ============================================================================
//  Point-to-Line ICP  (Censi, ICRA 2008 simplified)
// ============================================================================

/// Convert a LaserScan into 2D points in the car's frame (skip NaN/Inf).
///
/// @param laser_to_base  where the LiDAR sits on the car
/// @param scan_time      how long the LiDAR needed for this turn [s]; 0 = all rays at one instant (simulator)
/// @param speed          how fast the car moved meanwhile, in its own frame [m/s, m/s, rad/s]
///
/// The LiDAR measures its rays one after the other — one turn clockwise, starting at the front — while the
/// car moves on. Every point is put where the car saw it from in the MIDDLE of the turn, so that is the
/// moment the scan stands for. Left as they are, the points of a turning car are twisted and the scan match
/// reads 1.6 % too much turn for every rad/s.
inline std::vector<Point2D> scan_to_points(
    const float* ranges, int count,
    float angle_min, float angle_inc,
    float range_min, float range_max,
    const Pose2D& laser_to_base, double scan_time, const Pose2D& speed)
{
  std::vector<Point2D> pts;
  pts.reserve(count);
  for (int i = 0; i < count; ++i) {
    const float r = ranges[i];
    if (!std::isfinite(r) || r < range_min || r > range_max) continue;
    const float a = angle_min + static_cast<float>(i) * angle_inc;
    Point2D p = laser_to_base.transform(Point2D{r * std::cos(a), r * std::sin(a)});
    if (scan_time > 0) {
      double turned = -a / (2 * M_PI);   // part of the turn done when this ray was measured, 0..1
      turned -= std::floor(turned);
      const double t = (turned - 0.5) * scan_time;
      p = Pose2D{speed.x * t, speed.y * t, speed.yaw * t}.transform(p);
    }
    pts.push_back(p);
  }
  return pts;
}

/// Point-to-Line ICP scan matcher.
///
/// Matches `source` (current scan) against `target` (reference scan)
/// to estimate the rigid-body motion between them.
///
/// Algorithm:
///   1. For each source point, find nearest target point.
///   2. Compute the local line direction from the target point's neighbors.
///   3. Minimize the point-to-line distance using the closed-form
///      Gauss-Newton update on SE(2).
///   4. Iterate until convergence or max iterations.
///
class ScanMatcher {
 public:
  // Parameters
  int max_iterations = 30;
  double convergence_threshold = 1e-5;  // sum of |dx|+|dy|+|dyaw|
  double max_correspondence_dist = 0.5; // meters
  double wall_tolerance = 0.03;         // meters: a point farther from the wall hardly counts (Cauchy weight)

  /// Match source scan to target scan.
  /// Returns the estimated rigid transform (dx, dy, dyaw) that moves
  /// the source scan into the target frame.
  /// @param turn_measured  the gyro measured the turn of the first guess
  MatchResult match(const std::vector<Point2D>& target,
                    const std::vector<Point2D>& source,
                    const Pose2D& initial_guess = {}, bool turn_measured = false) const
  {
    if (target.size() < 10 || source.size() < 10)
      return {};

    // Build grid index for target points (O(N) construction, O(1) lookup)
    GridIndex grid(target, static_cast<float>(max_correspondence_dist));

    MatchResult result;
    Pose2D pose = initial_guess;

    // Points without a wall of their own in the target (a person walking past, the edge of a box seen from
    // another side) must not pull the pose, so their weight falls off within wall_tolerance. The first round
    // counts all points alike and the weight then closes in on the typical distance: a first guess that is
    // some centimetres off still finds home.
    double scale = 1e3;

    // On a round track between round walls every turn fits, each with its own way. Looked for together, turn and way
    // meet half-way and most of the gyro's turn is lost: first only the place, with the turn the gyro measured, then both.
    bool place_first = turn_measured;
    std::vector<float> distances;
    distances.reserve(source.size());

    for (int iter = 0; iter < max_iterations; ++iter) {
      // Transform source points by current estimate
      std::vector<Point2D> transformed(source.size());
      for (size_t i = 0; i < source.size(); ++i)
        transformed[i] = pose.transform(source[i]);

      // Build correspondences + point-to-line system
      // H * delta = b   (3x3 system)
      Eigen::Matrix3d H = Eigen::Matrix3d::Zero();
      Eigen::Vector3d b = Eigen::Vector3d::Zero();
      int n_corr = 0, n_fit = 0;
      double residual_sum = 0;
      distances.clear();

      const float max_dist2 = static_cast<float>(
          max_correspondence_dist * max_correspondence_dist);

      for (size_t i = 0; i < transformed.size(); ++i) {
        const auto& sp = transformed[i];

        // Find nearest neighbor via grid lookup — O(1) per query
        int best_idx = -1;
        float best_dist2 = max_dist2;
        grid.find_nearest(sp, best_idx, best_dist2);

        if (best_idx < 0) continue;

        // Compute local line normal from target neighbors
        Eigen::Vector2d normal;
        if (!compute_normal(target, best_idx, normal)) continue;

        // Point-to-line residual: n^T * (sp - tp)
        const double ex = static_cast<double>(sp.x) - target[best_idx].x;
        const double ey = static_cast<double>(sp.y) - target[best_idx].y;
        const double residual = normal.x() * ex + normal.y() * ey;

        // Cauchy robust kernel weight
        const double w = 1.0 / (1.0 + (residual * residual) / (scale * scale));

        // Jacobian: d(residual)/d(dx, dy, dyaw)
        const double sx = source[i].x, sy = source[i].y;
        const double c = std::cos(pose.yaw), s_yaw = std::sin(pose.yaw);
        const double dyaw_term = normal.x() * (-s_yaw * sx - c * sy)
                               + normal.y() * (c * sx - s_yaw * sy);

        Eigen::Vector3d J;
        J << normal.x(), normal.y(), dyaw_term;

        // Accumulate Gauss-Newton
        H += w * J * J.transpose();
        b += w * residual * J;

        residual_sum += std::abs(residual);
        distances.push_back(static_cast<float>(std::abs(residual)));
        if (std::abs(residual) < 3 * wall_tolerance) ++n_fit;
        ++n_corr;
      }
      result.fitting = static_cast<double>(n_fit) / source.size();

      if (n_corr < 6) {
        result.converged = false;
        result.iterations = iter;
        return result;
      }

      if (place_first) H(2, 2) += 1e9;  // the turn stays

      // Solve H * delta = -b
      Eigen::Vector3d delta = H.ldlt().solve(-b);

      // Update pose
      pose.x   += delta(0);
      pose.y   += delta(1);
      pose.yaw += delta(2);

      result.fitness = residual_sum / n_corr;
      result.iterations = iter + 1;

      // Close the weight in on the typical distance
      std::nth_element(distances.begin(), distances.begin() + n_corr / 2, distances.end());
      const double closer = std::max(wall_tolerance, 3.0 * distances[n_corr / 2]);
      const bool settled = closer > 0.8 * scale;
      scale = std::min(scale, closer);

      // Check convergence
      const double moved = std::abs(delta(0)) + std::abs(delta(1)) + std::abs(delta(2));
      if (settled && place_first && moved < 1e-3) {
        place_first = false;
      } else if (settled && !place_first && moved < convergence_threshold) {
        result.converged = true;
        break;
      }
    }

    result.delta = pose;
    return result;
  }

 private:
  // ── Grid-based spatial index for O(1) nearest-neighbor lookup ──
  struct GridIndex {
    float cell_size;
    float inv_cell;
    float ox, oy;  // origin offset
    int nx, ny;     // grid dimensions
    std::vector<std::vector<int>> cells;
    const std::vector<Point2D>* pts;

    GridIndex(const std::vector<Point2D>& points, float max_dist) : pts(&points) {
      cell_size = max_dist;  // one cell = max search radius
      inv_cell = 1.0f / cell_size;

      // Find bounding box
      float minx = 1e9f, miny = 1e9f, maxx = -1e9f, maxy = -1e9f;
      for (const auto& p : points) {
        minx = std::min(minx, p.x); maxx = std::max(maxx, p.x);
        miny = std::min(miny, p.y); maxy = std::max(maxy, p.y);
      }
      ox = minx - cell_size;
      oy = miny - cell_size;
      nx = static_cast<int>((maxx - ox) * inv_cell) + 2;
      ny = static_cast<int>((maxy - oy) * inv_cell) + 2;

      cells.resize(nx * ny);
      for (size_t i = 0; i < points.size(); ++i) {
        int ci = static_cast<int>((points[i].x - ox) * inv_cell);
        int cj = static_cast<int>((points[i].y - oy) * inv_cell);
        cells[ci * ny + cj].push_back(static_cast<int>(i));
      }
    }

    void find_nearest(const Point2D& query, int& best_idx, float& best_dist2) const {
      int ci = static_cast<int>((query.x - ox) * inv_cell);
      int cj = static_cast<int>((query.y - oy) * inv_cell);

      // Search 3x3 neighborhood
      for (int di = -1; di <= 1; ++di) {
        int ri = ci + di;
        if (ri < 0 || ri >= nx) continue;
        for (int dj = -1; dj <= 1; ++dj) {
          int rj = cj + dj;
          if (rj < 0 || rj >= ny) continue;
          for (int idx : cells[ri * ny + rj]) {
            const float dx = query.x - (*pts)[idx].x;
            const float dy = query.y - (*pts)[idx].y;
            const float d2 = dx * dx + dy * dy;
            if (d2 < best_dist2) {
              best_dist2 = d2;
              best_idx = idx;
            }
          }
        }
      }
    }
  };

  /// Compute normal from target point's neighbors.
  /// Returns false if neighbors don't exist or are too far apart.
  static bool compute_normal(const std::vector<Point2D>& pts, int idx,
                             Eigen::Vector2d& normal) {
    if (idx <= 0 || idx >= static_cast<int>(pts.size()) - 1)
      return false;

    const auto& p0 = pts[idx - 1];
    const auto& p1 = pts[idx + 1];

    double dx = p1.x - p0.x;
    double dy = p1.y - p0.y;
    double len = std::sqrt(dx * dx + dy * dy);

    if (len < 1e-6) return false;
    if (len > 0.5) return false;

    normal.x() = -dy / len;
    normal.y() =  dx / len;
    return true;
  }
};

}  // namespace physicar

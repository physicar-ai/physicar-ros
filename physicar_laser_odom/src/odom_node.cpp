// SPDX-License-Identifier: LicenseRef-PhysiCar-Community-1.0
// Copyright (c) 2026 AI Castle Inc.
// Licensed under the PhysiCar Community License 1.0 (see LICENSE).

/// @file odom_node.cpp
/// @brief ROS2 node that publishes /odom and the TF odom→base_footprint, 30 times a second.
///
/// Subscribes to /odom/laser (pose and speed from the scan matching) and /imu (turn rate).
/// The odometry itself is in odometry_now.hpp.

#include <chrono>
#include <cmath>
#include <memory>

#include <rclcpp/rclcpp.hpp>
#include <sensor_msgs/msg/imu.hpp>
#include <nav_msgs/msg/odometry.hpp>
#include <geometry_msgs/msg/transform_stamped.hpp>

#include <tf2/utils.hpp>
#include <tf2_ros/transform_broadcaster.hpp>
#include <tf2_geometry_msgs/tf2_geometry_msgs.hpp>

#include "physicar_laser_odom/clock_step.hpp"
#include "physicar_laser_odom/odometry_now.hpp"

namespace physicar {

class OdomNode : public rclcpp::Node {
 public:
  OdomNode() : Node("odom_node") {
    odom_pub_ = create_publisher<nav_msgs::msg::Odometry>("/odom", 10);
    tf_broadcaster_ = std::make_unique<tf2_ros::TransformBroadcaster>(*this);

    laser_sub_ = create_subscription<nav_msgs::msg::Odometry>("/odom/laser", 5,
        [this](nav_msgs::msg::Odometry::ConstSharedPtr laser) {
          if (!of_now(laser->header.stamp)) return;
          const auto& p = laser->pose.pose;
          const auto& v = laser->twist.twist;
          odometry_.add_scan(rclcpp::Time(laser->header.stamp).seconds(),
                             {p.position.x, p.position.y, tf2::getYaw(p.orientation)},
                             {v.linear.x, v.linear.y, v.angular.z});
        });
    imu_sub_ = create_subscription<sensor_msgs::msg::Imu>("/imu",
        rclcpp::QoS(rclcpp::KeepLast(50)).best_effort().durability_volatile(),
        [this](sensor_msgs::msg::Imu::ConstSharedPtr imu) {
          if (!of_now(imu->header.stamp)) return;
          odometry_.add_gyro(rclcpp::Time(imu->header.stamp).seconds(), imu->angular_velocity.z);
        });
    timer_ = create_wall_timer(std::chrono::duration<double>(1.0 / 30), [this]() { publish(); });
  }

 private:
  /// The clock of the robot can be set while it runs (the simulator's cannot): what the odometry remembers moves along.
  void follow_clock(double now) {
    if (get_clock()->ros_time_is_active()) return;
    if (const double step = clock_step_.check(now)) odometry_.shift(step);
  }

  /// Is this the stamp of a message from now, or was it stamped before the clock was set?
  bool of_now(const rclcpp::Time& stamp) {
    const double now = this->now().seconds();
    follow_clock(now);
    return get_clock()->ros_time_is_active() || std::abs(now - stamp.seconds()) < 1.0;
  }

  void publish() {
    const rclcpp::Time now = this->now();
    // The simulator's clock stands still while it is paused, and starts again at 0 with a new world: the place in the
    // old one means nothing there (the topic watchdog starts this program again)
    if (get_clock()->ros_time_is_active() && now <= published_) return;
    published_ = now;
    follow_clock(now.seconds());
    odometry_.update(now.seconds());

    tf2::Quaternion q;
    q.setRPY(0, 0, odometry_.pose.yaw);
    nav_msgs::msg::Odometry odom;
    odom.header.stamp = now;
    odom.header.frame_id = "odom";
    odom.child_frame_id = "base_footprint";
    odom.pose.pose.position.x = odometry_.pose.x;
    odom.pose.pose.position.y = odometry_.pose.y;
    odom.pose.pose.orientation = tf2::toMsg(q);
    odom.twist.twist.linear.x = odometry_.speed.x;
    odom.twist.twist.linear.y = odometry_.speed.y;
    odom.twist.twist.angular.z = odometry_.speed.yaw;
    odom_pub_->publish(odom);

    geometry_msgs::msg::TransformStamped tf;
    tf.header = odom.header;
    tf.child_frame_id = odom.child_frame_id;
    tf.transform.translation.x = odometry_.pose.x;
    tf.transform.translation.y = odometry_.pose.y;
    tf.transform.rotation = odom.pose.pose.orientation;
    tf_broadcaster_->sendTransform(tf);
  }

  rclcpp::Publisher<nav_msgs::msg::Odometry>::SharedPtr odom_pub_;
  std::unique_ptr<tf2_ros::TransformBroadcaster> tf_broadcaster_;
  rclcpp::Subscription<nav_msgs::msg::Odometry>::SharedPtr laser_sub_;
  rclcpp::Subscription<sensor_msgs::msg::Imu>::SharedPtr imu_sub_;
  rclcpp::TimerBase::SharedPtr timer_;

  OdometryNow odometry_;
  ClockStep clock_step_;
  rclcpp::Time published_{0, 0, RCL_ROS_TIME};
};

}  // namespace physicar

int main(int argc, char** argv) {
  rclcpp::init(argc, argv);
  rclcpp::spin(std::make_shared<physicar::OdomNode>());
  rclcpp::shutdown();
  return 0;
}

// SPDX-License-Identifier: LicenseRef-PhysiCar-Community-1.0
// Copyright (c) 2026 AI Castle Inc.
// Licensed under the PhysiCar Community License 1.0 (see LICENSE).

/// @file laser_odom_node.cpp
/// @brief ROS2 node for 2D laser scan odometry using Point-to-Line ICP.
///
/// Subscribes to /scan_filtered (LaserScan) and /imu (turn rate) and publishes /odom/laser (Odometry).
/// The laser→base TF is read once from the TF tree. The odometry itself is in laser_odometry.hpp.

#include <cmath>
#include <memory>

#include <rclcpp/rclcpp.hpp>
#include <sensor_msgs/msg/imu.hpp>
#include <sensor_msgs/msg/laser_scan.hpp>
#include <nav_msgs/msg/odometry.hpp>
#include <std_srvs/srv/trigger.hpp>
#include <geometry_msgs/msg/transform_stamped.hpp>

#include <tf2/utils.hpp>
#include <tf2_ros/buffer.hpp>
#include <tf2_ros/transform_listener.hpp>
#include <tf2_ros/transform_broadcaster.hpp>
#include <tf2_geometry_msgs/tf2_geometry_msgs.hpp>

#include "physicar_laser_odom/clock_step.hpp"
#include "physicar_laser_odom/laser_odometry.hpp"

namespace physicar {

class LaserOdomNode : public rclcpp::Node {
 public:
  LaserOdomNode() : Node("laser_odom_node") {
    // Parameters
    declare_parameter<std::string>("laser_scan_topic", "/scan");
    declare_parameter<std::string>("imu_topic", "/imu");
    declare_parameter<std::string>("odom_topic", "/odom/laser");
    declare_parameter<std::string>("base_frame_id", "base_footprint");
    declare_parameter<std::string>("odom_frame_id", "odom");
    declare_parameter<bool>("publish_tf", false);
    declare_parameter<int>("max_iterations", 30);
    declare_parameter<double>("max_correspondence_dist", 0.5);
    declare_parameter<double>("convergence_threshold", 1e-5);

    laser_topic_ = get_parameter("laser_scan_topic").as_string();
    odom_topic_  = get_parameter("odom_topic").as_string();
    base_frame_  = get_parameter("base_frame_id").as_string();
    odom_frame_  = get_parameter("odom_frame_id").as_string();
    publish_tf_  = get_parameter("publish_tf").as_bool();

    odometry_.matcher.max_iterations = get_parameter("max_iterations").as_int();
    odometry_.matcher.max_correspondence_dist = get_parameter("max_correspondence_dist").as_double();
    odometry_.matcher.convergence_threshold = get_parameter("convergence_threshold").as_double();

    // TF
    tf_buffer_ = std::make_shared<tf2_ros::Buffer>(get_clock());
    tf_listener_ = std::make_shared<tf2_ros::TransformListener>(*tf_buffer_);
    if (publish_tf_)
      tf_broadcaster_ = std::make_unique<tf2_ros::TransformBroadcaster>(this);

    // Publishers
    odom_pub_ = create_publisher<nav_msgs::msg::Odometry>(odom_topic_, 5);

    // Subscribers (best-effort for sensor data)
    auto qos = rclcpp::QoS(rclcpp::KeepLast(1)).best_effort().durability_volatile();
    scan_sub_ = create_subscription<sensor_msgs::msg::LaserScan>(
        laser_topic_, qos,
        std::bind(&LaserOdomNode::on_scan, this, std::placeholders::_1));
    imu_sub_ = create_subscription<sensor_msgs::msg::Imu>(
        get_parameter("imu_topic").as_string(),
        rclcpp::QoS(rclcpp::KeepLast(50)).best_effort().durability_volatile(),
        [this](sensor_msgs::msg::Imu::ConstSharedPtr imu) {
          if (!of_now(imu->header.stamp)) return;
          odometry_.add_gyro(rclcpp::Time(imu->header.stamp).seconds(), imu->angular_velocity.z);
        });

    // ~/reset: the odometry restarts at (0, 0, 0) from the next scan taken from now on — called
    // after the vehicle was teleported (the simulator's pose API / Reset), when the previous
    // reference scan no longer belongs to where the car is. /odom follows the message sent here.
    reset_srv_ = create_service<std_srvs::srv::Trigger>("~/reset",
        [this](const std::shared_ptr<std_srvs::srv::Trigger::Request>,
               std::shared_ptr<std_srvs::srv::Trigger::Response> res) {
          const rclcpp::Time at = now();
          follow_clock(at.seconds());
          odometry_.reset(at.seconds());
          publish_odom(at);
          res->success = true;
          res->message = "odometry reset to (0, 0, 0)";
          RCLCPP_INFO(get_logger(), "odometry reset to (0, 0, 0)");
        });

    RCLCPP_INFO(get_logger(),
        "LaserOdomNode started — listening on [%s], publishing to [%s]",
        laser_topic_.c_str(), odom_topic_.c_str());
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

  void on_scan(sensor_msgs::msg::LaserScan::ConstSharedPtr scan) {
    if (!of_now(scan->header.stamp)) return;

    // Get laser→base transform (once)
    if (!got_laser_tf_) {
      got_laser_tf_ = lookup_laser_tf(scan->header.frame_id);
      if (!got_laser_tf_) return;
    }

    const rclcpp::Time start(scan->header.stamp);
    if (!odometry_.add_scan(
            scan->ranges.data(), static_cast<int>(scan->ranges.size()),
            scan->angle_min, scan->angle_increment,
            scan->range_min, scan->range_max,
            start.seconds(), scan->scan_time, laser_to_base_))
      return;

    if (odometry_.lost)
      RCLCPP_WARN_THROTTLE(get_logger(), *get_clock(), 2000,
          "Scan not used: it does not fit the walls seen before (%.0f %% of its points do) "
          "or its turn contradicts the gyro",
          100 * odometry_.match.fitting);

    // The pose stands for the middle of the LiDAR's turn
    publish_odom(start + rclcpp::Duration::from_seconds(odometry_.stamp - start.seconds()));
  }

  void publish_odom(const rclcpp::Time& stamp) {
    const Pose2D& pose = odometry_.pose;
    tf2::Quaternion q;
    q.setRPY(0, 0, pose.yaw);

    nav_msgs::msg::Odometry odom;
    odom.header.stamp = stamp;
    odom.header.frame_id = odom_frame_;
    odom.child_frame_id = base_frame_;
    odom.pose.pose.position.x = pose.x;
    odom.pose.pose.position.y = pose.y;
    odom.pose.pose.orientation = tf2::toMsg(q);
    odom.twist.twist.linear.x = odometry_.speed.x;
    odom.twist.twist.linear.y = odometry_.speed.y;
    odom.twist.twist.angular.z = odometry_.speed.yaw;
    odom_pub_->publish(odom);

    if (publish_tf_) {
      geometry_msgs::msg::TransformStamped tf;
      tf.header.stamp = stamp;
      tf.header.frame_id = odom_frame_;
      tf.child_frame_id = base_frame_;
      tf.transform.translation.x = pose.x;
      tf.transform.translation.y = pose.y;
      tf.transform.rotation = tf2::toMsg(q);
      tf_broadcaster_->sendTransform(tf);
    }
  }

  bool lookup_laser_tf(const std::string& laser_frame) {
    try {
      auto tf = tf_buffer_->lookupTransform(
          base_frame_, laser_frame, tf2::TimePointZero);
      laser_to_base_.x = tf.transform.translation.x;
      laser_to_base_.y = tf.transform.translation.y;
      laser_to_base_.yaw = tf2::getYaw(tf.transform.rotation);
      RCLCPP_INFO(get_logger(),
          "Laser TF [%s → %s]: x=%.3f y=%.3f yaw=%.1f°",
          laser_frame.c_str(), base_frame_.c_str(),
          laser_to_base_.x, laser_to_base_.y,
          laser_to_base_.yaw * 180.0 / M_PI);
      return true;
    } catch (const tf2::TransformException& ex) {
      RCLCPP_WARN_THROTTLE(get_logger(), *get_clock(), 2000,
          "Waiting for TF [%s → %s]: %s",
          laser_frame.c_str(), base_frame_.c_str(), ex.what());
      return false;
    }
  }

  // ROS interface
  std::string laser_topic_, odom_topic_, base_frame_, odom_frame_;
  bool publish_tf_ = false;

  rclcpp::Subscription<sensor_msgs::msg::LaserScan>::SharedPtr scan_sub_;
  rclcpp::Subscription<sensor_msgs::msg::Imu>::SharedPtr imu_sub_;
  rclcpp::Publisher<nav_msgs::msg::Odometry>::SharedPtr odom_pub_;
  rclcpp::Service<std_srvs::srv::Trigger>::SharedPtr reset_srv_;
  std::shared_ptr<tf2_ros::Buffer> tf_buffer_;
  std::shared_ptr<tf2_ros::TransformListener> tf_listener_;
  std::unique_ptr<tf2_ros::TransformBroadcaster> tf_broadcaster_;

  // Algorithm
  LaserOdometry odometry_;
  ClockStep clock_step_;
  bool got_laser_tf_ = false;
  Pose2D laser_to_base_;
};

}  // namespace physicar

int main(int argc, char** argv) {
  rclcpp::init(argc, argv);
  rclcpp::spin(std::make_shared<physicar::LaserOdomNode>());
  rclcpp::shutdown();
  return 0;
}

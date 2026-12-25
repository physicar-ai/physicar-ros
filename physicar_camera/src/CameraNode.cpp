#include "ParameterHandler.hpp"
#include "format_mapping.hpp"
#include "libcamera_version_utils.hpp"
#include "pretty_print.hpp"
#include <algorithm>
#include <camera_info_manager/camera_info_manager.hpp>
#include <cassert>
#include <cctype>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#if __has_include(<cv_bridge/cv_bridge.hpp>)
#include <cv_bridge/cv_bridge.hpp>
#elif __has_include(<cv_bridge/cv_bridge.h>)
#include <cv_bridge/cv_bridge.h>
#endif
#include <atomic>
#include <iostream>
#include <libcamera/base/shared_fd.h>
#include <libcamera/base/signal.h>
#include <libcamera/base/span.h>
#include <libcamera/camera.h>
#include <libcamera/camera_manager.h>
#include <libcamera/control_ids.h>
#include <libcamera/formats.h>
#include <libcamera/framebuffer.h>
#include <libcamera/framebuffer_allocator.h>
#include <libcamera/geometry.h>
#include <libcamera/pixel_format.h>
#include <libcamera/property_ids.h>
#include <libcamera/request.h>
#include <libcamera/stream.h>
#include <memory>
#include <mutex>
#include <opencv2/core/mat.hpp>
#include <opencv2/calib3d.hpp>
#include <opencv2/imgcodecs.hpp>
#include <opencv2/imgproc.hpp>
#include <optional>
#include <rcl/context.h>
#include <rcl_interfaces/msg/floating_point_range.hpp>
#include <rcl_interfaces/msg/integer_range.hpp>
#include <rcl_interfaces/msg/parameter_descriptor.hpp>
#include <rcl_interfaces/msg/parameter_type.hpp>
#include <rcl_interfaces/msg/set_parameters_result.hpp>
#include <rclcpp/logging.hpp>
#include <rclcpp/node.hpp>
#include <rclcpp/node_interfaces/node_parameters_interface.hpp>
#include <rclcpp/parameter.hpp>
#include <rclcpp/parameter_value.hpp>
#include <rclcpp/publisher.hpp>
#include <rclcpp/time.hpp>
#include <rclcpp/utilities.hpp>
#include <rclcpp_components/register_node_macro.hpp>
#include <regex>
#include <sensor_msgs/distortion_models.hpp>
#include <sensor_msgs/image_encodings.hpp>
#include <sensor_msgs/msg/camera_info.hpp>
#include <sensor_msgs/msg/compressed_image.hpp>
#include <sensor_msgs/msg/image.hpp>
#include <std_msgs/msg/header.hpp>
#include <stdexcept>
#include <string>
#include <sys/mman.h>
#include <thread>
#include <unordered_map>
#include <utility>
#include <vector>

namespace rclcpp
{
class NodeOptions;
}


namespace camera
{
class CameraNode : public rclcpp::Node
{
public:
  explicit CameraNode(const rclcpp::NodeOptions &options);

  ~CameraNode();

private:
  libcamera::CameraManager camera_manager;
  std::shared_ptr<libcamera::Camera> camera;
  libcamera::Stream *stream;
  std::shared_ptr<libcamera::FrameBufferAllocator> allocator;
  std::vector<std::unique_ptr<libcamera::Request>> requests;
  std::vector<std::thread> request_threads;
  std::unordered_map<const libcamera::Request *, std::mutex> request_mutexes;
  std::unordered_map<const libcamera::Request *, std::condition_variable> request_condvars;
  std::unordered_map<const libcamera::Request *, bool> request_completed; // guarded by the request's mutex
  std::atomic<bool> running;

  // a camera that no longer delivers pictures (see giveUp)
  static constexpr int STALL_SECONDS = 5;
  std::atomic<uint64_t> frame_count {0};
  uint64_t stall_frame_count = 0;
  int stall_seconds = 0;
  rclcpp::TimerBase::SharedPtr stall_timer;
  std::atomic<bool> given_up {false};

  struct buffer_info_t
  {
    void *data;
    size_t size;
  };
  std::unordered_map<const libcamera::FrameBuffer *, buffer_info_t> buffer_info;

  bool use_node_time;

  rclcpp::Publisher<sensor_msgs::msg::Image>::SharedPtr pub_image;
  rclcpp::Publisher<sensor_msgs::msg::CompressedImage>::SharedPtr pub_image_compressed;
  rclcpp::Publisher<sensor_msgs::msg::CameraInfo>::SharedPtr pub_ci;

  camera_info_manager::CameraInfoManager cim;

  ParameterHandler parameter_handler;
  std::string frame_id;

#ifdef RCLCPP_HAS_PARAM_EXT_CB
  // use new "post_set" callback to apply parameters
  PostSetParametersCallbackHandle::SharedPtr param_cb_change;
#else
  OnSetParametersCallbackHandle::SharedPtr param_cb_change;
#endif

  // compression quality parameter
  std::atomic_uint8_t jpeg_quality;

  // undistortion
  struct UndistortMaps {
    cv::Mat map1, map2;
    int src_w = 0, src_h = 0;
    int out_w = 0, out_h = 0;
    sensor_msgs::msg::CameraInfo info;  // of the straightened picture
  };
  mutable std::mutex undistort_mutex_;
  UndistortMaps undistort_maps_;
  bool undistort_enabled_ = false;

  void build_undistort_maps(int src_w, int src_h);

  void
  requestComplete(libcamera::Request *const request);

  void
  process(libcamera::Request *const request);

  void
  giveUp(const std::string &reason);

  void
  postParameterChange(const std::vector<rclcpp::Parameter> &parameters);

#ifndef RCLCPP_HAS_PARAM_EXT_CB
  rcl_interfaces::msg::SetParametersResult
  onParameterChange(const std::vector<rclcpp::Parameter> &parameters);
#endif
};

RCLCPP_COMPONENTS_REGISTER_NODE(camera::CameraNode)


libcamera::StreamRole
get_role(const std::string &role)
{
  static const std::unordered_map<std::string, libcamera::StreamRole> roles_map = {
    {"raw", libcamera::StreamRole::Raw},
    {"still", libcamera::StreamRole::StillCapture},
    {"video", libcamera::StreamRole::VideoRecording},
    {"viewfinder", libcamera::StreamRole::Viewfinder},
  };

  try {
    return roles_map.at(role);
  }
  catch (const std::out_of_range &) {
    throw std::runtime_error("invalid stream role: \"" + role + "\"");
  }
}

libcamera::Size
get_sensor_format(const std::string &format_str)
{
  if (format_str.empty()) {
    return {};
  }

  const std::regex pattern(R"((\d+):(\d+))");
  std::smatch match;

  if (std::regex_match(format_str, match, pattern)) {
    try {
      const int width = std::stoi(match[1].str());
      const int height = std::stoi(match[2].str());

      return libcamera::Size {static_cast<unsigned int>(width), static_cast<unsigned int>(height)};
    }
    catch (const std::out_of_range &) {
      throw std::runtime_error("Invalid sensor_mode. Width or height exceeds maximum value of " +
                               std::to_string(std::numeric_limits<int>::max()));
    }
    catch (const std::invalid_argument &) {
      // Unexpected - throw exception below
    }
  }

  // Throw exception as it was not possible to parse the format string
  throw std::runtime_error("Invalid sensor_mode. Expected [width]:[height] but got " + format_str);
}

// The following function "compressImageMsg" is adapted from "CvImage::toCompressedImageMsg"
// (https://github.com/ros-perception/vision_opencv/blob/066793a23e5d06d76c78ca3d69824a501c3554fd/cv_bridge/src/cv_bridge.cpp#L512-L535)
// and covered by the BSD-3-Clause licence.
void
compressImageMsg(const sensor_msgs::msg::Image &source,
                 sensor_msgs::msg::CompressedImage &destination,
                 const std::vector<int> &params = std::vector<int>())
{
  namespace enc = sensor_msgs::image_encodings;

  std::shared_ptr<CameraNode> tracked_object;
  cv_bridge::CvImageConstPtr cv_ptr = cv_bridge::toCvShare(source, tracked_object);

  destination.header = source.header;
  cv::Mat image;
  if (cv_ptr->encoding == enc::BGR8 || cv_ptr->encoding == enc::BGRA8 ||
      cv_ptr->encoding == enc::MONO8 || cv_ptr->encoding == enc::MONO16)
  {
    image = cv_ptr->image;
  }
  else {
    cv_bridge::CvImagePtr tempThis = std::make_shared<cv_bridge::CvImage>(*cv_ptr);
    cv_bridge::CvImagePtr temp;
    if (enc::hasAlpha(cv_ptr->encoding)) {
      temp = cv_bridge::cvtColor(tempThis, enc::BGRA8);
    }
    else {
      temp = cv_bridge::cvtColor(tempThis, enc::BGR8);
    }
    image = temp->image;
  }

  destination.format = "jpg";
  cv::imencode(".jpg", image, destination.data, params);
}


CameraNode::CameraNode(const rclcpp::NodeOptions &options)
    : Node("camera", options),
#if CIM_HAS_NODE_INTERFACE
      cim(
        this->get_node_base_interface(),
        this->get_node_services_interface(),
        this->get_node_logging_interface()
#if CIM_HAS_QoS
          ,
        "camera", {}, rclcpp::SystemDefaultsQoS()
#endif
          ),
#else
      cim(this),
#endif
      parameter_handler(this),
      param_cb_change(
#ifdef RCLCPP_HAS_PARAM_EXT_CB
        add_post_set_parameters_callback(std::bind(&CameraNode::postParameterChange, this, std::placeholders::_1))
#else
        add_on_set_parameters_callback(std::bind(&CameraNode::onParameterChange, this, std::placeholders::_1))
#endif
      )
{
  // pixel format
  rcl_interfaces::msg::ParameterDescriptor param_descr_format;
  param_descr_format.description = "pixel format of streaming buffer";
  param_descr_format.read_only = true;
  const std::string &format = declare_parameter<std::string>("format", {}, param_descr_format);

  // stream role
  rcl_interfaces::msg::ParameterDescriptor param_descr_role;
  param_descr_role.description = "stream role";
  param_descr_role.additional_constraints = "one of {raw, still, video, viewfinder}";
  param_descr_role.read_only = true;
  const libcamera::StreamRole role =
    get_role(declare_parameter<std::string>("role", "viewfinder", param_descr_role));

  // image dimensions
  rcl_interfaces::msg::ParameterDescriptor param_descr_ro;
  param_descr_ro.read_only = true;
  const uint32_t w = declare_parameter<int64_t>("width", {}, param_descr_ro);
  const uint32_t h = declare_parameter<int64_t>("height", {}, param_descr_ro);
  const libcamera::Size size {w, h};

  // Raw format dimensions
  rcl_interfaces::msg::ParameterDescriptor param_descr_sensor_mode;
  param_descr_sensor_mode.description = "raw mode of the sensor";
  param_descr_sensor_mode.additional_constraints = "string in format [width]:[height]";
  param_descr_sensor_mode.read_only = true;
  const libcamera::Size sensor_size = get_sensor_format(declare_parameter<std::string>("sensor_mode", {}, param_descr_sensor_mode));

  // camera frame_id
  frame_id = declare_parameter<std::string>("frame_id", "camera", param_descr_ro);

  rcl_interfaces::msg::ParameterDescriptor param_descr_orientation;
  param_descr_orientation.description = "camera orientation";
  rcl_interfaces::msg::IntegerRange orientation_range;
  orientation_range.from_value = 0;
  orientation_range.to_value = 270;
  orientation_range.step = 90;
  param_descr_orientation.integer_range.push_back(orientation_range);
  param_descr_orientation.read_only = true;
  constexpr int orientation_angle_default = 0;
  const int angle = declare_parameter<int>("orientation", orientation_angle_default, param_descr_orientation);
#if LIBCAMERA_VER_GE(0, 2, 0)
  const libcamera::Orientation orientation = libcamera::orientationFromRotation(angle);
#else
  if (angle != orientation_angle_default) {
    RCLCPP_WARN_STREAM(get_logger(), "parameter 'orientation' not supported on libcamera " << LIBCAMERA_VERSION_MAJOR << "." << LIBCAMERA_VERSION_MINOR);
  }
#endif

  // camera info file url
  rcl_interfaces::msg::ParameterDescriptor param_descr_camera_info_url;
  param_descr_camera_info_url.description = "camera calibration info file url";
  param_descr_camera_info_url.read_only = true;

  // camera ID
  const rclcpp::ParameterValue &camera_id =
    declare_parameter("camera", rclcpp::ParameterValue {}, param_descr_ro.set__dynamic_typing(true));

  // we cannot control the compression rate of the libcamera MJPEG stream
  // ignore "jpeg_quality" parameter for MJPEG streams
  if (libcamera::PixelFormat::fromString(format) != libcamera::formats::MJPEG) {
    rcl_interfaces::msg::ParameterDescriptor jpeg_quality_description;
    jpeg_quality_description.name = "jpeg_quality";
    jpeg_quality_description.type = rcl_interfaces::msg::ParameterType::PARAMETER_INTEGER;
    jpeg_quality_description.description = "Image quality for JPEG format";
    jpeg_quality_description.read_only = false;
    rcl_interfaces::msg::IntegerRange jpeg_range;
    jpeg_range.from_value = 1;
    jpeg_range.to_value = 100;
    jpeg_range.step = 1;
    jpeg_quality_description.integer_range = {jpeg_range};
    // default to 95
    jpeg_quality = declare_parameter<uint8_t>("jpeg_quality", 95, jpeg_quality_description);
  }

  // undistortion parameters (0 = disabled)
  declare_parameter<double>("undistort.fx", 0.0);
  declare_parameter<double>("undistort.fy", 0.0);
  declare_parameter<double>("undistort.cx", 0.0);
  declare_parameter<double>("undistort.cy", 0.0);
  declare_parameter<double>("undistort.k1", 0.0);
  declare_parameter<double>("undistort.k2", 0.0);
  declare_parameter<double>("undistort.p1", 0.0);
  declare_parameter<double>("undistort.p2", 0.0);
  declare_parameter<double>("undistort.k3", 0.0);
  declare_parameter<double>("undistort.dist_scale", 1.0);
  declare_parameter<int64_t>("undistort.out_width", 0);
  declare_parameter<int64_t>("undistort.out_height", 0);

  // use_node_time parameter
  rcl_interfaces::msg::ParameterDescriptor param_descr_use_node_time;
  param_descr_use_node_time.description = "use node time instead of sensor timestamp for image messages";
  param_descr_use_node_time.read_only = true;
  use_node_time = declare_parameter<bool>("use_node_time", false, param_descr_use_node_time);

  // publisher for raw and compressed image
  pub_image = this->create_publisher<sensor_msgs::msg::Image>("~/image_raw", 1);
  pub_image_compressed =
    this->create_publisher<sensor_msgs::msg::CompressedImage>("~/image_raw/compressed", 1);
  pub_ci = this->create_publisher<sensor_msgs::msg::CameraInfo>("~/camera_info", 1);

  // start camera manager and check for cameras
  camera_manager.start();
  if (camera_manager.cameras().empty())
    throw std::runtime_error("no cameras available");

  // get the camera
  switch (camera_id.get_type()) {
  case rclcpp::ParameterType::PARAMETER_NOT_SET:
    // use first camera as default
    camera = camera_manager.cameras().front();
    RCLCPP_INFO_STREAM(get_logger(), camera_manager);
    RCLCPP_WARN_STREAM(get_logger(),
                       "no camera selected, using default: \"" << camera->id() << "\"");
    RCLCPP_WARN_STREAM(get_logger(), "set parameter 'camera' to silence this warning");
    break;
  case rclcpp::ParameterType::PARAMETER_INTEGER:
  {
    const size_t &id = camera_id.get<rclcpp::ParameterType::PARAMETER_INTEGER>();
    if (id >= camera_manager.cameras().size()) {
      RCLCPP_INFO_STREAM(get_logger(), camera_manager);
      throw std::runtime_error("camera with id " + std::to_string(id) + " does not exist");
    }
    camera = camera_manager.cameras().at(id);
    RCLCPP_DEBUG_STREAM(get_logger(), "found camera by id: " << id);
  } break;
  case rclcpp::ParameterType::PARAMETER_STRING:
  {
    const std::string &name = camera_id.get<rclcpp::ParameterType::PARAMETER_STRING>();
    camera = camera_manager.get(name);
    if (!camera) {
      RCLCPP_INFO_STREAM(get_logger(), camera_manager);
      throw std::runtime_error("camera with name " + name + " does not exist");
    }
    RCLCPP_DEBUG_STREAM(get_logger(), "found camera by name: \"" << name << "\"");
  } break;
  default:
    RCLCPP_FATAL_STREAM(get_logger(), "unsupported camera parameter type: "
                                        << rclcpp::to_string(camera_id.get_type()));
    break;
  }

  if (!camera)
    throw std::runtime_error("failed to find camera");

  if (camera->acquire())
    throw std::runtime_error("failed to acquire camera");

  std::vector<libcamera::StreamRole> roles {role};

  // Add the RAW role if the sensor_size is defined
  if (!sensor_size.isNull() && role != libcamera::StreamRole::Raw) {
    roles.push_back(libcamera::StreamRole::Raw);
  }

  // configure camera stream
  std::unique_ptr<libcamera::CameraConfiguration> cfg =
    camera->generateConfiguration(roles);

  if (!cfg || cfg->size() != roles.size())
    throw std::runtime_error("failed to generate configuration for all roles");

#if LIBCAMERA_VER_GE(0, 2, 0)
  cfg->orientation = orientation;
#endif

  libcamera::StreamConfiguration &scfg = cfg->at(0);

  // list all camera formats, including those not supported by the ROS message
  RCLCPP_DEBUG_STREAM(get_logger(), "default " << role << " stream configuration: \"" << scfg.toString() << "\"");
  RCLCPP_DEBUG_STREAM(get_logger(), scfg.formats());

  // get common pixel formats that are supported by the camera and the node
  const libcamera::StreamFormats stream_formats = get_common_stream_formats(scfg.formats());
  const std::vector<libcamera::PixelFormat> common_fmt = stream_formats.pixelformats();

  RCLCPP_INFO_STREAM(get_logger(), stream_formats);

  if (common_fmt.empty())
    throw std::runtime_error("camera does not provide any of the supported pixel formats");

  if (format.empty()) {
    // check that the default pixel format is supported by the ROS encoding
    if (std::find(common_fmt.cbegin(), common_fmt.cend(), scfg.pixelFormat) == common_fmt.cend()) {
      // auto select first common pixel format
      RCLCPP_WARN_STREAM(get_logger(), "default pixel format (" << scfg.pixelFormat << ") not supported");
      scfg.pixelFormat = common_fmt.front();
    }

    RCLCPP_WARN_STREAM(get_logger(),
                       "no pixel format selected, auto-selecting: \"" << scfg.pixelFormat << "\"");
    RCLCPP_WARN_STREAM(get_logger(), "set parameter 'format' to silence this warning");
  }
  else {
    // get pixel format from provided string
    const libcamera::PixelFormat format_requested = libcamera::PixelFormat::fromString(format);
    if (!format_requested.isValid()) {
      throw std::runtime_error("invalid pixel format: \"" + format + "\"");
    }
    // check that the requested format is supported by camera and the node
    if (std::find(common_fmt.begin(), common_fmt.end(), format_requested) == common_fmt.end()) {
      throw std::runtime_error("unsupported pixel format \"" + format + "\"");
    }
    scfg.pixelFormat = format_requested;
  }

  RCLCPP_INFO_STREAM(get_logger(), list_format_sizes(scfg));

  if (size.isNull()) {
    RCLCPP_WARN_STREAM(get_logger(), "no dimensions selected, auto-selecting: \"" << scfg.size << "\"");
    RCLCPP_WARN_STREAM(get_logger(), "set parameter 'width' or 'height' to silence this warning");
  }
  else {
    scfg.size = size;
  }

  if (!sensor_size.isNull() && role != libcamera::StreamRole::Raw) {
    libcamera::StreamConfiguration &modecfg = cfg->at(1);
    modecfg.size = sensor_size;
    RCLCPP_INFO_STREAM(get_logger(), "Sensor mode configuration: " << modecfg.toString());
  }

  // store selected stream configuration
  const libcamera::StreamConfiguration selected_scfg = scfg;

  switch (cfg->validate()) {
  case libcamera::CameraConfiguration::Valid:
    break;
  case libcamera::CameraConfiguration::Adjusted:
#if LIBCAMERA_VER_GE(0, 2, 0)
    RCLCPP_WARN_STREAM(get_logger(), "stream configuration adjusted from \""
                                       << selected_scfg.toString() << "\" (" << orientation << ") to \"" << scfg.toString()
                                       << "\" (" << cfg->orientation << ")");
    if (cfg->orientation != orientation) {
      RCLCPP_WARN_STREAM(get_logger(), "cannot set orientation to " << orientation);
    }
#else
    RCLCPP_WARN_STREAM(get_logger(), "stream configuration adjusted from \""
                                       << selected_scfg.toString() << "\" to \"" << scfg.toString()
                                       << "\"");
#endif
    break;
  case libcamera::CameraConfiguration::Invalid:
    throw std::runtime_error("failed to validate stream configurations");
    break;
  }

  switch (camera->configure(cfg.get())) {
  case -ENODEV:
    throw std::runtime_error("configure: camera has been disconnected from the system");
  case -EACCES:
    throw std::runtime_error("configure: camera is not in a state where it can be configured");
  case -EINVAL:
    throw std::runtime_error("configure: configuration \"" + scfg.toString() + "\" is not valid");
  default:
    RCLCPP_INFO_STREAM(get_logger(), "camera \"" << camera->id() << "\" configured with "
                                                 << scfg.toString() << " stream");
    break;
  }

  // format camera name for calibration file
  const libcamera::ControlList &props = camera->properties();
  std::string cname = camera->id() + '_' + scfg.size.toString();
  if (const std::optional<std::string_view> model = props.get(libcamera::properties::Model)) {
    cname = static_cast<std::string>(model.value()) + '_' + cname;
  }
  if (!sensor_size.isNull() && role != libcamera::StreamRole::Raw)
    cname = cname + '_' + cfg->at(1).toString();

  // clean camera name of non-alphanumeric characters
  cname.erase(
    std::remove_if(cname.begin(), cname.end(), [](const char &x) { return std::isspace(x); }),
    cname.cend());
  std::replace_if(
    cname.begin(), cname.end(), [](const char &x) { return !std::isalnum(x); }, '_');

  if (!cim.setCameraName(cname))
    throw std::runtime_error("camera name must only contain alphanumeric characters");

  const std::string &camera_info_url = declare_parameter<std::string>(
    "camera_info_url", {}, param_descr_camera_info_url);
  if (!cim.loadCameraInfo(camera_info_url)) {
    if (!camera_info_url.empty()) {
      RCLCPP_WARN_STREAM(get_logger(), "failed to load camera calibration info from provided URL, using default URL");
      cim.loadCameraInfo({});
    }
  }

  parameter_handler.declare(camera->controls());

  // allocate stream buffers and create one request per buffer
  stream = scfg.stream();

  allocator = std::make_shared<libcamera::FrameBufferAllocator>(camera);
  allocator->allocate(stream);

  for (const std::unique_ptr<libcamera::FrameBuffer> &buffer : allocator->buffers(stream)) {
    std::unique_ptr<libcamera::Request> request = camera->createRequest();
    if (!request)
      throw std::runtime_error("Can't create request");

    // multiple planes of the same buffer use the same file descriptor
    size_t buffer_length = 0;
    int fd = -1;
    for (const libcamera::FrameBuffer::Plane &plane : buffer->planes()) {
      if (plane.offset == libcamera::FrameBuffer::Plane::kInvalidOffset)
        throw std::runtime_error("invalid offset");
      buffer_length = std::max<size_t>(buffer_length, plane.offset + plane.length);
      if (!plane.fd.isValid())
        throw std::runtime_error("file descriptor is not valid");
      if (fd == -1)
        fd = plane.fd.get();
      else if (fd != plane.fd.get())
        throw std::runtime_error("plane file descriptors differ");
    }

    // memory-map the frame buffer planes
    void *data = mmap(nullptr, buffer_length, PROT_READ, MAP_SHARED, fd, 0);
    if (data == MAP_FAILED)
      throw std::runtime_error("mmap failed: " + std::string(std::strerror(errno)));
    buffer_info[buffer.get()] = {data, buffer_length};

    if (request->addBuffer(stream, buffer.get()) < 0)
      throw std::runtime_error("Can't set buffer for request");

    requests.push_back(std::move(request));
  }

  // create mutexes in-place, all of them before the first thread looks its own up
  for (const std::unique_ptr<libcamera::Request> &request : requests) {
    request_mutexes[request.get()];
    request_condvars[request.get()];
    request_completed[request.get()] = false;
  }

  // create a processing thread per request
  running = true;
  for (const std::unique_ptr<libcamera::Request> &request : requests)
    request_threads.emplace_back(&CameraNode::process, this, request.get());

  // register callback
  camera->requestCompleted.connect(this, &CameraNode::requestComplete);

  // start camera with initial controls
  if (camera->start(&parameter_handler.get_control_values()))
    throw std::runtime_error("failed to start camera");

  // queue all requests
  for (std::unique_ptr<libcamera::Request> &request : requests)
    camera->queueRequest(request.get());

  // Nothing outside this process notices a camera that stopped: the topics stay,
  // the last picture stays, and the launch file restarts only what has ended.
  // Seconds are counted by ticks of this timer, not by the clock: a machine that
  // is too busy to run this process does not count.
  stall_timer = create_wall_timer(std::chrono::seconds(1), [this]() {
    const uint64_t count = frame_count;
    stall_seconds = (count == stall_frame_count) ? stall_seconds + 1 : 0;
    stall_frame_count = count;
    if (stall_seconds >= STALL_SECONDS)
      giveUp("no picture for " + std::to_string(STALL_SECONDS) + " s");
  });
}

CameraNode::~CameraNode()
{
  // stop request callbacks
  for (std::unique_ptr<libcamera::Request> &request : requests)
    camera->requestCompleted.disconnect(request.get());

  // stop request processing threads
  running = false;

  // unlock all threads (with the mutex: a thread between its check of "running"
  // and the wait would miss the notification and never end)
  for (auto &[req, condvar] : request_condvars) {
    std::unique_lock lk(request_mutexes.at(req));
    condvar.notify_all();
  }

  // wait for all currently running threads to finish
  for (std::thread &thread : request_threads)
    thread.join();

  // stop camera
  if (camera->stop())
    std::cerr << "failed to stop camera" << std::endl;
  allocator->free(stream);
  allocator.reset();
  camera->release();
  camera.reset();
  camera_manager.stop();
  for (const auto &e : buffer_info)
    if (munmap(e.second.data, e.second.size) == -1)
      std::cerr << "munmap failed: " << std::strerror(errno) << std::endl;
}

void
CameraNode::requestComplete(libcamera::Request *const request)
{
  std::unique_lock lk(request_mutexes.at(request));
  // The flag tells the thread, not the notification: on a busy machine the thread may
  // not be back in its wait yet, and a notification nobody waits for is lost. The
  // request was then never queued again, and with the last one the pictures stopped.
  request_completed.at(request) = true;
  request_condvars.at(request).notify_one();
}

// End the process so that the launch file starts the node again (respawn): that brings the
// camera back in about 3 s. A fresh start is the way back libcamera offers after "Camera
// frontend has timed out" (the camera is stopped, its requests come back cancelled).
void
CameraNode::giveUp(const std::string &reason)
{
  if (given_up.exchange(true))
    return;
  RCLCPP_FATAL_STREAM(get_logger(), "camera stopped (" << reason << "), ending the node to start it again");
  // The way out of a SIGTERM; should it hang on the stopped camera, end anyway.
  std::thread([]() {
    std::this_thread::sleep_for(std::chrono::seconds(3));
    std::_Exit(EXIT_FAILURE);
  }).detach();
  rclcpp::shutdown();
}

void
CameraNode::process(libcamera::Request *const request)
{
  while (true) {
    // block until request is available
    std::unique_lock lk(request_mutexes.at(request));
    bool &completed = request_completed.at(request);
    request_condvars.at(request).wait(lk, [&]() { return completed || !running; });
    completed = false;

    if (!running)
      return;

    if (request->status() == libcamera::Request::RequestComplete) {
      ++frame_count;
      assert(request->buffers().size() == 1);

      // get the stream and buffer from the request
      const libcamera::FrameBuffer *buffer = request->findBuffer(stream);
      const libcamera::FrameMetadata &metadata = buffer->metadata();
      size_t bytesused = 0;
      for (const libcamera::FrameMetadata::Plane &plane : metadata.planes())
        bytesused += plane.bytesused;

      // prepare message header
      std_msgs::msg::Header hdr;
      hdr.frame_id = frame_id;

      // if using sensor timestamps, get the sensor timestamp from the request metadata
      int64_t sensor_latency = 0;
      if (!use_node_time) {
        const libcamera::ControlList &req_metadata = request->metadata();
        if (const std::optional<int64_t> sensor_ts = req_metadata.get(libcamera::controls::SensorTimestamp)) {
          sensor_latency = rclcpp::Clock(RCL_STEADY_TIME).now().nanoseconds() - sensor_ts.value();
        }
        else {
          RCLCPP_WARN_STREAM_ONCE(get_logger(), "sensor timestamp not available, falling back to node time as reference");
        }
      }

      // Adjust timestamp by the sensor latency
      hdr.stamp = this->now() - rclcpp::Duration::from_nanoseconds(sensor_latency);

      // prepare image messages
      const libcamera::StreamConfiguration &cfg = stream->configuration();

      auto msg_img = std::make_unique<sensor_msgs::msg::Image>();
      auto msg_img_compressed = std::make_unique<sensor_msgs::msg::CompressedImage>();

      bool straightened = false;
      if (format_type(cfg.pixelFormat) == FormatType::RAW) {
        // raw uncompressed image
        assert(buffer_info[buffer].size == bytesused);
        msg_img->header = hdr;
        msg_img->width = cfg.size.width;
        msg_img->height = cfg.size.height;
        msg_img->step = cfg.stride;
        msg_img->encoding = get_ros_encoding(cfg.pixelFormat);
        msg_img->is_bigendian = (__BYTE_ORDER__ == __ORDER_BIG_ENDIAN__);
        msg_img->data.resize(buffer_info[buffer].size);
        memcpy(msg_img->data.data(), buffer_info[buffer].data, buffer_info[buffer].size);

        // undistort (build maps on first frame or after param change)
        {
          const int src_w = static_cast<int>(cfg.size.width);
          const int src_h = static_cast<int>(cfg.size.height);
          bool need_rebuild = false;
          {
            std::lock_guard<std::mutex> lock(undistort_mutex_);
            need_rebuild = (undistort_maps_.src_w != src_w || undistort_maps_.src_h != src_h);
          }
          if (need_rebuild) {
            build_undistort_maps(src_w, src_h);
          }
        }

        if (undistort_enabled_) {
          try {
            auto cv_img = cv_bridge::toCvCopy(*msg_img);
            cv::Mat undistorted;
            {
              std::lock_guard<std::mutex> lock(undistort_mutex_);
              cv::remap(cv_img->image, undistorted, undistort_maps_.map1, undistort_maps_.map2, cv::INTER_LINEAR);
            }
            cv_img->image = undistorted;
            *msg_img = *cv_img->toImageMsg();
            msg_img->header = hdr;
            straightened = true;
          }
          catch (const cv_bridge::Exception &e) {
            RCLCPP_ERROR_STREAM(get_logger(), "undistort failed: " << e.what());
          }
        }

        // compress to jpeg
        if (pub_image_compressed->get_subscription_count()) {
          try {
            compressImageMsg(*msg_img, *msg_img_compressed,
                             {cv::IMWRITE_JPEG_QUALITY, jpeg_quality});
          }
          catch (const cv_bridge::Exception &e) {
            RCLCPP_ERROR_STREAM(get_logger(), e.what());
          }
        }
      }
      else if (format_type(cfg.pixelFormat) == FormatType::COMPRESSED) {
        // compressed image
        assert(bytesused < buffer_info[buffer].size);
        msg_img_compressed->header = hdr;
        msg_img_compressed->format = get_ros_encoding(cfg.pixelFormat);
        msg_img_compressed->data.resize(bytesused);
        memcpy(msg_img_compressed->data.data(), buffer_info[buffer].data, bytesused);

        // decompress into raw rgb8 image
        if (pub_image->get_subscription_count())
          cv_bridge::toCvCopy(*msg_img_compressed, "rgb8")->toImageMsg(*msg_img);
      }
      else {
        throw std::runtime_error("unsupported pixel format: " +
                                 stream->configuration().pixelFormat.toString());
      }

      pub_image->publish(std::move(msg_img));
      pub_image_compressed->publish(std::move(msg_img_compressed));

      sensor_msgs::msg::CameraInfo ci = cim.getCameraInfo();
      if (straightened && !cim.isCalibrated()) {  // a calibration of the user's own comes first
        std::lock_guard<std::mutex> lock(undistort_mutex_);
        ci = undistort_maps_.info;
      }
      ci.header = hdr;
      pub_ci->publish(ci);
    }
    else if (request->status() == libcamera::Request::RequestCancelled) {
      // This node stops the camera only after its threads have ended: libcamera gave up.
      // Queued again, the request would come back cancelled at once, for ever.
      giveUp("request '" + request->toString() + "' cancelled");
      return;
    }

    // redeclare implicitly undeclared parameters
    parameter_handler.redeclare();

    // queue the request again for the next frame and update controls
    request->reuse(libcamera::Request::ReuseBuffers);
    parameter_handler.move_control_values(request->controls());
    camera->queueRequest(request);

    for (const auto &[id, value] : request->controls()) {
      const std::string &name = libcamera::controls::controls.at(id)->name();
      RCLCPP_DEBUG_STREAM(get_logger(), "applied control '" << name << "': " << (value.isNone() ? "NONE" : value.toString()));
    }
  }
}

// camera_info of the straightened picture. dist_scale below 1 leaves a part of the lens's bend in it,
// so the numbers of the lens do not fit: these five say where this picture shows a direction. Taken
// from dots all over the picture: from the dot back into the lens's own picture, from there to the
// direction it really came from. The five are linear in such pairs, least squares gives them.
static sensor_msgs::msg::CameraInfo
straightened_info(const cv::Mat &camera_matrix, const cv::Mat &lens, const cv::Mat &taken_out,
                  const cv::Mat &new_camera_matrix, int width, int height)
{
  const cv::Mat_<double> k = new_camera_matrix;
  std::vector<cv::Point3d> dots, rays;
  std::vector<cv::Point2d> raw, back, directions;
  for (int v = 0; v < height; v += 8)
    for (int u = 0; u < width; u += 8)
      dots.emplace_back((u - k(0, 2)) / k(0, 0), (v - k(1, 2)) / k(1, 1), 1.0);
  const cv::Vec3d zero;
  cv::projectPoints(dots, zero, zero, camera_matrix, taken_out, raw);
  cv::undistortPoints(raw, directions, camera_matrix, lens, cv::noArray(), cv::noArray(),
                      cv::TermCriteria(cv::TermCriteria::COUNT | cv::TermCriteria::EPS, 100, 1e-9));
  cv::convertPointsToHomogeneous(directions, rays);
  cv::projectPoints(rays, zero, zero, camera_matrix, lens, back);

  cv::Mat a, b, d;
  for (size_t i = 0; i < dots.size(); ++i) {
    // the farthest corners lie beyond what the lens's numbers can tell
    if (cv::norm(back[i] - raw[i]) > 0.5)
      continue;
    const double x = directions[i].x, y = directions[i].y, r2 = x * x + y * y, r4 = r2 * r2, r6 = r4 * r2;
    a.push_back(cv::Mat(cv::Matx<double, 1, 5>(x * r2, x * r4, 2 * x * y, r2 + 2 * x * x, x * r6)));
    a.push_back(cv::Mat(cv::Matx<double, 1, 5>(y * r2, y * r4, r2 + 2 * y * y, 2 * x * y, y * r6)));
    b.push_back(dots[i].x - x);
    b.push_back(dots[i].y - y);
  }
  cv::solve(a, b, d, cv::DECOMP_SVD);

  sensor_msgs::msg::CameraInfo info;
  info.width = width;
  info.height = height;
  info.distortion_model = sensor_msgs::distortion_models::PLUMB_BOB;
  info.d.assign(d.begin<double>(), d.end<double>());
  info.k = {k(0, 0), 0, k(0, 2), 0, k(1, 1), k(1, 2), 0, 0, 1};
  info.r = {1, 0, 0, 0, 1, 0, 0, 0, 1};
  info.p = {k(0, 0), 0, k(0, 2), 0, 0, k(1, 1), k(1, 2), 0, 0, 0, 1, 0};
  return info;
}

void
CameraNode::build_undistort_maps(int src_w, int src_h)
{
  const double fx = get_parameter("undistort.fx").as_double();
  const double fy = get_parameter("undistort.fy").as_double();
  const double cx = get_parameter("undistort.cx").as_double();
  const double cy = get_parameter("undistort.cy").as_double();
  const double scale = get_parameter("undistort.dist_scale").as_double();
  const double k1 = get_parameter("undistort.k1").as_double();
  const double k2 = get_parameter("undistort.k2").as_double();
  const double p1 = get_parameter("undistort.p1").as_double();
  const double p2 = get_parameter("undistort.p2").as_double();
  const double k3 = get_parameter("undistort.k3").as_double();
  const int out_w = static_cast<int>(get_parameter("undistort.out_width").as_int());
  const int out_h = static_cast<int>(get_parameter("undistort.out_height").as_int());

  if (fx <= 0.0 || fy <= 0.0) {
    undistort_enabled_ = false;
    return;
  }

  cv::Mat camera_matrix = (cv::Mat_<double>(3, 3) <<
    fx,  0.0, cx,
    0.0, fy,  cy,
    0.0, 0.0, 1.0);
  const cv::Mat lens = (cv::Mat_<double>(1, 5) << k1, k2, p1, p2, k3);
  const cv::Mat dist_coeffs = lens * scale;  // the part of the bend that is taken out

  const int dst_w = (out_w > 0) ? out_w : src_w;
  const int dst_h = (out_h > 0) ? out_h : src_h;

  cv::Mat new_camera_matrix = cv::getOptimalNewCameraMatrix(
    camera_matrix, dist_coeffs, cv::Size(src_w, src_h), 0.0, cv::Size(dst_w, dst_h));

  // Preserve aspect ratio: unify to the larger of fx/fy
  const double f_safe = std::max(new_camera_matrix.at<double>(0, 0), new_camera_matrix.at<double>(1, 1));
  new_camera_matrix.at<double>(0, 0) = f_safe;
  new_camera_matrix.at<double>(1, 1) = f_safe;

  std::lock_guard<std::mutex> lock(undistort_mutex_);
  cv::initUndistortRectifyMap(
    camera_matrix, dist_coeffs, cv::Mat(), new_camera_matrix,
    cv::Size(dst_w, dst_h), CV_16SC2, undistort_maps_.map1, undistort_maps_.map2);
  undistort_maps_.src_w = src_w;
  undistort_maps_.src_h = src_h;
  undistort_maps_.out_w = dst_w;
  undistort_maps_.out_h = dst_h;
  undistort_maps_.info = straightened_info(camera_matrix, lens, dist_coeffs, new_camera_matrix, dst_w, dst_h);
  undistort_enabled_ = true;

  RCLCPP_INFO_STREAM(get_logger(),
    "undistort maps built: " << src_w << "x" << src_h
    << " -> " << dst_w << "x" << dst_h
    << ", k1=" << k1 * scale << " scale=" << scale);
}

void
CameraNode::postParameterChange(const std::vector<rclcpp::Parameter> &parameters)
{
  // check non-control parameters
  for (const rclcpp::Parameter &parameter : parameters) {
    if (parameter.get_name() == "jpeg_quality") {
      jpeg_quality = parameter.get_parameter_value().get<uint8_t>();
    }
    else if (parameter.get_name().rfind("undistort.", 0) == 0) {
      // Invalidate maps when undistort parameters change (rebuild on next frame)
      std::lock_guard<std::mutex> lock(undistort_mutex_);
      undistort_maps_.src_w = 0;
    }
  }
}

#ifndef RCLCPP_HAS_PARAM_EXT_CB
rcl_interfaces::msg::SetParametersResult
CameraNode::onParameterChange(const std::vector<rclcpp::Parameter> &parameters)
{
  postParameterChange(parameters);

  rcl_interfaces::msg::SetParametersResult result;
  result.successful = true;
  return result;
}
#endif

} // namespace camera

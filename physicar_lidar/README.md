# physicar_lidar

The LiDAR node of the robot: [rplidar_ros](https://github.com/Slamtec/rplidar_ros) by Slamtec (BSD-2-Clause,
see [LICENSE](LICENSE)), as modified by AI Castle Inc. Only the node and the maker's SDK (`sdk/`) are kept.
`physicar_bringup/launch/real.launch.py` starts it as `rplidar_node` with the settings of
`physicar_bringup/config/driver_params.yaml`; it publishes `/scan`.

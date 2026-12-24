#!/bin/bash
# RViz opened without a file (`rviz2` in a terminal) shows the robot: its frames and the laser scan around it.
# RViz's own view asks for the frame "map", which exists only while SLAM or Nav2 runs, and as long as RViz has no
# settings file it prints a red [ERROR]. Both files belong to the user, RViz saves into them: only what is missing
# (or was emptied by a power cut) is laid down. Run at every start (robot: physicar.sh, simulator: entrypoint.sh).
HERE="$(cd "$(dirname "$0")" && pwd)"
mkdir -p ~/.rviz2
[ -s ~/.rviz2/default.rviz ] || cp "$HERE/rviz-default.rviz" ~/.rviz2/default.rviz
[ -s ~/.rviz2/persistent_settings ] || echo 'Last Image Dir: ""' > ~/.rviz2/persistent_settings

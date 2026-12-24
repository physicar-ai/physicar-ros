#!/usr/bin/env bash
# The ROS 2 packages of a new installation come from ONE dated snapshot of the ROS repository, so an image holds the
# packages that were tested and not whatever was published that day. (packages.ros.org has only the newest build of
# each package: robot_localization 3.11 came into the simulator image that way in 2026-12, and odometry stood still.)
# Run by install-real.sh and install-sim.sh; the image of the simulator itself copies this file and the key out of the
# finished workspace image. updater.sh never runs it: installed machines keep their packages.
#
# To move to newer packages:
#   1. take a date from http://snapshots.ros.org/lyrical/ and change the line below
#   2. build a test image, compare its packages with the image in use, read what changed
#   3. run the behaviour checks on it: odometry, sensors, navigation, tutorials, agent tools
#   4. release; the next simulator image and the next robot installation take it
ROS_SNAPSHOT=2026-12-04

# ros-snapshot.asc = the key that signs the snapshots (packages.ros.org has another one): "ROS Snapshot builder",
# 4B63 CF8F DE49 746E 98FA  01DD AD19 BAB3 CBF1 25EA, compared on 2026-12-23 with the fingerprint on
# https://docs.ros.org/en/rolling/Get-Started/Installation/Snapshot-Repository.html
# It expires on 2027-06-01. ROS has prolonged it every time so far: then get it again as that page says and replace the file.

set -euo pipefail
KEY="$(cd "$(dirname "$0")" && pwd)/ros-snapshot.asc"   # installed machines read it from here: a release that renews it reaches them; never move or rename it
LIST=/etc/apt/sources.list.d/ros2.list
. /etc/os-release
echo "deb [arch=$(dpkg --print-architecture) signed-by=$KEY] http://snapshots.ros.org/lyrical/$ROS_SNAPSHOT/ubuntu $VERSION_CODENAME main" > "$LIST"

# Only this list, and every error counts: a plain `apt-get update` ends well when a server is away, and the install after
# it says no more than "Unable to locate package".
for try in 1 2 3 4 5 6; do
  apt-get update --error-on=any -o Dir::Etc::sourcelist="$LIST" -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0 && exit 0
  echo "  ROS snapshot $ROS_SNAPSHOT could not be read (attempt $try/6)"
  [ $try = 6 ] || sleep 10
done
echo "ERROR: the ROS packages of $ROS_SNAPSHOT could not be read from snapshots.ros.org (apt's reason is above: no internet,"
echo "       server down, wrong date or key). Nothing of ROS was installed. Re-run the installation later; do not switch to"
echo "       packages.ros.org, it has other versions than the ones tested."
exit 1

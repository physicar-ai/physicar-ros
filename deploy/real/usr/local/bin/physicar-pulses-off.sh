#!/usr/bin/env bash
# physicar-pulses-off.sh — the motor controller (GPIO13) and the steering servo (GPIO12) when the driver is gone.
#
# The PWM hardware goes on without any process. A driver that was killed leaves its last throttle on, so the
# throttle goes to neutral here. When the computer goes down as well, the chip reset cuts the pulse it finds,
# which the motor controller can take for a throttle command: the wheels jump. So the pulses end here, between
# two of them. While the computer stays on they go on: a motor controller that misses them may beep or want
# a longer neutral before it drives again.
# Called when the driver is gone (real.launch.py) and when the service has stopped (physicar.service).

# systemd runs this as soon as the start script is gone: a driver that is still ending finishes first
# (at most 1.5 s, one that hangs is not waited for: the service gives this script 3 s)
timeout 1.5 bash -c 'while pgrep -x physicar_driver >/dev/null; do sleep 0.05; done'

# "stopping" at a restart or power-off; no answer = the system bus is gone already, also then
case "$(timeout 0.5 systemctl is-system-running 2>/dev/null)" in
  running|degraded|starting|initializing|maintenance) going_down=false ;;
  *) going_down=true ;;
esac

for chip in /sys/class/pwm/pwmchip*; do
  case "$(readlink -f "$chip/device")" in *1f00098000.pwm) ;; *) continue ;; esac
  if [ "$(cat "$chip/pwm1/duty_cycle" 2>/dev/null || echo 0)" != 0 ]; then
    echo 1500000 > "$chip/pwm1/duty_cycle"
    $going_down && sleep 0.1
  fi
  $going_down || continue
  # duty 0, not enable=0: the chip takes a new duty when the running period is complete, enable=0 cuts the pulse
  for ch in pwm0 pwm1; do
    [ -d "$chip/$ch" ] && echo 0 > "$chip/$ch/duty_cycle"
  done
done
exit 0

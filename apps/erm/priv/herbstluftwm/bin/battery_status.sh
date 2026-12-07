#!/bin/bash
# Get battery percentage
capacity=$(cat /sys/class/power_supply/BAT0/capacity)
# Get status (Charging, Discharging, Full, etc.)
status=$(cat /sys/class/power_supply/BAT0/status)

if [ "$status" = "Charging" ]; then
    echo "⚡ $capacity%"
else
    echo "🔋 $capacity%"
fi

#!/bin/bash
# SMART metrics collection script for Prometheus node_exporter textfile collector
# Outputs metrics to /var/lib/prometheus/node-exporter/smartmon.prom

set -eu

OUTPUT_FILE="/var/lib/prometheus/node-exporter/smartmon.prom"
SMARTCTL="/usr/sbin/smartctl"

# Temporary file for atomic write
TEMP_FILE=$(mktemp)
trap "rm -f $TEMP_FILE" EXIT

# Get list of devices
DEVICES=$($SMARTCTL --scan | awk '{print $1}')

{
    echo "# HELP smartmon_device_smart_healthy SMART health status (1 = healthy, 0 = unhealthy)"
    echo "# TYPE smartmon_device_smart_healthy gauge"

    echo "# HELP smartmon_device_temperature_celsius Drive temperature in Celsius"
    echo "# TYPE smartmon_device_temperature_celsius gauge"

    echo "# HELP smartmon_device_reallocated_sector_count Count of reallocated sectors"
    echo "# TYPE smartmon_device_reallocated_sector_count gauge"

    echo "# HELP smartmon_device_current_pending_sector_count Count of pending sectors"
    echo "# TYPE smartmon_device_current_pending_sector_count gauge"

    echo "# HELP smartmon_device_offline_uncorrectable_count Count of offline uncorrectable sectors"
    echo "# TYPE smartmon_device_offline_uncorrectable_count gauge"

    echo "# HELP smartmon_device_power_on_hours Total power on hours"
    echo "# TYPE smartmon_device_power_on_hours gauge"

    for device in $DEVICES; do
        # Skip non-disk devices
        [[ "$device" =~ ^/dev/sd ]] || continue

        disk_name=$(basename "$device")

        # Get SMART health status
        if $SMARTCTL -H "$device" 2>/dev/null | grep -q "PASSED\|OK"; then
            health=1
        else
            health=0
        fi
        echo "smartmon_device_smart_healthy{device=\"$disk_name\"} $health"

        # Get SMART attributes
        smart_output=$($SMARTCTL -A "$device" 2>/dev/null || true)

        # Temperature (ID 194 or 190)
        temp=$(echo "$smart_output" | awk '/^194|^190/ {print $10}' | head -1)
        if [[ -n "$temp" && "$temp" =~ ^[0-9]+$ ]]; then
            echo "smartmon_device_temperature_celsius{device=\"$disk_name\"} $temp"
        fi

        # Reallocated Sector Count (ID 5)
        reallocated=$(echo "$smart_output" | awk '/^  5/ {print $10}')
        if [[ -n "$reallocated" && "$reallocated" =~ ^[0-9]+$ ]]; then
            echo "smartmon_device_reallocated_sector_count{device=\"$disk_name\"} $reallocated"
        fi

        # Current Pending Sector Count (ID 197)
        pending=$(echo "$smart_output" | awk '/^197/ {print $10}')
        if [[ -n "$pending" && "$pending" =~ ^[0-9]+$ ]]; then
            echo "smartmon_device_current_pending_sector_count{device=\"$disk_name\"} $pending"
        fi

        # Offline Uncorrectable (ID 198)
        uncorrectable=$(echo "$smart_output" | awk '/^198/ {print $10}')
        if [[ -n "$uncorrectable" && "$uncorrectable" =~ ^[0-9]+$ ]]; then
            echo "smartmon_device_offline_uncorrectable_count{device=\"$disk_name\"} $uncorrectable"
        fi

        # Power On Hours (ID 9)
        power_hours=$(echo "$smart_output" | awk '/^  9/ {print $10}')
        if [[ -n "$power_hours" && "$power_hours" =~ ^[0-9]+$ ]]; then
            echo "smartmon_device_power_on_hours{device=\"$disk_name\"} $power_hours"
        fi
    done
} > "$TEMP_FILE"

# Atomic move to output file
mv "$TEMP_FILE" "$OUTPUT_FILE"
chmod 644 "$OUTPUT_FILE"

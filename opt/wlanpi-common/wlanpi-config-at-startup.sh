#!/bin/bash

# Applies platform specific settings to WLAN Pi R4, R5, M4, Pro at startup time

# Author: Jiri Brejcha, jirka@jiribrejcha.net, @jiribrejcha

# Fail on script errors
set -e

SCRIPT_NAME="$(basename "$0")"
WAVESHARE_FILE="/boot/waveshare"
EEPROM_FILE="/opt/wlanpi-common/r4-eeprom-boot.conf"
REQUIRES_REBOOT=0

if [ -d "/boot/firmware" ]; then
    CONFIG_FILE="/boot/firmware/config.txt"
elif [ -d "/boot" ]; then
    CONFIG_FILE="/boot/config.txt"
else
    echo "ERROR: Boot not found"
    exit 1
fi

# Shows help
show_help(){
    echo "Applies platform specific settings to WLAN Pi R4 and M4 at startup time"
    echo
    echo "Usage:"
    echo "  $SCRIPT_NAME"
    echo
    echo "Options:"
    echo "  -d, --debug    Enable debugging output"
    echo "  -h, --help     Show this screen"
    echo
    exit 0
}

# Pass debug argument to the script to enable debugging output
DEBUG=0
while [[ "$#" -gt 0 ]]; do
    case $1 in
        -d|--debug) DEBUG=1 ;;
        -h|--help) show_help ;;
        *) echo "Unknown parameter passed: $1"; exit 1 ;;
    esac
    shift
done

# Displays debug output
debugger() {
    if [ "$DEBUG" -ne 0 ];then
      echo "Debugger: $1"
      read -p "Press key to continue..."
    fi
}

# Reboot reasons have to reach the journal by default. Diagnosing the
# unnecessary-reboot report needed debug output enabled and the problem
# reproduced, which is exactly what we cannot ask of a user.
log_reason() {
    logger "wlanpi-config-at-startup: $1"
    debugger "$1"
}

# Count USB devices from sysfs instead of lsusb: lsusb reads the
# string-descriptor attributes (e.g. /sys/bus/usb/devices/*/product) which
# block for tens of seconds while a hub port retries enumeration. The sysfs
# count is identical (root hubs plus downstream devices) and still sees the
# hub, so host mode is detected even while a port is stuck.
usb_device_count() {
    find /sys/bus/usb/devices -maxdepth 1 -mindepth 1 ! -name "*:*" 2>/dev/null | wc -l
}

# BCM2711 needs a constrained inbound PCIe window for adapters with a 32-bit
# DMA mask. Apply the same conditional policy to every CM4-based WLAN Pi.
# IDs come from sysfs, the same files lspci reads: pciutils is not a
# dependency of this package, and without it every card looked unmatched.
configure_pcie_32bit_dma() {
    local dev vendor device class id ids="" card=0 match=0
    for dev in "${PCI_DEVICES_DIR:-/sys/bus/pci/devices}"/*; do
        # Each read is guarded: a device can vanish mid-loop (a failing link),
        # and an unguarded failure would abort this set -e script.
        vendor=$(cat "$dev/vendor" 2>/dev/null) || continue
        device=$(cat "$dev/device" 2>/dev/null) || continue
        class=$(cat "$dev/class" 2>/dev/null) || class=""
        id="${vendor#0x}:${device#0x}"
        ids="$ids $id"
        # Bridges (root port, the Pro's PCIe switch) and the Pro's onboard
        # VL805 USB controller are always there; anything else is a card.
        case "$class" in 0x0604*) continue ;; esac
        if [ "$id" != "1106:3483" ] || [ "${BOARD:-}" != "WLAN Pi Pro" ]; then
            card=1
        fi
    done
    if echo "$ids" | grep -q -E "14c3:0608|14c3:0616|14c3:7925|17cb:1107"; then
        match=1
    fi
    if [ "$match" -eq 0 ] && [ "$card" -eq 0 ]; then
        # An empty slot and a fitted card whose PCIe link failed look the same,
        # and neither needs the overlay changed; toggling it only added a
        # reboot. A card that stopped linking needs a power cycle, since a
        # reboot keeps it powered.
        log_reason "no PCIe card found, leaving pcie-32bit-dma unchanged; if an M.2 radio is fitted, remove power to reset it" || true
        return 0
    fi
    if [ "$match" -eq 1 ]; then
        if ! sed -n '/\[cm4\]/,/\[*\]/p' "$CONFIG_FILE" | grep -q "^\s*dtoverlay=pcie-32bit-dma"; then
            debugger "pcie-32bit-dma overlay not enabled in cm4 config section, enabling it now"
            if sed -n '/\[cm4\]/,/\[*\]/p' "$CONFIG_FILE" | grep -q "^\s*#dtoverlay=pcie-32bit-dma"; then
                sed -i "s/^\s*#dtoverlay=pcie-32bit-dma/dtoverlay=pcie-32bit-dma/" "$CONFIG_FILE"
            else
                sed -i "s/\[cm4\]/&\n# Allows PCIe adapters with 32-bit DMA masks to work\ndtoverlay=pcie-32bit-dma\n/" "$CONFIG_FILE"
            fi
            REQUIRES_REBOOT=1
        else
            debugger "pcie-32bit-dma overlay is already enabled, no action needed"
        fi
    elif sed -n '/\[cm4\]/,/\[*\]/p' "$CONFIG_FILE" | grep -q "^\s*dtoverlay=pcie-32bit-dma"; then
        debugger "pcie-32bit-dma is enabled but no matching PCIe adapter is present, disabling it now"
        sed -i "s/^\s*dtoverlay=pcie-32bit-dma/#dtoverlay=pcie-32bit-dma/" "$CONFIG_FILE"
        REQUIRES_REBOOT=1
    fi
}

# The onboard Wi-Fi (brcmfmac) on the Pi 4 and Pi 5 has no monitor mode. Left
# on, the onboard radio takes wlan0 and the USB adapter the WLAN Pi apps
# default to becomes wlan1. The bullseye images disabled the radio under
# [pi4]; later images shipped without that line. A commented-out line keeps the
# onboard radio on. The firmware's overlay_map loads disable-wifi-pi5 for
# disable-wifi on the Pi 5.
disable_onboard_wifi() {
    local filter=$1
    # Never create config.txt: later R4 edits would find no [cm4] and queue
    # a reboot on every boot.
    [ -f "$CONFIG_FILE" ] || return 0
    # ponytail: tracks only the latest filter line, so [tryboot] then [pi4]
    # reads as unconditional (and [pi4] then [tryboot] as absent). Track
    # filter types if a config ever relies on combined filters.
    if awk -v filter="$filter" '
        BEGIN { on = 1 }
        /^[ \t]*\[/ { on = ($0 ~ "^[ \t]*\\[(all|" filter ")\\][ \t]*$"); next }
        on && /^[ \t]*(#[ \t]*)?dtoverlay=disable-wifi[ \t]*$/ { found = 1 }
        END { exit !found }
    ' "$CONFIG_FILE"; then
        debugger "dtoverlay=disable-wifi is set or commented out for [$filter], no action needed"
        return 0
    fi
    log_reason "disabling the onboard Wi-Fi under [$filter] so the USB adapter is wlan0" || true
    # Appended after the kernel package's marked block, which it deletes and
    # re-appends on upgrade; the trailing [all] keeps anything appended later
    # unfiltered.
    printf '\n[%s]\n# Onboard Wi-Fi has no monitor mode. Comment out to keep it on.\ndtoverlay=disable-wifi\n[all]\n' "$filter" >> "$CONFIG_FILE"
    REQUIRES_REBOOT=1
}

# USB OTG networking on the Pi 4B's USB-C port needs the dwc2 controller in
# peripheral mode. The bullseye images set it under [pi4]; later images shipped
# without it. [pi4] also matches the CM4 boards, whose USB mode is set under
# [cm4], so the block filters on the 4B's board type. A commented-out line
# keeps it off.
enable_r4_usb_otg() {
    [ -f "$CONFIG_FILE" ] || return 0
    # ponytail: same single-filter tracking as disable_onboard_wifi.
    if awk '
        BEGIN { on = 1 }
        /^[ \t]*\[/ { on = ($0 ~ /^[ \t]*\[(all|pi4|board-type=0x11)\][ \t]*$/); next }
        on && /^[ \t]*(#[ \t]*)?dtoverlay=dwc2([ \t,]|$)/ { found = 1 }
        END { exit !found }
    ' "$CONFIG_FILE"; then
        debugger "dtoverlay=dwc2 is set or commented out for the Pi 4B, no action needed"
        return 0
    fi
    log_reason "enabling USB OTG networking on the Pi 4's USB-C port" || true
    printf '\n[board-type=0x11]\n# USB OTG networking on the USB-C port. Comment out to turn it off.\ndtoverlay=dwc2,dr_mode=peripheral\n[all]\n' >> "$CONFIG_FILE"
    REQUIRES_REBOOT=1
}

# The image ships the Pro's overlays commented out under [cm4] so the M4 boots without them.
enable_pro_overlay() {
    local prefix=$1 line=$2
    grep -q -E "^\s*$prefix" "$CONFIG_FILE" && return 0
    log_reason "enabling the Pro overlay $line" || true
    if grep -q -E "^\s*#\s*$prefix" "$CONFIG_FILE"; then
        sed -i -E "s/^\s*#\s*($prefix)/\1/" "$CONFIG_FILE"
    else
        sed -i "s/\[cm4\]/&\n$line/" "$CONFIG_FILE"
    fi
    REQUIRES_REBOOT=1
}

# Set baud rate for WLAN Pi Go discover port
stty -F /dev/ttyAMA0 115200 2>/dev/null || true

# Get WLAN Pi specs
SPECS=$(wlanpi-model)
MODEL=$(echo "$SPECS" | grep "Model:" | cut -d ":" -f2 | xargs)
BOARD=$(echo "$SPECS" | grep "Main board:" | cut -d ":" -f2 | xargs)

if [ -z "$MODEL" ]; then
    echo "ERROR: wlanpi-model returned no model" >&2
    exit 1
fi

# Publish the model before platform changes can restart services or reboot.
MODEL_CACHE_TMP=$(mktemp /etc/.wlanpi-model.XXXXXX)
trap 'rm -f "$MODEL_CACHE_TMP"' EXIT
printf '%s\n' "$MODEL" > "$MODEL_CACHE_TMP"
chmod 0644 "$MODEL_CACHE_TMP"
mv -- "$MODEL_CACHE_TMP" /etc/wlanpi-model
trap - EXIT

debugger "Detected WLAN Pi board: $BOARD"

case "$BOARD" in
    "Mcuzone M4" | "Mcuzone M4+" | "WLAN Pi Pro") configure_pcie_32bit_dma ;;
esac

########## R4 ##########

# Apply RPi4 platform specific settings
if [[ "$BOARD" =~ "Raspberry Pi 4" ]]; then
    echo "Applying WLAN Pi R4 settings"

    disable_onboard_wifi pi4

    # Disable Bluetooth on USB adapters, use RPi4 Bluetooth built into the SoC instead, prevents hci0 and hci1 confusion
    if [ ! -f "/etc/modprobe.d/blacklist-btusb.conf" ]; then
        echo "blacklist btusb" > /etc/modprobe.d/blacklist-btusb.conf
        REQUIRES_REBOOT=1
    fi

    # Update EEPROM so that RPi4 powers down after shutdown
    if [ -f "$EEPROM_FILE" ]; then
        debugger "EEPROM file found, continuing"
        if rpi-eeprom-config | grep -q "POWER_OFF_ON_HALT=1" && rpi-eeprom-config | grep -q "WAKE_ON_GPIO=0" ; then
            debugger "EEPROM is already correctly configured, no action needed"
        else
            debugger "EEPROM needs to be updated, configuring it now"
            rpi-eeprom-config --apply "$EEPROM_FILE"
            REQUIRES_REBOOT=1
        fi
    fi

    # Set USB 2.0 controller OTG mode to 0
    if grep -q -E "^\s*otg_mode=1" $CONFIG_FILE; then
        debugger "Setting otg_mode to 0"
        sed -i "s/^\s*otg_mode=1/otg_mode=0/" $CONFIG_FILE
        REQUIRES_REBOOT=1
    elif grep -q -E "^\s*otg_mode=0" $CONFIG_FILE; then
        debugger "otg_mode is already set to 0, no action needed"
    else
        debugger "otg_mode line not found in config file, creating a new line in CM4 section"
        sed -i "s/\[cm4\]/&\notg_mode=0/" $CONFIG_FILE
        REQUIRES_REBOOT=1
    fi

    enable_r4_usb_otg

fi

if [[ "$BOARD" =~ "Raspberry Pi 5" ]]; then
    echo "Applying WLAN Pi R5 settings"

    disable_onboard_wifi pi5
fi

########## M4 ##########

# Apply M4 platform specific settings
if [[ "$BOARD" == "Mcuzone M4" ]]; then
    echo "Applying WLAN Pi M4 settings"

    # Enable Waveshare display
    if [ ! -f "$WAVESHARE_FILE" ]; then
        debugger "Creating Waveshare file to enable display and buttons"
        touch "$WAVESHARE_FILE"
    else
        debugger "Waveshare file already exists, no action needed"
    fi

    # If WLAN Pi Pro fan controller is enabled, disable the controller
    if grep -q -E "^\s*dtoverlay=gpio-fan,gpiopin=26" $CONFIG_FILE; then
        debugger "Fan controller is enabled, disabling it now"
        sed -i "s/^\s*dtoverlay=gpio-fan,gpiopin=26/#dtoverlay=gpio-fan,gpiopin=26/" $CONFIG_FILE
        REQUIRES_REBOOT=1
    else
        debugger "Fan controller is already disabled, no action needed"
    fi

    # Set USB 2.0 controller OTG mode to 1
    if grep -q -E "^\s*#\s*otg_mode=1" $CONFIG_FILE; then
        debugger "Setting otg_mode to 1 by uncommenting the config line"
        sed -i "s/^\s*#\s*otg_mode=1/otg_mode=1/" $CONFIG_FILE
        REQUIRES_REBOOT=1
    elif grep -q -E "^\s*otg_mode=1" $CONFIG_FILE; then
        debugger "otg_mode is already set to 1, no action needed"
    else
        debugger "otg_mode line not found in config file, creating a new line in CM4 section"
        sed -i "s/\[cm4\]/&\notg_mode=1/" $CONFIG_FILE
        REQUIRES_REBOOT=1
    fi

    # Set USB ports to host mode
    CM4_LINE_NUMBER=$(grep -n "\[cm4\]" $CONFIG_FILE | cut -d ":" -f1)
    LINES_BELOW_CM4=$(sed -n '/\[cm4\]/,/\[*\]/p' $CONFIG_FILE | grep -n "dtoverlay=dwc2,dr_mode=otg" | cut -d ":" -f1)
    if [[ $CM4_LINE_NUMBER -gt 0 ]] && [[ $LINES_BELOW_CM4 -gt 0 ]]; then
        DR_MODE_LINE_NUMBER=$(($CM4_LINE_NUMBER + $LINES_BELOW_CM4 - 1))
        debugger "Found \"dtoverlay=dwc2,dr_mode=otg\" CM4 config on line $DR_MODE_LINE_NUMBER"
        debugger "Setting CM4 USB to host mode"
        sed -i "${DR_MODE_LINE_NUMBER}s/.*/dtoverlay=dwc2,dr_mode=host/" $CONFIG_FILE
        REQUIRES_REBOOT=1
    elif ! sed -n '/\[cm4\]/,/\[*\]/p' $CONFIG_FILE | grep -q "^\s*dtoverlay=dwc2,dr_mode=host"; then
        debugger "USB mode setting not found in config file, creating a new line in CM4 section"
        sed -i "s/\[cm4\]/&\ndtoverlay=dwc2,dr_mode=host\n/" $CONFIG_FILE
        REQUIRES_REBOOT=1
    else
        debugger "USB mode is already set to host mode, no action needed"
    fi

    # Disable RTC
    if grep -q -E "^\s*dtoverlay=i2c-rtc,pcf85063a,addr=0x51" $CONFIG_FILE; then
        debugger "RTC is enabled, disabling it now"
        sed -i "s/^\s*dtoverlay=i2c-rtc,pcf85063a,addr=0x51/#dtoverlay=i2c-rtc,pcf85063a,addr=0x51/" $CONFIG_FILE
        REQUIRES_REBOOT=1
    else
        debugger "RTC is already disabled, no action needed"
    fi

    # Disable battery gauge
    if grep -q -E "^\s*dtoverlay=battery_gauge" $CONFIG_FILE; then
        debugger "Battery gauge is enabled, disabling it now"
        sed -i "s/^\s*dtoverlay=battery_gauge/#dtoverlay=battery_gauge/" $CONFIG_FILE
        REQUIRES_REBOOT=1
    else
        debugger "Battery gauge is already disabled, no action needed"
    fi

fi

########## M4+ ##########

# Apply M4+ platform specific settings
if [[ "$BOARD" == "Mcuzone M4+" ]]; then
    echo "Applying WLAN Pi M4+ settings"

    # Check if OTG link is active
    otg_link_active() {
        # Allow time for the USB gadget service to bind the UDC and for the
        # attached host to enumerate at boot; judging too early causes a
        # false "OTG isn't working" and an unwanted flip back to host mode
        for _ in {1..30}; do
            # Host has enumerated and configured our gadget - definitive
            # sign the OTG link works, even before any IP traffic flows
            udc_state=$(cat /sys/class/udc/*/state 2>/dev/null | head -n 1)
            if [ "$udc_state" = "configured" ]; then
                debugger "OTG link is active, gadget is in configured state"
                return 0
            fi

            # Get the number of received packets
            rx_packets=$(ip -s link show usb0 2>/dev/null | awk '/RX:/{getline; print $2}')

            # Check if at least 1 packet was received
            if [ -n "$rx_packets" ] && [ "$rx_packets" -gt 1 ]; then
                debugger "OTG link is active, more than 1 packet received"
                return 0
            fi
            sleep 1
        done
        debugger "OTG link isn't operational"
        return 1
    }

    # Enable Waveshare display
    if [ ! -f "$WAVESHARE_FILE" ]; then
        debugger "Creating Waveshare file to enable display and buttons"
        touch "$WAVESHARE_FILE"
    else
        debugger "Waveshare file already exists, no action needed"
    fi

    # If WLAN Pi Pro fan controller is enabled, disable the controller
    if grep -q -E "^\s*dtoverlay=gpio-fan,gpiopin=26" $CONFIG_FILE; then
        debugger "Fan controller is enabled, disabling it now"
        sed -i "s/^\s*dtoverlay=gpio-fan,gpiopin=26/#dtoverlay=gpio-fan,gpiopin=26/" $CONFIG_FILE
        REQUIRES_REBOOT=1
    else
        debugger "Fan controller is already disabled, no action needed"
    fi

    # Disable RTC
    if grep -q -E "^\s*dtoverlay=i2c-rtc,pcf85063a,addr=0x51" $CONFIG_FILE; then
        debugger "RTC is enabled, disabling it now"
        sed -i "s/^\s*dtoverlay=i2c-rtc,pcf85063a,addr=0x51/#dtoverlay=i2c-rtc,pcf85063a,addr=0x51/" $CONFIG_FILE
        REQUIRES_REBOOT=1
    else
        debugger "RTC is already disabled, no action needed"
    fi

    # Disable battery gauge
    if grep -q -E "^\s*dtoverlay=battery_gauge" $CONFIG_FILE; then
        debugger "Battery gauge is enabled, disabling it now"
        sed -i "s/^\s*dtoverlay=battery_gauge/#dtoverlay=battery_gauge/" $CONFIG_FILE
        REQUIRES_REBOOT=1
    else
        debugger "Battery gauge is already disabled, no action needed"
    fi

    # Detect host/OTG USB mode switch position and change USB mode if needed.
    if [ "$(usb_device_count)" -eq 1 ]; then
        debugger "Detected 1 USB device"

        if otg_link_active; then
            log_reason "Operating correctly in USB OTG mode, no action needed"
        elif grep -q -E "^\s*otg_mode=1" $CONFIG_FILE ; then
                # otg_link_active() waits up to 30 seconds for the gadget. The
                # hub can enumerate during that wait, which means host mode is
                # fine and flipping to OTG would reboot for nothing, so re-read
                # the topology before acting on the earlier count.
                if [ "$(usb_device_count)" -gt 1 ]; then
                    log_reason "USB host mode is working, no action needed"
                    rm -f /etc/wlanpi-stay-in-host-mode
                elif [ -f /etc/wlanpi-stay-in-host-mode ]; then
                    log_reason "Staying in host mode and removing force host mode file"
                    rm -f /etc/wlanpi-stay-in-host-mode
                else
                    log_reason "Host mode is enabled in configuration but not working; switching to OTG mode and rebooting"
                    # otg_mode must be explicitly 0: commenting the line out is
                    # not enough because recent CM4 firmware defaults to routing
                    # USB to the XHCI host controller, which leaves the DWC2
                    # device tree node disabled so no gadget UDC can appear
                    sed -i "s/^\s*otg_mode=1/otg_mode=0/" $CONFIG_FILE
                    # DWC2 must be in otg mode (not host) so it can take the
                    # peripheral role selected by the M4+ hardware switch
                    sed -i "/\[cm4\]/,/^\[/ s/^\s*dtoverlay=dwc2,dr_mode=host/dtoverlay=dwc2,dr_mode=otg/" $CONFIG_FILE
                    REQUIRES_REBOOT=1
                fi
        elif ! grep -q -E "^\s*otg_mode=1" $CONFIG_FILE ; then
                log_reason "OTG mode is enabled in configuration but not working; switching to host mode and rebooting"
                if grep -q -E "^\s*(#\s*)?otg_mode=" $CONFIG_FILE; then
                    debugger "Setting otg_mode=1 to enable host mode"
                    sed -i "s/^\s*#\?\s*otg_mode=[01]/otg_mode=1/" $CONFIG_FILE
                else
                    debugger "otg_mode line not found in config file, creating a new line in [cm4] section"
                    sed -i "s/\[cm4\]/&\notg_mode=1/" $CONFIG_FILE
                fi
                sed -i "/\[cm4\]/,/^\[/ s/^\s*dtoverlay=dwc2,dr_mode=otg/dtoverlay=dwc2,dr_mode=host/" $CONFIG_FILE
                debugger "Creating force host mode file"
                touch /etc/wlanpi-stay-in-host-mode
                REQUIRES_REBOOT=1
        fi
    else
        # More than one USB device means the hub is enumerated, so host mode
        # is working fine.
        log_reason "USB host mode is working, no action needed"
        rm -f /etc/wlanpi-stay-in-host-mode
    fi
fi


########## Go ##########

# Apply Go platform specific settings
if [[ "$BOARD" == "Oscium Go" ]]; then
    echo "Detected WLAN Pi Go"
fi


########## Pro ##########

# Apply WLAN Pi Pro platform specific settings
if [[ "$BOARD" == "WLAN Pi Pro" ]]; then
    echo "Applying WLAN Pi Pro settings"

    # Enable PCIe on WLAN Pi Pro if disabled. We disabled PCIe at boot by default as a workaround for M4.
    if grep -q -E "\s*dtparam=pcie=off" $CONFIG_FILE; then
        sed -i "s/\s*dtparam=pcie=off/dtparam=pcie=on/" $CONFIG_FILE
        debugger "PCIe is disabled, enabling it now"
        REQUIRES_REBOOT=1
    else
        debugger "PCIe is already enabled, no action needed"
    fi

    # Set USB 2.0 controller OTG mode to 0
    if grep -q -E "^\s*otg_mode=1" $CONFIG_FILE; then
        debugger "Setting otg_mode to 0"
        sed -i "s/^\s*otg_mode=1/otg_mode=0/" $CONFIG_FILE
        REQUIRES_REBOOT=1
    elif grep -q -E "^\s*otg_mode=0" $CONFIG_FILE; then
        debugger "otg_mode is already set to 0, no action needed"
    else
        debugger "otg_mode line not found in config file, creating a new line in CM4 section"
        sed -i "s/\[cm4\]/&\notg_mode=0/" $CONFIG_FILE
        REQUIRES_REBOOT=1
    fi

    # Set USB ports to OTG mode
    CM4_LINE_NUMBER=$(grep -n "\[cm4\]" $CONFIG_FILE | cut -d ":" -f1)
    LINES_BELOW_CM4=$(sed -n '/\[cm4\]/,/\[*\]/p' $CONFIG_FILE | grep -n "dtoverlay=dwc2,dr_mode=host" | cut -d ":" -f1)
    if [[ $CM4_LINE_NUMBER -gt 0 ]] && [[ $LINES_BELOW_CM4 -gt 0 ]]; then
        DR_MODE_LINE_NUMBER=$(($CM4_LINE_NUMBER + $LINES_BELOW_CM4 - 1))
        debugger "Found \"dtoverlay=dwc2,dr_mode=host\" CM4 config on line $DR_MODE_LINE_NUMBER"
        debugger "Setting CM4 USB to otg mode"
        sed -i "${DR_MODE_LINE_NUMBER}s/.*/dtoverlay=dwc2,dr_mode=otg/" $CONFIG_FILE
        REQUIRES_REBOOT=1
    elif ! sed -n '/\[cm4\]/,/\[*\]/p' $CONFIG_FILE | grep -q "^\s*dtoverlay=dwc2,dr_mode=otg"; then
        debugger "USB mode setting not found in config file, creating a new line in CM4 section"
        sed -i "s/\[cm4\]/&\ndtoverlay=dwc2,dr_mode=otg\n/" $CONFIG_FILE
        REQUIRES_REBOOT=1
    else
        debugger "USB mode is already set to OTG mode, no action needed"
    fi

    enable_pro_overlay "dtoverlay=gpio-fan,gpiopin=26" "dtoverlay=gpio-fan,gpiopin=26,temp=70000"
    enable_pro_overlay "dtoverlay=i2c-rtc,pcf85063a" "dtoverlay=i2c-rtc,pcf85063a,addr=0x51"
    enable_pro_overlay "dtoverlay=battery_gauge" "dtoverlay=battery_gauge"
fi

# Reboot if required
if [ "$REQUIRES_REBOOT" -gt 0 ]; then
    log_reason "Reboot required to apply configuration changes; rebooting once startup finishes"
    echo "Reboot required, rebooting once startup finishes"
    # Rebooting now would stop the first-boot units running beside this
    # service (root resize, ufw setup) mid-write; wait for multi-user.target.
    systemd-run --no-block --property=After=multi-user.target systemctl reboot
    # fpms, which starts after this service, shows a reboot screen instead of its menu.
    touch /run/wlanpi-reboot-pending
    # Boot oneshots have no start timeout, so one that hangs would hold
    # multi-user.target, and the reboot, forever. Reboot anyway after 10 min.
    systemd-run --no-block --on-active=10min systemctl reboot
fi

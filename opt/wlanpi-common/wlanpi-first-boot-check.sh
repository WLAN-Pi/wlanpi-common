#!/bin/bash
# Check that WLAN Pi OS first boot finished correctly, once per install.
#
# Runs from wlanpi-first-boot-check.service on the first boot that completes
# without a pending reboot. Writes one journal line per check and the full
# result to /var/lib/wlanpi-common/first-boot-check.json, which survives
# reboots on release images, where the journal is volatile.
#
# Nothing leaves the unit unless /boot/firmware/wlanpi-lab-report.conf exists
# (written by the lab netboot installer). Then the result is POSTed to its
# REPORT_URL, and the file is deleted after a 2xx answer.
#
# A failed check stops the front panel menu and shows a wlanpi-fpms screen
# that names the first-boot check and its first failed check. Failed systemd
# units fail the check unless listed in
# /etc/wlanpi-first-boot-check/allowed-failed-units.
#
# Run by hand with sudo to check again; it overwrites the result file.
# Exit status: 0 = pass, skipped or reboot pending, 1 = a check failed.

PENDING=/var/lib/wlanpi-common/first-boot-check.pending
RESULT=/var/lib/wlanpi-common/first-boot-check.json
LAB_CONF=/boot/firmware/wlanpi-lab-report.conf
RELEASE_FILE=/etc/wlanpi-release
ALLOW_LIST=/etc/wlanpi-first-boot-check/allowed-failed-units
REBOOT_PENDING=/run/wlanpi-reboot-pending
FPMS_FAILED_SPLASH=/var/lib/wlanpi-fpms/failed-splash
FPMS_FAILURE_SCREEN=/usr/sbin/fpms-failure-screen
ROTATE_SCRIPT=/opt/wlanpi-common/wlanpi-rotate-shared-host-keys.sh
WAIT_SECONDS=900

CHECKS=()   # one JSON object per check
FAILED=()   # ids of failed checks

# add_check ID pass|fail|skip DETAIL
add_check() {
    CHECKS+=("$(jq -cn --arg id "$1" --arg result "$2" --arg detail "$3" \
        '{id: $id, result: $result, detail: $detail}')")
    [ "$2" = fail ] && FAILED+=("$1")
    echo "$1: $2: $3"
}

# Unit names from stdin that are not in the allow list (one name per line,
# # starts a comment).
not_allowed() {
    local allowed=""
    [ -r "$ALLOW_LIST" ] && allowed=$(sed 's/#.*//; s/[[:space:]]//g; /^$/d' "$ALLOW_LIST")
    grep -vxF -f <(printf '%s\n' "$allowed") || true
}

# lab_value KEY: the value of KEY=VALUE in the lab report file. The file is
# on the FAT boot partition, so it is parsed, never sourced.
lab_value() {
    sed -n "s/^$1=//p" "$LAB_CONF" | tail -n1 | tr -d '\r'
}

# The lab LABEL names the netboot install, not a version, so it is not
# compared here; the netboot server checks the version against its request.
check_release() {
    local version
    version=$(sed -n 's/^VERSION=//p' "$RELEASE_FILE" 2>/dev/null | tr -d '"')
    if [ -z "$version" ]; then
        add_check release fail "no VERSION in $RELEASE_FILE"
    else
        add_check release pass "$version"
    fi
}

check_machine_id() {
    if grep -qxE '[0-9a-f]{32}' /etc/machine-id 2>/dev/null; then
        add_check machine-id pass "set"
    else
        add_check machine-id fail "/etc/machine-id is not 32 hex characters"
    fi
}

check_ssh_host_keys() {
    local type key fp shipped unit problems="" made_by=""
    shipped=$(grep -oE '^SHA256:[A-Za-z0-9+/]+$' "$ROTATE_SCRIPT" 2>/dev/null)
    for type in rsa ecdsa ed25519; do
        key=/etc/ssh/ssh_host_${type}_key
        if [ ! -s "$key" ] || [ ! -s "$key.pub" ]; then
            problems+=" $type missing;"
            continue
        fi
        [ "$(stat -c %a "$key")" = 600 ] || problems+=" $type key mode $(stat -c %a "$key");"
        fp=$(ssh-keygen -lf "$key.pub" 2>/dev/null | cut -d' ' -f2)
        SSH_FINGERPRINTS+=("$(jq -cn --arg t "$type" --arg fp "$fp" '{($t): $fp}')")
        if [ -n "$fp" ] && printf '%s\n' "$shipped" | grep -qxF -- "$fp"; then
            problems+=" $type key was shipped in a published image;"
        fi
    done
    [ -n "$shipped" ] || problems+=" shipped-key list not found in $ROTATE_SCRIPT;"
    # Which unit made the keys; on release images the first boot's journal
    # is gone if config-at-startup rebooted.
    for unit in regenerate_ssh_host_keys.service sshd-keygen.service; do
        journalctl -q -o cat -u "$unit" 2>/dev/null | grep -q "^Finished $unit" && made_by+=" $unit"
    done
    made_by=${made_by# }
    if [ -n "$problems" ]; then
        add_check ssh-host-keys fail "${problems# }"
    else
        add_check ssh-host-keys pass "rsa, ecdsa, ed25519 present and not shipped; made by ${made_by:-unknown (not in journal)}"
    fi
}

check_resize() {
    local src part disk start size disk_size end_gap fs_size
    if [ ! -e /etc/.resize_complete ]; then
        add_check resize fail "/etc/.resize_complete missing"
        return
    fi
    src=$(findmnt -n -o SOURCE /)
    part=$(basename "$src")
    disk=$(lsblk -no PKNAME "$src" 2>/dev/null | head -n1)
    if [ -z "$disk" ] || [ ! -r "/sys/class/block/$part/start" ]; then
        add_check resize fail "cannot find the disk for $src"
        return
    fi
    start=$(cat "/sys/class/block/$part/start")
    size=$(cat "/sys/class/block/$part/size")
    disk_size=$(cat "/sys/class/block/$disk/size")
    end_gap=$(( (disk_size - start - size) * 512 ))
    fs_size=$(df -B1 --output=size / | tail -n1 | tr -d ' ')
    if [ "$end_gap" -gt 1048576 ]; then
        add_check resize fail "$src ends $end_gap bytes before the end of $disk"
    elif [ $((fs_size * 100 / (size * 512))) -lt 90 ]; then
        add_check resize fail "filesystem is $fs_size bytes on a $((size * 512)) byte partition"
    else
        add_check resize pass "$src fills $disk; filesystem $fs_size bytes"
    fi
}

check_first_boot_unit() {
    if [ ! -e /var/lib/first-boot-done ]; then
        add_check first-boot-unit fail "/var/lib/first-boot-done missing"
    elif ! grep -q "First boot configuration completed" /var/log/wlanpi-firstboot.log 2>/dev/null; then
        add_check first-boot-unit fail "no completed line in /var/log/wlanpi-firstboot.log"
    else
        add_check first-boot-unit pass "marker and log present"
    fi
}

check_legal_motd() {
    if [ -x /etc/update-motd.d/20-wlanpi-legal ]; then
        add_check legal-motd pass "/etc/update-motd.d/20-wlanpi-legal"
    else
        add_check legal-motd fail "/etc/update-motd.d/20-wlanpi-legal missing or not executable"
    fi
}

# first-boot.sh exits 0 and sets its marker when ufw is missing, so the
# marker alone does not prove the firewall is on.
check_ufw() {
    local status
    if ! command -v ufw >/dev/null; then
        UFW_STATUS=""
        add_check ufw fail "ufw is not installed"
        return
    fi
    status=$(ufw status verbose 2>&1)
    UFW_STATUS=$status
    if ! grep -qx 'Status: active' <<<"$status"; then
        add_check ufw fail "ufw is not active"
    elif ! grep -q 'deny (incoming)' <<<"$status"; then
        add_check ufw fail "incoming policy is not deny"
    else
        add_check ufw pass "active, deny incoming"
    fi
}

check_ufw_rules() {
    local problems="" checked="" pkg profile
    for pkg in wlanpi-core wlanpi-mcp; do
        [ -f "/etc/$pkg/ufw/current-rules-version" ] || continue
        checked+=" $pkg"
        cmp -s "/etc/$pkg/ufw/current-rules-version" "/etc/$pkg/installed-rules-version" ||
            problems+=" $pkg rules version not installed;"
    done
    local profiles=()
    [ -f /etc/wlanpi-core/ufw/current-rules-version ] && profiles+=(wlanpi-core wlanpi-webui)
    [ -f /etc/wlanpi-mcp/ufw/current-rules-version ] && profiles+=(wlanpi-mcp)
    systemctl -q is-enabled iperf2-ufw.service 2>/dev/null && profiles+=(iperf2)
    systemctl -q is-enabled iperf3-ufw.service 2>/dev/null && profiles+=(iperf3)
    for profile in "${profiles[@]}"; do
        grep -q "($profile)" <<<"$UFW_STATUS" || problems+=" $profile not allowed;"
    done
    if [ ${#profiles[@]} -eq 0 ]; then
        add_check ufw-rules skip "no packages with ufw first-boot rules installed"
    elif [ -n "$problems" ]; then
        add_check ufw-rules fail "${problems# }"
    else
        add_check ufw-rules pass "versions current for${checked:- none}; allowed: ${profiles[*]}"
    fi
}

check_tls_certs() {
    local f problems="" san host
    if [ ! -d /etc/wlanpi-core ]; then
        add_check tls-certs skip "wlanpi-core not installed"
        return
    fi
    for f in /etc/nginx/ssl/self-signed-wlanpi.cert /etc/nginx/ssl/self-signed-wlanpi.key \
        /etc/cockpit/ws-certs.d/0-self-signed-wlanpi.cert /etc/cockpit/ws-certs.d/0-self-signed-wlanpi.key; do
        [ -s "$f" ] || problems+=" $f missing;"
    done
    f=/etc/nginx/ssl/self-signed-wlanpi.cert
    if [ -s "$f" ]; then
        host=$(hostname)
        san=$(openssl x509 -in "$f" -noout -ext subjectAltName 2>/dev/null)
        grep -qF "DNS:$host.local" <<<"$san" || problems+=" SAN lacks $host.local;"
        grep -qF "IP Address:198.18.43.1" <<<"$san" || problems+=" SAN lacks 198.18.43.1;"
        TLS_FINGERPRINT=$(openssl x509 -in "$f" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2)
    fi
    if [ -n "$problems" ]; then
        add_check tls-certs fail "${problems# }"
    else
        add_check tls-certs pass "nginx and cockpit certs present; SAN has $host.local and 198.18.43.1"
    fi
}

check_hostname() {
    local suffix expected
    suffix=$(sed 's/://g' /sys/class/net/eth0/address 2>/dev/null | grep -o '...$')
    expected=wlanpi-$suffix
    if [ -z "$suffix" ]; then
        add_check hostname fail "no eth0 MAC address"
    elif [ "$(hostname)" = "$expected" ]; then
        add_check hostname pass "$expected"
    else
        add_check hostname fail "$(hostname), expected $expected"
    fi
}

check_model() {
    if [ -s /etc/wlanpi-model ]; then
        add_check model pass "$(head -n1 /etc/wlanpi-model)"
    else
        add_check model fail "/etc/wlanpi-model missing or empty"
    fi
}

# The image expires the wlanpi password so the first login must change it.
# Once someone has logged in, this can no longer be told apart.
check_password_expired() {
    local last
    last=$(getent shadow wlanpi | cut -d: -f3)
    if [ "$last" = 0 ]; then
        add_check password-expired pass "wlanpi must change its password at first login"
    else
        add_check password-expired skip "password already changed, so a login happened before this check"
    fi
}

check_failed_units() {
    local failed blocking allowed
    failed=$(systemctl list-units --failed --plain --no-legend 2>/dev/null | awk '{print $1}' | sort)
    blocking=$(printf '%s\n' "$failed" | sed '/^$/d' | not_allowed)
    allowed=$(comm -23 <(printf '%s\n' "$failed" | sed '/^$/d') <(printf '%s\n' "$blocking" | sed '/^$/d') | paste -sd' ')
    if [ -n "$blocking" ]; then
        add_check failed-units fail "$(paste -sd' ' <<<"$blocking")${allowed:+ (allowed: $allowed)}"
    else
        add_check failed-units pass "none${allowed:+ besides allowed: $allowed}"
    fi
    BLOCKING_UNITS=$blocking
}

check_system_state() {
    local state
    state=$(systemctl is-system-running 2>/dev/null)
    if [ "$state" = running ]; then
        add_check system-state pass "running"
    elif [ "$state" = degraded ] && [ -z "$BLOCKING_UNITS" ]; then
        add_check system-state pass "degraded by allowed units only"
    else
        add_check system-state fail "$state"
    fi
}

# write_result JSON: publish atomically, readable by everyone.
write_result() {
    local tmp
    mkdir -p "${RESULT%/*}"
    tmp=$(mktemp "$RESULT.XXXXXX") || return 1
    printf '%s\n' "$1" > "$tmp" && chmod 0644 "$tmp" && mv -f "$tmp" "$RESULT"
}

build_result() {
    local result=$1 reason=$2 packages
    packages=$(dpkg-query -W -f '${Package}\t${Version}\t${db:Status-Status}\n' 'wlanpi-*' 2>/dev/null |
        awk -F'\t' '$3 == "installed" {print $1 "\t" $2}' |
        jq -Rn '[inputs | split("\t") | {(.[0]): .[1]}] | add // {}')
    jq -n \
        --arg result "$result" \
        --arg reason "$reason" \
        --arg checked_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --arg boot_id "$(cat /proc/sys/kernel/random/boot_id)" \
        --argjson uptime "$(cut -d. -f1 /proc/uptime)" \
        --arg kernel "$(uname -r)" \
        --arg hostname "$(hostname)" \
        --arg model "$(head -n1 /etc/wlanpi-model 2>/dev/null)" \
        --arg version "$(sed -n 's/^VERSION=//p' "$RELEASE_FILE" 2>/dev/null | tr -d '"')" \
        --arg codename "$(sed -n 's/^CODENAME=//p' "$RELEASE_FILE" 2>/dev/null | tr -d '"')" \
        --argjson packages "$packages" \
        --argjson ssh "$(printf '%s\n' "${SSH_FINGERPRINTS[@]}" | jq -s 'add // {}')" \
        --arg tls "$TLS_FINGERPRINT" \
        --argjson checks "$(printf '%s\n' "${CHECKS[@]}" | jq -s '.')" \
        --argjson failed "$(printf '%s\n' "${FAILED[@]}" | jq -Rn '[inputs | select(. != "")]')" \
        '{schema: 1, result: $result}
         + (if $reason == "" then {} else {reason: $reason} end)
         + {failed: $failed, checked_at: $checked_at, boot_id: $boot_id,
            uptime_seconds: $uptime, kernel: $kernel, hostname: $hostname,
            model: $model, release: {version: $version, codename: $codename},
            packages: $packages,
            fingerprints: {ssh_host_keys: $ssh, tls_cert_sha256: $tls},
            checks: $checks}'
}

# Post the result to the lab server. Only runs when the netboot installer
# left the lab report file on the boot partition.
lab_report() {
    local url request_id label serial body status
    [ -f "$LAB_CONF" ] || return 0
    url=$(lab_value REPORT_URL)
    request_id=$(lab_value REQUEST_ID)
    label=$(lab_value LABEL)
    case "$url" in
        http://*|https://*) ;;
        *) echo "lab report: no http(s) REPORT_URL in $LAB_CONF; not posted"; return 0 ;;
    esac
    serial=$(tr -d '\0' 2>/dev/null < /proc/device-tree/serial-number)
    body=$(jq -c --arg request_id "$request_id" --arg label "$label" --arg serial "$serial" \
        '. + {lab: {request_id: $request_id, label: $label, serial: $serial}}' "$RESULT")
    # Startup can finish before eth0 has a DHCP lease (seen on an R4), so
    # retry connection errors, and curl's transient HTTP errors (408, 429,
    # 500, 502-504), for up to 3 minutes.
    status=$(printf '%s' "$body" | curl -sS --max-time 10 --retry 30 --retry-delay 5 \
        --retry-max-time 180 --retry-all-errors -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
        --data-binary @- "$url" 2>/dev/null)
    write_result "$(jq --arg url "$url" --arg status "${status:-000}" \
        --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '. + {lab_report: {url: $url, http_status: ($status | tonumber), posted_at: $at}}' "$RESULT")"
    case "$status" in
        2??)
            rm -f "$LAB_CONF"
            echo "lab report: posted to $url (HTTP $status); removed $LAB_CONF"
            ;;
        *)
            echo "lab report: post to $url failed (HTTP ${status:-000}); result kept in $RESULT"
            ;;
    esac
}

# The first failed check, and how many more failed.
failure_reason() {
    local reason=${FAILED[0]}
    [ ${#FAILED[@]} -gt 1 ] && reason+=" +$((${#FAILED[@]} - 1)) more"
    printf '%s' "$reason"
}

# Stop the front panel menu and show that the first-boot check failed. A
# wlanpi-fpms without fpms-failure-screen gets its menu failure screen.
show_failure_screen() {
    if [ ! -f "$FPMS_FAILED_SPLASH" ] || ! systemctl cat wlanpi-fpms-failed.service >/dev/null 2>&1; then
        echo "failure screen: wlanpi-fpms failure screen not available"
        return 0
    fi
    systemctl stop wlanpi-fpms.service
    if [ -x "$FPMS_FAILURE_SCREEN" ] &&
        "$FPMS_FAILURE_SCREEN" "First-boot check failed" "$(failure_reason)"; then
        return 0
    fi
    systemctl start wlanpi-fpms-failed.service || echo "failure screen: wlanpi-fpms-failed.service failed"
}

main() {
    if [ "$EUID" -ne 0 ]; then
        echo "This script must run as root." >&2
        exit 1
    fi

    # Wait for every startup job (running or degraded). A unit that never
    # settles shows up as system-state "starting" below.
    timeout "$WAIT_SECONDS" systemctl is-system-running --wait >/dev/null 2>&1

    # wlanpi-config-at-startup scheduled a reboot: first boot is not done.
    # The pending marker stays, so the next boot runs the check again.
    if [ -e "$REBOOT_PENDING" ]; then
        echo "reboot pending; checking after the next boot"
        exit 0
    fi

    SSH_FINGERPRINTS=()
    TLS_FINGERPRINT=""
    local result reason=""
    if [[ "$(findmnt -n -o FSTYPE /)" == nfs* ]]; then
        result=skipped
        reason=nfs-root
        echo "root filesystem is NFS; first-boot checks skipped"
    else
        check_release
        check_machine_id
        check_ssh_host_keys
        check_resize
        check_first_boot_unit
        check_legal_motd
        check_ufw
        check_ufw_rules
        check_tls_certs
        check_hostname
        check_model
        check_password_expired
        check_failed_units
        check_system_state
        result=pass
        [ ${#FAILED[@]} -eq 0 ] || result=fail
    fi

    if ! write_result "$(build_result "$result" "$reason")"; then
        echo "could not write $RESULT" >&2
        exit 1
    fi
    rm -f "$PENDING"
    echo "result=$result failed=$(IFS=,; echo "${FAILED[*]}")"

    lab_report
    if [ "$result" = fail ]; then
        show_failure_screen
        exit 1
    fi
    exit 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi

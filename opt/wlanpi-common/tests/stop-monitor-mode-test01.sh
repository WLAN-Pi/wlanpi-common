#!/bin/bash
set -u

SCRIPT=${1:-"$(dirname "$0")/../wlanpi-stop-monitor-mode.sh"}
TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/bin"
sed "s#/sys/class/net#$TMP/net#g" "$SCRIPT" > "$TMP/script.sh"

cat > "$TMP/bin/airmon-ng" <<'EOS'
#!/bin/bash
[ ! -e "$NET/$2/deleted-by-airmon" ] || rm -r "${NET:?}/$2"
EOS
cat > "$TMP/bin/ifconfig" <<'EOS'
#!/bin/bash
echo "$1 $2" >> "$CALLS"
[ -d "$NET/$1" ] && [ ! -e "$NET/$1/up-fails" ] || exit 255
EOS
chmod +x "$TMP/bin/airmon-ng" "$TMP/bin/ifconfig"

failed=0
check() {
    local name=$1 want_rc=$2 want_calls=$3 spec iface marker rc calls
    shift 3
    rm -rf "$TMP/net"
    : > "$TMP/calls"
    for spec in "$@"; do
        iface=${spec%%:*}
        marker=${spec#"$iface"}
        mkdir -p "$TMP/net/$iface"
        echo "DEVTYPE=wlan" > "$TMP/net/$iface/uevent"
        [ -z "$marker" ] || touch "$TMP/net/$iface/${marker#:}"
    done
    NET="$TMP/net" CALLS="$TMP/calls" PATH="$TMP/bin:$PATH" bash "$TMP/script.sh"
    rc=$?
    calls=$(paste -sd, "$TMP/calls")
    if [ "$rc" = "$want_rc" ] && [ "$calls" = "$want_calls" ]; then
        echo "PASS $name"
    else
        echo "FAIL $name: rc=$rc want $want_rc, ifconfig [$calls] want [$want_calls]"
        failed=1
    fi
}

check "deleted monitor is not brought up" 0 "wlan0 up" wlan0 wlanpi0:deleted-by-airmon
check "remaining interface is brought up" 0 "wlan0 up" wlan0
check "failure to bring up a remaining interface is reported" 1 "wlan0 up" \
    wlan0:up-fails wlanpi0:deleted-by-airmon

exit "$failed"

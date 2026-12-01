#!/bin/bash
# pro-overlays-test01.sh [SCRIPT]: tests enable_pro_overlay in wlanpi-config-at-startup.sh
set -u

SCRIPT=${1:-"$(dirname "$0")/../wlanpi-config-at-startup.sh"}
TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT
sed -n '/^enable_pro_overlay()/,/^}/p' "$SCRIPT" > "$TMP/function.sh"
[ -s "$TMP/function.sh" ] || { echo "enable_pro_overlay not found in $SCRIPT" >&2; exit 2; }
grep -E '^\s*enable_pro_overlay ' "$SCRIPT" > "$TMP/calls.sh"
[ "$(wc -l < "$TMP/calls.sh")" -eq 3 ] || { echo "expected 3 enable_pro_overlay calls in $SCRIPT" >&2; exit 2; }

base() {
    printf 'arm_64bit=1\n\n[cm4]\notg_mode=1\ndtoverlay=dwc2,dr_mode=host\ndtoverlay=disable-wifi\n%s\n[pi5]\n[all]\ngpio=24=op,dl\n' "$1"
}
OFF='#dtoverlay=gpio-fan,gpiopin=26,temp=70000
#dtoverlay=i2c-rtc,pcf85063a,addr=0x51
#dtoverlay=battery_gauge'
ON='dtoverlay=gpio-fan,gpiopin=26,temp=70000
dtoverlay=i2c-rtc,pcf85063a,addr=0x51
dtoverlay=battery_gauge'

run() {
    local out rc
    out=$(
        set -e
        CONFIG_FILE="$TMP/config.txt"
        REQUIRES_REBOOT=0
        export CONFIG_FILE REQUIRES_REBOOT
        log_reason() { return 1; }
        # shellcheck source=/dev/null
        source "$TMP/function.sh"
        # shellcheck source=/dev/null
        source "$TMP/calls.sh"
        echo "$REQUIRES_REBOOT"
    )
    rc=$?
    [ "$rc" -eq 0 ] && echo "$out" || echo "aborted(rc=$rc)"
}

active() {
    awk '/^\[/{on=($0=="[cm4]"); next} on && /^dtoverlay=(gpio-fan|i2c-rtc|battery_gauge)/' "$1"
}

fails=0
check() {
    local name=$1 want_reboot=$2 want_active=$3 got_reboot got_again got_active note=""
    cat > "$TMP/config.txt"
    got_reboot=$(run)
    cp "$TMP/config.txt" "$TMP/first.txt"
    got_again=$(run)
    got_active=$(active "$TMP/config.txt" | sort | tr '\n' ' ')
    want_active=$(printf '%s\n' "$want_active" | sort | tr '\n' ' ')
    if [ "$got_again" != 0 ] || ! cmp -s "$TMP/first.txt" "$TMP/config.txt"; then
        note=" (second run: reboot=$got_again)"
    fi
    if [ "$got_reboot" = "$want_reboot" ] && [ "$got_active" = "$want_active" ] && [ -z "$note" ]; then
        printf 'PASS  %s\n' "$name"
    else
        printf 'FAIL  %s: reboot=%s active=[%s]%s, want reboot=%s active=[%s]\n' \
            "$name" "$got_reboot" "$got_active" "$note" "$want_reboot" "$want_active"
        fails=$((fails + 1))
    fi
}

check "image with the overlays commented out" 1 "$ON" < <(base "$OFF")
check "image with the overlays on" 0 "$ON" < <(base "$ON")
check "no overlay lines" 1 "$ON" < <(base "")
check "commented with a space after #" 1 "$ON" < <(base "$(printf '%s\n' "$OFF" | sed 's/^#/# /')")
check "own fan temperature kept" 1 "$(printf '%s\n' "$ON" | sed 's/temp=70000/temp=60000/')" \
    < <(base "$(printf '%s\n' "$OFF" | sed 's/temp=70000/temp=60000/')")

[ "$fails" -eq 0 ] && echo "pro-overlays: all cases passed" || echo "pro-overlays: $fails case(s) failed"
[ "$fails" -eq 0 ]

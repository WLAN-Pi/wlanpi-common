#!/bin/bash
# wlanpi-first-boot-check.sh: the allow list removes only listed failed units,
# the lab report file is parsed (not sourced) and deleted only after a 2xx
# post, the result is valid JSON, a failure shows the first-boot check
# failure screen, and the unit and postinst keep the check to one run per
# image install.
# The sourced script reads the variables this test sets.
# shellcheck disable=SC2034
set -u

S=$PWD/opt/wlanpi-common/wlanpi-first-boot-check.sh
UNIT=$PWD/debian/wlanpi-first-boot-check.service

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail=0
check() {
    if [ "$2" = "$3" ]; then echo "ok   - $1"; else echo "FAIL - $1 (got '$2', want '$3')"; fail=1; fi
}

# shellcheck source=/dev/null
. "$S"
ALLOW_LIST=$T/allowed-failed-units
LAB_CONF=$T/wlanpi-lab-report.conf
RESULT=$T/first-boot-check.json

# Stubbed systemctl: list-units --failed prints $FAILED_UNITS.
systemctl() {
    case "$1" in
        list-units) printf '%s\n' "$FAILED_UNITS" | sed '/^$/d; s/$/ loaded failed failed x/' ;;
        is-system-running) echo "$STATE" ;;
    esac
}
# run_units UNITS STATE ALLOWED: "<failed-units result>|<system-state result>|<detail>"
run_units() {
    CHECKS=(); FAILED=()
    FAILED_UNITS=$1 STATE=$2
    printf '%s\n' "$3" > "$ALLOW_LIST"
    check_failed_units >/dev/null
    check_system_state >/dev/null
    printf '%s|%s|%s' \
        "$(jq -r .result <<<"${CHECKS[0]}")" "$(jq -r .result <<<"${CHECKS[1]}")" "$(jq -r .detail <<<"${CHECKS[0]}")"
}

check "no failed units" "$(run_units "" running "")" "pass|pass|none"
check "shipped allow list is empty" "$(sed 's/#.*//; /^[[:space:]]*$/d' etc/wlanpi-first-boot-check/allowed-failed-units | wc -l)" 0
check "failed unit, empty allow list" "$(run_units "a.service" degraded "# none")" "fail|fail|a.service"
check "failed unit, allowed" "$(run_units "a.service" degraded "a.service  # flaky")" "pass|pass|none besides allowed: a.service"
check "one allowed, one not" "$(run_units $'b.service\na.service' degraded "a.service")" "fail|fail|b.service (allowed: a.service)"
check "allow list matches whole names" "$(run_units "a.service.bak" degraded "a.service")" "fail|fail|a.service.bak"
check "startup never settled" "$(run_units "" starting "")" "pass|fail|none"

# Lab report file: CRLF line ends, last value wins, shell code is not run.
printf 'REPORT_URL=http://127.0.0.1:9/r\r\nLABEL=$(touch %s/ran)\r\nREQUEST_ID=a\r\nREQUEST_ID=b\r\n' "$T" > "$LAB_CONF"
check "lab value, CRLF" "$(lab_value REPORT_URL)" "http://127.0.0.1:9/r"
check "lab value, last wins" "$(lab_value REQUEST_ID)" "b"
lab_value LABEL >/dev/null
check "lab file not sourced" "$([ -e "$T/ran" ] && echo ran)" ""

# Release: passes with any VERSION; the lab LABEL is an install name.
RELEASE_FILE=$T/wlanpi-release
printf 'VERSION=26.12-dev.2\nCODENAME=theanine\n' > "$RELEASE_FILE"
printf 'LABEL=trixie64-a6c3629-installer-5\n' > "$LAB_CONF"
CHECKS=(); FAILED=()
check_release >/dev/null
check "release ignores the lab label" "$(jq -r '.result + " " + .detail' <<<"${CHECKS[0]}")" "pass 26.12-dev.2"
SSH_FINGERPRINTS=() TLS_FINGERPRINT=
check "result records VERSION" "$(build_result pass "" | jq -r .release.version)" "26.12-dev.2"
: > "$RELEASE_FILE"
CHECKS=(); FAILED=()
check_release >/dev/null
check "release fails without VERSION" "$(jq -r .result <<<"${CHECKS[0]}")" fail
printf 'REPORT_URL=http://127.0.0.1:9/r\r\nLABEL=$(touch %s/ran)\r\nREQUEST_ID=a\r\nREQUEST_ID=b\r\n' "$T" > "$LAB_CONF"

# Lab post: stubbed curl prints $HTTP_STATUS and saves the body.
curl() { cat > "$T/posted"; printf '%s' "$HTTP_STATUS"; }
echo '{"schema":1,"result":"pass"}' > "$RESULT"
HTTP_STATUS=500 lab_report >/dev/null
check "post failed: lab file kept" "$([ -f "$LAB_CONF" ] && echo kept)" kept
check "post failed: status recorded" "$(jq .lab_report.http_status "$RESULT")" 500
check "post body carries request_id" "$(jq -r .lab.request_id "$T/posted")" b
check "post body carries LABEL as-is" "$(jq -r .lab.label "$T/posted")" '$(touch '"$T"'/ran)'
HTTP_STATUS=201 lab_report >/dev/null
check "post ok: lab file deleted" "$([ -f "$LAB_CONF" ] && echo kept)" ""
check "post ok: status recorded" "$(jq .lab_report.http_status "$RESULT")" 201
check "no lab file: nothing posted" "$(rm -f "$T/posted"; lab_report; [ -e "$T/posted" ] && echo posted)" ""
printf 'REPORT_URL=file:///etc/shadow\n' > "$LAB_CONF"
check "non-http URL not posted" "$(rm -f "$T/posted"; lab_report >/dev/null; [ -e "$T/posted" ] && echo posted)" ""

# Result JSON.
CHECKS=('{"id":"a","result":"pass","detail":"x"}' '{"id":"b","result":"fail","detail":"y"}')
FAILED=(b) SSH_FINGERPRINTS=('{"rsa":"SHA256:x"}') TLS_FINGERPRINT=AB
out=$(build_result fail "")
check "result JSON fields" "$(jq -c '[.schema, .result, .failed, (.checks | length), .fingerprints.ssh_host_keys.rsa, has("reason")]' <<<"$out")" \
    '[1,"fail",["b"],2,"SHA256:x",false]'
CHECKS=() FAILED=() SSH_FINGERPRINTS=() TLS_FINGERPRINT=
check "skipped result JSON" "$(build_result skipped nfs-root | jq -c '[.result, .reason, .failed, .checks]')" '["skipped","nfs-root",[],[]]'

# Failure screen: fpms-failure-screen names the first failed check; without
# it, or when it fails, the menu failure screen is shown.
systemctl() { echo "systemctl $*" >> "$T/calls"; }
FPMS_FAILED_SPLASH=$T/failed-splash
FPMS_FAILURE_SCREEN=$T/fpms-failure-screen
: > "$FPMS_FAILED_SPLASH"
printf '#!/bin/sh\nprintf "%%s|" "$@" >> %s/calls\necho >> %s/calls\nexit "${SCREEN_EXIT:-0}"\n' "$T" "$T" > "$FPMS_FAILURE_SCREEN"
chmod +x "$FPMS_FAILURE_SCREEN"
screen() { : > "$T/calls"; show_failure_screen >/dev/null; paste -sd';' "$T/calls"; }
FAILED=(ufw)
check "failure reason, one check" "$(failure_reason)" "ufw"
FAILED=(ssh-host-keys ufw hostname)
check "failure reason, three checks" "$(failure_reason)" "ssh-host-keys +2 more"
check "first-boot screen" "$(screen)" \
    "systemctl cat wlanpi-fpms-failed.service;systemctl stop wlanpi-fpms.service;First-boot check failed|ssh-host-keys +2 more|"
export SCREEN_EXIT=1
check "first-boot screen failed: menu failure screen" "$(screen)" \
    "systemctl cat wlanpi-fpms-failed.service;systemctl stop wlanpi-fpms.service;First-boot check failed|ssh-host-keys +2 more|;systemctl start wlanpi-fpms-failed.service"
unset SCREEN_EXIT
rm -f "$FPMS_FAILURE_SCREEN"
check "older wlanpi-fpms: menu failure screen" "$(screen)" \
    "systemctl cat wlanpi-fpms-failed.service;systemctl stop wlanpi-fpms.service;systemctl start wlanpi-fpms-failed.service"
rm -f "$FPMS_FAILED_SPLASH"
check "no failure screen saved: menu left running" "$(screen)" ""

# One run per install.
check "unit runs only while armed" "$(grep -c '^ConditionPathExists=/var/lib/wlanpi-common/first-boot-check.pending$' "$UNIT")" 1
check "unit is not oneshot (it waits for startup)" "$(grep -c '^Type=exec$' "$UNIT")" 1
check "postinst arms the check only in a chroot" \
    "$(awk '/^if ischroot; then$/ {c = 1} c && /first-boot-check.pending/ {print "armed"; exit} /^fi$/ {c = 0}' debian/postinst)" armed
check "package does not start the check" "$(grep -c 'dh_installsystemd --no-start .*wlanpi-first-boot-check.service' debian/rules)" 1

exit "$fail"

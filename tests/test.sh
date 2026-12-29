#!/usr/bin/env bash
# Test suite for TriageBrief on Linux.
# Run from anywhere with: bash tests/test.sh
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TRIAGE="$ROOT/triage.sh"
TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAILED=0

pass() {
    PASS=$((PASS + 1))
}

fail() {
    FAILED=$((FAILED + 1))
    printf 'FAIL: %s\n' "$1" >&2
}

assert_eq() {
    local desc=$1 got=$2 want=$3
    if [ "$got" = "$want" ]; then
        pass
    else
        fail "$desc (got [$got], want [$want])"
    fi
}

assert_contains() {
    local desc=$1 hay=$2 needle=$3
    case "$hay" in
        *"$needle"*) pass ;;
        *) fail "$desc (missing [$needle])" ;;
    esac
}

assert_not_contains() {
    local desc=$1 hay=$2 needle=$3
    case "$hay" in
        *"$needle"*) fail "$desc (found [$needle])" ;;
        *) pass ;;
    esac
}

assert_file() {
    local desc=$1 path=$2
    if [ -e "$path" ]; then
        pass
    else
        fail "$desc (missing $path)"
    fi
}

assert_no_file() {
    local desc=$1 path=$2
    if [ -e "$path" ]; then
        fail "$desc (unexpected $path)"
    else
        pass
    fi
}

# ==========================================================================
# CLI basics
# ==========================================================================
out=$(bash "$TRIAGE" --version 2>&1)
assert_eq "--version exit code" "$?" "0"
assert_eq "--version text" "$out" "TriageBrief 1.1.0"

out=$(bash "$TRIAGE" --help 2>&1)
assert_eq "--help exit code" "$?" "0"
assert_contains "--help usage" "$out" "Usage:"
assert_contains "--help report flag" "$out" "--report"

out=$(bash "$TRIAGE" --not-a-flag 2>&1)
assert_eq "unknown flag exit code" "$?" "64"
assert_contains "unknown flag message" "$out" "does not know"

# ==========================================================================
# Sourcing must not run the tool or touch the home directory
# ==========================================================================
export TRIAGE_HOME="$TMP/source-home"
# shellcheck disable=SC1090
source "$ROOT/triage.sh"
assert_no_file "sourcing does not create state" "$TRIAGE_HOME"

# ==========================================================================
# Unit tests for parsers and helpers
# ==========================================================================
printf 'MemTotal: 1000 kB\nMemAvailable: 400 kB\nSwapTotal: 2000 kB\nSwapFree: 500 kB\n' > "$TMP/mem1"
assert_eq "mem_values with MemAvailable" "$(mem_values "$TMP/mem1")" "1000 600 60 400 2000 1500 75"

printf 'MemTotal: 1000 kB\nMemFree: 200 kB\nBuffers: 100 kB\nCached: 100 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n' > "$TMP/mem2"
assert_eq "mem_values fallback without MemAvailable" "$(mem_values "$TMP/mem2")" "1000 600 60 400 0 0 0"

vm_fixture='procs ---
 r  b  wa  st
 1  2  40  0
 1  2   7  9'
assert_eq "iowait column parsed by name" "$(printf '%s\n' "$vm_fixture" | iowait_from_vmstat)" "7"

vm_no_wa='procs ---
 r  b  st
 1  2  0
 1  2  0'
assert_eq "iowait missing column prints nothing" "$(printf '%s\n' "$vm_no_wa" | iowait_from_vmstat)" ""

assert_eq "gateway parse with via" "$(printf 'default via 10.0.0.1 dev eth0 proto dhcp\n' | gateway_from_route)" "10.0.0.1"
assert_eq "gateway parse without via" "$(printf 'default dev ppp0 scope link\n' | gateway_from_route)" ""

assert_eq "verdict 95" "$(verdict_for 95)" "healthy"
assert_eq "verdict 80" "$(verdict_for 80)" "mostly healthy, a few things worth a look"
assert_eq "verdict 60" "$(verdict_for 60)" "needs attention"
assert_eq "verdict 10" "$(verdict_for 10)" "needs significant attention"

assert_eq "kb_to_human KiB" "$(kb_to_human 512)" "512 KiB"
assert_eq "kb_to_human MiB" "$(kb_to_human 2048)" "2 MiB"
assert_eq "kb_to_human GiB" "$(kb_to_human 2097152)" "2.0 GiB"

grouped=$(printf '< package::foo 1.0\n> service::bar.service\n' | group_changes "-")
assert_contains "diff groups packages" "$grouped" "packages"
assert_contains "diff keeps package version" "$grouped" "foo 1.0"

# ==========================================================================
# Redaction
# ==========================================================================
REAL_USER=${USER:-}
REAL_HOST=$(hostname 2>/dev/null || true)
REAL_SHORT_HOST=$(hostname -s 2>/dev/null || true)
USER=alice
hostname() {
    if [ "${1:-}" = "-s" ]; then
        echo thinkpad
    else
        echo thinkpad.local
    fi
}
sample='alice thinkpad.local 192.168.1.5 fe80::1aa:2b3:4c5d:6e7f 2001:db8:85a3:0:0:8a2e:370:7334 ::1 AA:BB:CC:DD:EE:FF /home/alice/x /root/y /run/user/1000/z 12:34:56'
redacted=$(redact <<< "$sample")
for secret in alice thinkpad 192.168.1.5 fe80:: 2001:db8 ::1 AA:BB:CC:DD:EE:FF /home/alice /run/user/1000; do
    assert_not_contains "redaction removes $secret" "$redacted" "$secret"
done
assert_contains "redaction rewrites root home path" "$redacted" "/root/you"
assert_contains "redaction keeps timestamps" "$redacted" "12:34:56"
assert_contains "redaction keeps localhost marker" "$(printf '127.0.0.1\n' | redact)" "127.0.0.1"

# Safe action dispatch can be stubbed without touching the host
resolvectl() {
    echo "stub flush output"
}
assert_contains "flush_dns action output" "$(run_safe_action flush_dns)" "stub flush output"
unset -f resolvectl

# ==========================================================================
# Style checks
# ==========================================================================
dash_hits=$(grep -nP '[\x{2013}\x{2014}]' "$ROOT/triage.sh" "$ROOT/triage.ps1" "$ROOT/README.md" "$ROOT/tests/test.sh" 2>/dev/null || true)
assert_eq "no em or en dashes in text files" "$dash_hits" ""

bash_comment_hits=$(grep -nE '^[[:space:]]*#.*[-;]' "$TRIAGE" || true)
assert_eq "bash comments have no dashes or semicolons" "$bash_comment_hits" ""

ps_comment_hits=$(grep -nE '^[[:space:]]*#.*[-;]' "$ROOT/triage.ps1" || true)
assert_eq "PowerShell comments have no dashes or semicolons" "$ps_comment_hits" ""

readme_semi=$(grep -n ';' "$ROOT/README.md" || true)
assert_eq "README has no semicolons" "$readme_semi" ""

# ==========================================================================
# Snapshot and diff
# ==========================================================================
SNAP_HOME="$TMP/snap"
out=$(TRIAGE_HOME="$SNAP_HOME" bash "$TRIAGE" snapshot base --ascii 2>&1)
assert_eq "snapshot exit code" "$?" "0"
assert_file "snapshot file created" "$SNAP_HOME/snapshot-base.txt"
assert_contains "snapshot message" "$out" "Snapshot saved:"

out=$(TRIAGE_HOME="$SNAP_HOME" bash "$TRIAGE" diff base --ascii 2>&1)
assert_eq "diff exit code" "$?" "0"
assert_contains "diff compares against base" "$out" "Comparing against: snapshot-base.txt"
assert_not_contains "diff has no disk byte noise" "$out" "disks"

TRIAGE_HOME="$SNAP_HOME" bash "$TRIAGE" snapshot '../evil' --ascii >/dev/null 2>&1
assert_file "snapshot name is sanitized" "$SNAP_HOME/snapshot-.._evil.txt"
assert_no_file "snapshot cannot escape home" "$TMP/evil.txt"

out=$(TRIAGE_HOME="$SNAP_HOME" bash "$TRIAGE" diff no-such-snapshot --ascii 2>&1)
assert_eq "missing snapshot exit code" "$?" "64"
assert_contains "missing snapshot message" "$out" "No snapshot found"

# ==========================================================================
# Full checkup and report
# ==========================================================================
HOME_MAIN="$TMP/home"
REPORT="$TMP/report.md"
out=$(TRIAGE_HOME="$HOME_MAIN" timeout 180 bash "$TRIAGE" full --ascii --report "$REPORT" 2>&1)
rc=$?
case "$rc" in
    0|1|2) pass ;;
    *) fail "full checkup exit code was $rc" ;;
esac
assert_contains "full mode banner" "$out" "TriageBrief v1.1.0 | mode: full"
assert_file "report written" "$REPORT"

report=$(cat "$REPORT" 2>/dev/null || true)
assert_contains "report title" "$report" "# TriageBrief report"
assert_contains "report system section" "$report" "## System"
assert_contains "report findings section" "$report" "## Findings"
assert_contains "report recommendations section" "$report" "## Top things to try"
assert_contains "report share wording" "$report" "Review the report before posting it publicly"

host=$REAL_HOST
short_host=$REAL_SHORT_HOST
if [ "${#host}" -ge 3 ]; then
    assert_not_contains "report hides hostname" "$report" "$host"
fi
if [ "${#short_host}" -ge 3 ] && [ "$short_host" != "$host" ]; then
    assert_not_contains "report hides short hostname" "$report" "$short_host"
fi
if [ -n "${USER:-}" ] && [ "${#USER}" -ge 3 ]; then
    assert_not_contains "report hides username" "$report" "$USER"
fi
ipv4=$(printf '%s\n' "$report" | grep -E -c '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' || true)
assert_eq "report has no IPv4 addresses" "$ipv4" "0"
mac=$(printf '%s\n' "$report" | grep -E -ci '\b([0-9a-f]{2}:){5}[0-9a-f]{2}\b' || true)
assert_eq "report has no MAC addresses" "$mac" "0"

# Report write failure must be reported and must not create a file
bad_report="$TMP/missing-dir/out.md"
out=$(TRIAGE_HOME="$HOME_MAIN" timeout 120 bash "$TRIAGE" slow --ascii --report "$bad_report" 2>&1)
assert_eq "unwritable report exit code" "$?" "3"
assert_contains "unwritable report message" "$out" "Could not write the report"
assert_no_file "unwritable report not created" "$bad_report"

# History should show the completed checkups
out=$(TRIAGE_HOME="$HOME_MAIN" bash "$TRIAGE" history --ascii 2>&1)
assert_eq "history exit code" "$?" "0"
assert_contains "history header" "$out" "Past checkups:"
assert_contains "history contains full run" "$out" "full"

# ==========================================================================
# Every mode runs
# ==========================================================================
for mode in slow network disk boot mystery; do
    out=$(TRIAGE_HOME="$HOME_MAIN" timeout 120 bash "$TRIAGE" "$mode" --ascii 2>&1)
    rc=$?
    case "$rc" in
        0|1|2) pass ;;
        *) fail "$mode exit code was $rc" ;;
    esac
    assert_contains "$mode banner" "$out" "mode: $mode"
done

out=$(TRIAGE_HOME="$HOME_MAIN" timeout 120 bash "$TRIAGE" --fix --ascii </dev/null 2>&1)
rc=$?
case "$rc" in
    0|1|2) pass ;;
    *) fail "fix mode exit code was $rc" ;;
esac
assert_contains "fix mode still lists manual steps" "$out" "TriageBrief verdict"

# Non interactive default should run a full checkup
out=$(TRIAGE_HOME="$HOME_MAIN" timeout 120 bash "$TRIAGE" --ascii </dev/null 2>&1)
rc=$?
case "$rc" in
    0|1|2) pass ;;
    *) fail "default non tty exit code was $rc" ;;
esac
assert_contains "non tty defaults to full" "$out" "mode: full"

# ==========================================================================
# Interactive menu smoke test when a pty helper is available
# ==========================================================================
if command -v script >/dev/null 2>&1; then
    out=$(printf '0\n' | script -qec "env TRIAGE_HOME='$TMP/menu-home' bash '$TRIAGE' --ascii" /dev/null 2>&1)
    assert_eq "interactive menu exit code" "$?" "0"
    assert_contains "interactive menu banner" "$out" "TriageBrief: what is bothering the machine today?"
fi

# ==========================================================================
printf '\n%d passed, %d failed\n' "$PASS" "$FAILED"
if [ "$FAILED" -gt 0 ]; then
    exit 1
fi
exit 0

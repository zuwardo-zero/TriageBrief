#!/usr/bin/env bash
#
# TriageBrief: offline, read only computer triage for Linux.
#
# Run it, choose a symptom, and get plain language findings with a health
# score and a short list of next steps. By default every check only reads
# system state. The report is redacted so it can be shared with a helpdesk,
# a forum, or an AI assistant.
#
# Run ./triage.sh help for usage and flags.
#
# Exit codes: 0 healthy, 1 warnings, 2 failures, 3 report write failure,
# 64 usage error or missing snapshot.
#
VERSION="1.1.0"
TRIAGE_HOME="${TRIAGE_HOME:-$HOME/.triage}"
export LC_ALL=C 2>/dev/null

# ==========================================================================
# State
# ==========================================================================
MODE="menu"
NAME=""
FIX_ENABLED=0
WANT_REPORT=0
REPORT_PATH=""
ASCII=0
NO_COLOR="${NO_COLOR:-}"
WARN_COUNT=0
FAIL_COUNT=0
SCORE=100
IS_ROOT=0
IS_TTY=0
FINDINGS=""
CHANGES_BUF=""
REPORT_FULL=""

# ==========================================================================
# Output helpers
# ==========================================================================
setup_style() {
    if [ "$ASCII" = 1 ]; then
        C_BOLD=""
        C_DIM=""
        C_OK=""
        C_WARN=""
        C_BAD=""
        C_INFO=""
        C_OFF=""
        SYM_OK="[OK]"
        SYM_WARN="[WARN]"
        SYM_BAD="[FAIL]"
        SYM_INFO="[INFO]"
    else
        if [ -t 1 ] && [ -z "$NO_COLOR" ]; then
            C_BOLD=$'\033[1m'
            C_DIM=$'\033[2m'
            C_OK=$'\033[32m'
            C_WARN=$'\033[33m'
            C_BAD=$'\033[31m'
            C_INFO=$'\033[36m'
            C_OFF=$'\033[0m'
        else
            C_BOLD=""
            C_DIM=""
            C_OK=""
            C_WARN=""
            C_BAD=""
            C_INFO=""
            C_OFF=""
        fi
        SYM_OK="✅"
        SYM_WARN="⚠️"
        SYM_BAD="❌"
        SYM_INFO="ℹ️"
    fi
}

say() {
    printf '%s\n' "$*"
}

dim() {
    printf '%s%s%s\n' "$C_DIM" "$*" "$C_OFF"
}

bold() {
    printf '%s%s%s\n' "$C_BOLD" "$*" "$C_OFF"
}

hr() {
    printf '%s\n' "────────────────────────────────────────────────────────"
}

have() {
    command -v "$1" >/dev/null 2>&1
}

trun() {
    local t=$1
    shift
    if have timeout; then
        timeout "$t" "$@" 2>/dev/null
    else
        "$@" 2>/dev/null
    fi
}

# Record a finding, print it live, and count it.
#   add_finding SEVERITY CATEGORY TITLE [DETAIL] [FIX] [ACTION]
#   severity: ok | info | warn | fail
#   action: empty, or a safe action id that the fix flag may run after asking
add_finding() {
    local sev=$1
    local cat=$2
    local title=$3
    local detail=${4:-}
    local fix=${5:-}
    local action=${6:-}
    local sym color
    title=${title//$'\t'/ }
    detail=${detail//$'\t'/ }
    fix=${fix//$'\t'/ }
    title=${title//$'\n'/ }
    detail=${detail//$'\n'/ }
    fix=${fix//$'\n'/ }
    title=${title//$'\037'/ }
    detail=${detail//$'\037'/ }
    fix=${fix//$'\037'/ }
    printf '%s\037%s\037%s\037%s\037%s\037%s\n' \
        "$sev" "$cat" "$title" "$detail" "$fix" "$action" >> "$FINDINGS"
    case $sev in
        warn) WARN_COUNT=$((WARN_COUNT + 1)); sym=$SYM_WARN; color=$C_WARN ;;
        fail) FAIL_COUNT=$((FAIL_COUNT + 1)); sym=$SYM_BAD; color=$C_BAD ;;
        ok)   sym=$SYM_OK; color=$C_OK ;;
        *)    sym=$SYM_INFO; color=$C_INFO ;;
    esac
    printf ' %s%s%s %s\n' "$color" "$sym" "$C_OFF" "$title"
    [ -n "$detail" ] && printf '      %s%s%s\n' "$C_DIM" "$detail" "$C_OFF"
    if { [ "$sev" = warn ] || [ "$sev" = fail ]; } && [ -n "$fix" ]; then
        printf '      %sTry:%s %s\n' "$C_BOLD" "$C_OFF" "$fix"
    fi
}

kb_to_human() {
    awk -v kb="${1:-0}" 'BEGIN {
        if (kb >= 1048576) printf "%.1f GiB", kb / 1048576
        else if (kb >= 1024) printf "%.0f MiB", kb / 1024
        else printf "%.0f KiB", kb
    }'
}

verdict_for() {
    local s=$1
    if [ "$s" -ge 90 ]; then
        echo "healthy"
    elif [ "$s" -ge 75 ]; then
        echo "mostly healthy, a few things worth a look"
    elif [ "$s" -ge 50 ]; then
        echo "needs attention"
    else
        echo "needs significant attention"
    fi
}

# ==========================================================================
# Small parsers kept separate so tests can exercise them
# ==========================================================================

# Print: total_kb used_kb used_pct avail_kb swap_total_kb swap_used_kb swap_pct
mem_values() {
    local f=${1:-/proc/meminfo}
    awk '
        /^MemTotal:/ { total = $2 }
        /^MemAvailable:/ { avail = $2 }
        /^MemFree:/ { freeb = $2 }
        /^Buffers:/ { buffers = $2 }
        /^Cached:/ { cached = $2 }
        /^SwapTotal:/ { stotal = $2 }
        /^SwapFree:/ { sfree = $2 }
        END {
            if (total == "") total = 0
            if (avail == "") avail = freeb + buffers + cached
            used = total - avail
            if (used < 0) used = 0
            pct = (total > 0) ? int(used * 100 / total) : 0
            sused = stotal - sfree
            if (sused < 0) sused = 0
            spct = (stotal > 0) ? int(sused * 100 / stotal) : 0
            printf "%d %d %d %d %d %d %d\n", total, used, pct, avail, stotal, sused, spct
        }' "$f"
}

# Read vmstat output on stdin and print the wa column from the second sample.
iowait_from_vmstat() {
    awk '
        NR == 2 {
            for (i = 1; i <= NF; i++) {
                if ($i == "wa") col = i
            }
        }
        NR == 4 && col && $col ~ /^[0-9]+$/ { print $col }
    '
}

# Read one default route line on stdin and print the gateway address.
gateway_from_route() {
    awk '{
        for (i = 1; i < NF; i++) {
            if ($i == "via") {
                print $(i + 1)
                exit
            }
        }
    }'
}

uptime_short() {
    if [ -r /proc/uptime ]; then
        awk '{ d = int($1 / 86400); h = int(($1 % 86400) / 3600); printf "%dd %dh", d, h }' /proc/uptime
    fi
}

os_pretty() {
    local name=""
    if [ -r /etc/os-release ]; then
        name=$(grep '^PRETTY_NAME=' /etc/os-release 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"')
    fi
    printf '%s' "${name:-Linux}"
}

session_description() {
    local desk="${XDG_CURRENT_DESKTOP:-}"
    local kind="${XDG_SESSION_TYPE:-}"
    if [ -n "$desk" ] && [ -n "$kind" ]; then
        printf '%s (%s)' "$desk" "$kind"
    elif [ -n "$desk" ]; then
        printf '%s' "$desk"
    elif [ -n "$kind" ]; then
        printf '%s' "$kind"
    else
        printf 'unknown'
    fi
}

# ==========================================================================
# Checks
# ==========================================================================

# Basics: the things worth ruling out before anything else.
check_disk_space() {
    local fslist dev _t _s _u _a use mount had_issue=0 top
    fslist=$(df -PTl -x tmpfs -x devtmpfs -x squashfs -x efivarfs -x iso9660 -x overlay 2>/dev/null | tail -n +2)
    if [ -z "$fslist" ]; then
        add_finding info "Basics" "Disk space: could not measure"
        return
    fi
    while read -r dev _t _s _u _a use mount; do
        [ -z "$dev" ] && continue
        use=${use%\%}
        case "$use" in ''|*[!0-9]*) continue ;; esac
        if [ "$use" -ge 95 ]; then
            had_issue=1
            add_finding fail "Basics" "Disk ${mount} is ${use}% full" \
                "A nearly full disk causes slowness, crashes and failed updates. This alone can explain a lot." \
                "du -xh ${mount} --max-depth=1 2>/dev/null | sort -rh | head -15" ""
        elif [ "$use" -ge 80 ]; then
            had_issue=1
            add_finding warn "Basics" "Disk ${mount} is ${use}% full" \
                "Getting tight. Past 90% things start misbehaving." \
                "du -xh ${mount} --max-depth=2 2>/dev/null | sort -rh | head -15" ""
        fi
    done <<EOF
$fslist
EOF
    if [ "$had_issue" = 0 ]; then
        top=$(printf '%s\n' "$fslist" | awk '{ gsub(/%/, "", $6); print $6 "\t" $7 }' | sort -rn | head -1 | awk -F'\t' '{ print $2 " at " $1 "%" }')
        add_finding ok "Basics" "Disk space: roomy" "fullest: ${top:-unknown}"
    fi
}

check_network_core() {
    local rt gw avg
    rt=$(ip route show default 2>/dev/null | head -1)
    if [ -z "$rt" ]; then
        add_finding fail "Basics" "No default route, so the machine is offline" \
            "No gateway is configured. The WiFi may be down, the cable out, or DHCP did not answer." \
            "nmcli networking off && nmcli networking on" ""
        return
    fi
    gw=$(printf '%s\n' "$rt" | gateway_from_route)
    if [ -z "$gw" ]; then
        add_finding info "Basics" "Default route has no gateway address" "$rt"
        return
    fi
    if ping -c 2 -W 2 "$gw" >/dev/null 2>&1; then
        avg=$(ping -c 3 -W 2 "$gw" 2>/dev/null | awk -F'/' '/^rtt/{ print $5 }')
        if [ -n "$avg" ] && awk -v a="$avg" 'BEGIN { exit !(a > 100) }'; then
            add_finding warn "Basics" "Gateway ${gw} answers slowly (${avg} ms)" \
                "A local gateway should answer in 1 to 5 ms. High numbers mean WiFi trouble or a congested switch."
        else
            add_finding ok "Basics" "Network path: gateway answers${avg:+ (${avg} ms)}"
        fi
    else
        add_finding warn "Basics" "Gateway ${gw} does not answer pings" \
            "There is a route but the gateway is not replying. Replug the cable, reconnect WiFi, or reboot the router."
    fi
}

check_clock() {
    have timedatectl || return
    local sync
    sync=$(trun 5 timedatectl show -p NTPSynchronized --value)
    case "$sync" in
        yes) add_finding ok "Basics" "Clock: NTP synced" ;;
        no)  add_finding warn "Basics" "Clock is not NTP synced" \
                 "A drifting clock breaks logins, TLS, package downloads and log ordering." \
                 "sudo timedatectl set-ntp true" "" ;;
        *)   add_finding info "Basics" "Clock: sync status unknown" ;;
    esac
}

check_pending_reboot() {
    if [ -f /var/run/reboot-required ]; then
        add_finding warn "Basics" "This machine is waiting for a reboot" \
            "A library or kernel update is only half applied. Weirdness that survives everything else is often this." \
            "sudo reboot" ""
    else
        add_finding ok "Basics" "No reboot pending"
    fi
}

check_oom() {
    local oom=""
    if have journalctl; then
        oom=$(journalctl -k -b --no-pager -q 2>/dev/null | grep -icE 'out of memory|oom-kill' || true)
    fi
    if [ -z "$oom" ] || [ "$oom" = "0" ]; then
        if have dmesg; then
            oom=$(dmesg 2>/dev/null | grep -icE 'out of memory|oom-kill' || true)
        fi
    fi
    oom=${oom:-0}
    if [ "$oom" -gt 0 ] 2>/dev/null; then
        add_finding warn "Basics" "Kernel killed processes for memory (OOM) ${oom}x this boot" \
            "When RAM runs dry the kernel starts killing processes. An app that closed itself is often this." \
            "journalctl -k -b | grep -i -B2 -A2 'out of memory' | tail -20" ""
    else
        add_finding ok "Basics" "No OOM kills this boot"
    fi
}

top_mem_procs() {
    ps -eo pmem=,comm= --sort=-pmem 2>/dev/null | head -3 \
        | awk '{ printf "%s%s (%s%% RAM)", sep, $2, $1; sep = ", " }'
}

check_memory() {
    local total pct stotal sused spct top3
    read -r total _ pct _ stotal sused spct <<< "$(mem_values /proc/meminfo)"
    if [ -z "$total" ] || ! [ "$total" -gt 0 ] 2>/dev/null; then
        add_finding info "Performance" "Memory: could not measure"
        return
    fi
    top3=$(top_mem_procs)
    if [ "$pct" -ge 90 ]; then
        add_finding fail "Performance" "Memory nearly exhausted (${pct}% used)" \
            "Top consumers: ${top3}" \
            "free -h && ps -eo pmem=,pcpu=,comm= --sort=-pmem | head" ""
    elif [ "$pct" -ge 75 ]; then
        add_finding warn "Performance" "Memory running hot (${pct}% used)" \
            "Top consumers: ${top3}" \
            "ps -eo pmem=,pcpu=,comm= --sort=-pmem | head" ""
    else
        add_finding ok "Performance" "Memory comfortable (${pct}% of $(kb_to_human "$total"))"
    fi
    if [ -n "$stotal" ] && [ "$stotal" -gt 0 ] 2>/dev/null && [ "$spct" -ge 60 ]; then
        add_finding warn "Performance" "Swap ${spct}% used ($(kb_to_human "$sused") of $(kb_to_human "$stotal"))" \
            "Heavy swapping means the machine is short on RAM, which makes everything slow."
    fi
}

check_load() {
    local load cores
    load=$(awk '{ print $1 }' /proc/loadavg 2>/dev/null)
    cores=$(nproc 2>/dev/null || echo 1)
    [ -z "$load" ] && return
    if awk -v l="$load" -v c="$cores" 'BEGIN { exit !(l > c) }'; then
        add_finding warn "Performance" "CPU load ${load} on ${cores} cores: the queue is backed up" \
            "Load above the core count means work is waiting. top names the processes." \
            "top -b -n 1 | head -20" ""
    else
        add_finding ok "Performance" "CPU load calm (${load} on ${cores} cores)"
    fi
}

check_iowait() {
    have vmstat || return
    local wa
    wa=$(LC_ALL=C vmstat 1 2 2>/dev/null | iowait_from_vmstat)
    [ -z "$wa" ] && return
    if [ "$wa" -ge 25 ]; then
        add_finding warn "Performance" "CPU spends ${wa}% of time waiting on disk (iowait)" \
            "High iowait means storage is the bottleneck, not the CPU." \
            "iostat -x 1 5 2>/dev/null || vmstat 1" ""
    fi
}

check_zombies() {
    local z
    z=$(ps -eo stat= 2>/dev/null | awk '/^Z/ { n++ } END { print n + 0 }')
    [ -z "$z" ] && return
    if [ "$z" -gt 5 ]; then
        add_finding warn "Performance" "${z} zombie processes" \
            "Dead programs nobody reaped. Usually harmless. Occasionally a parent app is misbehaving." \
            "ps -eo pid,ppid,stat,comm | awk '\$3 ~ /^Z/'" ""
    fi
}

check_inodes() {
    local out use mount
    out=$(df -Pi -x tmpfs -x devtmpfs -x squashfs -x efivarfs -x iso9660 -x overlay 2>/dev/null | tail -n +2 | sort -k5 -rn | head -1)
    [ -z "$out" ] && return
    use=$(printf '%s' "$out" | awk '{ gsub(/%/, "", $5); print $5 }')
    mount=$(printf '%s' "$out" | awk '{ print $6 }')
    case "$use" in ''|*[!0-9]*) return ;; esac
    if [ "$use" -ge 90 ]; then
        add_finding fail "Disk" "Inodes ${use}% used on ${mount}" \
            "A filesystem can be full with zero bytes free. A flood of tiny files eats inodes (caches, sessions, mail)." \
            "df -i && du --inodes -x ${mount} 2>/dev/null | sort -rn | head" ""
    elif [ "$use" -ge 80 ]; then
        add_finding warn "Disk" "Inodes ${use}% used on ${mount}" "Worth a look before it bites."
    fi
}

check_tmp() {
    local use
    use=$(df -P /tmp 2>/dev/null | tail -1 | awk '{ gsub(/%/, "", $5); print $5 }')
    case "$use" in ''|*[!0-9]*) return ;; esac
    if [ "$use" -ge 90 ]; then
        add_finding warn "Disk" "/tmp is ${use}% full" \
            "A clogged /tmp breaks builds, browsers and updates." \
            "du -sh /tmp/* 2>/dev/null | sort -rh | head" ""
    fi
}

check_disk_health() {
    if ! have smartctl; then
        add_finding info "Disk" "Disk health: skipped" "Install smartmontools and run again as root for S.M.A.R.T. verdicts."
        return
    fi
    if [ "$IS_ROOT" = 0 ]; then
        add_finding info "Disk" "Disk health: skipped" "S.M.A.R.T. needs root. Try: sudo ./triage.sh full"
        return
    fi
    if ! have lsblk; then
        add_finding info "Disk" "Disk health: skipped" "lsblk is not available to list disks."
        return
    fi
    local d result
    for d in $(lsblk -d -o NAME,TYPE 2>/dev/null | awk '$2 == "disk" { print "/dev/" $1 }'); do
        result=$(smartctl -H "$d" 2>/dev/null | grep -iE 'result|health' | head -1)
        if printf '%s' "$result" | grep -qiE 'passed|ok'; then
            add_finding ok "Disk" "S.M.A.R.T. ${d}: healthy"
        else
            add_finding fail "Disk" "S.M.A.R.T. ${d}: did not pass (${result:-no answer})" \
                "A failing disk. Back up first, then replace it."
        fi
    done
}

check_io_errors() {
    local n=""
    if have journalctl; then
        n=$(journalctl -k -b --no-pager -q 2>/dev/null | grep -icE 'i/o error|blk_update_request|critical (medium|target) error|medium error' || true)
    fi
    if [ -z "$n" ] || [ "$n" = "0" ]; then
        if have dmesg; then
            n=$(dmesg 2>/dev/null | grep -icE 'i/o error|blk_update_request|medium error' || true)
        fi
    fi
    n=${n:-0}
    if [ "$n" -gt 0 ] 2>/dev/null; then
        add_finding fail "Disk" "The kernel logged ${n} disk I/O errors this boot" \
            "Cable, disk or controller failing. Back up now, then investigate." \
            "journalctl -k -b | grep -i 'i/o error' | tail" ""
    fi
}

check_trim() {
    local rots=0 f
    for f in /sys/block/*/queue/rotational; do
        [ -r "$f" ] || continue
        [ "$(cat "$f" 2>/dev/null)" = "0" ] && rots=1
    done
    [ "$rots" = 1 ] || return
    have systemctl || return
    if systemctl is-enabled fstrim.timer >/dev/null 2>&1; then
        add_finding ok "Disk" "SSD TRIM: scheduled weekly (fstrim.timer)"
    else
        add_finding info "Disk" "SSD TRIM: not scheduled" \
            "Not urgent. Weekly TRIM keeps SSDs healthy long term." \
            "sudo systemctl enable --now fstrim.timer" ""
    fi
}

check_dns() {
    if getent hosts example.com >/dev/null 2>&1; then
        add_finding ok "Network" "DNS: names resolve"
        return
    fi
    if ! ip route show default 2>/dev/null | grep -q .; then
        add_finding warn "Network" "Names do not resolve and there is no default route" \
            "There is no path to the network. Fix connectivity first, then check DNS."
        return
    fi
    if ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1 || ping -c 1 -W 2 8.8.8.8 >/dev/null 2>&1; then
        add_finding fail "Network" "DNS is not resolving names" \
            "The internet answers by IP but name lookups fail. Flushing the resolver cache or switching DNS servers usually clears it." \
            "resolvectl flush-caches 2>/dev/null || cat /etc/resolv.conf" "flush_dns"
    else
        add_finding fail "Network" "DNS is not resolving names" \
            "Name lookups fail and the public IP probe did not answer either. Check the router, VPN, or DNS settings first." \
            "resolvectl flush-caches 2>/dev/null || cat /etc/resolv.conf" "flush_dns"
    fi
}

check_iface_errors() {
    local d rx tx name total=0 details=""
    for d in /sys/class/net/*; do
        name=${d##*/}
        [ "$name" = "lo" ] && continue
        rx=$(cat "$d/statistics/rx_errors" 2>/dev/null || echo 0)
        tx=$(cat "$d/statistics/tx_errors" 2>/dev/null || echo 0)
        case "${rx}${tx}" in *[!0-9]*) continue ;; esac
        if [ "$rx" -gt 0 ] || [ "$tx" -gt 0 ]; then
            total=$((total + rx + tx))
            details="${details}${name}(rx:${rx} tx:${tx}) "
        fi
    done
    if [ "$total" -gt 0 ]; then
        add_finding warn "Network" "Interface errors: ${details}" \
            "Climbing counters mean a bad cable, flaky driver or duplex mismatch, not a config problem." \
            "ip -s link" ""
    fi
}

check_firewall() {
    have systemctl || return
    if systemctl is-active --quiet ufw 2>/dev/null; then
        add_finding ok "Security" "Firewall: ufw active"
        return
    fi
    if systemctl is-active --quiet firewalld 2>/dev/null; then
        add_finding ok "Security" "Firewall: firewalld active"
        return
    fi
    if systemctl is-active --quiet nftables 2>/dev/null; then
        add_finding ok "Security" "Firewall: nftables active"
        return
    fi
    add_finding info "Security" "No firewall appears to be active" \
        "ufw, firewalld and nftables are all idle. Fine behind a router you trust. Worth enabling otherwise." \
        "sudo ufw enable" ""
}

check_failed_services() {
    have systemctl || return
    local units count u
    units=$(systemctl list-units --type=service --state=failed --no-legend --no-pager 2>/dev/null \
        | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /\.(service|timer|mount|socket)$/) { print $i; break } }')
    if [ -z "$units" ]; then
        add_finding ok "Boot and services" "Services: no failed units"
        return
    fi
    count=$(printf '%s\n' "$units" | grep -c .)
    if [ "$count" -eq 1 ]; then
        u=$(printf '%s' "$units" | head -1)
        add_finding fail "Boot and services" "systemd unit failed: ${u}" \
            "A service was asked to start and did not. Restart it if it should be running." \
            "systemctl status ${u}" ""
    else
        add_finding fail "Boot and services" "${count} systemd units failed: $(printf '%s' "$units" | tr '\n' ' ')" \
            "Several services failed to start. Restart the ones that should be running." \
            "systemctl --failed" ""
    fi
}

check_system_state() {
    have systemctl || return
    local st
    st=$(systemctl is-system-running 2>/dev/null)
    case "$st" in
        degraded)
            add_finding warn "Boot and services" "Overall system state: degraded" \
                "At least one unit failed. The finding above says which." ;;
        running|"") ;;
        *)
            add_finding info "Boot and services" "systemd state: ${st}" ;;
    esac
}

check_boot_time() {
    local bt short
    bt=$(trun 10 systemd-analyze 2>/dev/null | head -1)
    [ -z "$bt" ] && return
    short=$(printf '%s' "$bt" | awk -F' = ' '{ print $NF }' | sed 's/[[:space:]]*$//')
    [ -z "$short" ] && short="$bt"
    add_finding info "Boot and services" "Last boot took ${short}" \
        "To see what is slow: systemd-analyze blame | head"
}

check_log_errors() {
    local out="" n=0 accessible=0 hint="" dout="" drc=0 summary=""
    if have journalctl; then
        out=$(journalctl -p 3 -b --no-pager -q 2>/dev/null)
        if [ -n "$out" ]; then
            accessible=1
        else
            hint=$(journalctl -p 3 -b --no-pager -q 2>&1 >/dev/null | head -3)
            case "$hint" in
                *"not seeing"*|*"not permitted"*|*"Permission"*|*"insufficient"*|*"Failed"*)
                    accessible=0 ;;
                *)
                    accessible=1 ;;
            esac
        fi
        n=$(printf '%s\n' "$out" | grep -c . || true)
    fi
    if [ "$accessible" = 0 ] && have dmesg; then
        dout=$(dmesg --level=err 2>/dev/null)
        drc=$?
        if [ "$drc" = 0 ]; then
            accessible=1
            out=$(printf '%s\n' "$dout" | sed 's/^\[[^]]*\] //')
            n=$(printf '%s\n' "$out" | grep -c . || true)
        fi
    fi
    if [ "$accessible" = 0 ]; then
        add_finding info "Logs" "Log access limited" "Run as root for the full error picture: sudo ./triage.sh full"
        return
    fi
    if [ "${n:-0}" = 0 ]; then
        add_finding ok "Logs" "No error level entries this boot"
        return
    fi
    summary=$(printf '%s\n' "$out" \
        | sed -E 's/^[A-Z][a-z]{2} [0-9 ]{1,2} [0-9:]{8} [^ ]+ //; s/^[^:]+: //' \
        | cut -c1-100 | sort | uniq -c | sort -rn | head -3 \
        | awk '{ c = $1; $1 = ""; s = s sep c "x" $0; sep = " · " } END { print substr(s, 1, 220) }')
    add_finding warn "Logs" "${n} error level entries this boot" \
        "Loudest: ${summary}" \
        "journalctl -p 3 -b --no-pager | tail -40" ""
}

check_updates() {
    local n=""
    if have apt-get; then
        n=$(apt list --upgradable 2>/dev/null | tail -n +2 | grep -c . || true)
        [ "${n:-0}" = 0 ] && n=$(apt-get -s dist-upgrade 2>/dev/null | awk '/^Inst/ { c++ } END { print c + 0 }')
        if [ "${n:-0}" -gt 0 ] 2>/dev/null; then
            add_finding info "Updates" "${n} package updates pending" \
                "Not urgent by itself. Updates fix bugs you may be hitting." \
                "sudo apt update && sudo apt upgrade" ""
        else
            add_finding ok "Updates" "Packages: nothing pending"
        fi
    elif have dnf; then
        local out rc
        out=$(trun 60 dnf -q check-update)
        rc=$?
        if [ "$rc" = 100 ]; then
            n=$(printf '%s\n' "$out" | grep -cE '^[[:alnum:]]' || true)
            add_finding info "Updates" "${n} package updates pending" \
                "Run when convenient." "sudo dnf upgrade" ""
        elif [ "$rc" = 0 ]; then
            add_finding ok "Updates" "Packages: nothing pending"
        else
            add_finding info "Updates" "Updates: could not check (dnf exit ${rc})"
        fi
    elif have pacman; then
        if have checkupdates; then
            n=$(checkupdates 2>/dev/null | grep -c . || true)
        fi
        [ "${n:-0}" = 0 ] && n=$(pacman -Qu 2>/dev/null | grep -c . || true)
        if [ "${n:-0}" -gt 0 ] 2>/dev/null; then
            add_finding info "Updates" "${n} package updates pending" \
                "Run when convenient." "sudo pacman -Syu" ""
        else
            add_finding ok "Updates" "Packages: nothing pending"
        fi
    else
        add_finding info "Updates" "Updates: skipped" "No known package manager found."
    fi
}

check_ssh_bruteforce() {
    if ! pgrep -x sshd >/dev/null 2>&1 \
        && ! systemctl is-active --quiet ssh 2>/dev/null \
        && ! systemctl is-active --quiet sshd 2>/dev/null; then
        return
    fi
    have journalctl || return
    local n
    n=$(journalctl -u ssh -u sshd -S -1d --no-pager -q 2>/dev/null | grep -icE 'failed password|invalid user' || true)
    [ -z "$n" ] && return
    if [ "$n" -ge 50 ]; then
        add_finding warn "Security" "${n} failed SSH logins in the last day" \
            "The internet is knocking. Normal for public servers, but make sure key only auth is on." \
            "journalctl -u ssh -S -1d | grep -i 'failed password' | tail" ""
    elif [ "$n" -gt 0 ]; then
        add_finding info "Security" "${n} failed SSH attempts in the last day" "Background noise unless it spikes."
    fi
}

# ==========================================================================
# Check bundles by symptom
# ==========================================================================
tier0_checks() {
    check_disk_space
    check_network_core
    check_clock
    check_pending_reboot
    check_oom
}

slow_checks() {
    check_load
    check_memory
    check_iowait
    check_zombies
}

network_checks() {
    check_dns
    check_iface_errors
    check_firewall
}

disk_checks() {
    check_inodes
    check_tmp
    check_disk_health
    check_io_errors
    check_trim
}

boot_checks() {
    check_failed_services
    check_system_state
    check_boot_time
    check_updates
}

log_checks() {
    check_log_errors
}

security_checks() {
    check_ssh_bruteforce
}

run_checks_for() {
    case "$1" in
        slow)          tier0_checks; slow_checks; check_io_errors; log_checks ;;
        network)       tier0_checks; network_checks ;;
        disk)          check_disk_space; disk_checks; log_checks ;;
        boot)          tier0_checks; boot_checks; log_checks ;;
        mystery|full)  tier0_checks; slow_checks; disk_checks; network_checks
                       boot_checks; log_checks; security_checks ;;
    esac
}

# ==========================================================================
# Recent changes
# ==========================================================================
recent_changes() {
    local -a lines=()
    local rb up pkgs etc l
    if have last; then
        rb=$(last -F reboot 2>/dev/null | head -1 | cut -c1-60)
        [ -n "$rb" ] && lines+=("Last reboot: ${rb}")
    fi
    up=$(uptime_short)
    [ -n "$up" ] && lines+=("Uptime: ${up}")
    if have dpkg-query; then
        pkgs=$(zgrep -hE ' install ' /var/log/dpkg.log* 2>/dev/null \
            | awk -v d="$(date -d '7 days ago' '+%Y-%m-%d')" '$1 >= d { print $4 }' \
            | sort -u | head -12 | tr '\n' ' ')
    elif have pacman; then
        pkgs=$(grep -E '\[ALPM\] installed' /var/log/pacman.log 2>/dev/null \
            | tail -12 | sed -E 's/.*installed ([^ ]+).*/\1/' | tr '\n' ' ')
    elif have rpm; then
        pkgs=$(rpm -qa --qf '%{INSTALLTIME} %{NAME}\n' 2>/dev/null \
            | awk -v t=$(( $(date +%s) - 604800 )) '$1 >= t { print $2 }' \
            | sort | head -12 | tr '\n' ' ')
    fi
    [ -n "$pkgs" ] && lines+=("New packages (7d): ${pkgs}")
    etc=$(find /etc -xdev -type f -mtime -7 2>/dev/null \
        | grep -v '^/etc/systemd/system/snap' | head -8 | tr '\n' ' ')
    [ -n "$etc" ] && lines+=("Recently modified under /etc: $(printf '%s' "$etc" | sed 's|/etc/||g')")
    if [ "${#lines[@]}" -gt 0 ]; then
        bold "Recent changes (the 'it worked yesterday' file):"
        for l in "${lines[@]}"; do
            printf '  • %s\n' "$l"
            printf '%s\n' "$l" >> "$CHANGES_BUF"
        done
        say ""
    fi
}

# ==========================================================================
# Safe actions and suggested commands
# ==========================================================================
run_safe_action() {
    case "$1" in
        flush_dns)
            if have resolvectl; then
                resolvectl flush-caches 2>&1 | sed 's/^/     /'
            elif have systemd-resolve; then
                systemd-resolve --flush-caches 2>&1 | sed 's/^/     /'
            else
                say "     no resolver cache tool found. Reconnect the network or reboot."
            fi
            ;;
        *)
            say "     unknown action: $1"
            return 1
            ;;
    esac
}

offer_actions() {
    [ "$FIX_ENABLED" = 1 ] || return 0
    local line sev cat title detail fix action ans
    local -a auto_fix=()
    local -a manual=()
    while IFS= read -r line; do
        [ -n "$line" ] && auto_fix+=("$line")
    done < <(awk 'BEGIN { FS = sprintf("%c", 31) } ($1 == "warn" || $1 == "fail") && $6 != ""' "$FINDINGS")
    if [ "${#auto_fix[@]}" -gt 0 ]; then
        hr
        bold "Safe actions (TriageBrief asks before each one):"
        for line in "${auto_fix[@]}"; do
            IFS=$'\037' read -r sev cat title detail fix action <<< "$line"
            printf ' %s\n   run: %s\n' "$title" "$fix"
            if [ "$IS_TTY" = 1 ]; then
                printf '   Run it now? [y/N] '
                read -r ans || ans=""
            else
                ans=n
            fi
            case "$ans" in
                y|Y|yes)
                    say "   running..."
                    run_safe_action "$action" | sed 's/^/   /'
                    ;;
                *) say "   skipped" ;;
            esac
        done
    fi
    while IFS= read -r line; do
        [ -n "$line" ] && manual+=("$line")
    done < <(awk 'BEGIN { FS = sprintf("%c", 31) } ($1 == "warn" || $1 == "fail") && $5 != "" && $6 == ""' "$FINDINGS")
    if [ "${#manual[@]}" -gt 0 ]; then
        say ""
        bold "Suggested commands (run these yourself when ready):"
        for line in "${manual[@]}"; do
            IFS=$'\037' read -r sev cat title detail fix action <<< "$line"
            printf '  %s\n    %s\n' "$title" "$fix"
        done
    fi
}

# ==========================================================================
# Snapshot and diff
# ==========================================================================
snapshot_path() {
    local name=$1 safe
    safe=$(printf '%s' "$name" | sed 's/[^A-Za-z0-9._-]/_/g')
    printf '%s/snapshot-%s.txt' "$TRIAGE_HOME" "$safe"
}

snap_collect() {
    echo "meta::format=2"
    echo "meta::snapshot_date=$(date '+%F %T')"
    echo "meta::hostname=$(hostname 2>/dev/null)"
    echo "meta::os=$(uname -sr)"
    echo "meta::kernel=$(uname -r)"
    echo "meta::uptime_days=$(( $(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0) / 86400 ))"
    if have dpkg-query; then
        dpkg-query -W -f='package::${Package} ${Version}\n' 2>/dev/null
    elif have rpm; then
        rpm -qa --qf 'package::%{NAME} %{VERSION}-%{RELEASE}\n' 2>/dev/null | sort
    fi
    if have systemctl; then
        systemctl list-units --type=service --state=running --no-legend --no-pager 2>/dev/null \
            | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /\.service$/) { print "service::" $i; break } }'
        systemctl list-unit-files --state=enabled --no-legend --no-pager 2>/dev/null \
            | awk '{ print "enabled::" $1 }'
    fi
    df -PTl -x tmpfs -x devtmpfs -x squashfs -x efivarfs -x iso9660 -x overlay 2>/dev/null | tail -n +2 \
        | awk '{ print "disk::" $7 " " $2 " " $3 }'
    ip -o -4 addr show 2>/dev/null | awk '{ split($4, a, "/"); print "net::" $2 " " a[1] }'
    if have ss; then
        ss -tuln 2>/dev/null | tail -n +2 | awk '{ print "port::" $1 " " $5 }'
    fi
    awk -F: '$3 >= 1000 && $3 < 65534 { print "user::" $1 }' /etc/passwd 2>/dev/null
}

do_snapshot() {
    local name="${NAME:-$(date '+%Y%m%d-%H%M')}"
    local file
    file=$(snapshot_path "$name")
    if ! snap_collect | sort -u > "$file"; then
        say "Could not write snapshot to ${file}." >&2
        exit 3
    fi
    chmod 600 "$file" 2>/dev/null
    say ""
    bold "Snapshot saved: ${file}"
    say "When things go sideways later, run:"
    say "  ${C_BOLD}./triage.sh diff ${name}${C_OFF}"
    say "TriageBrief will show what changed."
}

group_changes() {
    awk -F'::' -v s="$1" '
        NF > 1 {
            sub(/^[<>] /, "")
            k = $1
            v = substr($0, length(k) + 3)
            if      (k == "meta")    key = "system info"
            else if (k == "package") key = "packages"
            else if (k == "service") key = "running services"
            else if (k == "enabled") key = "enabled units"
            else if (k == "disk")    key = "disks"
            else if (k == "net")     key = "network"
            else if (k == "port")    key = "listening ports"
            else if (k == "user")    key = "user accounts"
            else key = k
            out[key] = out[key] (out[key] ? ", " : "") v
        }
        END { for (k in out) printf "%s %-18s %s\n", s, k, out[k] }'
}

do_diff() {
    local old new dline added removed
    if [ -n "$NAME" ]; then
        old=$(snapshot_path "$NAME")
    else
        old=$(ls -1t "$TRIAGE_HOME"/snapshot-*.txt 2>/dev/null | head -1)
    fi
    if [ -z "$old" ] || [ ! -f "$old" ]; then
        say "No snapshot found in ${TRIAGE_HOME}. Take one first: ./triage.sh snapshot"
        exit 64
    fi
    new=$(mktemp) || exit 1
    dline=$(mktemp) || { rm -f "$new"; exit 1; }
    snap_collect | sort -u > "$new"
    diff "$old" "$new" > "$dline" 2>/dev/null
    added=$(grep '^> ' "$dline" | grep -v 'meta::snapshot_date' | grep -v 'meta::format')
    removed=$(grep '^< ' "$dline" | grep -v 'meta::snapshot_date' | grep -v 'meta::format')
    say ""
    bold "Comparing against: ${old##*/} ($(grep -m1 'snapshot_date=' "$old" | cut -d= -f2-))"
    if [ -z "$added" ] && [ -z "$removed" ]; then
        say "Nothing changed since that snapshot. Whatever is wrong, it is not new. Look elsewhere."
    else
        bold "What changed:"
        if [ -n "$added" ]; then
            printf '%s\n' "$added" | group_changes "+" | sort
        fi
        if [ -n "$removed" ]; then
            printf '%s\n' "$removed" | group_changes "-" | sort
        fi
    fi
    rm -f "$new" "$dline"
}

# ==========================================================================
# History
# ==========================================================================
history_file() {
    printf '%s/history.log' "$TRIAGE_HOME"
}

last_history_for_mode() {
    local f
    f=$(history_file)
    [ -f "$f" ] || return 0
    awk -F'|' -v m="$1" '$3 == m { last = $0 } END { if (last != "") print last }' "$f"
}

log_history() {
    echo "$(date +%s)|$(date '+%F %T')|$MODE|$SCORE|$WARN_COUNT|$FAIL_COUNT" >> "$(history_file)" 2>/dev/null
}

do_history() {
    local f
    f=$(history_file)
    if [ ! -f "$f" ]; then
        say "No checkup history yet. Run a checkup first."
        return
    fi
    bold "Past checkups:"
    tail -n 15 "$f" | while IFS='|' read -r _ ts mode score w fail; do
        printf '  %-20s %-8s %3s/100  (%s warn, %s fail)\n' "$ts" "$mode" "$score" "$w" "$fail"
    done
}

# ==========================================================================
# Report and redaction
# ==========================================================================
top_recommendations() {
    awk 'BEGIN { FS = sprintf("%c", 31) }
        $1 == "warn" || $1 == "fail" {
            r = ($1 == "fail") ? 3 : 2
            hasfix = ($5 != "") ? 1 : 0
            printf "%d\t%d\t%06d\t%s\n", r, hasfix, NR, $0
        }' "$FINDINGS" \
        | sort -t$'\t' -k1,1nr -k2,2nr -k3,3n \
        | head -n 3 | cut -f4-
}

render_findings_md() {
    awk 'BEGIN { FS = sprintf("%c", 31) }
        {
            sev[NR] = $1
            cat[NR] = $2
            title[NR] = $3
            detail[NR] = $4
            if (!(cat[NR] in seen)) {
                seen[cat[NR]] = 1
                order[++ncat] = cat[NR]
            }
        }
        END {
            for (i = 1; i <= ncat; i++) {
                c = order[i]
                print "### " c
                print ""
                for (j = 1; j <= NR; j++) {
                    if (cat[j] != c) continue
                    label = (sev[j] == "fail") ? "FAIL" : ((sev[j] == "warn") ? "WARN" : ((sev[j] == "ok") ? "OK" : "INFO"))
                    line = "- **" label "** **" title[j] "**"
                    if (detail[j] != "") line = line ": " detail[j]
                    print line
                }
                print ""
            }
        }' "$FINDINGS"
}

redact() {
    local -a args=(-E)
    local user_re hn hn_s esc
    if [ -n "${USER:-}" ] && [ "${#USER}" -ge 3 ] && [ "$USER" != "root" ]; then
        user_re=$(printf '%s' "$USER" | sed 's/[][\\.^$*+?(){}|]/\\&/g')
        args+=(-e "s/\\b${user_re}\\b/you/g")
    fi
    args+=(-e 's|/home/[^/ ]+|/home/you|g')
    args+=(-e 's|/root/[^/ ]+|/root/you|g')
    args+=(-e 's|/run/user/[0-9]+|/run/user/you|g')
    args+=(-e 's/\b127\.0\.0\.1\b/__LOCALHOST__/g')
    args+=(-e 's/\b([0-9]{1,3}\.){3}[0-9]{1,3}\b/x.x.x.x/g')
    args+=(-e 's/\b([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\b/xx:xx:xx:xx:xx:xx/g')
    args+=(-e 's/\b([0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}\b/[ipv6]/g')
    args+=(-e 's/([0-9A-Fa-f]{1,4}:)+:[0-9A-Fa-f:]*/[ipv6]/g')
    args+=(-e 's/::[0-9A-Fa-f:]*[0-9A-Fa-f][0-9A-Fa-f:]*/[ipv6]/g')
    args+=(-e 's/__LOCALHOST__/127.0.0.1/g')
    hn=$(hostname 2>/dev/null)
    hn_s=$(hostname -s 2>/dev/null)
    if [ -n "$hn" ]; then
        esc=$(printf '%s' "$hn" | sed 's/[^a-zA-Z0-9.-]/./g')
        args+=(-e "s/\\b${esc}\\b/your machine/g")
    fi
    if [ -n "$hn_s" ] && [ "$hn_s" != "$hn" ]; then
        esc=$(printf '%s' "$hn_s" | sed 's/[^a-zA-Z0-9.-]/./g')
        args+=(-e "s/\\b${esc}\\b/your machine/g")
    fi
    sed "${args[@]}"
}

build_report() {
    local total verdict priv
    total=$(awk '/^MemTotal:/ { print $2; exit }' /proc/meminfo 2>/dev/null)
    total=${total:-0}
    verdict=$(verdict_for "$SCORE")
    if [ "$IS_ROOT" = 1 ]; then
        priv="root"
    else
        priv="standard user"
    fi
    echo "# TriageBrief report"
    echo ""
    echo "_Generated $(date '+%F %T') | mode: ${MODE} | TriageBrief v${VERSION}_"
    echo ""
    echo "**Health score: ${SCORE}/100** (${verdict})"
    echo ""
    echo "Found **${FAIL_COUNT}** failure(s) and **${WARN_COUNT}** warning(s)."
    echo ""
    echo "## System"
    echo ""
    echo "- OS: $(os_pretty)"
    echo "- Kernel: $(uname -sr)"
    echo "- Session: $(session_description)"
    echo "- Hardware: $(nproc 2>/dev/null || echo 1) logical cores, $(kb_to_human "$total") RAM"
    echo "- Privilege: ${priv}"
    echo "- Uptime: $(uptime_short)"
    echo ""
    echo "## Top things to try"
    echo ""
    local line i=0 sev cat title detail fix action
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        i=$((i + 1))
        IFS=$'\037' read -r sev cat title detail fix action <<< "$line"
        echo "${i}. **${title}**"
        [ -n "$detail" ] && echo "   - ${detail}"
        [ -n "$fix" ] && echo "   - Try: \`${fix}\`"
        echo ""
    done < <(top_recommendations)
    if [ "$i" -eq 0 ]; then
        echo "Nothing urgent. No failures or warnings were found."
        echo ""
    fi
    echo "## Findings"
    echo ""
    render_findings_md
    if [ -s "$CHANGES_BUF" ]; then
        echo "## Recent changes"
        echo ""
        while IFS= read -r line; do
            echo "- ${line}"
        done < "$CHANGES_BUF"
        echo ""
    fi
    echo "---"
    echo "_Scoring: each FAIL costs 15 points and each WARN costs 5 points._"
    echo "_Redaction masks the local username, hostname, IPv4 and IPv6 addresses, MAC addresses and home directory paths. Review the report before posting it publicly._"
}

write_report() {
    local path=$1 tmp
    if [ -d "$path" ]; then
        say "Report path is a directory: ${path}" >&2
        return 1
    fi
    if ! build_report > "$REPORT_FULL"; then
        say "Could not build the report." >&2
        return 1
    fi
    tmp=$(mktemp) || { say "Could not create a temporary file." >&2; return 1; }
    if ! redact < "$REPORT_FULL" > "$tmp"; then
        rm -f "$tmp"
        say "Redaction failed. Nothing was written." >&2
        return 1
    fi
    if ! mv -f "$tmp" "$path" 2>/dev/null; then
        rm -f "$tmp"
        say "Could not write the report to ${path}." >&2
        return 1
    fi
    chmod 600 "$path" 2>/dev/null
    say ""
    bold "Report written: ${path}"
    say "(Common identifiers are masked. Review it before posting publicly.)"
}

# ==========================================================================
# Menus and flow
# ==========================================================================
usage() {
    cat <<'EOF'
TriageBrief: offline computer triage for Linux and Windows.

Usage:
  ./triage.sh                     interactive menu
  ./triage.sh slow                "it is slow" workup
  ./triage.sh network             network trouble
  ./triage.sh disk                storage worries
  ./triage.sh boot                boot, startup, or services
  ./triage.sh mystery             "no idea what is wrong" (everything)
  ./triage.sh full                full checkup
  ./triage.sh snapshot [name]     save a known good baseline
  ./triage.sh diff [name]         show what changed since a baseline
  ./triage.sh history             list past checkups

Flags:
  --fix             offer to run safe actions, asking each time
  --report [PATH]   write a redacted Markdown report
  --ascii           plain symbols, no emoji, no color
  --no-color        keep symbols, drop color
  --version         print the version and exit
  --help            print this help and exit

TriageBrief is read only by default and never changes anything without asking.
Exit codes: 0 healthy, 1 warnings, 2 failures, 3 report write failure,
64 usage error or missing snapshot.
EOF
}

interactive_menu() {
    hr
    bold "TriageBrief: what is bothering the machine today?"
    say "  1) It is slow"
    say "  2) Network trouble"
    say "  3) Disk or storage worries"
    say "  4) Boot, startup, or services acting up"
    say "  5) Something is broken and I have no idea what"
    say "  6) Full checkup"
    say "  7) Save a snapshot (baseline for a later diff)"
    say "  8) Compare against a snapshot"
    say "  9) Past checkups"
    say "  0) Exit"
    printf "Pick a number: "
    local choice
    read -r choice || exit 0
    case "$choice" in
        1) MODE=slow ;;
        2) MODE=network ;;
        3) MODE=disk ;;
        4) MODE=boot ;;
        5) MODE=mystery ;;
        6) MODE=full ;;
        7)
            printf "Name this snapshot (blank = date and time): "
            read -r NAME || NAME=""
            do_snapshot
            exit 0
            ;;
        8) do_diff; exit 0 ;;
        9) do_history; exit 0 ;;
        *) say "Another time, then."; exit 0 ;;
    esac
}

main_run() {
    say ""
    bold "TriageBrief v${VERSION} | mode: ${MODE}"
    dim "Read only checks. Nothing is changed without your consent."
    say ""
    recent_changes
    run_checks_for "$MODE"
    SCORE=$((100 - WARN_COUNT * 5 - FAIL_COUNT * 15))
    [ "$SCORE" -lt 0 ] && SCORE=0
    if [ "$FIX_ENABLED" = 1 ]; then
        offer_actions
    fi
}

wrap_up() {
    hr
    local prev prev_score prev_ts ans report_rc=0
    prev=$(last_history_for_mode "$MODE")
    bold "TriageBrief verdict: ${SCORE}/100 ($(verdict_for "$SCORE"))"
    if [ -n "$prev" ]; then
        prev_score=$(printf '%s' "$prev" | cut -d'|' -f4)
        prev_ts=$(printf '%s' "$prev" | cut -d'|' -f2)
        if [ -n "$prev_score" ] && [ "$prev_score" != "$SCORE" ]; then
            if [ "$SCORE" -gt "$prev_score" ] 2>/dev/null; then
                say "Last ${MODE} checkup (${prev_ts}) scored ${prev_score}. You are up to ${SCORE}."
            else
                say "Last ${MODE} checkup (${prev_ts}) scored ${prev_score}. Now ${SCORE}. The findings above say where."
            fi
        fi
    fi
    log_history
    if [ "$WANT_REPORT" = 1 ]; then
        [ -z "$REPORT_PATH" ] && REPORT_PATH="triage-report-$(date '+%Y%m%d-%H%M%S').md"
        write_report "$REPORT_PATH" || report_rc=1
    elif [ "$IS_TTY" = 1 ]; then
        printf "Save a redacted, shareable report? [y/N] "
        read -r ans || ans=""
        case "$ans" in
            y|Y|yes)
                REPORT_PATH="triage-report-$(date '+%Y%m%d-%H%M%S').md"
                write_report "$REPORT_PATH" || report_rc=1
                ;;
        esac
    fi
    if [ "$report_rc" != 0 ]; then
        exit 3
    fi
    if [ "$FAIL_COUNT" -gt 0 ]; then exit 2; fi
    if [ "$WARN_COUNT" -gt 0 ]; then exit 1; fi
    exit 0
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            full|--full)   MODE=full ;;
            slow|--slow)   MODE=slow ;;
            network|net)   MODE=network ;;
            disk)          MODE=disk ;;
            boot)          MODE=boot ;;
            mystery)       MODE=mystery ;;
            snapshot)
                MODE=snapshot
                if [ -n "${2:-}" ] && [ "${2:0:1}" != "-" ]; then
                    NAME="$2"
                    shift
                fi
                ;;
            diff)
                MODE="diff"
                if [ -n "${2:-}" ] && [ "${2:0:1}" != "-" ]; then
                    NAME="$2"
                    shift
                fi
                ;;
            history)       MODE=history ;;
            --fix)         FIX_ENABLED=1 ;;
            --report)
                WANT_REPORT=1
                if [ -n "${2:-}" ] && [ "${2:0:1}" != "-" ]; then
                    REPORT_PATH="$2"
                    shift
                fi
                ;;
            --report=*)
                WANT_REPORT=1
                REPORT_PATH=${1#--report=}
                ;;
            --ascii)       ASCII=1 ;;
            --no-color)    NO_COLOR=1 ;;
            --version)
                say "TriageBrief ${VERSION}"
                exit 0
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                say "TriageBrief does not know '$1'. Try --help." >&2
                exit 64
                ;;
        esac
        shift
    done
}

init_runtime() {
    FINDINGS=$(mktemp) || exit 1
    CHANGES_BUF=$(mktemp) || exit 1
    REPORT_FULL=$(mktemp) || exit 1
    trap 'rm -f "$FINDINGS" "$CHANGES_BUF" "$REPORT_FULL"' EXIT
    mkdir -p "$TRIAGE_HOME" 2>/dev/null
    chmod 700 "$TRIAGE_HOME" 2>/dev/null
    if [ "$(id -u)" = "0" ]; then
        IS_ROOT=1
    fi
    if [ -t 0 ]; then
        IS_TTY=1
    fi
}

main() {
    parse_args "$@"
    setup_style
    if [ "$MODE" = "menu" ] && [ ! -t 0 ]; then
        MODE=full
    fi
    init_runtime
    case "$MODE" in
        snapshot) do_snapshot; exit 0 ;;
        diff)     do_diff; exit 0 ;;
        history)  do_history; exit 0 ;;
    esac
    if [ "$MODE" = "menu" ]; then
        interactive_menu
    fi
    main_run
    wrap_up
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi

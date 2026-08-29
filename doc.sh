#!/usr/bin/env bash
#
#   Doc — the house call for your computer.                (Linux edition)
#
#   A friendly troubleshooter. Run it, tell it what's wrong, get plain-English
#   answers and a short list of things to try. Read-only by default; the only
#   commands Doc ever runs for you are the safe ones, and only if you approve.
#
#   Usage:  ./doc.sh                    interactive menu
#           ./doc.sh slow|network|disk|boot|mystery
#           ./doc.sh full               every test Doc knows
#           ./doc.sh snapshot [name]    save a "known good" baseline
#           ./doc.sh diff [name]        what changed since the baseline?
#           ./doc.sh history            past checkups
#
#   Flags:  --fix            offer to run the SAFE fixes (Doc always asks first)
#           --report [PATH]  write a redacted markdown report you can share
#           --yes            don't ask, assume yes (report saving, fixes)
#           --ascii          no emoji, no color (dumb terminals, logging)
#           --no-color       keep emoji, drop the colors
#
#   Doc never changes anything without asking, and never automates anything
#   destructive. Suggested-but-risky fixes are printed for you to run yourself.
#   Exit codes: 0 healthy · 1 warnings only · 2 at least one failure.
#
VERSION="1.0.0"
DOC_HOME="${DOC_HOME:-$HOME/.doc}"
export LC_ALL=C 2>/dev/null

# --------------------------------------------------------------------------
#  Pretty bits
# --------------------------------------------------------------------------
ASCII=0
[ -n "$DOC_ASCII" ] && ASCII=1
setup_style() {
    if [ "$ASCII" = 1 ]; then
        C_BOLD=""; C_DIM=""; C_OK=""; C_WARN=""; C_BAD=""; C_INFO=""; C_OFF=""
        SYM_OK="[OK]"; SYM_WARN="[!!]"; SYM_BAD="[XX]"; SYM_INFO="[..]"
    else
        if [ -t 1 ] && [ -z "$NO_COLOR" ]; then
            C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'; C_OK=$'\033[32m'; C_WARN=$'\033[33m'
            C_BAD=$'\033[31m'; C_INFO=$'\033[36m'; C_OFF=$'\033[0m'
        else
            C_BOLD=""; C_DIM=""; C_OK=""; C_WARN=""; C_BAD=""; C_INFO=""; C_OFF=""
        fi
        SYM_OK="✅"; SYM_WARN="⚠️"; SYM_BAD="❌"; SYM_INFO="ℹ️"
    fi
}

say()  { printf '%s\n' "$*"; }
dim()  { printf '%s%s%s\n' "$C_DIM" "$*" "$C_OFF"; }
bold() { printf '%s%s%s\n' "$C_BOLD" "$*" "$C_OFF"; }
hr()   { printf '%s\n' "────────────────────────────────────────────────────────"; }

trun() {   # trun SECONDS command... — nothing hangs on a sick machine
    local t=$1; shift
    if command -v timeout >/dev/null 2>&1; then
        timeout "$t" "$@" 2>/dev/null
    else
        "$@" 2>/dev/null
    fi
}
have() { command -v "$1" >/dev/null 2>&1; }

# --------------------------------------------------------------------------
#  State
# --------------------------------------------------------------------------
MODE="menu" NAME="" FIX_ENABLED=0 WANT_REPORT=0 REPORT_PATH="" ASSUME_YES=0
WARN_COUNT=0 FAIL_COUNT=0 SCORE=100
IS_ROOT=0; [ "$(id -u)" = "0" ] && IS_ROOT=1
IS_TTY=0;  [ -t 0 ] && IS_TTY=1

FINDINGS=$(mktemp)   || exit 1
CHANGES_BUF=$(mktemp) || exit 1
REPORT_FULL=$(mktemp) || exit 1
trap 'rm -f "$FINDINGS" "$CHANGES_BUF" "$REPORT_FULL"' EXIT
mkdir -p "$DOC_HOME" 2>/dev/null

# Record a finding, print it live, count it.
#   add_finding SEVERITY CATEGORY TITLE [DETAIL] [FIX_CMD] [RISK]
#   severity: ok | info | warn | fail
#   risk:     low  (Doc may offer to run it with --fix) | high (print only)
# Records use the ASCII unit separator (\037) so empty fields survive the trip.
add_finding() {
    local sev=$1 cat=$2 title=$3 detail=${4:-} fix=${5:-} risk=${6:-high} sym
    title=${title//$'\t'/ }; detail=${detail//$'\t'/ }; fix=${fix//$'\t'/ }
    title=${title//$'\037'/ }; detail=${detail//$'\037'/ }; fix=${fix//$'\037'/ }
    printf '%s\037%s\037%s\037%s\037%s\037%s\n' "$sev" "$cat" "$title" "$detail" "$fix" "$risk" >> "$FINDINGS"
    case $sev in
        warn) WARN_COUNT=$((WARN_COUNT+1)); sym=$SYM_WARN ;;
        fail) FAIL_COUNT=$((FAIL_COUNT+1)); sym=$SYM_BAD ;;
        ok)   sym=$SYM_OK ;;
        *)    sym=$SYM_INFO ;;
    esac
    printf ' %s %s\n' "$sym" "$title"
    [ -n "$detail" ] && printf '      %s%s%s\n' "$C_DIM" "$detail" "$C_OFF"
    if { [ "$sev" = warn ] || [ "$sev" = fail ]; } && [ -n "$fix" ]; then
        printf '      %s→ Try:%s %s\n' "$C_BOLD" "$C_OFF" "$fix"
    fi
}

pct_of()      { awk -v a="$1" -v b="$2" 'BEGIN{ if (b<=0) print 0; else printf "%d", a*100/b }'; }
kb_to_human() { awk -v kb="$1" 'BEGIN { if (kb>=1048576) printf "%.1f GiB", kb/1048576; else if (kb>=1024) printf "%.0f MiB", kb/1024; else printf "%.0f KiB", kb }'; }

# --------------------------------------------------------------------------
#  THE CHECKS
#  Every check ends in add_finding. Checks degrade quietly when a tool or
#  permission is missing — a skipped check never breaks the run.
# --------------------------------------------------------------------------

# ---- Tier 0: the dumb stuff first ("are you sure it's plugged in?") ------

check_disk_space() {
    local fslist dev use mount had_issue=0 top
    fslist=$(df -PTl -x tmpfs -x devtmpfs -x squashfs -x efivarfs -x iso9660 -x overlay 2>/dev/null | tail -n +2)
    if [ -z "$fslist" ]; then
        add_finding info "Dumb stuff" "Disk space — could not measure"
        return
    fi
    while read -r dev _t _s _u _a use mount; do
        [ -z "$dev" ] && continue
        use=${use%\%}
        case "$use" in ''|*[!0-9]*) continue ;; esac
        if [ "$use" -ge 95 ]; then
            had_issue=1
            add_finding fail "Dumb stuff" "Disk ${mount} is ${use}% full" \
                "A nearly full disk causes slowness, crashes and failed updates — this alone can explain a lot." \
                "du -xh ${mount} --max-depth=1 2>/dev/null | sort -rh | head -15" "high"
        elif [ "$use" -ge 80 ]; then
            had_issue=1
            add_finding warn "Dumb stuff" "Disk ${mount} is ${use}% full" \
                "Getting tight. Past 90%, things start misbehaving." \
                "du -xh ${mount} --max-depth=2 2>/dev/null | sort -rh | head -15" "high"
        fi
    done <<EOF
$fslist
EOF
    if [ "$had_issue" = 0 ]; then
        top=$(printf '%s\n' "$fslist" | sort -t' ' -k6 -rn | head -1 | awk '{print $7, $6}')
        add_finding ok "Dumb stuff" "Disk space — roomy" "fullest: ${top:-unknown}"
    fi
}

check_network_core() {
    local rt gw avg
    rt=$(ip route show default 2>/dev/null | head -1)
    if [ -z "$rt" ]; then
        add_finding fail "Dumb stuff" "No default route — the machine thinks it's offline" \
            "No gateway configured. Wi-Fi down, cable out, or DHCP didn't answer." \
            "nmcli networking off && nmcli networking on   # or restart NetworkManager" "low"
        return
    fi
    gw=$(printf '%s' "$rt" | awk '{print $3; exit}')
    if ping -c 2 -W 2 "$gw" >/dev/null 2>&1; then
        avg=$(ping -c 3 -W 2 "$gw" 2>/dev/null | awk -F'/' '/^rtt/{print $5}')
        if [ -n "$avg" ] && awk -v a="$avg" 'BEGIN{exit !(a>100)}'; then
            add_finding warn "Dumb stuff" "Gateway ${gw} answers slowly (${avg} ms)" \
                "A LAN gateway should answer in 1–5 ms. High numbers mean Wi-Fi trouble or a congested switch."
        else
            add_finding ok "Dumb stuff" "Network path — gateway answers${avg:+ (${avg} ms)}"
        fi
    else
        add_finding warn "Dumb stuff" "Gateway ${gw} does not answer pings" \
            "You have a route but the gateway isn't replying. Replug the cable, forget/rejoin the Wi-Fi, or reboot the router."
    fi
}

check_clock() {
    have timedatectl || return
    local sync
    sync=$(trun 5 timedatectl show -p NTPSynchronized --value)
    case "$sync" in
        yes) add_finding ok "Dumb stuff" "Clock — NTP-synced" ;;
        no)  add_finding warn "Dumb stuff" "Clock is not NTP-synced" \
                 "A drifting clock breaks logins, TLS, package downloads and log ordering." \
                 "sudo timedatectl set-ntp true" "low" ;;
        *)   add_finding info "Dumb stuff" "Clock — sync status unknown" ;;
    esac
}

check_pending_reboot() {
    if [ -f /var/run/reboot-required ]; then
        add_finding warn "Dumb stuff" "This machine is waiting for a reboot" \
            "A library or kernel update is only half-applied. Weirdness that survives everything else is often this." \
            "sudo reboot" "high"
    else
        add_finding ok "Dumb stuff" "No reboot pending"
    fi
}

check_oom() {
    local oom=""
    if have journalctl; then
        oom=$(journalctl -k -b --no-pager -q 2>/dev/null | grep -icE 'out of memory|oom-kill' || true)
    fi
    [ -z "$oom" ] && oom=$(dmesg 2>/dev/null | grep -icE 'out of memory|oom-kill' || true)
    oom=${oom:-0}
    if [ "$oom" -gt 0 ] 2>/dev/null; then
        add_finding warn "Dumb stuff" "Kernel killed process(es) for memory (OOM) ${oom}x this boot" \
            "When RAM runs dry the kernel starts shooting. 'The app just closed itself' is often this." \
            "journalctl -k -b | grep -i -B2 -A2 'out of memory' | tail -20" "low"
    else
        add_finding ok "Dumb stuff" "No OOM kills this boot"
    fi
}

# ---- Performance ----------------------------------------------------------

top_mem_procs() {
    ps -eo pmem=,comm= --sort=-pmem 2>/dev/null | head -3 \
        | awk '{printf "%s%s (%s%% RAM)", sep, $2, $1; sep=", "}'
}

check_memory() {
    local total avail used_pct top3 st su spct
    read -r total avail <<< "$(LC_ALL=C free -k 2>/dev/null | awk '/^Mem:/{print $2, $6}')"
    if [ -z "$total" ] || ! [ "$total" -gt 0 ] 2>/dev/null; then
        add_finding info "Performance" "Memory — could not measure"
        return
    fi
    used_pct=$(pct_of $((total - avail)) "$total")
    top3=$(top_mem_procs)
    if [ "$used_pct" -ge 90 ]; then
        add_finding fail "Performance" "Memory nearly exhausted (${used_pct}% used)" \
            "Top consumers: ${top3}" \
            "free -h ; ps -eo pmem=,pcpu=,comm= --sort=-pmem | head" "high"
    elif [ "$used_pct" -ge 75 ]; then
        add_finding warn "Performance" "Memory running hot (${used_pct}% used)" \
            "Top consumers: ${top3}" \
            "ps -eo pmem=,pcpu=,comm= --sort=-pmem | head" "low"
    else
        add_finding ok "Performance" "Memory — comfortable (${used_pct}% of $(kb_to_human "$total"))"
    fi
    read -r st su <<< "$(LC_ALL=C free -k 2>/dev/null | awk '/^Swap:/{print $2, $3}')"
    if [ -n "$st" ] && [ "$st" -gt 0 ] 2>/dev/null; then
        spct=$(pct_of "$su" "$st")
        if [ "$spct" -ge 60 ]; then
            add_finding warn "Performance" "Swap ${spct}% used ($(kb_to_human "$su") of $(kb_to_human "$st"))" \
                "Heavy swapping means the machine is juggling RAM like hot potatoes — a classic 'everything is slow' cause."
        fi
    fi
}

check_load() {
    local load cores
    load=$(awk '{print $1}' /proc/loadavg 2>/dev/null)
    cores=$(nproc 2>/dev/null || echo 1)
    [ -z "$load" ] && return
    if awk -v l="$load" -v c="$cores" 'BEGIN{exit !(l > c)}'; then
        add_finding warn "Performance" "CPU load ${load} on ${cores} cores — the queue is backed up" \
            "Load above core count means work is waiting. 'top' below names names." \
            "top -b -n 1 | head -20" "low"
    else
        add_finding ok "Performance" "CPU load — calm (${load} on ${cores} cores)"
    fi
}

check_iowait() {
    have vmstat || return
    local vout idx wa
    vout=$(LC_ALL=C vmstat 1 2 2>/dev/null) || return
    idx=$(printf '%s\n' "$vout" | sed -n '2p' | tr -s ' ' '\n' | grep -nx 'wa' | cut -d: -f1)
    [ -z "$idx" ] && return
    wa=$(printf '%s\n' "$vout" | sed -n '4p' | awk -v i="$idx" '{print $i}')
    case "$wa" in ''|*[!0-9]*) return ;; esac
    if [ "$wa" -ge 25 ]; then
        add_finding warn "Performance" "CPU spends ${wa}% waiting on disk (iowait)" \
            "High iowait means the disk can't keep up. Look at the disk findings, not the CPU." \
            "iostat -x 1 5 2>/dev/null || vmstat 1" "high"
    fi
}

check_zombies() {
    local z
    z=$(ps -eo stat= 2>/dev/null | awk '/^Z/{n++} END{print n+0}')
    [ -z "$z" ] && return
    if [ "$z" -gt 5 ]; then
        add_finding warn "Performance" "${z} zombie processes" \
            "Dead programs nobody reaped. Usually harmless; occasionally a parent app is misbehaving." \
            "ps -eo pid,ppid,stat,comm | awk '\$3 ~ /^Z/'" "high"
    fi
}

# ---- Disk -----------------------------------------------------------------

check_inodes() {
    local out use mount
    out=$(df -Pi -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | tail -n +2 | sort -k5 -rn | head -1)
    [ -z "$out" ] && return
    use=$(printf '%s' "$out" | awk '{gsub(/%/,"",$5); print $5}')
    mount=$(printf '%s' "$out" | awk '{print $6}')
    case "$use" in ''|*[!0-9]*) return ;; esac
    if [ "$use" -ge 90 ]; then
        add_finding fail "Disk" "Inodes ${use}% used on ${mount}" \
            "A filesystem can be 'full' with zero bytes free — a flood of tiny files eats inodes (caches, sessions, mail)." \
            "df -i ; du --inodes -x ${mount} 2>/dev/null | sort -rn | head" "high"
    elif [ "$use" -ge 80 ]; then
        add_finding warn "Disk" "Inodes ${use}% used on ${mount}" "Worth a look before it bites."
    fi
}

check_tmp() {
    local use
    use=$(df -P /tmp 2>/dev/null | tail -1 | awk '{gsub(/%/,"",$5); print $5}')
    case "$use" in ''|*[!0-9]*) return ;; esac
    if [ "$use" -ge 90 ]; then
        add_finding warn "Disk" "/tmp is ${use}% full" \
            "A clogged /tmp breaks builds, browsers and updates." \
            "du -sh /tmp/* 2>/dev/null | sort -rh | head" "high"
    fi
}

check_disk_health() {
    if ! have smartctl; then
        add_finding info "Disk" "Disk health — skipped" "install smartmontools and re-run Doc as root for S.M.A.R.T. verdicts"
        return
    fi
    if [ "$IS_ROOT" = 0 ]; then
        add_finding info "Disk" "Disk health — skipped" "S.M.A.R.T. needs root; try: sudo ./doc.sh full"
        return
    fi
    local d result
    for d in $(lsblk -d -o NAME,TYPE 2>/dev/null | awk '$2=="disk"{print "/dev/"$1}'); do
        result=$(smartctl -H "$d" 2>/dev/null | grep -iE 'result|health' | head -1)
        if printf '%s' "$result" | grep -qiE 'passed|ok'; then
            add_finding ok "Disk" "S.M.A.R.T. — ${d} reports healthy"
        else
            add_finding fail "Disk" "S.M.A.R.T. — ${d} did NOT pass (${result:-no answer})" \
                "A failing disk. Back up first, then replace. Do not pass go."
        fi
    done
}

check_io_errors() {
    local n=""
    if have journalctl; then
        n=$(journalctl -k -b --no-pager -q 2>/dev/null | grep -icE 'i/o error|blk_update_request|critical (medium|target) error|medium error' || true)
    fi
    [ -z "$n" ] && n=$(dmesg 2>/dev/null | grep -icE 'i/o error|blk_update_request|medium error' || true)
    n=${n:-0}
    if [ "$n" -gt 0 ] 2>/dev/null; then
        add_finding fail "Disk" "The kernel logged ${n} disk I/O errors this boot" \
            "Cable, disk or controller failing. Back up now, then investigate." \
            "journalctl -k -b | grep -i 'i/o error' | tail" "high"
    fi
}

check_trim() {
    local rots=0 f
    for f in /sys/block/*/queue/rotational; do
        [ -r "$f" ] || continue
        [ "$(cat "$f" 2>/dev/null)" = "0" ] && rots=1
    done
    [ "$rots" = 1 ] || return
    if systemctl is-enabled fstrim.timer >/dev/null 2>&1; then
        add_finding ok "Disk" "SSD TRIM — scheduled weekly (fstrim.timer)"
    else
        add_finding info "Disk" "SSD TRIM — not scheduled" \
            "Not urgent; weekly TRIM keeps SSDs happy long-term." \
            "sudo systemctl enable --now fstrim.timer" "low"
    fi
}

# ---- Network --------------------------------------------------------------

check_dns() {
    if ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1 || ping -c 1 -W 2 8.8.8.8 >/dev/null 2>&1; then
        if getent hosts example.com >/dev/null 2>&1; then
            add_finding ok "Network" "DNS — names resolve"
        else
            add_finding fail "Network" "DNS is not resolving names" \
                "The network is up but name lookups fail. Flushing DNS or switching resolvers usually clears it." \
                "resolvectl flush-caches 2>/dev/null ; cat /etc/resolv.conf" "low"
        fi
    else
        add_finding warn "Network" "No route to the internet (1.1.1.1 and 8.8.8.8 unreachable)" \
            "Could be intentional. If not: router first, then DNS, then the cable."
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
            "Climbing counters mean bad cable, flaky driver or duplex mismatch — not a config problem." \
            "ip -s link" "high"
    fi
}

check_firewall() {
    if systemctl is-active --quiet ufw 2>/dev/null; then
        add_finding ok "Security" "Firewall — ufw active"; return
    fi
    if systemctl is-active --quiet firewalld 2>/dev/null; then
        add_finding ok "Security" "Firewall — firewalld active"; return
    fi
    if systemctl is-active --quiet nftables 2>/dev/null; then
        add_finding ok "Security" "Firewall — nftables active"; return
    fi
    if have systemctl; then
        add_finding info "Security" "No firewall appears to be active" \
            "ufw, firewalld and nftables are all idle. Fine behind NAT; worth enabling otherwise." \
            "sudo ufw enable" "low"
    fi
}

# ---- Boot & services ------------------------------------------------------

check_failed_services() {
    have systemctl || return
    local units count u
    # Output lines start with a "●" bullet on most systems; grab the unit name itself.
    units=$(systemctl list-units --type=service --state=failed --no-legend --no-pager 2>/dev/null \
        | awk '{for (i=1;i<=NF;i++) if ($i ~ /\.(service|timer|mount|socket)$/) {print $i; break}}')
    if [ -z "$units" ]; then
        add_finding ok "Boot & services" "Services — no failed units"
        return
    fi
    count=$(printf '%s\n' "$units" | grep -c .)
    if [ "$count" -eq 1 ]; then
        u=$(printf '%s' "$units" | head -1)
        add_finding fail "Boot & services" "systemd unit failed: ${u}" \
            "A service was asked to start and didn't. Restart it if it should be running." \
            "systemctl status ${u}" "low"
    else
        add_finding fail "Boot & services" "${count} systemd units failed: $(printf '%s' "$units" | tr '\n' ' ')" \
            "Several services failed to start. Restart the ones that should be running." \
            "systemctl --failed" "low"
    fi
}

check_system_state() {
    have systemctl || return
    local st
    st=$(systemctl is-system-running 2>/dev/null)
    case "$st" in
        degraded) add_finding warn "Boot & services" "Overall system state: degraded" \
                      "At least one unit failed — the per-unit finding above says which." ;;
        running|"") : ;;
        *)          add_finding info "Boot & services" "systemd state: ${st}" ;;
    esac
}

check_boot_time() {
    local bt short
    bt=$(trun 10 systemd-analyze 2>/dev/null | head -1)
    [ -z "$bt" ] && return
    short=$(printf '%s' "$bt" | awk -F' = ' '{print $NF}')
    [ -z "$short" ] && short="$bt"
    add_finding info "Boot & services" "Last boot took: ${short}" \
        "Curious what's slow? systemd-analyze blame | head"
}

# ---- Logs -----------------------------------------------------------------

check_log_errors() {
    local jerr="" n="" summary
    if have journalctl; then
        n=$(journalctl -p 3 -b --no-pager -q 2>/dev/null | grep -c . || true)
        jerr=$(journalctl -p 3 -b --no-pager -q -n 400 2>/dev/null)
        # Unprivileged users may see only their own journal — fall back to dmesg.
        if [ -z "$n" ] || [ "$n" = "0" ]; then
            jerr=$(dmesg --level=err 2>/dev/null | sed 's/^\[[^]]*\] //')
            [ -n "$jerr" ] && n=$(printf '%s\n' "$jerr" | grep -c .)
        fi
    else
        jerr=$(dmesg --level=err 2>/dev/null | sed 's/^\[[^]]*\] //')
        [ -n "$jerr" ] && n=$(printf '%s\n' "$jerr" | grep -c .)
    fi
    if [ -z "$jerr" ]; then
        add_finding info "Logs" "Log access limited" "Re-run with sudo for the full error picture: sudo ./doc.sh full"
        return
    fi
    if [ "${n:-0}" -eq 0 ]; then
        add_finding ok "Logs" "No errors logged this boot"
        return
    fi
    summary=$(printf '%s\n' "$jerr" \
        | sed -E 's/^[A-Z][a-z]{2} [0-9 ]{1,2} [0-9:]{8} [^ ]+ //; s/^[^:]+: //' \
        | cut -c1-100 | sort | uniq -c | sort -rn | head -3 \
        | awk '{c=$1; $1=""; s=s sep c"x" $0; sep=" · "} END{print substr(s,1,220)}')
    add_finding warn "Logs" "${n} error-level entries this boot" \
        "Loudest: ${summary}" \
        "journalctl -p 3 -b --no-pager | tail -40" "low"
}

# ---- Updates --------------------------------------------------------------

check_updates() {
    local n=""
    if have apt-get; then
        n=$(apt list --upgradable 2>/dev/null | tail -n +2 | grep -c . || true)
        [ "${n:-0}" -eq 0 ] && n=$(apt-get -s dist-upgrade 2>/dev/null | awk '/^Inst/{c++} END{print c+0}')
        if [ "${n:-0}" -gt 0 ] 2>/dev/null; then
            add_finding info "Updates" "${n} package updates pending" \
                "Not urgent by itself, but updates fix bugs you may be hitting. Cheap insurance." \
                "sudo apt update && sudo apt upgrade" "low"
        else
            add_finding ok "Updates" "Packages — nothing pending"
        fi
    elif have dnf; then
        local out rc
        out=$(trun 60 dnf -q check-update); rc=$?
        if [ "$rc" = "100" ]; then
            n=$(printf '%s\n' "$out" | grep -cE '^[[:alnum:]]' || true)
            add_finding info "Updates" "${n} package updates pending" \
                "Run when convenient." "sudo dnf upgrade" "low"
        elif [ "$rc" = "0" ]; then
            add_finding ok "Updates" "Packages — nothing pending"
        else
            add_finding info "Updates" "Updates — couldn't check (dnf exit ${rc})"
        fi
    elif have pacman; then
        n=$(checkupdates 2>/dev/null | grep -c . || true)
        [ "${n:-0}" -eq 0 ] && n=$(pacman -Qu 2>/dev/null | grep -c . || true)
        if [ "${n:-0}" -gt 0 ] 2>/dev/null; then
            add_finding info "Updates" "${n} package updates pending" \
                "Run when convenient." "sudo pacman -Syu" "low"
        else
            add_finding ok "Updates" "Packages — nothing pending"
        fi
    else
        add_finding info "Updates" "Updates — skipped" "No known package manager found"
    fi
}

# ---- Security (light) -----------------------------------------------------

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
            "The internet is knocking — normal for public boxes, but make sure keys-only auth is on." \
            "journalctl -u ssh -S -1d | grep -i 'failed password' | tail" "high"
    elif [ "$n" -gt 0 ]; then
        add_finding info "Security" "${n} failed SSH attempts in the last day" "Background noise unless it spikes."
    fi
}

# --------------------------------------------------------------------------
#  Check bundles per symptom
# --------------------------------------------------------------------------
tier0_checks() {   # the "are you sure it's plugged in?" pass
    check_disk_space
    check_network_core
    check_clock
    check_pending_reboot
    check_oom
}
slow_checks()    { check_load; check_memory; check_iowait; check_zombies; }
network_checks() { check_dns; check_iface_errors; check_firewall; }
disk_checks()    { check_inodes; check_tmp; check_disk_health; check_io_errors; check_trim; }
boot_checks()    { check_failed_services; check_system_state; check_boot_time; check_updates; }
log_checks()     { check_log_errors; }
security_checks(){ check_ssh_bruteforce; }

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

# --------------------------------------------------------------------------
#  Recent changes — the "it worked yesterday" radar (runs on every diagnosis)
# --------------------------------------------------------------------------
recent_changes() {
    local -a lines=()
    local rb up pkgs etc
    if have last; then
        rb=$(last -F reboot 2>/dev/null | head -1 | cut -c1-60)
        [ -n "$rb" ] && lines+=("Last reboot: ${rb}")
    fi
    if [ -r /proc/uptime ]; then
        up=$(awk '{d=int($1/86400); h=int(($1%86400)/3600); printf "%dd %dh", d, h}' /proc/uptime)
        lines+=("Uptime: ${up}")
    fi
    if have dpkg-query; then
        pkgs=$(zgrep -hE ' install ' /var/log/dpkg.log* 2>/dev/null \
            | awk -v d="$(date -d '7 days ago' '+%Y-%m-%d')" '$1 >= d {print $4}' \
            | sort -u | head -12 | tr '\n' ' ')
    elif have pacman; then
        pkgs=$(grep -E '\[ALPM\] installed' /var/log/pacman.log 2>/dev/null \
            | tail -12 | sed -E 's/.*installed ([^ ]+).*/\1/' | tr '\n' ' ')
    elif have rpm; then
        pkgs=$(rpm -qa --qf '%{INSTALLTIME} %{NAME}\n' 2>/dev/null \
            | awk -v t=$(( $(date +%s) - 604800 )) '$1 >= t {print $2}' \
            | sort | head -12 | tr '\n' ' ')
    fi
    [ -n "$pkgs" ] && lines+=("New packages (7d): ${pkgs}")
    etc=$(find /etc -xdev -type f -mtime -7 2>/dev/null | head -8 | tr '\n' ' ')
    [ -n "$etc" ] && lines+=("Recently modified under /etc: $(printf '%s' "$etc" | sed 's|/etc/||g')")

    if [ ${#lines[@]} -gt 0 ]; then
        bold "What changed lately (the 'it worked yesterday' file):"
        local l
        for l in "${lines[@]}"; do
            printf '  • %s\n' "$l"
            printf '%s\n' "$l" >> "$CHANGES_BUF"
        done
        say ""
    fi
}

# --------------------------------------------------------------------------
#  The medicine cabinet — safe fixes only, always with a prompt
# --------------------------------------------------------------------------
offer_fixes() {
    local safe risky n=0
    safe=$(awk 'BEGIN{FS=sprintf("%c",31)} ($1=="warn"||$1=="fail") && $5!="" && $6=="low"' "$FINDINGS")
    if [ -n "$safe" ]; then
        hr
        bold "Doc's medicine cabinet (safe fixes — Doc asks before each one):"
        local sev cat title detail fix risk ans
        while IFS=$'\037' read -r sev cat title detail fix risk; do
            [ -z "$fix" ] && continue
            n=$((n+1))
            printf ' %s\n   %sfix:%s %s\n' "$title" "$C_BOLD" "$C_OFF" "$fix"
            if [ "$ASSUME_YES" = 1 ]; then
                ans=y
            elif [ "$IS_TTY" = 1 ]; then
                printf '   Run it? [y/N] '
                read -r ans || ans=""
            else
                ans=n
            fi
            case "$ans" in
                y|Y|yes)
                    say "   ↳ running…"
                    bash -c "$fix" 2>&1 | sed 's/^/     /' | head -6
                    ;;
                *) say "   ↳ skipped" ;;
            esac
        done <<EOF
$safe
EOF
    fi
    risky=$(awk 'BEGIN{FS=sprintf("%c",31)} ($1=="warn"||$1=="fail") && $5!="" && $6!="low"' "$FINDINGS" | sort -t$'\037' -u -k3,3 | head -5)
    if [ -n "$risky" ]; then
        [ "$n" -gt 0 ] && say ""
        bold "Bigger guns (Doc won't run these — read first, run yourself as root):"
        while IFS=$'\037' read -r sev cat title detail fix risk; do
            printf '  • %s\n    %s\n' "$title" "$fix"
        done <<EOF
$risky
EOF
    fi
}

# --------------------------------------------------------------------------
#  Snapshot & diff — "what changed?"
# --------------------------------------------------------------------------
snap_collect() {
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
            | awk '{for (i=1;i<=NF;i++) if ($i ~ /\.service$/) {print "service::"$i; break}}'
        systemctl list-unit-files --state=enabled --no-legend --no-pager 2>/dev/null | awk '{print "enabled::"$1}'
    fi
    df -PTl -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | tail -n +2 \
        | awk '{print "disk::" $7 " " $2 " " $3 "/" $4}'
    ip -o -4 addr show 2>/dev/null | awk '{split($4,a,"/"); print "net::" $2 " " a[1]}'
    if have ss; then
        ss -tuln 2>/dev/null | tail -n +2 | awk '{print "port::" $1 " " $5}'
    fi
    awk -F: '$3>=1000 && $3<65534 {print "user::" $1}' /etc/passwd 2>/dev/null
}

do_snapshot() {
    local name="${NAME:-$(date '+%Y%m%d-%H%M')}"
    local file="$DOC_HOME/snapshot-$name.txt"
    snap_collect | sort -u > "$file"
    say ""
    bold "Snapshot saved: $file"
    say  "When things go sideways later, run:"
    say  "  ${C_BOLD}./doc.sh diff ${name}${C_OFF}"
    say  "…and Doc will tell you exactly what changed."
}

group_changes() {  # stdin: diff lines starting with > or < ; $1 = "+" or "-"
    awk -F'::' -v s="$1" '
        NF > 1 {
            sub(/^[<>] /, "");
            v = substr($0, length($1) + 3);
            k = $1;
            if      (k=="meta")    key="system info";
            else if (k=="package") key="packages";
            else if (k=="service") key="running services";
            else if (k=="enabled") key="enabled units";
            else if (k=="disk")    key="disks";
            else if (k=="net")     key="network";
            else if (k=="port")    key="listening ports";
            else if (k=="user")    key="user accounts";
            else key=k;
            out[key] = out[key] (out[key] ? ", " : "") v;
        }
        END { for (k in out) printf "  %s %-18s %s\n", s, k, out[k] }'
}

do_diff() {
    local old new dline added removed when
    if [ -n "$NAME" ]; then
        old="$DOC_HOME/snapshot-$NAME.txt"
    else
        old=$(ls -1t "$DOC_HOME"/snapshot-*.txt 2>/dev/null | head -1)
    fi
    if [ -z "$old" ] || [ ! -f "$old" ]; then
        say "No snapshot found in $DOC_HOME — take one first: ./doc.sh snapshot"
        exit 64
    fi
    new=$(mktemp); dline=$(mktemp)
    snap_collect | sort -u > "$new"
    diff "$old" "$new" > "$dline" 2>/dev/null
    added=$(grep '^> ' "$dline" | grep -v 'meta::snapshot_date')
    removed=$(grep '^< ' "$dline" | grep -v 'meta::snapshot_date')
    say ""
    bold "Comparing against: ${old##*/} ($(grep -m1 'snapshot_date=' "$old" | cut -d= -f2-))"
    if [ -z "$added" ] && [ -z "$removed" ]; then
        say "Nothing changed since that snapshot. Whatever's wrong, it isn't new — look elsewhere."
    else
        bold "What changed:"
        [ -n "$added" ]   && printf '%s\n' "$added"   | group_changes "+"
        [ -n "$removed" ] && printf '%s\n' "$removed" | group_changes "-"
    fi
    rm -f "$new" "$dline"
}

# --------------------------------------------------------------------------
#  History
# --------------------------------------------------------------------------
last_history_entry() { [ -f "$DOC_HOME/history.log" ] && tail -n 1 "$DOC_HOME/history.log" 2>/dev/null; }

log_history() {
    echo "$(date +%s)|$(date '+%F %T')|$MODE|$SCORE|$WARN_COUNT|$FAIL_COUNT" >> "$DOC_HOME/history.log" 2>/dev/null
}

do_history() {
    [ -f "$DOC_HOME/history.log" ] || { say "No checkup history yet — run a checkup first."; return; }
    bold "Past checkups:"
    tail -n 15 "$DOC_HOME/history.log" | while IFS='|' read -r _ ts mode score w f; do
        printf '  %-20s %-8s %3s/100  (%s warn, %s fail)\n' "$ts" "$mode" "$score" "$w" "$f"
    done
}

# --------------------------------------------------------------------------
#  Verdict, recommendations, redaction & report
# --------------------------------------------------------------------------
verdict_for() {
    local s=$1
    if   [ "$s" -ge 90 ]; then echo "healthy as a horse — keep doing whatever you're doing"
    elif [ "$s" -ge 75 ]; then echo "pretty good — a few things worth a look"
    elif [ "$s" -ge 50 ]; then echo "your machine is complaining — worth some real attention"
    else                       echo "ouch — let's get this one sorted out together"
    fi
}

top_recommendations() {  # worst severity first, actionable preferred
    awk 'BEGIN{FS=sprintf("%c",31)}
        $1 == "ok" { next }
        { if ($1=="fail") r=3; else if ($1=="warn") r=2; else r=1;
          hasfix = ($5 != "") ? 1 : 0;
          printf "%d\t%d\t%06d\t%s\n", r, hasfix, NR, $0 }' "$FINDINGS" \
        | sort -t$'\t' -k1,1nr -k2,2nr -k3,3n \
        | head -n 3 | cut -f4-
}

redact() {  # stdin → stdout; masks hostnames, IPs, MACs, usernames, home paths
    local -a args=(-E)
    if [ -n "${USER:-}" ] && [ "${#USER}" -ge 3 ] && [ "$USER" != "root" ]; then
        args+=(-e "s/\b${USER}\b/you/g")
    fi
    args+=(-e "s|/home/[^/ ]+|/home/you|g")
    args+=(-e "s/\b127\.0\.0\.1\b/__LOCALHOST__/g")
    args+=(-e "s/\b([0-9]{1,3}\.){3}[0-9]{1,3}\b/x.x.x.x/g")
    args+=(-e "s/\b([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\b/xx:xx:xx:xx:xx:xx/g")
    args+=(-e "s/__LOCALHOST__/127.0.0.1/g")
    local hn hn_s esc
    hn=$(hostname 2>/dev/null); hn_s=$(hostname -s 2>/dev/null)
    if [ -n "$hn" ]; then
        esc=$(printf '%s' "$hn" | sed 's/[^a-zA-Z0-9.-]/./g')
        args+=(-e "s/\b${esc}\b/your-machine/g")
    fi
    if [ -n "$hn_s" ] && [ "$hn_s" != "$hn" ]; then
        esc=$(printf '%s' "$hn_s" | sed 's/[^a-zA-Z0-9.-]/./g')
        args+=(-e "s/\b${esc}\b/your-machine/g")
    fi
    sed "${args[@]}"
}

write_report() {
    local path="$1"
    {
        echo "# Doc's checkup report"
        echo ""
        echo "_Generated $(date '+%F %T') · mode: ${MODE} · Doc v${VERSION}_"
        echo ""
        echo "**Health score: ${SCORE}/100** — $(verdict_for "$SCORE")"
        echo ""
        echo "Found **${FAIL_COUNT}** failure(s) and **${WARN_COUNT}** warning(s)."
        echo ""
        echo "## Top things to try"
        echo ""
        local i=0 line sev cat title detail fix risk
        while IFS= read -r line; do
            i=$((i+1))
            IFS=$'\037' read -r sev cat title detail fix risk <<< "$line"
            echo "${i}. **${title}**"
            [ -n "$detail" ] && echo "   - ${detail}"
            [ -n "$fix" ] && echo "   - Try: \`${fix}\` (risk: ${risk})"
            echo ""
        done < <(top_recommendations)
        echo "## All findings"
        echo ""
        awk 'BEGIN{FS=sprintf("%c",31)}{
            s = ($1=="fail" ? "❌" : ($1=="warn" ? "⚠️" : ($1=="ok" ? "✅" : "ℹ️")))
            printf "- %s **%s**%s\n", s, $3, ($4 != "" ? " — " $4 : "")
        }' "$FINDINGS"
        echo ""
        if [ -s "$CHANGES_BUF" ]; then
            echo "## What changed lately"
            echo ""
            cat "$CHANGES_BUF"
            echo ""
        fi
        echo "---"
        echo "_Scoring: each ❌ costs 15 points, each ⚠️ costs 5. 100 is a clean bill of health._"
        echo "_Redacted: hostnames, IPs, MAC addresses and usernames are masked — safe to share._"
    } > "$REPORT_FULL"
    redact < "$REPORT_FULL" > "$path" 2>/dev/null || cp "$REPORT_FULL" "$path"
    say ""
    bold "Report written: ${path}"
    say  "(redacted — hostnames, IPs, MACs and usernames masked; safe to share)"
}

# --------------------------------------------------------------------------
#  Menus & flow
# --------------------------------------------------------------------------
usage() {
    cat <<'EOF'
Doc — the house call for your computer.

Usage:
  ./doc.sh                    interactive menu
  ./doc.sh slow               "it's slow" workup
  ./doc.sh network            network trouble
  ./doc.sh disk               storage worries
  ./doc.sh boot               boot / services acting up
  ./doc.sh mystery            "no idea what's wrong" — everything
  ./doc.sh full               full checkup
  ./doc.sh snapshot [name]    save a known-good baseline
  ./doc.sh diff [name]        what changed since the baseline?
  ./doc.sh history            past checkups

Flags:
  --fix            offer to run the SAFE fixes (asks each time)
  --report [PATH]  write a redacted markdown report you can share
  --yes            assume yes on prompts
  --ascii          no emoji, no color
  --no-color       no color, keep emoji

Doc is read-only by default and never automates anything destructive.
Exit codes: 0 healthy · 1 warnings · 2 failures.
EOF
}

interactive_menu() {
    hr
    bold "Hi, I'm Doc. What's bothering the machine today?"
    say  "  1) It's slow"
    say  "  2) Network trouble"
    say  "  3) Disk / storage worries"
    say  "  4) Boot, startup, or services acting up"
    say  "  5) Something's broken — I have no idea what"
    say  "  6) Full checkup (every test I know)"
    say  "  7) Save a snapshot  (baseline for later 'what changed?')"
    say  "  8) Compare against a snapshot"
    say  "  9) Past checkups"
    say  "  0) Never mind"
    printf "Pick a number: "
    local choice
    read -r choice || exit 0
    case "$choice" in
        1) MODE=slow ;;  2) MODE=network ;; 3) MODE=disk ;; 4) MODE=boot ;;
        5) MODE=mystery ;; 6) MODE=full ;;
        7) printf "Name this snapshot (blank = date/time): "; read -r NAME || NAME=""
           do_snapshot; exit 0 ;;
        8) do_diff; exit 0 ;;
        9) do_history; exit 0 ;;
        *) say "Another time, then."; exit 0 ;;
    esac
}

main_run() {
    say ""
    bold "🩺 Doc v${VERSION} — on the case (mode: ${MODE})."
    dim "Everything here is read-only; nothing changes without your say-so."
    say ""
    recent_changes
    run_checks_for "$MODE"
    SCORE=$((100 - WARN_COUNT * 5 - FAIL_COUNT * 15))
    [ "$SCORE" -lt 0 ] && SCORE=0
    [ "$FIX_ENABLED" = 1 ] && offer_fixes
}

wrap_up() {
    hr
    local prev prev_score prev_ts
    prev=$(last_history_entry)
    bold "Doc's verdict: ${SCORE}/100 — $(verdict_for "$SCORE")"
    if [ -n "$prev" ]; then
        prev_score=$(printf '%s' "$prev" | cut -d'|' -f4)
        prev_ts=$(printf '%s' "$prev" | cut -d'|' -f2)
        if [ -n "$prev_score" ] && [ "$prev_score" != "$SCORE" ] 2>/dev/null; then
            if [ "$SCORE" -gt "$prev_score" ] 2>/dev/null; then
                say "Last checkup (${prev_ts}) scored ${prev_score} — you're up to ${SCORE}. That's progress."
            else
                say "Last checkup (${prev_ts}) scored ${prev_score} — now ${SCORE}. Went the other way; the findings above say where."
            fi
        fi
    fi
    log_history
    if [ "$WANT_REPORT" = 1 ]; then
        [ -z "$REPORT_PATH" ] && REPORT_PATH="doc-report-$(date '+%Y%m%d-%H%M%S').md"
        write_report "$REPORT_PATH"
    elif [ "$IS_TTY" = 1 ] && [ "$ASSUME_YES" = 0 ]; then
        local ans
        printf "Save a redacted, shareable report? [y/N] "
        read -r ans || ans=""
        case "$ans" in
            y|Y|yes) REPORT_PATH="doc-report-$(date '+%Y%m%d-%H%M%S').md"; write_report "$REPORT_PATH" ;;
        esac
    fi
    if [ "$FAIL_COUNT" -gt 0 ]; then exit 2; fi
    if [ "$WARN_COUNT" -gt 0 ]; then exit 1; fi
    exit 0
}

# --------------------------------------------------------------------------
#  Entry
# --------------------------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        full|--full)   MODE=full ;;
        slow|--slow)   MODE=slow ;;
        network|net)   MODE=network ;;
        disk)          MODE=disk ;;
        boot)          MODE=boot ;;
        mystery)       MODE=mystery ;;
        snapshot)      MODE=snapshot
                       if [ -n "${2:-}" ] && [ "${2:0:1}" != "-" ]; then NAME="$2"; shift; fi ;;
        diff)          MODE=diff
                       if [ -n "${2:-}" ] && [ "${2:0:1}" != "-" ]; then NAME="$2"; shift; fi ;;
        history)       MODE=history ;;
        --fix)         FIX_ENABLED=1 ;;
        --report)      WANT_REPORT=1
                       if [ -n "${2:-}" ] && [ "${2:0:1}" != "-" ]; then REPORT_PATH="$2"; shift; fi ;;
        --yes|-y)      ASSUME_YES=1 ;;
        --ascii)       ASCII=1 ;;
        --no-color)    NO_COLOR=1 ;;
        -h|--help)     setup_style; usage; exit 0 ;;
        *)             setup_style; say "Doc doesn't know '$1'. Try --help."; exit 64 ;;
    esac
    shift
done

setup_style

case "$MODE" in
    snapshot) do_snapshot; exit 0 ;;
    diff)     do_diff; exit 0 ;;
    history)  do_history; exit 0 ;;
    menu)     if [ "$IS_TTY" = 1 ]; then interactive_menu; else MODE=full; fi ;;
esac

main_run
wrap_up

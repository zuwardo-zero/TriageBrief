# TriageBrief

Offline, read only computer triage for Linux and Windows.

Run one command, pick a symptom, and get plain language findings, a health score, and a short list of next steps. The last step is a redacted Markdown report you can paste into a helpdesk ticket, a forum post, or an AI assistant without leaking the usual identifiers.

Two scripts, no dependencies, nothing sent anywhere.

| | Linux | Windows |
|---|---|---|
| Script | `triage.sh` | `triage.ps1` |
| Runs on | bash with core utilities | Windows PowerShell 5.1 or PowerShell 7 |
| Start | `./triage.sh` | `powershell -ExecutionPolicy Bypass -File .\triage.ps1` |

## Why this exists

A broken machine is the worst time to download a tool, open a browser, or install a package. TriageBrief is designed for that moment:

- **Offline and read only.** No network calls, no telemetry, no install. It only reads system state unless you explicitly pass `--fix` and approve an action.
- **Symptom first.** Say what is wrong and it runs the relevant checks. The first pass covers the basics people forget: disk space, gateway reachability, clock sync, pending reboot, and memory pressure.
- **Plain language results.** Every check reports OK, WARN, FAIL, or INFO with one sentence that explains it. A health score and the top three things to try follow.
- **Baseline diff.** Take a snapshot while the machine works. Later, `diff` shows what changed: packages, services, disks, addresses, ports, and users.
- **Shareable report.** `--report` writes a Markdown brief with the local username, hostname, IPv4 and IPv6 addresses, MAC addresses, and home paths masked. It is built to hand to a helpdesk, a forum, or an AI chat.
- **Scriptable.** Exit codes separate healthy, warning, and failure states, so the same script works in a cron job or a monitoring check.
- **Safe by construction.** Suggested commands are printed for you to run. The optional `--fix` mode only runs a small built in allowlist of safe actions, one prompt at a time, and never runs root commands for you.

## Quick start

Linux:

```console
$ chmod +x triage.sh
$ ./triage.sh                # interactive menu
$ ./triage.sh slow           # "it is slow" workup
$ ./triage.sh full --report triage.md
```

Windows:

```powershell
PS> .\triage.ps1                       # interactive menu
PS> .\triage.ps1 network               # network trouble
PS> .\triage.ps1 full -Report -ReportPath .\triage.md
```

For the fullest picture run as root on Linux or from an elevated prompt on Windows. That unlocks S.M.A.R.T. data, full journal access, and the Security event log. When a check cannot run it says so and continues.

## Commands

| Command | What it does |
|---|---|
| *(no arguments)* | Interactive menu, or a full checkup when input is not a terminal |
| `slow` | Load, memory, disk wait, zombies |
| `network` | DNS, gateway, interface errors, firewall |
| `disk` | Space, inodes, S.M.A.R.T., I/O errors, TRIM |
| `boot` | Failed units, boot time, pending updates |
| `mystery` | Everything, for "no idea what is wrong" |
| `full` | Every check |
| `snapshot [name]` | Save a known good baseline in `~/.triage` |
| `diff [name]` | Show what changed since a baseline (latest by default) |
| `history` | Past checkups and scores |

## Flags

Linux and PowerShell 7:

| Flag | What it does |
|---|---|
| `--fix` | Offer the safe allowlisted actions and ask before each one |
| `--report [PATH]` | Write a redacted Markdown report (default file name when PATH is omitted) |
| `--ascii` | Plain text symbols, no emoji, no color |
| `--no-color` | Keep symbols, drop color |
| `--version` | Print the version and exit |
| `--help` | Print usage and exit |

Windows PowerShell style:

| Flag | What it does |
|---|---|
| `-Fix` | Same as `--fix` |
| `-Report` | Write a redacted report |
| `-ReportPath PATH` | Choose the report path together with `-Report` |
| `-Ascii` | Same as `--ascii` |
| `-NoColor` | Same as `--no-color` |

## Exit codes

| Code | Meaning |
|---|---|
| `0` | Healthy |
| `1` | Warnings only |
| `2` | At least one failure |
| `3` | Report or snapshot could not be written |
| `64` | Usage error or missing snapshot |

## Scoring

Start at 100. Each FAIL costs 15 points and each WARN costs 5 points. The score never drops below 0.

| Score | Verdict |
|---|---|
| 90 to 100 | healthy |
| 75 to 89 | mostly healthy, a few things worth a look |
| 50 to 74 | needs attention |
| Below 50 | needs significant attention |

## The baseline diff workflow

```console
$ ./triage.sh snapshot good-day
$ ./triage.sh diff good-day
```

Snapshots store packages and versions, running and enabled services, mounted filesystems, IPv4 addresses, listening ports, and user accounts. They do not store free disk bytes, so normal disk activity does not create noise in the diff.

## What TriageBrief checks

**Basics:** disk space, default route and gateway latency, clock sync, pending reboot, OOM kills
**Performance:** CPU load, memory and swap, disk wait, zombie processes, startup programs on Windows
**Disk:** inodes, `/tmp`, S.M.A.R.T. or physical disk health, kernel or event log I/O errors, TRIM timer
**Network:** DNS resolution, interface error counters, firewall state
**Boot and services:** failed systemd units or auto start services, boot time, pending updates
**Logs:** error level journal entries this boot, or event log errors from the last three days
**Security:** light checks only: failed SSH logins, Defender status, failed logons, firewall

## Report and privacy

The report is plain Markdown. It includes a system summary, health score, top three steps, every finding grouped by category, and recent changes.

Redaction masks the local username, hostname, IPv4 and IPv6 addresses, MAC addresses, and home directory paths. It also restores `127.0.0.1` after masking so loopback reads naturally.

Redaction is not a guarantee. Log summaries and process names can contain project, company, or site names. Review the report before posting it publicly.

Every file TriageBrief writes stays on your machine:

- `~/.triage/snapshot-*.txt` and `~/.triage/history.log`
- Report files you ask for with `--report`

The directory is created with permissions `700` on Linux.

## Safe actions

Without `--fix`, TriageBrief only reads and prints. Suggested commands are shown with each finding but are never run.

With `--fix`, only findings with a small built in action id are offered for execution. Today that is a DNS cache flush when name resolution fails. Each action asks first. Everything else stays in the suggested commands list for you to read and run yourself.

There is no automatic yes flag and no way to make the script run suggested commands unattended.

## Tests

```console
$ bash tests/test.sh
$ pwsh -NoProfile -File tests/test.ps1
```

The Linux suite covers CLI behavior, parsers, redaction, snapshots and diffs, every mode, report generation and write failures, and the interactive menu. The PowerShell suite covers syntax, pure helpers, redaction, and Windows PowerShell 5.1 syntax guards. CI runs both on every push.

## Requirements and limits

- `triage.sh` targets Linux with bash 4 or newer. It works best with systemd and recognizes `apt`, `dnf`, and `pacman`. On other systems it skips checks rather than failing.
- `triage.ps1` targets Windows PowerShell 5.1 and PowerShell 7 or newer. Some checks need Windows 8 or newer cmdlets and are skipped when missing.
- No JSON output, no remote collection, no remediation engine. It collects evidence and explains it.
- Report redaction covers common identifiers, not arbitrary sensitive text.

## License

MIT. See [LICENSE](LICENSE).

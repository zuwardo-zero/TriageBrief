# 🩺 Doc — the house call for your computer

A friendly troubleshooter for Linux and Windows. Run it, tell it what's wrong,
get plain-English answers, a health score, and a short list of things to try —
in order.

Two twin scripts, zero dependencies, fully offline:

| | Linux | Windows |
|---|---|---|
| Script | `doc.sh` (bash) | `doc.ps1` (PowerShell 5.1 + 7) |
| Run | `./doc.sh` | `powershell -ExecutionPolicy Bypass -File .\doc.ps1` |
| Deps | core OS tools only | none |

> **The safety contract:** Doc is read-only by default. It never changes
> anything without asking, and never automates anything destructive. The only
> commands it will run for you are the safe ones, one prompt at a time.
> Everything riskier is printed for you to run yourself.

---

## The idea

Most "troubleshooting scripts" are a dump of 100 commands and a wall of raw
output. Doc is a **triage assistant** instead:

- **Symptom-first.** Tell it what's wrong — slow, network, disk, boot, or
  *"no idea"* — and it runs only the relevant workup. `full` sweeps everything.
- **The dumb stuff first.** Every run starts with the "are you sure it's
  plugged in?" pass: disk full, no route to the gateway, clock drift, pending
  reboot, memory exhaustion. That's 80% of tickets.
- **Plain-English verdicts.** Every check answers with ✅ / ⚠️ / ❌ and one
  sentence of interpretation — then a **health score out of 100** and the
  **top 3 things to try**, ranked by severity, each with a copy-paste command.
- **"What changed?" mode.** 90% of troubleshooting is *"it worked yesterday."*
  `snapshot` saves a known-good baseline; `diff` tells you exactly what changed
  since (packages, services, disks, network, ports, users).
- **A shareable report.** `--report` writes a markdown file with hostnames,
  IPs, MAC addresses and usernames **redacted** — safe to paste into a forum,
  helpdesk ticket, or an AI chat.
- **It remembers.** Every run is logged; the next run tells you whether you're
  better or worse than last time. Fix something, re-run, watch the score climb.

## Quick start

**Linux:**

```console
$ chmod +x doc.sh
$ ./doc.sh                # interactive menu
$ ./doc.sh slow           # "it's slow" workup
$ ./doc.sh full --report  # everything + shareable report
```

**Windows (PowerShell):**

```powershell
PS> .\doc.ps1                 # interactive menu
PS> .\doc.ps1 network         # network trouble
PS> .\doc.ps1 full -Report    # everything + shareable report
```

Tip: run from an elevated prompt (sudo / admin) for the full picture —
S.M.A.R.T., full journals, Security event log, Defender status. Doc degrades
gracefully and tells you what it couldn't see.

## Commands

| Command | What it does |
|---|---|
| *(no args)* | Interactive menu — "what's bothering the machine today?" |
| `slow` | It's slow — load, memory, iowait, zombies |
| `network` | DNS, latency, interface errors, firewall |
| `disk` | Space, inodes, S.M.A.R.T., I/O errors, TRIM |
| `boot` | Failed units, boot time, pending updates |
| `mystery` | "No idea what's wrong" — everything, plus logs |
| `full` | Full checkup |
| `snapshot [name]` | Save a known-good baseline |
| `diff [name]` | What changed since the baseline? |
| `history` | Past checkups and scores |

## Flags

| Flag | What it does |
|---|---|
| `--fix` / `-Fix` | Offer to run the **safe** fixes — Doc asks before each one |
| `--report [PATH]` / `-Report` | Write a redacted markdown report |
| `--yes` / `-Yes` | Assume yes on prompts (for scripting) |
| `--ascii` / `-Ascii` | No emoji, no color (logging, dumb terminals) |
| `--no-color` | Keep emoji, drop color |

**Exit codes:** `0` healthy · `1` warnings only · `2` at least one failure —
so you can use Doc in scripts and monitoring.

## Scoring

Start at 100. Each ❌ costs 15 points, each ⚠️ costs 5. The verdict bands:
90+ healthy as a horse · 75+ pretty good · 50+ worth some real attention ·
below that, let's sort it out together.

## The "what changed?" workflow

```console
$ ./doc.sh snapshot good-day        # while everything works
...
$ ./doc.sh snapshot good-day        # (later) same
$ ./doc.sh diff good-day
What changed:
  + packages           vlc 3.0.21
  - running services   bluetooth.service
```

Packages, running and enabled services, disks, network addresses, listening
ports, user accounts — if something changed, Doc names it.

## Privacy

Reports are redacted by default: hostnames, IP addresses, MAC addresses,
usernames and home paths are masked. The on-screen output is not redacted —
it's your own screen.

## What Doc checks

- **Dumb stuff first** — disk space, default route & gateway latency, clock
  sync, pending reboot, OOM / memory-exhaustion events
- **Performance** — CPU load, memory & swap/pagefile, top consumers, iowait
  (Linux), zombies (Linux), startup programs (Windows)
- **Disk** — inodes (Linux), S.M.A.R.T., kernel/driver I/O errors, TRIM timer
  (Linux), physical disk health (Windows)
- **Network** — DNS resolution, interface error counters, firewall status
- **Boot & services** — failed systemd units / dead auto-start services, boot
  duration, pending updates
- **Logs** — error bursts this boot (journald) or last 3 days (Event Log),
  loudest offenders deduplicated
- **Security (light)** — failed SSH attempts (Linux), Defender status & failed
  logons (Windows), firewall state

## Notes & limitations

- `doc.sh` targets Linux with systemd; on sysvinit/Alpine boxes it skips the
  service checks rather than failing. `apt`, `dnf` and `pacman` are supported.
- `doc.ps1` targets Windows PowerShell 5.1 (built into Windows 10/11) and
  PowerShell 7. On legacy consoles that can't render emoji, use `-Ascii`.
- Doc diagnoses; it doesn't spy. Nothing leaves the machine, and nothing is
  changed without an explicit prompt.

## Ideas for later (v1.1+)

- `watch` mode — re-run a lightweight tier every N minutes and log trends
- Config file for thresholds (disk %, swap %, logon-flood size)
- Plugin-style custom checks per machine
- A `doctor` mode: runs the fix suggestions' *dry-run* variants

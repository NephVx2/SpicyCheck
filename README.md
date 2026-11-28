# SpicyCheck

🇫🇷 [Version française](README_FRENCH.md)

An all-in-one Windows 11 maintenance script, one command: a full health diagnostic (CPU, RAM, disks, GPU, network, battery, uptime, event logs), temp-file cleanup, system repair via DISM/SFC/BCD, disk optimization (TRIM / defrag, only after the disk type has been positively identified), an HTML dashboard report **and a JSON report written on every run** — all tracked live in the console with ASCII-box framing and progress bars, fastfetch-style.

> Every health verdict (`GOOD`/`MEDIUM`/`CRITICAL`) rests on an explicit threshold documented below, and a step is only shown as `OK` with positive proof: DISM/SFC verdicts rely on the exit code **and** on positive message patterns (never on the absence of an error word), and an undetermined or failed result is shown as `UNKNOWN`/`ERROR`, never as `OK`. On the disk side the guiding rule is asymmetric risk: re-trimming a disk by mistake costs little, defragmenting an SSD or a removable drive is the worst case — so **a disk is never defragmented without positive evidence that it is rotational**, and when in doubt the volume is skipped with an explicit reason.

---

## Table of contents

- [Overview](#overview)
- [Screenshots](#screenshots)
- [How the health diagnostic works](#how-the-health-diagnostic-works)
- [The phases](#the-phases)
- [Technical notes: DISM/SFC detection and output decoding](#technical-notes-dismsfc-detection-and-output-decoding)
- [Disk detection and optimization](#disk-detection-and-optimization)
- [Requirements](#requirements)
- [First run](#first-run-step-by-step)
- [Command-line parameters](#command-line-parameters)
- [Generated reports](#generated-reports)
- [Multi-machine deployment](#multi-machine-deployment)
- [Troubleshooting](#troubleshooting)
- [Validation status](#validation-status)

---

## Overview

`SpicyCheck.ps1` runs a complete Windows 11 maintenance cycle in a single pass: system info display (fastfetch-style), a health diagnostic (~19 independent checks on a typical machine), temp-file/cache cleanup, system repair (DISM CheckHealth → ScanHealth when needed → conditional RestoreHealth with verification → SFC scannow → boot configuration check), disk optimization (TRIM for SSDs, defrag for positively identified hard disks, component store cleanup), then generation of an HTML dashboard report and a JSON report.

Every step is logged (`maintenance_<timestamp>.log`, plus a dedicated `dism_<timestamp>.log`) and every operation is classified by status (`OK` / `WARN` / `ERROR` / `SKIP` / `UNKNOWN`), shown live in the console with color coding and reproduced identically in the HTML and JSON reports.

The script's version is defined once (`$Script:Version`) and shown in the banner, the HTML report and the JSON report. The file itself is simply named `SpicyCheck.ps1`.

---

## Screenshots

<p align="center">
  <img src="https://raw.githubusercontent.com/NephVx2/SpicyCheck/main/screenshots/01-banner-sysinfo.png" width="49%">
  <img src="https://raw.githubusercontent.com/NephVx2/SpicyCheck/main/screenshots/05-html-report.png" width="49%">
</p>

More screenshots (final summary, full operations detail) are available in the [`screenshots/`](screenshots/) folder.

---

## How the health diagnostic works

Every individual check is classified `GOOD` / `MEDIUM` / `CRITICAL` (or `UNKNOWN` when an essential component could not be read). A single weighted score then feeds the console, the HTML report and the JSON report — **one data source for all three**, so the numbers always match.

**Thresholds applied per check:**

| Check | MEDIUM | CRITICAL |
|---|---|---|
| CPU load | > 75% | > 90% |
| CPU frequency (throttling) | < 40% of the base clock | — |
| ACPI thermal zone (per zone) | > 75°C | > 90°C |
| RAM usage | > 75% | > 90% |
| Pagefile | > 70% | > 90% |
| Free disk space (fixed volumes) | < 20% | < 10% |
| Storage health (per physical disk, Windows `HealthStatus`) | `Warning` | `Unhealthy` (`Unknown`/empty → `UNKNOWN`) |
| GPU | driver reports an error code / status ≠ `OK` | — |
| Network adapter (physical, up) | no IPv4 address | — |
| Gateway ping (3 echoes) | > 100 ms, or no ICMP reply | — |
| Battery (only while on battery) | < 20% | < 10% |
| Uptime | > 30 days | — |
| System/Application events (last hour, Error/Critical, max 100 read) | > 5 | > 20 |

Notes on what is measured:

- **CPU frequency** is the nominal frequency × the performance counter ratio (`Win32_PerfFormattedData_Counters_ProcessorInformation`), so turbo shows above 100%. If the counter class is unavailable the line is informational and not scored.
- **Temperature** comes from ACPI thermal zones, which are not guaranteed to be the CPU die; the line says so. Implausible values are ignored.
- **Storage health** is Windows' storage health status, **not** a full SMART analysis.
- **Components that do not exist or cannot be measured** (no battery, no thermal sensor, no pagefile, no default gateway) are shown as informational (`---`) and are **not** scored. An essential component that exists but cannot be read (CPU load, RAM, disk, event log…) is `UNKNOWN`.

**Score model (0–100, shared by console, HTML and JSON):** start at 100; health checks: `CRITICAL` −15, `MEDIUM` −5, `UNKNOWN` −2; maintenance steps: `ERROR` −10, `WARN` −3, `UNKNOWN` −4; `SKIP` costs nothing. The overall label is `CRITICAL` if any health check is critical or the score is below 60; `MEDIUM` if anything is not `OK` (any medium/unknown health check, or a step in `WARN`/`ERROR`/`UNKNOWN`) or the score is below 90; otherwise `GOOD`. The model is also written in the JSON report (`Health.Model`). The two report-generation rows (`HTML report`, `JSON report`) are excluded from the counters and the score everywhere.

---

## The phases

The system information panel is displayed first and is not numbered. The console then counts up to five numbered steps (`Step X / 5`; fewer when a phase is skipped with a `-Skip*` switch).

<details>
<summary><strong>0 · System information (fastfetch-style banner)</strong></summary>

Displays a full panel: OS/build, machine/BIOS, uptime, CPU (model, architecture, cores, base frequency, cache, virtualization, load), GPU(s) (dedicated/integrated, VRAM, resolution, driver — VRAM is read from the 64-bit `HardwareInformation.qwMemorySize` registry value because `Win32_VideoController.AdapterRAM` is capped at 4 GB), RAM (total, used, module sizes, type, speed, manufacturer), storage (per drive letter: space, **detected disk type, bus and confidence**, health, filesystem, planned optimization action), network (physical active adapters, IP).
</details>

<details>
<summary><strong>1 · Health diagnostic</strong></summary>

~19 independent checks on a typical machine: CPU (load + frequency), thermal zones, RAM (usage + pagefile), each fixed volume (free space), each physical disk (storage health), each GPU, each physical active network adapter + gateway ping, battery (if present), system uptime, event log (errors/critical from the last hour). Ends with a "Component Health" box (the overall score is computed at the end for all steps).
</details>

<details>
<summary><strong>2 · System cleanup</strong></summary>

User TEMP, system TEMP (`%SystemRoot%\Temp`), Prefetch (`.pf` files **older than 30 days** only — the folder itself is never deleted), Windows Update cache (`SoftwareDistribution\Download`), thumbnail/icon cache (`thumbcache_*.db`/`iconcache_*.db`), Internet cache (`INetCache`), CBS logs (`.log`/`.cab` **older than 30 days** only, so recent logs stay available for DISM/SFC diagnosis), DNS cache flush, Recycle Bin empty.

The space reported is **really freed space**: files are deleted one by one and only the bytes of files actually deleted are counted; files in use are skipped and counted separately (`0 MB really freed (1 files); 5 in use, skipped`). The Recycle Bin is counted before/after. Cleanup paths are never built from an empty or root path.
</details>

<details>
<summary><strong>3 · System repair (DISM / SFC / BCD)</strong></summary>

Sequence (DISM always before SFC):

1. **Pre-checks**: restart pending (`CBS\RebootPending`, `WindowsUpdate\RebootRequired`, `PendingFileRenameOperations`), free space on the system volume, `TrustedInstaller` service state, another DISM already running (in which case the repair steps are skipped with an explicit reason).
2. `DISM /CheckHealth`. If it reports corruption → **`ScanHealth` is skipped** (explicit `SKIP`, "CheckHealth already reported corruption") and `RestoreHealth` runs directly. If it is healthy **or undetermined**, `ScanHealth` runs — an undetermined CheckHealth is never treated as healthy.
3. `DISM /ScanHealth` (when needed). Corruption found → `RestoreHealth`.
4. `DISM /RestoreHealth`, then a **verification `CheckHealth`**: the step is only `OK` when the store is verified healthy again; otherwise it is `WARN`/`ERROR`. Failures are mapped to a suggested next action (source not found, WSUS/Windows Update unreachable, low disk space…) written in the report — never executed automatically.
5. `SFC /scannow` (skipped if a DISM operation is still running).
6. Boot configuration check (`bcdedit /enum`): reports that the BCD store is readable and that `{bootmgr}` and a current loader (`winload`) are present. This does **not** prove the machine will boot.

Each command runs with its output redirected to temporary files (reliable exit code, no pipeline/encoding surprises), a dedicated DISM log (`/LogPath`) and a timeout (CheckHealth 15 min, ScanHealth 60 min, RestoreHealth 90 min, SFC 60 min). On timeout the process is **not killed**: the result is `ERROR` and the following steps are skipped.

Status mapping:

| Verdict | Status shown |
|---|---|
| DISM Healthy | `OK` |
| DISM Repairable | `WARN`, then RestoreHealth |
| DISM NonRepairable / command failed / timeout | `ERROR` |
| DISM undetermined (no recognizable message) | `UNKNOWN` |
| RestoreHealth succeeded **and** verified healthy | `OK` |
| RestoreHealth succeeded but corruption still reported | `ERROR` |
| SFC no violations | `OK` |
| SFC repaired files | `WARN` (re-run to confirm) |
| SFC corrupt files not repaired / could not run / failed | `ERROR` |
| SFC repair pending (restart required) / unrecognized output | `UNKNOWN` |

A restart-required exit code (3010) is a success, never an `ERROR`. See the technical section below.
</details>

<details>
<summary><strong>4 · Disk optimization</strong></summary>

For every lettered volume with a real size: the physical disk is identified, then the right operation is chosen — or none. See [Disk detection and optimization](#disk-detection-and-optimization). Then a separate **component store cleanup** (`DISM /StartComponentCleanup`, never `/ResetBase`): the result relies on the DISM exit code and success message; its effect is not measured (see [Troubleshooting](#troubleshooting)).
</details>

<details>
<summary><strong>5 · Report generation</strong></summary>

A single HTML report containing: an overall-status banner with the score, summary cards (operations/successes/warnings/errors/skipped/unknown + health breakdown + duration), a "System Information" panel, a "Health Diagnostics" panel, a "Storage Classification & Optimization Decision" table (every decision with its evidence), a "DISM / SFC Details" table, and a full "Operations Detail" table grouped by section. All dynamic values are HTML-escaped and the report works offline. The JSON report is written right after — see [Generated reports](#generated-reports).
</details>

---

## Technical notes: DISM/SFC detection and output decoding

**1. Positive detection, never "absence of an error word".** v7.3.2 treated any DISM output that did not contain `repairable` as "no corruption", never checked the exit code, and its pattern also matched *"not repairable"*. Now:

- `CheckHealth`/`ScanHealth` produce one of five states: `Healthy`, `Repairable`, `NonRepairable`, `Failed` (command error, timeout), `Unknown` (cannot be determined). `Unknown` and `Failed` are never displayed as `OK`.
- The healthy state requires the positive message (*"No component store corruption detected"* / French equivalent) **and** a success exit code.
- *"Not repairable"* is tested before *"repairable"*.
- Exit codes: `0` success; `3010` success with restart required; `87`, `740`, `1722`/`1726` and HRESULTs such as `0x800f081f` (source not found), `0x800f0906`, `0x800f0954` (WSUS/Windows Update unreachable), `0x80070070` (no disk space) are mapped to a message and a suggested action. A few HRESULT mappings are marked *indicative* in the code (`0x800f0950`, `0x800f0902`, `0x800f0922`) and should be confirmed on a real failure.
- SFC has seven outcomes (see the mapping table above). The default case is now `UNKNOWN` — v7.3.2 fell back to `OK` ("Verification completed").
- If the DISM text cannot be interpreted, `Repair-WindowsImage -Online -CheckHealth` (`ImageHealthState`, language independent) is used as a cross-check **only for that case** (applied to the first `CheckHealth`).

**Which strings are confirmed.** Only the *healthy* messages were confirmed on real French output (DISM: *"Aucun endommagement du magasin de composants n'a été détecté"*; SFC: *"…n'a trouvé aucune violation d'intégrité"*). The messages for corrupt/repairable/not repairable/repaired/pending are tolerant patterns (French and English) that have **not** been observed on a real corrupted system yet. If a message is not recognized, the step is `UNKNOWN` — never `OK` — and the text is in the log.

**2. Output decoding.** `sfc.exe` writes **UTF-16LE** (a NUL byte after every character). v7.3.2 decoded it through the OEM code page and then stripped the NUL bytes, which produced garbled French text (`é` → `Ú`, `'` → two spaces) — detection only worked by luck. The raw bytes are now decoded properly: UTF-16LE (BOM or NUL ratio) → strict UTF-8 → OEM code page. `ConvertTo-CleanOutput` (NUL/control-character stripping) is kept as a second line of defense, and progress bars (`\r`-separated) are collapsed so logs stay readable.

**3. Reliable execution.** Commands run through `Start-Process` with redirected output files, so the exit code is trustworthy (including the Windows PowerShell 5.1 `.Handle` quirk), and the DISM log is written to `dism_<timestamp>.log`. Inside every step `$ErrorActionPreference` is `Stop`: the v7.3.2 global `SilentlyContinue` made almost every failure look like `OK`.

---

## Disk detection and optimization

**Classification is done once per physical disk** (cached) and returns an object — not a string — that is shown in the console, written to the log, the HTML report and the JSON report so every decision can be checked:

`Type` (`NVMe-SSD`, `SATA-SSD`, `HDD`, `SCM`, `USB-SSD`, `USB-HDD`, `USB-Flash`, `RAID/Virtuel`, `Unknown`), `Confidence` (`High`/`Medium`/`Low`), `Evidence` (what each source concluded), `BusType`, external/removable flags, TRIM support, `Action` (`ReTrim`/`Defrag`/`Skip`) and the `Reason`.

**Sources, from most to least reliable:**

1. Native association `Get-Disk → Get-PhysicalDisk`. If it returns nothing, a fallback matches the physical disk by `DeviceId` **only when the serial number or the name confirms it** (and never when the serial numbers differ); otherwise `MediaType`/`SpindleSpeed` are ignored.
2. `BusType` (NVMe → never rotational; USB, RAID, Storage Spaces, Virtual, File Backed Virtual, iSCSI, SD/MMC… are handled explicitly).
3. `MediaType` (`Unspecified` means **no information**, not "HDD").
4. `SpindleSpeed`: `0` = non-rotational; a positive value other than `4294967295` (`0xFFFFFFFF`) = rotational; `0xFFFFFFFF`/empty = **no information** (v7.3.2 classified it as an HDD).
5. Windows storage properties queried with `IOCTL_STORAGE_QUERY_PROPERTY` (seek penalty and TRIM support) — what Windows itself uses; no administrator rights needed for the query.
6. The model name is **never** used to decide; it can only lower the confidence when it contradicts the decision.

Sources that contradict each other lower the confidence and the volume is skipped. The text output of `defrag` is no longer parsed.

**Decision matrix:**

| Case | Action |
|---|---|
| Internal NVMe or SATA SSD, NTFS, unlocked, TRIM not reported unsupported | `ReTrim` |
| Internal HDD, NTFS, ≥ 15% free space, at least one authoritative rotational source (`MediaType`, `SpindleSpeed` or seek penalty) and no contradicting source (confidence `Medium` or `High`) | `Defrag` (you are warned before the run — it can take a long time) |
| External SSD | `ReTrim` **only if** TRIM is detected, otherwise `Skip` |
| External HDD | `Defrag` **only with `-AllowExternalDefrag`**, confidence **High** and an NTFS fixed volume; otherwise `Skip` |
| USB flash drive / SD card / removable media | `Skip` |
| RAID / Intel RST, Storage Spaces, VHD/VHDX, VM disk | `Skip` (physical media cannot be resolved reliably) |
| SCM | `Skip` |
| `Unknown` or confidence `Low` | `Skip` — **never** a blind `Optimize-Volume` |
| CD/DVD, RAM disk, locked BitLocker volume, ReFS, FAT32/exFAT, read-only volume | `Skip` |
| HDD with less than 15% free space | `Skip` (Windows defragmentation would be incomplete; threshold to verify) |

A `Skip` is a `SKIP` status with its reason — not an error, and it does not lower the score. When TRIM is disabled globally (`fsutil behavior query DisableDeleteNotify`, read as a numeric value because the text is localized), SSD volumes get a `WARN` instead of a fake "TRIM completed". Every `Optimize-Volume` call runs with errors raised, its duration is measured, and success is only reported when it really completed. The Windows `ScheduledDefrag` task state is shown for information only.

---

## Requirements

- Windows 11 (the script targets `dism`, `sfc`, `bcdedit`, `fsutil`, plus the `Storage`/`NetAdapter`/`NetTCPIP` cmdlets shipped with Windows 11).
- Windows PowerShell 5.1 (built into Windows, the validated target) or PowerShell 7+ (see [Validation status](#validation-status)). When launched from PowerShell 7 the script relaunches itself with the same host when it self-elevates.
- Administrator rights (the script auto-elevates via a UAC prompt if launched from a non-elevated session; declining the prompt ends the script with exit code `1`).
- `dism.exe`, `sfc.exe`, `bcdedit.exe`, `fsutil.exe`, `ipconfig.exe` in the system folder.
- If the script is digitally signed (recommended under `-ExecutionPolicy AllSigned`/`RemoteSigned`): the signing certificate must be trusted on the target machine. Any edit invalidates the signature.

---

## First run (step by step)

1. Copy `SpicyCheck.ps1` to the target machine.

2. Open PowerShell (elevation isn't required to launch it — the script self-elevates via a UAC prompt on its own).

   Then go to the folder that contains the script (adjust the path; keep the quotes if it contains spaces):

   ```powershell
   cd "$HOME\Downloads"
   ```

3. **Unblock the script** if you downloaded it from the Internet. Windows flags downloaded files, and PowerShell's execution policy (`RemoteSigned`, for example) refuses to run a flagged script. From the script's folder:

   ```powershell
   Unblock-File .\SpicyCheck.ps1
   ```

   If PowerShell says instead that running scripts is disabled on this system (the Windows default policy is `Restricted`), allow scripts for the current account first (the change applies to this account only, not to the whole machine):

   ```powershell
   Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
   ```

   Still blocked? See the [step-by-step guide](https://github.com/NephVx2/Script-blocked-Look-at-this).

4. Run the self-test first — no system changes:

   ```powershell
   .\SpicyCheck.ps1 -SelfTest
   ```

   Runs more than 100 internal assertions: required binaries present **and actually executed** (`dism /?`, `bcdedit /enum`, `fsutil`), cmdlets and CIM classes queryable, the native disk query compiles and answers, the reports folder is writable, the elevated session, plus unit tests of the decision logic on French and English samples (DISM, SFC, output decoding, disk classification matrix, optimization plan, score, HTML escaping, JSON serialization). Results are also written to `selftest_<timestamp>.json`. Exit code `0` = all passed, `1` = at least one failure.

5. Run the full pass:

   ```powershell
   .\SpicyCheck.ps1
   ```

   Watch the live progress through the steps (`Step X / 5`) in the console, with color-coded detail for each operation. The repair phase is the longest: on the reference machine a full run takes about 5 minutes (ScanHealth ≈ 3 min, SFC ≈ 2 min); a RestoreHealth, if needed, can take much longer and often sits at 20% or 62.3% for a while — this is normal.

6. At the end, the console shows the "Maintenance Summary" (overall status and score, run status, counters, duration), followed by a detailed table of every operation and the report paths.

7. The script prompts `Open the HTML report now? (Y/N)` — answering `Y` opens the generated HTML report directly. The prompt (and the final pause) only appears in an interactive session, never with `-Silent`.

8. For automated or repeated runs, use `-Silent` (see below) and check the JSON/HTML report afterwards.

---

## Command-line parameters

| Parameter | Description |
|---|---|
| `-SkipCleanup` | Skips the cleanup phase. A `SKIP` row is recorded. |
| `-SkipRepair` | Skips the repair phase (DISM/SFC/BCD). A `SKIP` row is recorded. |
| `-SkipOptimization` | Skips the optimization phase (TRIM/defrag/component store cleanup). A `SKIP` row is recorded. |
| `-Silent` | Disables all console output **and every interactive prompt**. Reports are still generated normally (including the JSON) — built for scheduled-task use. |
| `-AllowExternalDefrag` | **New in v7.3.3.** Allows defragmentation of an external USB hard disk, only when it is positively identified as rotational with `High` confidence (NTFS, fixed volume). Without this switch external disks are never defragmented. |
| `-ExportJSON` | **Deprecated, no effect.** Accepted so existing launchers, scheduled tasks and the auto-elevation keep working: the JSON report is now **always** written. |
| `-SelfTest` | Runs the internal test suite then exits, writes `selftest_<timestamp>.json`, and makes no system change. Exit code `0`/`1`. |

**Exit codes of a normal run:** `0` = completed, `1` = completed with at least one `ERROR` (or a report that could not be written), `2` = aborted by a fatal error.

**Examples:**

```powershell
.\SpicyCheck.ps1 -SelfTest
.\SpicyCheck.ps1
.\SpicyCheck.ps1 -Silent
.\SpicyCheck.ps1 -SkipRepair -SkipOptimization
.\SpicyCheck.ps1 -AllowExternalDefrag
```

---

## Generated reports

Every real run (excluding `-SelfTest`) writes to:

```
%USERPROFILE%\Desktop\Maintenance_Reports\SpicyCheck\
```

If this folder is not writable, the script falls back to `%TEMP%\SpicyCheck_Reports` and says so in the console summary, the HTML report and the JSON report (`Notes`). All files of one run share the same timestamp (the start of the run).

| File | Content |
|---|---|
| `report_<timestamp>.html` | Full dashboard (see phase 5). Works offline. |
| `report_<timestamp>.json` | **Always produced.** Complete structured report (see below). |
| `maintenance_<timestamp>.log` | Plain-text timestamped log of every operation, including the cleaned output of DISM/SFC and the evidence behind each disk decision — useful for after-the-fact troubleshooting. |
| `dism_<timestamp>.log` | Dedicated DISM log (`/LogPath`). |
| `selftest_<timestamp>.json` | Only with `-SelfTest`. |

On an unhandled fatal error, a `MAINTENANCE_ERROR.txt` file is also written to the Desktop.

**The JSON report** is written even with `-Skip*`, with `-Silent`, if the HTML report fails, and after a fatal error or Ctrl+C (then partial, with `Status = "Aborted"` and the collected results and error). It is a single root object, UTF-8 **without BOM** on Windows PowerShell 5.1 and 7, written to a temporary file then renamed (a truncated file is never left behind) and re-read with `ConvertFrom-Json` as a check:

| Field | Content |
|---|---|
| `SchemaVersion`, `Script` | Schema version; script name and version |
| `Status`, `Partial` | `Completed` / `CompletedWithErrors` / `Aborted` |
| `StartedAt`, `EndedAt`, `DurationSeconds` | ISO 8601 dates and duration |
| `Host`, `Parameters` | Machine, PowerShell version/edition, Windows version/build/language; the parameters received (`ExportJSON` flagged as deprecated) |
| `SystemInfo` | System information panel |
| `Health` | `Score`, `Label`, `Model`, component/step counters, every health item |
| `Counts` | Total / OK / WARN / ERROR / SKIP / UNKNOWN (same numbers as the console and the HTML) |
| `Results` | Every step: operation, status, detail, section, time, extra data |
| `Volumes`, `Disks`, `GlobalTrim` | Volumes with their optimization plan; full classification of every physical disk (type, confidence, evidence, bus, TRIM, action, reason, collection notes) |
| `Dism`, `Sfc` | State, exit code, HRESULT, seconds, reason and suggested next action per DISM step, SFC result, final DISM state |
| `Files`, `Reports`, `Notes`, `Error` | Paths of the log/HTML/JSON/DISM log, report status, notes (fallback folder, ScheduledDefrag…), fatal error details when aborted |

---

## Multi-machine deployment

1. **Distribute** the `.ps1` file to each target machine.

2. **Trust the signing certificate** if a strict execution policy is in place (`-ExecutionPolicy AllSigned`/`RemoteSigned`).

3. **Run `-SelfTest` first** on each machine to confirm the script itself is intact and that prerequisites (binaries, cmdlets, CIM classes) are available. A failing assertion points to something specific that is missing.

4. **Schedule via Windows Task Scheduler** with `-Silent` and **Run with highest privileges** checked. A scheduled task runs non-interactively, so the script's own UAC auto-elevation prompt has nothing to show and nowhere to go — the task itself must already be configured to run elevated:

   | Field | Value |
   |---|---|
   | Program/script | `pwsh.exe` (or `powershell.exe`) |
   | Arguments | `-NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\SpicyCheck.ps1" -Silent` |
   | Run with highest privileges | Yes |

   The task's **Last Run Result** now reflects the outcome (`0` / `1` / `2`, see exit codes).

5. Reports and logs are **local to each machine**, written to the Desktop of the user running the task — nothing is centralized automatically. The JSON report is designed for that: collect `report_*.json` with your own tooling (network share, log shipping) for a fleet-wide view.

6. Bilingual DISM/SFC detection covers French and English; if the fleet includes machines running a **third language**, verify with a real run and an inspection of the `.log` that DISM/SFC messages in that language are recognized before rolling out broadly. Unrecognized output is reported as `UNKNOWN`, never as `OK`.

---

## Troubleshooting

<details>
<summary><strong>PowerShell says the script is blocked, "not digitally signed", or that running scripts is disabled</strong></summary>

Two mechanisms are at play, and the fix depends on the message:

- **"...is not digitally signed"** (with `RemoteSigned`): Windows flagged the file as downloaded. Run `Unblock-File .\SpicyCheck.ps1` (or tick **Unblock** in the file's Properties). If it came in a `.zip`, unblock the `.zip` before extracting it.
- **"running scripts is disabled on this system"**: the execution policy is `Restricted`. Run `Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned`, then unblock the file as above.
- **Neither works**: `Get-ExecutionPolicy -List` shows whether a Group Policy enforces the setting (`MachinePolicy` or `UserPolicy` not `Undefined`) — only the machine's administrator can change that.

The [step-by-step guide](https://github.com/NephVx2/Script-blocked-Look-at-this) covers all of this in detail, plus SmartScreen/Defender warnings and a one-off `-ExecutionPolicy Bypass` run.
</details>

<details>
<summary><strong>The script doesn't start at all</strong></summary>

The script self-elevates: a UAC prompt should appear automatically if you launched it from a non-elevated session. If you decline it, the script prints a message and ends with exit code `1`. In a non-interactive context (a scheduled task, a remote session with no desktop) the UAC prompt has nowhere to display; make sure the task/session itself is already configured to run elevated (see [Multi-machine deployment](#multi-machine-deployment)). The script must be run from a saved `.ps1` file — pasting it in a console cannot self-elevate.
</details>

<details>
<summary><strong>The HTML report doesn't match the console or the JSON</strong></summary>

Should not happen: the console, the HTML and the JSON all read the same score and counters (`Health.Score`, `Counts`). If a discrepancy is observed, compare the run's `.log` with the reports and report it — it's likely a regression.
</details>

<details>
<summary><strong>A DISM step is <code>UNKNOWN</code>, or corruption seems missed</strong></summary>

`UNKNOWN` means the command ran but its result could not be interpreted (truncated output, or a message not covered by the patterns). Open the `DISM CheckHealth :` / `DISM ScanHealth :` lines in `maintenance_<timestamp>.log` (and `dism_<timestamp>.log`) to see the exact text and exit code, and check whether the message is in a language other than French or English. Please report the exact text so the pattern can be added. See [Technical notes](#technical-notes-dismsfc-detection-and-output-decoding).
</details>

<details>
<summary><strong>SFC is <code>UNKNOWN</code> instead of a precise status</strong></summary>

Same logic: none of the known outcomes matched (no violations / repaired / not repaired / could not run / repair pending). Inspect the `SFC` lines in the `.log` (decoded from UTF-16LE) to see the exact text. If it says a repair is pending, restart Windows and run SFC again.
</details>

<details>
<summary><strong>A volume shows <code>SKIP</code> in the optimization step</strong></summary>

This is expected and not an error: read the reason in the console, the HTML "Storage Classification" table or `Volumes[].Plan.Reason` / `Disks[].Evidence` in the JSON. Typical reasons: removable media, ReFS/FAT32, BitLocker-locked volume, external HDD without `-AllowExternalDefrag`, external SSD without detected TRIM, virtual/RAID disk, or confidence below the required level. Note that the IOCTL seek-penalty query is not answered by every USB bridge: the evidence then relies on the other sources.
</details>

<details>
<summary><strong>"Component store cleanup" reports success but nothing seems to be freed</strong></summary>

The step is `OK` when DISM returns exit code `0` and its success message; the freed space is **not measured**. On the reference machine `StartComponentCleanup` finishes in about a second and `AnalyzeComponentStore` still reported 2 reclaimable packages afterwards. To check the real effect, run `dism /Online /Cleanup-Image /AnalyzeComponentStore` (this analysis took about 7 minutes there, which is why it is no longer run automatically) and compare "Number of reclaimable packages" and the cleanup date.
</details>

<details>
<summary><strong>RestoreHealth seems stuck</strong></summary>

DISM often stays at 20% or 62.3% for a long time. The script waits up to 90 minutes and does not kill the process; on timeout it records an `ERROR` and skips the following steps so two servicing operations never overlap.
</details>

<details>
<summary><strong>-SelfTest reports a failure</strong></summary>

Read the failing assertion's name directly in the console, the `.log` or `selftest_<timestamp>.json` — it points to a specific missing function, binary, cmdlet or wrong decision, not to the machine's actual health status.
</details>

---

## Validation status

Validated on a real machine: Windows 11 Home 26200 (French), Windows PowerShell 5.1.26100, ASUS GL753VD with two internal SATA SSDs, an external USB SSD and an external USB hard disk — complete runs, `-SkipRepair` runs, `-SelfTest`, on a **healthy** system. One complete run was also validated under **PowerShell 7.7.0 (Core)** on the same machine.

**Not yet observed on real output:** DISM repairable / not repairable states and a real `RestoreHealth`; SFC "repaired", "not repaired" and "repair pending" messages; defragmentation of a hard disk (internal or with `-AllowExternalDefrag`); an external SSD without TRIM; RAID / Storage Spaces / VHDX / SD-card disks; a third Windows language. The patterns and rules for these cases are written to be safe (unrecognized → `UNKNOWN`, doubtful disk → `Skip`) but are untested on real hardware.

---

<sub>SpicyCheck — one-command Windows 11 maintenance, health diagnostic with a single weighted score, DISM/SFC/BCD repair with positive detection, disk identification before TRIM/defrag, systematic JSON report, built-in self-test.</sub>

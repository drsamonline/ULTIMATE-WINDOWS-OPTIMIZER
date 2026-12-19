# Changelog

## v6.9.0 - The menu stops waiting 400 ms before it opens

`DisableMenuShowDelay` is the one latency every user feels and no setting in
Windows exposes: `HKCU\Control Panel\Desktop\MenuShowDelay` is the dwell time
between pointing at a menu and the menu appearing, and the default is **400 ms**.
It is **REG_SZ, milliseconds in decimal** - a String, not a DWord - so a DWord 0
written here is stored and then ignored, which is why the tweak is declared in
`TweakVerificationMap` with `Type = 'String'` and `ExpectedValue = '0'`, and why
the setter writes `-Type String`.

- `Set-Tweak` gains a `DisableMenuShowDelay` case writing the String `'0'`.
- `Daily-Home`, `Gaming`, `Extreme` and `Godlike` list it. `Laptop` does not:
  it is a desktop-responsiveness tweak, not a power tweak.
- The catalogue is now **40 tweaks across 9 profiles**; the catalog test still
  enforces that each one is both implemented and verifiable.
- Five Pester tests pin the String declaration, the profile membership (and the
  absence from `Laptop`), the preview's `MenuShowDelay = 0 (String)`, and the
  `-Type String` in the setter.

**What 0 does and does not do.** Zero means no dwell at all: menus open as soon
as the pointer rests on them. It does not stop the fade/slide animation (that is
`VisualFXSetting`) and it does not make the machine faster - it removes a
deliberate wait. Because a pointer that merely crosses a menu bar can then open
menus by accident, 20-100 is the usual compromise; the value is one registry
String, backed up and restored by `Undo-All-Changes.ps1` like everything else,
and it applies to programs started after the next sign-in.

## v6.8.0 - Transparency effects off, and the count in the README finally matches the catalogue

"Adjust for best performance" (`VisualFXSetting = 2`) does not turn off
transparency effects. The compositor keeps blending every translucent surface -
the taskbar, the Start menu, the flyouts - at the best-performance setting, and
the only switch that stops it is `EnableTransparency` under
`HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize`. That is
the toggle Settings > Personalization > Colors > "Transparency effects" writes,
and it was the last unclaimed GPU-side tweak in the catalogue.

- `DisableTransparencyEffects` is declared as a single-value registry tweak
  (`EnableTransparency`, `DWord`, `0`), so it is backed up and restored exactly
  like every other registry value this toolkit touches.
- `Set-Tweak` gains the case that writes it, to the same key and type the
  verifier reads.
- `Gaming`, `Extreme`, `Godlike` and `Streaming` list it. `Laptop` and
  `Daily-Home` do not: they leave the desktop looking as it was.
- Five Pester tests pin the declaration, the single-reading rule, the profile
  membership (including the two profiles that must NOT get it), the preview
  entry and the setter's key/value/type.
- The README said "37 tweaks across 9 profiles" while the catalogue has held 38
  since v6.7.0. It now says 39, which is what the maps actually declare.

## v6.7.0 - The mouse stops being accelerated, and the verifier can now read a String

`DisableMouseAcceleration` is the Gaming profile's oldest missing tweak: the
"Enhance pointer precision" switch that every competitive player turns off
first. It is three values under one key - `MouseSpeed`, `MouseThreshold1`,
`MouseThreshold2` - and Windows stores all three as **REG_SZ `'0'`**, not as a
DWord. So the tweak is declared in `TweakMultiRegistryMap` with `Type = 'String'`
rather than `DWord`, and it is the catalogue's first String-typed tweak: the
setter, the verifier's `ConvertTo-ComparableRegistryValue` and the preview all
read the same declaration, so the applied state cannot be verified against the
wrong type.

- `Set-Tweak` gains a `DisableMouseAcceleration` case that writes all three
  values, and reports success only if all three were written.
- `TweakMultiRegistryMap` declares the same three, so `Verify-System.ps1` reads
  the tweak as Applied only when every one of them is `'0'`.
- `Gaming`, `Extreme` and `Godlike` now list it. `tools/dry-run.ps1` shows it as
  a `RegistryMulti` entry naming all three values, on any platform.
- Four Pester tests pin the declaration, the profile membership, the preview and
  the `-Type String` in the setter.

## v6.6.0 - A profile can now be previewed, and the preview proves it wrote nothing

Until now the only way to find out what a profile does was to run it, on
Windows, and read the log afterwards. `Get-TweakPlan` answers it before
anything happens: for a profile it returns one entry per tweak - the kind of
change, the target it touches, and the exact value it expects - read from the
same maps `Verify-System.ps1` verifies against, so the preview and the
verification cannot describe different work.

- `Get-TweakPlan -ProfileName <name>` - the plan for one profile. Kinds are
  Registry, RegistryMulti, Service, ServiceMulti, PowerPlan, ScheduledTask and
  Runtime. A tweak that no map describes comes back as `Unknown` rather than
  being dropped: a preview that hides work is worse than no preview.
- `Get-ProfilePlan` - every profile's plan in one call.
- `tools/dry-run.ps1` - prints the plan, and with `-Check` asserts it: one
  entry per listed tweak, no `Unknown`, no empty target, no entry that
  describes no change, two calls byte-identical, and the log root still absent
  afterwards. Exit 0 or 1.
- CI grows a second job, `dry-run (pwsh on Linux)`, that runs the check on
  `ubuntu-latest`. The catalogue no longer needs a Windows runner to be
  checked.

Both functions are pure catalogue arithmetic - no registry key, service, task,
powercfg call or file - which is what makes them safe to run on any platform.
Three mutations were applied to the check while writing it (a profile naming a
tweak no map describes; a plan silently skipping its first entry; the preview
creating the log root) and each one turns it red.

## v6.5.0 - Wider Debloat profile, borrowed from Sophia Script and winutil

The Debloat profile grows from 10 tweaks to 16, taking the settings those
projects apply as *policy* rather than the consumer toggles this toolkit already
had. Catalogue is now 37 tweaks across 9 profiles.

- `DisableConsumerFeatures` - `CloudContent\DisableWindowsConsumerFeatures`
- `DisableTelemetryPolicy` - `DataCollection\AllowTelemetry` (alongside the
  existing DiagTrack service change)
- `DisableCortana` - `Windows Search\AllowCortana`
- `DisableDeliveryOptimizationP2P` - `DeliveryOptimization\DODownloadMode = 0`,
  so the machine stops uploading update chunks to strangers
- `DisableLockScreenAds` - `ContentDeliveryManager\RotatingLockScreenOverlayEnabled`
- `DisableSyncProviderNotifications` - `Explorer\Advanced\ShowSyncProviderNotifications`

All six are single documented registry values, so they go through
`Set-RegistryValueSafe` and are backed up and restored like everything else.
Six verification entries added; the catalog test still enforces that every
profile tweak is both implemented and verifiable.

Not adopted from these links, and why: **CompactGUI**'s WOF/CompactOS
compaction is a good idea, but detecting the current state means parsing
localized `compact.exe` output - the exact class of bug fixed in v6.4.1 - so it
needs a locale-safe detection path first. **7-Zip-zstd** is an archive tool and
has nothing to contribute to a tweaking toolkit.

## v6.4.3 - The last three audit findings

- **Scheduled-task restore no longer loses a running task.** Re-enabling a task
  that was mid-run when it was disabled left it idle until its next trigger.
  Restore now starts it again when the recorded state was `Running`.
- **App removal covers every account.** `RemoveBloatApps` removed the package
  for the current user only, leaving another account's copy installed. It now
  tries `-AllUsers` first and falls back to the current user on builds that
  reject it, recording which scope was used in the permanent ledger.
- **Undo stays quiet when there is nothing to report.** It printed
  "0 permanent change(s)" whenever the ledger existed but was empty.

## v6.4.2 - Cleanup declares and records its permanence

Closes the last place where a destructive action hid inside a "reversible"
toolkit.

- **`Cleanup-System.ps1` is now explicit about being irreversible.** It prints a
  warning before touching anything, and every target it clears - the four temp
  and cache folders plus the Recycle Bin - is appended to
  `PermanentChanges.log` alongside the irreversible debloat. `Undo-All-Changes.ps1`
  already reports how many permanent changes are on record, so a cleanup run now
  shows up there instead of being invisible.
- **A catalog test fails the build** if the cleanup script ever stops writing to
  the ledger, so this cannot silently regress.
- README's permanent section documents the cleanup behaviour.

## v6.4.1 - Locale fixes found by audit

Two pre-existing bugs that only show up on a non-English Windows, found in a
full re-audit of the scripts.

- **`Verify-System.ps1` reported hibernation wrongly on any non-English
  Windows.** It parsed the localized text of `powercfg /a` looking for
  "Hibernation has been disabled", so it always said "Not Applied" elsewhere -
  and the fallback used `-split '` + "`n" + `'`, which splits on a literal
  backtick-n, not a newline. It now reads `HibernateEnabled` from the registry,
  the same source the write path already uses for its idempotency check.
- **`Performance-Monitor.ps1` crashed on a non-English Windows.** It sampled
  CPU with `Get-Counter '\Processor(_Total)\% Processor Time'`, and counter
  paths are localized ("Prozessor", "Processeur"). It now reads
  `Win32_PerfFormattedData_PerfOS_Processor` via CIM, which has no localized
  path.
- Docs: the site (`docs/index.html`, `docs/__dbg.html`) now shows the Debloat
  profile and the permanent debloat instead of only carrying the version bump.

## v6.4.0 - Explicitly permanent / irreversible debloat

Adds the debloats that genuinely cannot be undone, kept in their own class and
labelled as such everywhere - instead of quietly pretending they are reversible.

- **New irreversible operations**, exposed by `Invoke-IrreversibleOperation`
  and driven by `scripts/Permanent-Debloat.ps1` (launcher option `X`):
  - `RemoveBloatApps` - uninstall a fixed list of consumer Appx packages, both
    installed and provisioned.
  - `RemoveOneDrive` - run the OneDrive uninstaller.
  - `ResetComponentStore` - `DISM /StartComponentCleanup /ResetBase`, after which
    installed updates can no longer be uninstalled.
- **Kept out of the reversible machinery by construction.** They are not tweaks,
  not in any profile, write no backup record, and `Undo-All-Changes.ps1` never
  replays them. A catalog test fails the build if an irreversible operation ever
  appears in a profile.
- **Says so, loudly.** Each operation carries an explicit `PERMANENT:` warning
  shown before and during the run; the script requires typing `I UNDERSTAND`;
  and every action is appended to an append-only ledger at
  `%USERPROFILE%\OptimizationLogs\PermanentChanges.log`.
- **Undo now tells you.** At the end of a restore run it reports how many
  permanent changes are recorded and that they cannot be undone.
- Version 6.4.0.

## v6.3.0 - Debloat profile and reversible scheduled-task support

Feature release. Closes the biggest capability gap against the other Windows
debloaters (Win-Debloat-Tools, win11debloat, winutil, Bloatynosy) without
breaking this toolkit's reversibility guarantee.

- **Scheduled tasks are now a backed-up, restorable record type.**
  `Set-ScheduledTaskStateSafe` disables or enables a task, records its previous
  state only after the change succeeds, and is idempotent like the registry and
  service paths. `Restore-ScheduledTaskBackupRecord` puts it back, and
  `Select-BackupRecordsToRestore` de-duplicates task records by path + name so
  the earliest captured state wins. New `ScheduledTask` record type alongside
  Registry, Service, Hibernation and PowerPlan.
- **New `Debloat` profile** (launcher option `B`, `scripts/Optimize-Debloat.ps1`):
  disables the ten canonical telemetry/CEIP tasks (Application Experience,
  CEIP, Autochk, Disk Diagnostic, Feedback/Siuf, Windows Error Reporting) plus
  Copilot, Recall, Bing/web search suggestions in Start, the Widgets feed,
  activity history, the advertising ID, feedback prompts and app-launch
  tracking.
- **Verification extended.** New `TweakTaskMap` plus seven single-value and one
  multi-value registry entries, so `Verify-System.ps1` can check every new tweak
  (and the catalog test enforces that it can).
- **Deliberately no Appx/app removal.** The debloaters this was modelled on
  delete packages and warn that not everything can be restored; this profile
  only changes state that undo can put back.

## v6.2.2 - Backup files no longer gain a phantom record

- **Fixed: a phantom empty-array record corrupted every backup file.**
  Windows PowerShell 5.1's `ConvertFrom-Json` writes a JSON array to the
  pipeline as a *single object* (the array itself) instead of enumerating it,
  and turns `[]` into an empty `Object[]`. So `@(ConvertFrom-Json '[{...}]')`
  yielded one element that was an `Object[]`, not the record, and a naive
  `$null -ne $_` filter never removed the empty-array artifact. `Add-BackupRecord`
  therefore re-serialised a leading phantom entry on every read, inflating
  record counts by one and making `$records[0]` null. New
  `ConvertFrom-BackupJson` parses and flattens one level, and
  `Add-BackupRecord` serialises with `-InputObject` so a one-record file stays a
  JSON array and is never written empty. `Undo-All-Changes.ps1` reads through
  the same parser. This is what had been failing 9 of the 40 tests in CI since
  the suite was added; the suite is now 40/40 green.
- **Test fix:** record-count assertions are wrapped in `@()` so an empty
  result counts as 0 and a single record does not unroll to a scalar.
- **Version is enforced.** `tests/UWO.Version.Tests.ps1` fails the build unless
  every artefact that states a version agrees with `VERSION` (12 places across
  the module manifest, launcher, quick start, README and site).
- **`tools/bump-version.py`** sets `VERSION` and propagates it to all of them
  in one command, preserving line endings.

## v6.2.1 - Launcher admin check fixed; version reconciled

- **The `.bat` launcher no longer reports "must be run as Administrator" when
  you already are.** The check used `net session`, which needs not only
  elevation but also the "Server" (`LanmanServer`) service to be running. On
  Windows Home and on debloated installs that service is Manual or Disabled, so
  `net session` fails inside an elevated window. The check now tries `fltmc`
  first (needs elevation, not the Server service), then `net session`, then an
  authoritative PowerShell `WindowsPrincipal` check.
- **The launcher now offers to elevate itself** instead of just failing, and the
  error message explains the `LanmanServer` cause. Set `UWO_SKIP_ADMIN_CHECK=1`
  to bypass the check.
- **Version reconciled to a single source.** `VERSION`, the module manifest, the
  launcher, `QUICK_START.txt`, the README badge and the site now all read 6.2.1.
- **Removed a stray `## 1.0.0` changelog entry** that described a different
  repository (PolyForm licence, `docs/play/index.html`, `package.json`).
- **Site licence metadata corrected to MIT**, to match `LICENSE` and the README
  badge (the JSON-LD and the shield said BSD-3-Clause).

## v6.2.0 - Undo holds for services/power plans, verifier fixes, polish

Correctness-and-polish release driven by an independent code audit. The
reversibility guarantee now holds for **services, power plans and hibernation**,
not just registry values, and the verifier no longer reports a correctly-applied
tweak as missing.

- **Undo now restores services and power plans after a re-run.** v6.1.0 made
  the *registry* path idempotent and de-duplicated registry records on undo, but
  services and power plans had neither guard. `Set-ServiceStateSafe` recorded
  the new start mode before switching and had no "already set" check, and the
  `PowerPlan*` tweaks behaved the same way, while `Select-BackupRecordsToRestore`
  de-duplicated registry records only. The result: a second run of the same
  profile recorded the already-tweaked state as the "original", and because undo
  replays records oldest-first the later, wrong record won - so "Undo All" left
  services disabled and the power plan changed. Fixed by making
  `Set-ServiceStateSafe` and both `PowerPlan*` tweaks idempotent (they skip and
  record nothing when the target state already matches) and by extending
  `Select-BackupRecordsToRestore` to keep the earliest record per service name,
  for the single active power plan, and for the single hibernation state.
- **`Verify-System.ps1` now reports `DisableNetworkThrottling` correctly.** The
  expected value is the literal `0xffffffff`, but Windows returns a DWord of
  `0xFFFFFFFF` to PowerShell as the signed Int32 `-1`, so the old `-eq`
  comparison was always false. Verification now uses the same normalising
  comparison as the write path (`Test-RegistryValueMatch`, via a new `Type`
  field on each verification-map entry), so `-1` correctly matches `0xffffffff`.
- **Service backups are written only after the change succeeds.**
  `Set-ServiceStateSafe` called `Add-BackupRecord` *before* `Set-Service`, so a
  failed change could leave a phantom record. The record is now written after
  the service change, matching the registry path's guarantee.
- **Hibernation is state-aware.** `DisableHibernation` hardcoded
  `OriginalState = 'enabled'` and undo unconditionally ran
  `powercfg /hibernate on`, which could turn hibernation *on* for a machine that
  had it off. It now reads the current state (`HibernateEnabled`), skips and
  records nothing when hibernation is already off, and undo restores the state
  that was actually captured.
- **`EnableUSBSelectiveSuspend` now does what its name says.** The tweak wrote
  `HKLM\SYSTEM\CurrentControlSet\Control\Power\CsEnabled = 1`, which is the
  Connected/Modern Standby flag, not USB selective suspend. It now sets the real
  per-scheme USB selective-suspend setting (`ACSettingIndex`/`DCSettingIndex` in
  the active power scheme's USB subgroup) through `Set-RegistryValueSafe`, so it
  is fully backed up and reversible, re-activates the scheme so it takes effect,
  and is verified against the active scheme.
- **Importing the module no longer creates folders.** The log/backup/snapshot
  directories were created at import time; they are now created lazily on first
  write via `Ensure-Directory`, so a read-only utility or a `-WhatIf` preview
  leaves no trace on disk.
- **`VisualEffectsBalanced` writes the right value.** It wrote `3` ("Custom");
  it now writes `0` ("Let Windows choose"), which is the actual balanced default.
- **`Compare-Results.ps1` validates the snapshot selection** (non-numeric or
  out-of-range input now fails with a clear message instead of comparing blanks).
- **Launcher renamed** from `00_Ultimate_Master_v6.0.bat` to
  `00_Ultimate_Master.bat`, and version strings unified at v6.2.0 across the
  launcher, `QUICK_START.txt`, the module manifest and the README.
- **Docs and CI.** README refreshed with badges and rendered preview images; a
  GitHub Actions workflow (`.github/workflows/ci.yml`) runs Pester and
  PSScriptAnalyzer on `windows-latest`.
- **Tests updated** for the new de-duplication behaviour (services per service,
  power plans and hibernation), and `EnableUSBSelectiveSuspend` added to the
  verifiable-tweak list.

## v6.1.0 - Undo correctness, idempotency, module packaging

Behaviour-affecting release. The theme is making the reversibility guarantee
hold on the second run, not just the first, and making the shared engine
testable.

- **Registry backup records are written only after the change succeeds.**
  `Set-RegistryValueSafe` called `Add-BackupRecord` *before* `New-ItemProperty`,
  so a failed write left a phantom record that `Undo-All-Changes.ps1` would
  later try to "restore" (or, for a value that never existed, delete). The
  record is now written after the value has actually been set - the same
  ordering the v6.0.1 `powercfg`/`Invoke-NativeCommand` fix introduced for
  native commands.
- **Registry keys created by the toolkit are removed again on undo.** Backup
  records now carry a `KeyCreated` field recording whether the target key had
  to be created. `Restore-RegistryBackupRecord` removes the value as before and
  then removes the key too - but only when the toolkit created it and it is
  still empty (no remaining values, no subkeys), so a key something else has
  since written to is left alone. The removal is logged. Backup files written
  by older versions simply have no `KeyCreated` field and keep the old
  behaviour.
- **Re-running a profile no longer corrupts the original-value baseline.**
  Previously, a second run recorded the already-tweaked value as
  `OriginalValue`, so undo restored the tweak instead of your setting. Two
  changes fix this:
  - `Set-RegistryValueSafe` now compares the current value with the value it is
    about to write and, if they already match, skips both the write and the
    backup record (logged as already-applied).
  - `Undo-All-Changes.ps1` de-duplicates registry records across all backup
    files by `Path\Name` (files are read oldest-first) and restores the
    *earliest* recorded original, so a later run's stale record can never
    override the true pre-toolkit value.
- **`DisableStartMenuSuggestions` is now fully verified.** The tweak writes two
  values but verification only checked `SubscribedContent-338388Enabled`. A new
  multi-value registry map (analogous to the existing multi-service map) lists
  both `SubscribedContent-338388Enabled` and `SystemPaneSuggestionsEnabled`, and
  `Verify-System.ps1` reports `Applied` only when *both* are `0`, naming the
  missing or mismatched value otherwise. The single-value entry was removed.
- **Backup-file retention (new menu option `P`).** Backup JSON files used to
  accumulate indefinitely. `Cleanup-Backups.ps1` prunes them conservatively: a
  file is deleted only if it is **both** outside the newest `-KeepCount`
  (default 20) files **and** older than `-MaxAgeDays` (default 30). Backups that
  have not been undone yet are never pruned unless `-IncludePending` is passed,
  since they are the only record of changes still applied to the machine.
  `-WhatIf` previews; every prune and retention decision is logged.
- **Power plans restore independently of system locale.** The plan GUID is now
  extracted from `powercfg /getactivescheme` at capture time and stored as a
  clean `OriginalGuid` (with the raw output kept as `OriginalSchemeRaw` for
  diagnostics), instead of being regex-parsed out of localized output at undo
  time. Older backup records that only contain the raw string are still parsed
  as a fallback.
- **Hardened the CIM filter in `Set-ServiceStateSafe`.** The original start mode
  is now read from the `ServiceController` object already returned by
  `Get-Service`; the CIM query is only a fallback and escapes the service name
  before interpolating it into the WQL filter. `Verify-System.ps1` escapes its
  service-name filters the same way.
- **The shared engine is now a module.** `scripts/Common-Functions.ps1` became
  `scripts/UWO.psm1` with a `scripts/UWO.psd1` manifest, module-scoped state in
  place of `$Global:` variables, accessor functions
  (`Get-ProfileDefinition`, `Get-ProfileTweak`, `Get-Tweak*Map`,
  `Get-Uwo*Directory`) and an explicit `Export-ModuleMember` surface. Every
  script now uses `Import-Module` instead of dot-sourcing.
  `scripts/Common-Functions.ps1` remains as a thin shim that imports the module
  and re-publishes the old `$Global:*` names, so external scripts that
  dot-source it keep working. `$env:UWO_LOG_ROOT` can redirect the
  logs/backups/snapshots tree (used by the tests).
- **Profile definitions are the single source of truth for tweak lists.** Each
  `Optimize-*.ps1` hard-coded a `$tweaks` array duplicating the catalog entry;
  they now call `Get-ProfileTweak`, so the two cannot drift. `Optimize-Extreme`
  and `Optimize-Godlike` strip the hardware-gated `DisablePagingExecutive` /
  `DisableSysMain` from the catalog list and re-append them at runtime behind
  the existing RAM >= 16GB and SSD checks, exactly as before.
- **Tests and CI.** New `tests/` Pester suite covering backup-after-success,
  `KeyCreated` tracking and created-key removal, the idempotent skip, valid
  empty-array backup files, value restore, the oldest-wins de-duplication,
  power-plan GUID extraction, WQL escaping, and retention. Registry tests only
  touch `HKCU:\Software\UWO-Test` and are skipped on non-Windows hosts. The
  suite is intended to run under Windows PowerShell 5.1 on `windows-latest`
  together with `PSScriptAnalyzer` (settings in `PSScriptAnalyzerSettings.psd1`).
- **Smaller fixes.** `Cleanup-System.ps1` now tells the user when a negative
  measured delta was clamped to 0 GB, and `Compatibility-Check.ps1` no longer
  assigns an unused restore-point variable.

## v6.0.1 - Bug-fix release

This release fixes several correctness bugs in v6.0 that were found by an
independent code review. No new features were added; the goal was to make
the safety guarantees that v6.0 advertises actually hold in practice.

- **Backup files were created empty instead of as `[]`.** `New-BackupFile`
  used `@() | ConvertTo-Json | Set-Content`, which on PowerShell 5.1
  produces an empty file (no output is sent down the pipeline). The
  downstream `Add-BackupRecord` then produced JSON arrays beginning with a
  spurious `$null` entry, which polluted every backup file in
  `%USERPROFILE%\OptimizationLogs\Backups`. Fixed by writing the literal
  `'[]'` to the file. `Add-BackupRecord` now also defensively coerces
  null/empty/unreadable files to an empty array and filters out any
  pre-existing `$null` entries when reading.
- **Power-plan GUID was captured AFTER switching, not BEFORE.**
  `PowerPlanHighPerformance` recorded `(powercfg /getactivescheme)` *after*
  calling `powercfg /setactive SCHEME_MIN`, so the backup stored the new
  High-Performance GUID instead of the user's original plan. Combined with
  the next item, this made power-plan changes effectively irreversible
  through the toolkit. Fixed by capturing the active scheme BEFORE switching.
- **`PowerPlanBalanced` tweak wrote no backup record at all.** Even after
  the previous fix, this tweak had no undo record, so `Undo-All-Changes.ps1`
  could not restore it. Fixed with symmetric backup handling.
- **Power-plan changes are now actually restored by Undo-All-Changes.ps1.**
  Previously, the undo script only logged a warning telling the user to
  restore the plan manually via Control Panel. It now parses the GUID out
  of the recorded `powercfg /getactivescheme` output and calls
  `powercfg /setactive <guid>` to actually restore it. If parsing fails
  (e.g. old v6.0 backup files), it falls back to the warning.
- **`DisableHibernation` / PowerPlan tweaks recorded backups even when
  `powercfg` failed.** PowerShell's `&` operator does not throw on
  non-zero exit codes from native commands, so the `try`/`catch` block
  never triggered. The backup record was then written unconditionally,
  and `Undo-All-Changes.ps1` would later try to "restore" something that
  was never changed. Fixed by a new `Invoke-NativeCommand` wrapper that
  checks `$LASTEXITCODE` and throws on failure.
- **`Invoke-Tweak` swallowed inner failures.** Every tweak's `switch` case
  called `Set-RegistryValueSafe` / `Set-ServiceStateSafe` (which return
  `$true`/`$false`) but the result was discarded. `Invoke-OptimizationProfile`
  and `Advanced-Modules.ps1` therefore always incremented their "applied"
  counters unconditionally, even when the underlying tweak silently failed.
  Fixed: every `Invoke-Tweak` case now returns the boolean result of its
  underlying calls, and callers capture and act on it. The "real success/fail
  count" promise in the v6.0 CHANGELOG now actually holds.
- **`Undo-All-Changes.ps1` aborted the entire undo run on a single
  corrupted backup file.** `Get-Content -Raw | ConvertFrom-Json` was not
  wrapped in a try/catch, and with `$ErrorActionPreference = 'Stop'` a
  single malformed file would halt the run mid-stream, leaving later
  backup files unrestored. Fixed with a try/catch around the parse, with
  the corrupted file logged and skipped rather than crashing.
- **`Restore-ServiceBackupRecord` silently downgraded Boot/System services
  to Manual.** Win32_Service `StartMode` can be `Boot` or `System` for
  kernel drivers, but `Set-Service -StartupType` only accepts
  `Automatic`/`Manual`/`Disabled`. The old code defaulted unknown modes to
  `Manual`, which would have misconfigured any kernel driver this toolkit
  had touched. Fixed: it now logs a clear warning and skips the
  startup-type restore for Boot/System services.
- **`Verify-System.ps1` couldn't verify power plans, Xbox services, Start
  menu suggestions, or hibernation.** All four were reported as "Unknown -
  not automatically verifiable" even though they're real, checkable
  changes. Fixed: `Common-Functions.ps1` now exposes `$Global:TweakPowerPlanMap`,
  `$Global:TweakMultiServiceMap`, and entries in the existing maps for
  `DisableStartMenuSuggestions`. `Verify-System.ps1` checks the active
  power plan via `powercfg /getactivescheme`, walks every service in a
  multi-service tweak, and checks hibernation via `powercfg /a`.
- **`$Global:ProfileDefinitions` for Extreme/Godlike didn't include the
  hardware-gated tweaks** (`DisablePagingExecutive`, `DisableSysMain`),
  even though README/CHANGELOG claimed those profiles apply them.
  `Verify-System.ps1` therefore reported an incomplete verification
  result for those profiles. Fixed: the gated tweaks are now listed in
  `ProfileDefinitions`. (The runtime gating in `Optimize-Extreme.ps1` and
  `Optimize-Godlike.ps1` still happens as before - if the hardware gate
  fails at runtime, the .ps1 script skips the tweak, and Verify-System
  then correctly reports it as "Not Applied".)
- **`Compatibility-Check.ps1` PowerShell version check was too loose.**
  `$psVersion.Major -ge 5` would pass on the unreleased PowerShell 5.0
  preview. README says "5.1+ required" - the check now uses
  `$psVersion -ge [version]'5.1'`.
- **`Compatibility-Check.ps1` System Restore check was misleading.** It
  returned PASS if the `Checkpoint-Computer` cmdlet existed, which is true
  on every modern Windows. It did not actually check whether System
  Restore was enabled on the system drive. Fixed: it now queries
  `root/default:SystemRestoreConfig.RPSessionInterval` and falls back to
  enumerating restore points before falling back to the cmdlet-existence
  check.
- **`System-Rollback.ps1` silently chose option 2 for any non-1 input.**
  Typing 'q', 'x', or anything other than '1' would silently launch the
  restore-point-listing UI. Fixed: only '1' and '2' are accepted;
  anything else aborts with a clear message.
- **`Cleanup-System.ps1` could report a negative "space freed" number.**
  If a background service wrote a large file between the before/after
  measurements, the math could go negative. Fixed: the value is clamped
  to 0 with a warning log line in that case.
- **SSD detection in `Optimize-Extreme.ps1` and `Optimize-Godlike.ps1`
  was fragile.** It compared `Get-PhysicalDisk`.DeviceId (a string that
  may be `'0'`, or a device path such as a `PHYSICALDRIVE0` identifier,
  depending on the storage
  stack) with `Get-Partition`.DiskNumber (an integer). Type coercion made
  `'0' -eq 0` true on most systems, but the comparison silently failed
  on storage stacks that return non-numeric DeviceIds. The try/catch
  then defaulted to "not an SSD", which meant Superfetch/SysMain would
  remain enabled on some SSD-only systems. Fixed by using the supported
  cmdlet chain: `Get-Partition | Get-Disk | Get-PhysicalDisk`.
- **Both `.bat` launcher files used Unix LF line endings instead of
  Windows CRLF.** Modern `cmd.exe` usually tolerates this, but
  multi-line `if (...) ( ... )` blocks and `set /p` prompts have
  historically broken on certain Windows versions, especially when
  launched via "Run as administrator" double-click rather than from an
  existing `cmd.exe` window. Both files re-saved with CRLF.
- **README's "Nothing is a one-way door" wording was inaccurate.** Power
  plans and Boot/System services are not fully restorable via this
  toolkit. Wording tightened to reflect what is actually restored and
  what isn't.
- **`QUICK_START.txt` did not mention the `Snapshots` subfolder** used by
  `Performance-Monitor.ps1` / `Compare-Results.ps1`. Now listed alongside
  the `Backups` folder.

## v6.0 - Full rewrite

This version replaces v5.1 entirely. Every issue below was found by an
independent code review of v5.1 and fixed here:

- **Profiles were identical.** In v5.1, `Optimize-Gaming.ps1`,
  `Optimize-Server.ps1`, `Optimize-Laptop.ps1`, etc. were byte-for-byte
  identical apart from a log filename and a printed label, despite the
  README advertising different tweaks and different percentage gains per
  profile. v6.0 gives each of the 8 profiles an explicit, genuinely
  different tweak list defined in `scripts/Common-Functions.ps1`.
- **Fabricated benchmark numbers.** `Compare-Results.ps1` printed hard-coded
  strings like "Boot Time: 60-90s to 10-15s (-80%)" regardless of the
  machine. v6.0's `Compare-Results.ps1` diffs two real snapshots captured
  by `Performance-Monitor.ps1` and refuses to run if fewer than two exist.
- **Fake "modules executed" output.** `Advanced-Modules.ps1` printed
  "[SUCCESS] 8 modules executed" without doing anything. v6.0 runs 8 real,
  independent tweaks and reports an actual success/fail count.
- **Fake cleanup numbers.** The old "Quick Cleanup" menu option printed
  "freed 5-15GB" unconditionally. `Cleanup-System.ps1` now measures free
  disk space before and after and reports the real delta.
- **Incomplete rollback.** `Undo-All-Changes.ps1` in v5.1 only restarted
  the DiagTrack service. v6.0's version reads every JSON backup record
  written by any profile or module run and restores every tracked
  registry value, service state, and hibernation setting.
- **No verification.** v5.1 had no way to check whether a tweak actually
  took effect. v6.0 adds `Verify-System.ps1`, which checks current
  registry/service state against what a chosen profile should have set.
- **Unsafe/contradictory tweaks.** v5.1 applied `DisablePagingExecutive`
  and Superfetch-disabling to every profile, including Laptop, regardless
  of RAM size or drive type. v6.0 gates these to profiles where they make
  sense (`Extreme`/`Godlike`, and only when RAM ≥ 16GB or the drive is
  confirmed SSD), and the Laptop profile explicitly avoids them.
- **Dependency downloader.** v5.1 attempted to fetch a version-pinned
  `.exe` URL with no checksum verification. v6.0's downloader opens the
  official vendor download pages instead and is explicit that it does not
  verify signatures for you.

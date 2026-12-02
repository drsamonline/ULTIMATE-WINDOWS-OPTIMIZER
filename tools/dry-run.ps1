#Requires -Version 5.1
<#
    dry-run.ps1 - print what a profile WOULD change, and prove the preview
    itself changes nothing.

    The whole promise of this toolkit is "documented, reversible". Until now the
    only way to find out what a profile does was to read the .ps1 that runs it,
    on Windows, and trust it. This prints the same catalogue the verifier reads
    and refuses to print a plan it cannot fully explain.

    Cross-platform on purpose: it reads maps and nothing else, so it runs on
    Windows PowerShell 5.1 and on pwsh 7 on Linux/macOS - which is how CI can
    check the catalogue on a runner that has no registry at all.

        pwsh -File tools/dry-run.ps1                 # every profile, human readable
        pwsh -File tools/dry-run.ps1 -Profile Gaming # one profile
        pwsh -File tools/dry-run.ps1 -Json           # machine readable
        pwsh -File tools/dry-run.ps1 -Check          # assertions only, quiet

    Exit 0 = the preview is complete and left no trace. Exit 1 = it is not.
#>
[CmdletBinding()]
param(
    [string]$Profile,
    [switch]$Json,
    [switch]$Check
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $repoRoot 'scripts/UWO.psd1'

# A preview must not create the log tree, so point it at a path that does not
# exist and assert, at the end, that it still does not exist.
$probeRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("uwo-dryrun-" + [guid]::NewGuid().ToString('N'))
$env:UWO_LOG_ROOT = $probeRoot

$failures = New-Object System.Collections.Generic.List[string]
function Add-Failure { param([string]$Message) $failures.Add($Message) | Out-Null }

try {
    Import-Module $modulePath -Force -WarningAction SilentlyContinue

    $profiles = if ($Profile) { @($Profile) } else { @(Get-ProfileName) }

    $all = @()
    foreach ($name in $profiles) {
        $plan = @(Get-TweakPlan -ProfileName $name)
        $all += $plan

        $expected = @(Get-ProfileTweak -ProfileName $name)
        if ($plan.Count -ne $expected.Count) {
            Add-Failure ("{0}: plan has {1} entries, profile lists {2} tweaks" -f $name, $plan.Count, $expected.Count)
        }

        $unknown = @($plan | Where-Object { $_.Kind -eq 'Unknown' })
        foreach ($u in $unknown) {
            Add-Failure ("{0}: '{1}' has no declared intent (Kind Unknown) - the preview would hide it" -f $name, $u.Tweak)
        }

        $undeclared = @($plan | Where-Object { -not $_.Declared })
        if ($undeclared.Count -gt 0) {
            Add-Failure ("{0}: {1} entries are not Declared" -f $name, $undeclared.Count)
        }

        $emptyTarget = @($plan | Where-Object { [string]::IsNullOrWhiteSpace($_.Target) })
        if ($emptyTarget.Count -gt 0) {
            Add-Failure ("{0}: {1} entries have an empty Target" -f $name, $emptyTarget.Count)
        }

        $noChanges = @($plan | Where-Object { @($_.Changes).Count -eq 0 })
        if ($noChanges.Count -gt 0) {
            Add-Failure ("{0}: {1} entries describe no change" -f $name, $noChanges.Count)
        }

        # Determinism: the same call twice must serialise identically, or the
        # preview is not a statement about the catalogue but about iteration order.
        $first  = ($plan | ConvertTo-Json -Depth 5 -Compress)
        $second = (@(Get-TweakPlan -ProfileName $name) | ConvertTo-Json -Depth 5 -Compress)
        if ($first -ne $second) {
            Add-Failure ("{0}: two calls returned different plans" -f $name)
        }
    }

    # Every profile's tweaks must be a subset of the union the catalogue can
    # explain - a tweak listed twice is fine, one listed nowhere is not.
    $declaredTweaks = @($all | Where-Object { $_.Declared } | ForEach-Object { $_.Tweak } | Sort-Object -Unique)
    $listedTweaks   = @($all | ForEach-Object { $_.Tweak } | Sort-Object -Unique)
    $missing = @($listedTweaks | Where-Object { $declaredTweaks -notcontains $_ })
    foreach ($m in $missing) { Add-Failure "tweak '$m' appears in a profile but the catalogue cannot explain it" }

    # The proof that this is a dry run: nothing was written.
    if (Test-Path $probeRoot) {
        Add-Failure "the preview created $probeRoot - a dry run must write nothing"
    }
    $logDir = Join-Path $probeRoot 'logs'
    if (Test-Path $logDir) { Add-Failure "the preview created a log directory" }

    if (-not $Check) {
        if ($Json) {
            $all | ConvertTo-Json -Depth 5
        } else {
            foreach ($name in $profiles) {
                $plan = @($all | Where-Object { $_.Profile -eq $name })
                Write-Host ''
                Write-Host ("== {0} ({1} tweaks)" -f $name, $plan.Count) -ForegroundColor Cyan
                foreach ($entry in $plan) {
                    Write-Host ("   {0,-40} {1,-14} {2}" -f $entry.Tweak, $entry.Kind, $entry.Target)
                    foreach ($change in @($entry.Changes)) {
                        Write-Host ("   {0,-40} {1,-14}   -> {2}" -f '', '', $change) -ForegroundColor DarkGray
                    }
                }
            }
        }
    }

    if ($failures.Count -gt 0) {
        if (-not $Check) { Write-Host '' }
        foreach ($f in $failures) { Write-Host ("FAIL " + $f) -ForegroundColor Red }
        Write-Host ("dry-run check: {0} failure(s) across {1} profile(s)" -f $failures.Count, $profiles.Count) -ForegroundColor Red
        exit 1
    }

    if ($Check) {
        Write-Host ("dry-run check: OK - {0} profiles, {1} plan entries, {2} distinct tweaks, nothing written" -f `
            $profiles.Count, $all.Count, $listedTweaks.Count)
    } else {
        Write-Host ''
        Write-Host ("dry-run: {0} profiles, {1} plan entries, nothing written" -f $profiles.Count, $all.Count) -ForegroundColor Green
    }
    exit 0
}
finally {
    Remove-Module UWO -Force -ErrorAction SilentlyContinue
    Remove-Item Env:\UWO_LOG_ROOT -ErrorAction SilentlyContinue
}

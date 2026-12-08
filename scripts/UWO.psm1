#Requires -Version 5.1
<#
    UWO.psm1
    ---------------------
    Shared engine for Ultimate Windows Optimizer, packaged as a PowerShell
    module. Every Optimize-*.ps1 profile script, and the utility scripts,
    import this module (Common-Functions.ps1 remains as a thin backward
    compatibility shim). It provides:

      - Admin / environment checks
      - Logging
      - Registry value backup + safe-set + restore  (real rollback, not cosmetic)
      - Windows service backup + safe-set + restore
      - Backup-file retention/pruning
      - A system snapshot function used by Performance-Monitor / Compare-Results
      - A tweak catalog + generic profile runner, so every optimization
        profile is a genuinely different, explicit list of tweaks rather
        than a copy-pasted script with a different label.
      - The tweak/profile catalog itself, exposed through accessor functions
        so profile and utility scripts share a single source of truth.

    Nothing in this file requires internet access. Nothing in this file
    is destructive without first writing a JSON backup record that
    Undo-All-Changes.ps1 can read to restore the exact previous state.

    v6.2.0 notes:
      - The log/backup/snapshot directories are now created lazily, the first
        time something is actually written, instead of at import time. A
        read-only utility (or a -WhatIf preview) no longer touches the disk.
      - Services, power plans and hibernation are now idempotent and
        de-duplicated on undo, exactly like registry values (see
        Set-ServiceStateSafe, the PowerPlan* tweaks and
        Select-BackupRecordsToRestore).
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# $env:UWO_LOG_ROOT lets tests (and advanced users) redirect logs/backups/
# snapshots away from the real %USERPROFILE%\OptimizationLogs tree.
$Script:UserProfileDir = if ($env:UWO_LOG_ROOT) { $env:UWO_LOG_ROOT }
                         elseif ($env:USERPROFILE) { Join-Path $env:USERPROFILE 'OptimizationLogs' }
                         else { Join-Path $HOME 'OptimizationLogs' }

$Script:RootLogDir     = $Script:UserProfileDir
$Script:BackupDir      = Join-Path $Script:RootLogDir 'Backups'
$Script:SnapshotDir    = Join-Path $Script:RootLogDir 'Snapshots'
$Script:BackupArchiveDir = Join-Path $Script:BackupDir 'restored'

# Directories are created on first write, not at import time (see
# Ensure-Directory), so importing the module has no filesystem side effects.

function Get-UwoLogDirectory      { return $Script:RootLogDir }
function Get-UwoBackupDirectory   { return $Script:BackupDir }
function Get-UwoBackupArchiveDirectory { return $Script:BackupArchiveDir }
function Get-UwoSnapshotDirectory { return $Script:SnapshotDir }

# ---------------------------------------------------------------------------
# Environment checks
# ---------------------------------------------------------------------------

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-Admin {
    if (-not (Test-IsAdmin)) {
        Write-Host "[ERROR] This script must be run from an elevated (Administrator) PowerShell session." -ForegroundColor Red
        Write-Host "Right-click the launcher .bat file and choose 'Run as administrator', or run PowerShell as Administrator." -ForegroundColor Yellow
        exit 1
    }
}

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

function Ensure-Directory {
    # Creates a directory only when it is about to be written to, so simply
    # importing the module (or running a read-only utility) leaves no trace.
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path $Path)) { New-Item -Path $Path -ItemType Directory -Force | Out-Null }
}

function New-LogFile {
    param([Parameter(Mandatory)][string]$Name)
    Ensure-Directory -Path $Script:RootLogDir
    $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $path = Join-Path $Script:RootLogDir "$Name`_$timestamp.log"
    New-Item -Path $path -ItemType File -Force | Out-Null
    return $path
}

function Write-Log {
    param(
        [Parameter(Mandatory)][string]$Message,
        [Parameter(Mandatory)][string]$LogFile,
        [ValidateSet('INFO','WARN','ERROR','OK')][string]$Level = 'INFO'
    )
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [$Level] $Message"
    Add-Content -Path $LogFile -Value $line
    switch ($Level) {
        'OK'    { Write-Host $Message -ForegroundColor Green }
        'WARN'  { Write-Host $Message -ForegroundColor Yellow }
        'ERROR' { Write-Host $Message -ForegroundColor Red }
        default { Write-Host $Message }
    }
}

# ---------------------------------------------------------------------------
# Backup file handling (JSON, one file per script run)
# ---------------------------------------------------------------------------

function New-BackupFile {
    param([Parameter(Mandatory)][string]$Name)
    Ensure-Directory -Path $Script:BackupDir
    $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $path = Join-Path $Script:BackupDir "$Name`_$timestamp.json"
    # Write a literal '[]' so the file is a valid empty JSON array.
    # (Piping @() to ConvertTo-Json produces no output on PowerShell 5.1,
    #  which left the file empty and broke every downstream reader.)
    Set-Content -Path $path -Value '[]' -Encoding UTF8
    return $path
}

function Remove-OldBackupFile {
    <#
        Prunes accumulated backup JSON files. A file is pruned only when it is
        BOTH older than -MaxAgeDays AND outside the newest -KeepCount files in
        its directory, so a conservative default never removes recent history.

        Un-restored (pending) backups in the Backups root are left alone unless
        -IncludePending is specified: they are the only way to undo changes that
        have not been undone yet. Backups already processed by
        Undo-All-Changes.ps1 (moved to the 'restored' subfolder) are pruned by
        default. Everything pruned is logged.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][string]$LogFile,
        [ValidateRange(0, 10000)][int]$KeepCount = 20,
        [ValidateRange(1, 36500)][int]$MaxAgeDays = 30,
        [switch]$IncludePending
    )

    $cutoff = (Get-Date).AddDays(-$MaxAgeDays)
    $targets = @(
        [pscustomobject]@{ Directory = $Script:BackupArchiveDir; Label = 'restored (already undone)' }
    )
    if ($IncludePending) {
        $targets += [pscustomobject]@{ Directory = $Script:BackupDir; Label = 'pending (not yet undone)' }
    }

    $prunedCount = 0
    foreach ($target in $targets) {
        if (-not (Test-Path $target.Directory)) { continue }
        $files = @(Get-ChildItem -Path $target.Directory -Filter '*.json' -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending)
        if ($files.Count -le $KeepCount) {
            Write-Log -Message "Retention: $($files.Count) $($target.Label) backup file(s) - within the keep-last-$KeepCount limit, nothing pruned." -LogFile $LogFile -Level INFO
            continue
        }
        $candidates = @($files | Select-Object -Skip $KeepCount | Where-Object { $_.LastWriteTime -lt $cutoff })
        foreach ($file in $candidates) {
            if ($PSCmdlet.ShouldProcess($file.FullName, 'Remove backup file')) {
                Remove-Item -Path $file.FullName -Force
                Write-Log -Message "Retention: pruned $($target.Label) backup '$($file.Name)' (last written $($file.LastWriteTime))" -LogFile $LogFile -Level OK
            } else {
                Write-Log -Message "Retention: would prune $($target.Label) backup '$($file.Name)' (last written $($file.LastWriteTime))" -LogFile $LogFile -Level INFO
            }
            $prunedCount++
        }
        $keptOld = @($files | Select-Object -Skip $KeepCount | Where-Object { $_.LastWriteTime -ge $cutoff }).Count
        if ($keptOld -gt 0) {
            Write-Log -Message "Retention: kept $keptOld $($target.Label) backup file(s) newer than $MaxAgeDays day(s)." -LogFile $LogFile -Level INFO
        }
    }

    if (-not $IncludePending) {
        Write-Log -Message 'Retention: pending (not yet undone) backups were left untouched - re-run with -IncludePending to prune those too.' -LogFile $LogFile -Level INFO
    }
    return $prunedCount
}

function Get-RecordProperty {
    # Backup records are read back as PSCustomObjects and older files may not
    # contain newer fields, so every read goes through this helper (referencing
    # a missing property directly is an error under Set-StrictMode).
    param(
        [Parameter(Mandatory)]$Record,
        [Parameter(Mandatory)][string]$Name,
        $Default = $null
    )
    if ($null -eq $Record) { return $Default }
    if ($Record -is [hashtable]) {
        if ($Record.ContainsKey($Name)) { return $Record[$Name] }
        return $Default
    }
    $prop = $Record.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $Default }
    return $prop.Value
}

function Test-IsBackupRecord {
    # True only for an actual backup record: a deserialized JSON object that
    # carries a Type field.
    #
    # Windows PowerShell 5.1's ConvertFrom-Json turns an empty JSON array '[]'
    # into an EMPTY ARRAY OBJECT rather than nothing, and a plain
    # `$null -ne $_` filter does not remove it. It therefore survived every
    # read and was re-serialized as a phantom leading entry, which polluted
    # real backup files and made every registry test count one record too many.
    # Checking for the Type property drops the empty-array artifact, a bare
    # $null, and anything else that is not a record, in one place.
    param($Item)
    if ($null -eq $Item) { return $false }
    if ($Item -is [hashtable]) { return $Item.ContainsKey('Type') }
    return ($null -ne $Item.PSObject.Properties['Type'])
}

function ConvertFrom-BackupJson {
    # Converts the text of a backup file into a flat list of record objects.
    #
    # Windows PowerShell 5.1's ConvertFrom-Json writes a JSON array to the
    # pipeline as a SINGLE object (the array itself) rather than enumerating
    # it. So `@(ConvertFrom-Json '[{...}]')` yields one element that is an
    # Object[] - not the record - and `[]` yields one element that is an empty
    # Object[]. Flattening one level here is what makes the records usable, and
    # is why a naive `$null -ne $_` filter never worked.
    param([AllowNull()][AllowEmptyString()][string]$Json)

    $out = @()
    if ([string]::IsNullOrWhiteSpace($Json)) { return $out }

    $parsed = ConvertFrom-Json -InputObject $Json
    if ($null -eq $parsed) { return $out }

    if ($parsed -is [System.Array]) { $items = $parsed } else { $items = @($parsed) }
    foreach ($item in $items) {
        if ($item -is [System.Array]) {
            foreach ($inner in $item) { if (Test-IsBackupRecord $inner) { $out += $inner } }
        } elseif (Test-IsBackupRecord $item) {
            $out += $item
        }
    }
    return $out
}

function Add-BackupRecord {
    param(
        [Parameter(Mandatory)][string]$BackupFile,
        [Parameter(Mandatory)][hashtable]$Record
    )
    # Read defensively - an empty or corrupted file should never crash the run.
    $records = @()
    try {
        if (Test-Path $BackupFile) {
            $raw = Get-Content -Path $BackupFile -Raw
            $records = @(ConvertFrom-BackupJson -Json $raw)
        }
    } catch {
        Write-Warning "Backup file '$BackupFile' was unreadable ($($_.Exception.Message)); starting a fresh record list."
        $records = @()
    }
    $records += [pscustomobject]$Record
    # -InputObject keeps a one-record file a JSON array ([{...}]) instead of
    # letting the pipeline unroll it into a bare object ({...}), and guarantees
    # the file is never written empty.
    $json = ConvertTo-Json -InputObject @($records) -Depth 5
    Set-Content -Path $BackupFile -Value $json -Encoding UTF8
}

# ---------------------------------------------------------------------------
# Registry: safe set (backs up the previous value first) + restore
# ---------------------------------------------------------------------------

function ConvertTo-ComparableRegistryValue {
    # Normalizes a registry value so a stored value and a desired value can be
    # compared regardless of how PowerShell surfaces them (a DWord written as
    # 0xffffffff reads back as -1, MultiString/Binary read back as arrays).
    param($Value, [Parameter(Mandatory)][string]$Type)
    if ($null -eq $Value) { return $null }
    switch ($Type) {
        'DWord'  { try { return [uint32](([int64]$Value) -band 0xFFFFFFFFL) } catch { return $null } }
        'QWord'  { try { return [int64]$Value } catch { return $null } }
        'Binary' { return (@($Value) | ForEach-Object { [string][int]$_ }) -join ',' }
        'MultiString' { return (@($Value) | ForEach-Object { [string]$_ }) -join "`0" }
        default  { return [string]$Value }
    }
}

function Test-RegistryValueMatch {
    param($CurrentValue, $DesiredValue, [Parameter(Mandatory)][string]$Type)
    $current = ConvertTo-ComparableRegistryValue -Value $CurrentValue -Type $Type
    $desired = ConvertTo-ComparableRegistryValue -Value $DesiredValue -Type $Type
    if ($null -eq $current -or $null -eq $desired) { return $false }
    return ($current -eq $desired)
}

function Test-RegistryKeyEmpty {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path $Path)) { return $false }
    $key = Get-Item -Path $Path
    return ($key.SubKeyCount -eq 0 -and $key.ValueCount -eq 0)
}

function Set-RegistryValueSafe {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)]$Value,
        [ValidateSet('DWord','String','QWord','Binary','MultiString','ExpandString')][string]$Type = 'DWord',
        [Parameter(Mandatory)][string]$LogFile,
        [Parameter(Mandatory)][string]$BackupFile
    )
    $keyCreated = $false
    try {
        $existed = $false
        $originalValue = $null
        if (Test-Path $Path) {
            $prop = Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue
            if ($null -ne $prop -and ($prop.PSObject.Properties.Name -contains $Name)) {
                $existed = $true
                $originalValue = $prop.$Name
            }
        }

        # Idempotency: if the value is already what we would write, change
        # nothing and record nothing. Otherwise a second run of the same
        # profile would store the already-tweaked value as the "original".
        if ($existed -and (Test-RegistryValueMatch -CurrentValue $originalValue -DesiredValue $Value -Type $Type)) {
            Write-Log -Message "$Path\$Name is already set to $Value - skipped (no backup record written)" -LogFile $LogFile -Level INFO
            return $true
        }

        if (-not (Test-Path $Path)) {
            New-Item -Path $Path -Force | Out-Null
            $keyCreated = $true
        }

        # The backup record is written only after the value has actually been
        # set, so a failed write cannot leave a phantom record behind for
        # Undo-All-Changes.ps1 to "restore".
        New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType $Type -Force | Out-Null
        Add-BackupRecord -BackupFile $BackupFile -Record @{
            Type          = 'Registry'
            Path          = $Path
            Name          = $Name
            Existed       = $existed
            OriginalValue = $originalValue
            ValueType     = $Type
            KeyCreated    = $keyCreated
        }

        Write-Log -Message "Set $Path\$Name = $Value" -LogFile $LogFile -Level INFO
        return $true
    } catch {
        Write-Log -Message "FAILED to set $Path\$Name : $($_.Exception.Message)" -LogFile $LogFile -Level ERROR
        if ($keyCreated) {
            try {
                if (Test-RegistryKeyEmpty -Path $Path) {
                    Remove-Item -Path $Path -Force
                    Write-Log -Message "Removed registry key $Path that was created for the failed write" -LogFile $LogFile -Level INFO
                }
            } catch {
                Write-Log -Message "Could not remove registry key $Path after a failed write: $($_.Exception.Message)" -LogFile $LogFile -Level WARN
            }
        }
        return $false
    }
}

function Restore-RegistryBackupRecord {
    <#
        Restores one registry value and PROVES it landed.

        A write that returned without error is not evidence that the key now
        holds what was recorded: a policy, a redirected key or a type coercion
        can leave something else in place. Every value is therefore read back and
        compared, and a mismatch throws - the caller counts it as failed rather
        than reporting "restored". Errors are no longer swallowed here for the
        same reason: a swallowed failure used to be counted as a success by
        Undo-All-Changes.ps1.
    #>
    param(
        [Parameter(Mandatory)]$Record,
        [Parameter(Mandatory)][string]$LogFile
    )
    if ($Record.Existed) {
        New-ItemProperty -Path $Record.Path -Name $Record.Name -Value $Record.OriginalValue -PropertyType $Record.ValueType -Force | Out-Null
        $now = (Get-ItemProperty -Path $Record.Path -Name $Record.Name -ErrorAction Stop).$($Record.Name)
        if ([string]$now -ne [string]$Record.OriginalValue) {
            throw "restored value does not match: '$now', expected '$($Record.OriginalValue)'"
        }
        Write-Log -Message "Restored $($Record.Path)\$($Record.Name) to original value ($($Record.OriginalValue)) - read back and verified" -LogFile $LogFile -Level OK
    } else {
        if (Test-Path $Record.Path) {
            Remove-ItemProperty -Path $Record.Path -Name $Record.Name -ErrorAction SilentlyContinue
            if ($null -ne (Get-ItemProperty -Path $Record.Path -Name $Record.Name -ErrorAction SilentlyContinue)) {
                throw "value is still present after removal"
            }
            Write-Log -Message "Removed $($Record.Path)\$($Record.Name) (did not exist before optimization) - read back and verified" -LogFile $LogFile -Level OK

            # The key itself was created by this toolkit: remove it too,
            # but only if nothing else was added to it in the meantime.
            if ((Get-RecordProperty -Record $Record -Name 'KeyCreated' -Default $false) -and (Test-RegistryKeyEmpty -Path $Record.Path)) {
                Remove-Item -Path $Record.Path -Force
                Write-Log -Message "Removed registry key $($Record.Path) (created by this toolkit and now empty)" -LogFile $LogFile -Level OK
            }
        }
    }
}

# ---------------------------------------------------------------------------
# Services: safe set (backs up previous StartupType) + restore
# ---------------------------------------------------------------------------

function ConvertTo-CimFilterLiteral {
    # Escapes a value for use inside a single-quoted WQL string literal.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)
    # In a -replace replacement string a backslash is literal (only '$' is
    # special), so '\\' produces the doubled backslash WQL expects.
    return ($Value -replace '\\', '\\' -replace "'", "\'")
}

function Get-ServiceStartMode {
    # Returns the Win32_Service-style start mode ('Auto'/'Manual'/'Disabled'/
    # 'Boot'/'System') for a ServiceController, preferring the object we
    # already have over a second, string-interpolated CIM query.
    param([Parameter(Mandatory)]$Service)
    $startType = Get-RecordProperty -Record $Service -Name 'StartType'
    if ($startType) {
        switch ([string]$startType) {
            'Automatic'  { return 'Auto' }
            'Boot'       { return 'Boot' }
            'System'     { return 'System' }
            'Manual'     { return 'Manual' }
            'Disabled'   { return 'Disabled' }
            default      { return [string]$startType }
        }
    }
    # PowerShell versions without ServiceController.StartType: fall back to CIM
    # with a safely escaped filter.
    $filter = "Name='{0}'" -f (ConvertTo-CimFilterLiteral -Value $Service.Name)
    $wmiSvc = Get-CimInstance -ClassName Win32_Service -Filter $filter
    return $wmiSvc.StartMode
}

function Set-ServiceStateSafe {
    param(
        [Parameter(Mandatory)][string]$ServiceName,
        [ValidateSet('Automatic','Manual','Disabled')][string]$StartupType,
        [switch]$StopNow,
        [Parameter(Mandatory)][string]$LogFile,
        [Parameter(Mandatory)][string]$BackupFile
    )
    try {
        $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
        if (-not $svc) {
            Write-Log -Message "Service '$ServiceName' not found on this system - skipped" -LogFile $LogFile -Level WARN
            return $false
        }

        $currentStartMode = Get-ServiceStartMode -Service $svc   # Auto / Manual / Disabled / Boot / System
        $targetStartMode  = switch ($StartupType) {
            'Automatic' { 'Auto' }
            'Manual'    { 'Manual' }
            'Disabled'  { 'Disabled' }
        }

        # Idempotency, matching Set-RegistryValueSafe: if the service is already
        # in the desired start mode, change nothing and record nothing, so a
        # second run of the same profile cannot store the already-tweaked mode
        # as the "original" (which would corrupt undo).
        if ($currentStartMode -eq $targetStartMode) {
            Write-Log -Message "Service '$ServiceName' is already set to $targetStartMode - skipped (no backup record written)" -LogFile $LogFile -Level INFO
            return $true
        }

        $originalStatus = $svc.Status

        Set-Service -Name $ServiceName -StartupType $StartupType
        if ($StopNow -and $svc.Status -eq 'Running') {
            Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
        }

        # The backup record is written only after the change actually
        # succeeded, the same guarantee the registry path gives.
        Add-BackupRecord -BackupFile $BackupFile -Record @{
            Type               = 'Service'
            ServiceName        = $ServiceName
            OriginalStartMode  = $currentStartMode
            OriginalStatus     = $originalStatus.ToString()
        }

        Write-Log -Message "Service '$ServiceName' set to $StartupType (was $currentStartMode)" -LogFile $LogFile -Level INFO
        return $true
    } catch {
        Write-Log -Message "FAILED to change service '$ServiceName' : $($_.Exception.Message)" -LogFile $LogFile -Level ERROR
        return $false
    }
}

function Get-PowerSchemeGuid {
    # Extracts the scheme GUID from 'powercfg /getactivescheme' output. Doing
    # this at CAPTURE time keeps undo independent of the machine's locale.
    param([AllowNull()][AllowEmptyString()][string]$SchemeOutput)
    if ([string]::IsNullOrWhiteSpace($SchemeOutput)) { return $null }
    $match = [regex]::Match($SchemeOutput, '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})')
    if ($match.Success) { return $match.Groups[1].Value }
    return $null
}

# Well-known power-scheme alias GUIDs (locale-independent identifiers for the
# standard Windows plans), used for idempotency checks.
$Script:PowerSchemeGuids = @{
    'SCHEME_BALANCED' = '381b4222-f694-41f0-9685-ff5bb260df2e'
    'SCHEME_MIN'      = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'   # High Performance
    'SCHEME_MAX'      = 'a1841308-3541-4fab-bc81-f71556f20b4a'   # Power Saver
}

function Get-ActivePowerSchemeGuid {
    # Returns the GUID of the active power scheme, or $null if it cannot be read.
    try {
        $raw = (powercfg.exe /getactivescheme) -join ''
        return Get-PowerSchemeGuid -SchemeOutput $raw
    } catch {
        return $null
    }
}

function Select-BackupRecordsToRestore {
    <#
        Takes every backup record across all backup files in OLDEST-FIRST order
        and removes duplicate records for the same logical target, keeping the
        earliest one. Without this, a second run of the same profile - which
        would have recorded the already-tweaked state as "original" - could
        override the true pre-toolkit baseline during undo.

        De-duplication keys (earliest record per key wins):
          Registry    -> Path\Name
          Service     -> ServiceName
          PowerPlan   -> a single constant key (there is only one active plan)
          Hibernation -> a single constant key (there is only one hibernation state)
        Any other record type is never de-duplicated.
    #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Records)

    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $kept = @()
    foreach ($record in $Records) {
        if ($null -eq $record) { continue }
        $type = Get-RecordProperty -Record $record -Name 'Type'
        $key = $null
        switch ($type) {
            'Registry'    { $key = 'R|{0}\{1}' -f (Get-RecordProperty -Record $record -Name 'Path'), (Get-RecordProperty -Record $record -Name 'Name') }
            'Service'     { $key = 'S|{0}' -f (Get-RecordProperty -Record $record -Name 'ServiceName') }
            'PowerPlan'   { $key = 'P|active' }
            'Hibernation' { $key = 'H|state' }
            'ScheduledTask' {
                $key = 'T|{0}{1}' -f (Get-RecordProperty -Record $record -Name 'TaskPath'), (Get-RecordProperty -Record $record -Name 'TaskName')
            }
        }
        if ($key -and -not $seen.Add($key)) { continue }
        $kept += $record
    }
    return $kept
}

function Invoke-NativeCommand {
    # Wrapper that runs a native exe and throws on a non-zero exit code.
    # PowerShell's `&` operator does NOT throw on native-command failures -
    # without this, tweaks like DisableHibernation / PowerPlan* would silently
    # record a backup even when the underlying powercfg call failed.
    param(
        [Parameter(Mandatory)][string]$ExePath,
        [string[]]$Arguments = @()
    )
    & $ExePath @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$ExePath exited with code $LASTEXITCODE"
    }
}

function Restore-ServiceBackupRecord {
    param(
        [Parameter(Mandatory)]$Record,
        [Parameter(Mandatory)][string]$LogFile
    )
    try {
        # Win32_Service StartMode can be: Boot, System, Auto, Manual, Disabled.
        # Set-Service -StartupType only accepts Automatic/Manual/Disabled/Automatic (Delayed Start).
        # For Boot/System services (kernel drivers, etc.), Set-Service cannot restore the original
        # start mode, so we log a clear warning and skip rather than silently downgrading to Manual.
        $startupTypeMap = @{ 'Auto' = 'Automatic'; 'Manual' = 'Manual'; 'Disabled' = 'Disabled' }
        $mapped = $startupTypeMap[$Record.OriginalStartMode]
        if (-not $mapped) {
            Write-Log -Message "Service '$($Record.ServiceName)' original start mode was '$($Record.OriginalStartMode)' (Boot/System) - cannot be restored via Set-Service. Skipping startup-type restore; please verify manually." -LogFile $LogFile -Level WARN
            return
        }
        Set-Service -Name $Record.ServiceName -StartupType $mapped -ErrorAction SilentlyContinue
        if ($Record.OriginalStatus -eq 'Running') {
            Start-Service -Name $Record.ServiceName -ErrorAction SilentlyContinue
        }
        Write-Log -Message "Restored service '$($Record.ServiceName)' to $mapped (was $($Record.OriginalStatus))" -LogFile $LogFile -Level OK
    } catch {
        Write-Log -Message "FAILED to restore service '$($Record.ServiceName)' : $($_.Exception.Message)" -LogFile $LogFile -Level ERROR
    }
}

# ---------------------------------------------------------------------------
# Scheduled tasks: safe set (backs up the previous state) + restore
# ---------------------------------------------------------------------------

function Set-ScheduledTaskStateSafe {
    # Disables/enables a single scheduled task, backing up its previous state
    # first. This is the one capability every serious debloater has and this
    # toolkit lacked: the telemetry/CEIP jobs live in Task Scheduler, not in a
    # service or a registry value. Kept reversible like everything else.
    param(
        [Parameter(Mandatory)][string]$TaskPath,
        [Parameter(Mandatory)][string]$TaskName,
        [ValidateSet('Disabled','Enabled')][string]$State = 'Disabled',
        [Parameter(Mandatory)][string]$LogFile,
        [Parameter(Mandatory)][string]$BackupFile
    )
    try {
        $task = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
        if (-not $task) {
            # A task that is not present cannot run, so there is nothing to do.
            Write-Log -Message "Scheduled task '$TaskPath$TaskName' not present - skipped" -LogFile $LogFile -Level INFO
            return $true
        }

        $currentState = [string]$task.State
        if ($currentState -eq $State) {
            Write-Log -Message "Scheduled task '$TaskName' is already $State - skipped (no backup record written)" -LogFile $LogFile -Level INFO
            return $true
        }

        if ($State -eq 'Disabled') {
            Disable-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction Stop | Out-Null
        } else {
            Enable-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction Stop | Out-Null
        }

        # Record only after the change succeeded, like the registry/service paths.
        Add-BackupRecord -BackupFile $BackupFile -Record @{
            Type          = 'ScheduledTask'
            TaskPath      = $TaskPath
            TaskName      = $TaskName
            OriginalState = $currentState
        }

        Write-Log -Message "Scheduled task '$TaskName' set to $State (was $currentState)" -LogFile $LogFile -Level INFO
        return $true
    } catch {
        Write-Log -Message "FAILED to set scheduled task '$TaskName' to $State : $($_.Exception.Message)" -LogFile $LogFile -Level ERROR
        return $false
    }
}

function Restore-ScheduledTaskBackupRecord {
    param(
        [Parameter(Mandatory)]$Record,
        [Parameter(Mandatory)][string]$LogFile
    )
    try {
        $task = Get-ScheduledTask -TaskPath $Record.TaskPath -TaskName $Record.TaskName -ErrorAction SilentlyContinue
        if (-not $task) {
            Write-Log -Message "Scheduled task '$($Record.TaskName)' no longer exists - nothing to restore" -LogFile $LogFile -Level WARN
            return
        }
        if ($Record.OriginalState -eq 'Disabled') {
            Disable-ScheduledTask -TaskPath $Record.TaskPath -TaskName $Record.TaskName -ErrorAction Stop | Out-Null
        } else {
            Enable-ScheduledTask -TaskPath $Record.TaskPath -TaskName $Record.TaskName -ErrorAction Stop | Out-Null
            # Re-enabling does not restart a task that was mid-run when it was
            # disabled, so put it back to work as well.
            if ($Record.OriginalState -eq 'Running') {
                Start-ScheduledTask -TaskPath $Record.TaskPath -TaskName $Record.TaskName -ErrorAction Stop
            }
        }
        Write-Log -Message "Restored scheduled task '$($Record.TaskName)' to $($Record.OriginalState)" -LogFile $LogFile -Level OK
    } catch {
        Write-Log -Message "FAILED to restore scheduled task '$($Record.TaskName)' : $($_.Exception.Message)" -LogFile $LogFile -Level ERROR
    }
}

# ---------------------------------------------------------------------------
# System snapshot (used by Performance-Monitor.ps1 and Compare-Results.ps1)
# ---------------------------------------------------------------------------

function Get-SystemSnapshot {
    param([string]$Label = 'Snapshot')

    $os      = Get-CimInstance -ClassName Win32_OperatingSystem
    $cpu     = Get-CimInstance -ClassName Win32_Processor | Select-Object -First 1
    $disk    = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$($env:SystemDrive)'"
    $uptime  = (Get-Date) - $os.LastBootUpTime

    # Locale-independent CPU sample. Get-Counter's path is localized
    # ("Prozessor", "Processeur", ...), so it throws on a non-English Windows;
    # the CIM formatted performance class gives the same kind of value without a
    # localized path.
    $cpuSample = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -ErrorAction SilentlyContinue
    $cpuLoad = if ($cpuSample) { [double]$cpuSample.PercentProcessorTime } else { 0 }

    $totalRamMB = [math]::Round($os.TotalVisibleMemorySize / 1KB, 0)
    $freeRamMB  = [math]::Round($os.FreePhysicalMemory / 1KB, 0)
    $usedRamMB  = $totalRamMB - $freeRamMB

    $topProcesses = Get-Process | Sort-Object CPU -Descending | Select-Object -First 5 -Property Name,
        @{N='CPU_s';E={[math]::Round($_.CPU,1)}},
        @{N='WorkingSetMB';E={[math]::Round($_.WorkingSet64/1MB,1)}}

    [pscustomobject]@{
        Label            = $Label
        Timestamp        = Get-Date -Format 'o'
        OSBuild          = $os.BuildNumber
        CPUName          = $cpu.Name
        CPULoadPercent   = [math]::Round($cpuLoad, 1)
        TotalRamMB       = $totalRamMB
        UsedRamMB        = $usedRamMB
        FreeRamMB        = $freeRamMB
        SystemDriveFreeGB = [math]::Round($disk.FreeSpace / 1GB, 2)
        SystemDriveSizeGB = [math]::Round($disk.Size / 1GB, 2)
        UptimeHours      = [math]::Round($uptime.TotalHours, 2)
        TopProcesses     = $topProcesses
    }
}

function Save-SystemSnapshot {
    param([Parameter(Mandatory)][string]$Label)
    Ensure-Directory -Path $Script:SnapshotDir
    $snapshot = Get-SystemSnapshot -Label $Label
    $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $safeLabel = ($Label -replace '[^a-zA-Z0-9_-]', '_')
    $path = Join-Path $Script:SnapshotDir "$safeLabel`_$timestamp.json"
    $snapshot | ConvertTo-Json -Depth 5 | Set-Content -Path $path
    return $path
}

# ---------------------------------------------------------------------------
# Tweak catalog
# Each tweak is a real, independent, documented change. Profiles reference
# tweaks by key. This is what makes each optimization profile genuinely
# different from the others (unlike v5.1, where every profile secretly
# ran the same four tweaks under a different label).
# ---------------------------------------------------------------------------

# USB selective suspend lives inside the ACTIVE power scheme, under the USB
# settings subgroup. These GUIDs are the documented Windows identifiers.
$Script:UsbSubgroupGuid        = '2a737441-1930-4402-8d77-b2bebba308a3'
$Script:UsbSuspendSettingGuid  = '48e6b7a6-50f5-4782-a5d4-53bb8f07e226'

# Telemetry / CEIP scheduled tasks that every serious debloater disables. These
# are the canonical ones (Application Experience, CEIP, Autochk, Disk Diagnostic,
# Feedback/Siuf, Windows Error Reporting). Missing tasks are skipped.
$Script:TelemetryTasks = @(
    @{ Path = '\Microsoft\Windows\Application Experience\';              Name = 'Microsoft Compatibility Appraiser' }
    @{ Path = '\Microsoft\Windows\Application Experience\';              Name = 'ProgramDataUpdater' }
    @{ Path = '\Microsoft\Windows\Application Experience\';              Name = 'StartupAppTask' }
    @{ Path = '\Microsoft\Windows\Autochk\';                             Name = 'Proxy' }
    @{ Path = '\Microsoft\Windows\Customer Experience Improvement Program\'; Name = 'Consolidator' }
    @{ Path = '\Microsoft\Windows\Customer Experience Improvement Program\'; Name = 'UsbCeip' }
    @{ Path = '\Microsoft\Windows\DiskDiagnostic\';                      Name = 'Microsoft-Windows-DiskDiagnosticDataCollector' }
    @{ Path = '\Microsoft\Windows\Feedback\Siuf\';                      Name = 'DmClient' }
    @{ Path = '\Microsoft\Windows\Feedback\Siuf\';                      Name = 'DmClientOnScenarioDownload' }
    @{ Path = '\Microsoft\Windows\Windows Error Reporting\';              Name = 'QueueReporting' }
)

function Get-UsbSelectiveSuspendKey {
    # Builds the registry path of the USB selective-suspend setting for a given
    # power-scheme GUID, so both the tweak and its verification share one source.
    param([Parameter(Mandatory)][string]$SchemeGuid)
    return "HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes\$SchemeGuid\$($Script:UsbSubgroupGuid)\$($Script:UsbSuspendSettingGuid)"
}

function Invoke-Tweak {
    param(
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][string]$LogFile,
        [Parameter(Mandatory)][string]$BackupFile
    )

    switch ($Key) {

        'DisableHibernation' {
            # Removes hibernation (frees disk space equal to RAM size); NOT applied to laptop profile.
            # State-aware: if hibernation is already off, nothing is changed and nothing is recorded.
            try {
                $powerKey  = 'HKLM:\SYSTEM\CurrentControlSet\Control\Power'
                $hiberProp = Get-ItemProperty -Path $powerKey -Name 'HibernateEnabled' -ErrorAction SilentlyContinue
                $wasEnabled = ($null -ne $hiberProp) -and ([int]$hiberProp.HibernateEnabled -eq 1)

                if (-not $wasEnabled) {
                    Write-Log -Message 'Hibernation is already disabled (or not enabled) - skipped (no backup record written)' -LogFile $LogFile -Level INFO
                    return $true
                }

                Invoke-NativeCommand -ExePath 'powercfg.exe' -Arguments '/hibernate','off'
                Write-Log -Message 'Hibernation disabled via powercfg (frees disk space equal to RAM size)' -LogFile $LogFile -Level OK
                Add-BackupRecord -BackupFile $BackupFile -Record @{ Type = 'Hibernation'; OriginalState = 'enabled' }
                return $true
            } catch {
                Write-Log -Message "FAILED to disable hibernation: $($_.Exception.Message)" -LogFile $LogFile -Level ERROR
                return $false
            }
        }

        'PowerPlanHighPerformance' {
            # Idempotent: if the active plan is already High Performance, nothing
            # is changed and nothing is recorded. The active GUID is captured
            # BEFORE switching so undo can restore the user's original plan.
            try {
                $originalScheme = (powercfg.exe /getactivescheme) -join ''
                $originalGuid   = Get-PowerSchemeGuid -SchemeOutput $originalScheme

                if ($originalGuid -and $originalGuid -eq $Script:PowerSchemeGuids['SCHEME_MIN']) {
                    Write-Log -Message 'Active power plan is already High Performance - skipped (no backup record written)' -LogFile $LogFile -Level INFO
                    return $true
                }

                Invoke-NativeCommand -ExePath 'powercfg.exe' -Arguments '/setactive','SCHEME_MIN'
                Write-Log -Message 'Power plan set to High Performance' -LogFile $LogFile -Level OK
                Add-BackupRecord -BackupFile $BackupFile -Record @{ Type = 'PowerPlan'; OriginalGuid = $originalGuid; OriginalSchemeRaw = $originalScheme }
                return $true
            } catch {
                Write-Log -Message "FAILED to set High Performance power plan: $($_.Exception.Message)" -LogFile $LogFile -Level ERROR
                return $false
            }
        }

        'PowerPlanBalanced' {
            # Symmetric with PowerPlanHighPerformance, including the idempotency check.
            try {
                $originalScheme = (powercfg.exe /getactivescheme) -join ''
                $originalGuid   = Get-PowerSchemeGuid -SchemeOutput $originalScheme

                if ($originalGuid -and $originalGuid -eq $Script:PowerSchemeGuids['SCHEME_BALANCED']) {
                    Write-Log -Message 'Active power plan is already Balanced - skipped (no backup record written)' -LogFile $LogFile -Level INFO
                    return $true
                }

                Invoke-NativeCommand -ExePath 'powercfg.exe' -Arguments '/setactive','SCHEME_BALANCED'
                Write-Log -Message 'Power plan set to Balanced' -LogFile $LogFile -Level OK
                Add-BackupRecord -BackupFile $BackupFile -Record @{ Type = 'PowerPlan'; OriginalGuid = $originalGuid; OriginalSchemeRaw = $originalScheme }
                return $true
            } catch {
                Write-Log -Message "FAILED to set Balanced power plan: $($_.Exception.Message)" -LogFile $LogFile -Level ERROR
                return $false
            }
        }

        'DisableXboxServices' {
            $ok = $true
            foreach ($svc in @('XblAuthManager','XblGameSave','XboxNetApiSvc','XboxGipSvc')) {
                $stepOk = Set-ServiceStateSafe -ServiceName $svc -StartupType Disabled -StopNow -LogFile $LogFile -BackupFile $BackupFile
                if (-not $stepOk) { $ok = $false }
            }
            return $ok
        }

        'DisableGameDVR' {
            return Set-RegistryValueSafe -Path 'HKCU:\System\GameConfigStore' -Name 'GameDVR_Enabled' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableMouseAcceleration' {
            # "Enhance pointer precision" off: the three values live under one
            # key and are REG_SZ, not DWord - Windows writes the literal text
            # '0'. MouseSpeed is the switch; the two thresholds are what the
            # acceleration curve reads when it is on, so all three are set and
            # all three are verified.
            $base = 'HKCU:\Control Panel\Mouse'
            $ok1 = Set-RegistryValueSafe -Path $base -Name 'MouseSpeed' -Value '0' -Type String -LogFile $LogFile -BackupFile $BackupFile
            $ok2 = Set-RegistryValueSafe -Path $base -Name 'MouseThreshold1' -Value '0' -Type String -LogFile $LogFile -BackupFile $BackupFile
            $ok3 = Set-RegistryValueSafe -Path $base -Name 'MouseThreshold2' -Value '0' -Type String -LogFile $LogFile -BackupFile $BackupFile
            return ($ok1 -and $ok2 -and $ok3)
        }

        'DisableTransparencyEffects' {
            # Settings > Personalization > Colors > "Transparency effects" off.
            # It is NOT part of VisualFXSetting ("Adjust for best performance"):
            # the compositor keeps blending every translucent surface even at
            # VisualFXSetting = 2, so the two are separate tweaks and the
            # profile lists both.
            return Set-RegistryValueSafe -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' `
                -Name 'EnableTransparency' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableTelemetry' {
            return Set-ServiceStateSafe -ServiceName 'DiagTrack' -StartupType Manual -StopNow -LogFile $LogFile -BackupFile $BackupFile
        }

        'EnableHAGS' {
            return Set-RegistryValueSafe -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' `
                -Name 'HwSchMode' -Value 2 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableHAGS' {
            return Set-RegistryValueSafe -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' `
                -Name 'HwSchMode' -Value 1 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'GamingPriorityBoost' {
            return Set-RegistryValueSafe -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl' `
                -Name 'Win32PrioritySeparation' -Value 38 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'BalancedPrioritySeparation' {
            return Set-RegistryValueSafe -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl' `
                -Name 'Win32PrioritySeparation' -Value 2 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'ServerPrioritySeparation' {
            return Set-RegistryValueSafe -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl' `
                -Name 'Win32PrioritySeparation' -Value 24 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableNetworkThrottling' {
            return Set-RegistryValueSafe -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile' `
                -Name 'NetworkThrottlingIndex' -Value 0xffffffff -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'LowerSystemResponsivenessForMultimedia' {
            return Set-RegistryValueSafe -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile' `
                -Name 'SystemResponsiveness' -Value 10 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableStartupDelay' {
            return Set-RegistryValueSafe -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Serialize' `
                -Name 'StartupDelayInMSec' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableStartMenuSuggestions' {
            $base = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
            $ok1 = Set-RegistryValueSafe -Path $base -Name 'SubscribedContent-338388Enabled' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
            $ok2 = Set-RegistryValueSafe -Path $base -Name 'SystemPaneSuggestionsEnabled' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
            return ($ok1 -and $ok2)
        }

        'DisableBackgroundApps' {
            return Set-RegistryValueSafe -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications' `
                -Name 'GlobalUserDisabled' -Value 1 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'VisualEffectsBestPerformance' {
            return Set-RegistryValueSafe -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects' `
                -Name 'VisualFXSetting' -Value 2 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'VisualEffectsBalanced' {
            # VisualFXSetting: 0 = Let Windows choose (the balanced default),
            # 1 = best appearance, 2 = best performance, 3 = custom. The
            # balanced option is 0 - the earlier version wrote 3, which is
            # actually "Custom" and did not correspond to a balanced preset.
            return Set-RegistryValueSafe -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects' `
                -Name 'VisualFXSetting' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableSysMain' {
            return Set-ServiceStateSafe -ServiceName 'SysMain' -StartupType Disabled -StopNow -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisablePagingExecutive' {
            return Set-RegistryValueSafe -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management' `
                -Name 'DisablePagingExecutive' -Value 1 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'EnableUSBSelectiveSuspend' {
            # USB selective suspend is a per-power-scheme setting, NOT the
            # CsEnabled (Connected/Modern Standby) flag an earlier version wrote
            # by mistake. It lives in the active scheme under the USB settings
            # subgroup; value 1 enables selective suspend for AC and DC.
            # Writing it through Set-RegistryValueSafe keeps it fully backed up
            # and reversible; the scheme is re-activated so it takes effect.
            $schemeGuid = Get-ActivePowerSchemeGuid
            if (-not $schemeGuid) {
                Write-Log -Message 'Could not determine the active power scheme - USB selective suspend skipped' -LogFile $LogFile -Level ERROR
                return $false
            }
            $usbKey = Get-UsbSelectiveSuspendKey -SchemeGuid $schemeGuid
            $okAc = Set-RegistryValueSafe -Path $usbKey -Name 'ACSettingIndex' -Value 1 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
            $okDc = Set-RegistryValueSafe -Path $usbKey -Name 'DCSettingIndex' -Value 1 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
            if ($okAc -and $okDc) {
                try {
                    Invoke-NativeCommand -ExePath 'powercfg.exe' -Arguments '/setactive',$schemeGuid
                } catch {
                    Write-Log -Message "USB selective suspend was written but re-activating the power scheme failed: $($_.Exception.Message)" -LogFile $LogFile -Level WARN
                }
            }
            return ($okAc -and $okDc)
        }

        'DisableSearchIndexingService' {
            return Set-ServiceStateSafe -ServiceName 'WSearch' -StartupType Disabled -StopNow -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableTelemetryTasks' {
            # The telemetry/CEIP jobs live in Task Scheduler, not in a service.
            $ok = $true
            foreach ($t in $Script:TelemetryTasks) {
                $stepOk = Set-ScheduledTaskStateSafe -TaskPath $t.Path -TaskName $t.Name -State Disabled -LogFile $LogFile -BackupFile $BackupFile
                if (-not $stepOk) { $ok = $false }
            }
            return $ok
        }

        'DisableCopilot' {
            return Set-RegistryValueSafe -Path 'HKCU:\Software\Policies\Microsoft\Windows\WindowsCopilot' `
                -Name 'TurnOffWindowsCopilot' -Value 1 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableRecall' {
            return Set-RegistryValueSafe -Path 'HKCU:\Software\Policies\Microsoft\Windows\WindowsAI' `
                -Name 'DisableAIDataAnalysis' -Value 1 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableBingSearch' {
            return Set-RegistryValueSafe -Path 'HKCU:\Software\Policies\Microsoft\Windows\Explorer' `
                -Name 'DisableSearchBoxSuggestions' -Value 1 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableWidgets' {
            return Set-RegistryValueSafe -Path 'HKCU:\Software\Policies\Microsoft\Dsh' `
                -Name 'AllowNewsAndInterests' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableAdvertisingId' {
            return Set-RegistryValueSafe -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo' `
                -Name 'Enabled' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableFeedbackRequests' {
            return Set-RegistryValueSafe -Path 'HKCU:\Software\Microsoft\Siuf\Rules' `
                -Name 'NumberOfSIUFInPeriod' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableAppLaunchTracking' {
            return Set-RegistryValueSafe -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' `
                -Name 'Start_TrackProgs' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableActivityHistory' {
            $base = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System'
            $ok1 = Set-RegistryValueSafe -Path $base -Name 'EnableActivityFeed' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
            $ok2 = Set-RegistryValueSafe -Path $base -Name 'PublishUserActivities' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
            $ok3 = Set-RegistryValueSafe -Path $base -Name 'UploadUserActivities' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
            return ($ok1 -and $ok2 -and $ok3)
        }

        'DisableConsumerFeatures' {
            return Set-RegistryValueSafe -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent' `
                -Name 'DisableWindowsConsumerFeatures' -Value 1 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableTelemetryPolicy' {
            return Set-RegistryValueSafe -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection' `
                -Name 'AllowTelemetry' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableCortana' {
            return Set-RegistryValueSafe -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search' `
                -Name 'AllowCortana' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableDeliveryOptimizationP2P' {
            return Set-RegistryValueSafe -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization' `
                -Name 'DODownloadMode' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableLockScreenAds' {
            return Set-RegistryValueSafe -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' `
                -Name 'RotatingLockScreenOverlayEnabled' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableSyncProviderNotifications' {
            return Set-RegistryValueSafe -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' `
                -Name 'ShowSyncProviderNotifications' -Value 0 -Type DWord -LogFile $LogFile -BackupFile $BackupFile
        }

        'DisableMenuShowDelay' {
            # The hover dwell before a menu opens: REG_SZ, milliseconds, 400 by
            # default. It is a STRING, not a DWord - the same key holds other
            # values and Windows reads this one as text, so a DWord 0 here is
            # written and then ignored. 0 means no dwell at all; a pointer that
            # merely crosses a menu bar can then open menus by accident, and the
            # usual compromise is 20-100. Undo restores whatever was there.
            return Set-RegistryValueSafe -Path 'HKCU:\Control Panel\Desktop' `
                -Name 'MenuShowDelay' -Value '0' -Type String -LogFile $LogFile -BackupFile $BackupFile
        }

        default {
            Write-Log -Message "Unknown tweak key '$Key' - skipped" -LogFile $LogFile -Level WARN
            return $false
        }
    }
}

# ---------------------------------------------------------------------------
# Central verification maps used by Verify-System.ps1.
# Each registry entry: Path + Name + Type + the value that means "tweak is applied".
# Each service entry: ServiceName + the ExpectedStartMode that means "applied".
# Power-plan, hibernation and USB selective-suspend tweaks are checked
# separately in Verify-System.ps1 (they need powercfg / the active scheme GUID).
# These are module-scoped; consumers read them through the Get-Tweak*Map /
# Get-ProfileDefinition accessors below.
# ---------------------------------------------------------------------------
$Script:TweakVerificationMap = @{
    'EnableHAGS'                              = @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers'; Name = 'HwSchMode'; Type = 'DWord'; ExpectedValue = 2 }
    'DisableHAGS'                              = @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers'; Name = 'HwSchMode'; Type = 'DWord'; ExpectedValue = 1 }
    'GamingPriorityBoost'                     = @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl'; Name = 'Win32PrioritySeparation'; Type = 'DWord'; ExpectedValue = 38 }
    'BalancedPrioritySeparation'              = @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl'; Name = 'Win32PrioritySeparation'; Type = 'DWord'; ExpectedValue = 2 }
    'ServerPrioritySeparation'                = @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl'; Name = 'Win32PrioritySeparation'; Type = 'DWord'; ExpectedValue = 24 }
    'DisableNetworkThrottling'                = @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'; Name = 'NetworkThrottlingIndex'; Type = 'DWord'; ExpectedValue = 0xffffffff }
    'LowerSystemResponsivenessForMultimedia'  = @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'; Name = 'SystemResponsiveness'; Type = 'DWord'; ExpectedValue = 10 }
    'DisableStartupDelay'                     = @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Serialize'; Name = 'StartupDelayInMSec'; Type = 'DWord'; ExpectedValue = 0 }
    'DisableBackgroundApps'                   = @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications'; Name = 'GlobalUserDisabled'; Type = 'DWord'; ExpectedValue = 1 }
    'VisualEffectsBestPerformance'             = @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects'; Name = 'VisualFXSetting'; Type = 'DWord'; ExpectedValue = 2 }
    'VisualEffectsBalanced'                   = @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects'; Name = 'VisualFXSetting'; Type = 'DWord'; ExpectedValue = 0 }
    'DisablePagingExecutive'                  = @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management'; Name = 'DisablePagingExecutive'; Type = 'DWord'; ExpectedValue = 1 }
    'DisableGameDVR'                          = @{ Path = 'HKCU:\System\GameConfigStore'; Name = 'GameDVR_Enabled'; Type = 'DWord'; ExpectedValue = 0 }
    'DisableCopilot'                          = @{ Path = 'HKCU:\Software\Policies\Microsoft\Windows\WindowsCopilot'; Name = 'TurnOffWindowsCopilot'; Type = 'DWord'; ExpectedValue = 1 }
    'DisableRecall'                           = @{ Path = 'HKCU:\Software\Policies\Microsoft\Windows\WindowsAI'; Name = 'DisableAIDataAnalysis'; Type = 'DWord'; ExpectedValue = 1 }
    'DisableBingSearch'                       = @{ Path = 'HKCU:\Software\Policies\Microsoft\Windows\Explorer'; Name = 'DisableSearchBoxSuggestions'; Type = 'DWord'; ExpectedValue = 1 }
    'DisableWidgets'                          = @{ Path = 'HKCU:\Software\Policies\Microsoft\Dsh'; Name = 'AllowNewsAndInterests'; Type = 'DWord'; ExpectedValue = 0 }
    'DisableAdvertisingId'                    = @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo'; Name = 'Enabled'; Type = 'DWord'; ExpectedValue = 0 }
    'DisableFeedbackRequests'                 = @{ Path = 'HKCU:\Software\Microsoft\Siuf\Rules'; Name = 'NumberOfSIUFInPeriod'; Type = 'DWord'; ExpectedValue = 0 }
    'DisableAppLaunchTracking'                = @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'; Name = 'Start_TrackProgs'; Type = 'DWord'; ExpectedValue = 0 }
    'DisableConsumerFeatures'                 = @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent'; Name = 'DisableWindowsConsumerFeatures'; Type = 'DWord'; ExpectedValue = 1 }
    'DisableTelemetryPolicy'                  = @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection'; Name = 'AllowTelemetry'; Type = 'DWord'; ExpectedValue = 0 }
    'DisableCortana'                          = @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search'; Name = 'AllowCortana'; Type = 'DWord'; ExpectedValue = 0 }
    'DisableDeliveryOptimizationP2P'          = @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization'; Name = 'DODownloadMode'; Type = 'DWord'; ExpectedValue = 0 }
    'DisableLockScreenAds'                    = @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name = 'RotatingLockScreenOverlayEnabled'; Type = 'DWord'; ExpectedValue = 0 }
    'DisableSyncProviderNotifications'          = @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'; Name = 'ShowSyncProviderNotifications'; Type = 'DWord'; ExpectedValue = 0 }
    'DisableMenuShowDelay'                    = @{ Path = 'HKCU:\Control Panel\Desktop'; Name = 'MenuShowDelay'; Type = 'String'; ExpectedValue = '0' }
    'DisableTransparencyEffects'              = @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'; Name = 'EnableTransparency'; Type = 'DWord'; ExpectedValue = 0 }
}

# Tweaks that write MULTIPLE registry values (all of them must match for the
# tweak to count as 'Applied' - the single-value map cannot express that).
$Script:TweakMultiRegistryMap = @{
    'DisableStartMenuSuggestions' = @{
        Values = @(
            @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name = 'SubscribedContent-338388Enabled'; Type = 'DWord'; ExpectedValue = 0 }
            @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name = 'SystemPaneSuggestionsEnabled';    Type = 'DWord'; ExpectedValue = 0 }
        )
    }
    'DisableActivityHistory' = @{
        Values = @(
            @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System'; Name = 'EnableActivityFeed';     Type = 'DWord'; ExpectedValue = 0 }
            @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System'; Name = 'PublishUserActivities'; Type = 'DWord'; ExpectedValue = 0 }
            @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System'; Name = 'UploadUserActivities';  Type = 'DWord'; ExpectedValue = 0 }
        )
    }
    'DisableMouseAcceleration' = @{
        Values = @(
            @{ Path = 'HKCU:\Control Panel\Mouse'; Name = 'MouseSpeed';      Type = 'String'; ExpectedValue = '0' }
            @{ Path = 'HKCU:\Control Panel\Mouse'; Name = 'MouseThreshold1'; Type = 'String'; ExpectedValue = '0' }
            @{ Path = 'HKCU:\Control Panel\Mouse'; Name = 'MouseThreshold2'; Type = 'String'; ExpectedValue = '0' }
        )
    }
}

# Tweaks that map to a single service with a single expected StartMode.
$Script:TweakServiceMap = @{
    'DisableTelemetry'             = @{ ServiceName = 'DiagTrack'; ExpectedStartMode = 'Manual' }
    'DisableSysMain'                = @{ ServiceName = 'SysMain'; ExpectedStartMode = 'Disabled' }
    'DisableSearchIndexingService'  = @{ ServiceName = 'WSearch'; ExpectedStartMode = 'Disabled' }
}

# Tweaks that map to MULTIPLE services (all must be in the expected start mode
# for the tweak to count as 'Applied').
$Script:TweakMultiServiceMap = @{
    'DisableXboxServices' = @{
        ServiceNames = @('XblAuthManager','XblGameSave','XboxNetApiSvc','XboxGipSvc')
        ExpectedStartMode = 'Disabled'
    }
}

# Tweaks that map to scheduled tasks (all must be Disabled for 'Applied').
$Script:TweakTaskMap = @{
    'DisableTelemetryTasks' = @{ Tasks = $Script:TelemetryTasks; ExpectedState = 'Disabled' }
}

# Tweaks verified via powercfg (parsed at runtime in Verify-System.ps1).
$Script:TweakPowerPlanMap = @{
    'PowerPlanHighPerformance' = 'SCHEME_MIN'
    'PowerPlanBalanced'        = 'SCHEME_BALANCED'
}

# Tweaks verified against the active power scheme / powercfg at runtime.
$Script:TweakRuntimeMap = @('DisableHibernation','EnableUSBSelectiveSuspend')

$Script:ProfileDefinitions = @{
    'Daily-Home' = @('DisableTelemetry','DisableStartupDelay','DisableStartMenuSuggestions','DisableBackgroundApps','DisableMenuShowDelay','VisualEffectsBalanced','PowerPlanBalanced')
    'Gaming'     = @('DisableTelemetry','EnableHAGS','GamingPriorityBoost','DisableNetworkThrottling','DisableGameDVR','DisableMouseAcceleration','DisableMenuShowDelay','PowerPlanHighPerformance','VisualEffectsBestPerformance','DisableTransparencyEffects')
    'Office'     = @('DisableTelemetry','DisableStartMenuSuggestions','DisableBackgroundApps','DisableXboxServices','VisualEffectsBalanced','PowerPlanBalanced','BalancedPrioritySeparation')
    'Laptop'     = @('DisableTelemetry','DisableStartMenuSuggestions','DisableBackgroundApps','DisableHAGS','EnableUSBSelectiveSuspend','VisualEffectsBalanced','PowerPlanBalanced')
    # Extreme/Godlike include the hardware-gated tweaks here in ProfileDefinitions so
    # Verify-System.ps1 can verify them. The .ps1 profile scripts ALSO append them at
    # runtime based on RAM/SSD detection - if the gating check fails at runtime, the
    # .ps1 script will skip them, and Verify-System.ps1 will (correctly) report them
    # as Not Applied because the runtime guard prevented them from being set.
    'Extreme'    = @('DisableTelemetry','EnableHAGS','GamingPriorityBoost','DisableNetworkThrottling','DisableGameDVR','DisableMouseAcceleration','DisableMenuShowDelay','PowerPlanHighPerformance','VisualEffectsBestPerformance','DisableHibernation','DisablePagingExecutive','DisableSysMain','DisableTransparencyEffects')
    'Godlike'    = @('DisableTelemetry','EnableHAGS','GamingPriorityBoost','DisableNetworkThrottling','DisableGameDVR','DisableMouseAcceleration','DisableMenuShowDelay','PowerPlanHighPerformance','VisualEffectsBestPerformance','DisableHibernation','DisableSearchIndexingService','DisableXboxServices','DisablePagingExecutive','DisableSysMain','DisableTransparencyEffects')
    'Server'     = @('DisableTelemetry','DisableSearchIndexingService','DisableXboxServices','DisableHibernation','PowerPlanHighPerformance','VisualEffectsBestPerformance','ServerPrioritySeparation')
    'Streaming'  = @('DisableTelemetry','EnableHAGS','GamingPriorityBoost','DisableNetworkThrottling','LowerSystemResponsivenessForMultimedia','PowerPlanHighPerformance','VisualEffectsBestPerformance','DisableTransparencyEffects')
    'Debloat'    = @('DisableTelemetry','DisableTelemetryPolicy','DisableTelemetryTasks','DisableConsumerFeatures','DisableCopilot','DisableRecall','DisableBingSearch','DisableWidgets','DisableCortana','DisableActivityHistory','DisableAdvertisingId','DisableFeedbackRequests','DisableAppLaunchTracking','DisableLockScreenAds','DisableSyncProviderNotifications','DisableDeliveryOptimizationP2P')
}

# ---------------------------------------------------------------------------
# Catalog accessors - the single source of truth for profiles and verification
# ---------------------------------------------------------------------------

function Get-TweakVerificationMap  { return $Script:TweakVerificationMap }
function Get-TweakMultiRegistryMap { return $Script:TweakMultiRegistryMap }
function Get-TweakServiceMap       { return $Script:TweakServiceMap }
function Get-TweakMultiServiceMap  { return $Script:TweakMultiServiceMap }
function Get-TweakPowerPlanMap     { return $Script:TweakPowerPlanMap }
function Get-TweakTaskMap          { return $Script:TweakTaskMap }
function Get-TweakRuntimeMap       { return $Script:TweakRuntimeMap }
function Get-ProfileDefinition     { return $Script:ProfileDefinitions }
function Get-ProfileName           { return @($Script:ProfileDefinitions.Keys | Sort-Object) }

function Get-ProfileTweak {
    # The tweak list for a profile. Profile scripts call this instead of
    # re-declaring their own array, so the two can never drift apart.
    param([Parameter(Mandatory)][string]$ProfileName)
    if (-not $Script:ProfileDefinitions.ContainsKey($ProfileName)) {
        throw "Unknown profile '$ProfileName'. Known profiles: $((Get-ProfileName) -join ', ')"
    }
    return @($Script:ProfileDefinitions[$ProfileName])
}

function Get-TweakPlan {
    <#
        .SYNOPSIS
        What a profile WOULD change - computed, printed, and never applied.

        .DESCRIPTION
        Every entry is read from the same maps Verify-System.ps1 verifies
        against, so the preview and the verification can never describe
        different work. This function touches no registry key, no service, no
        scheduled task, no powercfg call and no file: it is pure catalogue
        arithmetic, which is why it is safe to run on any platform - and why
        tools/dry-run.ps1 can assert that a preview leaves no trace.

        Kind is one of Registry, RegistryMulti, Service, ServiceMulti,
        PowerPlan, ScheduledTask or Runtime. Runtime tweaks are the two that
        can only be verified against live state (hibernation, USB selective
        suspend); they are still declared, so their intent is previewable.

        A tweak that no map describes comes back as Kind 'Unknown' rather than
        being silently dropped - a preview that hides work is worse than none.

        .PARAMETER ProfileName
        A profile from Get-ProfileName.

        .EXAMPLE
        Get-TweakPlan -ProfileName Gaming | Format-Table Tweak, Kind, Target
    #>
    param([Parameter(Mandatory)][string]$ProfileName)

    $verification = Get-TweakVerificationMap
    $multiReg     = Get-TweakMultiRegistryMap
    $services     = Get-TweakServiceMap
    $multiSvc     = Get-TweakMultiServiceMap
    $powerPlans   = Get-TweakPowerPlanMap
    $tasks        = Get-TweakTaskMap
    $runtime      = @(Get-TweakRuntimeMap)

    foreach ($tweak in (Get-ProfileTweak -ProfileName $ProfileName)) {

        if ($verification.ContainsKey($tweak)) {
            $spec = $verification[$tweak]
            [pscustomobject]@{
                Profile  = $ProfileName
                Tweak    = $tweak
                Kind     = 'Registry'
                Target   = $spec.Path
                Changes  = @("$($spec.Name) = $($spec.ExpectedValue) ($($spec.Type))")
                Declared = $true
            }
            continue
        }

        if ($multiReg.ContainsKey($tweak)) {
            $values = @($multiReg[$tweak].Values)
            $paths  = @($values | ForEach-Object { $_.Path } | Sort-Object -Unique)
            [pscustomobject]@{
                Profile  = $ProfileName
                Tweak    = $tweak
                Kind     = 'RegistryMulti'
                Target   = ($paths -join ' ; ')
                Changes  = @($values | ForEach-Object { "$($_.Name) = $($_.ExpectedValue) ($($_.Type))" })
                Declared = $true
            }
            continue
        }

        if ($services.ContainsKey($tweak)) {
            $spec = $services[$tweak]
            [pscustomobject]@{
                Profile  = $ProfileName
                Tweak    = $tweak
                Kind     = 'Service'
                Target   = $spec.ServiceName
                Changes  = @("StartMode = $($spec.ExpectedStartMode)")
                Declared = $true
            }
            continue
        }

        if ($multiSvc.ContainsKey($tweak)) {
            $spec = $multiSvc[$tweak]
            [pscustomobject]@{
                Profile  = $ProfileName
                Tweak    = $tweak
                Kind     = 'ServiceMulti'
                Target   = (@($spec.ServiceNames) -join ', ')
                Changes  = @("StartMode = $($spec.ExpectedStartMode) for every service above")
                Declared = $true
            }
            continue
        }

        if ($powerPlans.ContainsKey($tweak)) {
            [pscustomobject]@{
                Profile  = $ProfileName
                Tweak    = $tweak
                Kind     = 'PowerPlan'
                Target   = 'powercfg /setactive'
                Changes  = @("active scheme = $($powerPlans[$tweak])")
                Declared = $true
            }
            continue
        }

        if ($tasks.ContainsKey($tweak)) {
            $spec = $tasks[$tweak]
            [pscustomobject]@{
                Profile  = $ProfileName
                Tweak    = $tweak
                Kind     = 'ScheduledTask'
                Target   = (@($spec.Tasks | ForEach-Object { $_.Path }) -join ', ')
                Changes  = @("state = $($spec.ExpectedState) for every task above")
                Declared = $true
            }
            continue
        }

        if ($runtime -contains $tweak) {
            $intent = if ($tweak -eq 'DisableHibernation') {
                'HibernateEnabled = 0 (powercfg /hibernate off)'
            } elseif ($tweak -eq 'EnableUSBSelectiveSuspend') {
                'USB selective suspend = Enabled on the active power scheme'
            } else {
                'live state only'
            }
            [pscustomobject]@{
                Profile  = $ProfileName
                Tweak    = $tweak
                Kind     = 'Runtime'
                Target   = 'powercfg'
                Changes  = @($intent)
                Declared = $true
            }
            continue
        }

        [pscustomobject]@{
            Profile  = $ProfileName
            Tweak    = $tweak
            Kind     = 'Unknown'
            Target   = ''
            Changes  = @()
            Declared = $false
        }
    }
}

function Get-ProfilePlan {
    <#
        .SYNOPSIS
        Every profile's plan in one call - what the whole toolkit would change.

        .DESCRIPTION
        Same entries Get-TweakPlan returns, concatenated across every profile
        from Get-ProfileName. Used by tools/dry-run.ps1 to assert that every
        tweak in the catalogue is previewable, not just the ones a single
        profile happens to list.
    #>
    param()
    foreach ($name in (Get-ProfileName)) {
        Get-TweakPlan -ProfileName $name
    }
}

# ---------------------------------------------------------------------------
# Generic profile runner
# ---------------------------------------------------------------------------

function Invoke-OptimizationProfile {
    param(
        [Parameter(Mandatory)][string]$ProfileName,
        [Parameter(Mandatory)][string[]]$Tweaks,
        [string[]]$Guards = @()   # optional human-readable guard notes shown before running
    )

    Assert-Admin
    $logFile = New-LogFile -Name $ProfileName
    $backupFile = New-BackupFile -Name $ProfileName

    Write-Log -Message "=== $ProfileName profile started ===" -LogFile $logFile -Level INFO
    Write-Log -Message "Backup file: $backupFile" -LogFile $logFile -Level INFO

    if ($Guards.Count -gt 0) {
        foreach ($g in $Guards) { Write-Log -Message "NOTE: $g" -LogFile $logFile -Level WARN }
    }

    $applied = 0
    $failed  = 0
    foreach ($tweak in $Tweaks) {
        Write-Log -Message "Applying tweak: $tweak" -LogFile $logFile -Level INFO
        try {
            $tweakOk = Invoke-Tweak -Key $tweak -LogFile $logFile -BackupFile $backupFile
            if ($tweakOk) {
                $applied++
            } else {
                $failed++
            }
        } catch {
            Write-Log -Message "Tweak '$tweak' threw an error: $($_.Exception.Message)" -LogFile $logFile -Level ERROR
            $failed++
        }
    }

    Write-Log -Message "=== $ProfileName profile finished: $applied tweak(s) applied, $failed failed ===" -LogFile $logFile -Level OK
    Write-Host ""
    Write-Host "Log file:    $logFile" -ForegroundColor Cyan
    Write-Host "Backup file: $backupFile" -ForegroundColor Cyan
    Write-Host "Run Undo-All-Changes.ps1 at any time to revert every tracked change." -ForegroundColor Cyan
}

# ---------------------------------------------------------------------------
# PERMANENT / IRREVERSIBLE OPERATIONS
#
# These are the debloats that genuinely cannot be undone: uninstalling apps,
# removing a component, resetting the component store. They are deliberately
# kept OUT of the tweak catalog and OUT of every profile, they write NO backup
# record, and Undo-All-Changes.ps1 never touches them. Each one is announced as
# permanent in the log and appended to an append-only ledger so the user can at
# least see what was done, even though it cannot be put back.
# ---------------------------------------------------------------------------

$Script:PermanentLedgerName = 'PermanentChanges.log'

$Script:IrreversibleOperations = [ordered]@{
    'RemoveBloatApps' = @{
        Title   = 'Uninstall consumer Appx packages'
        Warning = 'PERMANENT: removed apps cannot be restored by this toolkit - reinstall them from the Microsoft Store.'
    }
    'RemoveOneDrive' = @{
        Title   = 'Uninstall the OneDrive client'
        Warning = 'PERMANENT: OneDrive cannot be restored by this toolkit - reinstall it from Microsoft.'
    }
    'ResetComponentStore' = @{
        Title   = 'Compact the component store (DISM /ResetBase)'
        Warning = 'PERMANENT: updates already installed can no longer be uninstalled afterwards.'
    }
}

function Get-IrreversibleOperation { return $Script:IrreversibleOperations }
function Get-IrreversibleName      { return @($Script:IrreversibleOperations.Keys) }

function Get-PermanentLedgerPath {
    return (Join-Path $Script:RootLogDir $Script:PermanentLedgerName)
}

function Write-PermanentChangeRecord {
    # Append-only record of a change that CANNOT be undone. This is not a
    # backup: nothing here is ever replayed by Undo-All-Changes.ps1.
    param(
        [Parameter(Mandatory)][string]$Operation,
        [Parameter(Mandatory)][string]$Detail,
        [Parameter(Mandatory)][string]$LogFile
    )
    Ensure-Directory -Path $Script:RootLogDir
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [PERMANENT] $Operation - $Detail"
    Add-Content -Path (Get-PermanentLedgerPath) -Value $line
    Add-Content -Path $LogFile -Value $line
}

function Invoke-IrreversibleOperation {
    <#
        Runs one permanent debloat operation. There is no backup record and no
        rollback by design; the only trace is the permanent-change ledger.
    #>
    param(
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][string]$LogFile
    )

    if (-not $Script:IrreversibleOperations.ContainsKey($Key)) {
        Write-Log -Message "Unknown irreversible operation '$Key' - skipped" -LogFile $LogFile -Level WARN
        return $false
    }

    $op = $Script:IrreversibleOperations[$Key]
    Write-Log -Message "=== PERMANENT CHANGE: $($op.Title) ===" -LogFile $LogFile -Level WARN
    Write-Log -Message "    $($op.Warning)" -LogFile $LogFile -Level WARN
    Write-Log -Message '    No backup record is written. Undo-All-Changes.ps1 cannot revert this.' -LogFile $LogFile -Level WARN

    switch ($Key) {

        'RemoveBloatApps' {
            $apps = @(
                'Microsoft.BingNews'
                'Microsoft.BingWeather'
                'Microsoft.GetHelp'
                'Microsoft.Getstarted'
                'Microsoft.MicrosoftSolitaireCollection'
                'Microsoft.People'
                'Microsoft.WindowsFeedbackHub'
                'Microsoft.ZuneMusic'
                'Microsoft.ZuneVideo'
                'Microsoft.MicrosoftOfficeHub'
                'Microsoft.SkypeApp'
                'Microsoft.YourPhone'
                'Microsoft.Todos'
                'Microsoft.PowerAutomateDesktop'
                'Clipchamp.Clipchamp'
            )
            $removed = 0
            foreach ($name in $apps) {
                $pkg = Get-AppxPackage -Name $name -ErrorAction SilentlyContinue
                if ($pkg) {
                    # Prefer removing for every account on the machine; some builds
                    # reject -AllUsers for certain packages, so fall back to the
                    # current user rather than leaving the app installed.
                    $scope = 'all users'
                    try {
                        Remove-AppxPackage -Package $pkg.PackageFullName -AllUsers -ErrorAction Stop
                    } catch {
                        $scope = 'the current user'
                        try {
                            Remove-AppxPackage -Package $pkg.PackageFullName -ErrorAction Stop
                        } catch {
                            Write-Log -Message "Could not remove package '$name': $($_.Exception.Message)" -LogFile $LogFile -Level ERROR
                            continue
                        }
                    }
                    Write-PermanentChangeRecord -Operation $Key -Detail "removed installed package $name (for $scope)" -LogFile $LogFile
                    $removed++
                }
                $prov = Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue |
                    Where-Object { $_.DisplayName -eq $name }
                if ($prov) {
                    try {
                        Remove-AppxProvisionedPackage -Online -PackageName $prov.PackageName -ErrorAction Stop | Out-Null
                        Write-PermanentChangeRecord -Operation $Key -Detail "removed provisioned package $name" -LogFile $LogFile
                        $removed++
                    } catch {
                        Write-Log -Message "Could not remove provisioned package '$name': $($_.Exception.Message)" -LogFile $LogFile -Level ERROR
                    }
                }
            }
            Write-Log -Message "Appx removal finished: $removed item(s) removed (permanent)" -LogFile $LogFile -Level WARN
            return $true
        }

        'RemoveOneDrive' {
            Get-Process -Name 'OneDrive' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
            $ran = $false
            foreach ($exe in @(
                (Join-Path $env:SystemRoot 'SysWOW64\OneDriveSetup.exe'),
                (Join-Path $env:SystemRoot 'System32\OneDriveSetup.exe')
            )) {
                if (Test-Path $exe) {
                    try {
                        Start-Process -FilePath $exe -ArgumentList '/uninstall' -Wait -NoNewWindow -ErrorAction Stop
                        Write-PermanentChangeRecord -Operation $Key -Detail "ran '$exe /uninstall'" -LogFile $LogFile
                        $ran = $true
                    } catch {
                        Write-Log -Message "OneDrive uninstall failed via '$exe': $($_.Exception.Message)" -LogFile $LogFile -Level ERROR
                    }
                }
            }
            if (-not $ran) {
                Write-Log -Message 'OneDrive uninstaller was not found - nothing changed' -LogFile $LogFile -Level WARN
            }
            return $ran
        }

        'ResetComponentStore' {
            try {
                $dism = Join-Path $env:SystemRoot 'System32\Dism.exe'
                Write-Log -Message 'Running DISM StartComponentCleanup /ResetBase - this can take several minutes...' -LogFile $LogFile -Level INFO
                & $dism /Online /Cleanup-Image /StartComponentCleanup /ResetBase | Out-Null
                if ($LASTEXITCODE -ne 0) {
                    Write-Log -Message "DISM exited with code $LASTEXITCODE" -LogFile $LogFile -Level ERROR
                    return $false
                }
                Write-PermanentChangeRecord -Operation $Key -Detail 'DISM StartComponentCleanup /ResetBase completed' -LogFile $LogFile
                return $true
            } catch {
                Write-Log -Message "DISM failed: $($_.Exception.Message)" -LogFile $LogFile -Level ERROR
                return $false
            }
        }
    }

    return $false
}

# ---------------------------------------------------------------------------
# Public surface
# ---------------------------------------------------------------------------

Export-ModuleMember -Function @(
    'Test-IsAdmin'
    'Assert-Admin'
    'Ensure-Directory'
    'New-LogFile'
    'Write-Log'
    'New-BackupFile'
    'Add-BackupRecord'
    'Test-IsBackupRecord'
    'ConvertFrom-BackupJson'
    'Get-RecordProperty'
    'Remove-OldBackupFile'
    'Select-BackupRecordsToRestore'
    'ConvertTo-ComparableRegistryValue'
    'Test-RegistryValueMatch'
    'Test-RegistryKeyEmpty'
    'Set-RegistryValueSafe'
    'Restore-RegistryBackupRecord'
    'ConvertTo-CimFilterLiteral'
    'Get-ServiceStartMode'
    'Set-ServiceStateSafe'
    'Restore-ServiceBackupRecord'
    'Set-ScheduledTaskStateSafe'
    'Restore-ScheduledTaskBackupRecord'
    'Invoke-NativeCommand'
    'Get-PowerSchemeGuid'
    'Get-ActivePowerSchemeGuid'
    'Get-UsbSelectiveSuspendKey'
    'Get-SystemSnapshot'
    'Save-SystemSnapshot'
    'Invoke-Tweak'
    'Invoke-OptimizationProfile'
    'Get-TweakVerificationMap'
    'Get-TweakMultiRegistryMap'
    'Get-TweakServiceMap'
    'Get-TweakMultiServiceMap'
    'Get-TweakPowerPlanMap'
    'Get-TweakTaskMap'
    'Get-IrreversibleOperation'
    'Get-IrreversibleName'
    'Get-PermanentLedgerPath'
    'Write-PermanentChangeRecord'
    'Invoke-IrreversibleOperation'
    'Get-TweakRuntimeMap'
    'Get-ProfileDefinition'
    'Get-ProfileName'
    'Get-ProfileTweak'
    'Get-TweakPlan'
    'Get-ProfilePlan'
    'Get-UwoLogDirectory'
    'Get-UwoBackupDirectory'
    'Get-UwoBackupArchiveDirectory'
    'Get-UwoSnapshotDirectory'
)

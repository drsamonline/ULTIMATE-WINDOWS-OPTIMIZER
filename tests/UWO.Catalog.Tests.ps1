#Requires -Version 5.1
<#
    Catalog / pure-logic tests. These do not touch the registry, services or
    powercfg, so they run on any platform PowerShell supports.
#>

BeforeAll {
    $env:UWO_LOG_ROOT = Join-Path ([System.IO.Path]::GetTempPath()) ("uwo-catalog-tests-" + [guid]::NewGuid().ToString('N'))
    $modulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/UWO.psd1'
    Import-Module $modulePath -Force
}

AfterAll {
    Remove-Module UWO -Force -ErrorAction SilentlyContinue
    if (Test-Path $env:UWO_LOG_ROOT) { Remove-Item $env:UWO_LOG_ROOT -Recurse -Force -ErrorAction SilentlyContinue }
    Remove-Item Env:\UWO_LOG_ROOT -ErrorAction SilentlyContinue
}

Describe 'Profile catalog' {
    It 'exposes every profile through Get-ProfileName' {
        (Get-ProfileName) | Should -Contain 'Gaming'
        (Get-ProfileName).Count | Should -Be (Get-ProfileDefinition).Keys.Count
    }

    It 'returns the same tweak list as the definitions map' {
        foreach ($name in Get-ProfileName) {
            (Get-ProfileTweak -ProfileName $name) | Should -Be @((Get-ProfileDefinition)[$name])
        }
    }

    It 'throws for an unknown profile' {
        { Get-ProfileTweak -ProfileName 'NoSuchProfile' } | Should -Throw '*Unknown profile*'
    }

    It 'keeps the hardware-gated tweaks in the Extreme and Godlike definitions' {
        foreach ($name in @('Extreme','Godlike')) {
            Get-ProfileTweak -ProfileName $name | Should -Contain 'DisablePagingExecutive'
            Get-ProfileTweak -ProfileName $name | Should -Contain 'DisableSysMain'
        }
    }

    It 'can verify every tweak referenced by a profile' {
        $verifiable = @((Get-TweakVerificationMap).Keys) +
                      @((Get-TweakMultiRegistryMap).Keys) +
                      @((Get-TweakServiceMap).Keys) +
                      @((Get-TweakMultiServiceMap).Keys) +
                      @((Get-TweakPowerPlanMap).Keys) +
                      @((Get-TweakTaskMap).Keys) +
                      @('DisableHibernation','EnableUSBSelectiveSuspend')
        foreach ($name in Get-ProfileName) {
            foreach ($tweak in Get-ProfileTweak -ProfileName $name) {
                $verifiable | Should -Contain $tweak -Because "profile '$name' lists '$tweak'"
            }
        }
    }

    It 'verifies DisableStartMenuSuggestions through both of the values it writes' {
        $spec = (Get-TweakMultiRegistryMap)['DisableStartMenuSuggestions']
        $spec.Values.Count | Should -Be 2
        @($spec.Values.Name) | Should -Contain 'SubscribedContent-338388Enabled'
        @($spec.Values.Name) | Should -Contain 'SystemPaneSuggestionsEnabled'
        foreach ($value in $spec.Values) { $value.ExpectedValue | Should -Be 0 }
        (Get-TweakVerificationMap).ContainsKey('DisableStartMenuSuggestions') | Should -BeFalse
    }
}

Describe 'Irreversible operations' {
    It 'are declared with a title and an explicit permanence warning' {
        $ops = Get-IrreversibleOperation
        @($ops.Keys).Count | Should -BeGreaterThan 0
        foreach ($name in @($ops.Keys)) {
            $ops[$name].Title   | Should -Not -BeNullOrEmpty
            $ops[$name].Warning | Should -Match 'PERMANENT'
            $ops[$name].Warning | Should -Match 'cannot|no longer'
        }
    }

    It 'are never part of a normal profile, so undo never touches them' {
        $profileTweaks = @()
        foreach ($p in Get-ProfileName) { $profileTweaks += @(Get-ProfileTweak -ProfileName $p) }
        foreach ($name in Get-IrreversibleName) {
            $profileTweaks | Should -Not -Contain $name
        }
    }

    It 'makes Cleanup-System record its deletions as irreversible' {
        # Cleanup-System.ps1 deletes temp files and empties the Recycle Bin. It is
        # not a tweak, so the one thing it must do is leave a permanent record.
        $cleanup = Get-Content -Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/Cleanup-System.ps1') -Raw
        $cleanup | Should -Match 'Write-PermanentChangeRecord'
    }

    It 'exposes a permanent-change ledger path under the log root' {
        Get-PermanentLedgerPath | Should -Be (Join-Path (Get-UwoLogDirectory) 'PermanentChanges.log')
    }
}

Describe 'Get-PowerSchemeGuid' {
    It 'extracts the GUID from English powercfg output' {
        Get-PowerSchemeGuid -SchemeOutput 'Power Scheme GUID: 381b4222-f694-41f0-9685-ff5bb260df2e  (Balanced)' |
            Should -Be '381b4222-f694-41f0-9685-ff5bb260df2e'
    }

    It 'extracts the GUID from localized powercfg output' {
        Get-PowerSchemeGuid -SchemeOutput 'GUID des Energieschemas: 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c  (Hochstleistung)' |
            Should -Be '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
    }

    It 'returns a bare GUID unchanged' {
        Get-PowerSchemeGuid -SchemeOutput '381b4222-f694-41f0-9685-ff5bb260df2e' |
            Should -Be '381b4222-f694-41f0-9685-ff5bb260df2e'
    }

    It 'returns null when there is no GUID' {
        Get-PowerSchemeGuid -SchemeOutput 'no guid here' | Should -BeNullOrEmpty
        Get-PowerSchemeGuid -SchemeOutput '' | Should -BeNullOrEmpty
    }
}

Describe 'ConvertTo-CimFilterLiteral' {
    It 'escapes quotes and backslashes' {
        ConvertTo-CimFilterLiteral -Value "Ser'vice" | Should -Be "Ser\'vice"
        ConvertTo-CimFilterLiteral -Value 'a\b'      | Should -Be 'a\\b'
    }

    It 'leaves ordinary service names alone' {
        ConvertTo-CimFilterLiteral -Value 'DiagTrack' | Should -Be 'DiagTrack'
    }
}

Describe 'Select-BackupRecordsToRestore (oldest original wins)' {
    It 'keeps only the earliest registry record per Path\Name' {
        $records = @(
            [pscustomobject]@{ Type = 'Registry'; Path = 'HKCU:\A'; Name = 'V'; Existed = $true; OriginalValue = 1 }
            [pscustomobject]@{ Type = 'Service';  ServiceName = 'DiagTrack'; OriginalStartMode = 'Auto' }
            [pscustomobject]@{ Type = 'Registry'; Path = 'HKCU:\A'; Name = 'V'; Existed = $true; OriginalValue = 38 }
            [pscustomobject]@{ Type = 'Registry'; Path = 'HKCU:\B'; Name = 'V'; Existed = $false; OriginalValue = $null }
        )
        $kept = @(Select-BackupRecordsToRestore -Records $records)
        $kept.Count | Should -Be 3
        @($kept | Where-Object { $_.Type -eq 'Registry' -and $_.Path -eq 'HKCU:\A' }).OriginalValue | Should -Be 1
    }

    It 'matches Path\Name case-insensitively' {
        $records = @(
            [pscustomobject]@{ Type = 'Registry'; Path = 'HKCU:\A'; Name = 'Value'; OriginalValue = 1 }
            [pscustomobject]@{ Type = 'Registry'; Path = 'hkcu:\a'; Name = 'value'; OriginalValue = 2 }
        )
        @(Select-BackupRecordsToRestore -Records $records).Count | Should -Be 1
    }

    It 'de-duplicates service records per service, keeping the earliest' {
        $records = @(
            [pscustomobject]@{ Type = 'Service'; ServiceName = 'DiagTrack'; OriginalStartMode = 'Auto' }
            [pscustomobject]@{ Type = 'Service'; ServiceName = 'DiagTrack'; OriginalStartMode = 'Manual' }
            [pscustomobject]@{ Type = 'Service'; ServiceName = 'SysMain';    OriginalStartMode = 'Auto' }
        )
        $kept = @(Select-BackupRecordsToRestore -Records $records)
        $kept.Count | Should -Be 2
        @($kept | Where-Object { $_.ServiceName -eq 'DiagTrack' }).OriginalStartMode | Should -Be 'Auto'
    }

    It 'de-duplicates power-plan and hibernation records, keeping the earliest' {
        $records = @(
            [pscustomobject]@{ Type = 'PowerPlan';   OriginalGuid = '381b4222-f694-41f0-9685-ff5bb260df2e' }
            [pscustomobject]@{ Type = 'PowerPlan';   OriginalGuid = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c' }
            [pscustomobject]@{ Type = 'Hibernation'; OriginalState = 'enabled' }
            [pscustomobject]@{ Type = 'Hibernation'; OriginalState = 'disabled' }
        )
        $kept = @(Select-BackupRecordsToRestore -Records $records)
        $kept.Count | Should -Be 2
        @($kept | Where-Object { $_.Type -eq 'PowerPlan' }).OriginalGuid | Should -Be '381b4222-f694-41f0-9685-ff5bb260df2e'
    }

    It 'de-duplicates scheduled-task records per task, keeping the earliest' {
        $records = @(
            [pscustomobject]@{ Type = 'ScheduledTask'; TaskPath = '\Microsoft\Windows\X\'; TaskName = 'A'; OriginalState = 'Ready' }
            [pscustomobject]@{ Type = 'ScheduledTask'; TaskPath = '\Microsoft\Windows\X\'; TaskName = 'A'; OriginalState = 'Disabled' }
            [pscustomobject]@{ Type = 'ScheduledTask'; TaskPath = '\Microsoft\Windows\X\'; TaskName = 'B'; OriginalState = 'Ready' }
        )
        $kept = @(Select-BackupRecordsToRestore -Records $records)
        $kept.Count | Should -Be 2
        @($kept | Where-Object { $_.TaskName -eq 'A' }).OriginalState | Should -Be 'Ready'
    }

    It 'tolerates an empty record set' {
        @(Select-BackupRecordsToRestore -Records @()).Count | Should -Be 0
    }
}

Describe 'Get-RecordProperty' {
    It 'returns the default for a field older backup files do not have' {
        $record = [pscustomobject]@{ Type = 'Registry'; Path = 'HKCU:\A'; Name = 'V' }
        Get-RecordProperty -Record $record -Name 'KeyCreated' -Default $false | Should -BeFalse
    }

    It 'reads values from hashtables and objects alike' {
        Get-RecordProperty -Record @{ KeyCreated = $true } -Name 'KeyCreated' | Should -BeTrue
        Get-RecordProperty -Record ([pscustomobject]@{ KeyCreated = $true }) -Name 'KeyCreated' | Should -BeTrue
    }
}

Describe 'ConvertTo-ComparableRegistryValue / Test-RegistryValueMatch' {
    It 'treats a DWord written as 0xffffffff and read back as -1 as equal' {
        Test-RegistryValueMatch -CurrentValue -1 -DesiredValue 0xffffffff -Type DWord | Should -BeTrue
    }

    It 'compares plain DWords and strings' {
        Test-RegistryValueMatch -CurrentValue 2 -DesiredValue 2 -Type DWord | Should -BeTrue
        Test-RegistryValueMatch -CurrentValue 2 -DesiredValue 3 -Type DWord | Should -BeFalse
        Test-RegistryValueMatch -CurrentValue 'x' -DesiredValue 'x' -Type String | Should -BeTrue
    }

    It 'never matches a missing current value' {
        Test-RegistryValueMatch -CurrentValue $null -DesiredValue 0 -Type DWord | Should -BeFalse
    }
}

Describe 'DisableMouseAcceleration' {
    It 'is declared as a three-value registry tweak under the mouse key' {
        $spec = (Get-TweakMultiRegistryMap)['DisableMouseAcceleration']
        $spec | Should -Not -BeNullOrEmpty
        @($spec.Values).Count | Should -Be 3
        @($spec.Values.Name) | Should -Contain 'MouseSpeed'
        @($spec.Values.Name) | Should -Contain 'MouseThreshold1'
        @($spec.Values.Name) | Should -Contain 'MouseThreshold2'
        foreach ($value in $spec.Values) {
            $value.Path | Should -Be 'HKCU:\Control Panel\Mouse'
            $value.Type | Should -Be 'String' -Because 'Windows stores these three as REG_SZ, not DWord'
            $value.ExpectedValue | Should -Be '0'
        }
    }

    It 'is not also declared as a single-value tweak, so verification has one reading' {
        (Get-TweakVerificationMap).ContainsKey('DisableMouseAcceleration') | Should -BeFalse
    }

    It 'is in the Gaming profile and in the two hardware-gated profiles' {
        foreach ($name in @('Gaming','Extreme','Godlike')) {
            Get-ProfileTweak -ProfileName $name | Should -Contain 'DisableMouseAcceleration'
        }
    }

    It 'previews as a RegistryMulti entry that names all three values' {
        $plan = @(Get-TweakPlan -ProfileName 'Gaming' | Where-Object { $_.Tweak -eq 'DisableMouseAcceleration' })
        $plan.Count | Should -Be 1
        $plan[0].Kind | Should -Be 'RegistryMulti'
        $plan[0].Declared | Should -BeTrue
        @($plan[0].Changes).Count | Should -Be 3
        (@($plan[0].Changes) -join ' ') | Should -Match 'MouseSpeed = 0 \(String\)'
    }

    It 'is written by Set-Tweak as a String, not as a DWord' {
        $moduleText = Get-Content -Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/UWO.psm1') -Raw
        $moduleText | Should -Match "-Name 'MouseSpeed' -Value '0' -Type String"
        $moduleText | Should -Match "-Name 'MouseThreshold2' -Value '0' -Type String"
    }
}

Describe 'DisableTransparencyEffects' {

    It 'is declared as a single DWord under the Themes\Personalize key' {
        $spec = (Get-TweakVerificationMap)['DisableTransparencyEffects']
        $spec | Should -Not -BeNullOrEmpty
        $spec.Path | Should -Be 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
        $spec.Name | Should -Be 'EnableTransparency'
        $spec.Type | Should -Be 'DWord'
        $spec.ExpectedValue | Should -Be 0
    }

    It 'is not also declared as a multi-value tweak, so verification has one reading' {
        (Get-TweakMultiRegistryMap).ContainsKey('DisableTransparencyEffects') | Should -BeFalse
    }

    It 'is in the four performance profiles and not in the battery-aware Laptop one' {
        foreach ($name in @('Gaming','Extreme','Godlike','Streaming')) {
            Get-ProfileTweak -ProfileName $name | Should -Contain 'DisableTransparencyEffects' -Because "'$name' is a performance profile"
        }
        foreach ($name in @('Laptop','Daily-Home')) {
            Get-ProfileTweak -ProfileName $name | Should -Not -Contain 'DisableTransparencyEffects' -Because "'$name' leaves the desktop looking as it was"
        }
    }

    It 'previews as a Registry entry naming EnableTransparency = 0 (DWord)' {
        $plan = @(Get-TweakPlan -ProfileName 'Gaming' | Where-Object { $_.Tweak -eq 'DisableTransparencyEffects' })
        $plan.Count | Should -Be 1
        $plan[0].Kind | Should -Be 'Registry'
        $plan[0].Target | Should -Be 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
        $plan[0].Declared | Should -BeTrue
        (@($plan[0].Changes) -join ' ') | Should -Match 'EnableTransparency = 0 \(DWord\)'
    }

    It 'is written by Set-Tweak to the same key, value and type it is verified against' {
        $moduleText = Get-Content -Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/UWO.psm1') -Raw
        $moduleText | Should -Match "-Name 'EnableTransparency' -Value 0 -Type DWord"
        $spec = (Get-TweakVerificationMap)['DisableTransparencyEffects']
        $moduleText.Contains($spec.Path) | Should -BeTrue -Because 'the setter must target the key the verifier reads'
    }
}

Describe 'DisableMenuShowDelay' {

    It 'is declared as a single String under the Desktop key, not as a DWord' {
        $spec = (Get-TweakVerificationMap)['DisableMenuShowDelay']
        $spec | Should -Not -BeNullOrEmpty
        $spec.Path | Should -Be 'HKCU:\Control Panel\Desktop'
        $spec.Name | Should -Be 'MenuShowDelay'
        $spec.Type | Should -Be 'String' -Because 'Windows stores MenuShowDelay as REG_SZ milliseconds'
        $spec.ExpectedValue | Should -Be '0'
        $spec.ExpectedValue | Should -BeOfType [string]
    }

    It 'is not also declared as a multi-value tweak, so verification has one reading' {
        (Get-TweakMultiRegistryMap).ContainsKey('DisableMenuShowDelay') | Should -BeFalse
    }

    It 'is in the desktop profiles and never in the battery-aware Laptop one' {
        foreach ($name in @('Daily-Home','Gaming','Extreme','Godlike')) {
            Get-ProfileTweak -ProfileName $name | Should -Contain 'DisableMenuShowDelay' -Because "'$name' is a desktop profile"
        }
        Get-ProfileTweak -ProfileName 'Laptop' | Should -Not -Contain 'DisableMenuShowDelay'
    }

    It 'previews as a Registry entry naming MenuShowDelay = 0 (String)' {
        $plan = @(Get-TweakPlan -ProfileName 'Gaming' | Where-Object { $_.Tweak -eq 'DisableMenuShowDelay' })
        $plan.Count | Should -Be 1
        $plan[0].Kind | Should -Be 'Registry'
        $plan[0].Target | Should -Be 'HKCU:\Control Panel\Desktop'
        $plan[0].Declared | Should -BeTrue
        (@($plan[0].Changes) -join ' ') | Should -Match 'MenuShowDelay = 0 \(String\)'
    }

    It 'is written by Set-Tweak as the String 0, to the key the verifier reads' {
        $moduleText = Get-Content -Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/UWO.psm1') -Raw
        $moduleText | Should -Match "-Name 'MenuShowDelay' -Value '0' -Type String"
        $spec = (Get-TweakVerificationMap)['DisableMenuShowDelay']
        $moduleText.Contains($spec.Path) | Should -BeTrue -Because 'the setter must target the key the verifier reads'
    }
}
